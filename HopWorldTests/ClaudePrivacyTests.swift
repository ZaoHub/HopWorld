import XCTest

final class ClaudePrivacyTests: XCTestCase {
    func testLaunchRequiresSameSessionRuleAndVerifiedExit() throws {
        let rule = try XCTUnwrap(ClaudePrivacyRule(path: "/Applications/Claude.app", port: 29123, uid: 501))
        func check(_ policy: ClaudePrivacyRule, session: String = "session", ip: String? = "203.0.113.1",
                   strict: Bool = true, confirmed: Bool = true) -> ClaudeLaunchCheck? {
            ClaudeLaunchCheck(rule: policy, applied: policy, marker: session, targetIP: ip,
                              requiresFilter: strict, filterConfigured: confirmed)
        }
        let before = try XCTUnwrap(check(rule))
        XCTAssertTrue(before.permits(observedIP: before.targetIP, current: check(rule)))
        XCTAssertFalse(before.permits(observedIP: nil, current: before))
        XCTAssertFalse(before.permits(observedIP: "203.0.113.2", current: before))
        XCTAssertFalse(before.permits(observedIP: before.targetIP, current: nil))
        XCTAssertFalse(before.permits(observedIP: before.targetIP, current: check(rule, session: "reconnected")))
        XCTAssertFalse(before.permits(observedIP: before.targetIP, current: check(rule, ip: "203.0.113.2")))
        XCTAssertFalse(before.permits(observedIP: before.targetIP, current: check(rule, strict: false)))
        let moved = try XCTUnwrap(ClaudePrivacyRule(path: rule.path, port: 29124, uid: rule.uid))
        XCTAssertFalse(before.permits(observedIP: before.targetIP, current: check(moved)))
        XCTAssertNil(ClaudeLaunchCheck(rule: rule, applied: moved, marker: "session", targetIP: before.targetIP,
                                     requiresFilter: false, filterConfigured: false))
        XCTAssertNil(check(rule, ip: nil))
        XCTAssertNil(check(rule, confirmed: false))
        XCTAssertNotNil(check(rule, strict: false, confirmed: false))
    }

    func testFilterOnlyAllowsExactLoopbackTCPPortForOwnerAndBundle() throws {
        let rule = try XCTUnwrap(ClaudePrivacyRule(path: "/Applications/Claude.app", port: 27485, uid: 501))
        XCTAssertTrue(rule.owns(rule.path + "/Contents/MacOS/Claude", user: 501))
        XCTAssertTrue(rule.owns(rule.path + "/Contents/Frameworks/Claude Helper.app/Contents/MacOS/Claude Helper", user: 501))
        XCTAssertFalse(rule.owns(rule.path + "/Contents/MacOS/Claude", user: 502))
        XCTAssertFalse(rule.owns(rule.path + ".copy/Contents/MacOS/Claude", user: 501))
        XCTAssertFalse(rule.owns("/usr/local/bin/node", user: 501))
        XCTAssertTrue(rule.allowsConnection(tcp: true, address: "127.0.0.1", destinationPort: rule.port))
        XCTAssertFalse(rule.allowsConnection(tcp: false, address: "127.0.0.1", destinationPort: rule.port))
        XCTAssertFalse(rule.allowsConnection(tcp: true, address: "127.0.0.1", destinationPort: 10808))
        for target in ["127.0.0.2", "::1", "192.168.0.1", "2001:db8::1", "198.51.100.1", "localhost", nil] {
            XCTAssertFalse(rule.allowsConnection(tcp: true, address: target, destinationPort: rule.port))
        }
    }

    func testFilterSettingsRoundTripAndRejectUnknownValues() throws {
        let rule = try XCTUnwrap(ClaudePrivacyRule(path: "/Applications/Claude.app", port: 29999, uid: 501))
        let data = try PropertyListSerialization.data(fromPropertyList: rule.settings, format: .binary, options: 0)
        var settings = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertEqual(ClaudePrivacyRule(settings: settings), rule)
        XCTAssertEqual(Set(settings.keys), ["version", "path", "port", "uid"])
        for (key, value) in ["uid": -1, "version": 2, "port": 10809, "path": "/../Claude.app"] as [String: Any] {
            settings = rule.settings
            settings[key] = value
            XCTAssertNil(ClaudePrivacyRule(settings: settings), key)
        }
        XCTAssertEqual(rule.launchEnvironment["https_proxy"], rule.endpoint)
        XCTAssertEqual(rule.launchEnvironment["no_proxy"], "")
        XCTAssertTrue(rule.launchArguments.contains("--proxy-server=http://127.0.0.1:29999"))
        XCTAssertTrue(rule.launchArguments.contains("--disable-quic"))
        XCTAssertFalse(rule.launchArguments.contains("--no-sandbox"))
    }

    func testDedicatedPortRequiresApplicationCaptureButNotTheLocationPlugin() throws {
        let app = try ProxyApplication(url: URL(fileURLWithPath: "/System/Applications/Calculator.app"))
        let rule = try XCTUnwrap(ClaudePrivacyRule(path: app.path, port: 29639, uid: 501))
        for (all, followed, enabled) in [(false, false, true), (true, true, true), (false, true, false), (false, true, true)] {
            let config = try ApplicationProxyConfig.build(applications: [app], socksPort: 12912,
                password: "test", bypassExecutables: ["/fixture/xray"], captureAll: all,
                locationPaths: followed ? [app.path] : [], claudePrivacy: enabled ? rule : nil)
            let inbounds = try XCTUnwrap(config["inbounds"] as? [[String: Any]])
            XCTAssertEqual(inbounds.count, !all && enabled ? 2 : 1)
            XCTAssertEqual(inbounds[0]["type"] as? String, "tun")
        }
        XCTAssertThrowsError(try ApplicationProxyConfig.build(applications: [app], socksPort: rule.port,
            password: "test", bypassExecutables: [], locationPaths: [app.path], claudePrivacy: rule))
    }

    func testHostProtectionSurvivesPluginRemovalWithoutClaimingLocationFollow() throws {
        let app = try ProxyApplication(url: URL(fileURLWithPath: "/System/Applications/Calculator.app"))
        let other = try ProxyApplication(url: URL(fileURLWithPath: "/usr/bin/curl"))
        let rule = try XCTUnwrap(ClaudePrivacyRule(path: app.path, port: 27654, uid: 501))
        func routes(_ list: [ProxyApplication], _ paths: Set<String>) -> ApplicationProxyConfig.ProcessRoutes {
            ApplicationProxyConfig.processRoutes(applications: list, bypassExecutables: [], captureAll: false,
                trafficApplications: [], locationPaths: paths, claudePrivacy: rule)
        }
        let noPlugin = routes([app, other], [])
        XCTAssertEqual(noPlugin.claudePrivacy, rule)
        XCTAssertTrue(noPlugin.locationPaths.isEmpty)
        XCTAssertTrue(noPlugin.locationPatterns.isEmpty)
        XCTAssertEqual(noPlugin.privateDestinationPatterns, [app.pathRegex])
        XCTAssertTrue(noPlugin.capturesDNS)
        let followsOther = routes([app, other], [other.path])
        XCTAssertEqual(followsOther.locationPaths, [other.path])
        XCTAssertEqual(followsOther.claudePrivacy, rule)
        XCTAssertEqual(Set(followsOther.privateDestinationPatterns), Set([app.pathRegex, other.pathRegex]))
        let removed = routes([other], [])
        XCTAssertNil(removed.claudePrivacy)
        XCTAssertFalse(removed.capturesDNS)
        XCTAssertTrue(removed.privateDestinationPatterns.isEmpty)
    }

    /// Claude Code runs from Claude's data folder and must leave through Claude's node.
    func testComponentsOutsideTheBundleUseTheNodeOfClaude() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        func bundle(_ name: String, id: String) throws -> ProxyApplication {
            let contents = dir.appendingPathComponent(name + ".app/Contents")
            let binary = contents.appendingPathComponent("MacOS/" + name)
            try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": id, "CFBundleExecutable": name],
                                               format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
            try Data().write(to: binary)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
            return try ProxyApplication(url: dir.appendingPathComponent(name + ".app"))
        }
        let claude = try bundle("Claude", id: ClaudePrivacyRule.bundleID)
        let other = try bundle("Other", id: "com.example.other")
        let data = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path + "/Library/Application Support/Claude"
        let component = data + "/claude-code/2.1.328/claude.app/Contents/MacOS/claude"
        func matches(_ patterns: [String], _ path: String) -> Bool {
            patterns.contains { path.range(of: $0, options: .regularExpression) == path.startIndex..<path.endIndex }
        }
        XCTAssertEqual(other.pathRegexes, [other.pathRegex])
        for metered in [false, true] {
            let identity = ApplicationTrafficIdentity(application: claude)
            let config = try ApplicationProxyConfig.build(applications: [claude, other], socksPort: 12912, password: "test",
                bypassExecutables: ["/fixture/xray"], trafficApplications: metered ? [identity] : [])
            let rules = try XCTUnwrap((config["route"] as? [String: Any])?["rules"] as? [[String: Any]])
            func outbound(_ path: String) -> String? {
                rules.first { matches($0["process_path_regex"] as? [String] ?? [], path) }?["outbound"] as? String
            }
            XCTAssertEqual(outbound(component), metered ? identity.user : "selected-apps")
            XCTAssertNil(outbound(data + "-copy/claude"))
        }
        let withoutClaude = ApplicationProxyConfig.processRoutes(applications: [other], bypassExecutables: [],
            captureAll: false, trafficApplications: [])
        XCTAssertFalse(withoutClaude.proxiesPublicTraffic(executable: component))
    }

    @MainActor
    func testQuitWaitsForExitAndNeverForcesIt() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("fixture")
        let ready = dir.appendingPathComponent("fixture.ready"), allow = dir.appendingPathComponent("fixture.allow")
        // Refuses to quit until the "saved" marker exists, and ends on its own if the test fails.
        try """
        #!/bin/sh
        trap '[ -e "$0.allow" ] && exit 0' TERM
        : > "$0.ready"
        i=0; while [ $i -lt 200 ]; do sleep 0.1; i=$((i+1)); done
        """.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        let app = try ProxyApplication(url: file)
        let launcher = ApplicationLauncher()
        try await launcher.launch(app, environment: nil)
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: ready.path) { try await Task.sleep(for: .milliseconds(30)) }
        do {
            try await launcher.quit(app, timeout: .milliseconds(600))
            XCTFail("应用拒绝退出时应报错")
        } catch is ApplicationProxyError {}
        XCTAssertNotEqual(launcher.status(path: app.path, environment: nil), .ready)
        XCTAssertTrue(FileManager.default.createFile(atPath: allow.path, contents: nil))
        try await launcher.quit(app)
        XCTAssertEqual(launcher.status(path: app.path, environment: nil), .ready)
    }

    @MainActor
    func testHostLaunchWithoutPluginPreservesEnvironmentAndHonorsCancellation() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("fixture")
        let receipt = dir.appendingPathComponent("fixture.txt")
        try """
        #!/bin/sh
        printf '%s/%s' "$TZ" "$LANGUAGE" > "$0.txt"
        """.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        let app = try ProxyApplication(url: file)
        let launcher = ApplicationLauncher()
        let cancelled = Task { @MainActor in try await launcher.launch(app, environment: nil) }
        cancelled.cancel()
        do { try await cancelled.value; XCTFail("取消后不应打开应用") } catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: receipt.path))
        try await launcher.launch(app, environment: nil)
        for _ in 0..<100 where launcher.status(path: app.path, environment: nil) != .ready {
            try await Task.sleep(for: .milliseconds(30))
        }
        let host = ProcessInfo.processInfo.environment
        XCTAssertEqual(try String(contentsOf: receipt, encoding: .utf8), (host["TZ"] ?? "") + "/" + (host["LANGUAGE"] ?? ""))
    }

    func testLocalTrafficCannotFallThroughToDirectOrTheBypassList() throws {
        let app = try ProxyApplication(url: URL(fileURLWithPath: "/System/Applications/Calculator.app"))
        let second = try ProxyApplication(url: URL(fileURLWithPath: "/usr/bin/curl"))
        let rule = try XCTUnwrap(ClaudePrivacyRule(path: app.path, port: 28901, uid: 501))
        for metered in [false, true] {
            let identity = ApplicationTrafficIdentity(application: app)
            let config = try ApplicationProxyConfig.build(applications: [app, second], socksPort: 12912,
                password: "test", bypassExecutables: ["/fixture/xray"], trafficApplications: metered ? [identity] : [],
                locationPaths: [app.path], claudePrivacy: rule)
            let inbounds = try XCTUnwrap(config["inbounds"] as? [[String: Any]])
            XCTAssertEqual(inbounds.last?["listen"] as? String, "127.0.0.1")
            XCTAssertEqual(inbounds.last?["listen_port"] as? Int, rule.port)
            let route = try XCTUnwrap(config["route"] as? [String: Any])
            let rules = try XCTUnwrap(route["rules"] as? [[String: Any]])
            let prefix = rules.prefix(while: { $0["inbound"] as? [String] == [ClaudePrivacyRule.inbound] })
            XCTAssertEqual(prefix.compactMap { $0["action"] as? String }, ["reject", "reject", "route", "reject"])
            XCTAssertEqual(prefix.first?["ip_is_private"] as? Bool, true)
            XCTAssertEqual(prefix.compactMap { $0["outbound"] as? String }, [metered ? identity.user : "selected-apps"])
            XCTAssertEqual(prefix[2]["port"] as? [Int], [443])
            XCTAssertEqual(route["final"] as? String, "direct")
            let dns = try XCTUnwrap(rules.firstIndex { $0["action"] as? String == "hijack-dns" })
            let udp = try XCTUnwrap(rules.firstIndex { $0["network"] as? String == "udp" })
            XCTAssertLessThan(dns, udp)
            XCTAssertEqual(rules[udp]["process_path_regex"] as? [String], [app.pathRegex])
            XCTAssertEqual(rules[udp]["action"] as? String, "reject")
        }
    }

    /// Set HOPWORLD_TEST_SING_BOX to the local core under test.
    /// No administrator privileges, public network access or real TUN are used.
    func testSingBoxAcceptsProductionRulesAndRoutesOnlyToFixtureNode() async throws {
        guard let path = ProcessInfo.processInfo.environment["HOPWORLD_TEST_SING_BOX"] else {
            throw XCTSkip("设置 HOPWORLD_TEST_SING_BOX 运行真实回环测试")
        }
        let binary = URL(fileURLWithPath: path)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("claude-test-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let app = try ProxyApplication(url: URL(fileURLWithPath: "/System/Applications/Calculator.app"))
        let ports = try LocalTestPorts(count: 2)
        let (node, service) = (ports.ports[0], ports.ports[1])
        let rule = try XCTUnwrap(ClaudePrivacyRule(path: app.path, port: Int.random(in: ClaudePrivacyRule.ports), uid: 501))
        let identity = ApplicationTrafficIdentity(application: app)
        var config = try ApplicationProxyConfig.build(applications: [app], socksPort: node,
            password: "fixture", bypassExecutables: [binary.path], trafficApplications: [identity],
            locationPaths: [], claudePrivacy: rule)
        let file = dir.appendingPathComponent("test.json")
        try XrayConfigBuilder.writeJSON(config, to: file)
        let checked = try await ProcessRunner.run(executable: binary, arguments: ["check", "-c", file.path], timeout: 5)
        XCTAssertEqual(checked.status, 0, String(decoding: checked.output, as: UTF8.self))
        // Replace only TUN with a password-authenticated SOCKS server and a loopback
        // HTTP fixture. A successful response requires the metered username.
        let inbounds = try XCTUnwrap(config["inbounds"] as? [[String: Any]])
        config["inbounds"] = [inbounds[1],
            ["type": "socks", "tag": "mock", "listen": "127.0.0.1", "listen_port": node,
             "users": [["username": identity.user, "password": "fixture"]]]]
        var route = try XCTUnwrap(config["route"] as? [String: Any])
        var rules = try XCTUnwrap(route["rules"] as? [[String: Any]])
        rules.insert(["inbound": ["mock"], "action": "route", "outbound": "direct",
                      "override_address": "127.0.0.1", "override_port": service], at: 0)
        route["rules"] = rules
        config["route"] = route
        try XrayConfigBuilder.writeJSON(config, to: file)
        try "fixture-only".write(to: dir.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        ports.release()
        // Keep each Process and its run loop on one worker, even when the test
        // resumes on a different thread after awaiting a request.
        let web = Task {
            try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/python3"),
                arguments: ["-m", "http.server", String(service), "--bind", "127.0.0.1", "--directory", dir.path], timeout: 20)
        }
        let core = Task {
            try await ProcessRunner.run(executable: binary, arguments: ["run", "-c", file.path], timeout: 20)
        }
        defer { core.cancel(); web.cancel() }
        func fetch(_ host: String) async throws -> String {
            let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/curl"),
                arguments: ["-q", "-fsS", "--max-time", "2", "--noproxy", "", "--proxy", rule.endpoint,
                            "--proxytunnel", "http://\(host)/"], timeout: 3)
            return String(decoding: result.output, as: UTF8.self)
        }
        var answer = ""
        for _ in 0..<6 where answer != "fixture-only" {
            try await Task.sleep(for: .milliseconds(120))
            answer = try await fetch("probe.invalid:443")
        }
        for host in ["127.0.0.1:443", "[::1]:443", "10.1.2.3:443", "test.local:443", "probe.invalid:80"] {
            let blocked = try await fetch(host)
            XCTAssertNotEqual(blocked, "fixture-only", host)
        }
        core.cancel()
        let result = try await core.value
        let log = String(decoding: result.output.suffix(1600), as: UTF8.self)
        XCTAssertTrue(result.cancelled, log)
        XCTAssertEqual(answer, "fixture-only", log)
        let stopped = try await fetch("probe.invalid:443")
        XCTAssertNotEqual(stopped, "fixture-only")
        web.cancel()
        _ = try await web.value
    }
}
