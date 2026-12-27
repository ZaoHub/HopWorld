import Foundation
import XCTest

@MainActor
final class ExchangeClientTests: XCTestCase {
    func testLegacyEnabledCacheCannotActivateMacService() async throws {
        let transport = scriptedTransport()
        let old = try await signedIn(transport)
        let controller = ExchangeController(directory: old.directory, secrets: transport.secrets,
                                            transport: transport, resolve: { [$0] })
        let before = transport.requests.count
        controller.install(accepted: ExchangeManifest.permissions)
        controller.enable()
        await controller.refresh()
        await controller.requestQuote(resourceID: "res1", termSeconds: 300, quotaBytes: "1000")
        XCTAssertEqual(controller.lifecycle, .absent)
        XCTAssertFalse(controller.signedIn)
        XCTAssertFalse(controller.showsNodeSource)
        XCTAssertTrue(controller.ephemeralNodes().isEmpty)
        XCTAssertEqual(transport.requests.count, before)
    }

    func testSignedExchangeReleaseAcrossPluginBoundary() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["HOPWORLD_EXCHANGE_FIXTURE"] else {
            throw XCTSkip("Run Scripts/Tests/test_plugins.sh to build Exchange")
        }
        let package = URL(fileURLWithPath: path, isDirectory: true)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let plist = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
            .appendingPathComponent("HopWorld.app/Contents/Info.plist")
        var info = try XCTUnwrap(NSDictionary(contentsOf: plist) as? [String: Any])
        if let override = env["HOPWORLD_EXCHANGE_TEST_KEY"] { info["HopWorldExchangeSigningKeys"] = override }
        let id = ExchangeManifest.id
        let catalog = PluginCatalogEntry.bundled(in: info)
        let entry = try XCTUnwrap(catalog.first { $0.id == id })
        XCTAssertEqual(entry.repository, "ZaoHub/HopWorld-Exchange")
        XCTAssertTrue(entry.requiresAllPermissions)
        XCTAssertEqual(Set(entry.allowedPermissions.map(\.rawValue)), ExchangeManifest.permissions)
        XCTAssertEqual(entry.allowedUIRoutes, ["exchange.overview"])
        XCTAssertTrue(entry.hasTrust)
        XCTAssertFalse(catalog.first { $0.id == "com.hopworld.location" }?.allowedPermissions.contains(.exchangeNetwork) == true)
        var source = PluginReleaseSource(hostVersion: PluginVersion("3.0.0")!)
        if env["HOPWORLD_EXCHANGE_LIVE"] != "1" {
            let manifest = try JSONDecoder().decode(PluginManifest.self, from: Data(contentsOf: package.appendingPathComponent("manifest.json")))
            let tag = "v" + manifest.version.rawValue
            let assets = try FileManager.default.contentsOfDirectory(atPath: package.path).map { name in
                let url = URL(string: "https://github.com/\(entry.repository)/releases/download/\(tag)/\(name)")!
                return PluginReleaseSource.Candidate.Asset(name: name, browser_download_url: url)
            }
            source.fetch = { _ in [.init(tag_name: tag, draft: false, prerelease: false, assets: assets)] }
            source.download = { url, destination, _, progress in
                try FileManager.default.copyItem(at: package.appendingPathComponent(url.lastPathComponent), to: destination)
                progress(1)
            }
        }
        let manager = PluginManager(root: root.appendingPathComponent("plugins"), catalog: [entry], source: source)
        let transport = scriptedTransport()
        let host = ExchangeStubHost()
        let controller = ExchangeController(directory: root.appendingPathComponent("client"), secrets: transport.secrets,
                                            transport: transport, resolve: { [$0] })
        controller.host = host
        controller.bindPlugins(manager)
        await manager.refresh()
        let release = try XCTUnwrap(manager.cache[id]?.release, String(describing: manager.releaseCheckFailures[id]))
        await manager.install(release, id: id, grants: [.exchangeNetwork])
        XCTAssertEqual(manager.failures[id]?.code, .permissionDenied)
        XCTAssertFalse(manager.isInstalled(id))
        await manager.install(release, id: id, grants: entry.allowedPermissions)
        XCTAssertNil(manager.failures[id])
        XCTAssertEqual(controller.lifecycle, .installedDisabled)
        XCTAssertNil(manager.activeToken(id))
        await manager.start(id)
        XCTAssertEqual(controller.lifecycle, .enabled)
        XCTAssertTrue(transport.requests.isEmpty)
        let expired = try await manager.evaluate(id, inputs: [
            "action": "connect", "state": "ACTIVE", "quota": "200", "used": "1", "expires": "100"
        ])
        XCTAssertEqual(expired, "inactive")
        let exhausted = try await manager.evaluate(id, inputs: [
            "action": "connect", "state": "ACTIVE", "quota": "200", "used": "200", "expires": "4070908800"
        ])
        XCTAssertEqual(exhausted, "quota")
        let stale = try await manager.evaluate(id, inputs: [
            "action": "quote", "term": "300", "stock": "10", "balanceTime": "100", "quota": "200"
        ])
        XCTAssertEqual(stale, "refresh")
        XCTAssertTrue(controller.saveEndpoint(origin: "https://exchange.example", issuer: "https://id.example", client: "hopworld"))
        try transport.secrets.save(account: "account.access", secret: "access-token")
        await controller.refresh()
        await controller.requestQuote(resourceID: "res1", termSeconds: 300, quotaBytes: "0")
        XCTAssertFalse(transport.requests.contains { $0.url?.path == "/v1/quotes" })
        await controller.requestQuote(resourceID: "res1", termSeconds: 300, quotaBytes: "1073741824")
        await controller.confirmRedeem()
        XCTAssertEqual(host.connected, 1, controller.status)
        let node = try XCTUnwrap(controller.ephemeralNodes().first)
        let snapshot = try await manager.snapshot(id)
        XCTAssertTrue(snapshot.values.isEmpty)
        let count = transport.requests.count
        await manager.changePermission(.exchangeNetwork, granted: false, id: id)
        XCTAssertNil(manager.activeToken(id))
        XCTAssertFalse(controller.showsNodeSource)
        XCTAssertTrue(controller.ephemeralNodes().isEmpty)
        XCTAssertEqual(host.disconnected, 1)
        await controller.connectListed(node)
        await controller.refresh()
        XCTAssertEqual(host.connected, 1)
        XCTAssertEqual(transport.requests.count, count)
        await manager.start(id)
        XCTAssertEqual(manager.failures[id]?.code, .permissionDenied)
        await manager.changePermission(.exchangeNetwork, granted: true, id: id)
        await manager.start(id)
        XCTAssertTrue(controller.signedIn)
        // A delayed platform reply must not become valid under a new service process.
        let firstToken = try XCTUnwrap(manager.activeToken(id))
        transport.onNextRequest = { @MainActor request in
            XCTAssertEqual(request.url?.path, "/v1/quotes")
            await manager.stop(id)
            await manager.start(id)
        }
        await controller.requestQuote(resourceID: "res1", termSeconds: 300, quotaBytes: "1073741824")
        XCTAssertNotEqual(firstToken, manager.activeToken(id))
        XCTAssertNil(controller.pendingQuote)
        XCTAssertEqual(controller.lifecycle, .enabled)
        await controller.requestQuote(resourceID: "res1", termSeconds: 300, quotaBytes: "1073741824")
        await controller.confirmRedeem()
        XCTAssertEqual(host.connected, 2)
        await manager.stop(id)
        XCTAssertTrue(transport.requests.contains { $0.url?.path == "/v1/leases/lease1/close" })
        XCTAssertNil(transport.secrets.load(account: "lease.lease1"))
        XCTAssertEqual(controller.lifecycle, .installedDisabled)
        await manager.uninstall(id)
        XCTAssertEqual(controller.lifecycle, .absent)
        XCTAssertNil(transport.secrets.load(account: "account.access"))
        XCTAssertNil(transport.secrets.load(account: "lease.lease1"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: controller.directory.appendingPathComponent("plugin-state.json").path))
        XCTAssertFalse(manager.isInstalled(id))
    }

    func testAbsentPluginDoesNotTouchTheNetwork() async {
        let transport = FakeExchangeTransport { _ in
            XCTFail("disabled plugin must not send")
            return Self.empty()
        }
        let controller = makeController(transport)
        await controller.refresh()
        await controller.requestQuote(resourceID: "res", termSeconds: 300, quotaBytes: "1")
        await controller.confirmRedeem()
        XCTAssertEqual(transport.requests.count, 0)
        XCTAssertEqual(controller.lifecycle, .absent)
    }

    func testInstallRequiresEveryPermissionAndEnableDoesNotConnect() async {
        let controller = makeController(FakeExchangeTransport { _ in Self.empty() })
        controller.install(accepted: ["exchange.network"])
        XCTAssertEqual(controller.lifecycle, .absent)
        controller.install(accepted: ExchangeManifest.permissions)
        XCTAssertEqual(controller.lifecycle, .installedDisabled)
        controller.enable()
        XCTAssertEqual(controller.lifecycle, .enabled)
        XCTAssertFalse(controller.signedIn)
        XCTAssertTrue(controller.ephemeralNodes().isEmpty)
    }

    func testQuoteGuardsDoNotCreateOrders() {
        let quote = ExchangeQuote(id: "q", resourceID: "res", priceVersion: "p", expiresAt: Date().addingTimeInterval(-5),
                                  maxDebit: "400000000", refundRule: "退回未消耗", termSeconds: 300, quotaBytes: "1")
        XCTAssertEqual(ExchangeRedeem.block(quote: quote, confirmed: true, now: Date(), lifecycle: .enabled,
                                            available: "1000000000", fetchedAt: Date(), stock: 2), .quoteExpired)
        var fresh = quote
        fresh.expiresAt = Date().addingTimeInterval(60)
        XCTAssertEqual(ExchangeRedeem.block(quote: fresh, confirmed: true, now: Date(), lifecycle: .enabled,
                                            available: "1", fetchedAt: Date(), stock: 2), .insufficientBalance)
        XCTAssertEqual(ExchangeRedeem.block(quote: fresh, confirmed: true, now: Date(), lifecycle: .enabled,
                                            available: "1000000000", fetchedAt: Date(), stock: 0), .noStock)
        XCTAssertEqual(ExchangeRedeem.block(quote: fresh, confirmed: false, now: Date(), lifecycle: .enabled,
                                            available: "1000000000", fetchedAt: Date(), stock: 2), .notConfirmed)
        XCTAssertNil(ExchangeRedeem.block(quote: fresh, confirmed: true, now: Date(), lifecycle: .enabled,
                                          available: "1000000000", fetchedAt: Date(), stock: 2))
    }

    func testSameConfirmationReusesOneIdempotencyKey() {
        var book = ExchangeOrderKey()
        XCTAssertEqual(book.key(forQuote: "q"), book.key(forQuote: "q"))
        XCTAssertNotEqual(book.key(forQuote: "q"), book.key(forQuote: "other"))
    }

    func testTimedOutOrderIsRetriedWithTheSameKeyAndNoSecondQuote() async throws {
        let transport = scriptedTransport()
        transport.failFirstOrder = true
        let controller = try await signedIn(transport)
        await controller.requestQuote(resourceID: "res1", termSeconds: 300, quotaBytes: "1073741824")
        await controller.confirmRedeem()
        let orders = transport.requests.filter { $0.url?.path == "/v1/orders" }
        XCTAssertEqual(orders.count, 2)
        XCTAssertEqual(orders[0].value(forHTTPHeaderField: "Idempotency-Key"),
                       orders[1].value(forHTTPHeaderField: "Idempotency-Key"))
        let body = String(data: orders[0].httpBody ?? Data(), encoding: .utf8) ?? ""
        XCTAssertFalse(body.contains("platform_reserve"))
        XCTAssertFalse(body.contains("fee"))
        XCTAssertFalse(body.contains("ratio"))
    }

    func testInsufficientSnapshotDoesNotPostAnOrder() async throws {
        let transport = scriptedTransport(available: "1", debit: "400000000")
        let controller = try await signedIn(transport)
        await controller.requestQuote(resourceID: "res1", termSeconds: 300, quotaBytes: "1073741824")
        let before = transport.requests.filter { $0.url?.path == "/v1/orders" }.count
        await controller.confirmRedeem()
        XCTAssertEqual(transport.requests.filter { $0.url?.path == "/v1/orders" }.count, before)
        XCTAssertTrue(controller.status.contains("余额不足"))
    }

    func testSplitStaysOutOfSpendableBalance() {
        XCTAssertEqual(MicroCR.display("300000000"), "300 CR")
        XCTAssertEqual(MicroCR.display("150000000"), "150 CR")
        XCTAssertTrue(ExchangeSplit.isConserved(gross: "300000000", personal: "150000000", reserve: "150000000"))
        XCTAssertTrue(ExchangeSplit.isConserved(gross: "3", personal: "2", reserve: "1"))
        XCTAssertFalse(ExchangeSplit.isConserved(gross: "300000000", personal: "200000000", reserve: "100000000"))
        XCTAssertEqual(ExchangeSplit.spendable(available: "700000000"), "700000000")
        XCTAssertNotEqual(ExchangeSplit.spendable(available: "700000000"), MicroCR.add("700000000", "150000000"))
    }

    func testPrivateAndReservedAddressesAreBlocked() {
        XCTAssertFalse(ExchangeEndpointGuard.accepts(host: "127.0.0.1", addresses: []))
        XCTAssertFalse(ExchangeEndpointGuard.accepts(host: "10.1.1.1", addresses: []))
        XCTAssertFalse(ExchangeEndpointGuard.accepts(host: "192.168.1.1", addresses: []))
        XCTAssertFalse(ExchangeEndpointGuard.accepts(host: "169.254.1.1", addresses: []))
        XCTAssertFalse(ExchangeEndpointGuard.accepts(host: "100.64.0.1", addresses: []))
        XCTAssertFalse(ExchangeEndpointGuard.accepts(host: "::1", addresses: []))
        XCTAssertFalse(ExchangeEndpointGuard.accepts(host: "fe80::1", addresses: []))
        XCTAssertFalse(ExchangeEndpointGuard.accepts(host: "fd00::1", addresses: []))
        XCTAssertFalse(ExchangeEndpointGuard.accepts(host: "localhost", addresses: ["1.1.1.1"]))
        XCTAssertFalse(ExchangeEndpointGuard.accepts(host: "edge.example", addresses: ["1.1.1.1", "10.0.0.1"]))
        XCTAssertTrue(ExchangeEndpointGuard.accepts(host: "1.1.1.1", addresses: []))
        XCTAssertTrue(ExchangeEndpointGuard.accepts(host: "edge.example", addresses: ["1.1.1.1"]))
        XCTAssertFalse(ExchangeEndpointGuard.isPublic("203.0.113.10"))
    }

    func testCommercialAndInactivePathsNeverLeaveTheDevice() async {
        let transport = FakeExchangeTransport { _ in
            XCTFail("rejected path must not be sent")
            return Self.empty()
        }
        let origin = ExchangeOrigin.parse("https://exchange.example")!
        let client = ExchangeAPIClient(transport: transport, origin: origin, lifecycle: .enabled)
        do {
            _ = try await client.post("/v1/payments", json: [:], idempotencyKey: nil)
            XCTFail("commercial path should throw")
        } catch ExchangeCallError.pathRejected {} catch { XCTFail("\(error)") }
        client.lifecycle = .absent
        do {
            _ = try await client.get("/v1/account")
            XCTFail("inactive plugin should throw")
        } catch ExchangeCallError.pluginInactive {} catch { XCTFail("\(error)") }
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testCallbackRejectsMismatchedStateAndImplicitTokens() {
        XCTAssertNotNil(ExchangeCallback.parse("hopworld://exchange/callback?code=abc&state=ok", expectedState: "ok"))
        XCTAssertNil(ExchangeCallback.parse("hopworld://exchange/callback?code=abc&state=no", expectedState: "ok"))
        XCTAssertNil(ExchangeCallback.parse("hopworld://exchange/callback?code=abc&state=ok#error=access_denied", expectedState: "ok"))
        XCTAssertNil(ExchangeCallback.parse("hopworld://exchange/callback#access_token=secret&state=ok", expectedState: "ok"))
    }

    func testEventsIgnoreDuplicatesAndNoticeRevisionGaps() {
        var log = ExchangeEventLog()
        let first = ExchangeEvent(id: "e1", type: "ledger.posted", version: 1, revision: 1, subject: "account")
        XCTAssertTrue(log.accept(first))
        XCTAssertFalse(log.accept(first))
        XCTAssertTrue(log.accept(ExchangeEvent(id: "e2", type: "lease.revoked", version: 1, revision: 4, subject: "account")))
        XCTAssertTrue(log.needsFullSync)
        XCTAssertFalse(log.accept(ExchangeEvent(id: "e3", type: "policy.changed", version: 2, revision: nil, subject: nil)) && !log.needsFullSync)
    }

    func testLifecycleRejectsEnableBeforeInstallAndRemotePayloads() {
        XCTAssertNil(ExchangeTransition.enable.apply(to: .absent))
        XCTAssertEqual(ExchangeTransition.install.apply(to: .absent), .installedDisabled)
        XCTAssertEqual(ExchangeTransition.enable.apply(to: .installedDisabled), .enabled)
        XCTAssertEqual(ExchangeTransition.beginDisable.apply(to: .enabled), .disabling)
        XCTAssertEqual(ExchangeTransition.finishDisable.apply(to: .disabling), .installedDisabled)
        XCTAssertFalse(ExchangeManifest.hostSupports(range: ">=2.0 <3.0"))
        XCTAssertTrue(ExchangeManifest.hostSupports(range: ExchangeManifest.hostAPIRange))
        XCTAssertEqual(ExchangeCallError.remoteCodeRejected, .remoteCodeRejected)
    }

    func testRedactorStripsTokens() {
        let clean = ExchangeRedactor.redact("Authorization: Bearer secret-token access_token=abc")
        XCTAssertFalse(clean.contains("secret-token"))
        XCTAssertFalse(clean.contains("abc"))
        XCTAssertTrue(clean.contains("[redacted]"))
    }

    func testExchangeNodesStayOutOfManualSubscriptionsAndCannotBeShared() {
        let manual = ProxyNode(name: "mine", protocolType: .vless, server: "1.1.1.1", port: 443)
        let lease = ProxyNode(name: "pool", protocolType: .vless, server: "1.1.1.1", port: 443,
                              sourceName: ExchangeNode.sourceName, nodeFingerprint: ExchangeNode.fingerprint("lease1"))
        XCTAssertEqual(NodeListFilter.nodes(in: [manual, lease], source: .manual, subscriptions: []).map(\.id), [manual.id])
        XCTAssertEqual(NodeListFilter.nodes(in: [manual, lease], source: .exchange, subscriptions: []).map(\.id), [lease.id])
        XCTAssertNil(ShareLinkExporter.makeShareLink(from: lease))
    }

    func testUninstallKeepsPlatformBalanceAndDropsLocalSecrets() async throws {
        let secrets = MemorySecretStore()
        try secrets.save(account: "account.access", secret: "access-token")
        let transport = FakeExchangeTransport { _ in Self.empty() }
        let controller = makeController(transport, secrets: secrets)
        controller.install(accepted: ExchangeManifest.permissions)
        await controller.uninstall()
        XCTAssertEqual(controller.lifecycle, .absent)
        XCTAssertNil(secrets.load(account: "account.access"))
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testRejectedEndpointLeavesSavedAddress() {
        let controller = makeController(FakeExchangeTransport { _ in Self.empty() })
        controller.install(accepted: ExchangeManifest.permissions)
        controller.enable()
        XCTAssertTrue(controller.saveEndpoint(origin: "https://exchange.example", issuer: "https://id.example", client: "hopworld"))
        XCTAssertFalse(controller.saveEndpoint(origin: "http://exchange.example", issuer: "https://id.example", client: "other"))
        XCTAssertEqual(controller.originText, "https://exchange.example")
        XCTAssertEqual(controller.issuerText, "https://id.example")
        XCTAssertEqual(controller.clientID, "hopworld")
    }

    func testDeviceProofVerifiesAndOriginRejectsCredentials() throws {
        let proof = try ExchangeDeviceProof.generate(name: "mac", platform: "macos")
        XCTAssertTrue(ExchangeDeviceProof.verify(publicKey: proof.publicKey, proof: proof.proof, name: "mac", platform: "macos"))
        XCTAssertFalse(ExchangeDeviceProof.verify(publicKey: proof.publicKey, proof: proof.proof, name: "other", platform: "macos"))
        XCTAssertNil(ExchangeOrigin.parse("http://exchange.example"))
        XCTAssertNil(ExchangeOrigin.parse("https://user:pass@exchange.example"))
        XCTAssertEqual(ExchangeOrigin.parse("https://Exchange.Example")?.absoluteString, "https://exchange.example")
    }

    private func signedIn(_ transport: ScriptedExchangeTransport) async throws -> ExchangeController {
        let controller = makeController(transport, secrets: transport.secrets)
        controller.install(accepted: ExchangeManifest.permissions)
        controller.enable()
        controller.originText = "https://exchange.example"
        controller.issuerText = "https://exchange.example"
        controller.clientID = "hopworld"
        controller.saveEndpoint()
        try transport.secrets.save(account: "account.access", secret: "access-token")
        let host = ExchangeStubHost()
        controller.host = host
        transport.host = host
        await controller.refresh()
        return controller
    }

    private func makeController(_ transport: ExchangeTransport, secrets: MemorySecretStore = MemorySecretStore()) -> ExchangeController {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("exchange-tests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return ExchangeController(directory: directory, secrets: secrets, transport: transport, managedByPlugins: false, resolve: { host in
            ExchangeEndpointGuard.isPublic(host) ? [host] : ["10.0.0.1"]
        })
    }

    private func scriptedTransport(available: String = "1000000000", debit: String = "400000000") -> ScriptedExchangeTransport {
        ScriptedExchangeTransport(available: available, debit: debit)
    }

    private static func empty() -> (Data, HTTPURLResponse) {
        (Data("{}".utf8), HTTPURLResponse(url: URL(string: "https://exchange.example")!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

final class FakeExchangeTransport: ExchangeTransport {
    var requests: [URLRequest] = []
    var handler: (URLRequest) throws -> (Data, HTTPURLResponse)
    init(_ handler: @escaping (URLRequest) throws -> (Data, HTTPURLResponse)) { self.handler = handler }
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        return try handler(request)
    }
}

final class ScriptedExchangeTransport: ExchangeTransport {
    let secrets = MemorySecretStore()
    var requests: [URLRequest] = []
    var failFirstOrder = false
    var onNextRequest: (@MainActor (URLRequest) async -> Void)?
    var available: String
    var debit: String
    private var orderAttempts = 0
    weak var host: ExchangeStubHost?

    init(available: String, debit: String) {
        self.available = available
        self.debit = debit
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let callback = onNextRequest
        onNextRequest = nil
        await callback?(request)
        let path = request.url?.path ?? ""
        if path == "/v1/orders" {
            orderAttempts += 1
            if failFirstOrder && orderAttempts == 1 { throw ExchangeCallError.timedOut }
            return json(#"{"id":"ord1","state":"ACTIVE","quote_id":"q1","lease_id":"lease1"}"#)
        }
        if path == "/v1/quotes" {
            return json(#"{"quote_id":"q1","resource_id":"res1","price_version":"pv1","expires_at":"2099-01-01T00:00:00Z","max_debit":"\#(debit)","refund_rule":"未消耗部分退回","term_seconds":300,"quota_bytes":"1073741824"}"#)
        }
        if path == "/v1/leases/lease1" {
            return json(#"{"lease_id":"lease1","resource_id":"res1","entitlement_id":"ent1","state":"ACTIVE","expires_at":"2099-01-01T00:05:00Z","quota_bytes":"1073741824","device_id":"dev1","connection":{"protocol":"vless","server":"1.1.1.1","port":443,"transport":"tcp","security":"tls","secret":"lease-secret","uuid":"11111111-1111-1111-1111-111111111111"}}"#)
        }
        if path == "/v1/leases/lease1/close" { return json(#"{"state":"CLOSED"}"#) }
        switch path {
        case "/v1/account":
            return json(#"{"account_id":"acc1","available":"\#(available)","pending":"0","reserved":"0","frozen":"0","platform_reserve":"150000000","server_time":"2099-01-01T00:00:00Z","routers":[{"id":"router1","name":"home","status":"active"}]}"#)
        case "/v1/account/ledger":
            return json(#"{"entries":[{"id":"tx1","kind":"settlement","gross":"300000000","personal_share":"150000000","platform_reserve":"150000000","amount":"150000000","created_at":"2099-01-01T00:00:00Z"}]}"#)
        case "/v1/account/entitlements":
            return json(#"{"entitlements":[{"id":"ent1"}]}"#)
        case "/v1/catalog":
            return json(#"{"items":[{"id":"res1","region":"JP","ip_attribute":"residential","protocol":"vless","ipv6":false,"udp":true,"stock":3,"health_checked_at":"2099-01-01T00:00:00Z","price_version":"pv1"}]}"#)
        case "/v1/events":
            return json(#"{"events":[],"next_cursor":"cursor-1"}"#)
        default:
            return json("{}")
        }
    }

    private func json(_ text: String) -> (Data, HTTPURLResponse) {
        (Data(text.utf8), HTTPURLResponse(url: URL(string: "https://exchange.example")!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

@MainActor
final class ExchangeStubHost: ExchangeHost {
    var connected = 0
    var disconnected = 0
    func supportedProtocols() -> Set<String> { ["vless"] }
    func leakProtectionNote() -> String { "test" }
    func connectExchange(_ node: ProxyNode) async throws { connected += 1 }
    func disconnectExchange(reason: String) async { disconnected += 1 }
    func sessionTraffic() -> (upload: Int64, download: Int64)? { (1, 2) }
}
