import Combine
import CryptoKit
import Foundation
import Security
#if os(macOS)
import LocalAuthentication
#endif

struct RouterControlEvent: Identifiable {
    let id = UUID()
    let date = Date()
    let message: String
}

@MainActor
final class RouterIntegration: ObservableObject {
    static let shared = RouterIntegration()

    @Published private(set) var serverOrigin: URL?
    @Published private(set) var deviceID: String?
    @Published private(set) var credentialExpiresAt: Date?
    @Published private(set) var policy: RouterPolicy?
    @Published private(set) var regions: [RouterRegion] = []
    @Published private(set) var pools: [RouterEgressPool] = []
    @Published private(set) var diagnostic: RouterEgressDiagnostic?
    @Published private(set) var tlsVerifiedOrigin: URL?
    @Published private(set) var statusText = "未配对"
    @Published private(set) var errorText: String?
    @Published private(set) var isBusy = false
    @Published private(set) var events: [RouterControlEvent] = []

    var isEnrolled: Bool { deviceID != nil }
    var canForget: Bool { isEnrolled || UserDefaults.standard.bool(forKey: Self.credentialBlockedKey) }

    private static let credentialBlockedKey = "router-enrollment-blocked"
    private let capabilities: RouterCapabilities = {
        #if os(macOS)
        let platform = "macos"
        #else
        let platform = "ios"
        #endif
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return RouterCapabilities(
            platform: platform,
            osVersion: "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)",
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0",
            features: ["proxy_only"]
        )
    }()
    private var record: RouterCredentialStore.Record?
    private var api: RouterAPIClient?
    private var allowedModes: [RouterRouteMode] = []
    private var foreground = false
    private var polling: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    private var failures = 0
    private var unsupportedSchema = false
    private var hasLoadedInventory = false

    private init() {}

    func resume() {
        guard !foreground else { return }
        foreground = true
        if record == nil, !UserDefaults.standard.bool(forKey: Self.credentialBlockedKey) {
            do {
                if let saved = try RouterCredentialStore.load(), saved.authorization != nil {
                    install(saved)
                    statusText = policy == nil ? "已配对，等待同步" : "已读入缓存策略，等待同步"
                }
            } catch {
                errorText = message(for: error)
            }
        }
        checkExpiry()
        watchExpiry()
        startPolling()
    }

    func suspend() {
        foreground = false
        polling?.cancel()
        polling = nil
        expiry?.cancel()
        expiry = nil
    }

    func probe(address: String) async {
        await perform {
            tlsVerifiedOrigin = nil
            let origin = try RouterAPIClient.origin(from: address)
            try await RouterAPIClient(origin: origin).probe()
            tlsVerifiedOrigin = origin
        }
    }

    func enroll(address: String, name: String, code: String) async {
        await perform {
            guard !canForget else { throw RouterIntegrationError.alreadyEnrolled }
            let origin = try RouterAPIClient.origin(from: address)
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !code.isEmpty, name.utf8.count <= 128, code.utf8.count <= 128 else {
                throw RouterIntegrationError.invalidPairing
            }
            let api = RouterAPIClient(origin: origin)
            try await api.probe()
            tlsVerifiedOrigin = origin
            let key = Curve25519.KeyAgreement.PrivateKey()
            var pending = RouterCredentialStore.Record(origin: origin, privateKey: key.rawRepresentation)
            try RouterCredentialStore.save(pending)
            do {
                let authorization = try await api.enroll(
                    pairingCode: code, name: name, publicKey: key.publicKey.rawRepresentation.base64EncodedString(),
                    capabilities: capabilities
                )
                pending.authorization = authorization
                do {
                    guard authorization.expiresAt > Date() else { throw RouterIntegrationError.credentialExpired }
                    try RouterCredentialStore.save(pending)
                } catch {
                    try? await api.revoke(token: authorization.accessToken, deviceID: authorization.deviceID)
                    throw error
                }
            } catch {
                try? RouterCredentialStore.delete()
                throw error
            }
            install(pending)
            statusText = "已配对，等待同步"
            appendEvent("设备已配对")
            watchExpiry()
            defer { startPolling(immediately: false) }
            try await synchronize(loadInventory: true)
        }
    }

    func refresh() async {
        unsupportedSchema = false
        await perform { try await synchronize(loadInventory: true) }
        startPolling(immediately: false)
    }

    func select(country: String, pool: String?) async {
        await perform {
            guard regions.contains(where: { $0.countryCode == country }),
                  pool == nil || pools.contains(where: { $0.id == pool && $0.countryCode == country }) else {
                throw RouterIntegrationError.invalidSelection
            }
            let (api, authorization) = try session()
            let requested = RouterSelection(countryCode: country, egressPoolID: pool, nodeID: nil)
            let response = try await api.select(token: authorization.accessToken, selection: requested)
            try accept(response, selection: requested)
            try await heartbeat(api, authorization: authorization)
        }
    }

    func verifyEgress() async {
        await perform {
            let (api, authorization) = try session()
            let result = try await api.diagnoseEgress(token: authorization.accessToken)
            _ = try session()
            diagnostic = result
            appendEvent("收到 Router 服务端出口探测结果")
        }
    }

    func revoke() async {
        await perform {
            let (api, authorization) = try session()
            try await api.revoke(token: authorization.accessToken, deviceID: authorization.deviceID)
            try clearEnrollment(status: "设备已注销")
        }
    }

    func forget() async {
        await perform { try clearEnrollment(status: "已移除本机配对") }
    }

    private func startPolling(immediately: Bool = true) {
        guard foreground, isEnrolled, polling == nil, !unsupportedSchema else { return }
        polling = Task { [weak self] in
            guard let self else { return }
            if immediately, !self.isBusy {
                await self.perform { try await self.synchronize(loadInventory: false) }
            }
            while !Task.isCancelled && self.isEnrolled {
                let delay = self.failures == 0 ? 30 :
                    min(300, 30 * (1 << min(self.failures, 3)) + Int.random(in: 0...15))
                do { try await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000_000) }
                catch { return }
                if !self.isBusy {
                    await self.perform { try await self.synchronize(loadInventory: false) }
                }
            }
        }
    }

    private func watchExpiry() {
        expiry?.cancel()
        guard foreground, let authorization = record?.authorization else { return }
        let deadline = min(authorization.expiresAt, policy?.expiresAt ?? authorization.expiresAt)
        expiry = Task { [weak self] in
            let interval = min(300, max(0, deadline.timeIntervalSinceNow))
            do { try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000)) }
            catch { return }
            self?.checkExpiry()
            self?.watchExpiry()
        }
    }

    private func checkExpiry() {
        let now = Date()
        if let credentialExpiresAt, now >= credentialExpiresAt {
            do { try clearEnrollment(status: "设备令牌已到期，请重新配对") }
            catch { errorText = message(for: error) }
        } else if let policy, now >= policy.expiresAt {
            self.policy = nil
            diagnostic = nil
            statusText = "策略已到期"
            appendEvent(statusText)
        }
    }

    private func synchronize(loadInventory: Bool) async throws {
        let (api, authorization) = try session()
        let token = authorization.accessToken
        let device = try await api.device(token: token)
        guard device.deviceID == authorization.deviceID else { throw RouterError.invalidResponse }
        if device.status == "revoked" {
            throw RouterError.server(code: "DEVICE_REVOKED", retryable: false)
        }
        allowedModes = authorization.allowedModes.filter { device.allowedModes?.contains($0) != false }
        tlsVerifiedOrigin = api.origin
        do {
            let validator = record?.policies.current(deviceID: authorization.deviceID, now: Date()) == nil
                ? nil : record?.policies.etag
            let response = try await api.policy(token: token, etag: validator)
            try accept(response)
        } catch let error as RouterError where
            ["POLICY_STALE", "CAPABILITY_UNSUPPORTED", "CONFIG_APPLY_FAILED"].contains(error.code) {
            policy = nil
            diagnostic = nil
            statusText = "已拒绝 Router 策略"
            appendEvent(statusText)
            try await api.heartbeat(token: token, capabilities: capabilities,
                                    revision: record?.policies.latest?.revision, errorCode: error.code)
            throw error
        }
        if loadInventory || !hasLoadedInventory {
            let available = try await api.regions(token: token)
            let pools = try await api.egressPools(token: token)
            _ = try session()
            regions = available
            self.pools = pools
            hasLoadedInventory = true
        }
        try await heartbeat(api, authorization: authorization)
    }

    private func accept(_ response: RouterPolicyResponse, selection: RouterSelection? = nil) throws {
        let (_, authorization) = try session()
        guard var updated = record else { throw RouterError.invalidResponse }
        let previousRevision = updated.policies.latest?.revision
        let previousETag = updated.policies.etag
        let received = try updated.policies.receive(
            response, deviceID: authorization.deviceID, allowedModes: allowedModes,
            now: Date(), selection: selection
        )
        if previousRevision != received.revision || previousETag != updated.policies.etag {
            try RouterCredentialStore.save(updated)
            record = updated
        }
        let changed = policy?.revision != received.revision
        let previousCountry = policy?.selection.countryCode
        if changed {
            diagnostic = nil
            appendEvent("已同步策略 · 修订 \(received.revision)")
            if let previousCountry, let country = received.selection.countryCode, previousCountry != country {
                appendEvent("Router 策略地区已更新为 \(country)")
            }
        }
        policy = received
        if let reason = policyRejection {
            statusText = reason
            if changed { appendEvent("策略尚未应用 · \(reason)") }
        } else {
            statusText = "策略已同步 · 客户端直连"
        }
        watchExpiry()
    }

    private var policyRejection: String? {
        guard let policy else { return nil }
        if policy.routeMode == .routerGateway {
            return "已收到 Router 网关策略 · VPN 未建立"
        }
        let unsupported = Set(policy.requiredFeatures).subtracting(capabilities.features)
        if !unsupported.isEmpty || policy.security.killSwitch || policy.security.blockIPv6IfUnsupported ||
            policy.security.allowDirectFallback ||
            policy.dns.blockOutsideTunnel || policy.dns.mode == .tunnelOnly {
            return "本机无法执行此策略要求的网络保护"
        }
        return nil
    }

    private func heartbeat(_ api: RouterAPIClient, authorization: RouterEnrollmentResponse) async throws {
        try await api.heartbeat(token: authorization.accessToken, capabilities: capabilities,
                                revision: policy?.revision,
                                errorCode: policyRejection == nil ? nil : "CAPABILITY_UNSUPPORTED")
    }

    private func session() throws -> (RouterAPIClient, RouterEnrollmentResponse) {
        try Task.checkCancellation()
        guard let api, let authorization = record?.authorization else { throw RouterError.invalidResponse }
        guard authorization.expiresAt > Date() else { throw RouterIntegrationError.credentialExpired }
        return (api, authorization)
    }

    private func install(_ record: RouterCredentialStore.Record) {
        self.record = record
        api = RouterAPIClient(origin: record.origin)
        serverOrigin = record.origin
        deviceID = record.authorization?.deviceID
        credentialExpiresAt = record.authorization?.expiresAt
        if let authorization = record.authorization {
            allowedModes = authorization.allowedModes
            policy = record.policies.current(deviceID: authorization.deviceID, now: Date())
        }
    }

    private func clearEnrollment(status: String) throws {
        UserDefaults.standard.set(true, forKey: Self.credentialBlockedKey)
        polling?.cancel()
        polling = nil
        expiry?.cancel()
        expiry = nil
        record = nil
        api = nil
        allowedModes = []
        serverOrigin = nil
        deviceID = nil
        credentialExpiresAt = nil
        policy = nil
        regions = []
        pools = []
        diagnostic = nil
        tlsVerifiedOrigin = nil
        failures = 0
        unsupportedSchema = false
        hasLoadedInventory = false
        statusText = status
        appendEvent(status)
        try RouterCredentialStore.delete()
        UserDefaults.standard.removeObject(forKey: Self.credentialBlockedKey)
    }

    private func perform(_ operation: () async throws -> Void) async {
        guard !isBusy else { return }
        isBusy = true
        errorText = nil
        defer { isBusy = false }
        do {
            try await operation()
            failures = 0
        } catch {
            guard !Task.isCancelled else { return }
            if let routerError = error as? RouterError {
                if routerError.isCertificateFailure { tlsVerifiedOrigin = nil }
                if ["DEVICE_REVOKED", "UNAUTHORIZED"].contains(routerError.code), isEnrolled {
                    do {
                        try clearEnrollment(status: routerError.code == "DEVICE_REVOKED"
                            ? "设备授权已撤销" : "设备授权已失效，请重新配对")
                    } catch {
                        errorText = message(for: error)
                        return
                    }
                } else if routerError.code == RouterError.unsupportedSchema.code, isEnrolled {
                    polling?.cancel()
                    polling = nil
                    unsupportedSchema = true
                    statusText = "Router 协议版本不受支持"
                    policy = nil
                    diagnostic = nil
                } else if routerError.retryable {
                    failures = min(failures + 1, 4)
                }
            }
            checkExpiry()
            errorText = message(for: error)
        }
    }

    private func message(for error: Error) -> String {
        (error as? RouterError)?.errorDescription ??
            (error as? RouterIntegrationError)?.errorDescription ??
            "操作未完成，请检查 Router 状态后重试。"
    }

    private func appendEvent(_ message: String) {
        events.insert(RouterControlEvent(message: message), at: 0)
        if events.count > 40 { events.removeLast() }
    }
}

private enum RouterIntegrationError: LocalizedError {
    case keychain(OSStatus)
    case credentialExpired
    case alreadyEnrolled
    case invalidPairing
    case invalidSelection

    var errorDescription: String? {
        switch self {
        case .keychain(let status):
            if status == errSecMissingEntitlement {
                return "当前应用签名无法访问数据保护钥匙串。请使用具有相应权限的签名版本。"
            }
            return "无法访问设备钥匙串（\(status)）。请解锁设备后重试。"
        case .credentialExpired: return "设备令牌已到期，请重新配对。"
        case .alreadyEnrolled: return "切换 Router 前请先移除当前设备配对。"
        case .invalidPairing: return "请输入有效的设备名称和一次性配对码。"
        case .invalidSelection: return "请选择 Router 提供的国家或出口池。"
        }
    }
}

private enum RouterCredentialStore {
    struct Record: Codable {
        var origin: URL
        var privateKey: Data
        var authorization: RouterEnrollmentResponse?
        var policies = RouterPolicyStore()
    }

    private static let itemAttributes: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.hopworld.router",
        kSecAttrAccount as String: "device-enrollment-v1"
    ]
    private static var protectedQuery: [String: Any] {
        var query = itemAttributes
        query[kSecUseDataProtectionKeychain as String] = true
        return query
    }

    static func load() throws -> Record? {
        var (status, data) = read(protectedQuery)
        #if os(macOS)
        if status == errSecItemNotFound || status == errSecMissingEntitlement {
            (status, data) = read(itemAttributes)
        }
        #endif
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data else {
            throw RouterIntegrationError.keychain(status)
        }
        let record = try RouterAPIClient.decoder().decode(Record.self, from: data)
        guard try RouterAPIClient.origin(from: record.origin.absoluteString) == record.origin,
              record.privateKey.count == 32 else { throw RouterError.invalidResponse }
        return record
    }

    static func save(_ record: Record) throws {
        let data = try RouterAPIClient.encoder().encode(record)
        let protectedStatus = read(protectedQuery).0
        #if os(macOS)
        if protectedStatus == errSecItemNotFound || protectedStatus == errSecMissingEntitlement {
            let loginStatus = read(itemAttributes).0
            if loginStatus == errSecSuccess || (loginStatus == errSecItemNotFound && protectedStatus == errSecMissingEntitlement) {
                try check(upsert(data, in: itemAttributes))
                return
            }
            guard loginStatus == errSecItemNotFound else { throw RouterIntegrationError.keychain(loginStatus) }
        }
        #endif
        guard protectedStatus == errSecSuccess || protectedStatus == errSecItemNotFound else {
            throw RouterIntegrationError.keychain(protectedStatus)
        }
        let status = upsert(data, in: protectedQuery)
        #if os(macOS)
        // Ad-hoc signatures may be permitted to look up items but lack the entitlement to create them.
        if status == errSecMissingEntitlement {
            try check(upsert(data, in: itemAttributes))
            return
        }
        #endif
        try check(status)
    }

    static func delete() throws {
        let protectedStatus = SecItemDelete(protectedQuery as CFDictionary)
        #if os(macOS)
        let loginStatus = SecItemDelete(itemAttributes as CFDictionary)
        if loginStatus != errSecItemNotFound { try check(loginStatus) }
        if protectedStatus == errSecMissingEntitlement { return }
        #endif
        if protectedStatus != errSecItemNotFound { try check(protectedStatus) }
    }

    private static func read(_ query: [String: Any]) -> (OSStatus, Data?) {
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        #if os(macOS)
        if lookup[kSecUseDataProtectionKeychain as String] == nil {
            let context = LAContext()
            context.interactionNotAllowed = true
            lookup[kSecUseAuthenticationContext as String] = context
        }
        #endif
        var item: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &item)
        return (status, item as? Data)
    }

    private static func upsert(_ data: Data, in query: [String: Any]) -> OSStatus {
        let update = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        guard status == errSecItemNotFound else { return status }
        var item = query
        item[kSecValueData as String] = data
        if item[kSecUseDataProtectionKeychain as String] != nil {
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        }
        return SecItemAdd(item as CFDictionary, nil)
    }

    private static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            throw RouterIntegrationError.keychain(status)
        }
    }
}
