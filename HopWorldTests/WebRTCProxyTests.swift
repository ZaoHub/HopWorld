import XCTest
import Darwin

final class WebRTCProxyTests: XCTestCase {
    private func protection(_ mode: WebRTCProtectionMode,
                            _ overrides: [String: WebRTCProtectionMode] = [:]) -> WebRTCProtection {
        var policy = WebRTCProtection()
        policy.mode = mode
        policy.overrides = overrides
        return policy
    }

    private func rules(_ config: [String: Any]) throws -> [[String: Any]] {
        try XCTUnwrap((config["route"] as? [String: Any])?["rules"] as? [[String: Any]])
    }

    func testOffAndUnselectedOverridesKeepExistingRouting() throws {
        let app = try ProxyApplication(url: URL(fileURLWithPath: "/usr/bin/curl"))
        for policy in [WebRTCProtection(), protection(.off, ["/missing": .strict]),
                       protection(.smart, [app.path: .off])] {
            let config = try ApplicationProxyConfig.build(applications: [app], socksPort: 12001, password: "test",
                bypassExecutables: ["/fixture/xray"], webRTC: policy)
            XCTAssertNil(config["dns"])
            let routes = try rules(config)
            XCTAssertFalse(routes.contains { $0["action"] as? String == "reject" })
            XCTAssertEqual(routes.last?["outbound"] as? String, "selected-apps")
        }
    }

    func testGlobalPolicyIgnoresPerAppOverridesAndKeepsCoreAndDNSFirst() throws {
        let app = try ProxyApplication(url: URL(fileURLWithPath: "/usr/bin/curl"))
        for mode in [WebRTCProtectionMode.off, .smart, .strict] {
            let policy = protection(mode, [app.path: mode == .off ? .strict : .off])
            let config = try ApplicationProxyConfig.build(applications: [app], socksPort: 12001, password: "test",
                bypassExecutables: ["/fixture/xray"], captureAll: true, webRTC: policy)
            let routes = try rules(config)
            XCTAssertEqual(routes[0]["process_path"] as? [String], ["/fixture/xray"])
            XCTAssertEqual(routes[1]["action"] as? String, "hijack-dns")
            XCTAssertEqual((config["route"] as? [String: Any])?["final"] as? String, "selected-apps")
            let reject = routes.first { $0["action"] as? String == "reject" }
            if mode == .off { XCTAssertNil(reject); continue }
            XCTAssertEqual(reject?["network"] as? String, "udp")
            XCTAssertNil(reject?["process_path_regex"])
            XCTAssertNil(reject?["port"])
            XCTAssertEqual(reject?["ip_is_private"] as? Bool, mode == .smart ? true : nil)
        }
    }

    func testMixedPoliciesKeepExplicitHelperAndSmartIndependentRoute() throws {
        let apps = try ["/usr/bin/curl", "/usr/bin/true", "/usr/bin/false"].map {
            try ProxyApplication(url: URL(fileURLWithPath: $0))
        }
        let helper = ProxyApplication.anchoredExecutableRegex("/fixture/helper")
        let identities = [ApplicationTrafficIdentity(application: apps[0], outsidePatterns: [helper, apps[2].pathRegex]),
                          ApplicationTrafficIdentity(application: apps[1]), ApplicationTrafficIdentity(application: apps[2])]
        let policy = protection(.smart, [apps[0].path: .strict, apps[2].path: .off])
        let endpoints = [identities[1].user: ApplicationNodeEndpoint(port: 12002, password: "node")]
        let config = try ApplicationProxyConfig.build(applications: apps, socksPort: 12001, password: "test",
            bypassExecutables: ["/fixture/xray"], trafficApplications: identities, applicationEndpoints: endpoints,
            webRTC: policy)
        let route = try XCTUnwrap(config["route"] as? [String: Any])
        XCTAssertEqual(route["final"] as? String, "direct")
        XCTAssertEqual((config["dns"] as? [String: Any])?["final"] as? String, "remote-dns")
        let routes = try rules(config)
        let dns = try XCTUnwrap(routes.firstIndex { $0["action"] as? String == "hijack-dns" })
        let bypass = try XCTUnwrap(routes.firstIndex { $0["outbound"] as? String == "direct" && $0["ip_is_private"] != nil })
        let denies = routes.filter { $0["action"] as? String == "reject" }
        XCTAssertEqual(denies.count, 3)
        XCTAssertTrue(routes.indices.filter { routes[$0]["action"] as? String == "reject" }.allSatisfy { dns < $0 && $0 < bypass })
        let strict = try XCTUnwrap(denies.first { $0["network"] as? String == "udp" && $0["ip_is_private"] == nil })
        XCTAssertEqual(strict["process_path_regex"] as? [String], [apps[0].pathRegex, helper].sorted())
        let smart = try XCTUnwrap(denies.first { $0["ip_is_private"] as? Bool == true })
        XCTAssertEqual(smart["network"] as? String, "udp")
        XCTAssertEqual(smart["process_path_regex"] as? [String], [apps[1].pathRegex])
        let unknown = try XCTUnwrap(denies.first { $0["type"] as? String == "logical" })
        XCTAssertEqual(unknown["mode"] as? String, "and")
        let conditions = try XCTUnwrap(unknown["rules"] as? [[String: Any]])
        XCTAssertEqual(conditions.first?["network"] as? String, "udp")
        XCTAssertEqual(conditions.last?["process_path_regex"] as? [String], ["^/"])
        XCTAssertEqual(conditions.last?["invert"] as? Bool, true)
        let assigned = routes.first { $0["outbound"] as? String == identities[1].user }
        XCTAssertEqual(assigned?["process_path_regex"] as? [String], [apps[1].pathRegex])
        XCTAssertNil(assigned?["network"])
        let outbounds = try XCTUnwrap(config["outbounds"] as? [[String: Any]])
        XCTAssertEqual(outbounds.first { $0["tag"] as? String == identities[1].user }?["server_port"] as? Int, 12002)
    }

    func testSafariProtectionIncludesLateWebKitAndWinsOverAnotherAppAttribution() throws {
        let safari = try ProxyApplication(url: URL(fileURLWithPath: "/Applications/Safari.app"))
        let other = try ProxyApplication(url: URL(fileURLWithPath: "/usr/bin/curl"))
        let webKit = ProxyApplication.webKitNetworkingPattern
        let identities = [ApplicationTrafficIdentity(application: other, outsidePatterns: [webKit]),
                          ApplicationTrafficIdentity(application: safari)]
        let policy = protection(.strict, [safari.path: .smart])
        let snapshot = ApplicationProxyConfig.processRoutes(applications: [safari], bypassExecutables: [],
            captureAll: false, trafficApplications: [], webRTC: policy)
        XCTAssertEqual(snapshot.webRTC, policy)
        XCTAssertTrue(snapshot.capturesDNS)
        XCTAssertTrue(snapshot.selectedPatterns.contains(webKit))
        XCTAssertTrue(snapshot.smartUDPPatterns.contains(webKit))
        XCTAssertTrue(snapshot.locationPaths.isEmpty)
        let config = try ApplicationProxyConfig.build(applications: [safari, other], socksPort: 12001,
            password: "test", bypassExecutables: ["/fixture/xray"], trafficApplications: identities,
            applicationEndpoints: [identities[1].user: .init(port: 12002, password: "node")], webRTC: policy)
        let matching = try rules(config).filter { ($0["process_path_regex"] as? [String])?.contains(webKit) == true }
        XCTAssertEqual(matching.first?["ip_is_private"] as? Bool, true)
        XCTAssertEqual(matching.compactMap { $0["outbound"] as? String }.first, identities[1].user)
        XCTAssertFalse(matching.contains { $0["outbound"] as? String == identities[0].user })
    }

    func testRealCoreAcceptsProtectedDualStackConfigurations() async throws {
        guard let path = ProcessInfo.processInfo.environment["HOPWORLD_TEST_SING_BOX"] else {
            throw XCTSkip("设置 HOPWORLD_TEST_SING_BOX 可运行真实核心配置校验")
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: file) }
        let app = try ProxyApplication(url: URL(fileURLWithPath: "/usr/bin/curl"))
        for global in [false, true] {
            for mode in [WebRTCProtectionMode.smart, .strict] {
                let config = try ApplicationProxyConfig.build(applications: [app], socksPort: 12001, password: "test",
                    bypassExecutables: ["/fixture/xray"], captureAll: global, bootstrapDomains: ["node.example"],
                    dnsIsolation: global ? nil : .init(slot: 0), webRTC: protection(mode))
                let tun = try XCTUnwrap((config["inbounds"] as? [[String: Any]])?.first)
                XCTAssertEqual(tun["dns_mode"] as? String, "hijack")
                XCTAssertEqual((tun["address"] as? [String])?.count, 2)
                try XrayConfigBuilder.writeJSON(config, to: file)
                let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: path),
                    arguments: ["check", "-c", file.path], timeout: 5)
                XCTAssertEqual(result.status, 0, String(decoding: result.output, as: UTF8.self))
                XCTAssertFalse(result.timedOut)
            }
        }
    }
}

private final class WebRTCLoopbackSocket {
    let descriptor: Int32
    let port: Int

    init() throws {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw POSIXError(.EMFILE) }
        var address = Self.address(0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        guard bound else {
            close(fd)
            throw POSIXError(.EADDRINUSE)
        }
        descriptor = fd
        port = Int(UInt16(bigEndian: address.sin_port))
    }

    deinit { close(descriptor) }

    private static func address(_ port: Int) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = UInt16(port).bigEndian
        return address
    }

    func send(_ data: Data, to port: Int) throws {
        var destination = Self.address(port)
        let sent = withUnsafePointer(to: &destination) { pointer in
            data.withUnsafeBytes { bytes in
                sendto(descriptor, bytes.baseAddress, bytes.count, 0,
                       UnsafeRawPointer(pointer).assumingMemoryBound(to: sockaddr.self), socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard sent == data.count else { throw POSIXError(.EIO) }
    }

    func received() throws -> [Data] {
        var result: [Data] = []
        var fd = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        let deadline = ProcessInfo.processInfo.systemUptime + 0.75
        while ProcessInfo.processInfo.systemUptime < deadline {
            let ready = poll(&fd, 1, 50)
            guard ready >= 0 else { throw POSIXError(.EIO) }
            if ready == 0 { continue }
            var buffer = [UInt8](repeating: 0, count: 2048)
            let size = recv(descriptor, &buffer, buffer.count, MSG_DONTWAIT)
            guard size > 0 else { throw POSIXError(.EIO) }
            result.append(Data(buffer.prefix(size)))
        }
        return result
    }
}

extension WebRTCProxyTests {
    /// No TUN or external network. The destination is metadata on a loopback inbound. Even
    /// the ordinary direct fallback is sent to the fixture, so a bypass fails the assertion.
    func testRealCoreSTUNThroughLoopbackOnly() async throws {
        guard let path = ProcessInfo.processInfo.environment["HOPWORLD_TEST_SING_BOX"] else {
            throw XCTSkip("设置 HOPWORLD_TEST_SING_BOX 可运行真实核心回环测试")
        }
        let env = ProcessInfo.processInfo.environment
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(getpid(), &buffer, UInt32(buffer.count)) > 0 else { throw POSIXError(.ESRCH) }
        let app = try ProxyApplication(url: URL(fileURLWithPath: String(cString: buffer)))
        if let export = env["HOPWORLD_TEST_WEBRTC_FIXTURE"], let sender = env["HOPWORLD_TEST_WEBRTC_CLIENT"] {
            let folder = URL(fileURLWithPath: export)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let client = try ProxyApplication(url: URL(fileURLWithPath: sender))
            for global in [false, true] {
                for mode in WebRTCProtectionMode.allCases {
                    let config = try ApplicationProxyConfig.build(applications: [client], socksPort: 12001, password: "fixture",
                        bypassExecutables: ["/fixture/core"], captureAll: global,
                        trafficApplications: global ? [] : [ApplicationTrafficIdentity(application: client)],
                        webRTC: protection(mode))
                    try XrayConfigBuilder.writeJSON(config, to: folder.appendingPathComponent("\(mode.rawValue)-\(global).json"))
                }
            }
        }
        let binary = URL(fileURLWithPath: path)
        for global in [false, true] {
            for mode in [WebRTCProtectionMode.smart, .strict] {
                try await sendSTUN(app: app, binary: binary, global: global, mode: mode)
            }
        }
    }

    private func sendSTUN(app: ProxyApplication, binary: URL, global: Bool, mode: WebRTCProtectionMode) async throws {
        let identity = ApplicationTrafficIdentity(application: app)
        let node = try LocalTestPorts(count: 1)
        let server = node.ports[0]
        let sink = try WebRTCLoopbackSocket(), source = try WebRTCLoopbackSocket()
        let targets = [("203.0.113.7", 36211), ("2001:db8::7", 36211), ("192.168.88.14", 36211), ("203.0.113.7", 53)]
        var entries = try targets.map { _ in try WebRTCLoopbackSocket() }
        let ports = entries.map(\.port)
        var config = try ApplicationProxyConfig.build(applications: [app], socksPort: server, password: "fixture",
            bypassExecutables: ["/fixture/core"], captureAll: global, trafficApplications: global ? [] : [identity],
            webRTC: protection(mode))
        var inbounds: [[String: Any]] = targets.enumerated().map { index, target in
            ["type": "direct", "network": "udp", "tag": "test-\(index)", "listen": "127.0.0.1",
             "listen_port": ports[index], "override_address": target.0, "override_port": target.1]
        }
        let users = ["hopworld", identity.user].map { ["username": $0, "password": "fixture"] }
        inbounds.append(["type": "socks", "tag": "mock", "listen": "127.0.0.1", "listen_port": server, "users": users])
        config["inbounds"] = inbounds
        config["log"] = ["level": "debug"]
        config["dns"] = ["servers": [["type": "udp", "server": "127.0.0.1", "server_port": sink.port, "tag": "remote-dns"]]]
        var outbounds = try XCTUnwrap(config["outbounds"] as? [[String: Any]])
        var fallback = try XCTUnwrap(outbounds.first { $0["tag"] as? String == "selected-apps" })
        fallback["tag"] = "direct"
        outbounds.removeAll { $0["tag"] as? String == "direct" }
        outbounds += [fallback, ["type": "direct", "tag": "sink"]]
        config["outbounds"] = outbounds
        var route = try XCTUnwrap(config["route"] as? [String: Any])
        var original = try rules(config)
        original.insert(["inbound": ["mock"], "action": "route", "outbound": "sink",
                         "override_address": "127.0.0.1", "override_port": sink.port], at: 0)
        route["rules"] = original
        config["route"] = route
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: file) }
        try XrayConfigBuilder.writeJSON(config, to: file)
        entries.removeAll()
        node.release()
        let core = Task {
            try await ProcessRunner.run(executable: binary, arguments: ["run", "-c", file.path], timeout: 12)
        }
        defer { core.cancel() }
        for _ in 0..<60 {
            if await TCPTester.measure(host: "127.0.0.1", port: server, timeout: 0.1) != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let packets = targets.indices.map { DatagramLossProbe.bindingRequest(transaction: Data(repeating: UInt8($0), count: 12)) }
        for index in packets.indices { try source.send(packets[index], to: ports[index]) }
        let received = try sink.received()
        withExtendedLifetime(source) {}
        core.cancel()
        let result = try await core.value
        let log = String(decoding: result.output, as: UTF8.self)
        let detail = "global=\(global), mode=\(mode), " + log.split(separator: "\n")
            .filter { $0.contains("router: match") || $0.contains("FATAL") || $0.contains("search process") }.joined(separator: "\n")
        XCTAssertTrue(result.cancelled, detail)
        XCTAssertTrue(log.contains("hijack-dns"), detail)
        XCTAssertGreaterThanOrEqual(log.components(separatedBy: "=> reject").count - 1, mode == .strict ? 3 : 1, detail)
        XCTAssertFalse(log.contains("outbound/socks[direct]"), detail)
        // When macOS withholds XCTest's process path, all three non-DNS packets
        // must match the explicit unknown-owner rejection. The standalone fixture
        // requires positive path identification and verifies actual forwarding.
        if !global, !log.contains("found process path: " + app.path) {
            XCTAssertEqual(log.components(separatedBy: "network=udp && !(process_path_regex=^/) => reject").count - 1, 3, detail)
            XCTAssertTrue(received.isEmpty, detail)
            print("Verified unidentifiable UDP is blocked. Use check_webrtc_routes.py for identified application forwarding.")
        } else if mode == .smart {
            XCTAssertTrue(log.contains("outbound/socks[\(global ? "selected-apps" : identity.user)]"), detail)
            XCTAssertEqual(Set(received), Set(packets.prefix(2)), detail)
        } else {
            XCTAssertTrue(received.isEmpty, detail)
        }
    }
}
