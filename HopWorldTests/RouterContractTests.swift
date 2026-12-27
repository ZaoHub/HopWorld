import Foundation
import XCTest

final class RouterContractTests: XCTestCase {
    func testPolicyMatchesPublishedExampleAndRoundTripsDates() throws {
        let data = Data(Self.policyJSON.utf8)
        let policy = try RouterAPIClient.decoder().decode(RouterPolicy.self, from: data)
        XCTAssertEqual(policy.schemaVersion, "HW-NET-1")
        XCTAssertEqual(policy.revision, 12)
        XCTAssertEqual(policy.routeMode, .routerGateway)
        XCTAssertEqual(policy.assignment.kind, .l3Tunnel)
        XCTAssertEqual(policy.assignment.ipv4, "10.253.1.10/32")
        XCTAssertEqual(policy.assignment.gatewayIPv4, "10.253.1.1")
        XCTAssertNil(policy.assignment.ipv6)
        XCTAssertEqual(policy.selection.countryCode, "JP")
        XCTAssertTrue(policy.dns.blockOutsideTunnel)
        XCTAssertFalse(policy.security.allowDirectFallback)

        let fractional = Self.policyJSON.replacingOccurrences(of: "00:00:00Z", with: "00:00:00.123456789Z")
        let precise = try RouterAPIClient.decoder().decode(RouterPolicy.self, from: Data(fractional.utf8))
        let encoded = try RouterAPIClient.encoder().encode(precise)
        XCTAssertEqual(try RouterAPIClient.decoder().decode(RouterPolicy.self, from: encoded), precise)
    }

    func testRejectsUnknownSchemaMandatoryFieldsAndInvalidValues() throws {
        let decoder = RouterAPIClient.decoder()
        let cases: [(String, String, RouterError)] = [
            ("HW-NET-1", "HW-NET-2", .unsupportedSchema),
            ("\"kill_switch\": true", "\"kill_switch\": true, \"future_guard\": true", .capabilityUnsupported),
            ("\"tunnel_only\"", "\"future_dns_mode\"", .capabilityUnsupported),
            ("2026-11-23", "2026-02-31", .invalidResponse),
            ("2026-11-23T00:00:00Z", "2026-11-23T00:00:00+03:00", .invalidResponse),
            ("10.253.1.10/32", "10.253.1.10/33", .invalidResponse),
            ("10.253.1.10/32", "fd00::10/32", .invalidResponse),
            ("\"country_code\": \"JP\"", "\"country_code\": \"99\"", .invalidResponse),
            ("\"kind\": \"l3_tunnel\"", "\"kind\": \"logical_identity\"", .invalidResponse)
        ]
        for (original, replacement, expected) in cases {
            let data = Data(Self.policyJSON.replacingOccurrences(of: original, with: replacement).utf8)
            XCTAssertThrowsError(try decoder.decode(RouterPolicy.self, from: data)) { error in
                XCTAssertEqual(error as? RouterError, expected, "Substitution: \(replacement)")
            }
        }
    }

    func testOriginOnlyAcceptsCanonicalHTTPSOrigin() throws {
        let origin = try RouterAPIClient.origin(from: " HTTPS://Router.Example:443/ ")
        XCTAssertEqual(origin.absoluteString, "https://router.example")
        let ipv6 = try RouterAPIClient.origin(from: "https://[2001:db8::1]:8443")
        XCTAssertEqual(ipv6.absoluteString, "https://[2001:db8::1]:8443")
        for input in ["http://router.example", "https://user:pass@router.example",
                      "https://router.example/api", "https://router.example/?token=secret",
                      "https://router.example/#", "https://router.example:0"] {
            XCTAssertThrowsError(try RouterAPIClient.origin(from: input)) { error in
                XCTAssertEqual(error as? RouterError, .invalidOrigin)
            }
        }
    }

    func testPolicyCarriesDeviceAuthAndOnlyHonorsConditional304() async throws {
        let client = try client { request in
            XCTAssertEqual(request.url?.path, "/api/v1/net/policies/active")
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-token")
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
            XCTAssertEqual(request.value(forHTTPHeaderField: "If-None-Match"), #""revision-12""#)
            return (304, ["ETag": #""revision-12""#], Data())
        }

        let response = try await client.policy(token: "test-token", etag: #""revision-12""#)
        XCTAssertEqual(response, .notModified)
        let mismatchedClient = try self.client { _ in (304, ["ETag": #""revision-12""#], Data()) }
        for invalidETag in [nil, #""revision-13""#] {
            do {
                _ = try await mismatchedClient.policy(token: "test-token", etag: invalidETag)
                XCTFail("304 must correspond to the request ETag")
            } catch {
                XCTAssertEqual(error as? RouterError, .invalidResponse)
            }
        }
    }

    func testProbeDoesNotSendAdministratorCredentials() async throws {
        let client = try client { request in
            XCTAssertEqual(request.url?.path, "/api/v1/net/devices/me")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            return (401, [:], Data(#"{"error":{"code":"UNAUTHORIZED","retryable":false}}"#.utf8))
        }
        try await client.probe()
    }

    func testRevocationIsPermanentEvenIfServerRequestsRetryAndDoesNotExposeMessage() async throws {
        let client = try client { _ in
            let json = #"{"error":{"code":"DEVICE_REVOKED","retryable":true,"message":"private-token","request_id":"a"}}"#
            return (403, ["X-HW-NET-Schema-Version": "HW-NET-2"], Data(json.utf8))
        }
        do {
            _ = try await client.device(token: "test-token")
            XCTFail("Revocation must fail")
        } catch {
            let routerError = try XCTUnwrap(error as? RouterError)
            XCTAssertEqual(routerError.code, "DEVICE_REVOKED")
            XCTAssertFalse(routerError.retryable)
            XCTAssertFalse(routerError.localizedDescription.contains("private-token"))
        }
    }

    func testUnstructuredForbiddenIsNotAnIdentityRevocation() async throws {
        let client = try client { _ in (403, [:], Data()) }
        do {
            _ = try await client.diagnoseEgress(token: "test-token")
            XCTFail("Forbidden diagnostics must fail")
        } catch {
            XCTAssertEqual(error as? RouterError, .capabilityUnsupported)
        }
    }

    private func client(_ handler: @escaping RouterContractURLProtocol.Handler) throws -> RouterAPIClient {
        RouterContractURLProtocol.install(handler)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RouterContractURLProtocol.self]
        configuration.httpAdditionalHeaders = ["Cookie": "admin=secret", "Authorization": "Bearer admin"]
        return RouterAPIClient(origin: try RouterAPIClient.origin(from: "https://router.example"),
                               configuration: configuration)
    }

    private static let policyJSON = """
    {
      "schema_version": "HW-NET-1",
      "policy_id": "p-001",
      "revision": 12,
      "issued_at": "2026-11-23T00:00:00Z",
      "expires_at": "2026-11-24T00:00:00Z",
      "device_id": "dev-001",
      "route_mode": "router_gateway",
      "assignment": {
        "kind": "l3_tunnel",
        "network_id": "net-home",
        "ipv4": "10.253.1.10/32",
        "ipv6": null,
        "gateway_ipv4": "10.253.1.1"
      },
      "selection": {
        "country_code": "JP",
        "egress_pool_id": "pool-jp",
        "node_id": null
      },
      "fallback": "same_region",
      "dns": {
        "mode": "tunnel_only",
        "resolvers": ["10.253.1.1"],
        "block_outside_tunnel": true
      },
      "security": {
        "kill_switch": true,
        "block_ipv6_if_unsupported": true,
        "allow_direct_fallback": false
      },
      "required_features": ["l3_tunnel", "dns_guard", "kill_switch"]
    }
    """
}

private final class RouterContractURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) -> (Int, [String: String], Data)

    private static let lock = NSLock()
    private static var handler: Handler?

    static func install(_ handler: @escaping Handler) {
        lock.lock()
        self.handler = handler
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let handler = Self.handler
        Self.lock.unlock()
        guard let handler, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let (status, headers, data) = handler(request)
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
