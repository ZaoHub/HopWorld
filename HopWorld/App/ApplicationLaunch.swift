import Foundation

/// The main app owns the saved list, protection settings and the final open
/// operation. A regional launch also requires fresh plugin evidence.
struct ApplicationLaunchRequest: Identifiable {
    let id = UUID()
    let applications: [ProxyApplication]
    let usesLocation: Bool
}

extension AppState {
    var claudePrivacy: ClaudePrivacyController { connection.claudePrivacy }

    func showApplicationLaunchSettings(paths: [String], requiresRegion: Bool = false) {
        guard !isTerminating, applicationLaunchRequest == nil, !paths.isEmpty, Set(paths).count == paths.count else { return }
        let applications = paths.compactMap { path in settings.proxyApplications.first { $0.path == path } }
        guard applications.count == paths.count else { return }
        let regional = requiresRegion || paths.allSatisfy { locationBridge.follows(path: $0) }
        applicationLaunchRequest = ApplicationLaunchRequest(applications: applications, usesLocation: regional)
    }

    func setClaudePrivacy(_ application: ProxyApplication?) async throws {
        if let application {
            guard settings.proxyApplications.contains(application), settings.connectionCaptureMode == .applications else {
                throw ApplicationProxyError.invalid("请先保存 Claude 到按应用代理名单并切换到应用代理模式。")
            }
            try application.validate()
            try claudePrivacy.select(path: application.path)
        } else {
            try await claudePrivacy.disable()
        }
        await reapplyApplicationProtection()
    }

    func applicationProtectionPending(for request: ApplicationLaunchRequest) -> Bool {
        guard connection.effectiveCaptureMode == .applications else { return false }
        if request.usesLocation && locationBridge.readout?.protectionChangePending == true { return true }
        return connection.locationProcessRoutes?.claudePrivacy != connection.selectedPrivacy(for: settings)
    }

    func launchTarget(for request: ApplicationLaunchRequest) -> ApplicationLaunchTarget? {
        let choices = request.applications
        guard !isTerminating, !choices.isEmpty, networkAvailable, !connection.isBusy, connection.sessionReady,
              connection.effectiveCaptureMode == .applications, settings.connectionCaptureMode == .applications,
              let node = connection.state.currentNodeID, let routes = connection.locationProcessRoutes,
              let running = connection.applicationHealthSettings, !routes.captureAll,
              choices.allSatisfy({ settings.proxyApplications.contains($0) && running.proxyApplications.contains($0)
                    && routes.selectedPatterns.contains($0.pathRegex) }) else { return nil }
        guard choices.allSatisfy({ choice in
            guard HealthApplication.claude.matches(choice), running.applicationPolicy(choice.path).selection == .main else { return true }
            return connection.applicationRoutes.sharedStatuses[choice.path]?.isRunning == true
        }) else { return nil }
        let marker = connection.locationSessionMarker
        let independent = choices.compactMap { connection.applicationRoutes.statuses[$0.path] }
        if let first = independent.first {
            guard independent.count == choices.count, let id = first.nodeID,
                  let ip = ExitIPTester.validIP(first.exitIP), let start = first.started,
                  independent.allSatisfy({ $0.nodeID == id && $0.exitIP == ip && $0.isRunning }) else { return nil }
            var environment: LocationEnvironment?
            if request.usesLocation {
                guard let region = locationBridge.regionForLaunch(paths: choices.map(\.path)), region.ip == ip else { return nil }
                environment = region.environment
            }
            return ApplicationLaunchTarget(marker: marker + "/" + String(start.timeIntervalSince1970),
                                           node: id, ip: ip, environment: environment)
        }
        if request.usesLocation {
            guard let region = locationBridge.regionForLaunch(paths: choices.map(\.path)) else { return nil }
            return ApplicationLaunchTarget(marker: marker, node: node, ip: region.ip, environment: region.environment)
        }
        // A normal route launch does not ask the plugin for permission, a
        // target, locale or coordinates. Use the host's own exit observation.
        guard let ip = ExitIPTester.validIP(connection.state.exitIP),
              connection.locationEgress.contains(where: { $0.ip == ip }) else { return nil }
        return ApplicationLaunchTarget(marker: marker, node: node, ip: ip, environment: nil)
    }

    /// Wait for fresh exit observations after changing the TUN. Never
    /// register a pending launch for the next arbitrary connection.
    func openConfirmedApplications(_ request: ApplicationLaunchRequest, settings: [String: ApplicationLaunchOptions],
                                   target: ApplicationLaunchTarget, afterReapplying: Bool,
                                   expectedPrivacy: ClaudePrivacyRule?, requireFilter: Bool) async throws {
        let choices = request.applications
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        let session = connection.locationSessionMarker
        let parent = connection.state.currentNodeID
        let changed = ApplicationProxyError.invalid("连接或启动设置已变化，请重新确认。")
        let includesClaude = choices.contains { ClaudePrivacyController.isClaude($0.path) || $0.path == expectedPrivacy?.path }
        func checkSession() throws {
            try Task.checkCancellation()
            guard !isTerminating, connection.state.status == .connected,
                  session == connection.locationSessionMarker, connection.state.currentNodeID == parent,
                  !includesClaude || (claudePrivacy.rule == expectedPrivacy && claudePrivacy.requiresFilter == requireFilter &&
                    (!requireFilter || claudePrivacy.filterConfigured)) else { throw changed }
        }
        while afterReapplying && (launchTarget(for: request) == nil || applicationProtectionPending(for: request)) {
            try checkSession()
            guard ContinuousClock.now < deadline else {
                throw ApplicationProxyError.invalid("等待新的出口信息超时，应用尚未打开。请检查连接后重试。")
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        try checkSession()
        guard !includesClaude || connection.locationProcessRoutes?.claudePrivacy == expectedPrivacy,
              let current = launchTarget(for: request), target.accepts(current, afterReapplying: afterReapplying),
              choices.allSatisfy({ settings[$0.id] != nil &&
                  applicationLauncher.status(path: $0.path, environment: current.environment) == .ready }) else { throw changed }
        // Check the dedicated proxy first so its verification failure also
        // stops a batch before any other application has been opened.
        let ordered = choices.filter { $0.path == expectedPrivacy?.path } + choices.filter { $0.path != expectedPrivacy?.path }
        for choice in ordered {
            try checkSession()
            guard launchTarget(for: request) == current, let options = settings[choice.id] else { throw changed }
            try await openApplication(choice, settings: options, request: request, target: current)
        }
    }

    private func openApplication(_ choice: ProxyApplication, settings: ApplicationLaunchOptions,
                                 request: ApplicationLaunchRequest, target: ApplicationLaunchTarget) async throws {
        let environment = target.environment
        let protectedPath = claudePrivacy.rule?.path == choice.path
        guard protectedPath || (ClaudePrivacyController.isClaude(choice.path) &&
                                (claudePrivacy.rule != nil || claudePrivacy.requiresFilter)) else {
            let protection = connection.locationProcessRoutes?.webRTC.mode(for: choice.path) ?? .off
            try await applicationLauncher.launch(choice, environment: environment, settings: settings, webRTC: protection)
            return
        }
        func currentCheck() -> ClaudeLaunchCheck? {
            guard let rule = claudePrivacy.rule, rule.path == choice.path, ClaudePrivacyController.isClaude(rule.path),
                  connection.selectedPrivacy(for: self.settings) == rule, !claudePrivacy.busy,
                  !applicationProtectionPending(for: request), launchTarget(for: request) == target else { return nil }
            return ClaudeLaunchCheck(rule: rule, applied: connection.locationProcessRoutes?.claudePrivacy,
                                     marker: connection.locationSessionMarker, targetIP: target.ip,
                                     requiresFilter: claudePrivacy.requiresFilter, filterConfigured: claudePrivacy.filterConfigured)
        }
        if claudePrivacy.requiresFilter { await claudePrivacy.refresh() }
        guard let check = currentCheck() else {
            throw ApplicationProxyError.invalid("Claude 专用入口或系统过滤状态未确认，请检查启动设置和连接。")
        }
        let observed = await connection.applicationRoutes.verifyLaunchExit(path: choice.path, port: check.rule.port)
        if check.requiresFilter { await claudePrivacy.refresh() }
        try Task.checkCancellation()
        guard check.permits(observedIP: observed?.ip, current: currentCheck()) else {
            throw ApplicationProxyError.invalid("专用代理出口无法确认、与节点出口不符或连接已变化，未打开 Claude。")
        }
        try await applicationLauncher.launch(choice, environment: environment, privacy: check.rule, settings: settings)
    }
}
