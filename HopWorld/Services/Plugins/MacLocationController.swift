import Combine
import CoreLocation
import Darwin
import Foundation

/// System positions must match either host observations or an explicit local selection.
struct PluginMacLocationPlan: Decodable {
    enum Prompt: String, Decodable { case confirm, conflicts }
    static let capability = "location.mac.v2"
    let sessionId: UUID
    let generation: UInt64
    let sequence: UInt64
    let enabled: Bool
    let observationId: UUID?
    let expiresAt: Date?
    let accuracy: Double
    let mainStatus: LocationHostReadout.TargetStatus
    let mainObservationId: UUID?
    let mainExpiresAt: Date?
    let differences: [UUID]
    let prompt: Prompt?
    let advice: String
    var fixed: FixedLocationPosition? = nil
    var refreshNodeId: UUID? = nil

    func matches(_ connection: PluginConnectionSnapshot) -> Bool {
        sessionId == connection.sessionId && generation == connection.generation && sequence == connection.sequence
    }
}

extension PluginSnapshot {
    var macPlan: PluginMacLocationPlan? {
        guard let json = values[PluginMacLocationPlan.capability] else { return nil }
        return try? JSONDecoder().decode(PluginMacLocationPlan.self, from: Data(json.utf8))
    }
}

/// Keep only an already accepted fix while the plugin reviews a routine re-probe.
/// This does not select a new coordinate or extend the previous expiry.
struct MacLocationRenewal {
    let approved: PluginConnectionSnapshot
    let timeZones: [UUID: String]
    func permits(_ next: PluginConnectionSnapshot, zones: [UUID: String],
                 applied: MacLocationFix?, now: Date = .now) -> Bool {
        guard applied?.valid(at: now) == true, approved.opaqueNodeId != nil,
              approved.routeScope == .defaultTunnel || approved.routeScope == .explicitProxyRoute,
              approved.hasSameMainExit(as: next), (0..<5).contains(now.timeIntervalSince(next.observedAt)) else { return false }
        return next.observations.allSatisfy { fresh in
            guard let old = approved.observations.first(where: { $0.ip == fresh.ip && $0.family == fresh.family }) else { return false }
            return zones[fresh.id] == timeZones[old.id] && fresh.observedAt >= old.observedAt
                && (-30..<900).contains(now.timeIntervalSince(fresh.observedAt))
        }
    }
}

struct MacLocationTarget: Equatable {
    let fix: MacLocationFix
    let area: String
    let zone: String?
    let observationId: UUID?
    var isFixed: Bool { observationId == nil }

    static func validated(_ plan: PluginMacLocationPlan, connection: PluginConnectionSnapshot,
                          zones: [UUID: String], now: Date = .now, approved: FixedLocationPosition? = nil) -> Self? {
        guard plan.matches(connection), plan.fixed == approved else { return nil }
        if let approved {
            guard approved.valid, plan.observationId == nil, plan.refreshNodeId == nil else { return nil }
            guard let expiry = plan.expiresAt else { return nil }
            let fix = MacLocationFix(accuracy: plan.accuracy, latitude: approved.latitude, longitude: approved.longitude, expiresAt: expiry)
            guard fix.valid(at: now) else { return nil }
            return Self(fix: fix, area: "指定坐标", zone: nil, observationId: nil)
        }
        guard plan.refreshNodeId == connection.opaqueNodeId,
              connection.connectionState == ConnectionStatus.connected.rawValue,
              connection.opaqueNodeId != nil,
              connection.routeScope == .defaultTunnel || connection.routeScope == .explicitProxyRoute,
              let id = plan.observationId, let deadline = plan.expiresAt,
              let exit = connection.observations.first(where: { $0.id == id }),
              (-30..<900).contains(now.timeIntervalSince(exit.observedAt)),
              deadline <= exit.observedAt.addingTimeInterval(900),
              let lat = exit.latitude, let lon = exit.longitude,
              LocationRouteEvidence.family(of: exit.ip) == exit.family,
              !ExitIPTester.ExitInfo(city: exit.city, latitude: lat, longitude: lon).isCountryFallback else { return nil }
        let fix = MacLocationFix(accuracy: plan.accuracy, latitude: lat, longitude: lon, expiresAt: deadline, refreshNodeId: plan.refreshNodeId)
        guard fix.valid(at: now) else { return nil }
        return Self(fix: fix, area: areaName(exit, zone: zones[id]), zone: zones[id], observationId: id)
    }

    static func areaName(_ exit: PluginEgress, zone: String?) -> String {
        let country = exit.countryCode.flatMap { Locale(identifier: "zh_CN").localizedString(forRegionCode: $0.uppercased()) }
        let city = ChineseCityCatalog.shared.name(for: exit.city, countryCode: exit.countryCode, region: exit.region,
                                                 latitude: exit.latitude, longitude: exit.longitude)
        let names = [country ?? exit.country, city ?? exit.city ?? exit.region].compactMap { $0 }.filter { !$0.isEmpty }
        if names.isEmpty { return zone ?? "出口地区未知" }
        return names.joined(separator: " · ")
    }

    struct Conflict: Hashable, Identifiable {
        let app: ProxyApplication
        let area: String
        var id: String { app.path }
    }

    /// Only export anonymous region evidence for running independent routes.
    static func samples(apps: [ProxyApplication], routes: [String: ApplicationNodeStatus],
                        reference: (ProxyApplication) -> String) -> [PluginRegionContext.Sample] {
        var result: [PluginRegionContext.Sample] = []
        for app in apps {
            guard let route = routes[app.path], route.isRunning, route.phase == .waiting else { continue }
            let ref = reference(app)
            for exit in route.egress {
                let fallback = ExitIPTester.ExitInfo(city: exit.city, latitude: exit.latitude, longitude: exit.longitude).isCountryFallback
                result.append(.init(id: exit.id, applicationRef: ref, countryCode: exit.countryCode,
                                    timeZone: route.egressTimeZones[exit.id], latitude: fallback ? nil : exit.latitude,
                                    longitude: fallback ? nil : exit.longitude, observedAt: exit.observedAt))
            }
        }
        return result
    }

    func conflicts(ids: Set<UUID>, apps: [ProxyApplication], routes: [String: ApplicationNodeStatus], now: Date = .now) -> [Conflict] {
        apps.compactMap { app in
            guard let route = routes[app.path], route.isRunning, route.phase == .waiting else { return nil }
            let names = Set(route.egress.compactMap { exit -> String? in
                let zone = route.egressTimeZones[exit.id]
                guard (-30..<900).contains(now.timeIntervalSince(exit.observedAt)),
                      ids.contains(exit.id) else { return nil }
                let name = Self.areaName(exit, zone: zone)
                if let zone, let expected = self.zone, zone != expected {
                    return name == zone ? name : name + " · " + zone
                }
                return name
            })
            return names.isEmpty ? nil : Conflict(app: app, area: names.sorted().joined(separator: " / "))
        }
    }
}

/// Compare the active coordinates without persisting them or tracking lease renewals.
struct MacLocationReference: Equatable {
    let latitude: Double
    let longitude: Double

    init(_ target: MacLocationTarget) {
        latitude = target.fix.latitude
        longitude = target.fix.longitude
    }

    /// Apple Maps' "My Location" link has a coordinate parameter. Never use the
    /// viewport center or fetch short URLs. The pasted location is not stored.
    static func appleMapsPosition(_ value: String) -> FixedLocationPosition? {
        guard let link = URLComponents(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
              link.scheme == "https", link.host?.lowercased() == "maps.apple.com",
              let items = link.queryItems else { return nil }
        let coordinates = items.filter { $0.name == "coordinate" || $0.name == "ll" }
        guard coordinates.count == 1, let raw = coordinates.first?.value else { return nil }
        let parts = raw.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        return FixedLocationPosition(latitude: String(parts[0]), longitude: String(parts[1]))
    }

    func distance(fromMapsLink value: String) -> Double? {
        guard let point = Self.appleMapsPosition(value) else { return nil }
        return CLLocation(latitude: latitude, longitude: longitude)
            .distance(from: CLLocation(latitude: point.latitude, longitude: point.longitude))
    }
}

/// Serialize every request and its reply, including the short fallback while the
/// main run loop is busy. Only a foreground decision can supply fresh coordinates.
actor MacLocationSession {
    private let fd: Int32
    private let heartbeatInterval: Duration
    private var heartbeat: Task<Void, Never>?
    private var closed = false

    init(_ fd: Int32, heartbeatInterval: Duration = .seconds(8)) {
        self.fd = fd
        self.heartbeatInterval = heartbeatInterval
    }

    deinit { heartbeat?.cancel(); close(fd) }

    static func authorize() async throws -> MacLocationSession {
        guard let binary = Bundle.main.url(forResource: "HopWorldTunSupervisor", withExtension: nil),
              getuid() != 0 else { throw CocoaError(.fileNoSuchFile) }
        let digest = try SingBoxInstaller.digest(binary)
        // The helper must still be sealed by this app's signature before taking a root-only snapshot.
        let verified = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/codesign"),
                                                   arguments: ["--verify", "--strict", Bundle.main.bundlePath], timeout: 15)
        guard verified.status == 0 else { throw CocoaError(.fileReadCorruptFile) }
        let id = UUID()
        let directory = MacLocationChannel.directory(id)
        guard mkdir(directory, 0o700) == 0 else { throw CocoaError(.fileWriteUnknown) }
        let path = directory + "/session"
        defer { unlink(path); rmdir(directory) }
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(listener) }
        _ = fcntl(listener, F_SETFD, FD_CLOEXEC)
        guard TunHelperSocket.bind(listener, path), listen(listener, 1) == 0 else { throw CocoaError(.fileWriteUnknown) }
        let command = """
        set -eu
        umask 077
        export PATH=/usr/bin:/bin:/usr/sbin:/sbin
        runtime=$(/usr/bin/mktemp -d /private/var/run/hopworld-tun.XXXXXXXX)
        trap '/bin/rm -f "$runtime/supervisor"; /bin/rmdir "$runtime" 2>/dev/null || true' EXIT
        /bin/cp -X \(TunAuthorizationCommand.shellQuote(binary.path)) "$runtime/supervisor"
        test "$(/usr/bin/shasum -a 256 "$runtime/supervisor" | /usr/bin/awk '{print $1}')" = '\(digest)'
        /bin/chmod 700 "$runtime/supervisor"
        (trap '' HUP; exec /usr/bin/env -i PATH="$PATH" "$runtime/supervisor" --location \(getuid()) \(getpid()) \(id.uuidString)) </dev/null >/dev/null 2>&1 &
        trap - EXIT
        """
        let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/osascript"),
                                                 arguments: ["-e", TunAuthorizationCommand.appleScript(command)], timeout: 120)
        if String(decoding: result.output, as: UTF8.self).contains("(-128)") { throw CancellationError() }
        guard result.status == 0, !result.timedOut, !result.cancelled,
              let fd = TunHelperSocket.accept(listener, timeout: 5) else { throw CocoaError(.fileReadNoPermission) }
        let session = MacLocationSession(fd)
        guard MacLocationChannel.checkPeer(fd, uid: 0) else { throw CocoaError(.fileReadNoPermission) }
        return session
    }

    func send(_ request: MacLocationRequest) async throws -> MacLocationReply {
        heartbeat?.cancel()
        heartbeat = nil
        let reply = try exchange(request)
        switch (request, reply) {
        case (.follow, .applied), (.follow, .retryRead), (.pause, .restored), (.heartbeat, .alive):
            // Normally the 5 s main-loop check arrives first. Never keep an
            // unresponsive app alive indefinitely, or replay an old follow.
            let deadline = ContinuousClock.now + .seconds(MacLocationChannel.idleTimeout)
            heartbeat = Task.detached(priority: .utility) { [weak self, heartbeatInterval] in
                for _ in 0..<3 {
                    do { try await Task.sleep(for: heartbeatInterval) } catch { return }
                    guard await self?.pulse(before: deadline) == true else { return }
                }
            }
        default:
            closed = true
        }
        return reply
    }

    private func pulse(before deadline: ContinuousClock.Instant) -> Bool {
        guard !Task.isCancelled, !closed, ContinuousClock.now < deadline else { return false }
        guard (try? exchange(.heartbeat)) == .alive else {
            closed = true
            return false
        }
        return true
    }

    private func exchange(_ request: MacLocationRequest) throws -> MacLocationReply {
        guard !closed, TunHelperSocket.send(request, fd),
              let data = TunHelperSocket.readFrame(fd, timeout: 45),
              let reply = try? JSONDecoder().decode(MacLocationReply.self, from: data) else {
            closed = true
            throw CocoaError(.fileReadUnknown)
        }
        return reply
    }
}

@MainActor
final class MacLocationController: ObservableObject {
    enum Phase: Equatable { case off, authorizing, updating, active, waiting, restoring, recovery }
    enum Dialog: String, Identifiable {
        case waitForTarget, confirm, conflicts
        var id: String { rawValue }
    }

    @Published private(set) var phase: Phase
    @Published private(set) var target: MacLocationTarget?
    @Published private(set) var conflicts: [MacLocationTarget.Conflict] = []
    @Published private(set) var message: String?
    @Published var dialog: Dialog?
    private(set) var applied: MacLocationFix?
    /// The system owns all fixes until restoration succeeds, even across a node switch.
    private(set) var usesSystemLocation = false {
        didSet { if oldValue != usesSystemLocation { onChange?() } }
    }
    var onChange: (() -> Void)?
    var onStatus: ((String) -> Void)?
    var onFailure: ((String) -> Void)?
    var onRecovery: (() -> Void)?
    var isEnabled: Bool { phase == .active || phase == .waiting || phase == .updating || phase == .authorizing }
    // The switch expresses intent. Only an authorized, applied fix can take over browser location.
    private static let startupKey = "plugins.location.mac.startEnabled"
    private let defaults: UserDefaults
    @Published private(set) var canStart = false
    @Published private var startPending: Bool
    @Published var isPreviewing = false
    var switchIsOn: Bool {
        isEnabled || (phase == .off && canStart && (startPending || isPreviewing))
    }
    /// Keep the existing browser session visible until the system has actually
    /// taken over. Waiting for a target or admin approval never suspends it.
    var showsBrowserSetup: Bool { !usesSystemLocation && phase != .restoring && phase != .recovery }

    func showsBrowserSettings(enabled: Bool, editingBrowser: Bool) -> Bool {
        editingBrowser || (showsBrowserSetup && (!switchIsOn || enabled))
    }
    private var requested = false
    // Only a manual stop may retain the authenticated connection. The helper
    // must confirm restoration before we offer it for another user-approved fix.
    private var keepOnDisable = false
    @Published private(set) var hasReusableAuthorization = false
    private var recovering = false
    private var pending = false
    private var task: Task<Bool, Never>?
    typealias Exchange = (MacLocationRequest) async throws -> MacLocationReply
    private var exchange: Exchange?
    private let authorize: () async throws -> Exchange
    private let hasBackup: () -> Bool
    enum Action { case preview, cancel, enable, disable, acknowledge }
    var onAction: ((Action) -> Void)?
    @Published var awaitingPlugin = false
    @Published var advice = ""
    private var pendingAdvice = false

    init(defaults: UserDefaults = .standard, hasBackup: @escaping () -> Bool = { MacLocationChannel.hasBackup() },
         authorize: @escaping () async throws -> Exchange = {
             let session = try await MacLocationSession.authorize()
             return { try await session.send($0) }
         }) {
        self.hasBackup = hasBackup
        self.authorize = authorize
        self.defaults = defaults
        let backedUp = hasBackup()
        startPending = !backedUp && (defaults.object(forKey: Self.startupKey) as? Bool ?? true)
        phase = backedUp ? .recovery : .off
        usesSystemLocation = backedUp
        // Old clients stored a copy of the target. Only the helper's original backup is needed for recovery.
        defaults.removeObject(forKey: "plugins.location.confirmedRestartTarget")
    }

    func setPluginReady(_ ready: Bool, enabled: Bool = true) {
        // A stopped plugin cancels the session request. Enabling it in the
        // plugin center alone must not initiate a Mac location confirmation.
        if !enabled {
            if startPending { startPending = false }
            disable()
        }
        if canStart != ready { canStart = ready }
        if !ready && dialog == .waitForTarget { dialog = nil }
    }

    /// The switch can be confirmed before the new service has provided its first target.
    func continueAfterPluginActivation() {
        guard phase == .off, !isPreviewing, !awaitingPlugin, dialog == nil else { return }
        startPending = true
        requestStartIfReady()
    }

    func setSwitch(_ enabled: Bool, enablePlugin: (() -> Void)? = nil) {
        if enabled {
            guard phase == .off, !awaitingPlugin, !isPreviewing, dialog == nil else { return }
            if let enablePlugin {
                enablePlugin()
            } else if canStart {
                guard target?.fix.valid(at: .now) == true else {
                    dialog = .waitForTarget
                    return
                }
                startPending = true
                requestStartIfReady()
            }
        } else {
            if dialog == .waitForTarget { dialog = nil }
            startPending = false
            defaults.set(false, forKey: Self.startupKey)
            if isEnabled { onAction?(.disable) }
            else if isPreviewing { onAction?(.cancel) }
        }
    }

    func confirmWaitingForTarget() {
        guard dialog == .waitForTarget, canStart, phase == .off else { return }
        dialog = nil
        startPending = true
        requestStartIfReady()
    }

    /// Consume the request before sending the preview. A cancel, failed
    /// check or denied authorization must never trigger another prompt on a heartbeat.
    func requestStartIfReady() {
        guard startPending, canStart, phase == .off, !isPreviewing, !awaitingPlugin, dialog == nil,
              target?.fix.valid(at: .now) == true, let onAction else { return }
        startPending = false
        onAction(.preview)
    }

    func update(target: MacLocationTarget?, conflicts: [MacLocationTarget.Conflict],
                showAdvice: Bool = false, heartbeat: Bool = false) {
        pendingAdvice = showAdvice
        let changed = self.target != target
        if changed { self.target = target }
        if self.conflicts != conflicts { self.conflicts = conflicts }
        if requested, changed || heartbeat { enqueue() }
        if heartbeat, phase == .off, hasReusableAuthorization, task == nil { enqueue() }
        offerAdvice()
    }

    /// The exit is unchanged but the plugin is still reviewing its new observation ID.
    /// Only re-send the exact approved lease, including its original deadline.
    func maintainAppliedFix() {
        guard requested, phase == .active, let applied, applied == target?.fix,
              applied.valid(at: .now) else { return }
        enqueue()
    }

    private func offerAdvice() {
        guard requested, phase == .active, let target, target.fix.canRenew(applied),
              pendingAdvice, !conflicts.isEmpty, dialog == nil else { return }
        dialog = .conflicts
    }

    /// Invoked only after both native user consent and the matching plugin reply.
    func enable() {
        guard phase == .off, target?.fix.valid(at: .now) == true else { return }
        startPending = false
        dialog = nil
        guard !hasBackup() else {
            exchange = nil
            hasReusableAuthorization = false
            phase = .recovery
            usesSystemLocation = true
            return
        }
        requested = true
        phase = hasReusableAuthorization ? .updating : .authorizing
        message = nil
        enqueue()
    }

    func disable(keepingAuthorization: Bool = false) {
        if dialog != nil { dialog = nil }
        // A hard stop also supersedes an in-flight manual restoration.
        let release = !keepingAuthorization && (keepOnDisable || (phase == .off && hasReusableAuthorization))
        guard requested || release else { return }
        keepOnDisable = keepingAuthorization && exchange != nil
        requested = false
        phase = .restoring
        enqueue()
    }

    func recover() {
        guard phase == .recovery, task == nil else { return }
        recovering = true
        phase = .restoring
        message = nil
        enqueue()
    }

    var restorationConfirmed: Bool {
        phase == .off && task == nil && exchange == nil && applied == nil && !usesSystemLocation && !hasBackup()
    }

    func shutdown() async {
        let hadSystemLocation = usesSystemLocation
        disable()
        let restored = await task?.value
        // An interrupted write may leave a backup even when no session is running.
        // Keep recovery explicit and never authorize a second helper from shutdown.
        if phase == .off, (hadSystemLocation && restored == false) || hasBackup() {
            phase = .recovery
            usesSystemLocation = true
        }
    }

    /// The helper can also end up off after a refresh failure. Require an explicit restoration reply.
    func waitForRestoration() async -> Bool {
        guard phase == .restoring, let task else { return false }
        return await task.value && phase == .off
    }

    private func enqueue() {
        pending = true
        guard task == nil else { return }
        task = Task { await drain() }
    }

    private func completeStop(retainingAuthorization: Bool = false) {
        let hadSystemLocation = usesSystemLocation
        pending = false
        keepOnDisable = false
        hasReusableAuthorization = retainingAuthorization
        if !retainingAuthorization { exchange = nil }
        usesSystemLocation = false
        phase = .off
        if hadSystemLocation {
            onStatus?(retainingAuthorization ? "原设置已恢复，本次运行保留定位助手授权" : "会话已结束，原设置已恢复")
        }
        message = hadSystemLocation ? "已恢复原有设置并刷新定位服务。可在「地图」中重新定位核对。" : nil
    }

    /// Serialize authorization, node switches and restoration. Re-read the latest target after every await.
    private func drain() async -> Bool {
        defer {
            task = nil
            let recovered = recovering && restorationConfirmed
            recovering = false
            if recovered { onRecovery?() }
        }
        do {
            // Probe without coordinates, both on idle ticks and before reuse.
            // Never retry an uncertain write or request authorization on an idle tick.
            if hasReusableAuthorization, phase != .restoring, let exchange {
                let reply = try? await exchange(.heartbeat)
                guard reply != .recoveryRequired, !hasBackup() else {
                    fail("定位设置仍有备份，请先恢复原有设置。", uncertain: true)
                    return false
                }
                if reply != .alive {
                    self.exchange = nil
                    hasReusableAuthorization = false
                    if requested && target?.fix.valid(at: .now) != true {
                        fail("定位助手已断开，当前坐标已失效。请确认位置后重新开启。")
                        return false
                    }
                }
                if phase == .off {
                    pending = false
                    return true
                }
            }
            if exchange == nil {
                guard requested || recovering else {
                    completeStop()
                    return true
                }
                if requested && phase != .authorizing { phase = .authorizing }
                exchange = try await authorize()
            }
            while pending, let exchange {
                pending = false
                let fix = target?.fix.valid(at: .now) == true ? target?.fix : nil
                let finish = !requested
                let retain = finish && keepOnDisable
                if !finish && hasReusableAuthorization { hasReusableAuthorization = false }
                if !finish, fix?.canRenew(applied) != true, fix != nil || applied != nil { phase = .updating }
                let request: MacLocationRequest
                if recovering { request = .recover }
                else if finish { request = retain ? .pause : .finish }
                else { request = fix.map(MacLocationRequest.follow) ?? .pause }
                let result = try await exchange(request)
                switch result {
                case .applied where !finish && fix != nil:
                    usesSystemLocation = true
                    if requested && fix == target?.fix {
                        if phase != .active && canStart && defaults.object(forKey: Self.startupKey) != nil {
                            defaults.removeObject(forKey: Self.startupKey)
                        }
                        applied = fix
                        if phase != .active {
                            phase = .active
                            onStatus?("已应用系统坐标，正在跟随" + (target?.isFixed == true ? "指定坐标" : "主节点"))
                        }
                        offerAdvice()
                    }
                case .restored where finish || fix == nil:
                    applied = nil
                    // A pause can precede the first successful write if the node
                    // disappears during authorization. Preserve the current owner.
                    if finish {
                        // Shutdown or plugin removal arrived while .pause was in flight.
                        if retain && !keepOnDisable { continue }
                        if retain && hasBackup() {
                            fail("定位设置仍有备份，请先恢复原有设置。", uncertain: true)
                            return false
                        }
                        completeStop(retainingAuthorization: retain)
                        return true
                    } else if requested, phase != .waiting {
                        phase = .waiting
                        onStatus?("当前没有有效的目标坐标，已暂停，等待重新确认")
                    }
                case .retryRead where !finish && fix != nil:
                    applied = nil
                    if requested {
                        phase = .waiting
                        // Discard ticks queued during the slow read. The bridge
                        // revalidates the live route and lease on its next tick.
                        pending = false
                        onStatus?("暂时无法读取定位设置，原设置已恢复，将自动重试")
                    }
                case .readFailed: fail("多次读取系统定位设置失败，已保留原设置。请稍后重新开启 Mac 定位。")
                case .refreshFailed: fail("未能确认定位服务已重新启动，已恢复原有设置并重新刷新。")
                case .busy: fail("另一份跃界正在管理 Mac 定位，请先在那里关闭此功能。")
                case .recoveryRequired: fail("未能确认定位设置和服务已恢复。已保留备份，请重试恢复。", uncertain: true)
                default: fail("无法写入或核对定位设置，请检查系统兼容性。")
                }
            }
        } catch is CancellationError {
            fail("已取消管理员授权。")
        } catch {
            // An idle helper can expire during sleep. It had already restored
            // the original settings and no follow has been sent since.
            if hasReusableAuthorization, !requested, !hasBackup() {
                completeStop()
                return true
            }
            fail(exchange == nil ? "无法启动定位助手，请检查管理员授权和应用签名。" : "与定位助手的连接已中断，请检查恢复状态。",
                 uncertain: exchange != nil)
        }
        return false
    }

    private func fail(_ text: String, uncertain: Bool = false) {
        requested = false
        keepOnDisable = false
        hasReusableAuthorization = false
        pending = false
        exchange = nil
        applied = nil
        dialog = nil
        phase = uncertain || hasBackup() ? .recovery : .off
        usesSystemLocation = phase == .recovery
        message = text
        onFailure?(text)
    }
}
