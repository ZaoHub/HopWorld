import Darwin
import XCTest

final class WebRTCProtectionTests: XCTestCase {
    func testSettingsRoundTripAndModeBoundaries() throws {
        var settings = AppSettings()
        let legacy = try JSONEncoder().encode(settings)
        XCTAssertFalse(String(decoding: legacy, as: UTF8.self).contains("webRTCProtection"))
        XCTAssertEqual(try JSONDecoder().decode(AppSettings.self, from: legacy).webRTCForConnection, .init())
        let app = try ProxyApplication(url: URL(fileURLWithPath: "/usr/bin/curl"))
        settings.proxyApplications = [app]
        settings.webRTCProtection = WebRTCProtection(mode: .strict, overrides: [app.path: .off, "/removed": .smart])
        settings.connectionCaptureMode = .applications
        var copy = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(copy.webRTCForConnection.overrides, [app.path: .off])
        XCTAssertEqual(copy.webRTCForConnection.mode(for: app.path), .off)
        copy.selectRoutingMode(.global)
        XCTAssertEqual(copy.webRTCForConnection, .init(mode: .strict))
        copy.selectRoutingMode(.direct)
        XCTAssertEqual(copy.webRTCForConnection, .init())
        copy.selectRoutingMode(.rules)
        XCTAssertEqual(copy.webRTCForConnection.mode(for: app.path), .off)
    }

    func testChromiumPoliciesRespectProcessAndMode() throws {
        let strict = "--webrtc-ip-handling-policy=disable_non_proxied_udp"
        XCTAssertEqual(ApplicationLaunchOptions.webRTCArguments(.off, chromium: true), [])
        XCTAssertEqual(ApplicationLaunchOptions.webRTCArguments(.strict, chromium: false), [])
        XCTAssertEqual(ApplicationLaunchOptions.webRTCArguments(.smart, chromium: true),
                       ["--webrtc-ip-handling-policy=default_public_interface_only"])
        XCTAssertEqual(ApplicationLaunchOptions.webRTCArguments(.strict, chromium: true), [strict, "--disable-quic"])
        let rule = try XCTUnwrap(ClaudePrivacyRule(path: "/Applications/Claude.app", port: 29999, uid: 501))
        XCTAssertTrue(rule.launchArguments.contains(strict))
    }

    func testConnectedUDPPeerAndExcludedDestinations() {
        var info = socket_info()
        info.soi_kind = Int32(SOCKINFO_IN)
        info.soi_protocol = IPPROTO_UDP
        XCTAssertNil(ApplicationDirectTraffic.connectedEndpoints(info))
        info.soi_proto.pri_in.insi_fport = 3478
        XCTAssertNotNil(ApplicationDirectTraffic.connectedEndpoints(info))
        info.soi_protocol = IPPROTO_ICMP
        XCTAssertNil(ApplicationDirectTraffic.connectedEndpoints(info))
        for host in ["0.0.0.0", "::", "ff02::fb", "224.0.0.251", "255.255.255.255", "::ffff:127.0.0.1"] {
            XCTAssertFalse(ApplicationDirectTraffic.isDirectPublicFlow(local: "192.168.0.1", remote: host), host)
        }
        XCTAssertFalse(ApplicationDirectTraffic.isDirectPublicFlow(local: "::ffff:172.31.255.1", remote: "8.8.8.8"))
        XCTAssertTrue(ApplicationDirectTraffic.isDirectPublicFlow(local: "192.168.0.1", remote: "8.8.8.8"))
    }

    func testResolverRoutesDoNotTreatMissingEvidenceAsSafe() {
        let output = """
        DNS configuration
        resolver #1
          nameserver[0] : 172.31.255.2
          nameserver[1] : fdfe:dcba:9876::2
        resolver #2
          domain   : vpn.example
          nameserver[0] : 10.0.0.1
        DNS configuration (for scoped queries)
        resolver #1
          nameserver[0] : 192.168.1.1
        """
        XCTAssertEqual(WebRTCRouteCheck.defaultResolvers(output), ["172.31.255.2", "fdfe:dcba:9876::2"])
        XCTAssertEqual(WebRTCRouteCheck.summarize([]), .unknown)
        XCTAssertEqual(WebRTCRouteCheck.summarize([.tunnel, .unknown]), .unknown)
        XCTAssertEqual(WebRTCRouteCheck.summarize([.tunnel, .outside]), .outside)
        XCTAssertEqual(WebRTCRouteCheck.summarize([.tunnel, .tunnel]), .tunnel)
    }

    func testPersistentFilterKeepsClaudeAndWebRTCIndependent() throws {
        let claude = try XCTUnwrap(ClaudePrivacyRule(path: "/Applications/Claude.app", port: 29615, uid: 501))
        var policy = try XCTUnwrap(ApplicationFilterPolicy(settings: claude.settings))
        XCTAssertTrue(policy.enabled)
        XCTAssertEqual(policy.claude, claude)
        XCTAssertTrue(policy.udpBundles.isEmpty)
        let browser = "/Applications/Browser.app"
        policy.udpBundles = [browser]
        let data = try PropertyListSerialization.data(fromPropertyList: policy.settings, format: .binary, options: 0)
        let dict = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertEqual(ApplicationFilterPolicy(settings: dict), policy)
        XCTAssertTrue(policy.blocksUDP(executable: browser + "/Contents/MacOS/Browser", user: 501))
        XCTAssertFalse(policy.blocksUDP(executable: browser + "/Contents/MacOS/Browser", user: 502))
        XCTAssertFalse(policy.blocksUDP(executable: browser + ".copy/Contents/Other", user: 501))
        XCTAssertFalse(policy.blocksUDP(executable: claude.path + "/Contents/MacOS/Claude", user: 501))
        policy.claude = nil
        XCTAssertEqual(ApplicationFilterPolicy(settings: policy.settings), policy)
        XCTAssertTrue(policy.enabled)
        policy.udpBundles = []
        XCTAssertFalse(policy.enabled)
        var invalid = dict
        invalid["uid"] = 502
        XCTAssertNil(ApplicationFilterPolicy(settings: invalid))
        invalid = dict
        invalid["udpBundles"] = ["/Applications/../Other.app"]
        XCTAssertNil(ApplicationFilterPolicy(settings: invalid))
    }
}
