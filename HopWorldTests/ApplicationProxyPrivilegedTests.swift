import XCTest
import Darwin

/// Opt-in smoke test. It routes ONLY one documentation-only IP /32, never the
/// default route or DNS. Requires the normal macOS administrator consent UI.
@MainActor
final class ApplicationProxyPrivilegedTests: XCTestCase {
    func testRealTUNMatchesSelectedProcessAndRestoresRoute() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["HOPWORLD_PRIVILEGED_TUN_TEST"] == "1",
              let core = env["HOPWORLD_TEST_SING_BOX"], let helper = env["HOPWORLD_TEST_TUN_SUPERVISOR"] else {
            throw XCTSkip("真实 TUN 测试需要显式设置 HOPWORLD_PRIVILEGED_TUN_TEST=1 并批准系统管理员弹窗")
        }
        guard FileManager.default.isExecutableFile(atPath: core), FileManager.default.isExecutableFile(atPath: helper) else {
            return XCTFail("缺少测试用 sing-box 或 TUN 监护程序")
        }
        let session = FileManager.default.temporaryDirectory.appendingPathComponent("tun-live-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: session) }
        try await ApplicationProxyTests.verifyIndependentRoutes(in: session, supervisor: URL(fileURLWithPath: helper))
    }

    /// Keep the production process rules and both authenticated outbounds. Never let
    /// an unrecognized process send the fixture request to a real network.
    static func scopedConfiguration(_ config: [String: Any]) throws -> [String: Any] {
        var scoped = config
        guard config["dns"] == nil,
              var inbounds = config["inbounds"] as? [[String: Any]], inbounds.count == 1,
              inbounds[0]["type"] as? String == "tun", inbounds[0]["dns_mode"] as? String == "disabled",
              var route = config["route"] as? [String: Any], var rules = route["rules"] as? [[String: Any]] else {
            throw ApplicationProxyError.invalid("仅允许单个关闭 DNS 接管的测试 TUN")
        }
        inbounds[0]["address"] = ["172.31.255.1/30"]
        inbounds[0]["route_address"] = ["203.0.113.7/32"]
        scoped["inbounds"] = inbounds
        rules.append(["action": "reject"])
        route["rules"] = rules
        scoped["route"] = route
        return scoped
    }

    static func withRealTUN(in session: URL, core: URL, supervisor: URL, config: URL,
                            verify: @MainActor () async throws -> Void) async throws {
        let before = try await route()
        guard !before.contains("utun"), !FileManager.default.fileExists(atPath: TunHelperChannel.socketPath) else {
            throw XCTSkip("已有 VPN 或 HopWorld 接管正在使用，保留当前连接并跳过管理员测试")
        }
        let leaseURL = session.appendingPathComponent("lease")
        let statusURL = session.appendingPathComponent("status")
        for file in [leaseURL, statusURL] {
            XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: Data("fixture".utf8), attributes: [.posixPermissions: 0o600]))
        }
        let lease = try FileHandle(forUpdating: leaseURL)
        let heartbeat = Task {
            while !Task.isCancelled {
                var pulse = DispatchTime.now().uptimeNanoseconds
                _ = withUnsafeBytes(of: &pulse) { pwrite(lease.fileDescriptor, $0.baseAddress, $0.count, 0) }
                do { try await Task.sleep(nanoseconds: 300_000_000) } catch { return }
            }
        }
        var caught: Error?
        do {
            let script = try TunAuthorizationCommand.make(binary: core, supervisor: supervisor,
                config: config, lease: leaseURL, status: statusURL, uid: getuid())
            let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/osascript"),
                                                    arguments: ["-e", script], timeout: 120)
            if let data = try? Data(contentsOf: statusURL),
               let state = try? JSONDecoder().decode(TunSessionStatus.self, from: data),
               ["failed", "stopped"].contains(state.state) {
                throw ApplicationProxyError.failed(state.message)
            }
            guard result.status == 0, !result.timedOut else {
                throw ApplicationProxyError.failed("管理员授权未完成（超时=\(result.timedOut)，退出码=\(result.status)）：" + String(decoding: result.output, as: UTF8.self))
            }
            var running = false
            for _ in 0..<200 {
                if let data = try? Data(contentsOf: statusURL), let state = try? JSONDecoder().decode(TunSessionStatus.self, from: data) {
                    if state.state == "running" { running = true; break }
                    if state.state == "failed" { throw ApplicationProxyError.failed(state.message) }
                }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            guard running else { throw ApplicationProxyError.failed("测试 TUN 未启动") }
            let during = try await route()
            guard during.contains("utun"), during != before else { throw ApplicationProxyError.failed("测试地址未进入 TUN") }
            try await verify()
            // Same binary under a DIFFERENT path must not match either selected process.
            let unselectedBinary = session.appendingPathComponent("unselected-curl")
            try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/curl"), to: unselectedBinary)
            let sanity = try await ProcessRunner.run(executable: unselectedBinary, arguments: ["-q", "--version"], timeout: 3)
            XCTAssertEqual(sanity.status, 0, "未入选的可执行文件必须能独立启动")
            let unselected = try await ProcessRunner.run(executable: unselectedBinary,
                arguments: ["-q", "--noproxy", "*", "-fsS", "--max-time", "2", "http://203.0.113.7/fixture"], timeout: 3)
            XCTAssertNotEqual(unselected.status, 0)
        } catch { caught = error }
        heartbeat.cancel()
        try? FileManager.default.removeItem(at: leaseURL)
        try? lease.close()
        var ended = false
        for _ in 0..<70 {
            if let data = try? Data(contentsOf: statusURL), let state = try? JSONDecoder().decode(TunSessionStatus.self, from: data),
               state.state == "stopped" || state.state == "failed" { ended = true; break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let after = try await route()
        XCTAssertEqual(after, before, "测试结束后目的路由应恢复")
        if caught == nil { XCTAssertTrue(ended, "监护程序应确认停止") }
        if let caught { throw caught }
    }

    private static func route() async throws -> String {
        let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/sbin/route"),
                                                arguments: ["-n", "get", "203.0.113.7"], timeout: 3)
        guard result.status == 0, !result.timedOut else { throw ApplicationProxyError.failed("无法检查测试地址的路由") }
        return String(decoding: result.output, as: UTF8.self).components(separatedBy: .newlines)
            .filter { $0.contains("interface:") || $0.contains("gateway:") }.joined(separator: "\n")
    }
}
