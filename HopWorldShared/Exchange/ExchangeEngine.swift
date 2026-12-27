import CryptoKit
import Darwin
import Foundation
import Security

/// Shared HWX client contract. macOS loads the signed service through PluginManager.
/// The iOS adapter remains part of its signed application.
enum ExchangeManifest {
    static let id = "org.hopworld.exchange"
    static let hostAPIRange = ">=1.0 <2.0"
    static let protocolVersion = 1
    static let permissions: Set<String> = [
        "exchange.network", "exchange.secure_storage", "nodes.register",
        "connections.request", "ui.register"
    ]
    static let redirectURI = "hopworld://exchange/callback"
    static let hostAPI = (major: 1, minor: 0)

    static func hostSupports(range: String, version: (major: Int, minor: Int) = hostAPI) -> Bool {
        let parts = range.split(separator: " ")
        guard parts.count == 2,
              let lower = bound(parts[0], prefix: ">="),
              let upper = bound(parts[1], prefix: "<") else { return false }
        let value = version.major * 1000 + version.minor
        return value >= lower && value < upper
    }

    private static func bound(_ token: Substring, prefix: String) -> Int? {
        guard token.hasPrefix(prefix) else { return nil }
        let numbers = token.dropFirst(prefix.count).split(separator: ".")
        guard numbers.count == 2, let major = Int(numbers[0]), let minor = Int(numbers[1]),
              major >= 0, minor >= 0, minor < 1000 else { return nil }
        return major * 1000 + minor
    }
}

enum ExchangeLifecycle: String, Codable, Equatable {
    case absent
    case installedDisabled = "installed_disabled"
    case enabled
    case disabling
    case uninstalling
    case error
    case incompatible

    var allowsRead: Bool { self == .enabled }
    var allowsOrders: Bool { self == .enabled }
    var allowsLeaseClose: Bool { self == .enabled || self == .disabling }
    var showsExchangeSource: Bool { self == .enabled }
}

enum ExchangeTransition: Equatable {
    case install
    case enable
    case beginDisable
    case finishDisable
    case beginUninstall
    case finishUninstall
    case fail
    case incompatible

    func apply(to state: ExchangeLifecycle) -> ExchangeLifecycle? {
        switch (state, self) {
        case (.absent, .install): return .installedDisabled
        case (.installedDisabled, .enable): return .enabled
        case (.enabled, .beginDisable): return .disabling
        case (.disabling, .finishDisable): return .installedDisabled
        case (.installedDisabled, .beginUninstall), (.error, .beginUninstall),
             (.incompatible, .beginUninstall): return .uninstalling
        case (.uninstalling, .finishUninstall): return .absent
        case (_, .fail): return state == .absent ? nil : .error
        case (_, .incompatible): return state == .absent ? nil : .incompatible
        default: return nil
        }
    }
}

enum MicroCR {
    static func normalize(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.allSatisfy(\.isNumber) else { return nil }
        let trimmed = text.drop { $0 == "0" }
        return trimmed.isEmpty ? "0" : String(trimmed)
    }

    /// -1, 0, 1. Nil when either value is not an integer micro-CR string.
    static func compare(_ lhs: String, _ rhs: String) -> Int? {
        guard let left = normalize(lhs), let right = normalize(rhs) else { return nil }
        if left.count != right.count { return left.count < right.count ? -1 : 1 }
        if left == right { return 0 }
        return left < right ? -1 : 1
    }

    static func add(_ lhs: String, _ rhs: String) -> String? {
        guard let left = normalize(lhs), let right = normalize(rhs) else { return nil }
        var carry = 0
        var result = ""
        var index = 0
        let a = Array(left.reversed())
        let b = Array(right.reversed())
        while index < a.count || index < b.count || carry > 0 {
            let digit = (index < a.count ? Int(String(a[index]))! : 0)
                + (index < b.count ? Int(String(b[index]))! : 0) + carry
            result.append(String(digit % 10))
            carry = digit / 10
            index += 1
        }
        return String(result.reversed())
    }

    static func subtract(_ lhs: String, _ rhs: String) -> String? {
        guard let order = compare(lhs, rhs), order >= 0, let left = normalize(lhs), let right = normalize(rhs) else {
            return nil
        }
        var borrow = 0
        var result = ""
        let a = Array(left.reversed())
        let b = Array(right.reversed())
        for index in 0..<a.count {
            var digit = Int(String(a[index]))! - borrow - (index < b.count ? Int(String(b[index]))! : 0)
            if digit < 0 { digit += 10; borrow = 1 } else { borrow = 0 }
            result.append(String(digit))
        }
        return normalize(String(result.reversed()))
    }

    /// Display-only conversion. 1 CR = 1_000_000 micro-CR. Not cash and not spendable authority.
    static func display(_ raw: String) -> String {
        guard var value = normalize(raw) else { return "—" }
        if value.count < 7 { value = String(repeating: "0", count: 7 - value.count) + value }
        let split = value.index(value.endIndex, offsetBy: -6)
        let whole = String(value[..<split])
        var fraction = String(value[split...])
        while fraction.last == "0" { fraction.removeLast() }
        let wholeText = whole.isEmpty ? "0" : whole
        return fraction.isEmpty ? "\(wholeText) CR" : "\(wholeText).\(fraction) CR"
    }
}

enum ExchangeSplit {
    /// Personal share and platform reserve must conserve the gross amount.
    /// A one-micro remainder is the documented odd-unit rule. Larger gaps stay unverified.
    static func isConserved(gross: String, personal: String, reserve: String) -> Bool {
        guard let sum = MicroCR.add(personal, reserve), MicroCR.compare(sum, gross) == 0,
              let gap = personalReserveGap(personal, reserve) else { return false }
        return gap == "0" || gap == "1"
    }

    /// Spendable balance is only the platform `available` field. Reserve is never added.
    static func spendable(available: String) -> String? {
        MicroCR.normalize(available)
    }

    private static func personalReserveGap(_ personal: String, _ reserve: String) -> String? {
        if MicroCR.compare(personal, reserve) == 0 { return "0" }
        if (MicroCR.compare(personal, reserve) ?? -1) > 0 { return MicroCR.subtract(personal, reserve) }
        return MicroCR.subtract(reserve, personal)
    }
}

enum ExchangeNode {
    static let sourceName = "Exchange"
    static let fingerprintPrefix = "exchange:"

    static func fingerprint(_ leaseID: String) -> String { fingerprintPrefix + leaseID }

    static func isLease(sourceName: String?, fingerprint: String?, subscriptionID: UUID?) -> Bool {
        subscriptionID == nil && sourceName == Self.sourceName
            && fingerprint?.hasPrefix(fingerprintPrefix) == true
    }
}

enum ExchangeEndpointGuard {
    static func accepts(host: String, addresses: [String]) -> Bool {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, trimmed.count <= 253, !trimmed.contains("@"),
              !trimmed.hasSuffix(".local"), !trimmed.hasSuffix(".internal"),
              trimmed != "localhost", !malformed(trimmed) else { return false }
        if let literal = literalAddress(trimmed) { return isPublic(literal) && addresses.allSatisfy(isPublic) }
        guard !addresses.isEmpty else { return false }
        return addresses.allSatisfy(isPublic)
    }

    private static func malformed(_ host: String) -> Bool {
        if host.contains(":") { return literalAddress(host) == nil }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        return labels.isEmpty || labels.contains { label in
            label.isEmpty || label.count > 63 || label.first == "-" || label.last == "-"
                || label.utf8.contains { !(48...57).contains($0) && !(97...122).contains($0) && $0 != 45 }
        }
    }

    static func isPublic(_ address: String) -> Bool {
        var text = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if text.hasPrefix("::ffff:") { text = String(text.dropFirst(7)) }
        var v4 = in_addr()
        if inet_pton(AF_INET, text, &v4) == 1 {
            let value = UInt32(bigEndian: v4.s_addr)
            let first = value >> 24
            if first == 0 || first == 10 || first == 127 || first >= 224 { return false }
            if first == 169 && (value >> 16) & 0xff == 254 { return false }
            if first == 172 && (16...31).contains((value >> 16) & 0xff) { return false }
            if first == 192 && (value >> 16) & 0xff == 168 { return false }
            if first == 100 && (64...127).contains((value >> 16) & 0xff) { return false }
            if (value >> 8) == 0xC00000 || (value >> 8) == 0xC00002 { return false }
            if (value >> 8) == 0xC63364 || (value >> 8) == 0xCB0071 { return false }
            return true
        }
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, text, &v6) == 1 else { return false }
        let bytes = withUnsafeBytes(of: v6.__u6_addr) { Array($0) }
        if bytes.allSatisfy({ $0 == 0 }) || bytes == [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1] {
            return false
        }
        if bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80 { return false }
        if (bytes[0] & 0xfe) == 0xfc { return false }
        if bytes[0] == 0xff { return false }
        if bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x0d && bytes[3] == 0xb8 { return false }
        return true
    }

    private static func literalAddress(_ host: String) -> String? {
        var v4 = in_addr()
        var v6 = in6_addr()
        if inet_pton(AF_INET, host, &v4) == 1 || inet_pton(AF_INET6, host, &v6) == 1 { return host }
        return nil
    }
}

struct SystemAddressResolver {
    func addresses(for host: String) -> [String] {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_flags = AI_ADDRCONFIG
        var info: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &info) == 0, let head = info else { return [] }
        defer { freeaddrinfo(head) }
        var found: [String] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = head
        while let item = cursor {
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(item.pointee.ai_addr, item.pointee.ai_addrlen, &buffer,
                           socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 {
                var text = String(cString: buffer)
                if let zone = text.firstIndex(of: "%") { text = String(text[..<zone]) }
                found.append(text)
            }
            cursor = item.pointee.ai_next
        }
        return found
    }
}

enum ExchangeRedactor {
    static func redact(_ text: String) -> String {
        var output = text
        let patterns = [
            #"(?i)(authorization:\s*bearer\s+)\S+"#,
            #"(?i)(access_token|refresh_token|id_token|code_verifier|client_secret|password|secret)("?\s*[:=]\s*"?)[^&\s",}]+"#
        ]
        for pattern in patterns {
            output = output.replacingOccurrences(of: pattern, with: "$1[redacted]", options: .regularExpression)
        }
        return output
    }
}

enum ExchangeText {
    static func lookup(_ key: String, language: String) -> String {
        guard language == "en", let translated = english[key] else { return key }
        return translated
    }

    private static let english = [
        "概览": "Overview", "资源池": "Pool", "我的资源": "My resources", "收益": "Ledger", "交换权益": "Rights",
        "贡献设备": "Contributors", "安全": "Security", "插件": "Plugin",
        "安装": "Install", "启用": "Enable", "停用": "Disable", "卸载": "Uninstall",
        "登录": "Sign in", "退出": "Sign out", "刷新": "Refresh", "确认兑换": "Confirm exchange",
        "关闭租约": "Close lease", "续期": "Renew", "撤销此设备": "Revoke this device",
        "提交举报": "Submit report", "默认不共享本机网络": "This device is not shared by default"
    ]
}

struct ExchangeOrigin {
    static func parse(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "https",
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              let host = components.host?.lowercased(), !host.isEmpty,
              components.path.isEmpty || components.path == "/" else { return nil }
        if let port = components.port, !(1...65535).contains(port) || port == 443 { return nil }
        components.host = host
        components.path = ""
        return components.url
    }
}

enum ExchangePathDecision {
    case allow
    case inactive
    case reject
}

enum ExchangePath {
    private static let commercial = [
        "billing", "payment", "payments", "withdraw", "withdrawal", "topup", "top-up",
        "payout", "checkout", "stripe", "transfer", "recharge", "cashout", "token-sale"
    ]

    static func decide(_ path: String, mode: ExchangeLifecycle) -> ExchangePathDecision {
        let lowered = path.lowercased()
        if path.contains("..") || commercial.contains(where: { lowered.contains($0) }) { return .reject }
        let kind = kind(of: path)
        switch kind {
        case .read: return mode.allowsRead ? .allow : .inactive
        case .order: return mode.allowsOrders ? .allow : .inactive
        case .close: return mode.allowsLeaseClose ? .allow : .inactive
        case .unknown: return .reject
        }
    }

    private enum Kind { case read, order, close, unknown }

    private static func kind(of path: String) -> Kind {
        switch path {
        case "/v1/account", "/v1/account/ledger", "/v1/account/entitlements", "/v1/catalog", "/v1/events":
            return .read
        case "/v1/quotes", "/v1/orders", "/v1/devices/register", "/v1/abuse/reports":
            return .order
        default:
            if let id = token(after: "/v1/orders/", in: path) { return id == nil ? .unknown : .read }
            if let id = token(after: "/v1/leases/", in: path, suffix: "/close") { return id == nil ? .unknown : .close }
            if let id = token(after: "/v1/leases/", in: path, suffix: "/renew") { return id == nil ? .unknown : .order }
            if let id = token(after: "/v1/leases/", in: path) { return id == nil ? .unknown : .read }
            if let id = token(after: "/v1/devices/", in: path, suffix: "/revoke") { return id == nil ? .unknown : .order }
            return .unknown
        }
    }

    /// Returns nil when the prefix does not match, and nil-via-optional empty when the id is unsafe.
    private static func token(after prefix: String, in path: String, suffix: String = "") -> String?? {
        guard path.hasPrefix(prefix) else { return nil }
        var rest = String(path.dropFirst(prefix.count))
        if !suffix.isEmpty {
            guard rest.hasSuffix(suffix) else { return nil }
            rest = String(rest.dropLast(suffix.count))
        }
        let safe = !rest.isEmpty && !rest.contains("/") && rest.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
        return .some(safe ? rest : nil)
    }
}

struct ExchangeQuote: Equatable {
    var id: String
    var resourceID: String
    var priceVersion: String
    var expiresAt: Date
    var maxDebit: String
    var refundRule: String
    var termSeconds: Int
    var quotaBytes: String
}

enum ExchangeRedeemBlock: String, Equatable {
    case pluginOff = "插件未启用"
    case notConfirmed = "尚未确认"
    case quoteExpired = "报价已过期"
    case staleBalance = "余额快照已过期，请先刷新"
    case insufficientBalance = "余额不足。可以贡献资源、等待结算，或减少期限与额度。不能充值。"
    case noStock = "库存不足"
    case unverifiedSplit = "分账待验证"
}

enum ExchangeRedeem {
    static let balanceTTL: TimeInterval = 120

    static func block(quote: ExchangeQuote, confirmed: Bool, now: Date, lifecycle: ExchangeLifecycle,
                      available: String?, fetchedAt: Date?, stock: Int) -> ExchangeRedeemBlock? {
        if !lifecycle.allowsOrders { return .pluginOff }
        if !confirmed { return .notConfirmed }
        if quote.expiresAt <= now { return .quoteExpired }
        if stock <= 0 { return .noStock }
        guard let available, let fetchedAt, now.timeIntervalSince(fetchedAt) <= balanceTTL,
              let comparison = MicroCR.compare(available, quote.maxDebit) else { return .staleBalance }
        if comparison < 0 { return .insufficientBalance }
        return nil
    }
}

struct ExchangeOrderKey {
    private var keys: [String: String] = [:]

    mutating func key(forQuote id: String) -> String {
        if let existing = keys[id] { return existing }
        let created = UUID().uuidString
        keys[id] = created
        return created
    }
}

struct ExchangeEvent: Equatable {
    var id: String
    var type: String
    var version: Int
    var revision: Int?
    var subject: String?
}

struct ExchangeEventLog {
    private var seen: [String] = []
    private var revision: [String: Int] = [:]
    private(set) var needsFullSync = false

    mutating func accept(_ event: ExchangeEvent) -> Bool {
        guard !seen.contains(event.id) else { return false }
        seen.append(event.id)
        if seen.count > 200 { seen.removeFirst(seen.count - 200) }
        if let subject = event.subject, let revision = event.revision {
            let previous = self.revision[subject] ?? 0
            if revision > previous + 1 { needsFullSync = true }
            if revision > previous { self.revision[subject] = revision }
        }
        if event.version != ExchangeManifest.protocolVersion { needsFullSync = true }
        return true
    }

    mutating func clearFullSync() { needsFullSync = false }
}

enum PKCE {
    static func verifier() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64URLEncoded()
    }

    static func challenge(_ verifier: String) -> String {
        Data(SHA256.hash(data: Data(verifier.utf8))).base64URLEncoded()
    }
}

enum ExchangeDeviceProof {
    static func generate(name: String, platform: String) throws -> (privateKey: String, publicKey: String, proof: String) {
        let key = P256.Signing.PrivateKey()
        let publicKey = key.publicKey.x963Representation.base64EncodedString()
        let proof = try sign(key: key, publicKey: publicKey, name: name, platform: platform)
        return (key.rawRepresentation.base64EncodedString(), publicKey, proof)
    }

    static func verify(publicKey: String, proof: String, name: String, platform: String) -> Bool {
        guard let keyData = Data(base64Encoded: publicKey),
              let signatureData = Data(base64Encoded: proof),
              let key = try? P256.Signing.PublicKey(x963Representation: keyData),
              let signature = try? P256.Signing.ECDSASignature(rawRepresentation: signatureData) else { return false }
        return key.isValidSignature(signature, for: message(publicKey: publicKey, name: name, platform: platform))
    }

    private static func sign(key: P256.Signing.PrivateKey, publicKey: String, name: String, platform: String) throws -> String {
        try key.signature(for: message(publicKey: publicKey, name: name, platform: platform)).rawRepresentation.base64EncodedString()
    }

    private static func message(publicKey: String, name: String, platform: String) -> Data {
        Data("register\n\(publicKey)\n\(name)\n\(platform)".utf8)
    }
}

extension Data {
    func base64URLEncoded() -> String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

struct ExchangeCallback {
    var code: String
    var state: String

    static func parse(_ raw: String, expectedState: String) -> ExchangeCallback? {
        guard let components = URLComponents(string: raw),
              components.scheme == "hopworld", components.host == "exchange", components.path == "/callback",
              components.fragment == nil || components.fragment?.isEmpty == true else { return nil }
        let items = components.queryItems ?? []
        if items.contains(where: { $0.name == "error" }) { return nil }
        guard let code = items.first(where: { $0.name == "code" })?.value, !code.isEmpty,
              let state = items.first(where: { $0.name == "state" })?.value, state == expectedState else { return nil }
        return ExchangeCallback(code: code, state: state)
    }
}

enum ExchangeCallError: Error, Equatable {
    case pluginInactive
    case insecureURL
    case pathRejected
    case certificateRejected
    case timedOut
    case remoteCodeRejected
    case http(code: String, message: String)
    case invalidResponse
}

protocol ExchangeTransport: AnyObject {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

final class ExchangeURLSessionTransport: ExchangeTransport {
    private let session: URLSession
    private let redirector = RedirectRejector()

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        session = URLSession(configuration: configuration, delegate: redirector, delegateQueue: nil)
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await withCheckedThrowingContinuation { continuation in
            let task = session.dataTask(with: request) { data, response, error in
                if let error = error as? URLError {
                    if error.code == .cancelled {
                        continuation.resume(throwing: CancellationError())
                    } else if error.code == .timedOut {
                        continuation.resume(throwing: ExchangeCallError.timedOut)
                    } else if [.serverCertificateUntrusted, .serverCertificateHasBadDate,
                               .serverCertificateNotYetValid, .clientCertificateRejected,
                               .secureConnectionFailed].contains(error.code) {
                        continuation.resume(throwing: ExchangeCallError.certificateRejected)
                    } else {
                        continuation.resume(throwing: ExchangeCallError.invalidResponse)
                    }
                } else if let data, let http = response as? HTTPURLResponse {
                    continuation.resume(returning: (data, http))
                } else {
                    continuation.resume(throwing: ExchangeCallError.invalidResponse)
                }
            }
            task.resume()
        }
    }

    private final class RedirectRejector: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}

@MainActor
final class ExchangeAPIClient {
    var sessionValid: () -> Bool = { true }
    let transport: ExchangeTransport
    var origin: URL
    var token: String?
    var lifecycle: ExchangeLifecycle

    init(transport: ExchangeTransport, origin: URL, lifecycle: ExchangeLifecycle) {
        self.transport = transport
        self.origin = origin
        self.lifecycle = lifecycle
    }

    func get(_ path: String, query: [URLQueryItem] = []) async throws -> Data {
        try await send(path: path, method: "GET", body: nil, query: query, idempotencyKey: nil)
    }

    func post(_ path: String, json: [String: Any], idempotencyKey: String?) async throws -> Data {
        let body = try JSONSerialization.data(withJSONObject: json)
        return try await send(path: path, method: "POST", body: body, query: [], idempotencyKey: idempotencyKey)
    }

    private func send(path: String, method: String, body: Data?, query: [URLQueryItem], idempotencyKey: String?) async throws -> Data {
        switch ExchangePath.decide(path, mode: lifecycle) {
        case .allow: break
        case .inactive: throw ExchangeCallError.pluginInactive
        case .reject: throw ExchangeCallError.pathRejected
        }
        guard var components = URLComponents(url: origin, resolvingAgainstBaseURL: false) else {
            throw ExchangeCallError.insecureURL
        }
        components.path = path
        components.queryItems = query.isEmpty ? nil : query
        guard let url = components.url else { throw ExchangeCallError.insecureURL }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.timeoutInterval = 20
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        if let token, !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let idempotencyKey { request.setValue(idempotencyKey, forHTTPHeaderField: "Idempotency-Key") }
        guard sessionValid() else { throw ExchangeCallError.pluginInactive }
        let (data, response) = try await transport.send(request)
        guard sessionValid() else { throw ExchangeCallError.pluginInactive }
        guard (200...299).contains(response.statusCode) else {
            throw ExchangeCallError.http(code: errorCode(data) ?? "HTTP_\(response.statusCode)",
                                         message: errorMessage(data) ?? "平台拒绝了这次请求")
        }
        if response.statusCode >= 300 { throw ExchangeCallError.invalidResponse }
        return data
    }

    private func errorCode(_ data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let code = json["code"] as? String { return code }
        if let error = json["error"] as? [String: Any], let code = error["code"] as? String { return code }
        return nil
    }

    private func errorMessage(_ data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let message = json["message"] as? String { return message }
        if let error = json["error"] as? [String: Any] { return error["message"] as? String }
        return nil
    }
}

enum ExchangeJSON {
    static func object(_ data: Data) -> [String: Any]? {
        guard var json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let wrapped = json["data"] as? [String: Any] { json = wrapped }
        return json
    }

    static func rows(_ data: Data, key: String) -> [[String: Any]] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        if let wrapped = json["data"] as? [String: Any], let rows = wrapped[key] as? [[String: Any]] { return rows }
        if let rows = json[key] as? [[String: Any]] { return rows }
        if let wrapped = json["data"] as? [[String: Any]] { return wrapped }
        return []
    }

    static func bool(_ json: [String: Any], _ key: String) -> Bool {
        if let value = json[key] as? Bool { return value }
        guard let number = json[key] as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
        return number.boolValue
    }

    static func int(_ json: [String: Any], _ key: String) -> Int? {
        if let value = json[key] as? Int { return value }
        guard let number = json[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.intValue
    }

    static func money(_ json: [String: Any], _ key: String) -> String? {
        guard let raw = json[key] as? String else { return nil }
        return MicroCR.normalize(raw)
    }

    static func time(_ raw: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        if let date = formatter.date(from: raw) { return date }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = formatter.date(from: raw), raw.hasSuffix("Z") || raw.hasSuffix("+00:00") else { return nil }
        return date
    }
}
