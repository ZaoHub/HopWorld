import Combine
import Foundation

struct ApplicationNodePolicy: Codable, Hashable, Sendable {
    enum Selection: Codable, Hashable, Sendable {
        case main, automatic, fixed(UUID)
    }

    var selection: Selection = .main
    var included: Set<String> = []
    var excluded: Set<String> = []

    func permits(_ node: ProxyNode, settings: AppSettings, checkClaude: Bool) -> Bool {
        guard node.enabled, !node.pendingRemoval, !settings.isTemporarilyBlocked(node.id) else { return false }
        // The official scope is derived from the application, never an editable preference.
        if checkClaude && !ClaudeRegionPolicy.allowsExit(node.exitMetadata) { return false }
        if case .fixed(let id) = selection { return node.id == id }
        guard selection == .automatic, settings.allowsAutoSelectCountry(of: node),
              settings.favoritePreference != .favoritesOnly || node.isFavorite else { return false }
        if included.isEmpty && excluded.isEmpty { return true }
        guard let code = node.exitMetadata?.measuredIPCountryCode else { return false }
        return !excluded.contains(code) && (included.isEmpty || included.contains(code))
    }

    /// A failed application probe still needs to be eligible for a later retry.
    func canMeasure(_ node: ProxyNode, settings: AppSettings, checkClaude: Bool) -> Bool {
        guard selection == .automatic, permits(node, settings: settings, checkClaude: checkClaude) else { return false }
        return settings.allowsAutoSelectSpeed(node)
    }

    /// Each target has its own ranking. An aggregate latency can belong to an unrelated website.
    func candidates(in nodes: [ProxyNode], target: AppProbeTarget?, settings: AppSettings,
                    application: ProxyApplication? = nil, now: Date = Date()) -> [ProxyNode] {
        // Fixed routes may have no probe target. Always use the bound app at runtime.
        let app = application ?? settings.proxyApplications.first { $0.path == target?.id }
        let checkClaude = target == .claude || app.map(HealthApplication.claude.matches) == true
        if case .fixed = selection { return nodes.filter { permits($0, settings: settings, checkClaude: checkClaude) } }
        guard selection == .automatic, let target else { return [] }
        return nodes.compactMap { node -> ProxyNode? in
            guard canMeasure(node, settings: settings, checkClaude: checkClaude),
                  let probe = node.independentProbe(for: target.id),
                  probe.isFresh(at: now, settings: settings), let ms = probe.latency else { return nil }
            // Present the same per-target measurement to the sheet and the route chooser.
            // The stored full-batch result and other targets' timestamps stay untouched.
            var candidate = node
            candidate.lastAppProbeDate = probe.date
            candidate.appProbeLatencies = [target.id: ms]
            candidate.lastAppProbePassedIDs = [target.id]
            return candidate
        }.sorted { Self.faster($0, $1, target: target.id) }
    }

    static func faster(_ lhs: ProxyNode, _ rhs: ProxyNode, target: String) -> Bool {
        let a = lhs.appProbeLatencies?[target] ?? .max
        let b = rhs.appProbeLatencies?[target] ?? .max
        if a != b { return a < b }
        let passed = lhs.lastAppProbePassedIDs?.contains(target) == true
        if passed != (rhs.lastAppProbePassedIDs?.contains(target) == true) { return passed }
        return lhs.id.uuidString < rhs.id.uuidString
    }
}

extension ProxyNode.IndependentProbe {
    func isFresh(at now: Date, settings: AppSettings) -> Bool {
        let age = now.timeIntervalSince(date)
        return age >= 0 && age < TimeInterval(max(1, settings.testResultTTLMinutes)) * 60
    }
}

struct ApplicationNodeRanking {
    let candidates: [ProxyNode]
    let pendingCount: Int
    let lastSync: Date?
    let lastTest: Date?
    let refreshing: Bool
    let canRefresh: Bool
}

/// The user can restrict the ordinary speed test to one subscription. An independent
/// route still needs current reachability for every node it could actually choose.
struct ApplicationRankingPlan {
    var eligible: [ProxyNode] = []
    var due: [ProxyNode] = []
    var pendingCount = 0
    var lastTest: Date?

    init(nodes: [ProxyNode], policy: ApplicationNodePolicy, app: ProxyApplication,
         settings: AppSettings, now: Date) {
        let ttl = TimeInterval(max(1, settings.testResultTTLMinutes)) * 60
        // Start early enough to keep the previous valid result during a background batch.
        let lead = min(180, ttl / 5)
        let checkClaude = HealthApplication.claude.matches(app)
        for node in nodes where policy.canMeasure(node, settings: settings, checkClaude: checkClaude) {
            eligible.append(node)
            let probe = node.independentProbe(for: app.path)
            if let probe, probe.date <= now { lastTest = max(lastTest ?? probe.date, probe.date) }
            if probe?.isFresh(at: now, settings: settings) != true {
                pendingCount += 1
                due.append(node)
            } else if let probe, probe.latency != nil, now.timeIntervalSince(probe.date) >= ttl - lead {
                due.append(node)
            }
        }
    }
}

extension AppSettings {
    func applicationPolicy(_ path: String) -> ApplicationNodePolicy {
        applicationNodePolicies?[path] ?? ApplicationNodePolicy()
    }

    var hasIndependentApplications: Bool {
        connectionCaptureMode == .applications && proxyApplications.contains { applicationPolicy($0.path).selection != .main }
    }

    var hasAutomaticApplicationRoutes: Bool {
        connectionCaptureMode == .applications && proxyApplications.contains { applicationPolicy($0.path).selection == .automatic }
    }
}

struct ApplicationNodeEndpoint: Sendable {
    let port: Int
    let password: String
}

/// The status of the route, not whether a desktop application is open.
struct ApplicationIndicator: Equatable {
    enum Light { case gray, yellow, green, red, blue }
    let light: Light
    let text: String

    static func resolve(network: Bool, connection: ConnectionStatus, cleanupFailed: Bool,
                        captured: Bool, status: ApplicationNodeStatus?, directTraffic: Bool = false) -> Self {
        if !network { return .init(light: .gray, text: "网络已断开") }
        if cleanupFailed { return .init(light: .red, text: "接管异常") }
        switch connection {
        case .disconnected, .disconnecting: return .init(light: .gray, text: connection.displayName)
        case .connecting: return .init(light: .yellow, text: "连接中")
        case .error: return .init(light: .red, text: "连接异常")
        case .connected: break
        }
        guard captured else { return .init(light: .gray, text: "未接管") }
        guard let status else { return .init(light: .yellow, text: "等待接管") }
        switch status.phase {
        case .switching: return .init(light: .blue, text: "切换中")
        case .paused: return .init(light: .red, text: "已暂停")
        case .verifying: return .init(light: .yellow, text: "验证出口中")
        case .waiting: break
        }
        guard status.isRunning else { return .init(light: .yellow, text: "等待接管") }
        if status.failureSince != nil { return .init(light: .red, text: "目标未响应") }
        guard status.latency != nil else { return .init(light: .yellow, text: "待验证") }
        if directTraffic { return .init(light: .yellow, text: "请重新打开") }
        guard status.lastTrafficAt != nil else { return .init(light: .yellow, text: "等待应用流量") }
        return .init(light: .green, text: "已连接")
    }
}

struct ApplicationNodeStatus: Equatable {
    var nodeID: UUID?
    var started: Date?
    var exitIP: String?
    var exitCountryCode: String?
    /// Exits observed through this route only, at most one per address family.
    var egress: [PluginEgress] = []
    var egressTimeZones: [UUID: String] = [:]
    var latency: Int?
    var testedAt: Date?
    var testedHost: String?
    var isProbing = false
    var applicationTraffic: TrafficBytes?
    var previousCounters = TrafficBytes()
    var lastTrafficAt: Date?
    enum Phase { case waiting, switching, verifying, paused }
    var phase: Phase = .waiting
    var message = "等待接管"
    var failureSince: Date?
    var isRunning: Bool { nodeID != nil && started != nil }
    var needsTrafficBaseline = false

    mutating func invalidateMeasurements() {
        exitIP = nil
        exitCountryCode = nil
        egress = []
        egressTimeZones = [:]
        latency = nil
        testedAt = nil
        testedHost = nil
        isProbing = false
        failureSince = nil
        lastTrafficAt = nil
        needsTrafficBaseline = true
        if isRunning { message = "网络已变化，等待复测" }
    }

    /// The independent core only has one user-facing inbound. XrayStatsClient
    /// excludes probe-in, the internal subscription relay and the stats API.
    mutating func recordApplicationTraffic(_ snapshot: XrayTrafficSnapshot, at date: Date,
                                           includesLaunchCheck: Bool = false) -> TrafficBytes {
        let bytes = TrafficBytes(upload: snapshot.uploadBytes, download: snapshot.downloadBytes)
        let delta = bytes.delta(since: previousCounters)
        previousCounters = bytes
        if applicationTraffic == nil { applicationTraffic = TrafficBytes() }
        if !includesLaunchCheck {
            applicationTraffic?.add(delta)
            if !needsTrafficBaseline && !delta.isEmpty { lastTrafficAt = date }
        }
        needsTrafficBaseline = false
        return delta
    }

    /// Lookup services disagree about the place of one address. Keep the first
    /// complete answer, so a routine refresh does not move the application.
    func located(_ ip: String?) -> PluginEgress? {
        egress.first {
            $0.ip == ip && $0.latitude != nil && $0.longitude != nil && egressTimeZones[$0.id] != nil
                && !ExitIPTester.ExitInfo(city: $0.city, latitude: $0.latitude, longitude: $0.longitude).isCountryFallback
        }
    }

    mutating func recordEgress(_ exit: ExitIPTester.ExitInfo, at date: Date) {
        var exit = exit
        exit.discardCountryFallback()
        guard let ip = ExitIPTester.validIP(exit.ip), let family = LocationRouteEvidence.family(of: ip) else { return }
        let known = located(ip)
        let next = known.map {
            PluginEgress(ip: ip, family: family, country: $0.country, city: $0.city, observedAt: date, region: $0.region,
                         latitude: $0.latitude, longitude: $0.longitude, countryCode: $0.countryCode, id: $0.id)
        } ?? PluginEgress(ip: ip, family: family, country: exit.countryName ?? exit.countryCode, city: exit.city,
                          observedAt: date, region: exit.region, latitude: exit.latitude, longitude: exit.longitude,
                          countryCode: exit.countryCode)
        let zone = known.flatMap { egressTimeZones[$0.id] } ?? exit.timeZoneID
        let retained = egress.filter { $0.family != family }
        egressTimeZones = egressTimeZones.filter { id, _ in retained.contains { $0.id == id } }
        egressTimeZones[next.id] = zone
        egress = retained + [next]
    }

    /// A timeout has to recur after the grace period. An idle clock never triggers a switch.
    mutating func observe(_ result: AppProbeResult, now: Date, timeout: Int) -> Bool {
        if result.status == .ok || result.status == .failed {
            testedAt = result.testedAt ?? now
            testedHost = result.target.probeURLs.first?.host
        }
        switch result.status {
        case .ok:
            failureSince = nil
            latency = result.latencyMs
            message = "目标可达"
        case .failed:
            latency = nil
            message = "目标未响应，等待复验"
            let first = failureSince ?? now
            failureSince = first
            return now.timeIntervalSince(first) >= Double(max(30, timeout))
        case .untested, .testing:
            break
        }
        return false
    }
}

/// Expose a separate authenticated SOCKS entry to sing-box. Only the private
/// upstream and its HTTP probe exist until this exact route passes verification.
/// Stopping this local-only relay also closes established TCP and UDP sessions.
@MainActor
private final class ClaudeRelay {
    let endpoint: ApplicationNodeEndpoint
    let upstream: ApplicationNodeEndpoint
    let probePort: Int
    let user: String
    let binary: URL
    let reservation: LocalTestPorts
    var monitor: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    private var process: Process?
    private var launchChecks = 0
    private var lastCheckEnd: ContinuousClock.Instant?

    /// The launch check deliberately uses the very same authenticated inbound
    /// as Claude. A counter interval spanning it cannot prove application use.
    func checkingLaunch(_ operation: () async -> ExitIPTester.ExitInfo?) async -> ExitIPTester.ExitInfo? {
        launchChecks += 1
        defer {
            launchChecks -= 1
            lastCheckEnd = .now
        }
        return await operation()
    }

    func includesLaunchCheck(queryStarted: ContinuousClock.Instant) -> Bool {
        if launchChecks != 0 { return true }
        guard let lastCheckEnd else { return false }
        if queryStarted >= lastCheckEnd { self.lastCheckEnd = nil }
        return true
    }

    init(upstream: ApplicationNodeEndpoint, probePort: Int, user: String, binary: URL) throws {
        self.upstream = upstream
        self.probePort = probePort
        self.user = user
        self.binary = binary
        reservation = try LocalTestPorts(count: 1)
        endpoint = ApplicationNodeEndpoint(port: reservation.ports[0], password: UUID().uuidString + UUID().uuidString)
    }

    func open() async throws {
        if process?.isRunning == true { return }
        try Task.checkCancellation()
        let config: [String: Any] = [
            "log": ["loglevel": "none"],
            "inbounds": [[
                "listen": "127.0.0.1", "port": endpoint.port, "protocol": "socks",
                "settings": ["auth": "password", "udp": true, "ip": "127.0.0.1",
                             "accounts": [["user": user, "pass": endpoint.password]]]
            ]],
            "outbounds": [[
                "protocol": "socks", "settings": XrayConfigBuilder.socksOutboundSettings(
                    host: "127.0.0.1", port: upstream.port, user: user, password: upstream.password)
            ]]
        ]
        let file = try XrayProcessManager.configDirectory().appendingPathComponent("app-relay-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try XrayConfigBuilder.writeJSON(config, to: file)
        let child = Process()
        child.executableURL = binary
        child.arguments = ["run", "-config", file.path]
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        reservation.release()
        try child.run()
        process = child
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await TCPTester.measure(host: "127.0.0.1", port: endpoint.port, timeout: 0.2) == nil {
            try Task.checkCancellation()
            guard process === child, child.isRunning, ContinuousClock.now < deadline else { throw XrayProcessError.notRunning }
            try await Task.sleep(for: .milliseconds(60))
        }
        try Task.checkCancellation()
        guard process === child, child.isRunning else { throw XrayProcessError.notRunning }
    }

    /// Verification runs every 30 seconds. Revoke even if a lookup stalls.
    func renew(until deadline: ContinuousClock.Instant, onLoss: @escaping @MainActor () -> Void) {
        expiry?.cancel()
        expiry = Task { [weak self] in
            while ContinuousClock.now < deadline, self?.process?.isRunning == true {
                let next = min(deadline, ContinuousClock.now.advanced(by: .seconds(1)))
                do { try await Task.sleep(until: next, clock: .continuous) } catch { return }
            }
            guard let self, !Task.isCancelled else { return }
            self.close()
            onLoss()
        }
    }

    func close() {
        expiry?.cancel()
        expiry = nil
        if let process, process.isRunning { process.terminate() }
        process = nil
    }

    func stop() {
        monitor?.cancel()
        monitor = nil
        close()
    }

    deinit {
        monitor?.cancel()
        expiry?.cancel()
        if let process, process.isRunning { process.terminate() }
    }
}

/// A dedicated, authenticated SOCKS inbound stays at the same address for the TUN
/// session. Changing one upstream only replaces that application's Xray child.
@MainActor
final class ApplicationNodeRoutes: ObservableObject {
    @Published private(set) var statuses: [String: ApplicationNodeStatus] = [:]
    @Published private(set) var sharedStatuses: [String: ApplicationNodeStatus] = [:]
    private var mainUsers: [String: String] = [:]
    private var relays: [String: ClaudeRelay] = [:]
    private(set) var egressEpoch = 0
    var claudeRecheckInterval: Duration = .seconds(30)
    var claudeValidity: Duration = .seconds(45)
    var verifyClaudeExit: (Int) async -> ExitIPTester.ExitInfo? = { port in
        guard var observation = await ExitIPTester.verifiedExit(proxyHost: "127.0.0.1", proxyPort: port, timeout: 6) else {
            return nil
        }
        observation.discardCountryFallback()
        if observation.countryCode == nil || (observation.countryCode == "UA" && observation.region == nil) {
            observation = await ExitIPTester.enriched(observation, proxyHost: "127.0.0.1", proxyPort: port)
        }
        return observation
    }
    var availableNodes: () -> [ProxyNode] = { [] }
    var currentSettings: (() -> AppSettings)?
    var onExitMetadata: ((UUID, NodeExitMetadata) -> Void)?
    var onIndependentProbe: ((UUID, String, AppProbeResult) -> Void)?
    var canProbe: () -> Bool = { true }
    var onUsage: ((SubscriptionTraffic.Usage, UUID, UUID, Date) -> Void)?
    private(set) var totalBytes = TrafficBytes()

    @MainActor
    private final class Route {
        let application: ProxyApplication
        var path: String { application.path }
        let isClaude: Bool
        let identity: ApplicationTrafficIdentity
        var policy: ApplicationNodePolicy
        let endpoint: ApplicationNodeEndpoint
        let probePort: Int
        let statsPort: Int
        let meterPort: Int
        let core: XrayProcessManager
        let version: String
        let binary: URL
        var reservation: LocalTestPorts?
        var monitor: Task<Void, Never>?
        var isClosing = false
        var traffic: SubscriptionTrafficSession?
        var pendingFailure = false
        var lastTarget: AppProbeTarget?
        var attempted = Set<UUID>()
        var retryAfter = Date.distantPast
        var nextCheck = Date.distantPast
        var nextExit = Date.distantPast
        var fingerprint: String?
        var status = ApplicationNodeStatus()

        init(application: ProxyApplication, identity: ApplicationTrafficIdentity, policy: ApplicationNodePolicy,
             binary: URL, version: String) throws {
            self.application = application
            isClaude = HealthApplication.claude.matches(application)
            self.identity = identity
            self.policy = policy
            self.binary = binary
            self.version = version
            core = XrayProcessManager(binaryURL: binary)
            let ports = try LocalTestPorts(count: 4)
            reservation = ports
            endpoint = ApplicationNodeEndpoint(port: ports.ports[0], password: UUID().uuidString + UUID().uuidString)
            probePort = ports.ports[1]
            statsPort = ports.ports[2]
            meterPort = ports.ports[3]
        }
    }

    private var routes: [String: Route] = [:]
    private var settings = AppSettings()
    private var version = SingBoxInstaller.version
    /// Node host names the running TUN resolves outside the tunnel.
    private var pinnedDomains: Set<String> = []
    var endpoints: [String: ApplicationNodeEndpoint] {
        var result = Dictionary(uniqueKeysWithValues: routes.values.map { ($0.identity.user, $0.endpoint) })
        for relay in relays.values { result[relay.user] = relay.endpoint }
        return result
    }
    var bridgePaths: [String] {
        routes.isEmpty ? [] : [SingBoxBridgeBinary.installedURL(version: version).resolvingSymlinksInPath().path]
    }
    var bootstrapDomains: [String] {
        routes.isEmpty && settings.isolatesApplicationDNS != true ? [] : pinnedDomains.sorted()
    }

    /// Changing to a node the TUN cannot resolve on its own needs a new TUN.
    func canResolve(_ policy: ApplicationNodePolicy, for path: String) -> Bool {
        guard let route = routes[path] else { return false }
        return Self.hosts(of: candidates(for: route, policy: policy)).isSubset(of: pinnedDomains)
    }

    private static func hosts(of nodes: [ProxyNode]) -> Set<String> {
        Set(nodes.map { $0.server.lowercased() }.filter { !$0.isEmpty && LocationRouteEvidence.family(of: $0) == nil })
    }

    func path(for application: HealthApplication) -> String? {
        settings.proxyApplications.first { routes[$0.path] != nil && application.matches($0) }?.path
    }

    func probePort(for application: HealthApplication, main: Int?) -> Int? {
        guard let path = path(for: application) else {
            if let shared = mainStatus(for: application), !shared.isRunning { return nil }
            return main
        }
        guard let route = routes[path], statuses[path]?.isRunning == true else { return nil }
        return route.probePort
    }

    func probePort(path: String) -> Int? {
        statuses[path]?.isRunning == true ? routes[path]?.probePort : nil
    }

    /// The network changed. Measure every exit again before using it as a location.
    func invalidateEgress() {
        egressEpoch += 1
        for relay in relays.values { relay.stop() }
        for path in mainUsers.keys {
            sharedStatuses[path]?.invalidateMeasurements()
            if let relay = relays[path], sharedStatuses[path] != nil {
                startVerification(relay, path: path)
            }
        }
        for route in routes.values {
            route.status.invalidateMeasurements()
            route.nextExit = .distantPast
            route.nextCheck = .distantPast
            route.pendingFailure = false
            guard !route.isClosing, statuses[route.path]?.nodeID != nil else { continue }
            if let relay = relays[route.path] {
                startVerification(relay, path: route.path)
            } else {
                publish(route)
            }
        }
    }

    func startedAt(for application: HealthApplication) -> Date? {
        if let path = path(for: application) { return statuses[path]?.started }
        return mainStatus(for: application)?.started
    }

    func mainStatus(for application: HealthApplication) -> ApplicationNodeStatus? {
        guard let app = settings.proxyApplications.first(where: { mainUsers[$0.path] != nil && application.matches($0) })
        else { return nil }
        return sharedStatuses[app.path]
    }

    func verifyLaunchExit(path: String, port: Int) async -> ExitIPTester.ExitInfo? {
        guard let relay = relays[path], (statuses[path] ?? sharedStatuses[path])?.isRunning == true else { return nil }
        return await relay.checkingLaunch {
            await ExitIPTester.verifiedExit(proxyHost: "127.0.0.1", proxyPort: port, timeout: 6)
        }
    }

    /// Queue a single check on the existing monitor. The batch rankings stay untouched.
    func requestProbe(for path: String) -> Bool {
        guard let route = routes[path], statuses[path]?.isRunning == true, !route.status.isProbing,
              canProbe(), (currentSettings?() ?? settings).automaticAppProbeTargets.contains(where: { $0.id == path })
        else { return false }
        route.status.isProbing = true
        publish(route)
        return true
    }

    func prepare(settings: AppSettings, identities: [ApplicationTrafficIdentity], binary: URL,
                 mainEndpoint: ApplicationNodeEndpoint? = nil, mainProbePort: Int? = nil) throws {
        guard routes.isEmpty && mainUsers.isEmpty else { throw ApplicationProxyError.invalid("请先停止原有独立节点。") }
        self.settings = settings
        // Every available node, so that a later change only restarts one forwarder.
        pinnedDomains = Self.hosts(of: availableNodes())
        guard settings.connectionCaptureMode == .applications else { return }
        version = SingBoxInstaller.selectedVersion
        var prepared: [String: Route] = [:]
        var shared: [String: String] = [:]
        var gates: [String: ClaudeRelay] = [:]
        var users = Set<String>()
        for app in settings.proxyApplications {
            let policy = settings.applicationPolicy(app.path)
            guard let identity = identities.first(where: { $0.pathRegex == app.pathRegex }),
                  users.insert(identity.user).inserted else {
                throw ApplicationProxyError.invalid("无法唯一识别 \(app.name) 的接管路径。")
            }
            if policy.selection == .main {
                shared[app.path] = identity.user
                if HealthApplication.claude.matches(app) {
                    guard let mainEndpoint, let mainProbePort else { throw ApplicationProxyError.invalid("缺少 Claude 出口验证入口。") }
                    gates[app.path] = try ClaudeRelay(upstream: mainEndpoint, probePort: mainProbePort, user: identity.user, binary: binary)
                }
            } else {
                let route = try Route(application: app, identity: identity, policy: policy, binary: binary, version: version)
                prepared[app.path] = route
                if route.isClaude {
                    gates[app.path] = try ClaudeRelay(upstream: route.endpoint, probePort: route.probePort, user: identity.user, binary: binary)
                }
            }
        }
        routes = prepared
        mainUsers = shared
        relays = gates
        statuses = prepared.mapValues(\.status)
    }

    func activate(mainNode: UUID? = nil) {
        if let mainNode {
            sharedStatuses = mainUsers.mapValues { _ in .init(nodeID: mainNode, started: Date(), message: "等待主节点探测") }
            for path in mainUsers.keys {
                if let relay = relays[path] { startVerification(relay, path: path) }
            }
        }
        for route in routes.values where route.monitor == nil {
            monitor(route)
        }
    }

    func recordMainTraffic(_ snapshot: XrayTrafficSnapshot, epoch: Int, queryStarted: ContinuousClock.Instant = .now) {
        guard !mainUsers.isEmpty, epoch == egressEpoch, canProbe() else { return }
        let now = Date()
        var updated = sharedStatuses
        for (path, user) in mainUsers {
            guard var status = sharedStatuses[path], status.isRunning else { continue }
            let bytes = snapshot.applications[user] ?? status.previousCounters
            let checking = relays[path]?.includesLaunchCheck(queryStarted: queryStarted) ?? false
            _ = status.recordApplicationTraffic(.init(uploadBytes: bytes.upload, downloadBytes: bytes.download),
                                                at: now, includesLaunchCheck: checking)
            updated[path] = status
        }
        if updated != sharedStatuses { sharedStatuses = updated }
    }

    func recordMainLatency(_ latency: Int?, epoch: Int, host: String? = nil) {
        guard !mainUsers.isEmpty, epoch == egressEpoch, canProbe() else { return }
        let now = Date()
        sharedStatuses = sharedStatuses.mapValues { status in
            guard status.isRunning else { return status }
            var value = status
            value.latency = latency
            value.testedAt = now
            value.testedHost = host
            value.failureSince = latency == nil ? status.failureSince ?? now : nil
            value.message = latency == nil ? "主节点探测失败" : "主节点可达"
            return value
        }
    }

    private func setGateStatus(_ path: String, phase: ApplicationNodeStatus.Phase, message: String,
                               exit: ExitIPTester.ExitInfo? = nil) {
        guard var value = routes[path]?.status ?? sharedStatuses[path] else { return }
        if let exit {
            if !value.isRunning {
                value.started = Date()
                value.phase = .waiting
                value.message = "地区已验证，等待探测"
                routes[path]?.nextCheck = .distantPast
            }
            value.exitIP = exit.ip
            value.exitCountryCode = exit.nodeMetadata?.measuredIPCountryCode
            value.recordEgress(exit, at: .now)
        } else {
            value.invalidateMeasurements()
            value.needsTrafficBaseline = value.applicationTraffic != nil
            value.started = nil
            value.phase = phase
            value.message = message
        }
        if let route = routes[path] {
            route.status = value
            publish(route)
        } else if sharedStatuses[path] != value {
            sharedStatuses[path] = value
        }
    }

    private func startVerification(_ relay: ClaudeRelay, path: String) {
        relay.stop()
        setGateStatus(path, phase: .verifying, message: "正在验证 Claude 出口地区")
        relay.monitor = Task { @MainActor [weak self, weak relay] in
            while let self, let relay, !Task.isCancelled {
                let delay = await self.checkExit(relay, path: path)
                do { try await Task.sleep(for: delay) } catch { return }
            }
        }
    }

    /// No saved country or prior observation authorizes a new connection.
    private func checkExit(_ relay: ClaudeRelay, path: String) async -> Duration {
        guard canProbe() else {
            relay.close()
            setGateStatus(path, phase: .verifying, message: "等待网络恢复后验证出口")
            return .seconds(2)
        }
        let epoch = egressEpoch
        let route = routes[path]
        let nodeID = route?.status.nodeID ?? sharedStatuses[path]?.nodeID
        func current() -> Bool {
            !Task.isCancelled && epoch == egressEpoch && relays[path] === relay
                && (route?.status.nodeID ?? sharedStatuses[path]?.nodeID) == nodeID
        }
        func deny(_ reason: String) -> Duration {
            relay.close()
            setGateStatus(path, phase: .paused, message: reason)
            return .seconds(12)
        }
        let pendingUntil = ContinuousClock.now.advanced(by: claudeValidity)
        var observation = await verifyClaudeExit(relay.probePort)
        guard current() else { return .seconds(2) }
        observation?.discardCountryFallback()
        guard canProbe(), ContinuousClock.now < pendingUntil, let exit = observation, let metadata = exit.nodeMetadata,
              metadata.measuredIPCountryCode != nil else {
            return deny("无法确认 Claude 出口地区，已暂停转发")
        }
        guard ClaudeRegionPolicy.allowsExit(metadata) else {
            let delay = deny("出口不在 Claude 支持范围内，已暂停转发")
            if let route, let nodeID,
               let node = availableNodes().first(where: { $0.id == nodeID }),
               NodeFingerprint.make(from: node) == route.fingerprint {
                onExitMetadata?(nodeID, metadata)
            }
            return delay
        }
        if let route {
            guard var node = availableNodes().first(where: { $0.id == nodeID }),
                  NodeFingerprint.make(from: node) == route.fingerprint else {
                return deny("节点已变化，等待重新验证")
            }
            let latest = metadata.updatingIPRegion(previous: node.exitMetadata)
            if latest != node.exitMetadata { onExitMetadata?(node.id, latest) }
            node.exitMetadata = latest
            guard route.policy.permits(node, settings: currentSettings?() ?? settings, checkClaude: true) else {
                return deny("出口不符合应用地区设置，已暂停转发")
            }
        }
        do {
            try await relay.open()
        } catch {
            guard current() else { return .seconds(2) }
            return deny("Claude 本地入口不可用，已暂停转发")
        }
        guard current() else { return .seconds(2) }
        guard canProbe() else { return deny("网络不可用，已暂停转发") }
        let approved = ContinuousClock.now
        relay.renew(until: approved.advanced(by: claudeValidity)) { [weak self] in
            self?.setGateStatus(path, phase: .paused, message: "出口验证已失效，已暂停转发")
        }
        setGateStatus(path, phase: .waiting, message: "", exit: exit)
        // Optional location details never extend the admission deadline.
        if let route, route.status.located(exit.ip) == nil, exit.latitude == nil || exit.timeZoneID == nil {
            let detail = await ExitIPTester.enriched(exit, proxyHost: "127.0.0.1", proxyPort: relay.probePort)
            if current(), route.status.isRunning, detail.ip == exit.ip, detail.countryCode == exit.countryCode {
                route.status.recordEgress(detail, at: .now)
                publish(route)
            }
        }
        return max(.zero, ContinuousClock.now.duration(to: approved.advanced(by: claudeRecheckInterval)))
    }

    /// Only an existing independent route can reuse its authenticated TUN endpoint.
    /// Serialize successive edits with the old monitor, including an in-flight core start.
    func changePolicy(_ policy: ApplicationNodePolicy, for path: String) throws {
        guard policy.selection != .main, let route = routes[path], route.monitor != nil else {
            throw ApplicationProxyError.invalid("此节点设置需要重新建立应用接管。")
        }
        guard !candidates(for: route, policy: policy).isEmpty else {
            throw ApplicationProxyError.invalid("所选节点当前不可用，请刷新测试结果或重新选择。")
        }
        relays[path]?.stop()
        statuses[path] = .init(phase: .switching, message: "正在切换独立节点")
        monitor(route, replacingWith: policy)
    }

    private func monitor(_ route: Route, replacingWith policy: ApplicationNodePolicy? = nil) {
        let previous = route.monitor
        previous?.cancel()
        route.monitor = Task { @MainActor [weak self, weak route] in
            if let policy {
                await previous?.value
                guard let self, let route, !Task.isCancelled else { return }
                await self.close(route)
                guard !Task.isCancelled else { return }
                route.policy = policy
                route.status = .init()
                route.attempted.removeAll()
                route.pendingFailure = false
                route.retryAfter = .distantPast
            }
            while let self, let route, !Task.isCancelled {
                await self.tick(route)
                if Task.isCancelled { break }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func stop() async {
        for relay in relays.values { relay.stop() }
        relays.removeAll()
        mainUsers.removeAll()
        sharedStatuses.removeAll()
        egressEpoch += 1
        let previous = Array(routes.values)
        routes.removeAll()
        statuses.removeAll()
        for route in previous { route.monitor?.cancel() }
        for route in previous {
            await route.monitor?.value
            await close(route)
        }
        totalBytes = TrafficBytes()
        pinnedDomains = []
        settings = AppSettings()
    }

    /// An independently routed app must never trigger the main connection's recovery.
    func handleFailure(_ application: HealthApplication) -> String? {
        guard let path = path(for: application), let route = routes[path] else { return nil }
        guard route.policy.selection == .automatic else { return "\(application.displayName) 使用固定节点，未自动切换" }
        if route.status.isRunning { route.pendingFailure = true }
        return "\(application.displayName) 独立恢复中，其他应用保持连接"
    }

    private func candidates(for route: Route, policy: ApplicationNodePolicy? = nil) -> [ProxyNode] {
        let live = currentSettings?() ?? settings
        let target = live.automaticAppProbeTargets.first { $0.id == route.path }
        return (policy ?? route.policy).candidates(in: availableNodes(), target: target, settings: live,
                                                   application: route.application)
    }

    private func publish(_ route: Route) {
        if !Task.isCancelled, routes[route.path] === route, statuses[route.path] != route.status {
            statuses[route.path] = route.status
        }
    }

    private func tick(_ route: Route) async {
        defer { publish(route) }
        let live = currentSettings?() ?? settings
        if let id = route.status.nodeID {
            let node = availableNodes().first { $0.id == id }
            let allowed = node.map {
                route.policy.permits($0, settings: live, checkClaude: route.isClaude) && NodeFingerprint.make(from: $0) == route.fingerprint
            } ?? false
            let alive = await route.core.isRunning()
            guard !Task.isCancelled else { return }
            if !allowed || !alive {
                if allowed && route.policy.selection == .automatic && live.autoFailover { route.attempted.insert(id) }
                await close(route)
                route.status = .init(phase: .paused, message: allowed ? "独立内核已退出" : "节点已变更或不可用")
                route.retryAfter = allowed ? Date().addingTimeInterval(2) : .distantPast
            }
        }
        guard !Task.isCancelled else { return }
        if route.status.nodeID == nil {
            guard Date() >= route.retryAfter else { return }
            let ordered = candidates(for: route)
            guard let next = ordered.first(where: { !route.attempted.contains($0.id) }) else {
                route.status.phase = .paused
                if !ordered.isEmpty {
                    route.status.message = "已尝试所有节点，稍后重试"
                } else if route.isClaude {
                    route.status.message = "没有合格的 Claude 节点，请检查实测出口地区和连通性"
                } else {
                    route.status.message = route.policy.selection == .automatic
                        ? "无合格节点，检查测试来源和地区并复测" : "固定节点不可用，等待恢复"
                }
                route.retryAfter = Date().addingTimeInterval(ordered.isEmpty ? 5 : 30)
                route.attempted.removeAll()
                return
            }
            await replace(route, with: next)
            return
        }

        if !route.status.isRunning {
            if route.status.phase == .paused, route.policy.selection == .automatic, live.autoFailover,
               let id = route.status.nodeID, Date() >= route.retryAfter {
                route.attempted.insert(id)
                if let next = candidates(for: route).first(where: { !route.attempted.contains($0.id) }) {
                    await replace(route, with: next)
                } else {
                    route.attempted.removeAll()
                    route.retryAfter = Date().addingTimeInterval(30)
                }
            }
            return
        }
        let sampleEpoch = egressEpoch
        let start = route.status.started
        await sample(route)
        guard sampleEpoch == egressEpoch, start == route.status.started else { return }
        guard !Task.isCancelled, canProbe() else {
            route.status.isProbing = false
            if route.status.latency != nil || route.status.exitIP != nil || route.status.failureSince != nil {
                route.status.invalidateMeasurements()
                route.nextCheck = .distantPast
                route.nextExit = .distantPast
            }
            route.pendingFailure = false
            return
        }
        if !live.autoFailover { route.pendingFailure = false }
        let target = live.automaticAppProbeTargets.first { $0.id == route.path }
        if target != route.lastTarget {
            route.lastTarget = target
            route.status.latency = nil
            route.status.testedAt = nil
            route.status.testedHost = nil
            route.status.failureSince = nil
            route.status.message = "等待探测"
            route.nextCheck = .distantPast
        }
        let scheduled = Date() >= route.nextCheck || (route.pendingFailure && Date() >= route.retryAfter)
        if scheduled || route.status.isProbing {
            var failed = false
            if let target {
                route.status.isProbing = true
                publish(route)
                let result = await AppProbeRunner.probeOne(target: target, proxyHost: "127.0.0.1",
                    httpPort: route.probePort, socksPort: nil, timeout: TimeInterval(max(1, live.appProbeTimeoutSeconds)))
                guard sampleEpoch == egressEpoch, start == route.status.started else { return }
                route.status.isProbing = false
                guard !Task.isCancelled, canProbe(),
                      (currentSettings?() ?? settings).automaticAppProbeTargets.contains(target) else { return }
                failed = route.status.observe(result, now: Date(), timeout: live.connectTimeoutSeconds)
                if let id = route.status.nodeID, let fingerprint = route.fingerprint,
                   result.status == .ok || result.status == .failed {
                    onIndependentProbe?(id, fingerprint, result)
                }
                if result.status == .ok, !route.pendingFailure { route.attempted.removeAll() }
            } else {
                route.status.isProbing = false
                route.status.latency = nil
                route.status.failureSince = nil
                route.status.message = "未启用此应用的测试地址"
            }
            if scheduled { route.nextCheck = Date().addingTimeInterval(15) }
            if scheduled, (route.pendingFailure || failed), (currentSettings?() ?? settings).autoFailover, route.policy.selection == .automatic,
               let id = route.status.nodeID, Date() >= route.retryAfter {
                route.pendingFailure = false
                route.attempted.insert(id)
                if let next = candidates(for: route).first(where: { !route.attempted.contains($0.id) }) {
                    await replace(route, with: next)
                    return
                }
                route.status.message = "暂无可用备用节点，等待复验"
                route.attempted.removeAll()
                route.retryAfter = Date().addingTimeInterval(30)
            }
        }
        guard !route.isClaude, !Task.isCancelled, Date() >= route.nextExit else { return }
        publish(route)
        let epoch = egressEpoch
        var exit = await ExitIPTester.verifiedExit(proxyHost: "127.0.0.1", proxyPort: route.probePort, timeout: 6)
        if let found = exit, found.latitude == nil || found.timeZoneID == nil || found.isCountryFallback,
           route.status.located(found.ip) == nil {
            exit = await ExitIPTester.enriched(found, proxyHost: "127.0.0.1", proxyPort: route.probePort)
        }
        // A measurement that spans a network change is repeated on the next tick.
        guard !Task.isCancelled, epoch == egressEpoch else { return }
        if let exit { route.status.recordEgress(exit, at: Date()) }
        route.status.exitIP = ExitIPTester.validIP(exit?.ip)
        route.status.exitCountryCode = exit?.nodeMetadata?.measuredIPCountryCode
        route.nextExit = Date().addingTimeInterval(route.status.exitIP == nil ? 30 : 120)

    }

    private func replace(_ route: Route, with node: ProxyNode) async {
        let switching = route.status.nodeID != nil || statuses[route.path]?.phase == .switching
        route.pendingFailure = false
        await close(route)
        route.status = .init(phase: switching ? .switching : .waiting, message: "正在连接独立节点")
        publish(route)
        do {
            try Task.checkCancellation()
            guard NodeConfigChecker.validate(node).0 else { throw ApplicationProxyError.invalid("节点配置不可用") }
            let config = try Self.config(node: node, user: route.identity.user, endpoint: route.endpoint,
                probePort: route.probePort, statsPort: route.statsPort, meterPort: route.meterPort)
            let file = try XrayProcessManager.configDirectory().appendingPathComponent("app-node-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: file) }
            try XrayConfigBuilder.writeJSON(config, to: file)
            route.reservation?.release()
            route.reservation = nil
            try await route.core.start(configURL: file, activeNode: node, bridgeVersion: route.version)
            try Task.checkCancellation()
            // A first launch can still be waiting on macOS verification after Process.run().
            let deadline = ContinuousClock.now.advanced(by: .seconds(8))
            for port in [route.endpoint.port, route.probePort, route.statsPort] {
                while await TCPTester.measure(host: "127.0.0.1", port: port, timeout: 0.2) == nil {
                    try Task.checkCancellation()
                    guard ContinuousClock.now < deadline, await route.core.isRunning() else {
                        throw XrayProcessError.notRunning
                    }
                    try await Task.sleep(for: .milliseconds(80))
                }
            }
            try Task.checkCancellation()
            guard await route.core.isRunning() else { throw XrayProcessError.notRunning }
            route.fingerprint = NodeFingerprint.make(from: node)
            route.status = .init(nodeID: node.id, started: Date(), message: "已启动，等待探测")
            if let relay = relays[route.path] { startVerification(relay, path: route.path) }
            route.traffic = node.subscriptionID.map {
                SubscriptionTrafficSession(subscriptionID: $0, applications: [route.identity], nodeID: node.id)
            }
            route.nextCheck = .distantPast
            route.nextExit = .distantPast
            route.retryAfter = .distantPast
        } catch {
            await route.core.stop()
            if route.policy.selection == .automatic && (currentSettings?() ?? settings).autoFailover {
                route.attempted.insert(node.id)
            }
            route.status = .init(phase: .paused, message: "独立节点启动失败，等待重试")
            route.retryAfter = Date().addingTimeInterval(5)
        }
    }

    static func config(node: ProxyNode, user: String, endpoint: ApplicationNodeEndpoint, probePort: Int,
                       statsPort: Int, meterPort: Int) throws -> [String: Any] {
        let ports = XrayConfigBuilder.LocalPorts(socksHost: "127.0.0.1", socksPort: 0, httpHost: "127.0.0.1", httpPort: 0)
        var config = try XrayConfigBuilder.build(node: node, ports: ports, routingMode: .global, probePort: probePort,
            applicationProxy: (endpoint.port, endpoint.password),
            subscriptionTrafficProxy: node.subscriptionID == nil ? nil : (meterPort, endpoint.password),
            applicationTrafficUsers: [user], statsPort: statsPort)
        // No general-purpose HTTP/SOCKS inbounds for the extra children.
        var inbounds = config["inbounds"] as? [[String: Any]] ?? []
        inbounds.removeAll { ["socks-in", "http-in"].contains($0["tag"] as? String ?? "") }
        config["inbounds"] = inbounds
        return config
    }

    private func sample(_ route: Route) async {
        let epoch = egressEpoch
        let start = route.status.started
        let queryStarted = ContinuousClock.now
        guard let id = route.status.nodeID, await route.core.isRunning(),
              let snapshot = await XrayStatsClient.queryInboundTraffic(apiPort: route.statsPort, binaryURL: route.binary) else { return }
        let now = Date()
        if epoch != egressEpoch || start != route.status.started || !canProbe() {
            route.status.needsTrafficBaseline = true
        }
        let checking = relays[route.path]?.includesLaunchCheck(queryStarted: queryStarted) ?? false
        totalBytes.add(route.status.recordApplicationTraffic(snapshot, at: now, includesLaunchCheck: checking))
        if var traffic = route.traffic {
            let usage = traffic.delta(snapshot, at: now)
            route.traffic = traffic
            onUsage?(usage, traffic.subscriptionID, id, now)
        }
    }

    private func close(_ route: Route) async {
        route.isClosing = true
        defer { route.isClosing = false }
        relays[route.path]?.stop()
        await sample(route)
        await route.core.stop()
        route.traffic = nil
    }
}
