import Foundation

enum RouterError: Error, LocalizedError, Equatable, Sendable {
    case invalidOrigin
    case invalidResponse
    case unsupportedSchema
    case policyStale
    case capabilityUnsupported
    case server(code: String, retryable: Bool)
    case transport(URLError.Code)

    var code: String {
        switch self {
        case .invalidOrigin: return "INVALID_ORIGIN"
        case .invalidResponse: return "INVALID_RESPONSE"
        case .unsupportedSchema: return "UNSUPPORTED_SCHEMA"
        case .policyStale: return "POLICY_STALE"
        case .capabilityUnsupported: return "CAPABILITY_UNSUPPORTED"
        case let .server(code, _): return code
        case .transport: return "TRANSPORT_ERROR"
        }
    }

    var retryable: Bool {
        switch self {
        case let .server(_, retryable):
            return retryable && !["UNAUTHORIZED", "DEVICE_REVOKED", "PAIRING_EXPIRED",
                                  "CAPABILITY_UNSUPPORTED", "UPSTREAM_UNSUPPORTED"].contains(code)
        case .transport(.notConnectedToInternet), .transport(.networkConnectionLost),
             .transport(.timedOut), .transport(.cannotConnectToHost), .transport(.cannotFindHost),
             .transport(.dnsLookupFailed):
            return true
        default:
            return false
        }
    }

    var isCertificateFailure: Bool {
        switch self {
        case .transport(.serverCertificateUntrusted), .transport(.serverCertificateHasBadDate),
             .transport(.serverCertificateHasUnknownRoot), .transport(.serverCertificateNotYetValid),
             .transport(.secureConnectionFailed):
            return true
        default:
            return false
        }
    }

    var errorDescription: String? {
        if isCertificateFailure {
            return "无法验证 Router 的 HTTPS 连接，请检查证书及服务器地址。"
        }
        if case .transport = self {
            return "无法连接 Router，请检查网络及服务器地址。"
        }

        switch code {
        case "INVALID_ORIGIN": return "请输入 HTTPS 服务端地址，可包含端口。"
        case "INVALID_RESPONSE": return "Router 返回的响应不符合 HW-NET-1。"
        case "UNSUPPORTED_SCHEMA": return "Router 的协议版本与此客户端不兼容。"
        case "UNAUTHORIZED": return "设备授权无效或已过期，请重新配对。"
        case "DEVICE_REVOKED": return "设备授权已被 Router 撤销。"
        case "PAIRING_EXPIRED": return "配对码已过期，请从 Router 获取新配对码。"
        case "CAPABILITY_UNSUPPORTED": return "当前客户端不支持策略要求的能力。"
        case "IP_POOL_EXHAUSTED": return "Router 的虚拟地址池暂无可用地址。"
        case "IP_CONFLICT": return "Router 检测到虚拟地址或网络冲突。"
        case "POLICY_STALE": return "策略已过期或版本落后，请刷新。"
        case "EGRESS_UNAVAILABLE": return "所选地区当前没有可用出口。"
        case "UPSTREAM_UNSUPPORTED": return "Router 当前出口不支持所需的网络能力。"
        case "DNS_GUARD_FAILED": return "Router 报告 DNS 保护失败。"
        case "CONFIG_APPLY_FAILED": return "Router 无法应用网络配置。"
        default: return "Router 当前无法完成请求。"
        }
    }

    fileprivate static let knownServerCodes: Set<String> = [
        "UNAUTHORIZED", "DEVICE_REVOKED", "PAIRING_EXPIRED", "CAPABILITY_UNSUPPORTED",
        "IP_POOL_EXHAUSTED", "IP_CONFLICT", "POLICY_STALE", "EGRESS_UNAVAILABLE",
        "UPSTREAM_UNSUPPORTED", "DNS_GUARD_FAILED", "CONFIG_APPLY_FAILED"
    ]
}

final class RouterAPIClient: Sendable {
    let origin: URL
    private let session: URLSession

    init(origin: URL, configuration: URLSessionConfiguration = .ephemeral) {
        self.origin = origin
        let configuration = configuration.copy() as! URLSessionConfiguration
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.httpAdditionalHeaders = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 20
        configuration.waitsForConnectivity = false
        session = URLSession(configuration: configuration, delegate: RejectRedirects(), delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
    }

    static func origin(from text: String) throws -> URL {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var parts = URLComponents(string: input), parts.scheme?.lowercased() == "https",
              let host = parts.host, !host.isEmpty, !host.contains("%"),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.percentEncodedPath.isEmpty || parts.percentEncodedPath == "/",
              parts.port.map({ (1...65535).contains($0) }) != false else {
            throw RouterError.invalidOrigin
        }
        parts.scheme = "https"
        parts.host = host.lowercased()
        parts.path = ""
        if parts.port == 443 { parts.port = nil }
        guard let url = parts.url else { throw RouterError.invalidOrigin }
        return url
    }

    func probe() async throws {
        let (data, response) = try await request("GET", "/devices/me")
        // The device API defines an unauthenticated error but no public metadata route.
        let error = try? decode(ErrorEnvelope.self, from: data)
        if response.statusCode == 401, error?.error.code == "UNAUTHORIZED" {
            try Self.checkSchema(response)
            return
        }
        if response.statusCode != 401 { try checkStatus(data, response) }
        throw RouterError.invalidResponse
    }

    func enroll(pairingCode: String, name: String, publicKey: String,
                capabilities: RouterCapabilities) async throws -> RouterEnrollmentResponse {
        struct Body: Encodable {
            let pairing_code: String
            let name: String
            let public_key: String
            let capabilities: RouterCapabilities
        }
        let body = Body(pairing_code: pairingCode, name: name, public_key: publicKey, capabilities: capabilities)
        let result: RouterEnrollmentResponse = try await json("POST", "/devices/enroll", body: Self.encoder().encode(body))
        guard RouterWireValue.isID(result.deviceID), Self.isBearerToken(result.accessToken),
              result.expiresAt > Date(), !result.allowedModes.isEmpty,
              Set(result.allowedModes).count == result.allowedModes.count else {
            throw RouterError.invalidResponse
        }
        return result
    }

    func device(token: String) async throws -> RouterDevice {
        let result: RouterDevice = try await json("GET", "/devices/me", token: token)
        guard RouterWireValue.isID(result.deviceID) else { throw RouterError.invalidResponse }
        if let schema = result.schemaVersion, schema != RouterPolicy.supportedSchema {
            throw RouterError.unsupportedSchema
        }
        return result
    }

    func regions(token: String) async throws -> [RouterRegion] {
        struct Envelope: Decodable { let regions: [RouterRegion] }
        let result: Envelope = try await json("GET", "/regions", token: token)
        guard result.regions.allSatisfy({ RouterWireValue.isCountryCode($0.countryCode)
            && $0.availableEgressCount.map { $0 >= 0 } != false }),
              Set(result.regions.map(\.countryCode)).count == result.regions.count else {
            throw RouterError.invalidResponse
        }
        return result.regions
    }

    func egressPools(token: String) async throws -> [RouterEgressPool] {
        struct Envelope: Decodable { let egress_pools: [RouterEgressPool] }
        let result: Envelope = try await json("GET", "/egress-pools", token: token)
        guard result.egress_pools.allSatisfy({ RouterWireValue.isID($0.id) && RouterWireValue.isCountryCode($0.countryCode) }),
              Set(result.egress_pools.map(\.id)).count == result.egress_pools.count else {
            throw RouterError.invalidResponse
        }
        return result.egress_pools
    }

    func policy(token: String, etag: String?) async throws -> RouterPolicyResponse {
        let (data, response) = try await request("GET", "/policies/active", token: token, etag: etag)
        if response.statusCode == 304 {
            let responseETag = response.value(forHTTPHeaderField: "ETag")
            guard let etag, responseETag == nil || responseETag == etag else {
                throw RouterError.invalidResponse
            }
            return .notModified
        }
        return try policyResponse(data, response)
    }

    func select(token: String, selection: RouterSelection) async throws -> RouterPolicyResponse {
        guard selection.hasValidFields else { throw RouterError.invalidResponse }
        let (data, response) = try await request("PUT", "/devices/me/selection", token: token,
                                                 body: Self.encoder().encode(selection))
        return try policyResponse(data, response)
    }

    func heartbeat(token: String, capabilities: RouterCapabilities, revision: Int?, errorCode: String?) async throws {
        struct Body: Encodable {
            let capabilities: RouterCapabilities
            let policy_revision: Int?
            let error_code: String?
        }
        let body = Body(capabilities: capabilities, policy_revision: revision, error_code: errorCode)
        let (data, response) = try await request("POST", "/devices/me/heartbeat", token: token, body: Self.encoder().encode(body))
        try checkStatus(data, response)
    }

    func revoke(token: String, deviceID: String) async throws {
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard RouterWireValue.isID(deviceID), deviceID != ".", deviceID != "..",
              !deviceID.contains("/"), !deviceID.contains("\\"),
              let component = deviceID.addingPercentEncoding(withAllowedCharacters: unreserved) else {
            throw RouterError.invalidResponse
        }
        let (data, response) = try await request("DELETE", "/devices/\(component)", token: token)
        try checkStatus(data, response)
    }

    func diagnoseEgress(token: String) async throws -> RouterEgressDiagnostic {
        let result: RouterEgressDiagnostic = try await json("POST", "/diagnostics/egress", token: token, body: Data("{}".utf8))
        guard result.requestID.map(RouterWireValue.isID) != false,
              RouterWireValue.isCountryCode(result.desiredCountry), RouterWireValue.isCountryCode(result.verifiedExitCountry),
              result.verifiedExitIPv4.map({ RouterWireValue.isIP($0, family: AF_INET) }) != false,
              result.verifiedExitIPv6.map({ RouterWireValue.isIP($0, family: AF_INET6) }) != false,
              result.verifiedAt != nil || (result.verifiedExitCountry == nil && result.verifiedExitIPv4 == nil && result.verifiedExitIPv6 == nil) else {
            throw RouterError.invalidResponse
        }
        return result
    }

    private func json<Response: Decodable>(_ method: String, _ path: String,
                                           token: String? = nil, body: Data? = nil) async throws -> Response {
        let (data, response) = try await request(method, path, token: token, body: body)
        try checkStatus(data, response)
        return try decode(Response.self, from: data)
    }

    private func policyResponse(_ data: Data, _ response: HTTPURLResponse) throws -> RouterPolicyResponse {
        try checkStatus(data, response)
        let etag = response.value(forHTTPHeaderField: "ETag")
        if let etag, !Self.isEntityTag(etag) { throw RouterError.invalidResponse }
        return .updated(try decode(RouterPolicy.self, from: data), etag: etag)
    }

    private func checkStatus(_ data: Data, _ response: HTTPURLResponse) throws {
        let status = response.statusCode
        guard !(200...299).contains(status) else { return }
        if let envelope = try? decode(ErrorEnvelope.self, from: data),
           RouterError.knownServerCodes.contains(envelope.error.code) {
            throw RouterError.server(code: envelope.error.code, retryable: envelope.error.retryable)
        }
        if status == 401 {
            throw RouterError.server(code: "UNAUTHORIZED", retryable: false)
        }
        if status == 403 { throw RouterError.capabilityUnsupported }
        if status == 408 || status == 429 || (500...599).contains(status) {
            throw RouterError.server(code: "HTTP_ERROR", retryable: true)
        }
        throw RouterError.invalidResponse
    }

    private func decode<Response: Decodable>(_ type: Response.Type, from data: Data) throws -> Response {
        guard String(data: data, encoding: .utf8) != nil else { throw RouterError.invalidResponse }
        do {
            return try Self.decoder().decode(type, from: data)
        } catch let error as RouterError {
            throw error
        } catch {
            throw RouterError.invalidResponse
        }
    }

    private func request(_ method: String, _ path: String, token: String? = nil,
                         etag: String? = nil, body: Data? = nil) async throws -> (Data, HTTPURLResponse) {
        let checkedOrigin = try Self.origin(from: origin.absoluteString)
        var parts = URLComponents(url: checkedOrigin, resolvingAgainstBaseURL: false)
        parts?.percentEncodedPath = "/api/v1/net" + path
        guard let url = parts?.url else { throw RouterError.invalidOrigin }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        if let token {
            guard Self.isBearerToken(token) else { throw RouterError.invalidResponse }
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        }
        if let etag {
            guard Self.isEntityTag(etag) else { throw RouterError.invalidResponse }
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }
        if let body {
            request.httpBody = body
            request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await data(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              httpResponse.url == url, data.count <= 1024 * 1024 else {
            throw RouterError.invalidResponse
        }
        if (200...299).contains(httpResponse.statusCode) || httpResponse.statusCode == 304 {
            try Self.checkSchema(httpResponse)
        }
        return (data, httpResponse)
    }

    private static func checkSchema(_ response: HTTPURLResponse) throws {
        if let version = response.value(forHTTPHeaderField: "X-HW-NET-Schema-Version"),
           version != RouterPolicy.supportedSchema {
            throw RouterError.unsupportedSchema
        }
    }

    private func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let requestTask = RequestTask()
        let result: (Data, URLResponse) = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request) { data, response, error in
                    if let error = error as? URLError {
                        if error.code == .cancelled {
                            continuation.resume(throwing: CancellationError())
                        } else {
                            continuation.resume(throwing: RouterError.transport(error.code))
                        }
                    } else if let data, let response, error == nil {
                        continuation.resume(returning: (data, response))
                    } else {
                        continuation.resume(throwing: RouterError.invalidResponse)
                    }
                }
                requestTask.start(task)
            }
        } onCancel: {
            requestTask.cancel()
        }
        try Task.checkCancellation()
        return result
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer().decode(String.self)
            let format = #"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?(Z|\+00:00)"#
            guard let range = value.range(of: format, options: .regularExpression),
                  range == value.startIndex..<value.endIndex else { throw RouterError.invalidResponse }
            let wholeSeconds = String(value.prefix(19)) + "Z"
            let formatter = dateFormatter()
            guard let date = formatter.date(from: wholeSeconds),
                  formatter.string(from: date) == wholeSeconds else { throw RouterError.invalidResponse }
            if value.dropFirst(19).first == "." {
                let digits = value.dropFirst(20).prefix(while: { $0.isASCII && $0.isNumber })
                guard let fraction = Double("0." + digits), fraction < 1 else { throw RouterError.invalidResponse }
                return date.addingTimeInterval(fraction)
            }
            return date
        }
        return decoder
    }

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            let formatter = dateFormatter()
            var seconds = floor(date.timeIntervalSinceReferenceDate)
            var nanos = Int(((date.timeIntervalSinceReferenceDate - seconds) * 1_000_000_000).rounded())
            if nanos == 1_000_000_000 {
                seconds += 1
                nanos = 0
            }
            let text = formatter.string(from: Date(timeIntervalSinceReferenceDate: seconds))
            var container = encoder.singleValueContainer()
            try container.encode(nanos == 0 ? text : String(text.dropLast()) + String(format: ".%09dZ", nanos))
        }
        return encoder
    }

    private static func dateFormatter() -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }

    private static func isEntityTag(_ value: String) -> Bool {
        let tag = value.hasPrefix("W/") ? value.dropFirst(2) : value[...]
        return tag.utf8.count >= 2 && tag.utf8.count <= 1024 && tag.first == "\"" && tag.last == "\""
            && tag.dropFirst().dropLast().utf8.allSatisfy { $0 == 0x21 || (0x23...0x7e).contains($0) }
    }

    private static func isBearerToken(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 4096 && value.utf8.allSatisfy { (0x21...0x7e).contains($0) }
    }

    private struct ErrorEnvelope: Decodable {
        struct Details: Decodable {
            let code: String
            let retryable: Bool
        }
        let error: Details
    }

    private final class RejectRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private final class RequestTask: @unchecked Sendable {
        private let lock = NSLock()
        private var task: URLSessionDataTask?
        private var cancelled = false

        func start(_ task: URLSessionDataTask) {
            lock.lock()
            self.task = task
            let cancelled = self.cancelled
            lock.unlock()
            if cancelled { task.cancel() } else { task.resume() }
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let task = self.task
            lock.unlock()
            task?.cancel()
        }
    }
}
