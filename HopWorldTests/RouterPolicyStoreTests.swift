import Foundation
import XCTest

final class RouterPolicyStoreTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_795_392_060)

    func testCacheReusesValidatedPolicyAndPreservesPreviousRevision() throws {
        var store = RouterPolicyStore()
        let initial = try makePolicy(revision: 12)
        try store.receive(.updated(initial, etag: "\"12\""), deviceID: "dev-001", allowedModes: [.routerGateway], now: now)
        let cache = try RouterAPIClient.encoder().encode(store)
        store = try RouterAPIClient.decoder().decode(RouterPolicyStore.self, from: cache)
        XCTAssertEqual(store.etag, "\"12\"")
        let unchanged = try store.receive(.notModified, deviceID: "dev-001", allowedModes: [.routerGateway], now: now)
        XCTAssertEqual(unchanged, initial)

        let next = try makePolicy(revision: 13)
        try store.receive(.updated(next, etag: "\"13\""), deviceID: "dev-001", allowedModes: [.routerGateway], now: now)
        XCTAssertEqual(store.latest, next)
        XCTAssertEqual(store.previous, initial)
    }

    func testRejectsRollbackChangedRevisionAndUnconfirmedSelection() throws {
        var store = RouterPolicyStore()
        let initial = try makePolicy(revision: 12)
        try store.receive(.updated(initial, etag: "\"12\""), deviceID: "dev-001", allowedModes: [.routerGateway], now: now)
        for policy in [try makePolicy(revision: 11), try makePolicy(revision: 12, country: "US")] {
            XCTAssertThrowsError(try store.receive(.updated(policy, etag: nil), deviceID: "dev-001",
                                                   allowedModes: [.routerGateway], now: now))
        }
        let requested = RouterSelection(countryCode: "JP", egressPoolID: "pool-jp", nodeID: nil)
        let wrongRegion = try makePolicy(revision: 13, country: "US")
        XCTAssertThrowsError(try store.receive(.updated(wrongRegion, etag: nil), deviceID: "dev-001",
                                               allowedModes: [.routerGateway], now: now, selection: requested))
        XCTAssertThrowsError(try store.receive(.notModified, deviceID: "dev-001", allowedModes: [.routerGateway],
                                               now: now, selection: requested))
        XCTAssertEqual(store.latest, initial)
        XCTAssertEqual(store.etag, "\"12\"")
    }

    func testRejectsMissingExpiredAndUnauthorizedCache() throws {
        var store = RouterPolicyStore()
        XCTAssertThrowsError(try store.receive(.notModified, deviceID: "dev-001", allowedModes: [.routerGateway], now: now))
        let policy = try makePolicy(revision: 12)
        for (device, modes) in [("another-device", [RouterRouteMode.routerGateway]), ("dev-001", [.clientDirect])] {
            XCTAssertThrowsError(try store.receive(.updated(policy, etag: "\"12\""), deviceID: device,
                                                   allowedModes: modes, now: now))
        }
        try store.receive(.updated(policy, etag: "\"12\""), deviceID: "dev-001", allowedModes: [.routerGateway], now: now)
        XCTAssertNil(store.current(deviceID: "dev-001", now: policy.expiresAt))
        XCTAssertThrowsError(try store.receive(.notModified, deviceID: "dev-001",
                                               allowedModes: [.routerGateway], now: policy.expiresAt))
    }

    private func makePolicy(revision: Int, country: String = "JP") throws -> RouterPolicy {
        let json = """
        {
          "schema_version":"HW-NET-1","policy_id":"p-001","revision":\(revision),
          "issued_at":"2026-11-23T00:00:00Z","expires_at":"2026-11-24T00:00:00Z","device_id":"dev-001",
          "route_mode":"router_gateway",
          "assignment":{"kind":"l3_tunnel","network_id":"net-home","ipv4":"10.253.1.10/32","ipv6":null,"gateway_ipv4":"10.253.1.1"},
          "selection":{"country_code":"\(country)","egress_pool_id":"pool-jp","node_id":null},
          "fallback":"same_region","dns":{"mode":"tunnel_only","resolvers":["10.253.1.1"],"block_outside_tunnel":true},
          "security":{"kill_switch":true,"block_ipv6_if_unsupported":true,"allow_direct_fallback":false},
          "required_features":["l3_tunnel","dns_guard","kill_switch"]
        }
        """
        return try RouterAPIClient.decoder().decode(RouterPolicy.self, from: Data(json.utf8))
    }
}
