import AppKit
import NetworkExtension
import Security
import SystemExtensions

/// Two independent states: the sing-box listener is session-scoped. The system
/// filter must never be removed implicitly (even at app shutdown or TUN loss).
@MainActor
final class ClaudePrivacyController: NSObject, ObservableObject, @preconcurrency OSSystemExtensionRequestDelegate {
    private static let settingsKey = "privacy.claude.listener.v1"
    private static let strictKey = "privacy.claude.filterRequested"
    private static var identifier: String { (Bundle.main.bundleIdentifier ?? "") + ".PrivacyFilter" }
    private var requestInFlight: OSSystemExtensionRequest?
    private var completion: CheckedContinuation<Void, Error>?
    private var checkingProperties = false
    private let defaults = UserDefaults.standard

    @Published private(set) var rule: ClaudePrivacyRule?
    @Published private(set) var requiresFilter: Bool
    @Published private(set) var filterConfigured = false
    @Published private(set) var udpBundles = Set<String>()
    @Published private(set) var udpFilterConfirmed = false
    @Published private(set) var busy = false
    @Published private(set) var message: String?
    private var observer: NSObjectProtocol?

    private static let hasSignedFilter: Bool = {
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Library/SystemExtensions")
        guard let system = Bundle(url: url.appendingPathComponent(identifier + ".systemextension")),
              system.bundleIdentifier == identifier, let task = SecTaskCreateFromSelf(nil),
              SecTaskCopyValueForEntitlement(task, "com.apple.developer.system-extension.install" as CFString, nil) as? Bool == true,
              let types = SecTaskCopyValueForEntitlement(task, "com.apple.developer.networking.networkextension" as CFString, nil) as? [String]
        else { return false }
        return types.contains("content-filter-provider") || types.contains("content-filter-provider-systemextension")
    }()
    var supportsFilter: Bool { Self.hasSignedFilter }

    override init() {
        rule = ClaudePrivacyRule(settings: UserDefaults.standard.dictionary(forKey: Self.settingsKey))
        requiresFilter = UserDefaults.standard.bool(forKey: Self.strictKey)
        super.init()
        if supportsFilter {
            observer = NotificationCenter.default.addObserver(forName: .NEFilterConfigurationDidChange,
                                                               object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in await self?.refresh() }
            }
        }
    }

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    func select(path: String) throws {
        guard NSRunningApplication.runningApplications(withBundleIdentifier: ClaudePrivacyRule.bundleID).isEmpty else {
            throw ApplicationProxyError.invalid("请先完全退出 Claude，再启用专用代理。")
        }
        guard rule == nil, !requiresFilter, !busy, Self.isClaude(path),
              let new = ClaudePrivacyRule(path: path, port: Int.random(in: ClaudePrivacyRule.ports), uid: getuid())
        else { throw ApplicationProxyError.invalid("请先选择 Claude 桌面应用。") }
        defaults.set(new.settings, forKey: Self.settingsKey)
        rule = new
        message = nil
    }

    static func isClaude(_ path: String) -> Bool {
        path.hasSuffix(".app") && Bundle(path: path)?.bundleIdentifier == ClaudePrivacyRule.bundleID
    }

    private func setStrict(_ value: Bool) {
        requiresFilter = value
        defaults.set(value, forKey: Self.strictKey)
    }

    private func manager() async throws -> NEFilterManager {
        let manager = NEFilterManager.shared()
        try await manager.loadFromPreferences()
        if let configured = manager.providerConfiguration?.filterDataProviderBundleIdentifier,
           configured != Self.identifier {
            throw ApplicationProxyError.invalid("检测到其他过滤配置，未作更改。")
        }
        return manager
    }

    private func readPolicy(_ manager: NEFilterManager) throws -> ApplicationFilterPolicy {
        guard manager.isEnabled else { return ApplicationFilterPolicy(uid: getuid()) }
        guard let saved = ApplicationFilterPolicy(settings: manager.providerConfiguration?.vendorConfiguration),
              manager.providerConfiguration?.filterDataProviderBundleIdentifier == Self.identifier,
              saved.uid == getuid(), manager.providerConfiguration?.filterSockets == true else {
            throw ApplicationProxyError.invalid("过滤配置与当前账户或版本不符，未作更改。")
        }
        return saved
    }

    private func confirm(_ policy: ApplicationFilterPolicy) async throws {
        udpBundles = policy.udpBundles
        if let saved = policy.claude {
            setStrict(true)
            if rule == nil {
                rule = saved
                defaults.set(saved.settings, forKey: Self.settingsKey)
            }
            guard saved == rule else {
                throw ApplicationProxyError.invalid("过滤器路径或端口与当前专用入口不一致。")
            }
        }
        if policy.enabled { try await submitExtensionRequest(checkOnly: true) }
        udpFilterConfirmed = !policy.udpBundles.isEmpty
        filterConfigured = policy.claude != nil
        message = nil
    }

    func refresh() async {
        guard supportsFilter, !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let manager = try await manager()
            let policy = try readPolicy(manager)
            filterConfigured = false
            udpFilterConfirmed = false
            try await confirm(policy)
        } catch {
            filterConfigured = false
            udpFilterConfirmed = false
            message = error.localizedDescription
        }
    }

    private func save(_ policy: ApplicationFilterPolicy, to manager: NEFilterManager) async throws {
        filterConfigured = false
        udpFilterConfirmed = false
        if policy.enabled {
            let provider = NEFilterProviderConfiguration()
            provider.filterSockets = true
            provider.filterDataProviderBundleIdentifier = Self.identifier
            provider.vendorConfiguration = policy.settings
            manager.providerConfiguration = provider
            manager.localizedDescription = "HopWorld · 应用网络保护"
        }
        manager.isEnabled = policy.enabled
        try await manager.saveToPreferences()
        try await manager.loadFromPreferences()
        let saved = try readPolicy(manager)
        guard saved == policy else { throw ApplicationProxyError.failed("系统尚未确认过滤配置。") }
        try await confirm(saved)
    }

    func enableFilter() async {
        guard supportsFilter, !busy, let rule, Self.isClaude(rule.path) else { return }
        guard NSRunningApplication.runningApplications(withBundleIdentifier: ClaudePrivacyRule.bundleID).isEmpty else {
            message = "请先完全退出 Claude，避免已有连接继续使用原路由。"
            return
        }
        busy = true
        defer { busy = false }
        message = nil
        setStrict(true)
        filterConfigured = false
        do {
            try await submitExtensionRequest(checkOnly: false)
            let manager = try await manager()
            var policy = try readPolicy(manager)
            policy.claude = rule
            try await save(policy, to: manager)
        } catch {
            message = "无法确认系统过滤，已暂停专用启动。\(error.localizedDescription)"
        }
    }

    /// This is an explicit, persistent user action. Changes to the whitelist,
    /// a TUN reconnect and the main app quitting must never remove this rule.
    func setUDPFilter(_ paths: Set<String>) async {
        guard supportsFilter, !busy else { return }
        busy = true
        defer { busy = false }
        message = nil
        do {
            for path in paths.subtracting(udpBundles) {
                let app = try ProxyApplication(url: URL(fileURLWithPath: path))
                guard app.isBundle, app.path == path, path != Bundle.main.bundleURL.resolvingSymlinksInPath().path else {
                    throw ApplicationProxyError.invalid("应用路径已变化，请重新添加。")
                }
            }
            if !paths.subtracting(udpBundles).isEmpty { try await submitExtensionRequest(checkOnly: false) }
            let manager = try await manager()
            var policy = try readPolicy(manager)
            guard policy.udpBundles == udpBundles else {
                throw ApplicationProxyError.invalid("系统 UDP 规则已变化，请刷新后再试。")
            }
            policy.udpBundles = paths
            try await save(policy, to: manager)
        } catch {
            udpFilterConfirmed = false
            message = "无法确认 UDP 过滤，请刷新系统状态。\(error.localizedDescription)"
        }
    }

    /// Disable only Claude's dedicated rule, preserving independent UDP blocks.
    func disable() async throws {
        guard !busy else { throw ApplicationProxyError.invalid("正在处理系统过滤设置。") }
        busy = true
        defer { busy = false }
        if requiresFilter {
            guard supportsFilter else {
                throw ApplicationProxyError.invalid("请在带过滤扩展的版本中关闭保护，或检查系统设置中的网络过滤器。")
            }
            let manager = try await manager()
            var policy = try readPolicy(manager)
            if let saved = policy.claude {
                guard saved == rule else { throw ApplicationProxyError.invalid("当前 Claude 过滤规则已变化，请刷新。") }
                policy.claude = nil
                try await save(policy, to: manager)
            }
        }
        setStrict(false)
        filterConfigured = false
        rule = nil
        defaults.removeObject(forKey: Self.settingsKey)
        message = nil
    }

    /// Preferences can outlive the registered extension. Check both before
    /// allowing a protected launch, without prompting during a status check.
    private func submitExtensionRequest(checkOnly: Bool) async throws {
        let request = checkOnly
            ? OSSystemExtensionRequest.propertiesRequest(forExtensionWithIdentifier: Self.identifier, queue: .main)
            : OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: Self.identifier, queue: .main)
        try await withCheckedThrowingContinuation { continuation in
            checkingProperties = checkOnly
            completion = continuation
            requestInFlight = request
            request.delegate = self
            OSSystemExtensionManager.shared.submitRequest(request)
            if checkOnly {
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self, weak request] in
                    guard let request else { return }
                    self?.finish(request, error: ApplicationProxyError.failed("查询系统扩展状态超时。"))
                }
            }
        }
    }

    private func finish(_ request: OSSystemExtensionRequest, error: Error? = nil) {
        guard request === requestInFlight else { return }
        let pending = completion
        requestInFlight = nil
        completion = nil
        if let error { pending?.resume(throwing: error) } else { pending?.resume() }
    }

    func request(_ request: OSSystemExtensionRequest, foundProperties properties: [OSSystemExtensionProperties]) {
        guard request === requestInFlight, checkingProperties else { return }
        let enabled = properties.contains {
            $0.bundleIdentifier == Self.identifier && (udpBundles.isEmpty || (Int($0.bundleVersion) ?? 0) >= 9)
                && $0.isEnabled && !$0.isUninstalling && !$0.isAwaitingUserApproval
        }
        finish(request, error: enabled ? nil : ApplicationProxyError.failed("网络扩展尚未启用或正在等待批准。"))
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        message = "请在 macOS 系统设置中允许 HopWorld 网络扩展，并确认内容过滤请求。"
    }

    func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties,
                 withExtension replacement: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        .replace
    }

    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        guard !checkingProperties else { return }
        finish(request, error: result == .completed ? nil : ApplicationProxyError.failed("请重新启动 Mac 后再试。"))
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        finish(request, error: error)
    }
}
