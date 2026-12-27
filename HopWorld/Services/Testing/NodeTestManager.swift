import Foundation

enum TestRunPhase: Equatable, Sendable {
    case idle
    case running
    case paused
    case finished

    var displayName: String {
        switch self {
        case .idle: return "空闲"
        case .running: return "测试中"
        case .paused: return "已暂停"
        case .finished: return "已完成"
        }
    }
}

struct NodeTestRunSummary: Equatable, Sendable {
    var totalCount: Int
    var availableCount: Int
    /// 连通探测不通。
    var unavailableCount: Int
    /// 配置/客户端无法测。
    var failedCount: Int
    var durationSeconds: Int
    /// 本轮逐条结果（名称 · 档次 · 延迟 / 失败或不可用原因）。
    var detailLines: [String] = []
    /// 按速度档次或完整失败原因统计本轮节点数。
    var resultCounts: [String: Int] = [:]
    /// 缺少测速核心时展示的安装指引。
    var installGuidance: String? = nil

    static func category(for result: NodeTestResult) -> String {
        if result.success {
            let tier = NodeTestStatus.from(latencyMs: result.primaryLatency ?? 0).displayName
            return "可用（\(tier)）"
        }
        let status = result.isConfigFailure ? "失败" : "不可用"
        let reason = result.errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !reason.isEmpty, reason != "TCP_PASS" else { return status }
        return "\(status)（\(reason)）"
    }

    var message: String {
        var parts: [String] = []
        if let installGuidance, !installGuidance.isEmpty {
            parts.append(installGuidance)
            parts.append("")
        }
        parts += resultCounts.sorted {
            $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
        }.map { "\($0.key)：\($0.value) 个" }
        if parts.last?.isEmpty != true && !resultCounts.isEmpty {
            parts.append("")
        }
        parts.append("可用：\(availableCount)    不可用：\(unavailableCount)    失败：\(failedCount)")
        parts.append("耗时：\(max(0, durationSeconds)) 秒")
        return parts.joined(separator: "\n")
    }
}

/// A batch uses one temporary core. The alternate inbound is idle unless
/// the original request stalls or fails. It never becomes a second node.
struct NodeProbeRoute: Sendable {
    let node: ProxyNode
    let localPort: Int
    let alternatePort: Int?

    /// A multi-address node may briefly occupy two dial slots. Account for
    /// that without reducing the budget for batches of ordinary nodes.
    static func concurrency(_ requested: Int, routes: [NodeProbeRoute]) -> Int {
        let alternates = routes.filter { $0.alternatePort != nil }.count
        return max(1, requested - min(alternates, requested / 2))
    }

    static func prepare(_ nodes: [ProxyNode], file: URL, verbose: Bool = false) async throws
        -> (routes: [NodeProbeRoute], reservation: LocalTestPorts) {
        let addresses = await BridgeAddresses.resolve(nodes)
        try Task.checkCancellation()
        let alternates = nodes.map { alternative(for: $0, addresses: addresses) }
        let reservation = try LocalTestPorts(count: nodes.count + alternates.compactMap { $0 }.count)
        var mapped = Array(zip(nodes, reservation.ports))
        var routes: [NodeProbeRoute] = []
        for (index, node) in nodes.enumerated() {
            var alternatePort: Int?
            if let alternate = alternates[index] {
                let port = reservation.ports[mapped.count]
                alternatePort = port
                mapped.append((alternate, port))
            }
            routes.append(NodeProbeRoute(node: node, localPort: mapped[index].1, alternatePort: alternatePort))
        }
        try await XrayConfigBuilder.writeTestConfig(nodes: mapped, to: file, verbose: verbose)
        return (routes, reservation)
    }

    static func alternative(for node: ProxyNode, addresses: [String: [String]]) -> ProxyNode? {
        guard BridgeAddresses.eligible(node), let ips = addresses[node.server], ips.count > 1 else { return nil }
        var copy = node
        copy.sni = node.sni ?? node.server
        copy.server = ips[1]
        return copy
    }

    /// Prefer the working inbound. A second address of this same node may
    /// supply a fresh exit if the first one stalls after the app check.
    func exit(after port: Int, timeout: TimeInterval, enrich: Bool) async -> ExitIPTester.ExitInfo {
        let (verifiedPort, info) = await probe(timeout: timeout, preferredPort: port,
                                               success: { $0?.ip != nil }) { candidate, budget in
            await ExitIPTester.verifiedExit(proxyHost: "127.0.0.1", proxyPort: candidate, timeout: budget)
        }
        guard let info else { return .init() }
        guard enrich else { return info }
        return await ExitIPTester.enriched(info, proxyHost: "127.0.0.1", proxyPort: verifiedPort, timeout: timeout)
    }

    /// Both requests share the configured time budget. Keep the primary
    /// diagnostic if neither address works.
    func probe<Value: Sendable>(timeout: TimeInterval, preferredPort: Int? = nil,
                                success: @escaping @Sendable (Value) -> Bool,
                                run: @escaping @Sendable (Int, TimeInterval) async -> Value) async -> (Int, Value) {
        guard let alternatePort, timeout >= 1, !Task.isCancelled else {
            return (localPort, await run(localPort, timeout))
        }
        let (primary, backup) = preferredPort == alternatePort ? (alternatePort, localPort) : (localPort, alternatePort)
        let delay = preferredPort == nil ? min(0.8, timeout / 3) : min(2, timeout / 2)
        return await withTaskGroup(of: (Int, Value)?.self) { group in
            group.addTask { (primary, await run(primary, timeout)) }
            group.addTask {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return nil }
                return (backup, await run(backup, timeout - delay))
            }
            var original: (Int, Value)?
            for await response in group {
                guard let response else { continue }
                if success(response.1) {
                    group.cancelAll()
                    return response
                }
                if response.0 == primary { original = response }
            }
            // The primary task always returns a value, including on cancellation.
            return original!
        }
    }
}

enum AppProbeExitPolicy: Sendable {
    case none, missing, always

    func needsExit(for node: ProxyNode) -> Bool {
        switch self {
        case .none: return false
        case .missing: return node.exitMetadata?.measuredIPCountryCode == nil
        case .always: return true
        }
    }
}

private struct AppProbeBatchOutcome: Sendable {
    var id: UUID
    var summary: AppProbeSummary
}

@MainActor
final class NodeTestManager: ObservableObject {
    @Published var phase: TestRunPhase = .idle
    @Published var isTesting = false
    @Published var progress: Double = 0
    @Published var testedCount = 0
    @Published var totalCount = 0
    @Published var availableCount = 0
    @Published var unavailableCount = 0
    @Published var failedCount = 0
    @Published var statusText = ""
    /// Counts behind the published fields. `record` updates these every node and
    /// copies them to the published fields a few times a second.
    private var countedTested = 0
    private var countedAvailable = 0
    private var countedUnavailable = 0
    private var countedFailed = 0
    private var progressInterfaceTask: Task<Void, Never>?
    /// 当前会话尚未测完的节点 ID（暂停后用于继续）。
    @Published private(set) var remainingNodeIDs: [UUID] = []
    @Published var lastFinishedSummary: NodeTestRunSummary?
    @Published var showFinishedAlert = false
    /// 本轮因缺少 Xray 核心而降级；UI 应引导用户安装。
    @Published private(set) var needsXrayInstall = false
    /// 为 true 时不弹「测试完成」提示（定时/更新后自动测速）。
    private var suppressFinishedAlert = false

    /// Application reachability through the current local proxy (Google / ChatGPT / …).
    @Published var appProbePhase: AppProbePhase = .idle
    @Published var appProbeResults: [AppProbeResult] = AppProbeTarget.allCases.map(AppProbeResult.placeholder)
    @Published var appProbeStatusText = "请先连接节点后再探测"
    /// Node that was used for the last / in-progress app probe.
    @Published var appProbeNodeLabel: String? = nil
    @Published private(set) var appProbeNodeID: UUID?

    private var pauseRequested = false
    private var stopRequested = false
    /// Set when the user aborts a run. Callers must not start follow-up probes.
    private var userStopRequested = false
    private var sessionStartedAt: Date?
    private var sessionNodeNames: [UUID: String] = [:]
    private var sessionDetailLines: [String] = []
    private var sessionResultCounts: [String: Int] = [:]
    private var failureLog = NodeTestFailureLog()
    private var appProbeTask: Task<Void, Never>?
    private var appProbeGeneration = 0
    private var sessionTask: Task<Void, Never>?
    private var singleTestTasks: [UUID: Task<NodeTestResult, Never>] = [:]
    /// 每个订阅组开始测速前回调，便于 UI 只把当前组标成「测试中」。
    var onSubscriptionGroupStarting: (([UUID]) -> Void)?
    private let xray: XrayProcessManager
    private let binaryOverride: URL?
    private let testDirectory: URL

    init(binaryURL: URL? = nil, testDirectory: URL? = nil) {
        binaryOverride = binaryURL
        xray = XrayProcessManager(binaryURL: binaryURL)
        self.testDirectory = testDirectory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("HopWorld-batch-\(UUID().uuidString)", isDirectory: true)
    }

    var canPause: Bool { phase == .running }
    /// 定时测速会话。暂停后继续、以及设置里的订阅/节点范围变更，都按当前范围裁剪剩余节点。
    private(set) var followsScheduledScope = false
    private var scheduledAllowance: Set<UUID>?
    var sessionNodeIDs: Set<UUID> { Set(sessionNodeNames.keys) }
    var canResume: Bool { phase == .paused && !remainingNodeIDs.isEmpty }
    var canRetest: Bool { phase != .running }
    var isProbingApps: Bool { appProbePhase == .running }
    var appProbeCompletedCount: Int {
        appProbeResults.filter { $0.status == .ok || $0.status == .failed }.count
    }

    func pause() {
        guard phase == .running else { return }
        pauseRequested = true
        sessionTask?.cancel()
        statusText = "正在暂停…"
    }

    /// Abort the current run. Unfinished nodes are dropped instead of staying paused.
    func stop() {
        guard phase == .running else { return }
        stopRequested = true
        userStopRequested = true
        pauseRequested = false
        sessionTask?.cancel()
        statusText = "正在停止…"
    }

    func consumeUserStop() -> Bool {
        let value = userStopRequested
        userStopRequested = false
        return value
    }

    /// 静默测应用连通，不改测试中心 UI；供自动优选补数据。
    func measureAppProbe(
        for node: ProxyNode,
        timeout: TimeInterval,
        targets: [AppProbeTarget] = AppProbeTarget.allCases
    ) async -> (okCount: Int, bestLatencyMs: Int?, passedIDs: Set<String>)? {
        guard let summary = await measureAppProbes(for: [node], timeout: timeout, targets: targets)[node.id] else { return nil }
        return (summary.okCount, summary.bestLatencyMs, summary.passedIDs)
    }

    /// 一批节点共用一个临时核心。逐个节点重启 xray / sing-box 会占满 CPU，并让界面每个结果都整表刷新。
    func measureAppProbes(
        for nodes: [ProxyNode],
        timeout: TimeInterval,
        targets: [AppProbeTarget],
        exitPolicy: AppProbeExitPolicy = .none,
        concurrency: Int = 1,
        onEach: (@MainActor (UUID, AppProbeSummary?) -> Void)? = nil
    ) async -> [UUID: AppProbeSummary] {
        guard !nodes.isEmpty, !targets.isEmpty else { return [:] }
        if binaryOverride == nil { _ = try? await XrayInstaller.ensureInstalled() }
        let discoveredBinary = binaryOverride == nil ? await XrayProcessManager.resolveBinaryURLForTesting() : nil
        guard !Task.isCancelled, binaryOverride ?? discoveredBinary != nil else { return [:] }
        return await probeAppBatch(nodes, timeout: timeout, targets: targets, exitPolicy: exitPolicy, concurrency: concurrency, onEach: onEach)
    }

    private func probeAppBatch(
        _ nodes: [ProxyNode],
        timeout: TimeInterval,
        targets: [AppProbeTarget],
        exitPolicy: AppProbeExitPolicy,
        concurrency: Int = 1,
        onEach: (@MainActor (UUID, AppProbeSummary?) -> Void)? = nil
    ) async -> [UUID: AppProbeSummary] {
        let valid = nodes.filter { NodeConfigChecker.validate($0).0 }
        let validIDs = Set(valid.map(\.id))
        for node in nodes where !validIDs.contains(node.id) {
            onEach?(node.id, nil)
        }
        guard !valid.isEmpty else { return [:] }
        let xray = XrayProcessManager(binaryURL: binaryOverride)
        do {
            let file = testDirectory.appendingPathComponent("app-probe-auto-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: file) }
            let (mapped, reservation) = try await NodeProbeRoute.prepare(valid, file: file)
            try Task.checkCancellation()
            reservation.release()
            try await xray.start(configURL: file)
            guard await waitForTestPorts(reservation.ports, timeout: 3) else {
                await xray.stop()
                return await recoverAppProbeBatch(valid, error: XrayProcessError.startFailed("本地探测端口未就绪"), timeout: timeout, targets: targets, exitPolicy: exitPolicy, concurrency: concurrency, onEach: onEach)
            }

            var summaries: [UUID: AppProbeSummary] = [:]
            let slots = NodeProbeRoute.concurrency(concurrency, routes: mapped)
            await BatchProbeScheduler.run(mapped, concurrency: slots) { item -> AppProbeBatchOutcome? in
                let (port, results) = await item.probe(timeout: timeout, success: { (list: [AppProbeResult]) in
                    list.contains { $0.status == .ok }
                }) { port, budget in
                    await withTaskGroup(of: AppProbeResult.self) { group in
                        for target in targets {
                            group.addTask {
                                await AppProbeRunner.probeOne(target: target, proxyHost: "127.0.0.1",
                                                              httpPort: port, socksPort: nil, timeout: budget)
                            }
                        }
                        var list: [AppProbeResult] = []
                        for await result in group { list.append(result) }
                        return list
                    }
                }
                guard !Task.isCancelled, results.count == targets.count else { return nil }
                let summary = AppProbeSummary(results: results)
                await MainActor.run { onEach?(item.node.id, summary) }
                var outcome = AppProbeBatchOutcome(id: item.node.id, summary: summary)
                if summary.okCount > 0, exitPolicy.needsExit(for: item.node) {
                    let info = await item.exit(after: port, timeout: timeout, enrich: false)
                    if let ip = info.ip {
                        outcome.summary.exit = SoftwareRouteExit(country: info.countryName, countryCode: info.countryCode,
                                                                 city: info.city, ip: ip, region: info.region)
                    }
                }
                return outcome
            } onResult: { (outcome: AppProbeBatchOutcome) in
                let summary = outcome.summary
                summaries[outcome.id] = summary
                if summary.exit != nil { onEach?(outcome.id, summary) }
            }
            await xray.stop()
            return summaries
        } catch {
            await xray.stop()
            return await recoverAppProbeBatch(valid, error: error, timeout: timeout, targets: targets, exitPolicy: exitPolicy, concurrency: concurrency, onEach: onEach)
        }
    }

    /// 一个坏节点会让整份配置起不来。只在这种情况下对半拆开，避免每个节点都付一次启动成本。
    private func recoverAppProbeBatch(
        _ nodes: [ProxyNode],
        error: Error,
        timeout: TimeInterval,
        targets: [AppProbeTarget],
        exitPolicy: AppProbeExitPolicy,
        concurrency: Int,
        onEach: (@MainActor (UUID, AppProbeSummary?) -> Void)? = nil
    ) async -> [UUID: AppProbeSummary] {
        if Task.isCancelled || error is CancellationError || nodes.count <= 1 { return [:] }
        let discoveredBinary = binaryOverride == nil ? await XrayProcessManager.resolveBinaryURLForTesting() : nil
        let binary = binaryOverride ?? discoveredBinary
        let coreAvailable = binary.map { FileManager.default.isExecutableFile(atPath: $0.path) } ?? false
        if !coreAvailable || error is POSIXError { return [:] }
        let mid = nodes.count / 2
        var merged = await probeAppBatch(Array(nodes[..<mid]), timeout: timeout, targets: targets, exitPolicy: exitPolicy, concurrency: concurrency, onEach: onEach)
        guard !Task.isCancelled else { return merged }
        let rest = await probeAppBatch(Array(nodes[mid...]), timeout: timeout, targets: targets, exitPolicy: exitPolicy, concurrency: concurrency, onEach: onEach)
        for (id, summary) in rest { merged[id] = summary }
        return merged
    }

    /// Probe popular apps through a temporary local proxy for the given node.
    /// Does **not** change the system proxy / active connection — selection-only testing.
    @discardableResult
    func probeApps(
        for node: ProxyNode,
        nodeLabel: String,
        settings: AppSettings,
        timeout: TimeInterval = 4
    ) async -> Bool {
        let targets = settings.automaticAppProbeTargets
        appProbeTask?.cancel()
        appProbeGeneration += 1
        let generation = appProbeGeneration
        var measured = false
        let task = Task { @MainActor in
            guard !Task.isCancelled, generation == self.appProbeGeneration else { return }
            let xray = XrayProcessManager(binaryURL: binaryOverride)
            appProbePhase = .running
            appProbeNodeLabel = nodeLabel
            appProbeNodeID = node.id
            appProbeStatusText = "正在探测…"
            appProbeResults = targets.map {
                AppProbeResult(target: $0, status: .testing, latencyMs: nil, testedAt: nil)
            }

            let (valid, error) = NodeConfigChecker.validate(node)
            guard valid else {
                appProbePhase = .done
                appProbeStatusText = error ?? "节点配置无效"
                appProbeResults = targets.map {
                    AppProbeResult(target: $0, status: .failed, latencyMs: nil, testedAt: Date())
                }
                return
            }

            if binaryOverride == nil { _ = try? await XrayInstaller.ensureInstalled() }
            let discoveredBinary = binaryOverride == nil ? await XrayProcessManager.resolveBinaryURLForTesting() : nil
            guard !Task.isCancelled, generation == self.appProbeGeneration else { return }
            guard binaryOverride ?? discoveredBinary != nil else {
                appProbePhase = .done
                appProbeStatusText = "未找到 xray，无法探测应用"
                return
            }

            do {
                let dir = testDirectory
                let file = dir.appendingPathComponent("app-probe-\(UUID().uuidString).json")
                defer { try? FileManager.default.removeItem(at: file) }
                let (routes, reservation) = try await NodeProbeRoute.prepare([node], file: file)
                try Task.checkCancellation()
                reservation.release()
                try await xray.start(configURL: file)
                guard await waitForTestPorts(reservation.ports, timeout: 3) else {
                    throw XrayProcessError.startFailed("本地探测端口未就绪")
                }

                await AppProbeRunner.probeAll(
                    targets: targets,
                    proxyHost: "127.0.0.1",
                    httpPort: routes[0].localPort,
                    socksPort: nil,
                    timeout: timeout,
                    route: routes[0]
                ) { result in
                    guard !Task.isCancelled, generation == self.appProbeGeneration else { return }
                    if let index = self.appProbeResults.firstIndex(where: { $0.target == result.target }) {
                        self.appProbeResults[index] = result
                    }
                }
                measured = !targets.isEmpty && appProbeCompletedCount == targets.count && !Task.isCancelled
                await xray.stop()
            } catch {
                await xray.stop()
                guard !Task.isCancelled, generation == self.appProbeGeneration else { return }
                appProbePhase = .done
                appProbeStatusText = "探测启动失败：\(error.localizedDescription)"
                appProbeResults = targets.map {
                    AppProbeResult(target: $0, status: .failed, latencyMs: nil, testedAt: Date())
                }
                return
            }

            guard !Task.isCancelled, generation == self.appProbeGeneration else { return }
            let ok = appProbeResults.filter { $0.status == .ok }.count
            let total = appProbeResults.count
            appProbePhase = .done
            appProbeStatusText = "\(ok)/\(total) 通过（未切换系统代理）"
        }
        appProbeTask = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        guard generation == appProbeGeneration else { return false }
        appProbeTask = nil
        if task.isCancelled {
            resetAppProbes(targets: targets)
            return false
        }
        return measured && appProbePhase == .done
    }

    /// Probe through the live system proxy (current connection).
    @discardableResult
    func probeApps(
        proxyHost: String,
        httpPort: Int,
        socksPort: Int,
        timeout: TimeInterval = 4,
        nodeLabel: String,
        targets: [AppProbeTarget] = AppProbeTarget.allCases
    ) async -> Bool {
        appProbeTask?.cancel()
        appProbeGeneration += 1
        let generation = appProbeGeneration
        let task = Task { @MainActor in
            guard !Task.isCancelled, generation == self.appProbeGeneration else { return }
            appProbePhase = .running
            appProbeNodeLabel = nodeLabel
            appProbeNodeID = nil
            appProbeStatusText = "正在探测…"
            appProbeResults = targets.map {
                AppProbeResult(target: $0, status: .testing, latencyMs: nil, testedAt: nil)
            }

            await AppProbeRunner.probeAll(
                targets: targets,
                proxyHost: proxyHost,
                httpPort: httpPort,
                socksPort: socksPort,
                timeout: timeout
            ) { result in
                guard !Task.isCancelled, generation == self.appProbeGeneration else { return }
                if let index = self.appProbeResults.firstIndex(where: { $0.target == result.target }) {
                    self.appProbeResults[index] = result
                }
            }

            guard !Task.isCancelled, generation == self.appProbeGeneration else { return }
            let ok = appProbeResults.filter { $0.status == .ok }.count
            let total = appProbeResults.count
            appProbePhase = .done
            appProbeStatusText = "\(ok)/\(total) 通过"
        }
        appProbeTask = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        guard generation == appProbeGeneration else { return false }
        appProbeTask = nil
        if task.isCancelled {
            resetAppProbes(targets: targets)
            return false
        }
        return appProbePhase == .done
    }

    func resetAppProbes(targets: [AppProbeTarget] = AppProbeTarget.allCases) {
        appProbeGeneration += 1
        appProbeTask?.cancel()
        appProbeTask = nil
        appProbePhase = .idle
        appProbeNodeLabel = nil
        appProbeNodeID = nil
        appProbeResults = targets.map(AppProbeResult.placeholder)
        appProbeStatusText = "按所选节点独立探测，不影响当前连接"
    }

    func shutdown() async {
        let session = sessionTask
        let probing = appProbeTask
        let singles = Array(singleTestTasks.values)
        stop()
        resetAppProbes()
        singles.forEach { $0.cancel() }
        await session?.value
        await probing?.value
        for task in singles { _ = await task.value }
        await xray.stop()
    }

    /// 重新开始：清空进度，测试传入的全部节点。
    /// - Parameter silent: 为 true 时后台跑完不弹完成提示。
    /// - Returns: 是否真正启动了本轮测速（已在测速中时返回 false）。
    @discardableResult
    func startTest(
        nodes: [ProxyNode],
        settings: AppSettings,
        silent: Bool = false,
        followsScheduledScope: Bool = false,
        updateNode: @escaping (UUID, NodeTestResult) -> Void
    ) async -> Bool {
        guard !nodes.isEmpty else { return false }
        guard phase != .running else { return false }
        var seen = Set<UUID>()
        let nodes = nodes.filter { seen.insert($0.id).inserted }

        pauseRequested = false
        stopRequested = false
        userStopRequested = false
        suppressFinishedAlert = silent
        self.followsScheduledScope = followsScheduledScope
        scheduledAllowance = followsScheduledScope ? Set(nodes.map(\.id)) : nil
        remainingNodeIDs = nodes.map(\.id)
        sessionNodeNames = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, settings.nodeDisplayTitle($0)) })
        sessionDetailLines = []
        sessionResultCounts = [:]
        failureLog = NodeTestFailureLog()
        countedTested = 0
        countedAvailable = 0
        countedUnavailable = 0
        countedFailed = 0
        testedCount = 0
        totalCount = nodes.count
        availableCount = 0
        unavailableCount = 0
        failedCount = 0
        progress = 0
        statusText = silent ? "后台测速中…" : "准备测试…"
        sessionStartedAt = Date()
        showFinishedAlert = false
        needsXrayInstall = false

        await executeSession(nodes: nodes, settings: settings, single: nodes.count == 1, updateNode: updateNode)
        return true
    }

    private func executeSession(nodes: [ProxyNode], settings: AppSettings, single: Bool,
                                updateNode: @escaping (UUID, NodeTestResult) -> Void) async {
        defer {
            for message in failureLog.messages {
                AppLogger.shared.warning(message, category: .test)
            }
            failureLog = NodeTestFailureLog()
        }
        phase = .running
        isTesting = true
        let task = Task { @MainActor in
            if single, let node = nodes.first {
                await runSingleNodeSession(node: node, settings: settings, updateNode: updateNode)
            } else {
                await runSession(nodes: nodes, settings: settings, updateNode: updateNode)
            }
        }
        sessionTask = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        sessionTask = nil
    }

    /// 单个节点：使用 `testTimeoutSeconds`，与设置里「单测超时」一致。
    private func runSingleNodeSession(
        node: ProxyNode,
        settings: AppSettings,
        updateNode: @escaping (UUID, NodeTestResult) -> Void
    ) async {
        phase = .running
        isTesting = true
        remainingNodeIDs = [node.id]
        statusText = "正在测试 \(settings.nodeDisplayTitle(node))…"

        let result = await probeSingle(node: node, settings: settings, includeExitIP: true)
        if !Task.isCancelled { record(result, updateNode: updateNode) }

        isTesting = false
        flushProgressInterface()
        if stopRequested {
            endStoppedSession()
        } else if pauseRequested || Task.isCancelled {
            phase = .paused
            statusText = "已暂停"
        } else {
            phase = .finished
            statusText = result.success
                ? "测试完成"
                : (result.isConfigFailure ? "测试完成（失败）" : "测试完成（不可用）")
            presentFinishedAlert()
        }
    }

    /// 继续上次未测完的节点。
    func resumeTest(
        nodesByID: (UUID) -> ProxyNode?,
        settings: AppSettings,
        updateNode: @escaping (UUID, NodeTestResult) -> Void
    ) async {
        guard canResume else { return }
        let nodes = remainingNodeIDs.compactMap(nodesByID).filter { scheduledAllows($0.id) }
        guard !nodes.isEmpty else {
            phase = .finished
            remainingNodeIDs = []
            statusText = "没有可继续的节点"
            presentFinishedAlert()
            return
        }

        if sessionStartedAt == nil {
            sessionStartedAt = Date()
        }
        for node in nodes {
            sessionNodeNames[node.id] = settings.nodeDisplayTitle(node)
        }
        pauseRequested = false
        stopRequested = false
        userStopRequested = false
        statusText = "继续测试…"
        totalCount -= remainingNodeIDs.count - nodes.count
        await executeSession(nodes: nodes, settings: settings, single: false, updateNode: updateNode)
    }

    func testSingle(
        node: ProxyNode,
        settings: AppSettings,
        includeExitIP: Bool = true
    ) async -> NodeTestResult {
        let id = UUID()
        let task = Task { await self.probeSingle(node: node, settings: settings, includeExitIP: includeExitIP) }
        singleTestTasks[id] = task
        defer { singleTestTasks[id] = nil }
        let result = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        var log = NodeTestFailureLog()
        if !task.isCancelled { log.add(result) }
        for message in log.messages { AppLogger.shared.warning(message, category: .test) }
        return result
    }

    private func probeSingle(node: ProxyNode, settings: AppSettings, includeExitIP: Bool) async -> NodeTestResult {
        let xray = XrayProcessManager(binaryURL: binaryOverride)
        let timeout = TimeInterval(max(1, settings.testTimeoutSeconds))

        var installError: String?
        if binaryOverride == nil {
            do { _ = try await XrayInstaller.ensureInstalled() }
            catch { installError = error.localizedDescription }
        }
        let discoveredBinary = binaryOverride == nil ? await XrayProcessManager.resolveBinaryURLForTesting() : nil
        if binaryOverride ?? discoveredBinary == nil {
            needsXrayInstall = true
            let detail = installError.map { "（\($0)）" } ?? ""
            return NodeTestResult(
                nodeID: node.id,
                configValid: false,
                success: false,
                failureStage: .config,
                errorMessage: XrayInstaller.missingCoreGuidance + detail
            )
        }
        needsXrayInstall = false

        let (configValid, configError) = NodeConfigChecker.validate(node)
        guard configValid else {
            return NodeTestResult(
                nodeID: node.id,
                configValid: false,
                success: false,
                failureStage: .config,
                errorMessage: configError
            )
        }

        do {
            let dir = testDirectory
            let file = dir.appendingPathComponent("test-single-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: file) }
            let (routes, reservation) = try await NodeProbeRoute.prepare([node], file: file, verbose: true)
            try Task.checkCancellation()
            reservation.release()
            try await xray.start(configURL: file)
            // REALITY / Vision / FinalMask 首次拨号更慢，单测多等一会再探测。
            let warmUpNs: UInt64 = ProbePolicy.needsRelaxedTimeout(node) ? 400_000_000 : 150_000_000
            try await Task.sleep(nanoseconds: warmUpNs)

            let probeTimeout = ProbePolicy.httpsTimeout(
                for: node,
                batchTimeout: timeout,
                singleTimeout: timeout
            )
            let (port, measured) = await routes[0].probe(timeout: probeTimeout, success: { $0.success }) { port, budget in
                await NodeProbeEngine.quickProxyProbe(node: node, localPort: port,
                                                      testURL: URL(string: settings.testURL), timeout: budget)
            }
            var result = measured

            // 慢握手节点：首次 HTTPS 偶发超时，再试一次（拨号已预热）。
            if !result.success,
               !Task.isCancelled,
               result.failureStage == .http,
               ProbePolicy.needsRelaxedTimeout(node) {
                result = await NodeProbeEngine.quickProxyProbe(
                    node: node,
                    localPort: port,
                    testURL: URL(string: settings.testURL),
                    timeout: probeTimeout
                )
            }

            if !result.success, let stage = result.failureStage, stage == .http || stage == .tcp {
                let output = await xray.readRecentOutput(maxBytes: 262144)
                if let reason = NodeCoreFailure.reason(in: output, outboundTag: "proxy-0") {
                    result.errorMessage = stage == .tcp ? "TCP 连接失败或超时；\(reason)" : reason
                }
            }
            if includeExitIP, result.success {
                let exit = await routes[0].exit(after: port, timeout: 4, enrich: true)
                result.exitIP = exit.ip
                result.exitCountryCode = exit.countryCode
                result.exitCountryName = exit.countryName
                result.asn = exit.asn
                result.exitMetadata = exit.nodeMetadata
            }

            await xray.stop()
            return result
        } catch {
            await xray.stop()
            if Task.isCancelled {
                return NodeTestResult(nodeID: node.id, configValid: true, errorMessage: "测试已取消")
            }
            return await NodeProbeEngine.tcpOnly(node: node, timeout: timeout)
        }
    }

    // MARK: - Session

    private func runSession(
        nodes: [ProxyNode],
        settings: AppSettings,
        updateNode: @escaping (UUID, NodeTestResult) -> Void
    ) async {
        phase = .running
        isTesting = true
        // 仅覆盖本轮待测集合；已完成的不在 nodes 中。
        remainingNodeIDs = nodes.map(\.id)

        let opening = ProbeLoadBudget.plan(requestedConcurrency: settings.testConcurrency)
        let timeout = TimeInterval(max(1, settings.batchTestTimeoutSeconds))
        let tcpTimeout = min(timeout, 3.0)

        statusText = "正在准备测速核心…"
        var installError: String?
        if binaryOverride == nil {
            do { _ = try await XrayInstaller.ensureInstalled() }
            catch { installError = error.localizedDescription }
        }
        let discoveredBinary = binaryOverride == nil ? await XrayProcessManager.resolveBinaryURLForTesting() : nil
        let resolvedBinary = binaryOverride ?? discoveredBinary
        let useXray = resolvedBinary != nil
        AppLogger.shared.info(
            "批量测速启动：\(nodes.count) 个节点，HTTPS 超时 \(settings.batchTestTimeoutSeconds)s，单测参考 \(settings.testTimeoutSeconds)s，并发 \(opening.concurrency)，批大小 \(opening.batchSize)",
            category: .network
        )

        let groups = Self.nodesGroupedBySubscription(nodes)
        if !useXray {
            needsXrayInstall = true
            let detail = installError.map { " 自动安装失败：\($0)。" } ?? ""
            statusText = XrayInstaller.missingCoreShortGuidance + detail
            AppLogger.shared.warning(
                "批量测速缺少 Xray 核心，已跳过代理连通探测。\(detail)请到「关于 → 管理更新」安装。",
                category: .test
            )
            for group in groups {
                if pauseRequested || Task.isCancelled { break }
                let group = droppingNodesOutsideScheduledScope(group)
                if group.isEmpty { continue }
                onSubscriptionGroupStarting?(group.map(\.id))
                await runConcurrentTCP(
                    nodes: group,
                    concurrency: opening.concurrency,
                    timeout: tcpTimeout,
                    updateNode: updateNode
                )
            }
        } else {
            for group in groups {
                if pauseRequested || Task.isCancelled { break }
                let group = droppingNodesOutsideScheduledScope(group)
                if group.isEmpty { continue }
                onSubscriptionGroupStarting?(group.map(\.id))
                var cursor = 0
                while cursor < group.count {
                    if pauseRequested || Task.isCancelled { break }
                    let plan = ProbeLoadBudget.plan(requestedConcurrency: settings.testConcurrency)
                    let end = min(cursor + plan.batchSize, group.count)
                    let batch = droppingNodesOutsideScheduledScope(Array(group[cursor..<end]))
                    cursor = end
                    if batch.isEmpty { continue }
                    await testBatch(
                        batch,
                        settings: settings,
                        timeout: timeout,
                        tcpTimeout: tcpTimeout,
                        httpsConcurrency: plan.concurrency,
                        updateNode: updateNode
                    )
                    if pauseRequested || Task.isCancelled { break }
                }
            }
            await xray.stop()
            try? FileManager.default.removeItem(at: testDirectory.appendingPathComponent("test-batch.json"))
        }

        isTesting = false
        if stopRequested {
            flushProgressInterface()
            endStoppedSession()
        } else if pauseRequested || Task.isCancelled {
            flushProgressInterface()
            phase = .paused
            statusText = "已暂停（剩余 \(remainingNodeIDs.count) 个，可继续）"
        } else {
            // 未出结果的节点不能一直停在「测试中」
            let leftover = remainingNodeIDs
            for id in leftover {
                record(
                    NodeTestResult(
                        nodeID: id,
                        configValid: true,
                        success: false,
                        failureStage: .http,
                        errorMessage: "测试未完成"
                    ),
                    updateNode: updateNode
                )
            }
            remainingNodeIDs = []
            flushProgressInterface()
            progress = 1
            phase = .finished
            statusText = "测试完成"
            presentFinishedAlert()
        }
    }

    /// 用当前定时范围替换允许集合，并丢掉已经不在范围内的剩余节点。
    func applyScheduledScope(_ allowed: Set<UUID>) {
        guard followsScheduledScope, phase == .running || phase == .paused else { return }
        scheduledAllowance = allowed
        let dropped = remainingNodeIDs.filter { !allowed.contains($0) }
        guard !dropped.isEmpty else { return }
        let droppedIDs = Set(dropped)
        remainingNodeIDs.removeAll { droppedIDs.contains($0) }
        for id in droppedIDs { sessionNodeNames[id] = nil }
        totalCount = max(countedTested, totalCount - dropped.count)
        progress = phase == .paused && remainingNodeIDs.isEmpty
            ? 1
            : Double(countedTested) / Double(max(totalCount, 1))
        guard phase == .paused else { return }
        if remainingNodeIDs.isEmpty {
            phase = .finished
            statusText = "没有符合当前定时范围的节点"
        } else {
            statusText = "已暂停（剩余 \(remainingNodeIDs.count) 个，可继续）"
        }
    }

    private func scheduledAllows(_ id: UUID) -> Bool {
        guard followsScheduledScope, let scheduledAllowance else { return true }
        return scheduledAllowance.contains(id)
    }

    private func droppingNodesOutsideScheduledScope(_ nodes: [ProxyNode]) -> [ProxyNode] {
        guard followsScheduledScope, let scheduledAllowance else { return nodes }
        let droppedIDs = Set(nodes.map(\.id)).subtracting(scheduledAllowance)
        guard !droppedIDs.isEmpty else { return nodes }
        let stillQueued = droppedIDs.intersection(remainingNodeIDs)
        remainingNodeIDs.removeAll { droppedIDs.contains($0) }
        totalCount = max(countedTested, totalCount - stillQueued.count)
        return nodes.filter { scheduledAllowance.contains($0.id) }
    }

    private func endStoppedSession() {
        stopRequested = false
        pauseRequested = false
        remainingNodeIDs = []
        phase = .idle
        statusText = "已停止"
    }

    private func presentFinishedAlert() {
        let elapsed = Int(Date().timeIntervalSince(sessionStartedAt ?? Date()))
        var summary = NodeTestRunSummary(
            totalCount: totalCount,
            availableCount: availableCount,
            unavailableCount: unavailableCount,
            failedCount: failedCount,
            durationSeconds: max(0, elapsed),
            detailLines: sessionDetailLines,
            resultCounts: sessionResultCounts
        )
        if needsXrayInstall {
            summary.installGuidance = XrayInstaller.missingCoreGuidance
            if !suppressFinishedAlert {
                statusText = XrayInstaller.missingCoreShortGuidance
            }
        }
        lastFinishedSummary = summary
        if suppressFinishedAlert {
            statusText = needsXrayInstall
                ? XrayInstaller.missingCoreShortGuidance
                : "后台测速完成"
            suppressFinishedAlert = false
            return
        }
        showFinishedAlert = true
    }

    func takeFinishedSummary() -> NodeTestRunSummary? {
        guard showFinishedAlert, let summary = lastFinishedSummary else { return nil }
        showFinishedAlert = false
        return summary
    }

    private func markCompleted(id: UUID) {
        remainingNodeIDs.removeAll { $0 == id }
    }

    private func record(_ result: NodeTestResult, updateNode: (UUID, NodeTestResult) -> Void) {
        guard !Task.isCancelled, remainingNodeIDs.contains(result.nodeID) else { return }
        applyCounts(result)
        updateNode(result.nodeID, result)
        countedTested += 1
        markCompleted(id: result.nodeID)
        sessionDetailLines.append(detailLine(for: result))
        sessionResultCounts[NodeTestRunSummary.category(for: result), default: 0] += 1
        failureLog.add(result)
        scheduleProgressInterface()
    }

    private func scheduleProgressInterface() {
        guard progressInterfaceTask == nil else { return }
        progressInterfaceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard let self else { return }
            self.progressInterfaceTask = nil
            guard !Task.isCancelled else { return }
            self.publishProgressInterface()
        }
    }

    /// Publish the latest counts now. Session end calls this so tests and the summary see the final numbers.
    private func flushProgressInterface() {
        progressInterfaceTask?.cancel()
        progressInterfaceTask = nil
        publishProgressInterface()
    }

    private func publishProgressInterface() {
        testedCount = countedTested
        availableCount = countedAvailable
        unavailableCount = countedUnavailable
        failedCount = countedFailed
        guard phase == .running else { return }
        progress = Double(countedTested) / Double(max(totalCount, 1))
        statusText = "正在测试 \(countedTested) / \(totalCount)"
    }

    private func detailLine(for result: NodeTestResult) -> String {
        let name = sessionNodeNames[result.nodeID] ?? "节点"
        if result.success {
            let ms = result.primaryLatency ?? 0
            let tier = NodeTestStatus.from(latencyMs: ms).displayName
            return "\(name) · \(tier) · \(LatencyFormat.display(ms))"
        }
        if result.isConfigFailure {
            let err = result.errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let err, !err.isEmpty {
                return "\(name) · 失败（\(err)）"
            }
            return "\(name) · 失败"
        }
        if let err = result.errorMessage, !err.isEmpty, err != "TCP_PASS" {
            return "\(name) · 不可用（\(err)）"
        }
        if let tcp = result.tcpLatency {
            return "\(name) · 不可用（TCP \(LatencyFormat.display(tcp))）"
        }
        return "\(name) · 不可用"
    }

    /// 按节点首次出现的订阅顺序分组，同组内保持原有先后。
    private static func nodesGroupedBySubscription(_ nodes: [ProxyNode]) -> [[ProxyNode]] {
        var order: [UUID?] = []
        var buckets: [UUID?: [ProxyNode]] = [:]
        order.reserveCapacity(8)
        buckets.reserveCapacity(8)
        for node in nodes {
            if buckets[node.subscriptionID] == nil {
                order.append(node.subscriptionID)
                buckets[node.subscriptionID] = []
            }
            buckets[node.subscriptionID]?.append(node)
        }
        return order.compactMap { buckets[$0] }
    }

    private func runConcurrentTCP(
        nodes: [ProxyNode],
        concurrency: Int,
        timeout: TimeInterval,
        updateNode: @escaping (UUID, NodeTestResult) -> Void
    ) async {
        await BatchProbeScheduler.run(nodes, concurrency: concurrency) { node in
            var result = await NodeProbeEngine.tcpOnly(node: node, timeout: timeout)
            result.success = false
            result.configValid = false
            result.failureStage = .config
            result.errorMessage = XrayInstaller.missingCoreGuidance
            return result
        } onResult: { result in
            record(result, updateNode: updateNode)
        }
    }

    private func testBatch(
        _ nodes: [ProxyNode],
        settings: AppSettings,
        timeout: TimeInterval,
        tcpTimeout: TimeInterval,
        httpsConcurrency: Int,
        updateNode: @escaping (UUID, NodeTestResult) -> Void
    ) async {
        statusText = "正在测试 \(testedCount) / \(totalCount)（HTTPS \(Int(timeout))s）"
        guard !Task.isCancelled, !pauseRequested else { return }
        let testURL = URL(string: settings.testURL)

        // 先剔除会使整份 Xray 配置无法启动的节点（如公网无 TLS 的 VLESS）。
        var usableNodes: [ProxyNode] = []
        usableNodes.reserveCapacity(nodes.count)
        for node in nodes {
            let (valid, error) = NodeConfigChecker.validate(node)
            if valid {
                usableNodes.append(node)
            } else {
                record(
                    NodeTestResult(
                        nodeID: node.id,
                        configValid: false,
                        success: false,
                        failureStage: .config,
                        errorMessage: error
                    ),
                    updateNode: updateNode
                )
            }
        }
        guard !usableNodes.isEmpty else { return }

        do {
            let file = testDirectory.appendingPathComponent("test-batch.json")
            let (mapped, reservation) = try await NodeProbeRoute.prepare(usableNodes, file: file, verbose: true)
            try Task.checkCancellation()
            reservation.release()
            try await xray.start(configURL: file)
            try Task.checkCancellation()
            let ready = await waitForTestPorts(reservation.ports, timeout: 3.0)
            guard ready else {
                let log = await xray.readRecentOutput()
                let coreExited = !(await xray.isRunning())
                await xray.stop()
                let detail = log.isEmpty ? "本地测速端口未监听" : String(log.suffix(300))
                if coreExited { throw XrayProcessError.startFailed(detail) }
                for node in usableNodes {
                    record(
                        NodeTestResult(
                            nodeID: node.id,
                            configValid: false,
                            success: false,
                            failureStage: .config,
                            errorMessage: "Xray 未就绪：\(detail)"
                        ),
                        updateNode: updateNode
                    )
                }
                return
            }

            let slots = NodeProbeRoute.concurrency(httpsConcurrency, routes: mapped)
            await BatchProbeScheduler.run(mapped, concurrency: slots) { item in
                let (port, measured) = await item.probe(timeout: timeout, success: { $0?.success == true }) { port, budget in
                    await NodeProbeEngine.batchProxyProbe(
                        node: item.node, localPort: port, testURL: testURL,
                        tcpTimeout: min(tcpTimeout, budget), httpsTimeout: budget
                    )
                }
                var result = measured
                if result?.success == true, !Task.isCancelled {
                    let exit = await item.exit(after: port, timeout: timeout, enrich: true)
                    result?.exitIP = exit.ip
                    result?.exitCountryCode = exit.countryCode
                    result?.exitCountryName = exit.countryName
                    result?.asn = exit.asn
                    result?.exitMetadata = exit.nodeMetadata
                }
                if result?.success == false,
                   let stage = result?.failureStage, stage == .http || stage == .tcp,
                   let index = mapped.firstIndex(where: { $0.node.id == item.node.id }) {
                    let output = await self.xray.readRecentOutput(maxBytes: 262144)
                    if let reason = NodeCoreFailure.reason(in: output, outboundTag: "proxy-\(index)") {
                        result?.errorMessage = stage == .tcp ? "TCP 连接失败或超时；\(reason)" : reason
                    }
                }
                return result
            } onResult: { result in
                record(result, updateNode: updateNode)
            }
        } catch {
            if Task.isCancelled || pauseRequested { return }
            let detail = error.localizedDescription
            AppLogger.shared.warning(
                "批量测速 xray 失败：\(detail)",
                category: .network
            )
            await xray.stop()

            // Runtime/resource failures affect the whole core; recursively
            // splitting them would repeat the same expensive failure N times.
            let discoveredBinary = binaryOverride == nil ? await XrayProcessManager.resolveBinaryURLForTesting() : nil
            let binary = binaryOverride ?? discoveredBinary
            let coreAvailable = binary.map { FileManager.default.isExecutableFile(atPath: $0.path) } ?? false
            let sharedFailure = !coreAvailable || error is POSIXError
            // Only isolate node-specific config failures.
            if usableNodes.count <= 1 || sharedFailure {
                for node in usableNodes where remainingNodeIDs.contains(node.id) {
                    record(
                        NodeTestResult(
                            nodeID: node.id,
                            configValid: false,
                            success: false,
                            failureStage: .config,
                            errorMessage: "Xray 启动失败：\(detail)"
                        ),
                        updateNode: updateNode
                    )
                }
                return
            }

            let mid = usableNodes.count / 2
            await testBatch(
                Array(usableNodes[..<mid]),
                settings: settings,
                timeout: timeout,
                tcpTimeout: tcpTimeout,
                httpsConcurrency: httpsConcurrency,
                updateNode: updateNode
            )
            guard !pauseRequested, !Task.isCancelled else { return }
            await testBatch(
                Array(usableNodes[mid...]),
                settings: settings,
                timeout: timeout,
                tcpTimeout: tcpTimeout,
                httpsConcurrency: httpsConcurrency,
                updateNode: updateNode
            )
        }
    }

    private func waitForTestPorts(_ ports: [Int], timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !Task.isCancelled && Date() < deadline {
            let ready = await withTaskGroup(of: Bool.self) { group in
                for port in ports {
                    group.addTask { await TCPTester.measure(host: "127.0.0.1", port: port, timeout: 0.25) != nil }
                }
                var allReady = true
                for await ready in group { allReady = allReady && ready }
                return allReady
            }
            if ready && !Task.isCancelled { return true }
            do { try await Task.sleep(nanoseconds: 80_000_000) }
            catch { return false }
        }
        return false
    }

    private func applyCounts(_ result: NodeTestResult) {
        if result.success {
            countedAvailable += 1
        } else if result.isConfigFailure {
            countedFailed += 1
        } else {
            countedUnavailable += 1
        }
    }
}


struct NodeTestFailureLog {
    private var groups: [String: Set<UUID>] = [:]

    mutating func add(_ result: NodeTestResult) {
        guard !result.success else { return }
        let reason = LogRedactor.redact(result.errorMessage ?? "未返回失败原因")
        let key = "\(result.failureStage?.displayName ?? "测试")：\(reason)"
        groups[key, default: []].insert(result.nodeID)
    }

    var messages: [String] {
        groups.keys.sorted().map { reason in
            let nodes = groups[reason] ?? []
            return "节点测试失败 · \(reason) · \(nodes.count) 个节点"
        }
    }
}

enum NodeCoreFailure {
    static func reason(in output: String, outboundTag: String) -> String? {
        let plain = output.replacingOccurrences(of: #"\u{1B}\[[0-9;]*m"#, with: "", options: .regularExpression)
        let lines = plain.components(separatedBy: .newlines)
        let tag = "[\(outboundTag)]"
        let idPattern = try? NSRegularExpression(pattern: #"\[(\d+)(?:\s+\d+ms)?\]"#)
        func connectionID(_ line: String) -> String? {
            guard let idPattern,
                  let match = idPattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                  let range = Range(match.range(at: 1), in: line) else { return nil }
            return String(line[range])
        }
        var connectionIDs = Set<String>()
        for line in lines where line.contains(tag) {
            if let id = connectionID(line) { connectionIDs.insert(id) }
        }
        let errors = lines.filter { line in
            if line.contains(tag) { return true }
            guard let id = connectionID(line) else { return false }
            return connectionIDs.contains(id)
        }.joined(separator: "\n")
        guard !errors.isEmpty else { return nil }
        return ProxyHTTPTester.specificProxyFailure(in: errors)
    }
}
