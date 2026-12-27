import CoreLocation
import Darwin
import XCTest

final class MacLocationTests: XCTestCase {
    private let now = Date()
    private var seoul: PluginEgress {
        PluginEgress(ip: "192.0.2.10", family: "IPv4", country: "South Korea", city: "Seoul", observedAt: now,
                     latitude: 37.5665, longitude: 126.978, countryCode: "KR")
    }
    private var tokyo: PluginEgress {
        PluginEgress(ip: "2001:db8::5", family: "IPv6", country: "Japan", city: "Tokyo", observedAt: now,
                     latitude: 35.68, longitude: 139.69, countryCode: "JP")
    }

    private func target(_ exits: [PluginEgress], scope: PluginRouteScope = .explicitProxyRoute,
                        state: String = "connected", selected: UUID? = nil, sequence: UInt64 = 2, at: Date = .now) -> MacLocationTarget? {
        let connection = PluginConnectionSnapshot(sessionId: UUID(), generation: 3, sequence: 2, connectionState: state,
            routeScope: scope, opaqueNodeId: UUID(), routePolicyRevision: 1, observedAt: at, supportedFamilies: ["IPv4", "IPv6"],
            observations: exits)
        let exit = exits.first
        let plan = PluginMacLocationPlan(sessionId: connection.sessionId, generation: 3, sequence: sequence,
                                         enabled: false, observationId: selected ?? exit?.id,
                                         expiresAt: exit?.observedAt.addingTimeInterval(900), accuracy: 10, mainStatus: .observed,
                                         mainObservationId: exit?.id, mainExpiresAt: nil, differences: [],
                                         prompt: nil, advice: "", refreshNodeId: connection.opaqueNodeId)
        return MacLocationTarget.validated(plan, connection: connection, zones: [:], now: at)
    }

    func testOnlyFreshConsistentMainNodeCanDriveMac() throws {
        let main = try XCTUnwrap(target([seoul], scope: .defaultTunnel))
        XCTAssertEqual(main.fix.latitude, seoul.latitude)
        XCTAssertEqual(main.fix.longitude, seoul.longitude)
        XCTAssertNil(target([seoul], selected: tokyo.id))
        XCTAssertNil(target([seoul], state: "connecting"))
        XCTAssertNil(target([seoul], scope: .directByPolicy))
        XCTAssertNil(target([seoul], scope: .unknown))
        XCTAssertNil(target([seoul], at: now.addingTimeInterval(900)))
        XCTAssertNil(target([seoul], at: now.addingTimeInterval(-31)))
        XCTAssertNil(target([seoul], sequence: 1))
        for (lat, lon) in [(91.0, 0.0), (1, -181), (.nan, 12), (37.751, -97.822)] {
            let invalid = PluginEgress(ip: "192.0.2.3", family: "IPv4", country: nil, city: nil, observedAt: now,
                                       latitude: lat, longitude: lon)
            XCTAssertNil(target([invalid]))
        }
    }

    func testOnlyPluginFlaggedCurrentExitsCanAppearInAdvice() throws {
        let main = try XCTUnwrap(target([seoul]))
        let first = try ProxyApplication(url: URL(fileURLWithPath: "/bin/cat"))
        let second = try ProxyApplication(url: URL(fileURLWithPath: "/bin/ls"))
        let nearby = PluginEgress(ip: "192.0.2.21", family: "IPv4", country: "Korea", city: "Incheon",
                                  observedAt: now, latitude: 37.46, longitude: 126.7, countryCode: "KR")
        let distant = PluginEgress(ip: "192.0.2.22", family: "IPv4", country: "Korea", city: "Busan",
                                   observedAt: now, latitude: 35.18, longitude: 129.08, countryCode: "KR")
        let japan = tokyo
        let wrong = ApplicationNodeStatus(nodeID: UUID(), started: now, egress: [nearby, japan])
        var routes = [first.path: wrong, second.path: ApplicationNodeStatus(nodeID: UUID(), started: now, egress: [nearby])]
        func names(at date: Date) -> [String] {
            main.conflicts(ids: [japan.id, distant.id], apps: [first, second], routes: routes, now: date).map(\.app.name)
        }
        let samples = MacLocationTarget.samples(apps: [first, second], routes: routes) { _ in "opaque" }
        XCTAssertEqual(samples.count, 3)
        XCTAssertTrue(samples.allSatisfy { $0.applicationRef == "opaque" })
        XCTAssertTrue(main.conflicts(ids: [], apps: [first, second], routes: routes).isEmpty)
        XCTAssertEqual(names(at: now), [first.name])
        routes[second.path]?.egress = [distant]
        XCTAssertEqual(names(at: now), [first.name, second.name])
        XCTAssertTrue(names(at: now.addingTimeInterval(901)).isEmpty)
        routes[first.path]?.phase = .switching
        routes[second.path]?.started = nil
        XCTAssertTrue(names(at: now).isEmpty)
    }

    @MainActor
    private func wait(_ predicate: @MainActor () -> Bool) async throws {
        for _ in 0..<200 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timed out waiting for location controller")
    }

    @MainActor
    func testSystemModeWithdrawsPageOverridesAndCanResumeOriginalTarget() {
        let session = PluginBrowserSession(applicationPath: "/fixture/Browser.app")
        let chrome = RegularChromeLocation()
        let input = PluginBrowserPlan.Command(method: "Emulation.setGeolocationOverride",
                                              params: ["latitude": 8, "longitude": 27, "accuracy": 5000])
        let future = now.addingTimeInterval(600)
        let command = BrowserLocationOverride(position: input, environment: nil)
        session.update(command: input, expiresAt: future, proxyPort: 8100)
        chrome.update(command: command, expiresAt: future)
        XCTAssertEqual(session.phase, .ready)
        session.useSystemLocation()
        chrome.useSystemLocation()
        XCTAssertTrue(chrome.usesSystemLocation)
        XCTAssertEqual(session.phase, .waiting)
        XCTAssertNil(session.acceptedEnvironment)
        session.update(command: input, expiresAt: future, proxyPort: 8100)
        chrome.update(command: command, expiresAt: future)
        XCTAssertFalse(chrome.usesSystemLocation)
        XCTAssertEqual(session.phase, .ready)
        session.stop()
    }

    @MainActor
    func testOnlyPluginAdviceIsPresentedAndDisconnectRestoresWithoutForgettingMode() async throws {
        var requests: [MacLocationRequest] = []
        var authorizations = 0
        let controller = MacLocationController(hasBackup: { false }) {
            authorizations += 1
            return { request in
                requests.append(request)
                if case .follow = request { return .applied }
                return .restored
            }
        }
        let main = try XCTUnwrap(target([seoul]))
        var modes = [Bool]()
        controller.onChange = { [weak controller] in modes.append(controller?.usesSystemLocation == true) }
        let app = try ProxyApplication(url: URL(fileURLWithPath: "/bin/ls"))
        let mismatch = MacLocationTarget.Conflict(app: app, area: "Tokyo")
        controller.update(target: main, conflicts: [mismatch])
        XCTAssertNil(controller.dialog)
        XCTAssertEqual(authorizations, 0)
        controller.dialog = .confirm
        controller.enable()
        try await wait { controller.phase == .active }
        XCTAssertNil(controller.dialog)
        controller.update(target: main, conflicts: [], heartbeat: true)
        controller.update(target: main, conflicts: [mismatch])
        XCTAssertNil(controller.dialog)
        let other = MacLocationTarget.Conflict(app: app, area: "Sydney")
        controller.update(target: main, conflicts: [other], showAdvice: true)
        XCTAssertEqual(controller.dialog, .conflicts)
        controller.dialog = nil
        controller.update(target: main, conflicts: [other])
        XCTAssertNil(controller.dialog)
        controller.update(target: nil, conflicts: [])
        try await wait { controller.phase == .waiting }
        XCTAssertTrue(controller.isEnabled)
        XCTAssertTrue(controller.usesSystemLocation)
        XCTAssertNil(controller.applied)
        let replacement = try XCTUnwrap(target([tokyo]))
        controller.update(target: replacement, conflicts: [other], showAdvice: true)
        try await wait { controller.phase == .active }
        XCTAssertEqual(controller.dialog, .conflicts)
        XCTAssertEqual(controller.applied, replacement.fix)
        await controller.shutdown()
        XCTAssertEqual(controller.phase, .off)
        XCTAssertEqual(modes, [true, false])
        XCTAssertNil(controller.applied)
        XCTAssertNil(controller.dialog)
        XCTAssertEqual(authorizations, 1)
        guard case .finish = requests.last else { return XCTFail("Expected restore before closing") }
    }

    @MainActor
    func testLosingTargetDuringFirstAuthorizationDoesNotSuspendIndependentBrowsers() async throws {
        let main = try XCTUnwrap(target([seoul]))
        let next = try XCTUnwrap(target([tokyo]))
        var resume: CheckedContinuation<Void, Never>?
        var pauses = 0
        let controller = MacLocationController(hasBackup: { false }) {
            await withCheckedContinuation { resume = $0 }
            return { request in
                if case .follow = request { return .applied }
                if case .pause = request { pauses += 1 }
                return .restored
            }
        }
        var ownership = [Bool]()
        controller.onChange = { [weak controller] in ownership.append(controller?.usesSystemLocation == true) }
        controller.update(target: main, conflicts: [])
        controller.enable()
        try await wait { resume != nil }
        controller.update(target: nil, conflicts: [])
        resume?.resume()
        try await wait { controller.phase == .waiting }
        XCTAssertEqual(pauses, 1)
        XCTAssertNil(controller.applied)
        XCTAssertTrue(controller.showsBrowserSetup)
        XCTAssertFalse(controller.usesSystemLocation)
        XCTAssertEqual(ownership, [])
        controller.update(target: next, conflicts: [])
        try await wait { controller.phase == .active }
        XCTAssertEqual(controller.applied, next.fix)
        XCTAssertEqual(ownership, [true])
        await controller.shutdown()
        XCTAssertEqual(ownership, [true, false])
    }

    @MainActor
    func testDisableBeforeFirstWriteDoesNotReportRefreshingLocationServices() async throws {
        var resume: CheckedContinuation<Void, Never>?
        let controller = MacLocationController(hasBackup: { false }) {
            await withCheckedContinuation { resume = $0 }
            return { request in
                guard case .finish = request else { XCTFail("Location should not be written"); return .failed }
                return .restored
            }
        }
        controller.update(target: target([seoul]), conflicts: [])
        controller.enable()
        try await wait { resume != nil }
        controller.disable()
        resume?.resume()
        await controller.shutdown()
        XCTAssertEqual(controller.phase, .off)
        XCTAssertNil(controller.message)
        XCTAssertFalse(controller.usesSystemLocation)
    }

    @MainActor
    func testCancellationAndTargetChangesDuringAuthorization() async throws {
        let main = try XCTUnwrap(target([seoul]))
        let denied = MacLocationController(hasBackup: { false }) { throw CancellationError() }
        denied.update(target: main, conflicts: [])
        denied.enable()
        try await wait { denied.phase == .off }
        XCTAssertNil(denied.applied)
        XCTAssertFalse(denied.usesSystemLocation)
        var sent: [MacLocationFix] = []
        var resume: CheckedContinuation<Void, Never>?
        let controller = MacLocationController(hasBackup: { false }) {
            await withCheckedContinuation { resume = $0 }
            return { request in
                if case .follow(let fix) = request { sent.append(fix); return .applied }
                return .restored
            }
        }
        controller.update(target: main, conflicts: [])
        controller.enable()
        try await wait { resume != nil }
        let next = try XCTUnwrap(target([tokyo]))
        controller.update(target: next, conflicts: [])
        resume?.resume()
        try await wait { controller.phase == .active }
        XCTAssertEqual(sent, [next.fix])
        await controller.shutdown()
        XCTAssertNil(controller.applied)
    }

    @MainActor
    func testDefaultSwitchWaitsForVerifiedTargetAndOnlyRequestsOnePreview() throws {
        let name = "mac-location-default-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let controller = MacLocationController(defaults: defaults, hasBackup: { false }) {
            XCTFail("Preview must never run the helper")
            throw CancellationError()
        }
        var actions: [MacLocationController.Action] = []
        controller.onAction = { [weak controller] action in
            actions.append(action)
            controller?.isPreviewing = action == .preview
        }
        controller.update(target: target([seoul]), conflicts: [])
        controller.requestStartIfReady()
        XCTAssertFalse(controller.switchIsOn)
        XCTAssertTrue(actions.isEmpty)
        controller.update(target: nil, conflicts: [])
        controller.setPluginReady(true)
        controller.requestStartIfReady()
        XCTAssertTrue(controller.switchIsOn)
        XCTAssertTrue(controller.showsBrowserSetup)
        XCTAssertTrue(controller.showsBrowserSettings(enabled: true, editingBrowser: false))
        XCTAssertFalse(controller.showsBrowserSettings(enabled: false, editingBrowser: false))
        XCTAssertTrue(controller.showsBrowserSettings(enabled: false, editingBrowser: true))
        XCTAssertFalse(controller.isEnabled)
        XCTAssertFalse(controller.usesSystemLocation)
        XCTAssertTrue(actions.isEmpty)
        controller.update(target: target([seoul]), conflicts: [])
        controller.requestStartIfReady()
        XCTAssertTrue(controller.switchIsOn)
        XCTAssertEqual(actions, [.preview])
        XCTAssertTrue(controller.showsBrowserSettings(enabled: true, editingBrowser: false))
        controller.onAction?(.cancel)
        XCTAssertTrue(controller.showsBrowserSetup)
        controller.update(target: target([tokyo]), conflicts: [], heartbeat: true)
        controller.requestStartIfReady()
        XCTAssertEqual(actions, [.preview, .cancel])
        XCTAssertFalse(controller.switchIsOn)
        XCTAssertEqual(controller.phase, .off)
        XCTAssertFalse(controller.usesSystemLocation)
        let relaunched = MacLocationController(defaults: defaults, hasBackup: { false })
        relaunched.setPluginReady(true)
        XCTAssertTrue(relaunched.switchIsOn)
    }

    @MainActor
    func testStoppedSwitchOnlyAsksToActivateUntilConfirmedAndKeepsExplicitOffPreference() throws {
        let name = "mac-location-activate-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let controller = MacLocationController(defaults: defaults, hasBackup: { false }) {
            XCTFail("Plugin activation is not administrator consent")
            throw CancellationError()
        }
        var prompts = 0
        var actions: [MacLocationController.Action] = []
        controller.onAction = { actions.append($0) }
        controller.setPluginReady(true)
        controller.setSwitch(false)
        controller.setPluginReady(false, enabled: false)
        controller.setSwitch(true) { prompts += 1 }
        XCTAssertEqual(prompts, 1)
        XCTAssertFalse(controller.switchIsOn)
        XCTAssertEqual(defaults.object(forKey: "plugins.location.mac.startEnabled") as? Bool, false)
        XCTAssertNil(controller.dialog)
        XCTAssertTrue(actions.isEmpty)

        // Cancelling the first prompt must not affect a later normal plugin start.
        controller.setPluginReady(true)
        controller.update(target: target([seoul]), conflicts: [])
        controller.requestStartIfReady()
        XCTAssertFalse(controller.switchIsOn)
        XCTAssertTrue(actions.isEmpty)
        controller.setPluginReady(false, enabled: false)
        controller.update(target: nil, conflicts: [])
        controller.setSwitch(true) { prompts += 1 }
        XCTAssertEqual(prompts, 2)
        controller.continueAfterPluginActivation()
        controller.setPluginReady(true)
        XCTAssertTrue(controller.switchIsOn)
        XCTAssertTrue(actions.isEmpty)
        controller.update(target: target([tokyo]), conflicts: [])
        controller.requestStartIfReady()
        controller.requestStartIfReady()
        XCTAssertEqual(actions, [.preview])
        XCTAssertEqual(defaults.object(forKey: "plugins.location.mac.startEnabled") as? Bool, false)
        XCTAssertFalse(controller.usesSystemLocation)
    }

    @MainActor
    func testPluginCenterStartAloneDoesNotTriggerMacPrompt() throws {
        let name = "mac-location-rearm-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let controller = MacLocationController(defaults: defaults, hasBackup: { false })
        var actions: [MacLocationController.Action] = []
        controller.onAction = { [weak controller] action in
            actions.append(action)
            controller?.isPreviewing = action == .preview
        }
        controller.setPluginReady(false, enabled: false)
        controller.setPluginReady(true)
        controller.update(target: target([seoul]), conflicts: [])
        controller.requestStartIfReady()
        XCTAssertTrue(actions.isEmpty)
        XCTAssertFalse(controller.switchIsOn)
        XCTAssertNil(controller.dialog)
        controller.setSwitch(true)
        XCTAssertEqual(actions, [.preview])
        controller.onAction?(.cancel)
        controller.setPluginReady(false)
        controller.setPluginReady(true)
        controller.requestStartIfReady()
        XCTAssertEqual(actions, [.preview, .cancel])
        controller.setPluginReady(false, enabled: false)
        controller.setPluginReady(true)
        controller.requestStartIfReady()
        XCTAssertEqual(actions, [.preview, .cancel])
        XCTAssertFalse(controller.isEnabled)
        XCTAssertNil(defaults.object(forKey: "plugins.location.mac.startEnabled"))
    }

    @MainActor
    func testManualStartWithoutCoordinatesAsksBeforeWaitingAndRechecksTarget() throws {
        let name = "mac-location-wait-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let controller = MacLocationController(defaults: defaults, hasBackup: { false })
        var actions: [MacLocationController.Action] = []
        controller.onAction = { actions.append($0) }
        controller.setPluginReady(true)
        controller.setSwitch(false)
        controller.setSwitch(true)
        XCTAssertEqual(controller.dialog, .waitForTarget)
        XCTAssertFalse(controller.switchIsOn)
        controller.dialog = nil
        controller.update(target: target([seoul]), conflicts: [])
        controller.requestStartIfReady()
        XCTAssertTrue(actions.isEmpty)

        controller.update(target: nil, conflicts: [])
        controller.setSwitch(true)
        controller.setPluginReady(false)
        XCTAssertNil(controller.dialog)
        controller.setPluginReady(true)
        controller.setSwitch(true)
        XCTAssertEqual(controller.dialog, .waitForTarget)
        controller.update(target: target([tokyo]), conflicts: [])
        controller.requestStartIfReady()
        XCTAssertTrue(actions.isEmpty)
        controller.confirmWaitingForTarget()
        controller.requestStartIfReady()
        XCTAssertNil(controller.dialog)
        XCTAssertEqual(actions, [.preview])
        XCTAssertEqual(defaults.object(forKey: "plugins.location.mac.startEnabled") as? Bool, false)
        XCTAssertFalse(controller.usesSystemLocation)
    }

    @MainActor
    func testExplicitOffPersistsUntilSuccessfulAuthorizedEnableAndShutdownKeepsDefault() async throws {
        let name = "mac-location-switch-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var requests: [MacLocationController.Action] = []
        func makeController() -> MacLocationController {
            let controller = MacLocationController(defaults: defaults, hasBackup: { false }) {
                { request in
                    if case .follow = request { return .applied }
                    return .restored
                }
            }
            controller.setPluginReady(true)
            controller.onAction = { [weak controller] action in
                requests.append(action)
                if action == .disable { controller?.disable() }
            }
            return controller
        }
        let first = makeController()
        first.setSwitch(false)
        XCTAssertTrue(first.showsBrowserSetup)
        XCTAssertTrue(requests.isEmpty)
        let next = makeController()
        XCTAssertFalse(next.switchIsOn)
        let fixed = MacLocationTarget(fix: try XCTUnwrap(target([seoul])).fix, area: "指定坐标",
                                      zone: nil, observationId: nil)
        next.update(target: fixed, conflicts: [])
        next.requestStartIfReady()
        XCTAssertTrue(requests.isEmpty)
        next.setSwitch(true)
        XCTAssertEqual(requests, [.preview])
        XCTAssertFalse(makeController().switchIsOn)
        next.enable()
        try await wait { next.phase == .active }
        await next.shutdown()
        XCTAssertTrue(makeController().switchIsOn)
        let active = makeController()
        active.update(target: fixed, conflicts: [])
        active.enable()
        try await wait { active.phase == .active }
        XCTAssertFalse(active.showsBrowserSetup)
        XCTAssertFalse(active.showsBrowserSettings(enabled: true, editingBrowser: false))
        XCTAssertTrue(active.showsBrowserSettings(enabled: true, editingBrowser: true))
        active.setSwitch(false)
        XCTAssertFalse(active.showsBrowserSetup)
        try await wait { active.phase == .off }
        XCTAssertTrue(active.showsBrowserSetup)
        XCTAssertEqual(requests, [.preview, .disable])
        XCTAssertFalse(makeController().switchIsOn)
    }

    @MainActor
    func testPendingRecoveryOnlyAllowsExplicitRestore() async throws {
        var attempts = 0
        let controller = MacLocationController(hasBackup: { true }) {
            attempts += 1
            return { request in
                guard case .recover = request else { XCTFail(); return .failed }
                return attempts == 1 ? .recoveryRequired : .restored
            }
        }
        controller.update(target: target([seoul]), conflicts: [])
        controller.setPluginReady(true)
        controller.onAction = { _ in XCTFail("Recovery must not trigger startup") }
        controller.requestStartIfReady()
        XCTAssertFalse(controller.switchIsOn)
        controller.enable()
        XCTAssertEqual(controller.phase, .recovery)
        XCTAssertEqual(attempts, 0)
        controller.recover()
        try await wait { controller.phase == .recovery }
        controller.recover()
        try await wait { controller.phase == .off }
        controller.requestStartIfReady()
        XCTAssertFalse(controller.switchIsOn)
        XCTAssertEqual(attempts, 2)
    }

    private final class Fixture {
        let backup = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var values = [String: [String: Any]]()
        var writes = 0
        var failures: Set<Int> = []
        var notifications = 0
        var failedRefreshes: Set<Int> = []
        var readError = false
        deinit { try? FileManager.default.removeItem(at: backup) }

        func socketSession(timeout: TimeInterval = 3) throws -> (MacLocationSession, Task<Void, Never>) {
            var pair: [Int32] = [-1, -1]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw CocoaError(.fileWriteUnknown) }
            let host = pair[0], client = pair[1]
            var one: Int32 = 1
            _ = setsockopt(host, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            let preferences = service()
            let task = Task.detached {
                defer { close(client) }
                await MacLocationService.serve(fd: client, preferences: preferences, timeout: timeout)
            }
            return (MacLocationSession(host), task)
        }

        func service() -> MacLocationPreferences {
            MacLocationPreferences(backup: backup, defaults: { args in
                let domain = args[1]
                guard MacLocationPreferences.domains.contains(domain) else { throw CocoaError(.fileReadCorruptFile) }
                if args[0] == "export" {
                    if self.readError { throw CocoaError(.fileReadUnknown) }
                    return try PropertyListSerialization.data(fromPropertyList: self.values[domain] ?? [:], format: .xml, options: 0)
                }
                self.writes += 1
                guard !self.failures.contains(self.writes) else { throw CocoaError(.fileWriteUnknown) }
                XCTAssertTrue(MacLocationPreferences.keys.contains(args[2]))
                if args[0] == "write" {
                    self.values[domain, default: [:]][args[2]] = try PropertyListSerialization.propertyList(from: Data(args[3].utf8), format: nil)
                } else {
                    XCTAssertEqual(args[0], "delete")
                    self.values[domain]?[args[2]] = nil
                }
                return Data()
            }, notify: {
                self.notifications += 1
                if self.failedRefreshes.contains(self.notifications) { throw MacLocationRefresh.Failed() }
            })
        }
    }

    func testSameIPRefreshRetainsCurrentFixWithoutExtendingOrCrossingSessions() throws {
        let session = UUID(), node = UUID()
        let a = seoul, b = seoul
        let fix = try XCTUnwrap(target([a])).fix
        for scope in [PluginRouteScope.defaultTunnel, .explicitProxyRoute] {
            func observation(_ exit: PluginEgress, nodeID: UUID? = nil, sessionID: UUID? = nil,
                             state: String = "connected", age: Double = 0) -> PluginConnectionSnapshot {
                .init(sessionId: sessionID ?? session, generation: 1, sequence: exit.id == a.id ? 1 : 2,
                      connectionState: state, routeScope: scope, opaqueNodeId: nodeID ?? node,
                      routePolicyRevision: 1, observedAt: now.addingTimeInterval(-age), supportedFamilies: ["IPv4"],
                      observations: [exit])
            }
            let renewal = MacLocationRenewal(approved: observation(a), timeZones: [a.id: "Asia/Seoul"])
            let zones = [b.id: "Asia/Seoul"]
            XCTAssertTrue(renewal.permits(observation(b), zones: zones, applied: fix, now: now))
            XCTAssertFalse(renewal.permits(observation(b, age: 6), zones: zones, applied: fix, now: now))
            XCTAssertFalse(renewal.permits(observation(b, sessionID: UUID()), zones: zones, applied: fix, now: now))
            XCTAssertFalse(renewal.permits(observation(b, nodeID: UUID()), zones: zones, applied: fix, now: now))
            XCTAssertFalse(renewal.permits(observation(b, state: "disconnected"), zones: zones, applied: fix, now: now))
            XCTAssertFalse(renewal.permits(observation(b), zones: [b.id: "Asia/Tokyo"], applied: fix, now: now))
            XCTAssertFalse(renewal.permits(observation(tokyo), zones: [:], applied: fix, now: now))
            XCTAssertFalse(renewal.permits(observation(b), zones: zones, applied: nil, now: now))
        }
    }

    func testFixedLocationDraftValidatesEachFieldAndKeepsSavedPosition() throws {
        let saved = try XCTUnwrap(FixedLocationPosition(latitude: "-33.8688", longitude: "151.2093"))
        var draft = FixedLocationDraft(saved)
        XCTAssertEqual(draft.position, saved)
        draft.latitude = "−90"
        draft.longitude = " 180 "
        XCTAssertEqual(draft.position, FixedLocationPosition(latitude: "-90", longitude: "180"))
        draft.longitude = "180.1"
        XCTAssertNil(draft.error(for: .latitude))
        XCTAssertNotNil(draft.error(for: .longitude))
        XCTAssertNil(draft.position)
        draft.latitude = "91"
        draft.longitude = ""
        XCTAssertNotNil(draft.error(for: .latitude))
        XCTAssertNil(draft.error(for: .longitude))
        XCTAssertNil(draft.position)
        XCTAssertEqual(FixedLocationDraft(saved).position, saved)
    }

    func testFixedLocationPasteOnlyAcceptsOneValidPairOrAppleMapsPoint() throws {
        let pair = try XCTUnwrap(FixedLocationPosition(latitude: "37.5665", longitude: "-126.978"))
        for input in ["37.5665, -126.978", " 37.5665，−126.978 ", "37.5665\t-126.978", "37.5665\n-126.978",
                      "https://maps.apple.com/?coordinate=37.5665%2C-126.978"] {
            XCTAssertEqual(FixedLocationDraft.pasted(input)?.position, pair)
        }
        for input in ["37", "37,,127", "37,127,1", "NaN,0", "0,Inf", "91,1", "0,-181", "0x10,1",
                      "https://example.org/?ll=37,127", "https://maps.apple.com/?center=37,127",
                      "https://maps.apple.com/?coordinate=37,127&ll=0,0"] {
            XCTAssertNil(FixedLocationDraft.pasted(input))
        }
    }

    @MainActor
    func testChangingSourceRequiresAnExplicitSuccessfulRestoration() async throws {
        for reply in [MacLocationReply.restored, .refreshFailed, .recoveryRequired] {
            let controller = MacLocationController(hasBackup: { false }) {
                { request in
                    if case .follow = request { return .applied }
                    guard case .finish = request else { XCTFail(); return .failed }
                    return reply
                }
            }
            controller.update(target: target([seoul]), conflicts: [])
            controller.enable()
            try await wait { controller.phase == .active }
            let before = await controller.waitForRestoration()
            XCTAssertFalse(before)
            XCTAssertEqual(controller.phase, .active)
            controller.disable()
            let restored = await controller.waitForRestoration()
            XCTAssertEqual(restored, reply == .restored)
            XCTAssertEqual(controller.phase, reply == .recoveryRequired ? .recovery : .off)
            let reused = await controller.waitForRestoration()
            XCTAssertFalse(reused)
        }
    }

    func testRouteCheckRequiresFreshComparedSamplesAndCountsEachAppOnce() {
        func sample(_ ref: String, age: Double = 0, lat: Double? = 37.5) -> PluginRegionContext.Sample {
            .init(id: UUID(), applicationRef: ref, countryCode: nil, timeZone: nil, latitude: lat,
                  longitude: 127, observedAt: now.addingTimeInterval(-age))
        }
        let ipv4 = sample("one"), ipv6 = sample("one"), stale = sample("two", age: 900)
        let old = sample("three"), replacement = sample("three")
        let missing = sample("four", lat: nil), good = sample("five")
        let report = LocationRouteCheck(samples: [ipv4, ipv6, stale, replacement, missing, good],
                                        submitted: [ipv4.id, ipv6.id, stale.id, old.id, missing.id, good.id],
                                        differences: [ipv4.id, ipv6.id, stale.id, old.id, replacement.id], now: now)
        XCTAssertEqual(report.conflictIDs, [ipv4.id, ipv6.id])
        XCTAssertEqual(report.conflicting, 1)
        XCTAssertEqual(report.verified, 2)
        XCTAssertEqual(report.summary(total: 5), "1 个应用地区不一致 · 3 个未验证")
        let refreshing = LocationRouteCheck(samples: [ipv4, ipv6], submitted: [ipv4.id], differences: [], now: now)
        XCTAssertEqual(refreshing.verified, 0)
    }

    @MainActor
    func testLocationCheckStartsIdleWithoutRequestingPermission() {
        let check = LocationConsistencyCheck()
        XCTAssertEqual(check.state, .idle)
        XCTAssertFalse(check.state.busy)
        check.cancel()
        XCTAssertEqual(check.state, .idle)
    }

    func testLocationCheckRequiresFreshValidSampleAndDistinguishesUncertainty() throws {
        let main = try XCTUnwrap(target([seoul]))
        let scope = try XCTUnwrap(LocationCheckTarget(main, applied: main.fix, now: now))
        func measure(_ accuracy: Double, offset: Double = 0, age: Double = 0) -> LocationMeasurement? {
            let coords = CLLocationCoordinate2D(latitude: scope.latitude + offset, longitude: scope.longitude)
            let sample = CLLocation(coordinate: coords, altitude: 0, horizontalAccuracy: accuracy,
                                    verticalAccuracy: -1, timestamp: now.addingTimeInterval(-age))
            return LocationMeasurement(target: scope, sample: sample, requested: now.addingTimeInterval(-1), now: now)
        }
        let session = UUID()
        let inputs = try XCTUnwrap(measure(10)?.inputs(session: session))
        XCTAssertEqual(inputs, ["session":session.uuidString,"kind":"location.check.v2","distance":"0.0","accuracy":"10.0"])
        XCTAssertEqual(measure(10)?.verdict, .unavailable)
        XCTAssertNotNil(measure(5000))
        XCTAssertNil(measure(10, age: 2))
        XCTAssertNil(measure(10, age: -2))
        XCTAssertNil(measure(10, offset: 100))
        for accuracy in [0, -1, Double.nan, .infinity] { XCTAssertNil(measure(accuracy)) }
    }

    func testLocationCheckFollowsAppliedNodeAndExpiresAcrossChanges() throws {
        let main = try XCTUnwrap(target([seoul]))
        func node(_ id: UUID, duration: TimeInterval = 300) -> MacLocationTarget {
            let fix = MacLocationFix(latitude: main.fix.latitude, longitude: main.fix.longitude,
                                     expiresAt: now.addingTimeInterval(duration), refreshNodeId: id)
            return MacLocationTarget(fix: fix, area: main.area, zone: nil, observationId: UUID())
        }
        let id = UUID(), original = node(id), renewed = node(id, duration: 600), next = node(UUID())
        XCTAssertNil(LocationCheckTarget(original, applied: nil, now: now))
        XCTAssertNil(LocationCheckTarget(original, applied: next.fix, now: now))
        XCTAssertNil(LocationCheckTarget(renewed, applied: original.fix, now: now.addingTimeInterval(301)))
        let scope = try XCTUnwrap(LocationCheckTarget(original, applied: original.fix, now: now))
        let sample = CLLocation(coordinate: .init(latitude: scope.latitude, longitude: scope.longitude),
                                altitude: 0, horizontalAccuracy: 10, verticalAccuracy: -1, timestamp: now)
        let result = try XCTUnwrap(LocationMeasurement(target: scope, sample: sample, requested: now, now: now))
        XCTAssertTrue(result.isCurrent(for: LocationCheckTarget(renewed, applied: original.fix, now: now),
                                       now: now.addingTimeInterval(59)))
        XCTAssertFalse(result.isCurrent(for: LocationCheckTarget(next, applied: next.fix, now: now), now: now))
        XCTAssertFalse(result.isCurrent(for: nil, now: now))
        XCTAssertFalse(result.isCurrent(for: scope, now: now.addingTimeInterval(60)))
        let reading = LocationConsistencyCheck.State.measured(result)
        XCTAssertEqual(reading.refreshed(for: scope, now: now.addingTimeInterval(59)), reading)
        XCTAssertEqual(reading.refreshed(for: scope, now: now.addingTimeInterval(60)), .expired)
        XCTAssertEqual(reading.refreshed(for: nil, now: now.addingTimeInterval(60)), .idle)
        XCTAssertEqual(reading.refreshed(for: LocationCheckTarget(next, applied: next.fix, now: now), now: now), .idle)
    }

    func testAppleMapsLinkMatchesOnlyAnExplicitCoordinate() throws {
        let reference = MacLocationReference(try XCTUnwrap(target([seoul])))
        let prefix = "https://maps.apple.com/?"
        let link = prefix + "address=sample&coordinate=37.5665%2C126.978&name=My%20Location&map=explore"
        XCTAssertEqual(try XCTUnwrap(reference.distance(fromMapsLink: link)), 0, accuracy: 0.1)
        XCTAssertGreaterThan(try XCTUnwrap(reference.distance(fromMapsLink: prefix + "ll=35.68,139.69")), 900_000)
        for invalid in ["https://example.org/?coordinate=37,127", prefix + "center=37,127",
                        prefix + "coordinate=37,127&ll=0,0", prefix + "coordinate=91,0", prefix + "ll=37,nan"] {
            XCTAssertNil(reference.distance(fromMapsLink: invalid))
        }
    }

    @MainActor
    func testShutdownRestoresNodeAndFixedPositionsWithoutLeavingBackup() async throws {
        let main = try XCTUnwrap(target([seoul]))
        let manual = MacLocationTarget(fix: main.fix, area: "指定坐标", zone: nil, observationId: nil)
        for position in [main, manual] {
            let fixture = Fixture()
            let domain = "com.apple.locationd"
            fixture.values[domain] = ["SimulatedLocationLatitude": "before"]
            let service = fixture.service()
            let controller = MacLocationController(hasBackup: { MacLocationChannel.hasBackup(at: fixture.backup) }) {
                { request in await service.handle(request) }
            }
            controller.update(target: position, conflicts: [])
            controller.enable()
            try await wait { controller.phase == .active }
            XCTAssertTrue(controller.usesSystemLocation)
            XCTAssertTrue(MacLocationChannel.hasBackup(at: fixture.backup))
            await controller.shutdown()
            XCTAssertEqual(controller.phase, .off)
            XCTAssertFalse(controller.usesSystemLocation)
            XCTAssertEqual(fixture.values[domain]?["SimulatedLocationLatitude"] as? String, "before")
            XCTAssertNil(fixture.values[domain]?["SimulatedLocationAccuracy"])
            XCTAssertFalse(MacLocationChannel.hasBackup(at: fixture.backup))
            XCTAssertEqual(fixture.notifications, 2)
        }
    }

    private func isolatedDefaults() throws -> UserDefaults {
        let name = "mac-location-test-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return defaults
    }

    @MainActor
    func testManualOffReusesSocketOnlyAfterConfirmationAndRestoresEachTime() async throws {
        let first = try XCTUnwrap(target([seoul]))
        let next = try XCTUnwrap(target([tokyo]))
        let fixture = Fixture()
        let domain = MacLocationPreferences.domains[0]
        fixture.values[domain] = ["SimulatedLocationLatitude": "original"]
        let fullTiming = ProcessInfo.processInfo.environment["HOPWORLD_TEST_LOCATION_WATCHDOG"] == "1"
        let (session, task) = try fixture.socketSession(timeout: fullTiming ? MacLocationChannel.idleTimeout : 3)
        let defaults = try isolatedDefaults()
        var authorizations = 0, previews = 0
        var replies: [MacLocationReply] = []
        var finishes = 0
        let controller = MacLocationController(defaults: defaults, hasBackup: { MacLocationChannel.hasBackup(at: fixture.backup) }) {
            authorizations += 1
            return { request in
                if case .finish = request { finishes += 1 }
                let reply = try await session.send(request)
                replies.append(reply)
                return reply
            }
        }
        controller.setPluginReady(true)
        controller.onFailure = { XCTFail($0) }
        controller.onAction = { [weak controller] action in
            if action == .disable { controller?.disable(keepingAuthorization: true) }
            if action == .preview { previews += 1 }
        }
        controller.update(target: first, conflicts: [])
        controller.enable()
        try await wait { controller.phase == .active }
        for (index, target) in [next, first].enumerated() {
            controller.setSwitch(false)
            let restored = await controller.waitForRestoration()
            XCTAssertTrue(restored)
            XCTAssertTrue(controller.hasReusableAuthorization)
            XCTAssertFalse(controller.switchIsOn)
            XCTAssertTrue(controller.showsBrowserSetup)
            XCTAssertNil(controller.applied)
            XCTAssertEqual(fixture.values[domain]?["SimulatedLocationLatitude"] as? String, "original")
            XCTAssertFalse(MacLocationChannel.hasBackup(at: fixture.backup))
            let writes = fixture.writes
            if fullTiming && index == 0 {
                // A minute exceeds both the helper's idle timeout and the bounded
                // fallback pulses. Only foreground heartbeats may keep it alive.
                for _ in 0..<12 {
                    try await Task.sleep(for: .seconds(5))
                    let before = replies.count
                    controller.update(target: nil, conflicts: [], heartbeat: true)
                    try await wait { replies.count > before }
                    XCTAssertEqual(replies.last, .alive)
                    XCTAssertFalse(controller.switchIsOn)
                    XCTAssertFalse(MacLocationChannel.hasBackup(at: fixture.backup))
                }
            }
            let count = replies.count
            controller.update(target: nil, conflicts: [])
            controller.update(target: target, conflicts: [], heartbeat: true)
            try await wait { replies.count > count }
            XCTAssertEqual(Array(replies.dropFirst(count)), [.alive])
            XCTAssertTrue(controller.hasReusableAuthorization)
            XCTAssertEqual(previews, index)
            controller.setSwitch(true)
            XCTAssertEqual(previews, index + 1)
            XCTAssertEqual(controller.phase, .off)
            XCTAssertEqual(fixture.writes, writes)
            XCTAssertEqual(finishes, 0)

            // Only a fresh confirmation from the host can resume writing coordinates.
            controller.enable()
            try await wait { controller.phase == .active }
            XCTAssertEqual(Array(replies.dropFirst(count)), [.alive, .alive, .applied])
            XCTAssertEqual(controller.applied, target.fix)
            XCTAssertEqual(fixture.values[domain]?["SimulatedLocationLatitude"] as? Double, target.fix.latitude)
            XCTAssertEqual(authorizations, 1)
        }
        controller.setSwitch(false)
        try await wait { controller.phase == .off }
        XCTAssertTrue(controller.hasReusableAuthorization)
        let relaunched = MacLocationController(defaults: defaults, hasBackup: { false })
        relaunched.setPluginReady(true)
        XCTAssertFalse(relaunched.switchIsOn)
        XCTAssertFalse(relaunched.hasReusableAuthorization)
        await controller.shutdown()
        await task.value
        XCTAssertEqual(finishes, 1)
        XCTAssertEqual(authorizations, 1)
        XCTAssertEqual(fixture.notifications, 6)
        XCTAssertFalse(controller.hasReusableAuthorization)
        XCTAssertTrue(controller.restorationConfirmed)
    }

    @MainActor
    func testShutdownDuringManualPauseFinishesInsteadOfRetainingAuthorization() async throws {
        var pause: CheckedContinuation<Void, Never>?
        var finishes = 0
        let controller = MacLocationController(defaults: try isolatedDefaults(), hasBackup: { false }) {
            { request in
                switch request {
                case .follow: return .applied
                case .pause:
                    await withCheckedContinuation { pause = $0 }
                    return .restored
                case .finish: finishes += 1; return .restored
                default: XCTFail("Unexpected request during shutdown"); return .failed
                }
            }
        }
        controller.setPluginReady(true)
        controller.update(target: target([seoul]), conflicts: [])
        controller.enable()
        try await wait { controller.phase == .active }
        controller.disable(keepingAuthorization: true)
        try await wait { pause != nil }
        let reply = try XCTUnwrap(pause)
        Task { @MainActor in reply.resume() }
        await controller.shutdown()
        XCTAssertEqual(finishes, 1)
        XCTAssertFalse(controller.hasReusableAuthorization)
        XCTAssertTrue(controller.restorationConfirmed)
    }

    @MainActor
    func testEndAuthorizationDuringIdleHeartbeatCannotReapplyOrRetain() async throws {
        var heartbeat: CheckedContinuation<MacLocationReply, Never>?
        var authorizations = 0, follows = 0, finishes = 0
        let controller = MacLocationController(defaults: try isolatedDefaults(), hasBackup: { false }) {
            authorizations += 1
            return { request in
                switch request {
                case .follow: follows += 1; return .applied
                case .pause: return .restored
                case .heartbeat: return await withCheckedContinuation { heartbeat = $0 }
                case .finish: finishes += 1; return .restored
                case .recover: XCTFail("Idle session is restored"); return .failed
                }
            }
        }
        controller.update(target: target([seoul]), conflicts: [])
        controller.enable()
        try await wait { controller.phase == .active }
        controller.disable(keepingAuthorization: true)
        try await wait { controller.phase == .off }
        controller.update(target: target([tokyo]), conflicts: [], heartbeat: true)
        try await wait { heartbeat != nil }
        controller.disable()
        heartbeat?.resume(returning: .alive)
        try await wait { controller.restorationConfirmed }
        XCTAssertFalse(controller.hasReusableAuthorization)
        XCTAssertEqual(finishes, 1)
        XCTAssertEqual(follows, 1)
        XCTAssertEqual(authorizations, 1)
        controller.enable()
        try await wait { controller.phase == .active }
        XCTAssertEqual(authorizations, 2)
        await controller.shutdown()
    }

    @MainActor
    func testIdleDisconnectReleasesAuthorizationButFailedRestorationRequiresRecovery() async throws {
        let main = try XCTUnwrap(target([seoul]))
        for restoreFailed in [false, true] {
            var authorizations = 0, failures = 0
            var backup = false
            let controller = MacLocationController(defaults: try isolatedDefaults(), hasBackup: { backup }) {
                authorizations += 1
                return { request in
                    switch request {
                    case .follow: backup = true; return .applied
                    case .pause:
                        if restoreFailed { return .recoveryRequired }
                        backup = false
                        return .restored
                    case .heartbeat: throw CocoaError(.fileReadUnknown)
                    case .finish: backup = false; return .restored
                    case .recover: XCTFail("Recovery requires explicit consent"); return .failed
                    }
                }
            }
            controller.onFailure = { _ in failures += 1 }
            controller.setPluginReady(true)
            controller.update(target: main, conflicts: [])
            controller.enable()
            try await wait { controller.phase == .active }
            controller.disable(keepingAuthorization: true)
            try await wait { controller.phase != .restoring }
            if restoreFailed {
                XCTAssertEqual(controller.phase, .recovery)
                XCTAssertFalse(controller.hasReusableAuthorization)
                XCTAssertTrue(backup)
                XCTAssertEqual(failures, 1)
                XCTAssertEqual(authorizations, 1)
                continue
            }
            XCTAssertTrue(controller.hasReusableAuthorization)
            controller.update(target: main, conflicts: [], heartbeat: true)
            try await wait { !controller.hasReusableAuthorization }
            XCTAssertEqual(controller.phase, .off)
            XCTAssertFalse(controller.switchIsOn)
            XCTAssertEqual(failures, 0)
            XCTAssertEqual(authorizations, 1)
            controller.enable()
            try await wait { controller.phase == .active }
            XCTAssertEqual(authorizations, 2)
            controller.disable(keepingAuthorization: true)
            try await wait { controller.phase == .off }
            XCTAssertTrue(controller.hasReusableAuthorization)
            controller.setPluginReady(false, enabled: false)
            try await wait { controller.restorationConfirmed }
            XCTAssertFalse(controller.hasReusableAuthorization)
            XCTAssertTrue(controller.restorationConfirmed)
        }
    }

    @MainActor
    func testUpgradeDiscardsLegacyCoordinatesAndPreservesRecovery() async throws {
        let fixture = Fixture()
        let domain = "com.apple.locationd.notbackedup"
        fixture.values[domain] = ["SimulatedLocationLongitude": -5]
        let old = fixture.service()
        let fix = try XCTUnwrap(target([seoul])).fix
        let reply = await old.handle(.follow(fix))
        XCTAssertEqual(reply, .applied)
        let backup = try Data(contentsOf: fixture.backup)
        let name = "mac-location-test-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let oldKey = "plugins.location.confirmedRestartTarget"
        defaults.set(Data(#"{"area":"Seoul","latitude":37.5665,"longitude":126.978}"#.utf8), forKey: oldKey)

        let service = fixture.service()
        let controller = MacLocationController(defaults: defaults, hasBackup: { MacLocationChannel.hasBackup(at: fixture.backup) }) {
            { request in await service.handle(request) }
        }
        XCTAssertNil(defaults.object(forKey: oldKey))
        XCTAssertEqual(controller.phase, .recovery)
        XCTAssertTrue(controller.usesSystemLocation)
        controller.update(target: target([tokyo]), conflicts: [])
        controller.enable()
        XCTAssertEqual(controller.phase, .recovery)
        XCTAssertEqual(try Data(contentsOf: fixture.backup), backup)
        XCTAssertEqual(fixture.values[domain]?["SimulatedLocationLongitude"] as? Double, fix.longitude)
        controller.recover()
        try await wait { controller.phase == .off }
        XCTAssertFalse(controller.usesSystemLocation)
        XCTAssertEqual(fixture.values[domain]?["SimulatedLocationLongitude"] as? Int, -5)
        XCTAssertFalse(MacLocationChannel.hasBackup(at: fixture.backup))
    }

    func testRefreshSequenceWaitsForNewLocationDaemon() async throws {
        var commands: [[String]] = []
        var waits: [Duration] = []
        var pids = ["100", "100", "101"]
        try await MacLocationRefresh.perform(uid: "205", run: { path, args in
            commands.append([path] + args)
            return path == "/usr/bin/pgrep" ? Data(pids.removeFirst().utf8) : Data()
        }, sleep: { waits.append($0) })
        let read = ["/usr/bin/pgrep", "-x", "-u", "205", "locationd"]
        XCTAssertEqual(commands, [read, ["/usr/bin/killall", "-9", "cfprefsd"],
                                  ["/usr/bin/killall", "-9", "-u", "_locationd", "locationd"], read, read])
        XCTAssertEqual(waits, [.milliseconds(2500), .milliseconds(500), .milliseconds(500)])
        do {
            try await MacLocationRefresh.perform(uid: "205", run: { _, _ in Data("100".utf8) }, sleep: { _ in })
            XCTFail("An unchanged process must not report success")
        } catch is MacLocationRefresh.Failed {}
    }

    func testTenMetreAccuracyPreservesCoordinatesAndRestoresPriorRadius() async throws {
        let fixture = Fixture()
        let domains = MacLocationPreferences.domains
        fixture.values[domains[0]] = ["SimulatedLocationAccuracy": 5_000.0]
        let service = fixture.service()
        let manual = try XCTUnwrap(FixedLocationPosition(latitude: "37.4585", longitude: "126.7015"))
        for fix in [try XCTUnwrap(target([seoul])).fix, try XCTUnwrap(target([tokyo])).fix, MacLocationFix(latitude: manual.latitude, longitude: manual.longitude, expiresAt: Date().addingTimeInterval(900))] {
            let result = await service.handle(.follow(fix))
            XCTAssertEqual(result, .applied)
            for domain in domains {
                XCTAssertEqual(fixture.values[domain]?["SimulatedLocationLatitude"] as? Double, fix.latitude)
                XCTAssertEqual(fixture.values[domain]?["SimulatedLocationLongitude"] as? Double, fix.longitude)
                XCTAssertEqual(fixture.values[domain]?["SimulatedLocationAccuracy"] as? Double, 10)
            }
        }
        let finish = await service.handle(.finish)
        XCTAssertEqual(finish, .restored)
        XCTAssertEqual(fixture.values[domains[0]]?["SimulatedLocationAccuracy"] as? Double, 5_000)
        XCTAssertNil(fixture.values[domains[1]]?["SimulatedLocationAccuracy"])
    }

    func testAutomaticRefreshOnEnableNodeChangeAndRemovalOnly() async throws {
        let fixture = Fixture(), node = UUID()
        let service = fixture.service()
        var fix = try XCTUnwrap(target([seoul])).fix
        fix.refreshNodeId = node
        for _ in 0..<4 {
            let result = await service.handle(.follow(fix))
            XCTAssertEqual(result, .applied)
        }
        XCTAssertEqual(fixture.notifications, 1)
        let writes = fixture.writes
        fix.refreshNodeId = UUID()
        var result = await service.handle(.follow(fix))
        XCTAssertEqual(result, .applied)
        XCTAssertEqual(fixture.writes, writes)
        XCTAssertEqual(fixture.notifications, 2)
        var moved = try XCTUnwrap(target([tokyo])).fix
        moved.refreshNodeId = fix.refreshNodeId
        result = await service.handle(.follow(moved))
        XCTAssertEqual(result, .applied)
        XCTAssertEqual(fixture.notifications, 3)
        result = await service.handle(.finish)
        XCTAssertEqual(result, .restored)
        XCTAssertEqual(fixture.notifications, 4)
        XCTAssertFalse(MacLocationChannel.hasBackup(at: fixture.backup))
    }

    func testRefreshFailureRollsBackAndRestoreFailureKeepsBackup() async throws {
        let fixture = Fixture()
        let service = fixture.service()
        let fix = try XCTUnwrap(target([seoul])).fix
        fixture.failedRefreshes = [1]
        var result = await service.handle(.follow(fix))
        XCTAssertEqual(result, .refreshFailed)
        XCTAssertTrue(fixture.values.values.allSatisfy(\.isEmpty))
        XCTAssertFalse(MacLocationChannel.hasBackup(at: fixture.backup))
        fixture.failedRefreshes = [4]
        result = await service.handle(.follow(fix))
        XCTAssertEqual(result, .applied)
        result = await service.handle(.finish)
        XCTAssertEqual(result, .recoveryRequired)
        XCTAssertTrue(MacLocationChannel.hasBackup(at: fixture.backup))
        result = await fixture.service().handle(.recover)
        XCTAssertEqual(result, .restored)
        XCTAssertEqual(fixture.notifications, 5)
    }

    @MainActor
    func testFixedBrowserCanRunOfflineWithoutRelaxingRouteChecks() throws {
        let session = PluginBrowserSession(applicationPath: "/fixture/Browser.app")
        defer { session.stop() }
        let entry = try XCTUnwrap(FixedLocationPosition(latitude: " 37.45 ", longitude: "126.7"))
        XCTAssertNil(FixedLocationPosition(latitude: "nan", longitude: "1"))
        XCTAssertNil(FixedLocationPosition(latitude: "0", longitude: "-181"))
        let deadline = Date().addingTimeInterval(60)
        let fix = PluginSafariPlan.Fix(latitude: entry.latitude, longitude: entry.longitude, accuracy: 10, expiresAt: deadline)
        session.update(command: fix.command, expiresAt: deadline, proxyPort: nil)
        XCTAssertEqual(session.phase, .waiting)
        session.updateFixed(fix)
        XCTAssertEqual(session.phase, .ready)
        XCTAssertEqual(fix.command.params["accuracy"], 10)
        XCTAssertEqual(fix.accuracy, 10)
        XCTAssertTrue(fix.allowedToForward)
        session.useSystemLocation()
        XCTAssertEqual(session.phase, .waiting)
        session.updateFixed(fix)
        XCTAssertEqual(session.phase, .ready)
        session.updateFixed(.init(latitude: 0, longitude: 0, accuracy: 10, expiresAt: .distantPast))
        XCTAssertEqual(session.phase, .waiting)
    }

    func testPartialWriteRollsBackAndFailedRecoveryKeepsBackup() async throws {
        let fixture = Fixture()
        let service = fixture.service()
        let fix = try XCTUnwrap(target([seoul])).fix
        fixture.readError = true
        var reply = await service.handle(.follow(fix))
        XCTAssertEqual(reply, .failed)
        XCTAssertEqual(fixture.writes, 0)
        fixture.readError = false
        fixture.failures = [3]
        reply = await service.handle(.follow(fix))
        XCTAssertEqual(reply, .failed)
        XCTAssertTrue(fixture.values.values.allSatisfy(\.isEmpty))
        XCTAssertFalse(MacLocationChannel.hasBackup(at: fixture.backup))
        fixture.failures = [fixture.writes + 3, fixture.writes + 4]
        reply = await service.handle(.follow(fix))
        XCTAssertEqual(reply, .recoveryRequired)
        XCTAssertTrue(MacLocationChannel.hasBackup(at: fixture.backup))
        let recovery = fixture.service()
        reply = await recovery.handle(.follow(fix))
        XCTAssertEqual(reply, .recoveryRequired)
        reply = await recovery.handle(.pause)
        XCTAssertEqual(reply, .recoveryRequired)
        reply = await recovery.handle(.recover)
        XCTAssertEqual(reply, .restored)
        XCTAssertFalse(MacLocationChannel.hasBackup(at: fixture.backup))
        XCTAssertTrue(fixture.values.values.allSatisfy(\.isEmpty))
    }

    func testResumeReadRetriesRequireAPreviousFixAndResetOnlyAfterSuccess() async throws {
        let fixture = Fixture()
        let service = fixture.service()
        let fix = try XCTUnwrap(target([seoul])).fix
        func expect(_ request: MacLocationRequest, _ reply: MacLocationReply, line: UInt = #line) async {
            let actual = await service.handle(request)
            XCTAssertEqual(actual, reply, line: line)
        }

        // A pause during initial authorization is not a successful application.
        await expect(.pause, .restored)
        fixture.readError = true
        await expect(.follow(fix), .failed)
        XCTAssertEqual(fixture.writes, 0)

        for cycle in 0..<2 {
            fixture.readError = false
            await expect(.follow(fix), .applied)
            await expect(.pause, .restored)
            let writes = fixture.writes
            fixture.readError = true
            await expect(.follow(fix), .retryRead)
            await expect(.pause, .restored)
            await expect(.heartbeat, .alive)
            await expect(.follow(fix), .retryRead)
            await expect(.heartbeat, .alive)
            await expect(.pause, .restored)
            if cycle == 1 { await expect(.follow(fix), .readFailed) }
            XCTAssertNil(service.applied)
            XCTAssertEqual(fixture.writes, writes)
            XCTAssertEqual(fixture.notifications, (cycle + 1) * 2)
            XCTAssertFalse(MacLocationChannel.hasBackup(at: fixture.backup))
        }
    }

    @MainActor
    func testNetworkChangeReadRetryUsesNewestTargetOnSameAuthorizedSocket() async throws {
        let first = try XCTUnwrap(target([seoul]))
        let next = try XCTUnwrap(target([tokyo]))
        let fixture = Fixture()
        let (session, task) = try fixture.socketSession()
        let name = "mac-location-test-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var authorizations = 0
        var replies: [MacLocationReply] = []
        let controller = MacLocationController(defaults: defaults, hasBackup: { MacLocationChannel.hasBackup(at: fixture.backup) }) {
            authorizations += 1
            return { request in
                let reply = try await session.send(request)
                replies.append(reply)
                return reply
            }
        }
        controller.onFailure = { XCTFail($0) }
        controller.update(target: first, conflicts: [])
        controller.enable()
        try await wait { controller.phase == .active }
        controller.update(target: nil, conflicts: [])
        try await wait { controller.phase == .waiting }
        let pausedWrites = fixture.writes
        fixture.readError = true
        controller.update(target: first, conflicts: [])
        try await wait { replies.last == .retryRead && controller.phase == .waiting }
        XCTAssertTrue(controller.switchIsOn)
        XCTAssertNil(controller.applied)
        XCTAssertFalse(MacLocationChannel.hasBackup(at: fixture.backup))
        XCTAssertEqual(fixture.writes, pausedWrites)

        // A new validated observation supersedes the failed request.
        fixture.readError = false
        controller.update(target: next, conflicts: [])
        try await wait { controller.phase == .active }
        XCTAssertEqual(controller.applied, next.fix)
        XCTAssertEqual(fixture.writes, pausedWrites + 6)
        for domain in MacLocationPreferences.domains {
            XCTAssertEqual(fixture.values[domain]?["SimulatedLocationLatitude"] as? Double, next.fix.latitude)
            XCTAssertEqual(fixture.values[domain]?["SimulatedLocationLongitude"] as? Double, next.fix.longitude)
        }
        await controller.shutdown()
        await task.value
        XCTAssertEqual(replies, [.applied, .restored, .retryRead, .applied, .restored])
        XCTAssertEqual(authorizations, 1)
        XCTAssertTrue(controller.restorationConfirmed)
        XCTAssertTrue(fixture.values.values.allSatisfy(\.isEmpty))
    }

    @MainActor
    func testResumeReadRetryStopsOnDisableOrExhaustionWithoutReapplying() async throws {
        let main = try XCTUnwrap(target([seoul]))
        for disable in [true, false] {
            let fixture = Fixture()
            let service = fixture.service()
            let name = "mac-location-test-" + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
            defer { defaults.removePersistentDomain(forName: name) }
            var replies: [MacLocationReply] = []
            var failures: [String] = []
            var delayedReply: CheckedContinuation<Void, Never>?
            let controller = MacLocationController(defaults: defaults, hasBackup: { MacLocationChannel.hasBackup(at: fixture.backup) }) {
                { request in
                    let reply = await service.handle(request)
                    replies.append(reply)
                    if reply == .retryRead && replies.count == 3 {
                        await withCheckedContinuation { delayedReply = $0 }
                    }
                    return reply
                }
            }
            controller.onFailure = { failures.append($0) }
            controller.update(target: main, conflicts: [])
            controller.enable()
            try await wait { controller.phase == .active }
            controller.update(target: nil, conflicts: [])
            try await wait { controller.phase == .waiting }
            let pausedWrites = fixture.writes
            fixture.readError = true
            controller.update(target: main, conflicts: [])
            try await wait { delayedReply != nil }
            // A tick queued during the read must not consume a second retry.
            // Closing during the same wait must still finish the session.
            controller.update(target: main, conflicts: [], heartbeat: true)
            if disable { controller.disable() }
            try XCTUnwrap(delayedReply).resume()
            XCTAssertTrue(failures.isEmpty)
            if disable {
                try await wait { controller.phase == .off }
                XCTAssertEqual(replies, [.applied, .restored, .retryRead, .restored])
                XCTAssertTrue(failures.isEmpty)
            } else {
                try await wait { controller.phase == .waiting }
                XCTAssertEqual(replies, [.applied, .restored, .retryRead])
                controller.update(target: main, conflicts: [], heartbeat: true)
                try await wait { replies.count == 4 && controller.phase == .waiting }
                XCTAssertTrue(controller.switchIsOn)
                XCTAssertTrue(failures.isEmpty)
                controller.update(target: main, conflicts: [], heartbeat: true)
                try await wait { controller.phase == .off }
                XCTAssertEqual(replies, [.applied, .restored, .retryRead, .retryRead, .readFailed])
                XCTAssertEqual(failures.count, 1)
                XCTAssertEqual(controller.message, failures.first)
            }
            fixture.readError = false
            controller.update(target: main, conflicts: [], heartbeat: true)
            await controller.shutdown()
            XCTAssertFalse(controller.switchIsOn)
            XCTAssertNil(controller.applied)
            XCTAssertFalse(controller.usesSystemLocation)
            XCTAssertEqual(fixture.writes, pausedWrites)
            XCTAssertEqual(fixture.notifications, 2)
            XCTAssertFalse(MacLocationChannel.hasBackup(at: fixture.backup))
        }
    }

    func testSocketPeerAndLostHostRestore() async throws {
        let fixture = Fixture()
        let path = "/private/tmp/hw-peer-" + UUID().uuidString
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        let client = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(listener); close(client); unlink(path) }
        XCTAssertTrue(TunHelperSocket.bind(listener, path))
        XCTAssertEqual(listen(listener, 1), 0)
        XCTAssertTrue(TunHelperSocket.connect(client, path))
        XCTAssertTrue(MacLocationChannel.checkPeer(client, uid: getuid(), pid: getpid()))
        XCTAssertFalse(MacLocationChannel.checkPeer(client, uid: getuid(), pid: getpid() + 1))
        let host = try XCTUnwrap(TunHelperSocket.accept(listener, timeout: 1))
        let service = fixture.service()
        let fix = try XCTUnwrap(target([seoul])).fix
        let task = Task.detached { await MacLocationService.serve(fd: client, preferences: service, timeout: 1) }
        XCTAssertTrue(TunHelperSocket.send(MacLocationRequest.follow(fix), host))
        let data = try XCTUnwrap(TunHelperSocket.readFrame(host, timeout: 3))
        XCTAssertEqual(try JSONDecoder().decode(MacLocationReply.self, from: data), .applied)
        close(host)
        await task.value
        XCTAssertEqual(fixture.notifications, 2)
        XCTAssertTrue(fixture.values.values.allSatisfy(\.isEmpty))
        XCTAssertFalse(MacLocationChannel.hasBackup(at: fixture.backup))
    }

    @MainActor
    func testReviewKeepsOnlyTheAppliedLeaseAndNeverReactivatesAPause() async throws {
        let main = try XCTUnwrap(target([seoul]))
        var leases: [MacLocationFix] = []
        var events: [String] = []
        let controller = MacLocationController(hasBackup: { false }) {
            { request in
                if case .follow(let fix) = request { leases.append(fix); return .applied }
                return .restored
            }
        }
        controller.onStatus = { events.append($0) }
        controller.update(target: main, conflicts: [])
        controller.maintainAppliedFix()
        XCTAssertTrue(leases.isEmpty)
        controller.enable()
        try await wait { controller.phase == .active }
        controller.maintainAppliedFix()
        try await wait { leases.count == 2 }
        XCTAssertEqual(leases, [main.fix, main.fix])
        XCTAssertEqual(events.count, 1)
        controller.update(target: nil, conflicts: [])
        try await wait { controller.phase == .waiting }
        controller.maintainAppliedFix()
        await controller.shutdown()
        XCTAssertEqual(leases.count, 2)
        XCTAssertEqual(events.count, 3)
        XCTAssertTrue(events.joined().allSatisfy { !$0.isNumber })
    }

    func testBusyMainLoopKeepsAuthorizedFixWithoutAnotherWriteOrRefresh() async throws {
        let fix = try XCTUnwrap(target([seoul])).fix
        let fixture = Fixture()
        let service = fixture.service()
        var pair: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        let client = pair[1]
        defer { close(client) }
        let fullTiming = ProcessInfo.processInfo.environment["HOPWORLD_TEST_LOCATION_WATCHDOG"] == "1"
        let timeout = fullTiming ? MacLocationChannel.idleTimeout : 0.7
        let session = fullTiming ? MacLocationSession(pair[0]) : MacLocationSession(pair[0], heartbeatInterval: .milliseconds(240))
        let task = Task.detached { await MacLocationService.serve(fd: client, preferences: service, timeout: timeout) }
        let first = try await session.send(.follow(fix))
        XCTAssertEqual(first, .applied)
        // No main-run-loop request for longer than the helper timeout.
        try await Task.sleep(for: .seconds(timeout * 1.4))
        XCTAssertTrue(MacLocationChannel.hasBackup(at: fixture.backup))
        let next = try await session.send(.follow(fix))
        XCTAssertEqual(next, .applied)
        let last = try await session.send(.finish)
        XCTAssertEqual(last, .restored)
        await task.value
        XCTAssertEqual(fixture.notifications, 2)
        XCTAssertEqual(fixture.writes, 12)
        XCTAssertTrue(fixture.values.values.allSatisfy(\.isEmpty))
    }

    func testTransportHeartbeatCannotExtendExpiredFixOrRestartPausedLocation() async throws {
        let fixture = Fixture()
        let service = fixture.service()
        let fix = MacLocationFix(latitude: 12, longitude: 34, expiresAt: Date().addingTimeInterval(0.25))
        var result = await service.handle(.follow(fix))
        XCTAssertEqual(result, .applied)
        result = await service.handle(.heartbeat)
        XCTAssertEqual(result, .alive)
        XCTAssertEqual(service.applied, fix)
        try await Task.sleep(for: .milliseconds(350))
        for _ in 0..<3 {
            result = await service.handle(.heartbeat)
            XCTAssertEqual(result, .alive)
            XCTAssertNil(service.applied)
        }
        XCTAssertFalse(MacLocationChannel.hasBackup(at: fixture.backup))
        XCTAssertEqual(fixture.notifications, 2)
    }

    func testIdleHelperRestoresAndAcceptsFreshTargetOnSameAuthenticatedSocket() async throws {
        let first = try XCTUnwrap(target([seoul])).fix
        let second = try XCTUnwrap(target([tokyo])).fix
        let fixture = Fixture()
        let service = fixture.service()
        var pair: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        let host = pair[0], client = pair[1]
        defer { close(host) }
        var one: Int32 = 1
        _ = setsockopt(host, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let task = Task.detached {
            defer { close(client) }
            await MacLocationService.serve(fd: client, preferences: service, timeout: 0.6)
        }
        func call(_ command: MacLocationRequest) throws -> MacLocationReply {
            guard TunHelperSocket.send(command, host) else { throw CocoaError(.fileWriteUnknown) }
            return try JSONDecoder().decode(MacLocationReply.self, from: XCTUnwrap(TunHelperSocket.readFrame(host, timeout: 2)))
        }
        XCTAssertEqual(try call(.follow(first)), .applied)
        XCTAssertTrue(MacLocationChannel.hasBackup(at: fixture.backup))
        try await Task.sleep(for: .milliseconds(810))
        XCTAssertFalse(MacLocationChannel.hasBackup(at: fixture.backup))
        XCTAssertEqual(try call(.follow(second)), .applied)
        XCTAssertEqual(try call(.finish), .restored)
        await task.value
        XCTAssertEqual(fixture.notifications, 4)
        XCTAssertTrue(fixture.values.values.allSatisfy(\.isEmpty))
    }

    func testUnsupportedRequestEndsSessionAndRestoresOriginal() async throws {
        let fixture = Fixture()
        let domain = "com.apple.locationd.notbackedup"
        fixture.values[domain] = ["SimulatedLocationLongitude": -5]
        let service = fixture.service()
        var pair: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        let host = pair[0], client = pair[1]
        defer { close(host); close(client) }
        let task = Task.detached { await MacLocationService.serve(fd: client, preferences: service, timeout: 2) }
        let fix = try XCTUnwrap(target([seoul])).fix
        XCTAssertTrue(TunHelperSocket.send(MacLocationRequest.follow(fix), host))
        let data = try XCTUnwrap(TunHelperSocket.readFrame(host, timeout: 3))
        XCTAssertEqual(try JSONDecoder().decode(MacLocationReply.self, from: data), .applied)
        XCTAssertTrue(TunHelperSocket.send(["unsupported": ["_0": fix]], host))
        await task.value
        XCTAssertNil(service.applied)
        XCTAssertEqual(fixture.values[domain]?["SimulatedLocationLongitude"] as? Int, -5)
        XCTAssertFalse(MacLocationChannel.hasBackup(at: fixture.backup))
    }

    func testExpiredLeaseWithdrawsPreferenceAndAllowsNextObservation() async throws {
        let fixture = Fixture()
        let service = fixture.service()
        var pair: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        let host = pair[0], client = pair[1]
        defer { close(host); close(client) }
        let task = Task.detached { await MacLocationService.serve(fd: client, preferences: service, timeout: 3) }
        func request(_ request: MacLocationRequest) throws -> MacLocationReply {
            XCTAssertTrue(TunHelperSocket.send(request, host))
            let data = try XCTUnwrap(TunHelperSocket.readFrame(host, timeout: 2))
            return try JSONDecoder().decode(MacLocationReply.self, from: data)
        }
        let almostExpired = MacLocationFix(latitude: 12, longitude: 34, expiresAt: Date().addingTimeInterval(0.3))
        XCTAssertEqual(try request(.follow(almostExpired)), .applied)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(MacLocationChannel.hasBackup(at: fixture.backup))
        XCTAssertEqual(try request(.follow(XCTUnwrap(target([tokyo])).fix)), .applied)
        XCTAssertEqual(try request(.finish), .restored)
        await task.value
        XCTAssertEqual(fixture.notifications, 4)
        XCTAssertTrue(fixture.values.values.allSatisfy(\.isEmpty))
    }

    func testMalformedBackupAndInvalidInputsNeverWrite() async throws {
        let fixture = Fixture()
        let service = fixture.service()
        for lat in [Double.nan, .infinity, -91, 100] {
            let invalid = MacLocationFix(latitude: lat, longitude: 1, expiresAt: now.addingTimeInterval(60))
            let result = await service.handle(.follow(invalid))
            XCTAssertEqual(result, .failed)
        }
        try Data("bad backup".utf8).write(to: fixture.backup)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fixture.backup.path)
        let result = await service.handle(.recover)
        XCTAssertEqual(result, .recoveryRequired)
        XCTAssertTrue(MacLocationChannel.hasBackup(at: fixture.backup))
        XCTAssertEqual(fixture.writes, 0)
    }

    /// Exercise the actual defaults CLI in two unique, unprivileged test domains only.
    func testIsolatedCurrentHostPreferencesRoundTripAndRenewal() async throws {
        let fixture = Fixture()
        let domains = MacLocationPreferences.domains
        let testDomains = domains.map { _ in "com.hopworld.location.tests." + UUID().uuidString }
        func run(_ args: [String]) async throws -> Data {
            let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/defaults"),
                arguments: ["-currentHost"] + args, timeout: 4)
            guard result.status == 0 else { throw CocoaError(.fileWriteUnknown) }
            return result.output
        }
        let service = MacLocationPreferences(backup: fixture.backup, defaults: { args in
            var args = args
            args[1] = testDomains[try XCTUnwrap(domains.firstIndex(of: args[1]))]
            return try await run(args)
        }, notify: { fixture.notifications += 1 })
        do {
            _ = try await run(["write", testDomains[0], "SimulatedLocationLatitude", "<real>-1.234567890123</real>"])
            _ = try await run(["write", testDomains[0], "SimulatedLocationLongitude", "-int", "-12"])
            _ = try await run(["write", testDomains[1], "SimulatedLocationAccuracy", "-string", "old value"])
            _ = try await run(["write", testDomains[1], "Unrelated", "-bool", "true"])
            let original = try await run(["export", testDomains[0], "-"])
            let other = try await run(["export", testDomains[1], "-"])
            let fix = try XCTUnwrap(target([seoul])).fix
            var reply = await service.handle(.follow(fix))
            XCTAssertEqual(reply, .applied)
            for domain in testDomains {
                let data = try await run(["export", domain, "-"])
                let values = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
                XCTAssertEqual(values["SimulatedLocationAccuracy"] as? Double, 10)
                XCTAssertEqual(values["SimulatedLocationLatitude"] as? Double, fix.latitude)
                XCTAssertEqual(values["SimulatedLocationLongitude"] as? Double, fix.longitude)
            }
            let saved = try Data(contentsOf: fixture.backup)
            let renewal = MacLocationFix(latitude: fix.latitude, longitude: fix.longitude, expiresAt: fix.expiresAt.addingTimeInterval(1), refreshNodeId: fix.refreshNodeId)
            reply = await service.handle(.follow(renewal))
            XCTAssertEqual(reply, .applied)
            XCTAssertEqual(fixture.notifications, 1)
            reply = await service.handle(.follow(try XCTUnwrap(target([tokyo])).fix))
            XCTAssertEqual(reply, .applied)
            XCTAssertEqual(try Data(contentsOf: fixture.backup), saved)
            reply = await service.handle(.finish)
            XCTAssertEqual(reply, .restored)
            XCTAssertEqual(fixture.notifications, 3)
            let restored = try await run(["export", testDomains[0], "-"])
            let otherRestored = try await run(["export", testDomains[1], "-"])
            XCTAssertEqual(restored, original)
            XCTAssertEqual(otherRestored, other)
        } catch {
            for name in testDomains { _ = try? await run(["delete", name]) }
            throw error
        }
        for name in testDomains { _ = try await run(["delete", name]) }
    }
}
