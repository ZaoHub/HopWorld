import AppKit
import Combine
import CryptoKit
import Foundation
import UserNotifications

@MainActor
final class LocationHostBridge: ObservableObject {
    static let pluginID = PluginCatalogEntry.locationID

    struct Choice: Identifiable, Equatable {
        let id: String
        let name: String
        let path: String
    }

    /// Evidence for one application. An independent node never borrows the main node's exit.
    struct ApplicationLocation {
        let connection: PluginConnectionSnapshot
        let state: LocationHostReadout?
        let timeZones: [UUID: String]
        let usesIndependentNode: Bool
    }

    private struct IndependentRoute: Equatable {
        let node: UUID?
        let started: Date?
        let phase: ApplicationNodeStatus.Phase
        let egress: [PluginEgress]

        init(_ status: ApplicationNodeStatus) {
            node = status.nodeID
            started = status.started
            phase = status.phase
            egress = status.egress
        }
    }

    struct Readout {
        /// The main connection. Applications with their own node are in `independentLocations`.
        let connection: PluginConnectionSnapshot
        let application: PluginApplicationRoute
        let applicationJudgments: [String: PluginApplicationRoute.Judgment]
        let independentLocations: [String: ApplicationLocation]
        let choices: [Choice]
        let hasUnsavedApplications: Bool
        let savedListPending: Bool
        let protectionActive: Bool
        let protectionChangePending: Bool
    }

    private struct ConnectionFingerprint: Equatable {
        let marker: String
        let node: UUID?
        let status: ConnectionStatus
        let ready: Bool
        let cleanupFailed: Bool
    }

    private struct Policy: Equatable {
        let mode: ConnectionCaptureMode?
        let routing: RoutingMode?
        let rules: RoutingRules?
        let applications: Set<ProxyApplication>
        let locationPaths: Set<String>
    }

    @Published private(set) var readout: Readout?
    @Published private(set) var snapshot: PluginSnapshot? { didSet { syncBrowserSessions() } }
    @Published private(set) var error: PluginFailure?
    @Published private(set) var isConfiguring = false
    @Published private(set) var followedApplicationRefs: [String]
    @Published private(set) var browserSessions: [String: PluginBrowserSession] = [:]
    let safariLocation = SafariLocationSession()
    let macLocation = MacLocationController()
    // Only an explicit edit in the plugin page can authorize a fixed system target.
    // Never infer consent from a plugin reply or persist it across service restarts.
    @Published private(set) var fixedMac: FixedLocationPosition?
    var supportsFixedLocation: Bool {
        app.plugins.records[Self.pluginID]?.current.manifest.capabilities.contains(FixedLocationPosition.capability) == true
    }

    private var previewingMacLocation: Bool {
        get { macLocation.isPreviewing }
        set { if macLocation.isPreviewing != newValue { macLocation.isPreviewing = newValue } }
    }
    private var macRenewal: MacLocationRenewal?
    private var renewingPlans = false
    private var submittedRegionIDs: Set<UUID> = []
    var supportsMacLocation: Bool {
        app.plugins.records[Self.pluginID]?.current.manifest.capabilities.contains(PluginMacLocationPlan.capability) == true
    }

    private unowned let app: AppState
    private var connections: Set<AnyCancellable> = []
    private var fingerprint: ConnectionFingerprint?
    private var policy: Policy?
    private var sessionId = UUID()
    private var warnedClaudeRegions: Set<String> = []
    private var generation: UInt64 = 0
    private var sequence: UInt64 = 0
    private var policyRevision: UInt64 = 0
    private var switchPending = false
    private var currentService: UUID?
    private var loadingSnapshot: Task<Void, Never>?
    private var currentGrants: Set<PluginPermission> = []
    private var pending: PluginConnectionEvent?
    private var deliveryTask: Task<Void, Never>?
    private var followedReady = false
    private lazy var referenceKey: SymmetricKey = {
        let defaults = UserDefaults.standard
        let key = "plugins.location.applicationReferenceKey"
        if let stored = defaults.data(forKey: key), stored.count == 32 { return SymmetricKey(data: stored) }
        let generated = SymmetricKey(size: .bits256)
        defaults.set(generated.withUnsafeBytes { Data($0) }, forKey: key)
        return generated
    }()
    private var pendingReason: PluginConnectionEventType?
    private var scheduled = false
    private var stopping = false
    private var selectionPushPending = false
    private var pushingSelection = false
    private static let launchRuleKey = "plugins.location.requiresLaunchHere"
    /// Followed desktop applications get no network unless HopWorld opened them and their
    /// time zone and language still match the node.
    @Published private(set) var requiresLaunchHere = UserDefaults.standard.object(forKey: LocationHostBridge.launchRuleKey) as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(requiresLaunchHere, forKey: Self.launchRuleKey)
            if !isConfiguring { enforceLaunchRule() }
        }
    }
    /// Running applications that are refused right now.
    @Published private(set) var blockedApplicationRefs: Set<String> = []
    private var mismatchedApplicationRefs: Set<String> = []
    private var blockReminders: [String: pid_t] = [:]
    private var outdatedRegions: [String: (environment: LocationEnvironment, reminded: Bool)] = [:]

    init(app: AppState) {
        self.app = app
        followedApplicationRefs = []
        macLocation.onChange = { [weak self] in
            self?.objectWillChange.send()
            self?.syncBrowserSessions()
        }
        macLocation.onAction = { [weak self] action in self?.handleMacAction(action) }
        macLocation.onRecovery = { [weak self] in self?.app.plugins.hostDidRecover(Self.pluginID) }
        macLocation.onStatus = { [weak self] message in
            self?.app.logger.info("Mac 定位：" + message)
        }
        macLocation.onFailure = { [weak self] message in
            self?.app.logger.warning("Mac 定位：" + message)
            if self?.snapshot?.macPlan?.enabled == true { self?.handleMacAction(.disable) }
            self?.app.presentMessage(title: "Mac 定位", body: message, announce: true, showDialog: true)
        }
        app.plugins.adapters[Self.pluginID] = PluginManager.Adapter(
            interrupt: { [weak self] _ in await self?.macLocation.shutdown() },
            synchronize: { [weak self] in self?.schedule() },
            removed: { [weak self] in await self?.macLocation.shutdown() },
            restorationConfirmed: { [weak self] in self?.macLocation.restorationConfirmed == true })
        app.connection.$state
            .map { ($0.status, $0.currentNodeID) }
            .removeDuplicates { $0 == $1 }
            .sink { [weak self] _ in self?.schedule() }
            .store(in: &connections)

        app.connection.$locationEgress
            .sink { [weak self] _ in self?.schedule() }
            .store(in: &connections)

        app.connection.$sessionReady.combineLatest(app.connection.$captureCleanupFailed)
            .removeDuplicates { $0 == $1 }
            .sink { [weak self] _ in self?.schedule() }
            .store(in: &connections)

        app.$settings
            .map { ($0.connectionCaptureMode, $0.proxyApplications, $0.applicationNodePolicies) }
            .removeDuplicates { $0 == $1 }
            .sink { [weak self] _ in self?.schedule() }
            .store(in: &connections)

        app.connection.applicationRoutes.$statuses
            .map { $0.mapValues(IndependentRoute.init) }
            .removeDuplicates()
            .sink { [weak self] _ in self?.schedule() }
            .store(in: &connections)

        app.connection.applicationRoutes.$sharedStatuses
            .map { $0.mapValues(\.phase) }
            .removeDuplicates()
            .sink { [weak self] _ in self?.schedule() }
            .store(in: &connections)

        app.$applicationProxyDraft
            .removeDuplicates()
            .sink { [weak self] _ in self?.schedule() }
            .store(in: &connections)

        app.plugins.$records.combineLatest(app.plugins.$runningIDs, app.plugins.$phases)
            .map { records, running, phases in
                let id = Self.pluginID
                return (records[id]?.current.directory, records[id]?.grants, running.contains(id), phases[id])
            }
            .removeDuplicates { $0 == $1 }
            .sink { [weak self] _ in self?.schedule() }
            .store(in: &connections)

        Timer.publish(every: 5, on: .main, in: .common).autoconnect()
            .sink { [weak self] _ in
                self?.syncMacLocation(heartbeat: true)
                self?.renewExpiringPlans()
                self?.enforceLaunchRule()
                self?.remindOutdatedApplications()
            }
            .store(in: &connections)

        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            NSWorkspace.shared.notificationCenter.publisher(for: name)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.enforceLaunchRule() }
                .store(in: &connections)
        }
        app.applicationLauncher.willOpen = { [weak self] in
            guard let self, self.requiresLaunchHere else { return }
            self.enforceLaunchRule()
            // The core reloads the list about 0.1 s after it changes.
            try? await Task.sleep(for: .milliseconds(400))
        }
    }

    /// Web pages in browsers are synchronized separately. Command line tools have no Dock launch.
    private func isDesktopApplication(_ choice: Choice) -> Bool {
        choice.path.lowercased().hasSuffix(".app") && browserSessions[choice.id] == nil
            && snapshot?.browserPlan?.supports(applicationPath: choice.path) != true
            && Bundle(path: choice.path)?.bundleIdentifier != SafariLocationExchange.bundleID
    }

    func hasRegionMismatch(_ choice: Choice) -> Bool { mismatchedApplicationRefs.contains(choice.id) }

    private func enforceLaunchRule() {
        var refused: [Choice] = []
        if requiresLaunchHere, !stopping, snapshot?.location?.followsApplication == true {
            let launcher = app.applicationLauncher
            let followed = (readout?.choices ?? []).filter { followedApplicationRefs.contains($0.id) && isDesktopApplication($0) }
            mismatchedApplicationRefs = Set(followed.filter { choice in
                let environment = environment(for: choice)
                switch launcher.status(path: choice.path, environment: environment) {
                case .ready, .launching: return false
                case .needsRestart: return true
                // Until the node's region is confirmed, a reconnect must not restore the network.
                case .alreadyRunning, .launched: return environment == nil && mismatchedApplicationRefs.contains(choice.id)
                }
            }.map(\.id))
            refused = followed.filter { mismatchedApplicationRefs.contains($0.id) || !launcher.isOpenedHere(path: $0.path) }
        } else {
            mismatchedApplicationRefs = []
        }
        app.connection.blockApplications(patterns: refused
            .compactMap { choice in app.settings.proxyApplications.first { $0.path == choice.path } }
            .flatMap(\.pathRegexes).sorted())
        let effective = app.connection.effectiveCaptureMode == .applications
        let running = effective ? refused.compactMap { choice in
            ApplicationLauncher.runningApplication(path: choice.path).map { (choice: choice, pid: $0.processIdentifier) }
        } : []
        let ids = Set(running.map(\.choice.id))
        if ids != blockedApplicationRefs { blockedApplicationRefs = ids }
        // Once per launch, or again after the application was allowed in between.
        let refusedIDs = Set(refused.map(\.id))
        blockReminders = blockReminders.filter { refusedIDs.contains($0.key) }
        let due = running.filter { blockReminders[$0.choice.id] != $0.pid }
        guard !due.isEmpty else { return }
        for item in due { blockReminders[item.choice.id] = item.pid }
        func names(_ items: [(choice: Choice, pid: pid_t)]) -> String { items.map(\.choice.name).joined(separator: "、") }
        let outdated = due.filter { mismatchedApplicationRefs.contains($0.choice.id) }
        let elsewhere = due.filter { !mismatchedApplicationRefs.contains($0.choice.id) }
        let reasons = (outdated.isEmpty ? [] : ["\(names(outdated)) 的时区或语言与当前节点不一致"])
            + (elsewhere.isEmpty ? [] : ["\(names(elsewhere)) 不是从跃界打开的"])
        remind(title: "已暂停 \(names(due)) 联网",
               body: reasons.joined(separator: "。") + "。请先保存内容，再到「虚拟定位」选择对应应用，在详情里点「重新打开…」恢复联网。",
               identifier: "location.blockedLaunch")
    }

    private func remind(title: String, body: String, identifier: String) {
        app.presentMessage(title: title, body: body, announce: true, showDialog: true, dismissAfter: .seconds(8))
        // The in-app message is invisible while another application is in front.
        Task {
            let center = UNUserNotificationCenter.current()
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            try? await center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
        }
    }

    /// Desktop applications read the time zone and language only at launch. Polling also catches
    /// applications opened from the Dock.
    private func remindOutdatedApplications() {
        guard snapshot?.location?.followsApplication == true, let readout else { return }
        var due: [(name: String, environment: LocationEnvironment)] = []
        for choice in readout.choices where followedApplicationRefs.contains(choice.id) {
            guard isDesktopApplication(choice), !blockedApplicationRefs.contains(choice.id),
                  let environment = environment(for: choice) else { continue }
            guard app.applicationLauncher.status(path: choice.path, environment: environment) == .needsRestart else {
                outdatedRegions[choice.id] = nil
                continue
            }
            // Two checks in a row, so a node switch in progress does not trigger a reminder.
            guard let known = outdatedRegions[choice.id], known.environment == environment else {
                outdatedRegions[choice.id] = (environment, false)
                continue
            }
            guard !known.reminded else { continue }
            outdatedRegions[choice.id] = (environment, true)
            due.append((choice.name, environment))
        }
        guard !due.isEmpty else { return }
        let title = due.map(\.name).joined(separator: "、") + " 需要重新打开"
        let targets = due.map { "\($0.name) 应为 \($0.environment.timeZoneID)、\($0.environment.languageTag)" }
        let body = "时区或语言与当前节点不一致：" + targets.joined(separator: "；")
            + "。请到「虚拟定位」选择对应应用，在详情里点「重新打开…」。"
        remind(title: title, body: body, identifier: "location.outdatedRegion")
    }

    /// Restore the follow selection before the first automatic TUN configuration is built.
    func prepareForAutomaticConnection() async {
        rebuild(nil)
        await loadingSnapshot?.value
    }

    func invalidateEgress(_ reason: PluginConnectionEventType) {
        if fixedMac == nil, macLocation.isEnabled, macLocation.target != nil {
            macLocation.onStatus?(reason == .systemWake
                ? "Mac 已唤醒，正在重新核对主节点出口"
                : "网络路径已变化，正在重新核对主节点出口")
        }
        app.connection.invalidateLocationEgress()
        if fixedMac == nil { macLocation.update(target: nil, conflicts: []) }
        if !macLocation.usesSystemLocation {
            // Explicit invalidation must withdraw even a still-cached independent route.
            let fixed = fixedBrowserChoices.filter { fixedPosition(for: $0) != nil }
            if !fixed.contains(where: { safariPlan?.supports(applicationPath: $0.path) == true }) {
                safariLocation.withdrawFix()
            }
            for (id, session) in browserSessions where !fixed.contains(where: { $0.id == id }) {
                session.update(command: nil, expiresAt: nil, proxyPort: nil)
            }
        }
        schedule(reason)
    }

    var followSettings: LocationFollowDraft? {
        guard !stopping, followedReady, let service = currentService,
              app.plugins.activeToken(Self.pluginID) == service,
              let record = app.plugins.records[Self.pluginID],
              record.grants.intersection(record.current.manifest.permissions) == currentGrants,
              currentGrants.isSuperset(of: [.connectionEvents, .egress]),
              let snapshot, let location = snapshot.location else { return nil }
        return LocationFollowDraft(references: followedApplicationRefs,
                                   enabled: location.followsApplication && !followedApplicationRefs.isEmpty,
                                   requiresLaunchHere: requiresLaunchHere,
                                   source: .init(service: service, revision: snapshot.revision, grants: currentGrants))
    }

    private var availableFollowReferences: Set<String> {
        let saved = Set(app.settings.proxyApplications.map(\.path))
        return Set((readout?.choices ?? []).compactMap { choice in
            saved.contains(choice.path) && FileManager.default.fileExists(atPath: choice.path) ? choice.id : nil
        })
    }

    func saveFollowSettings(_ draft: LocationFollowDraft, replacing original: LocationFollowDraft) async -> Bool {
        guard !isConfiguring, !pushingSelection, !selectionPushPending,
              draft.canReplace(original, current: followSettings, available: availableFollowReferences) else { return false }
        let selection = draft.selection
        if selection == original.selection, selection.matches(snapshot?.location) {
            // The launch rule is local. A change to it alone needs no plugin write or reconnect.
            if draft.requiresLaunchHere != requiresLaunchHere { requiresLaunchHere = draft.requiresLaunchHere }
            return true
        }
        return await applyConfiguration(selection.patch, follow: (original, draft))
    }

    /// Ask the service for fresh leases. A host timer can never extend a coordinate's lifetime.
    private func renewExpiringPlans() {
        guard !stopping, !renewingPlans, !isConfiguring, !previewingMacLocation, !macLocation.awaitingPlugin,
              let service = currentService, let before = snapshot, let live = readout?.connection,
              before.location?.matches(live) == true else { return }
        let browser = before.browserPlan?.fixed.values.contains { $0.expiresAt.timeIntervalSinceNow < 25 } == true
        let fixed = fixedMac != nil && (before.macPlan?.expiresAt?.timeIntervalSinceNow ?? 0) < 55
        let evidence = before.location?.independent.values.contains {
            $0.expiresAt.map { $0 <= .now } == true
        } == true || before.location?.targetExpiresAt.map { $0 <= .now } == true
        guard browser || fixed || evidence else { return }
        renewingPlans = true
        Task { [weak self] in
            guard let self else { return }
            defer { self.renewingPlans = false }
            guard let next = try? await self.app.plugins.snapshot(Self.pluginID),
                  self.app.plugins.activeToken(Self.pluginID) == service, !self.stopping,
                  self.snapshot?.revision == next.revision, self.sequence == live.sequence,
                  next.location?.matches(live) == true else { return }
            self.snapshot = next
            self.syncMacLocation(receivedReply: true)
        }
    }

    func setFixedPosition(_ position: FixedLocationPosition?, for selection: FixedLocationSelection,
                          restoreFirst: Bool) async -> FixedLocationWriteResult {
        guard let service = currentService, let snapshot, !selection.items.isEmpty,
              selection.items.allSatisfy(\.isInstalled) else { return .init(succeeded: false) }
        let changes = selection.changes(to: position, mac: fixedMac, browsers: snapshot.fixedBrowsers)
        let browsers = Set(changes).subtracting(["mac"])
        guard browsers.isSubset(of: FixedLocationPosition.browserIDs),
              position == nil || browsers.isEmpty || currentGrants.contains(.browserTest) else { return .init(succeeded: false) }
        guard !changes.isEmpty else { return .init(succeeded: true) }
        guard supportsFixedLocation, position?.valid != false, !isConfiguring, !stopping,
              app.plugins.activeToken(Self.pluginID) == service else { return .init(succeeded: false) }
        if changes.contains("mac") {
            guard !macLocation.awaitingPlugin, !previewingMacLocation, macLocation.dialog == nil else {
                return .init(succeeded: false)
            }
            if restoreFirst {
                guard supportsMacLocation, [.active, .waiting].contains(macLocation.phase),
                      currentGrants.isSuperset(of: [.connectionEvents, .egress]), let plugin = handleMacAction(.disable)
                      else { return .init(succeeded: false) }
                let restored = await macLocation.waitForRestoration()
                let accepted = await plugin.value
                guard restored, accepted, self.snapshot?.macPlan?.enabled == false else { return .init(succeeded: false) }
            }
            guard macLocation.phase == .off, !macLocation.awaitingPlugin, !previewingMacLocation,
                  position == nil || currentGrants.isSuperset(of: [.connectionEvents, .egress]) else {
                return .init(succeeded: false)
            }
        }
        guard !stopping, currentService == service, app.plugins.activeToken(Self.pluginID) == service,
              selection.items.allSatisfy(\.isInstalled), self.snapshot?.fixedBrowsers == snapshot.fixedBrowsers,
              position == nil || browsers.isEmpty || currentGrants.contains(.browserTest) else { return .init(succeeded: false) }
        let ok = await applyConfiguration(FixedLocationWriteResult.patch(changes, position: position))
        return .init(succeeded: ok, completed: ok ? changes : [])
    }

    @discardableResult
    private func applyConfiguration(_ patch: [String: String],
                                    follow: (original: LocationFollowDraft, draft: LocationFollowDraft)? = nil) async -> Bool {
        guard let service = currentService, let snapshot, !isConfiguring else { return false }
        isConfiguring = true
        defer {
            isConfiguring = false
            pushSelectionIfNeeded()
        }
        do {
            let new = try await app.plugins.configure(Self.pluginID, patch: patch, revision: snapshot.revision)
            guard currentService == service, app.plugins.runningToken(Self.pluginID) == service else { return false }
            if let identifiers = patch["fixedApps"]?.components(separatedBy: ",") {
                let fixed = FixedLocationPosition(latitude: patch["latitude"] ?? "", longitude: patch["longitude"] ?? "")
                guard identifiers.allSatisfy({ id in
                    id == "mac" ? new.macPlan != nil && new.macPlan?.fixed == fixed : new.fixedBrowsers[id] == fixed
                }) else { throw PluginFailure(.invalidArgument) }
                if identifiers.contains("mac") { fixedMac = fixed }
            }
            // Commit both the host list and the network policy only after the service accepts the edit.
            if let (original, draft) = follow {
                guard draft.canReplace(original, current: followSettings, available: availableFollowReferences) else { return false }
                let selection = draft.selection
                guard new.revision > snapshot.revision, selection.matches(new.location) else {
                    throw PluginFailure(.invalidArgument)
                }
                followedApplicationRefs = selection.references
                if draft.requiresLaunchHere != requiresLaunchHere { requiresLaunchHere = draft.requiresLaunchHere }
            }
            self.snapshot = new
            error = nil
            rebuild(.routePolicyChanged)
            if let follow, follow.original.protectedReferences != follow.draft.protectedReferences {
                await app.reapplyApplicationProtection()
            }
            return true
        } catch {
            guard currentService == service else { return false }
            self.error = error as? PluginFailure ?? PluginFailure(.internalError, retryable: true)
            if self.error?.code == .revisionConflict {
                let current = try? await app.plugins.snapshot(Self.pluginID)
                if currentService == service {
                    self.snapshot = current
                    rebuild(.routePolicyChanged)
                }
            }
            return false
        }
    }

    func hostStopping() async {
        stopping = true
        syncBrowserSessions()
        await macLocation.shutdown()
        pending = nil
        guard currentService != nil, currentGrants.contains(.connectionEvents),
              let connection = readout?.connection else { return }
        sequence += 1
        let snapshot = PluginConnectionSnapshot(sessionId: connection.sessionId, generation: connection.generation,
            sequence: sequence, connectionState: connection.connectionState, routeScope: .unknown,
            opaqueNodeId: nil, routePolicyRevision: connection.routePolicyRevision, observedAt: .now,
            supportedFamilies: [], observations: [])
        _ = try? await app.plugins.deliver(PluginConnectionEvent(type: .hostStopping, payload: snapshot), id: Self.pluginID)
    }

    private func schedule(_ reason: PluginConnectionEventType? = nil) {
        if let reason { pendingReason = reason }
        guard !scheduled else { return }
        scheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.scheduled = false
            let reason = self.pendingReason
            self.pendingReason = nil
            self.rebuild(reason)
        }
    }

    private func rebuild(_ reason: PluginConnectionEventType?) {
        guard !stopping else { return }
        let manager = app.plugins
        let id = Self.pluginID
        guard let record = manager.records[id] else {
            macLocation.setPluginReady(false, enabled: false)
            previewingMacLocation = false
            macLocation.awaitingPlugin = false
            macLocation.disable()
            macLocation.update(target: nil, conflicts: [])
            app.connection.requestedLocationPaths = []
            if readout != nil { readout = nil }
            if snapshot != nil { snapshot = nil }
            if error != nil { error = nil }
            currentService = nil
            fixedMac = nil
            loadingSnapshot = nil
            currentGrants = []
            pending = nil
            syncBrowserSessions()
            return
        }
        let service = manager.runningIDs.contains(id) ? manager.runningToken(id) : nil
        if currentService != service {
            previewingMacLocation = false
            macLocation.awaitingPlugin = false
            macLocation.disable()
            macLocation.update(target: nil, conflicts: [])
            followedApplicationRefs = []
            followedReady = false
            selectionPushPending = false
            currentService = service
            fixedMac = nil
            snapshot = nil
            pending = nil
            error = nil
            loadingSnapshot = nil
            if let service {
                loadingSnapshot = Task { [weak self] in
                    do {
                        let initial = try await manager.snapshot(id)
                        guard let self, self.currentService == service else { return }
                        guard let config = initial.location else { throw PluginFailure(.missingCapability) }
                        self.followedApplicationRefs = config.applicationRefs
                        self.followedReady = true
                        self.snapshot = initial
                        self.rebuild(.routePolicyChanged)
                    } catch {
                        guard let self, self.currentService == service else { return }
                        self.error = error as? PluginFailure ?? PluginFailure(.internalError, retryable: true)
                    }
                }
            }
        }

        let grants = record.grants.intersection(record.current.manifest.permissions)
        let permissionsChanged = currentGrants != grants
        currentGrants = grants
        macLocation.setPluginReady(service != nil && manager.activeToken(id) == service && supportsMacLocation
                                   && grants.isSuperset(of: [.connectionEvents, .egress]), enabled: record.enabled == true)
        let connection = app.connection
        let live = connection.state
        let settings = connection.applicationHealthSettings
        let mode = connection.effectiveCaptureMode
        let status: ConnectionStatus = live.status == .connected && mode == nil ? .error : live.status
        let identity = ConnectionFingerprint(marker: connection.locationSessionMarker, node: live.currentNodeID,
                                             status: status, ready: connection.sessionReady,
                                             cleanupFailed: connection.captureCleanupFailed)
        let previous = fingerprint
        let replaced = previous?.marker != identity.marker
        if replaced || (previous?.status == .connected && status != .connected) {
            generation += 1
            sessionId = UUID()
            warnedClaudeRegions.removeAll()
        }
        fingerprint = identity

        let appliedRoutes = mode == .applications ? connection.locationProcessRoutes : nil
        let currentPolicy = Policy(mode: mode, routing: mode == nil ? nil : settings?.routingMode,
                                   rules: mode == nil ? nil : settings?.routingRules,
                                   applications: mode == .applications ? Set(settings?.proxyApplications ?? []) : [],
                                   locationPaths: appliedRoutes?.locationPaths ?? [])
        let policyChanged = policy != currentPolicy
        if policyChanged { policyRevision += 1 }
        policy = currentPolicy
        let scope = PluginRouteScope.scope(status: status, mode: mode, routing: currentPolicy.routing)
        let mayReadEgress = grants.contains(.connectionEvents) && grants.contains(.egress)
        let observations = status == .connected && app.networkAvailable && mayReadEgress ? connection.locationEgress : []
        let saved = app.settings.proxyApplications
        let draft = app.applicationProxyDraft
        // Only the anonymous references acknowledged by the service can enter routing.
        // 已卸载的应用不再出现在可选名单里，跟随选择随后丢掉它。
        let choices = saved.compactMap { application -> Choice? in
            guard FileManager.default.fileExists(atPath: application.path) else { return nil }
            return Choice(id: opaque(application), name: application.name, path: application.path)
        }
        if followedReady {
            let kept = LocationRouteEvidence.retainedFollowedApplications(followedApplicationRefs, available: choices.map(\.id))
            if kept != followedApplicationRefs {
                followedApplicationRefs = kept
                selectionPushPending = true
            }
        }
        let following = service != nil && mayReadEgress && snapshot?.location?.followsApplication == true
        let requestedPaths = following ? Set(choices.filter { followedApplicationRefs.contains($0.id) }.map(\.path)) : []
        connection.requestedLocationPaths = requestedPaths
        // Use the running policies while connected. Saved ones can be waiting for a reconnect.
        let nodePolicies = mode == .applications ? settings ?? app.settings : app.settings
        let routeStatuses = connection.applicationRoutes.statuses
        let independent = nodePolicies.connectionCaptureMode == .applications
            ? choices.filter { nodePolicies.applicationPolicy($0.path).selection != .main } : []
        let independentIDs = Set(independent.map(\.id))
        let pool = saved + Array(currentPolicy.applications) + (draft ?? [])
        let judgments: [String: PluginApplicationRoute.Judgment] = Dictionary(uniqueKeysWithValues: Set(followedApplicationRefs).map { id in
            guard let selected = pool.first(where: { opaque($0) == id }) else { return (id, .unrecognized) }
            let judgment = LocationRouteEvidence.judgment(
                selection: id, executable: executable(selected),
                saved: saved.contains { $0.path == selected.path },
                draft: draft.map { $0.contains { $0.path == selected.path } },
                status: status, mode: mode, routing: currentPolicy.routing,
                processRoutes: appliedRoutes, requiredLocationPath: following ? selected.path : nil
            )
            // The TUN rule can match while the application's own forwarder is not running.
            let independent = independentIDs.contains(id)
            let route = independent ? routeStatuses[selected.path] : connection.applicationRoutes.sharedStatuses[selected.path]
            if judgment == .matched, independent || (mode == .applications && selected.isClaude), route?.isRunning != true {
                return (id, route?.phase == .paused ? .unavailable : .pendingCapture)
            }
            return (id, judgment)
        })
        // The service resolves the main node's exit, so only applications on that node count here.
        let mainJudgments = judgments.filter { !independentIDs.contains($0.key) }
        let reference = followedApplicationRefs.first(where: { mainJudgments[$0] == .matched })
            ?? followedApplicationRefs.first(where: { mainJudgments[$0] != nil })
        let judgment = LocationRouteEvidence.combinedJudgment(of: Array(mainJudgments.values), hasSelection: !mainJudgments.isEmpty)
        let eventType: PluginConnectionEventType
        if status == .connecting, replaced || previous?.status != .connecting {
            switchPending = switchPending || previous?.status == .connected
            eventType = switchPending ? .nodeSwitchStarting : .connectionStarting
        } else if status == .connected, previous?.status != .connected || replaced {
            eventType = switchPending ? .nodeSwitchCommitted : .connectionEstablished
            switchPending = false
        } else if status == .error, previous?.status != .error {
            eventType = .connectionLost
        } else if status == .disconnecting || status == .disconnected {
            eventType = .connectionDisconnected
            switchPending = false
        } else if permissionsChanged {
            eventType = .permissionChanged
        } else if let reason {
            eventType = reason
        } else if policyChanged {
            eventType = .routePolicyChanged
        } else {
            eventType = .egressObserved
        }

        sequence += 1
        let connectionSnapshot = PluginConnectionSnapshot(sessionId: sessionId, generation: generation, sequence: sequence,
                                                          connectionState: status.rawValue, routeScope: scope,
                                                          opaqueNodeId: live.currentNodeID, routePolicyRevision: policyRevision,
                                                          observedAt: .now,
                                                          supportedFamilies: mode?.usesTun == true
                                                              ? ["IPv4", "IPv6"] : observations.map(\.family),
                                                          observations: observations)
        let route = PluginApplicationRoute(applicationRef: reference, captureMode: mode?.rawValue, judgment: judgment,
                                           observationIds: following && judgment == .matched && scope == .explicitProxyRoute
                                               ? observations.map(\.id) : [],
                                           sessionId: sessionId, generation: generation, routePolicyRevision: policyRevision)
        let preservesTarget = reason == nil && eventType == .egressObserved && previous == identity
            && readout?.connection.canKeepBrowserTarget(during: connectionSnapshot) == true
        let previousRoutes = readout?.independentLocations
        var samples: [PluginRegionContext.Sample] = []
        let independentLocations = Dictionary(uniqueKeysWithValues: independent.map { choice in
            let own = status == .connected ? routeStatuses[choice.path] : nil
            let exits = app.networkAvailable && mayReadEgress && own?.isRunning == true ? own?.egress ?? [] : []
            let snapshot = PluginConnectionSnapshot(sessionId: sessionId, generation: generation, sequence: sequence,
                connectionState: status.rawValue, routeScope: scope, opaqueNodeId: own?.nodeID,
                routePolicyRevision: policyRevision, observedAt: .now, supportedFamilies: ["IPv4", "IPv6"], observations: exits)
            let zones = own?.egressTimeZones ?? [:]
            if following, judgments[choice.id] == .matched, scope == .explicitProxyRoute {
                for exit in exits where LocationRouteEvidence.family(of: exit.ip) == exit.family {
                    samples.append(.init(id: exit.id, applicationRef: choice.id, countryCode: exit.countryCode,
                        timeZone: zones[exit.id], latitude: exit.latitude, longitude: exit.longitude, observedAt: exit.observedAt,
                        family: exit.family, country: exit.country, region: exit.region, city: exit.city))
                }
            }
            return (choice.id, ApplicationLocation(connection: snapshot, state: nil, timeZones: zones, usesIndependentNode: true))
        })
        let unchanged = Set(independentLocations.compactMap { key, location -> String? in
            guard let old = previousRoutes?[key], old.connection.canKeepBrowserTarget(during: location.connection),
                  old.timeZones == location.timeZones else { return nil }
            return key
        })
        readout = Readout(connection: connectionSnapshot, application: route,
                          applicationJudgments: judgments, independentLocations: independentLocations, choices: choices.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending },
                          hasUnsavedApplications: draft != nil,
                          savedListPending: app.settings.connectionCaptureMode == .applications
                              && (mode != .applications || Set(saved) != currentPolicy.applications),
                          protectionActive: !currentPolicy.locationPaths.isEmpty,
                          protectionChangePending: mode == .applications &&
                              requestedPaths != currentPolicy.locationPaths)
        if macLocation.isEnabled || !mayReadEgress || !connection.sessionReady || !app.networkAvailable
            || !supportsMacLocation || previous != identity || readout?.connection.observations.isEmpty == true {
            syncMacLocation()
        }
        syncBrowserSessions(preservingTarget: preservesTarget, preservingIndependent: unchanged)
        enforceLaunchRule()
        pushSelectionIfNeeded()
        guard service != nil, manager.phases[id] == nil, grants.contains(.connectionEvents) else { return }
        if scope == .defaultTunnel || (scope == .explicitProxyRoute && mode == .applications) {
            let followsClaude = !observations.isEmpty && choices.contains { choice in
                followedApplicationRefs.contains(choice.id) && !independentIDs.contains(choice.id)
                    && (scope == .defaultTunnel || judgments[choice.id] == .matched)
                    && Bundle(path: choice.path)?.bundleIdentifier == "com.anthropic.claudefordesktop"
            }
            if followsClaude { warnForClaudeRegion(observations) }
        }
        let routeSamples = samples
        var regions: PluginRegionContext?
        if supportsMacLocation, mayReadEgress {
            let ids = Set(observations.map(\.id))
            let comparing = previewingMacLocation || macLocation.isEnabled
            let samples = comparing
                ? MacLocationTarget.samples(apps: ids.isEmpty && fixedMac == nil ? [] : independentMacApps, routes: routeStatuses, reference: opaque) : nil
            regions = PluginRegionContext(mainTimeZones: connection.locationTimeZones.filter { ids.contains($0.key) },
                                          independent: samples, routes: routeSamples)
        }
        pending = PluginConnectionEvent(type: eventType, payload: connectionSnapshot, applicationRoute: route,
                                        regionContext: regions)
        submittedRegionIDs = Set(regions?.independent?.map(\.id) ?? [])
        deliverPending()
    }

    /// Commit the full filtered list in one revision.
    private func pushSelectionIfNeeded() {
        guard selectionPushPending, !pushingSelection, !isConfiguring,
              currentService != nil, snapshot?.location != nil else { return }
        let ids = followedApplicationRefs
        let selection = LocationFollowSelection(references: ids, enabled: snapshot?.location?.followsApplication == true)
        guard !selection.matches(snapshot?.location) else {
            selectionPushPending = false
            return
        }
        selectionPushPending = false
        pushingSelection = true
        Task { [weak self] in
            await self?.applyConfiguration(selection.patch)
            guard let self else { return }
            self.pushingSelection = false
            if self.followedApplicationRefs != ids {
                self.selectionPushPending = true
                self.pushSelectionIfNeeded()
            }
        }
    }

    private func warnForClaudeRegion(_ observations: [PluginEgress]) {
        let regions = ClaudeRegionPolicy.unsupportedRegions(in: observations)
        guard !regions.isEmpty else { return }
        guard warnedClaudeRegions.insert(regions.joined(separator: ",")).inserted else { return }
        let names = regions.map { Locale(identifier: "zh_CN").localizedString(forRegionCode: $0) ?? $0 }
        app.presentMessage(title: "Claude 可能无法使用",
                           body: "当前节点观测到的出口地区（\(names.joined(separator: "、"))）未列入 Claude 服务范围。",
                           announce: true, showDialog: true, helpURL: ClaudeRegionPolicy.url, dismissAfter: .seconds(5))
    }

    private func deliverPending() {
        guard deliveryTask == nil else { return }
        deliveryTask = Task { [weak self] in
            guard let self else { return }
            defer { self.deliveryTask = nil }
            while let event = self.pending, let token = self.currentService {
                self.pending = nil
                do {
                    let result = try await self.app.plugins.deliver(event, id: Self.pluginID)
                    guard token == self.currentService, self.sequence == event.sequence,
                          let result, result.revision >= (self.snapshot?.revision ?? 0) else { continue }
                    self.snapshot = result
                    self.syncMacLocation(receivedReply: true)
                    self.error = nil
                } catch {
                    guard token == self.currentService, self.sequence == event.sequence else { continue }
                    self.macRenewal = nil
                    if self.fixedMac == nil { self.macLocation.update(target: nil, conflicts: []) }
                    self.previewingMacLocation = false
                    self.macLocation.awaitingPlugin = false
                    let failure = error as? PluginFailure ?? PluginFailure(.internalError, retryable: true)
                    if failure.code != .busy && failure.code != .staleGeneration && failure.code != .permissionDenied {
                        self.error = failure
                    }
                }
            }
        }
    }

    /// The application's own node when it has one, otherwise the target resolved by the service for the main node.
    func location(for choice: Choice) -> ApplicationLocation? {
        guard let readout else { return nil }
        if let own = readout.independentLocations[choice.id] {
            let state = snapshot?.location?.resolved(choice.id, connection: own.connection)
            return ApplicationLocation(connection: own.connection, state: state, timeZones: own.timeZones, usesIndependentNode: true)
        }
        let state = snapshot?.location
        let current = state?.matches(readout.connection) == true
        return ApplicationLocation(connection: readout.connection, state: current ? state : nil,
                                   timeZones: app.connection.locationTimeZones, usesIndependentNode: false)
    }

    /// The readout can lag behind a route that has just switched or refreshed.
    private func isCurrent(_ location: ApplicationLocation, path: String) -> Bool {
        guard location.usesIndependentNode else {
            return app.connection.locationEgress == location.connection.observations
        }
        guard let status = app.connection.applicationRoutes.statuses[path], status.isRunning else { return false }
        return status.nodeID == location.connection.opaqueNodeId && status.egress == location.connection.observations
    }

    func environment(for choice: Choice, now: Date = .now) -> LocationEnvironment? {
        guard !stopping, let currentService, pendingReason == nil, app.networkAvailable,
              app.plugins.runningToken(Self.pluginID) == currentService, app.plugins.phases[Self.pluginID] == nil,
              let record = app.plugins.records[Self.pluginID],
              record.grants.intersection(record.current.manifest.permissions).isSuperset(of: [.connectionEvents, .egress]),
              let readout, readout.protectionActive, app.connection.sessionReady,
              app.connection.locationSessionMarker == fingerprint?.marker,
              app.connection.effectiveCaptureMode == .applications,
              followedApplicationRefs.contains(choice.id), readout.choices.contains(choice),
              readout.applicationJudgments[choice.id] == .matched,
              app.connection.locationProcessRoutes?.locationPaths.contains(choice.path) == true,
              let location = location(for: choice), isCurrent(location, path: choice.path) else { return nil }
        return LocationEnvironment.resolve(location.state, connection: location.connection,
                                           timeZones: location.timeZones, now: now)
    }

    /// Applications can be opened together only when they use the same node, exit and region.
    func sharesTarget(_ a: Choice, _ b: Choice, now: Date = .now) -> Bool {
        guard let first = location(for: a), let second = location(for: b),
              first.usesIndependentNode == second.usesIndependentNode,
              first.connection.opaqueNodeId == second.connection.opaqueNodeId,
              let ip = first.state?.target?.ip, ip == second.state?.target?.ip,
              let region = environment(for: a, now: now) else { return false }
        return environment(for: b, now: now) == region
    }

    /// Region data is optional input to the host. The plugin never owns
    /// application launches or receives system filter / proxy settings.
    func follows(path: String) -> Bool {
        guard currentService != nil, snapshot?.location?.followsApplication == true,
              let choice = readout?.choices.first(where: { $0.path == path }) else { return false }
        return followedApplicationRefs.contains(choice.id)
    }

    func regionForLaunch(paths: [String]) -> (ip: String, environment: LocationEnvironment)? {
        let choices = paths.compactMap { path in readout?.choices.first { $0.path == path } }
        guard !isConfiguring, choices.count == paths.count, let first = choices.first,
              let environment = environment(for: first), let ip = location(for: first)?.state?.target?.ip,
              choices.allSatisfy({ sharesTarget(first, $0) }) else { return nil }
        return (ip, environment)
    }

    var safariPlan: PluginSafariPlan? { snapshot?.safariPlan }

    private var independentMacApps: [ProxyApplication] {
        guard app.connection.effectiveCaptureMode == .applications,
              let settings = app.connection.applicationHealthSettings else { return [] }
        return settings.proxyApplications.filter { settings.applicationPolicy($0.path).selection != .main }
    }

    /// Report only the running session's evidence. Never re-probe routes or send
    /// Core Location readings to the service as part of this check.
    func checkMeasurement(_ measurement: LocationMeasurement) async -> LocationMeasurement.Verdict {
        guard let token = currentService, let plan = snapshot?.macPlan, plan.enabled,
              macLocation.phase == .active, macLocation.usesSystemLocation,
              measurement.isCurrent(for: LocationCheckTarget(macLocation.target, applied: macLocation.applied, now: .now), now: .now),
              let reply = try? await app.plugins.evaluate(Self.pluginID,
                inputs: measurement.inputs(session: plan.sessionId)),
              currentService == token, snapshot?.macPlan?.sessionId == plan.sessionId, macLocation.phase == .active,
              measurement.isCurrent(for: LocationCheckTarget(macLocation.target, applied: macLocation.applied, now: .now), now: .now)
        else { return .unavailable }
        return LocationMeasurement.Verdict(rawValue: reply) ?? .unavailable
    }

    func locationCheckSummary(at now: Date) -> (main: String, independent: String, conflicts: [MacLocationTarget.Conflict]) {
        let connection = app.connection
        let main: String
        if let live = verifiedMainConnection, live.connectionState == "connected" {
            let zones = connection.locationTimeZones
            let plan = snapshot?.macPlan
            if let plan, plan.matches(live), let deadline = plan.mainExpiresAt, deadline > now,
               let exit = live.observations.first(where: { $0.id == plan.mainObservationId }) {
                main = MacLocationTarget.areaName(exit, zone: zones[exit.id])
            } else {
                main = plan?.matches(live) == true && plan?.mainStatus == .ambiguous ? "出口地区有冲突" : "等待有效出口"
            }
        } else {
            main = connection.state.status == .connected ? "等待有效出口" : "未连接"
        }
        let apps = independentMacApps
        guard !apps.isEmpty else { return (main, "当前无独立线路", []) }
        guard macLocation.phase == .active, let target = macLocation.target,
              LocationCheckTarget(target, applied: macLocation.applied, now: now) != nil,
              !scheduled, let live = verifiedMainConnection, let plan = snapshot?.macPlan,
              plan.enabled, plan.matches(live) else { return (main, "\(apps.count) 个应用未验证", []) }
        let routes = connection.applicationRoutes.statuses
        let samples = MacLocationTarget.samples(apps: apps, routes: routes, reference: opaque)
        let report = LocationRouteCheck(samples: samples, submitted: submittedRegionIDs,
                                        differences: Set(plan.differences), now: now)
        let conflicts = target.conflicts(ids: report.conflictIDs, apps: apps, routes: routes, now: now)
        return (main, report.summary(total: apps.count), conflicts)
    }

    @discardableResult
    private func handleMacAction(_ action: MacLocationController.Action) -> Task<Bool, Never>? {
        switch action {
        case .preview:
            guard supportsMacLocation, macLocation.target != nil, !macLocation.awaitingPlugin else { return nil }
            previewingMacLocation = true
            macLocation.awaitingPlugin = true
            schedule()
            return nil
        case .cancel:
            previewingMacLocation = false
            macLocation.dialog = nil
            macLocation.awaitingPlugin = false
            schedule()
            return nil
        case .disable:
            // Restoration is unconditional, even when the service cannot answer.
            previewingMacLocation = false
            let canReuse = !stopping && macLocation.canStart && currentService != nil
                && app.plugins.runningToken(Self.pluginID) == currentService
            macLocation.disable(keepingAuthorization: canReuse)
        case .enable, .acknowledge:
            guard !macLocation.awaitingPlugin else { return nil }
        }
        guard let service = currentService, supportsMacLocation else { return nil }
        if action == .acknowledge, macLocation.target == nil || macLocation.conflicts.isEmpty {
            macLocation.dialog = nil
            return nil
        }
        let approved = macLocation.target
        let presented = snapshot?.macPlan
        macLocation.awaitingPlugin = true
        return Task { [weak self] in
            guard let self else { return false }
            defer {
                if self.currentService == service { self.macLocation.awaitingPlugin = false }
            }
            do {
                while self.isConfiguring && self.currentService == service && !self.stopping {
                    try await Task.sleep(for: .milliseconds(20))
                }
                guard !self.stopping, self.currentService == service, let snapshot = self.snapshot else { return false }
                self.isConfiguring = true
                defer { self.isConfiguring = false; self.pushSelectionIfNeeded() }
                var patch = ["macLocation": "off"]
                if action != .disable {
                    guard let presented, let live = self.readout?.connection, presented.matches(live),
                          action == .acknowledge || (self.previewingMacLocation && presented.prompt == .confirm
                            && self.macLocation.dialog == .confirm && approved != nil) else {
                        throw PluginFailure(.staleGeneration)
                    }
                    patch = ["macLocation": action == .enable ? "on" : "acknowledge",
                             "macSession": presented.sessionId.uuidString, "macSequence": String(presented.sequence)]
                }
                let result = try await self.app.plugins.configure(Self.pluginID, patch: patch, revision: snapshot.revision)
                guard self.currentService == service, self.app.plugins.activeToken(Self.pluginID) == service,
                      !self.stopping else { return false }
                self.snapshot = result
                self.previewingMacLocation = false
                self.macLocation.dialog = nil
                self.syncMacLocation()
                if action == .enable {
                    guard result.macPlan?.enabled == true, let approved, let active = self.macLocation.target,
                          active.observationId == approved.observationId, approved.fix.canRenew(active.fix),
                          approved.fix.valid(at: .now), active.fix.valid(at: .now), self.macLocation.phase == .off else {
                        throw PluginFailure(.staleGeneration)
                    }
                    self.macLocation.enable()
                    if !self.macLocation.isEnabled { self.schedule() }
                }
                self.error = nil
                if action == .disable { self.schedule() }
                return true
            } catch {
                guard self.currentService == service, !self.stopping else { return false }
                self.previewingMacLocation = false
                self.macLocation.dialog = nil
                self.error = error as? PluginFailure ?? PluginFailure(.internalError, retryable: true)
                self.schedule()
                if action == .enable {
                    self.app.presentMessage(title: "Mac 定位", body: "定位插件未确认当前出口，请检查连接后重新开启。",
                                            announce: true, showDialog: true)
                }
                return false
            }
        }
    }

    private var verifiedMainConnection: PluginConnectionSnapshot? {
        let connection = app.connection
        guard let currentService, app.plugins.activeToken(Self.pluginID) == currentService, pendingReason == nil,
              let live = readout?.connection, app.networkAvailable, connection.sessionReady, !connection.captureCleanupFailed,
              connection.state.status == .connected, connection.state.currentNodeID == live.opaqueNodeId,
              connection.locationSessionMarker == fingerprint?.marker, connection.locationEgress == live.observations
        else { return nil }
        return live
    }

    private func syncMacLocation(heartbeat: Bool = false, receivedReply: Bool = false) {
        let connection = app.connection
        guard !stopping, supportsMacLocation, let currentService, app.plugins.runningToken(Self.pluginID) == currentService,
              currentGrants.isSuperset(of: [.connectionEvents, .egress]) else {
            macRenewal = nil
            previewingMacLocation = false
            macLocation.awaitingPlugin = false
            macLocation.disable()
            macLocation.update(target: nil, conflicts: [])
            return
        }
        if let fixedMac, let live = readout?.connection, app.plugins.activeToken(Self.pluginID) == currentService {
            macRenewal = nil
            guard let plan = snapshot?.macPlan, plan.matches(live) else {
                // Node changes need no system write. Keep the last approved lease until the reply.
                if !receivedReply { macLocation.update(target: macLocation.target, conflicts: macLocation.conflicts, heartbeat: heartbeat) }
                else { macLocation.disable(); macLocation.update(target: nil, conflicts: []) }
                return
            }
            guard var target = MacLocationTarget.validated(plan, connection: live, zones: [:], approved: fixedMac) else {
                macLocation.disable()
                macLocation.update(target: nil, conflicts: [])
                return
            }
            if let previous = macLocation.target, previous.isFixed, previous.fix.samePosition(as: target.fix),
               previous.fix.expiresAt.timeIntervalSinceNow > 60, previous.fix.expiresAt <= target.fix.expiresAt { target = previous }
            presentMacPlan(plan, target: target, heartbeat: heartbeat, receivedReply: receivedReply)
            return
        }
        guard let live = verifiedMainConnection else {
            macRenewal = nil
            macLocation.update(target: nil, conflicts: [], heartbeat: heartbeat)
            if receivedReply && previewingMacLocation { handleMacAction(.cancel) }
            return
        }
        guard let plan = snapshot?.macPlan, plan.matches(live) else {
            if !receivedReply, macLocation.phase == .active, macLocation.target != nil,
               macRenewal?.permits(live, zones: connection.locationTimeZones, applied: macLocation.applied) == true {
                if heartbeat { macLocation.maintainAppliedFix() }
                return
            }
            macRenewal = nil
            macLocation.update(target: nil, conflicts: [], heartbeat: heartbeat)
            if receivedReply {
                if previewingMacLocation {
                    previewingMacLocation = false
                    macLocation.awaitingPlugin = false
                    macLocation.dialog = nil
                }
                if snapshot?.macPlan == nil { macLocation.disable() }
            }
            return
        }
        let target = MacLocationTarget.validated(plan, connection: live, zones: connection.locationTimeZones)
        macRenewal = plan.enabled && target != nil
            ? MacLocationRenewal(approved: live, timeZones: connection.locationTimeZones) : nil
        presentMacPlan(plan, target: target, heartbeat: heartbeat, receivedReply: receivedReply)
    }

    private func presentMacPlan(_ plan: PluginMacLocationPlan, target: MacLocationTarget?, heartbeat: Bool, receivedReply: Bool) {
        if !plan.enabled && macLocation.isEnabled { macLocation.disable() }
        let connection = app.connection
        let conflicts = target?.conflicts(ids: Set(plan.differences), apps: independentMacApps,
                                          routes: connection.applicationRoutes.statuses) ?? []
        let advice = String(plan.advice.prefix(500))
        if macLocation.advice != advice { macLocation.advice = advice }
        macLocation.update(target: target, conflicts: conflicts,
                           showAdvice: plan.enabled && plan.prompt == .conflicts, heartbeat: heartbeat)
        if previewingMacLocation, !plan.enabled, receivedReply {
            macLocation.awaitingPlugin = false
            if plan.prompt == .confirm && target != nil { macLocation.dialog = .confirm }
            else { previewingMacLocation = false; macLocation.dialog = nil }
        } else if !previewingMacLocation, !plan.enabled, !isConfiguring, !scheduled {
            macLocation.requestStartIfReady()
        }
    }

    /// Discover supported applications independently of the saved proxy list.
    var fixedBrowserChoices: [Choice] {
        guard supportsFixedLocation else { return [] }
        return FixedLocationPosition.browserIDs.compactMap { identifier in
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier),
                  let application = try? ProxyApplication(url: url),
                  Bundle(path: application.path)?.bundleIdentifier == identifier,
                  (snapshot?.browserPlan?.supports(applicationPath: application.path) == true
                    || safariPlan?.supports(applicationPath: application.path) == true) else { return nil }
            return Choice(id: opaque(application), name: application.name, path: application.path)
        }
    }

    func fixedPosition(for choice: Choice) -> FixedLocationPosition? {
        guard let identifier = Bundle(path: choice.path)?.bundleIdentifier else { return nil }
        return snapshot?.fixedBrowsers[identifier]
    }

    private func syncBrowserSessions(preservingTarget: Bool = false, preservingIndependent: Set<String> = []) {
        let configuration = snapshot?.location
        let browserPlan = snapshot?.browserPlan
        let safariPlan = self.safariPlan
        var followedBrowsers: [Choice] = []
        var fixed: [String: FixedLocationPosition] = [:]
        if !stopping, currentService != nil, app.plugins.phases[Self.pluginID] == nil,
           currentGrants.contains(.browserTest) {
            if currentGrants.isSuperset(of: [.connectionEvents, .egress]),
               configuration?.followsApplication == true, let readout {
                followedBrowsers = readout.choices.filter { followedApplicationRefs.contains($0.id) }
            }
            if snapshot?.fixedBrowsers.isEmpty == false {
                for choice in fixedBrowserChoices {
                    guard let position = fixedPosition(for: choice) else { continue }
                    fixed[choice.id] = position
                    followedBrowsers.removeAll { $0.id == choice.id }
                    followedBrowsers.insert(choice, at: 0)
                }
            }
        }
        let safari = followedBrowsers.first { safariPlan?.supports(applicationPath: $0.path) == true }
        let choices = followedBrowsers.filter { browserPlan?.supports(applicationPath: $0.path) == true }

        let choiceIDs = Set(choices.map(\.id))
        if choiceIDs != Set(browserSessions.keys) {
            for (id, session) in browserSessions where !choiceIDs.contains(id) { session.stop() }
            browserSessions = Dictionary(uniqueKeysWithValues: choices.map { choice in
                (choice.id, browserSessions[choice.id] ?? PluginBrowserSession(applicationPath: choice.path))
            })
        }

        // System mode is independent of the app selection, browser permissions and node policies.
        // Release any existing page overrides. Only locationd receives the new coordinates.
        if stopping { safariLocation.stop(); return }
        if macLocation.usesSystemLocation {
            safariLocation.useSystemLocation()
            for session in browserSessions.values { session.useSystemLocation() }
            return
        }
        let proxyPort = app.connection.locationBrowserProxyPort
        func fixedFix(_ choice: Choice) -> PluginSafariPlan.Fix? {
            guard let position = fixed[choice.id], let id = Bundle(path: choice.path)?.bundleIdentifier else { return nil }
            return browserPlan?.fixedFix(for: id, matching: position)
        }
        func route(_ choice: Choice) -> (fix: PluginSafariPlan.Fix?, port: Int?, preserve: Bool) {
            guard let readout, pendingReason == nil, app.networkAvailable, app.connection.sessionReady,
                  readout.applicationJudgments[choice.id] == .matched,
                  let location = location(for: choice), isCurrent(location, path: choice.path) else { return (nil, nil, false) }
            let own = location.usesIndependentNode
            let port = own ? app.connection.applicationRoutes.probePort(path: choice.path) : proxyPort
            guard let port else { return (nil, nil, false) }
            let waiting = configuration?.matches(location.connection) != true
            let keep = waiting && (own ? preservingIndependent.contains(choice.id) : preservingTarget)
            let candidate = own ? configuration?.independent[choice.id]?.fix : browserPlan?.fix
            return (location.state?.validated(candidate, connection: location.connection), port, keep)
        }
        if let safari, fixed[safari.id] != nil {
            safariLocation.update(selected: true, fix: fixedFix(safari))
        } else if let safari {
            let current = route(safari)
            if !current.preserve {
                safariLocation.update(selected: true, fix: current.fix, environment: environment(for: safari))
            }
        } else { safariLocation.update(selected: false, fix: nil) }
        for choice in choices {
            guard let session = browserSessions[choice.id] else { continue }
            if fixed[choice.id] != nil {
                session.updateFixed(fixedFix(choice))
                continue
            }
            let current = route(choice)
            if current.preserve {
                // Keep a valid override only until its original deadline. A detached window gets a bounded wait.
                _ = session.waitForBrowserPlan(proxyPort: current.port, until: Date().addingTimeInterval(3))
                continue
            }
            session.update(command: current.fix?.command, expiresAt: current.fix?.expiresAt,
                           proxyPort: current.port, environment: environment(for: choice))
        }
    }

    private func opaque(_ application: ProxyApplication) -> String {
        let data = Data(application.path.utf8)
        return HMAC<SHA256>.authenticationCode(for: data, using: referenceKey)
            .map { String(format: "%02x", $0) }.joined()
    }

    private func executable(_ application: ProxyApplication) -> String? {
        guard (try? application.validate()) != nil else { return nil }
        if !application.isBundle { return application.path }
        return Bundle(path: application.path)?.executableURL?.resolvingSymlinksInPath().standardizedFileURL.path
    }
}
