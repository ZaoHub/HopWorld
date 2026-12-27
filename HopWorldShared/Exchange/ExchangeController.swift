import Combine
import Foundation

protocol ExchangeSecretStore: AnyObject {
    func save(account: String, secret: String) throws
    func load(account: String) -> String?
    func delete(account: String)
}

final class MemorySecretStore: ExchangeSecretStore {
    private var values: [String: String] = [:]
    func save(account: String, secret: String) throws { values[account] = secret }
    func load(account: String) -> String? { values[account] }
    func delete(account: String) { values.removeValue(forKey: account) }
    func contains(_ account: String) -> Bool { values[account] != nil }
}

final class KeychainExchangeSecrets: ExchangeSecretStore {
    func save(account: String, secret: String) throws {
        try KeychainStore.save(account: "exchange." + account, secret: secret)
    }
    func load(account: String) -> String? { KeychainStore.load(account: "exchange." + account) }
    func delete(account: String) { KeychainStore.delete(account: "exchange." + account) }
}

struct ExchangeAccountCache: Codable, Equatable {
    var accountID: String
    var available: String
    var pending: String
    var reserved: String
    var frozen: String
    var platformReserve: String?
    var serverTime: String
    var fetchedAt: Date
    var routers: [ExchangeRouterSummary]
}

struct ExchangeRouterSummary: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var status: String
}

struct ExchangeLedgerRow: Codable, Equatable, Identifiable {
    var id: String
    var kind: String
    var gross: String?
    var personal: String?
    var reserve: String?
    var amount: String
    var createdAt: String
    var memo: String?
    var conserved: Bool
}

struct ExchangeCatalogItem: Codable, Equatable, Identifiable {
    var id: String
    var region: String
    var ipAttribute: String
    var protocolName: String
    var ipv6: Bool
    var udp: Bool
    var stock: Int
    var healthCheckedAt: String?
    var priceVersion: String
}

struct ExchangeLeaseRecord: Codable, Equatable, Identifiable {
    var id: String { leaseID }
    var leaseID: String
    var resourceID: String
    var entitlementID: String
    var state: String
    var expiresAt: String
    var quotaBytes: String
    var usedBytes: String?
    var region: String
    var protocolName: String
    var server: String
    var port: Int
    var transport: String
    var security: String
    var username: String?
    var method: String?
    var sni: String?
    var uuid: String?
    var nodeID: UUID
    var endpointAccepted: Bool
    var hostSupports: Bool
}

struct ExchangePendingQuote: Codable, Equatable {
    var quoteID: String
    var resourceID: String
    var priceVersion: String
    var expiresAt: Date
    var maxDebit: String
    var refundRule: String
    var termSeconds: Int
    var quotaBytes: String
    var idempotencyKey: String?
}

struct ExchangeDisk: Codable {
    var schema = 1
    var lifecycle: ExchangeLifecycle = .absent
    var consent: [String] = []
    var origin: String?
    var issuer: String?
    var clientID: String?
    var deviceID: String?
    var accountID: String?
    var language = "zh-Hans"
    var sameConditionNotice = false
    var cursor: String?
    var seenEventIDs: [String] = []
    var secretNames: [String] = []
    var account: ExchangeAccountCache?
    var catalog: [ExchangeCatalogItem] = []
    var leases: [ExchangeLeaseRecord] = []
    var ledger: [ExchangeLedgerRow] = []
    var pendingQuote: ExchangePendingQuote?
    var tokenEndpoint: String?
}

@MainActor
protocol ExchangeHost: AnyObject {
    func supportedProtocols() -> Set<String>
    func leakProtectionNote() -> String
    func connectExchange(_ node: ProxyNode) async throws
    func disconnectExchange(reason: String) async
    func sessionTraffic() -> (upload: Int64, download: Int64)?
}

@MainActor
final class ExchangeController: ObservableObject {
    static let shared: ExchangeController = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return ExchangeController(
            directory: base.appendingPathComponent("HopWorld/Exchange", isDirectory: true),
            secrets: KeychainExchangeSecrets(),
            transport: ExchangeURLSessionTransport(),
            resolve: { SystemAddressResolver().addresses(for: $0) }
        )
    }()

    @Published private(set) var lifecycle: ExchangeLifecycle = .absent
    @Published private(set) var status = "未安装。不会访问 Exchange，也不会共享本机网络。"
    @Published private(set) var account: ExchangeAccountCache?
    @Published private(set) var catalog: [ExchangeCatalogItem] = []
    @Published private(set) var leases: [ExchangeLeaseRecord] = []
    @Published private(set) var ledger: [ExchangeLedgerRow] = []
    @Published private(set) var pendingQuote: ExchangePendingQuote?
    @Published var originText = ""
    @Published var issuerText = ""
    @Published var clientID = ""
    @Published var language = "zh-Hans"
    @Published var sameConditionNotice = false
    @Published var reportCategory = "abuse"
    @Published var reportText = ""
    @Published private(set) var busy = false
    @Published private(set) var logs: [String] = []

    weak var host: ExchangeHost?
    let directory: URL
    private let secrets: ExchangeSecretStore
    private let transport: ExchangeTransport
    private let resolve: (String) -> [String]
    #if os(macOS)
    private weak var plugins: PluginManager?
    #endif
    private let managedByPlugins: Bool
    private var localSession = UUID()
    private var session: UUID? {
        #if os(macOS)
        if managedByPlugins { return plugins?.activeToken(ExchangeManifest.id) }
        #endif
        return lifecycle == .enabled ? localSession : nil
    }

    private var disk = ExchangeDisk()
    private var loginState: String?
    private var refreshedAuth = false
    private let file: URL
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    init(directory: URL, secrets: ExchangeSecretStore, transport: ExchangeTransport,
         managedByPlugins: Bool = true, resolve: @escaping (String) -> [String]) {
        #if os(macOS)
        self.managedByPlugins = managedByPlugins
        #else
        self.managedByPlugins = false
        #endif
        self.directory = directory
        self.secrets = secrets
        self.transport = transport
        self.resolve = resolve
        file = directory.appendingPathComponent("plugin-state.json")
        decoder.dateDecodingStrategy = .iso8601
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        load()
        // A legacy enabled bit is not evidence of an installed, authorized macOS service.
        if self.managedByPlugins && lifecycle != .incompatible { lifecycle = .absent }
    }

    #if os(macOS)
    func bindPlugins(_ manager: PluginManager) {
        guard managedByPlugins else { return }
        plugins = manager
        manager.adapters[ExchangeManifest.id] = PluginManager.Adapter(
            interrupt: { [weak self] reason in await self?.interrupt(reason) },
            synchronize: { [weak self] in self?.synchronizePlugin() },
            removed: { [weak self] in await self?.uninstall() }
        )
        synchronizePlugin()
    }

    private func synchronizePlugin() {
        guard lifecycle != .incompatible, let plugins else { return }
        let installed = plugins.isInstalled(ExchangeManifest.id)
        let next: ExchangeLifecycle = session != nil ? .enabled : (installed ? .installedDisabled : .absent)
        guard next != lifecycle else { return }
        lifecycle = next
        disk.lifecycle = next
        loginState = nil
        status = next == .enabled ? "已启用。不会自动连接或兑换。" : "Exchange 未启用。"
    }

    private func interrupt(_ reason: PluginManager.Interruption) async {
        loginState = nil
        if reason == .disable, lifecycle == .enabled {
            await disable()
            return
        }
        if lifecycle == .enabled { lifecycle = .installedDisabled }
        if reason != .shutdown {
            await host?.disconnectExchange(reason: "Exchange 插件已停止")
        }
        if reason == .revoke {
            // Do not use the network or Keychain grant after withdrawal.
            pendingQuote = nil
            leases = []
            save()
        }
    }
    #endif

    var showsNodeSource: Bool { lifecycle.showsExchangeSource && session != nil }
    var signedIn: Bool { session != nil && secrets.load(account: "account.access") != nil }
    var deviceID: String? { disk.deviceID }

    func text(_ key: String) -> String { ExchangeText.lookup(key, language: language) }

    func spendableText() -> String {
        guard let account, let spendable = ExchangeSplit.spendable(available: account.available) else { return "—" }
        return MicroCR.display(spendable)
    }

    func reserveText() -> String {
        guard let reserve = account?.platformReserve else { return "平台未返回" }
        return MicroCR.display(reserve)
    }

    func estimateText() -> String {
        guard let traffic = host?.sessionTraffic() else { return "本地估算不可用。结算以平台已结算金额为准。" }
        return "本地估算上行 \(traffic.upload) 字节、下行 \(traffic.download) 字节。这不是已结算金额。"
    }

    func leakNote() -> String {
        host?.leakProtectionNote() ?? "宿主未声明防泄漏能力。不能承诺 IPv6、DNS 或 WebRTC 不会泄漏。"
    }

    func ephemeralNodes() -> [ProxyNode] {
        showsNodeSource ? leases.compactMap(makeNode) : []
    }

    func node(id: UUID) -> ProxyNode? { ephemeralNodes().first { $0.id == id } }
    func owns(_ id: UUID?) -> Bool { id.map { value in leases.contains { $0.nodeID == value } } ?? false }

    func install(accepted: Set<String>) {
        guard !managedByPlugins else { return }
        guard ExchangeTransition.install.apply(to: lifecycle) != nil else {
            status = "当前状态不能安装。"
            return
        }
        guard accepted == ExchangeManifest.permissions else {
            status = "需要逐项同意全部权限后才能安装。权限不会默认勾选。"
            return
        }
        guard ExchangeManifest.hostSupports(range: ExchangeManifest.hostAPIRange) else {
            disk.lifecycle = .incompatible
            publish("宿主接口不兼容，插件保持停用。")
            return
        }
        disk.lifecycle = .installedDisabled
        disk.consent = accepted.sorted()
        publish("已安装并停用。启用不会连接、贡献或扣减余额。默认不共享本机网络。")
    }

    func enable() {
        guard !managedByPlugins else { return }
        localSession = UUID()
        guard ExchangeTransition.enable.apply(to: lifecycle) != nil,
              Set(disk.consent) == ExchangeManifest.permissions else {
            status = "请先安装并同意权限。"
            return
        }
        disk.lifecycle = .enabled
        publish("已启用。尚未登录，也没有发起连接或兑换。")
    }

    func disable() async {
        guard ExchangeTransition.beginDisable.apply(to: lifecycle) != nil else { return }
        disk.lifecycle = .disabling
        publish("正在停用。新的 Exchange 会话已禁止。")
        await host?.disconnectExchange(reason: "停用 Exchange")
        await closeRemoteLeases()
        leases = []
        disk.leases = []
        pendingQuote = nil
        disk.pendingQuote = nil
        disk.lifecycle = .installedDisabled
        publish("已停用。平台账户和余额仍保留。本机租约已阻断。")
    }

    func uninstall() async {
        if lifecycle == .enabled { await disable() }
        guard ExchangeTransition.beginUninstall.apply(to: lifecycle) != nil || lifecycle == .incompatible else {
            status = "请先停用，再卸载。"
            return
        }
        for name in disk.secretNames { secrets.delete(account: name) }
        for name in ["account.access", "account.refresh", "device.private", "oidc.verifier"] {
            secrets.delete(account: name)
        }
        disk = ExchangeDisk()
        try? FileManager.default.removeItem(at: file)
        account = nil
        catalog = []
        leases = []
        ledger = []
        pendingQuote = nil
        lifecycle = .absent
        loginState = nil
        originText = ""
        issuerText = ""
        clientID = ""
        reportText = ""
        sameConditionNotice = false
        language = disk.language
        logs.removeAll()
        status = "已卸载本地插件。平台账户和余额未删除，其他设备授权不受影响。"
    }

    func setSameCondition(_ value: Bool) {
        guard sameConditionNotice != value else { return }
        Task { @MainActor in
            sameConditionNotice = value
            save()
        }
    }

    func setLanguage(_ value: String) {
        let next = value == "en" ? "en" : "zh-Hans"
        guard language != next else { return }
        Task { @MainActor in
            language = next
            disk.language = next
            save()
        }
    }

    func saveEndpoint() {
        _ = saveEndpoint(origin: originText, issuer: issuerText, client: clientID)
    }

    /// 校验失败时不改已保存地址。页面只在确认后调用。
    @discardableResult
    func saveEndpoint(origin: String, issuer: String, client: String) -> Bool {
        guard lifecycle == .enabled || lifecycle == .installedDisabled else {
            status = "请先安装插件。"
            return false
        }
        guard let parsed = ExchangeOrigin.parse(origin) else {
            status = "平台地址必须是不含路径和账号的 HTTPS 源。"
            return false
        }
        let issuerTrimmed = issuer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard issuerTrimmed.isEmpty || ExchangeOrigin.parse(issuerTrimmed) != nil else {
            status = "身份地址必须是 HTTPS 源。"
            return false
        }
        let clientTrimmed = client.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clientTrimmed.isEmpty, !clientTrimmed.contains(" ") else {
            status = "需要平台发放的客户端标识。"
            return false
        }
        disk.origin = parsed.absoluteString
        disk.issuer = issuerTrimmed.isEmpty ? parsed.absoluteString : ExchangeOrigin.parse(issuerTrimmed)?.absoluteString
        disk.clientID = clientTrimmed
        originText = disk.origin ?? ""
        issuerText = disk.issuer ?? ""
        clientID = clientTrimmed
        save()
        status = "已保存平台地址。这不是登录，也还没有联网。"
        return true
    }

    func loginURL() async -> URL? {
        guard lifecycle.allowsOrders, let issuer = disk.issuer.flatMap(ExchangeOrigin.parse), let client = disk.clientID else {
            status = "请先启用插件并保存 HTTPS 平台地址。"
            return nil
        }
        do {
            let document = try await discovery(issuer)
            guard let authorize = document.authorization, let token = document.token else {
                status = "身份页面缺少授权或令牌地址。"
                return nil
            }
            let verifier = PKCE.verifier()
            let state = UUID().uuidString
            try remember("oidc.verifier", verifier)
            loginState = state
            disk.tokenEndpoint = token.absoluteString
            save()
            var components = URLComponents(url: authorize, resolvingAgainstBaseURL: false)
            components?.queryItems = [
                URLQueryItem(name: "response_type", value: "code"),
                URLQueryItem(name: "client_id", value: client),
                URLQueryItem(name: "redirect_uri", value: ExchangeManifest.redirectURI),
                URLQueryItem(name: "scope", value: "openid"),
                URLQueryItem(name: "state", value: state),
                URLQueryItem(name: "code_challenge", value: PKCE.challenge(verifier)),
                URLQueryItem(name: "code_challenge_method", value: "S256")
            ]
            status = "已打开平台身份页面。跃界不接收管理员密码。"
            return components?.url
        } catch {
            status = failureText(error)
            return nil
        }
    }

    func completeLogin(_ callback: String) async {
        guard lifecycle.allowsOrders, let expected = loginState,
              let parsed = ExchangeCallback.parse(callback, expectedState: expected),
              let verifier = secrets.load(account: "oidc.verifier"),
              let tokenURL = disk.tokenEndpoint.flatMap(URL.init(string:)),
              let client = disk.clientID else {
            status = "登录回调无效，或登录状态已丢失。请重新登录。"
            return
        }
        do {
            let token = try await tokenRequest(tokenURL, form: [
                "grant_type": "authorization_code", "code": parsed.code, "redirect_uri": ExchangeManifest.redirectURI,
                "client_id": client, "code_verifier": verifier
            ])
            try storeSession(token)
            loginState = nil
            secrets.delete(account: "oidc.verifier")
            try await registerDevice()
            await refresh()
        } catch {
            status = failureText(error)
        }
    }

    func signOut() async {
        guard lifecycle == .enabled || lifecycle == .disabling else { return }
        await host?.disconnectExchange(reason: "退出 Exchange")
        await closeRemoteLeases()
        secrets.delete(account: "account.access")
        secrets.delete(account: "account.refresh")
        leases = []
        disk.leases = []
        account = nil
        disk.account = nil
        disk.accountID = nil
        ledger = []
        disk.ledger = []
        pendingQuote = nil
        disk.pendingQuote = nil
        save()
        status = "已退出本机会话。平台账户和余额仍保留。"
    }

    func refresh() async {
        guard lifecycle.allowsRead else {
            status = "插件未启用，不会访问 Exchange。"
            return
        }
        guard signedIn, disk.origin != nil else {
            status = signedIn ? "尚未配置平台地址。" : "尚未登录。余额区为空，因为没有平台响应。"
            return
        }
        busy = true
        defer { busy = false }
        do {
            try await sync(full: disk.cursor == nil)
            let events = try await client().get("/v1/events", query: disk.cursor.map { [URLQueryItem(name: "cursor", value: $0)] } ?? [])
            if try applyEvents(events) { try await sync(full: true) }
            status = "已同步平台数据。余额只读，不能离线扣减。"
        } catch {
            status = failureText(error) + " 显示的是上次成功同步，过期报价不能兑换。"
        }
    }

    private func permits(_ inputs: [String: String]) async -> Bool {
        guard lifecycle == .enabled, session != nil else { status = ExchangeRedeemBlock.pluginOff.rawValue; return false }
        #if os(macOS)
        if managedByPlugins {
            do {
                guard let plugins else { throw ExchangeCallError.pluginInactive }
                switch try await plugins.evaluate(ExchangeManifest.id, inputs: inputs) {
                case "allow": return true
                case "quota": status = "额度无效或已用完。"
                case "term": status = "请选择有效的期限。"
                case "inactive": status = "租约已过期或未生效。"
                case "reprice": status = "报价已过期或价格已变化，请重新询价。"
                case "refresh": status = ExchangeRedeemBlock.staleBalance.rawValue
                case "balance": status = ExchangeRedeemBlock.insufficientBalance.rawValue
                case "stock": status = ExchangeRedeemBlock.noStock.rawValue
                default: status = "插件未批准本次操作。"
                }
            } catch { status = "无法通过 Exchange 插件校验，本次操作已取消。" }
            return false
        }
        #endif
        return true
    }

    private func permitsConnection(_ lease: ExchangeLeaseRecord) async -> Bool {
        let expires = ExchangeJSON.time(lease.expiresAt) ?? .distantPast
        guard await permits(["action": "connect", "state": lease.state,
                             "expires": String(expires.timeIntervalSince1970),
                             "quota": lease.quotaBytes, "used": lease.usedBytes ?? "0"]) else { return false }
        guard showsNodeSource, leases.contains(lease), !managedByPlugins || expires > Date() else {
            status = "授权已变化，请刷新资源后重试。"
            return false
        }
        return true
    }

    func requestQuote(resourceID: String, termSeconds: Int, quotaBytes: String) async {
        guard lifecycle.allowsOrders else { status = ExchangeRedeemBlock.pluginOff.rawValue; return }
        guard let item = catalog.first(where: { $0.id == resourceID }) else {
            status = "资源不在当前目录中。请先刷新。"
            return
        }
        guard item.stock > 0 else { status = ExchangeRedeemBlock.noStock.rawValue; return }
        guard let balance = account else { status = ExchangeRedeemBlock.staleBalance.rawValue; return }
        guard await permits(["action": "quote", "quota": quotaBytes, "term": String(termSeconds),
                             "balanceTime": String(balance.fetchedAt.timeIntervalSince1970), "stock": String(item.stock)]),
              catalog.contains(item), account == balance else { return }
        do {
            // shortcut: quota stays a decimal string; term and sessions are JSON numbers until OpenAPI arrives.
            let data = try await client().post("/v1/quotes", json: [
                "resource_id": resourceID, "term_seconds": termSeconds,
                "quota_bytes": quotaBytes, "max_sessions": 1
            ], idempotencyKey: UUID().uuidString)
            guard let json = ExchangeJSON.object(data),
                  let id = json["quote_id"] as? String,
                  let price = json["price_version"] as? String,
                  let expiryRaw = json["expires_at"] as? String,
                  let expiry = ExchangeJSON.time(expiryRaw),
                  let debit = ExchangeJSON.money(json, "max_debit"),
                  let rule = json["refund_rule"] as? String else {
                throw ExchangeCallError.invalidResponse
            }
            let quote = ExchangePendingQuote(
                quoteID: id, resourceID: resourceID, priceVersion: price, expiresAt: expiry, maxDebit: debit,
                refundRule: rule, termSeconds: termSeconds, quotaBytes: quotaBytes, idempotencyKey: nil
            )
            pendingQuote = quote
            disk.pendingQuote = quote
            save()
            status = "报价 \(MicroCR.display(debit)) 上限，\(rule)。确认前不会下单。"
        } catch {
            status = failureText(error)
        }
    }

    func confirmRedeem() async {
        guard var quote = pendingQuote, let item = catalog.first(where: { $0.id == quote.resourceID }) else {
            status = "没有可确认的报价。"
            return
        }
        guard let balance = account else { status = ExchangeRedeemBlock.staleBalance.rawValue; return }
        guard await permits(["action": "redeem", "quota": quote.quotaBytes, "term": String(quote.termSeconds),
                             "stock": String(item.stock), "samePrice": String(quote.priceVersion == item.priceVersion),
                             "expires": String(quote.expiresAt.timeIntervalSince1970), "debit": quote.maxDebit,
                             "balanceTime": String(balance.fetchedAt.timeIntervalSince1970), "available": balance.available]),
              pendingQuote == quote, catalog.contains(item), account == balance else { return }
        let decision = ExchangeRedeem.block(
            quote: ExchangeQuote(id: quote.quoteID, resourceID: quote.resourceID, priceVersion: quote.priceVersion,
                                 expiresAt: quote.expiresAt, maxDebit: quote.maxDebit, refundRule: quote.refundRule,
                                 termSeconds: quote.termSeconds, quotaBytes: quote.quotaBytes),
            confirmed: true, now: Date(), lifecycle: lifecycle, available: account?.available,
            fetchedAt: account?.fetchedAt, stock: item.stock
        )
        if let decision { status = decision.rawValue; return }
        if quote.idempotencyKey == nil { quote.idempotencyKey = UUID().uuidString }
        pendingQuote = quote
        disk.pendingQuote = quote
        save()
        let key = quote.idempotencyKey!
        do {
            var data = try await submitOrder(quoteID: quote.quoteID, key: key)
            var json = ExchangeJSON.object(data) ?? [:]
            if json["lease_id"] == nil, let orderID = json["id"] as? String, !terminal(json["state"] as? String) {
                data = try await client().get("/v1/orders/\(orderID)")
                json = ExchangeJSON.object(data) ?? [:]
            }
            if let code = json["failure_code"] as? String, !code.isEmpty {
                status = orderFailure(code)
                return
            }
            guard let leaseID = json["lease_id"] as? String else {
                status = "订单尚未签发租约。请稍后刷新，不要再次确认同一报价。"
                return
            }
            try await pullLease(leaseID)
            guard let lease = leases.first(where: { $0.leaseID == leaseID }) else { return }
            if !lease.hostSupports || !lease.endpointAccepted {
                _ = try? await client().post("/v1/leases/\(lease.leaseID)/close", json: [:], idempotencyKey: UUID().uuidString)
                leases.removeAll { $0.leaseID == leaseID }
                disk.leases = leases
                save()
                status = lease.hostSupports ? "出口地址不是可接受的公网地址，已关闭租约。" : "宿主不支持该协议，已关闭租约，没有改用其他协议。"
                return
            }
            guard await permitsConnection(lease) else { return }
            guard let node = makeNode(lease), let host else {
                status = "宿主没有接上连接。租约保留在我的资源中，可手动关闭。"
                return
            }
            do {
                try await host.connectExchange(node)
                status = "已按确认结果连接。等待兑换完成不等于订单尚未连接；当前网络状态见宿主连接条。"
            } catch {
                status = "连接失败，租约仍在有效期内，可稍后重试。没有回落直连。"
            }
        } catch {
            status = failureText(error)
        }
    }

    func connectListed(_ node: ProxyNode) async {
        guard lifecycle.allowsOrders, let lease = leases.first(where: { $0.nodeID == node.id }) else {
            status = "这个 Exchange 节点已不在当前授权中。"
            return
        }
        guard await permitsConnection(lease) else { return }
        guard lease.hostSupports, lease.endpointAccepted, let built = makeNode(lease) else {
            status = "授权不可用。没有改用自建节点或直连。"
            return
        }
        do { try await host?.connectExchange(built) }
        catch { status = "连接失败。没有改用其他来源。" }
    }

    func noteDropped(_ id: UUID?) {
        guard owns(id) else { return }
        status = sameConditionNotice
            ? "Exchange 连接已断开。同条件更换也要重新确认报价，不会使用自建节点或直连。"
            : "Exchange 连接已断开。未改用其他来源或直连。"
    }

    func closeLease(_ id: String) async {
        guard let lease = leases.first(where: { $0.leaseID == id }) else { return }
        if owns(lease.nodeID) { await host?.disconnectExchange(reason: "关闭 Exchange 租约") }
        do {
            _ = try await client().post("/v1/leases/\(lease.leaseID)/close", json: [:], idempotencyKey: UUID().uuidString)
            secrets.delete(account: "lease.\(lease.leaseID)")
            leases.removeAll { $0.leaseID == id }
            disk.leases = leases
            save()
            status = "已关闭租约。"
        } catch {
            leases.removeAll { $0.leaseID == id }
            disk.leases = leases
            save()
            status = "本机已阻断该租约。平台关闭尚未完成，状态为待同步。"
        }
    }

    func renewLease(_ id: String) async {
        guard leases.contains(where: { $0.leaseID == id }) else { return }
        do {
            _ = try await client().post("/v1/leases/\(id)/renew", json: [:], idempotencyKey: UUID().uuidString)
            try await pullLease(id)
            status = "已请求续期。是否延长期限以平台响应为准。"
        } catch {
            status = failureText(error)
        }
    }

    func revokeThisDevice() async {
        guard let id = disk.deviceID else { status = "还没有绑定设备。"; return }
        do {
            _ = try await client().post("/v1/devices/\(id)/revoke", json: [:], idempotencyKey: UUID().uuidString)
            await signOut()
            status = "已撤销本设备。其他设备需要各自撤销。"
        } catch {
            status = failureText(error)
        }
    }

    func submitReport() async {
        let text = reportText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { status = "请填写最少必要的说明。"; return }
        do {
            _ = try await client().post("/v1/abuse/reports", json: [
                "category": reportCategory, "summary": text
            ], idempotencyKey: UUID().uuidString)
            reportText = ""
            status = "已提交举报。没有附带浏览记录。"
        } catch {
            status = failureText(error)
        }
    }

    func deletionNotice() -> String {
        "注销账户必须在平台身份页面单独确认。卸载插件不会删除余额。当前没有已联调的注销接口，客户端不会假装已经注销。"
    }

    private func registerDevice() async throws {
        let name = ProcessInfo.processInfo.hostName
        #if os(iOS)
        let platform = "ios"
        #else
        let platform = "macos"
        #endif
        let proof = try ExchangeDeviceProof.generate(name: name, platform: platform)
        try remember("device.private", proof.privateKey)
        let data = try await client().post("/v1/devices/register", json: [
            "display_name": name, "platform": platform, "public_key": proof.publicKey, "proof": proof.proof
        ], idempotencyKey: UUID().uuidString)
        guard let id = ExchangeJSON.object(data)?["device_id"] as? String, ExchangePath.decide("/v1/devices/\(id)/revoke", mode: .enabled) == .allow else {
            throw ExchangeCallError.invalidResponse
        }
        disk.deviceID = id
        save()
    }

    private func sync(full: Bool) async throws {
        let accountData = try await client().get("/v1/account")
        guard let json = ExchangeJSON.object(accountData),
              let accountID = json["account_id"] as? String,
              let available = ExchangeJSON.money(json, "available"),
              let pending = ExchangeJSON.money(json, "pending"),
              let reserved = ExchangeJSON.money(json, "reserved"),
              let frozen = ExchangeJSON.money(json, "frozen"),
              let serverTime = json["server_time"] as? String,
              ExchangeJSON.time(serverTime) != nil else { throw ExchangeCallError.invalidResponse }
        if let previous = disk.accountID, previous != accountID { wipeAccountData() }
        let routers = (json["routers"] as? [[String: Any]] ?? []).compactMap { item -> ExchangeRouterSummary? in
            guard let id = item["id"] as? String, let name = item["name"] as? String else { return nil }
            return ExchangeRouterSummary(id: id, name: name, status: item["status"] as? String ?? "unknown")
        }
        let cache = ExchangeAccountCache(
            accountID: accountID, available: available, pending: pending, reserved: reserved, frozen: frozen,
            platformReserve: ExchangeJSON.money(json, "platform_reserve"), serverTime: serverTime,
            fetchedAt: Date(), routers: routers
        )
        disk.accountID = accountID
        disk.account = cache
        account = cache
        let ledgerData = try await client().get("/v1/account/ledger")
        ledger = ExchangeJSON.rows(ledgerData, key: "entries").compactMap(Self.ledgerRow)
        disk.ledger = ledger
        let entitlementData = try await client().get("/v1/account/entitlements")
        let entitlementIDs = Set(ExchangeJSON.rows(entitlementData, key: "entitlements").compactMap { $0["id"] as? String })
        let catalogData = try await client().get("/v1/catalog")
        catalog = ExchangeJSON.rows(catalogData, key: "items").compactMap(Self.catalogItem)
        disk.catalog = catalog
        if full {
            for lease in leases where !["CLOSED", "EXPIRED", "REVOKED"].contains(lease.state) {
                try? await pullLease(lease.leaseID)
            }
        }
        leases.removeAll { lease in
            !entitlementIDs.isEmpty && !entitlementIDs.contains(lease.entitlementID) && ["REVOKED", "EXPIRED", "CLOSED"].contains(lease.state)
        }
        disk.leases = leases
        if let cursor = ExchangeJSON.object(try await client().get("/v1/events"))?["next_cursor"] as? String {
            disk.cursor = cursor
        }
        save()
        _ = entitlementIDs
    }

    private func applyEvents(_ data: Data) throws -> Bool {
        let rows = ExchangeJSON.rows(data, key: "events")
        var log = ExchangeEventLog()
        log.clearFullSync()
        var full = false
        for row in rows {
            guard let id = row["event_id"] as? String, let type = row["type"] as? String,
                  let version = ExchangeJSON.int(row, "version") else { continue }
            if disk.seenEventIDs.contains(id) { continue }
            let event = ExchangeEvent(id: id, type: type, version: version, revision: ExchangeJSON.int(row, "revision"), subject: row["subject_id"] as? String)
            if log.accept(event) {
                disk.seenEventIDs.append(id)
                if type == "lease.revoked" || type == "device.revoked" { full = true }
            }
            if log.needsFullSync { full = true }
        }
        if disk.seenEventIDs.count > 200 { disk.seenEventIDs.removeFirst(disk.seenEventIDs.count - 200) }
        if let cursor = ExchangeJSON.object(data)?["next_cursor"] as? String { disk.cursor = cursor }
        if full {
            awaitDisconnectRevoked()
        }
        save()
        return full
    }

    private func awaitDisconnectRevoked() {
        Task { await host?.disconnectExchange(reason: "Exchange 授权被撤销") }
    }

    private func pullLease(_ id: String) async throws {
        let data = try await client().get("/v1/leases/\(id)")
        guard let json = ExchangeJSON.object(data),
              let leaseID = json["lease_id"] as? String,
              let resourceID = json["resource_id"] as? String,
              let entitlementID = json["entitlement_id"] as? String,
              let state = json["state"] as? String,
              let connection = json["connection"] as? [String: Any],
              let protocolName = (connection["protocol"] as? String)?.lowercased(),
              let server = connection["server"] as? String,
              let port = ExchangeJSON.int(connection, "port"), (1...65535).contains(port) else { throw ExchangeCallError.invalidResponse }
        if let bound = json["device_id"] as? String, let own = disk.deviceID, bound != own {
            throw ExchangeCallError.http(code: "DEVICE_REVOKED", message: "租约不属于这台设备")
        }
        if let secret = connection["secret"] as? String, !secret.isEmpty {
            try remember("lease.\(leaseID)", secret)
        }
        let supported = host?.supportedProtocols().contains(protocolName) ?? false
        let accepted = ExchangeEndpointGuard.accepts(host: server, addresses: resolve(server))
        let existing = leases.first { $0.leaseID == leaseID }?.nodeID ?? UUID()
        let record = ExchangeLeaseRecord(
            leaseID: leaseID, resourceID: resourceID, entitlementID: entitlementID, state: state,
            expiresAt: json["expires_at"] as? String ?? "", quotaBytes: ExchangeJSON.money(json, "quota_bytes") ?? "0",
            usedBytes: ExchangeJSON.money(json, "used_bytes"), region: catalog.first { $0.id == resourceID }?.region ?? "",
            protocolName: protocolName, server: server, port: port,
            transport: (connection["transport"] as? String)?.lowercased() ?? "tcp",
            security: (connection["security"] as? String)?.lowercased() ?? "none",
            username: connection["username"] as? String, method: connection["method"] as? String,
            sni: connection["sni"] as? String, uuid: connection["uuid"] as? String,
            nodeID: existing, endpointAccepted: accepted, hostSupports: supported
        )
        leases.removeAll { $0.leaseID == leaseID }
        if !["CLOSED", "EXPIRED", "REVOKED"].contains(state) { leases.append(record) }
        disk.leases = leases
        save()
    }

    private func submitOrder(quoteID: String, key: String) async throws -> Data {
        do {
            return try await client().post("/v1/orders", json: ["quote_id": quoteID], idempotencyKey: key)
        } catch ExchangeCallError.timedOut {
            return try await client().post("/v1/orders", json: ["quote_id": quoteID], idempotencyKey: key)
        }
    }

    private func closeRemoteLeases() async {
        for lease in leases {
            secrets.delete(account: "lease.\(lease.leaseID)")
            _ = try? await client().post("/v1/leases/\(lease.leaseID)/close", json: [:], idempotencyKey: UUID().uuidString)
        }
    }

    private func client() throws -> ExchangeAPIClient {
        guard let origin = disk.origin.flatMap(URL.init(string:)) else { throw ExchangeCallError.insecureURL }
        let closing = lifecycle == .disabling
        let token = session
        guard closing || token != nil else { throw ExchangeCallError.pluginInactive }
        let api = ExchangeAPIClient(transport: transport, origin: origin, lifecycle: lifecycle)
        api.sessionValid = { [weak self] in
            guard let self else { return false }
            return closing ? self.lifecycle == .disabling : self.session == token && self.lifecycle == .enabled
        }
        api.token = secrets.load(account: "account.access")
        return api
    }

    private func discovery(_ issuer: URL) async throws -> (authorization: URL?, token: URL?) {
        var components = URLComponents(url: issuer, resolvingAgainstBaseURL: false)
        components?.path = "/.well-known/openid-configuration"
        guard let url = components?.url else { throw ExchangeCallError.insecureURL }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let active = session else { throw ExchangeCallError.pluginInactive }
        let (data, response) = try await transport.send(request)
        guard active == session else { throw ExchangeCallError.pluginInactive }
        guard (200...299).contains(response.statusCode), let json = ExchangeJSON.object(data) else {
            throw ExchangeCallError.invalidResponse
        }
        return (https(json["authorization_endpoint"]), https(json["token_endpoint"]))
    }

    private func tokenRequest(_ url: URL, form: [String: String]) async throws -> [String: Any] {
        guard url.scheme?.lowercased() == "https", url.user == nil else { throw ExchangeCallError.insecureURL }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = form.map { key, value in
            "\(key.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? key)=\(value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? value)"
        }.joined(separator: "&").data(using: .utf8)
        guard let active = session else { throw ExchangeCallError.pluginInactive }
        let (data, response) = try await transport.send(request)
        guard active == session else { throw ExchangeCallError.pluginInactive }
        guard (200...299).contains(response.statusCode), let json = ExchangeJSON.object(data),
              json["access_token"] is String else { throw ExchangeCallError.invalidResponse }
        if json["access_token"] is NSNull { throw ExchangeCallError.invalidResponse }
        return json
    }

    private func storeSession(_ json: [String: Any]) throws {
        guard let access = json["access_token"] as? String, !access.isEmpty else { throw ExchangeCallError.invalidResponse }
        try remember("account.access", access)
        if let refresh = json["refresh_token"] as? String, !refresh.isEmpty {
            try remember("account.refresh", refresh)
        }
        refreshedAuth = false
    }

    private func https(_ value: Any?) -> URL? {
        guard let text = value as? String, let url = URL(string: text), url.scheme?.lowercased() == "https", url.user == nil else {
            return nil
        }
        return url
    }

    private func remember(_ name: String, _ secret: String) throws {
        try secrets.save(account: name, secret: secret)
        if !disk.secretNames.contains(name) { disk.secretNames.append(name) }
    }

    private func wipeAccountData() {
        for name in disk.secretNames where name.hasPrefix("lease.") { secrets.delete(account: name) }
        secrets.delete(account: "account.access")
        secrets.delete(account: "account.refresh")
        leases = []
        ledger = []
        account = nil
        disk.leases = []
        disk.ledger = []
        disk.account = nil
        disk.cursor = nil
    }

    private func makeNode(_ lease: ExchangeLeaseRecord) -> ProxyNode? {
        guard lease.endpointAccepted, lease.hostSupports,
              let protocolType = ProxyProtocolType(rawValue: lease.protocolName),
              let secret = secrets.load(account: "lease.\(lease.leaseID)"), !secret.isEmpty else { return nil }
        let usesIdentity = protocolType == .vless || protocolType == .vmess
        return ProxyNode(
            id: lease.nodeID,
            name: "Exchange \(lease.region) \(lease.leaseID)",
            protocolType: protocolType,
            server: lease.server,
            port: lease.port,
            uuid: usesIdentity ? (lease.uuid ?? secret) : lease.uuid,
            password: usesIdentity ? nil : secret,
            username: lease.username,
            method: lease.method,
            transport: TransportType(rawValue: lease.transport) ?? .tcp,
            security: SecurityType(rawValue: lease.security) ?? .tls,
            sni: lease.sni,
            countryCode: lease.region.count == 2 ? lease.region : nil,
            countryName: lease.region.count == 2 ? nil : lease.region,
            sourceName: ExchangeNode.sourceName,
            nodeFingerprint: ExchangeNode.fingerprint(lease.leaseID),
            lastTestStatus: .untested,
            note: "短期授权 \(lease.entitlementID)。不可导出。"
        )
    }

    private func terminal(_ state: String?) -> Bool {
        ["FAILED", "CANCELLED", "REFUNDED", "CLOSED"].contains(state ?? "")
    }

    private func orderFailure(_ code: String) -> String {
        switch code {
        case "QUOTE_EXPIRED": return ExchangeRedeemBlock.quoteExpired.rawValue
        case "INSUFFICIENT_BALANCE": return ExchangeRedeemBlock.insufficientBalance.rawValue
        case "CAPACITY_EXHAUSTED", "RESOURCE_UNAVAILABLE": return ExchangeRedeemBlock.noStock.rawValue
        case "RISK_REVIEW": return "这笔兑换正在风险审核，没有重复下单。"
        case "QUOTA_EXHAUSTED": return "额度已用完，连接应停止。不能透支。"
        case "DEVICE_REVOKED": return "设备授权已撤销。"
        case "PLATFORM_UNAVAILABLE": return "平台暂不可用。已有的自建节点和订阅不受影响。"
        default: return "平台返回 \(code)。没有创建另一笔订单。"
        }
    }

    private func failureText(_ error: Error) -> String {
        if let call = error as? ExchangeCallError {
            switch call {
            case .pluginInactive: return "插件未启用，请求已取消。"
            case .insecureURL: return "地址不是受信任的 HTTPS。"
            case .pathRejected: return "该接口不在本期客户端范围内。"
            case .certificateRejected: return "证书校验失败，已拒绝连接。"
            case .timedOut: return "平台超时。同一笔确认会沿用原来的幂等键。"
            case .remoteCodeRejected: return "已拒绝远端代码。"
            case .http(let code, let message): return orderFailure(code) == "平台返回 \(code)。没有创建另一笔订单。" ? message : orderFailure(code)
            case .invalidResponse: return "平台响应无法识别，没有当作成功。"
            }
        }
        return "Exchange 请求失败。没有改动其他节点。"
    }

    private static func ledgerRow(_ json: [String: Any]) -> ExchangeLedgerRow? {
        guard let id = json["id"] as? String, let amount = ExchangeJSON.money(json, "amount") else { return nil }
        let gross = ExchangeJSON.money(json, "gross")
        let personal = ExchangeJSON.money(json, "personal_share")
        let reserve = ExchangeJSON.money(json, "platform_reserve")
        let conserved: Bool
        if let gross, let personal, let reserve {
            conserved = ExchangeSplit.isConserved(gross: gross, personal: personal, reserve: reserve)
        } else {
            conserved = false
        }
        return ExchangeLedgerRow(
            id: id, kind: json["kind"] as? String ?? "entry", gross: gross, personal: personal, reserve: reserve,
            amount: amount, createdAt: json["created_at"] as? String ?? "", memo: json["memo"] as? String,
            conserved: conserved
        )
    }

    private static func catalogItem(_ json: [String: Any]) -> ExchangeCatalogItem? {
        guard let id = json["id"] as? String, let region = json["region"] as? String,
              let protocolName = (json["protocol"] as? String)?.lowercased(),
              let stock = ExchangeJSON.int(json, "stock"), let price = json["price_version"] as? String else { return nil }
        return ExchangeCatalogItem(
            id: id, region: region, ipAttribute: json["ip_attribute"] as? String ?? "未标明",
            protocolName: protocolName, ipv6: ExchangeJSON.bool(json, "ipv6"), udp: ExchangeJSON.bool(json, "udp"),
            stock: stock, healthCheckedAt: json["health_checked_at"] as? String, priceVersion: price
        )
    }

    private func publish(_ message: String) {
        lifecycle = disk.lifecycle
        status = message
        log(message)
        save()
    }

    private func log(_ message: String) {
        logs.append(ExchangeRedactor.redact(message))
        if logs.count > 50 { logs.removeFirst(logs.count - 50) }
    }

    private func load() {
        guard let data = try? Data(contentsOf: file) else { return }
        guard let stored = try? decoder.decode(ExchangeDisk.self, from: data), stored.schema == 1 else {
            lifecycle = .incompatible
            status = "本地插件数据无法识别，已停止使用，没有联网。"
            return
        }
        disk = stored
        lifecycle = stored.lifecycle
        account = stored.account
        catalog = stored.catalog
        leases = stored.leases
        ledger = stored.ledger
        pendingQuote = stored.pendingQuote
        originText = stored.origin ?? ""
        issuerText = stored.issuer ?? ""
        clientID = stored.clientID ?? ""
        language = stored.language
        sameConditionNotice = stored.sameConditionNotice
        if lifecycle == .disabling || lifecycle == .uninstalling {
            lifecycle = .error
            disk.lifecycle = .error
            status = "上次停用或卸载没有完成。插件已停止，请卸载后重装。没有自动联网。"
        }
    }

    private func save() {
        guard lifecycle != .incompatible else { return }
        disk.lifecycle = lifecycle
        disk.language = language
        disk.sameConditionNotice = sameConditionNotice
        disk.account = account
        disk.catalog = catalog
        disk.leases = leases
        disk.ledger = ledger
        disk.pendingQuote = pendingQuote
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try encoder.encode(disk)
            let temporary = directory.appendingPathComponent("plugin-state.tmp")
            try data.write(to: temporary, options: .atomic)
            if FileManager.default.fileExists(atPath: file.path) {
                _ = try FileManager.default.replaceItemAt(file, withItemAt: temporary)
            } else {
                try FileManager.default.moveItem(at: temporary, to: file)
            }
        } catch {
            status = "本地插件状态没有写完，已保留上一份。"
        }
    }
}

extension ProxyNode {
    var isExchangeLease: Bool {
        ExchangeNode.isLease(sourceName: sourceName, fingerprint: nodeFingerprint, subscriptionID: subscriptionID)
    }
}
