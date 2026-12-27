import XCTest
import Darwin

final class ApplicationProxyTests: XCTestCase {
    func testTunProcessCountsAreBoundedPrivateAndSessionScoped() throws {
        let observer = TunProcessObserver()
        let log = "INFO[0001] [123 0ms] router: found process path: /private/fixture-secret, user: private-name\r\n"
            + "INFO[0001] [124 0ms] router: failed to search process: process not found\n"
            + "INFO[0001] [125 1ms] router: found user id: 501\n"
            + "INFO[0001] [126 2ms] router: found user: another-private-name\n"
            + "INFO[0001] [127 2ms] outbound/socks[test]: outbound connection to test.invalid:443\n"
        for byte in log.utf8 { observer.consume([byte][...]) }
        XCTAssertEqual(observer.snapshot, .init(identified: 1, unidentified: 3))
        // A very long, unrelated line must not swallow any of the following events.
        observer.consume(Array(repeating: 122, count: 80_000)[...])
        observer.consume(Array(("] router: found process path: /ignored\n" + log).utf8)[...])
        XCTAssertEqual(observer.snapshot, .init(identified: 2, unidentified: 6))
        let current = TunSessionStatus(state: "running", message: "", processCounts: observer.snapshot)
        let encoded = try JSONEncoder().encode(current)
        XCTAssertLessThan(encoded.count, 512)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("private"))
        XCTAssertEqual(try JSONDecoder().decode(TunSessionStatus.self, from: encoded).processCounts, observer.snapshot)
        let old = Data(#"{"state":"running","message":"","updatedAt":0}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(TunSessionStatus.self, from: old).processCounts)
        XCTAssertEqual(TunProcessObserver().snapshot, .init())
    }

    @MainActor
    func testDisconnectClearsLookupCountsWithoutAHelper() async {
        let manager = ApplicationProxyManager()
        manager.processMonitor.update(.init(identified: 3, unidentified: 1))
        let stopped = await manager.stop()
        XCTAssertTrue(stopped)
        XCTAssertNil(manager.processMonitor.counts)
    }

    /// Exercise the real supervisor's diagnostics without opening a utun or
    /// contacting the public network. The test checks reporting, not capture.
    func testRealCoreReportsProcessLookupsWithoutChangingRoutes() async throws {
        let cached = SingBoxBridgeBinary.installedURL(version: SingBoxInstaller.selectedVersion)
        let sing = ProcessInfo.processInfo.environment["HOPWORLD_TEST_SING_BOX"].map { URL(fileURLWithPath: $0) } ?? cached
        guard FileManager.default.isExecutableFile(atPath: sing.path) else { throw XCTSkip("缺少本地 sing-box") }
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (leaseURL, statusURL) = try controlFiles(directory)
        let lease = try TunControlFile(path: leaseURL.path, uid: getuid(), writable: false)
        let status = try TunControlFile(path: statusURL.path, uid: getuid(), writable: true)
        let ports = try LocalTestPorts(count: 1)
        let port = ports.ports[0]
        let file = directory.appendingPathComponent("observe.json")
        let config: [String: Any] = [
            "log": ["level": "info", "timestamp": false],
            "inbounds": [["type": "http", "tag": "observe", "listen": "127.0.0.1", "listen_port": port]],
            "route": ["rules": [
                ["process_path_regex": ["^/usr/bin/curl$"], "action": "reject"],
                ["action": "reject"]
            ]]
        ]
        try XrayConfigBuilder.writeJSON(config, to: file)
        let supervisor = TunSupervisor()
        ports.release()
        let task = Task.detached {
            try supervisor.run(executable: sing, arguments: ["run", "-c", file.path],
                               lease: lease, status: status, startupTimeout: 4)
        }
        func waitForCounts(afterRequests: Bool) async throws -> TunProcessCounts {
            for _ in 0..<60 {
                if let data = try? Data(contentsOf: statusURL),
                   let state = try? JSONDecoder().decode(TunSessionStatus.self, from: data) {
                    if state.state == "failed" { throw ApplicationProxyError.failed(state.message) }
                    if let counts = state.processCounts, state.state == "running",
                       !afterRequests || counts.identified + counts.unidentified >= 2 { return counts }
                }
                try await Task.sleep(for: .milliseconds(80))
            }
            throw ApplicationProxyError.failed("未收到内核进程识别计数")
        }
        do {
            let initial = try await waitForCounts(afterRequests: false)
            XCTAssertEqual(initial, .init())
            for _ in 0..<2 {
                let rejected = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/curl"),
                    arguments: ["-q", "-fsS", "--max-time", "2", "--noproxy", "", "--proxy", "http://127.0.0.1:\(port)",
                                "https://fixture.invalid/"], timeout: 3)
                XCTAssertNotEqual(rejected.status, 0)
                XCTAssertFalse(rejected.timedOut)
            }
            let latest = try await waitForCounts(afterRequests: true)
            print("TUN lookup observation: identified=\(latest.identified) unidentified=\(latest.unidentified)")
            XCTAssertEqual(latest.identified + latest.unidentified, 2)
            try await Task.sleep(for: .milliseconds(650))
            let unchanged = try await waitForCounts(afterRequests: true)
            XCTAssertEqual(unchanged, latest)
        } catch {
            supervisor.requestStop()
            _ = try? await task.value
            throw error
        }
        supervisor.requestStop()
        let terminal = try await task.value
        XCTAssertEqual(terminal.state, "stopped")
    }

    func testApplicationIndicatorSeparatesHealthFromTrafficAndRejectsStaleEvidence() {
        var status = ApplicationNodeStatus(nodeID: UUID(), started: .now)
        func light(_ network: Bool = true, _ connection: ConnectionStatus = .connected,
                   captured: Bool = true) -> ApplicationIndicator.Light {
            ApplicationIndicator.resolve(network: network, connection: connection, cleanupFailed: false,
                                         captured: captured, status: status).light
        }
        XCTAssertEqual(light(), .yellow)
        status.latency = 12
        XCTAssertEqual(light(), .yellow)
        let raw = status.recordApplicationTraffic(.init(uploadBytes: 10), at: .now, includesLaunchCheck: true)
        XCTAssertEqual(raw.upload, 10)
        XCTAssertEqual(status.applicationTraffic?.upload, 0)
        XCTAssertEqual(light(), .yellow)
        _ = status.recordApplicationTraffic(.init(uploadBytes: 12), at: .now)
        XCTAssertEqual(status.applicationTraffic?.upload, 2)
        XCTAssertEqual(light(), .green)
        XCTAssertEqual(ApplicationIndicator.resolve(network: true, connection: .connected, cleanupFailed: false,
                                                    captured: true, status: status, directTraffic: true).text, "请重新打开")
        XCTAssertTrue(ApplicationDirectTraffic.isDirectPublicFlow(local: "192.168.0.105", remote: "104.18.18.125"))
        XCTAssertTrue(ApplicationDirectTraffic.isDirectPublicFlow(local: "2408:8256:d088:de17::1", remote: "2606:4700::6812:137d"))
        XCTAssertFalse(ApplicationDirectTraffic.isDirectPublicFlow(local: "172.31.255.1", remote: "198.19.0.14"))
        XCTAssertFalse(ApplicationDirectTraffic.isDirectPublicFlow(local: "fdfe:dcba:9876::1", remote: "2606:4700::1"))
        XCTAssertFalse(ApplicationDirectTraffic.isDirectPublicFlow(local: "192.168.0.105", remote: "192.168.0.1"))
        XCTAssertEqual(light(false), .gray)
        XCTAssertEqual(light(true, .disconnected), .gray)
        XCTAssertEqual(light(true, .connecting), .yellow)
        XCTAssertEqual(light(captured: false), .gray)
        status.failureSince = Date()
        XCTAssertEqual(light(), .red)
        status.phase = .switching
        XCTAssertEqual(light(), .blue)
        status.phase = .paused
        XCTAssertEqual(light(), .red)
        status.phase = .verifying
        XCTAssertEqual(light(), .yellow)
        status.phase = .waiting
        status.exitIP = "192.0.2.1"
        status.exitCountryCode = "JP"
        status.invalidateMeasurements()
        XCTAssertNil(status.exitIP)
        XCTAssertNil(status.exitCountryCode)
        XCTAssertNil(status.latency)
        XCTAssertNil(status.failureSince)
        status.latency = 9
        XCTAssertEqual(status.recordApplicationTraffic(.init(uploadBytes: 24), at: .now).upload, 12)
        XCTAssertEqual(light(), .yellow)
        _ = status.recordApplicationTraffic(.init(uploadBytes: 25), at: .now)
        XCTAssertEqual(light(), .green)
    }

    @MainActor
    func testMainApplicationEvidenceIsScopedToUserAndNetwork() async throws {
        let safari = try ProxyApplication(url: URL(fileURLWithPath: "/Applications/Safari.app"))
        let curl = try ProxyApplication(url: URL(fileURLWithPath: "/usr/bin/curl"))
        var settings = AppSettings()
        settings.connectionCaptureMode = .applications
        settings.proxyApplications = [safari, curl]
        let users = ApplicationTrafficIdentity.identities(configured: settings.proxyApplications, running: [], processes: [])
        let routes = ApplicationNodeRoutes()
        try routes.prepare(settings: settings, identities: users, binary: URL(fileURLWithPath: "/usr/bin/false"))
        let main = UUID()
        routes.activate(mainNode: main)
        let epoch = routes.egressEpoch
        XCTAssertEqual(routes.sharedStatuses[safari.path]?.nodeID, main)
        routes.recordMainLatency(18, epoch: epoch, host: "probe.example")
        routes.recordMainTraffic(.init(uploadBytes: 500), epoch: epoch)
        XCTAssertNil(routes.sharedStatuses[safari.path]?.lastTrafficAt)
        func record(_ count: Int64, epoch: Int) {
            routes.recordMainTraffic(.init(applications: [ApplicationTrafficIdentity.systemWebUser: .init(upload: count)]),
                                     epoch: epoch)
        }
        record(80, epoch: epoch)
        XCTAssertNotNil(routes.sharedStatuses[safari.path]?.lastTrafficAt)
        XCTAssertNil(routes.sharedStatuses[curl.path]?.lastTrafficAt)
        XCTAssertEqual(routes.sharedStatuses[curl.path]?.testedHost, "probe.example")
        routes.recordMainLatency(nil, epoch: epoch)
        XCTAssertNotNil(routes.sharedStatuses[safari.path]?.failureSince)
        routes.invalidateEgress()
        routes.recordMainLatency(12, epoch: epoch)
        record(160, epoch: epoch)
        XCTAssertNil(routes.sharedStatuses[safari.path]?.latency)
        XCTAssertNil(routes.sharedStatuses[safari.path]?.lastTrafficAt)
        XCTAssertEqual(routes.sharedStatuses[safari.path]?.applicationTraffic?.upload, 80)
        record(170, epoch: routes.egressEpoch)
        XCTAssertNil(routes.sharedStatuses[safari.path]?.lastTrafficAt)
        record(180, epoch: routes.egressEpoch)
        XCTAssertNotNil(routes.sharedStatuses[safari.path]?.lastTrafficAt)
        await routes.stop()
        XCTAssertTrue(routes.sharedStatuses.isEmpty)
    }

    func testIndependentOutageRequiresRepeatedFailureAndResetsOnSuccess() {
        var status = ApplicationNodeStatus()
        let start = Date()
        let failure = AppProbeResult(target: .claude, status: .failed, latencyMs: nil, testedAt: start)
        let ok = AppProbeResult(target: .claude, status: .ok, latencyMs: 90, testedAt: start)
        XCTAssertFalse(status.observe(failure, now: start, timeout: 10))
        XCTAssertFalse(status.observe(failure, now: start.addingTimeInterval(29), timeout: 10))
        XCTAssertFalse(status.observe(.placeholder(.claude), now: start.addingTimeInterval(30), timeout: 10))
        XCTAssertTrue(status.observe(failure, now: start.addingTimeInterval(31), timeout: 10))
        XCTAssertFalse(status.observe(ok, now: start.addingTimeInterval(32), timeout: 10))
        XCTAssertNil(status.failureSince)
        XCTAssertEqual(status.latency, 90)
        XCTAssertFalse(status.observe(failure, now: start.addingTimeInterval(40), timeout: 60))
        XCTAssertFalse(status.observe(failure, now: start.addingTimeInterval(80), timeout: 60))
        XCTAssertTrue(status.observe(failure, now: start.addingTimeInterval(100), timeout: 60))
    }

    func testIndependentApplicationMeasurementsRankAndPersistByTarget() throws {
        var settings = AppSettings()
        var a = ProxyNode(name: "A", protocolType: .socks5, server: "127.0.0.1", port: 1080)
        var b = ProxyNode(name: "B", protocolType: .socks5, server: "127.0.0.1", port: 1081)
        let now = Date()
        a.lastTestStatus = .fast
        b.lastTestStatus = .fast
        a.lastLatency = 90
        b.lastLatency = 80
        a.exitMetadata = .init(ip: "192.0.2.1", countryCode: "US")
        b.exitMetadata = .init(ip: "192.0.2.2", countryCode: "JP")
        let policy = ApplicationNodePolicy(selection: .automatic)
        func sample(_ first: Int?, _ second: Int?) -> AppProbeSummary {
            .init(results: [
                .init(target: .chatgpt, status: first == nil ? .failed : .ok, latencyMs: first, testedAt: now),
                .init(target: .claude, status: second == nil ? .failed : .ok, latencyMs: second, testedAt: now)
            ])
        }
        for _ in 0..<11 { sample(200, 10).store(on: &a, at: now) }
        sample(25, 40).store(on: &b, at: now)
        XCTAssertEqual(a.appProbeHistory?["Claude"]?.count, 10)
        XCTAssertEqual(a.lastAppProbeLatency, 10)
        XCTAssertEqual(policy.candidates(in: [a, b], target: .chatgpt, settings: settings).map(\.id), [b.id, a.id])
        XCTAssertEqual(policy.candidates(in: [a, b], target: .claude, settings: settings).map(\.id), [a.id, b.id])
        var regional = policy
        regional.included = ["JP", "US"]
        regional.excluded = ["JP"]
        XCTAssertEqual(regional.candidates(in: [a, b], target: .chatgpt, settings: settings).map(\.id), [a.id])
        sample(nil, 18).store(on: &a, at: now)
        XCTAssertEqual(a.appProbeHistory?["ChatGPT"]?.filter { $0 }.count, 9)
        XCTAssertNil(a.appProbeLatencies?["ChatGPT"])
        XCTAssertEqual(policy.candidates(in: [a, b], target: .chatgpt, settings: settings).map(\.id), [b.id])
        let copy = try JSONDecoder().decode(ProxyNode.self, from: JSONEncoder().encode(a))
        XCTAssertEqual(copy.appProbeLatencies, a.appProbeLatencies)
        XCTAssertEqual(copy.appProbeHistory, a.appProbeHistory)
        settings.temporarilyBlockedNodeIDs = [b.id]
        XCTAssertTrue(policy.candidates(in: [a, b], target: .chatgpt, settings: settings).isEmpty)
        let pinned = ApplicationNodePolicy(selection: .fixed(b.id))
        XCTAssertTrue(pinned.candidates(in: [a, b], target: nil, settings: settings).isEmpty)
        settings.temporarilyBlockedNodeIDs = nil
        b.appProbeLatencies = nil
        XCTAssertTrue(policy.candidates(in: [b], target: .chatgpt, settings: settings).isEmpty)
        XCTAssertEqual(pinned.candidates(in: [a, b], target: nil, settings: settings).first?.id, b.id)
        settings.applicationNodePolicies = ["/fixture": pinned, "/second": regional]
        let restored = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(restored.applicationPolicy("/fixture"), pinned)
        XCTAssertEqual(restored.applicationPolicy("/second"), regional)
        XCTAssertEqual(restored.applicationPolicy("/missing").selection, .main)
        XCTAssertFalse(restored.hasIndependentApplications)
    }

    private func measuredApplicationNode(at date: Date, port: Int = 1080, latency: Int = 100) -> ProxyNode {
        var node = ProxyNode(name: "Fixture", protocolType: .socks5, server: "proxy.invalid", port: port,
                             subscriptionID: UUID(), lastLatency: 80, lastTestDate: date, lastTestStatus: .fast)
        node.exitMetadata = .init(ip: "192.0.2.1", countryCode: "US")
        AppProbeSummary(results: [
            .init(target: .chatgpt, status: .ok, latencyMs: latency, testedAt: date),
            .init(target: .claude, status: .ok, latencyMs: 70, testedAt: date)
        ]).store(on: &node, at: date)
        return node
    }

    func testIndependentRankingKeepsValidBackupUntilExpiryAndLeavesFixedRoutesAlone() {
        let measured = Date(timeIntervalSince1970: 1_700_000_000)
        var settings = AppSettings()
        settings.testResultTTLMinutes = 5
        let policy = ApplicationNodePolicy(selection: .automatic)
        let first = measuredApplicationNode(at: measured, latency: 10)
        let backup = measuredApplicationNode(at: measured.addingTimeInterval(120), port: 1081)
        var undated = measuredApplicationNode(at: measured, port: 1082, latency: 1)
        undated.lastAppProbeDate = nil
        func ranked(_ seconds: TimeInterval) -> [UUID] {
            policy.candidates(in: [backup, undated, first], target: .chatgpt, settings: settings,
                              now: measured.addingTimeInterval(seconds)).map(\.id)
        }
        XCTAssertEqual(ranked(299), [first.id, backup.id])
        XCTAssertEqual(ranked(300), [backup.id])
        XCTAssertTrue(ranked(420).isEmpty)
        let fixed = ApplicationNodePolicy(selection: .fixed(first.id))
        XCTAssertEqual(fixed.candidates(in: [first], target: nil, settings: settings,
                                        now: measured.addingTimeInterval(420)).first?.id, first.id)
    }

    func testIndependentLiveProbeOnlyUpdatesItsTargetAndNewestMeasurementWins() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        var settings = AppSettings()
        settings.testResultTTLMinutes = 5
        let policy = ApplicationNodePolicy(selection: .automatic)
        var node = measuredApplicationNode(at: now.addingTimeInterval(-280))
        let other = measuredApplicationNode(at: now, port: 1081, latency: 50)
        let targetID = AppProbeTarget.chatgpt.id
        func ranked(_ target: AppProbeTarget, after seconds: TimeInterval) -> [ProxyNode] {
            policy.candidates(in: [node, other], target: target, settings: settings,
                              now: now.addingTimeInterval(seconds))
        }
        XCTAssertEqual(ranked(.chatgpt, after: 0).first?.id, other.id)
        node.recordIndependentProbe(for: targetID, latency: 25, at: now)
        let winner = ranked(.chatgpt, after: 1).first
        XCTAssertEqual(winner?.id, node.id)
        XCTAssertEqual(winner?.appProbeLatencies?[targetID], 25)
        XCTAssertEqual(winner?.lastAppProbeDate, now)
        XCTAssertEqual(node.appProbeLatencies?[targetID], 100)
        XCTAssertEqual(node.lastAppProbeDate, now.addingTimeInterval(-280))
        XCTAssertEqual(ranked(.claude, after: 20).map(\.id), [other.id])

        let failure = now.addingTimeInterval(3)
        node.recordIndependentProbe(for: targetID, latency: nil, at: failure)
        node.recordIndependentProbe(for: targetID, latency: 5, at: now.addingTimeInterval(2))
        XCTAssertEqual(ranked(.chatgpt, after: 4).map(\.id), [other.id])
        XCTAssertEqual(ranked(.claude, after: 4).count, 2)
        let retest = now.addingTimeInterval(5)
        AppProbeSummary(results: [
            .init(target: .chatgpt, status: .ok, latencyMs: 35, testedAt: retest)
        ]).store(on: &node, at: retest)
        XCTAssertEqual(ranked(.chatgpt, after: 6).first?.appProbeLatencies?[targetID], 35)
        XCTAssertEqual(ranked(.chatgpt, after: 6).first?.lastAppProbeDate, retest)
    }

    func testIndependentSuccessRestoresOnlyThatTargetAfterFailedBatch() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let settings = AppSettings()
        let policy = ApplicationNodePolicy(selection: .automatic)
        var node = measuredApplicationNode(at: now.addingTimeInterval(-10))
        let failed = now.addingTimeInterval(-5)
        AppProbeSummary(results: [AppProbeTarget.chatgpt, .claude].map {
            .init(target: $0, status: .failed, latencyMs: nil, testedAt: failed)
        }).store(on: &node, at: failed)
        XCTAssertTrue(policy.canMeasure(node, settings: settings, checkClaude: false))
        XCTAssertTrue(policy.candidates(in: [node], target: .chatgpt, settings: settings, now: now).isEmpty)
        node.recordIndependentProbe(for: AppProbeTarget.chatgpt.id, latency: 15, at: now)
        XCTAssertEqual(policy.candidates(in: [node], target: .chatgpt, settings: settings, now: now).first?.id, node.id)
        XCTAssertTrue(policy.candidates(in: [node], target: .claude, settings: settings, now: now).isEmpty)
        XCTAssertFalse(node.hasAppProbeSuccess)
    }

    func testIndependentLiveProbeCannotOverrideRegionOrNodeRestrictions() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        var node = measuredApplicationNode(at: now.addingTimeInterval(-1))
        node.recordIndependentProbe(for: AppProbeTarget.chatgpt.id, latency: 10, at: now)
        var policy = ApplicationNodePolicy(selection: .automatic, included: ["US"])
        var settings = AppSettings()
        func eligible() -> Bool {
            !policy.candidates(in: [node], target: .chatgpt, settings: settings, now: now).isEmpty
        }
        XCTAssertTrue(eligible())
        policy.excluded = ["US"]
        XCTAssertFalse(eligible())
        policy.excluded = []
        settings.temporarilyBlockedNodeIDs = [node.id]
        XCTAssertFalse(eligible())
        settings.temporarilyBlockedNodeIDs = nil
        node.pendingRemoval = true
        XCTAssertFalse(eligible())
        node.pendingRemoval = false
        node.enabled = false
        XCTAssertFalse(eligible())
        node.enabled = true
        node.lastTestStatus = .unavailable
        XCTAssertFalse(eligible())
        node.lastTestStatus = .fast
        settings.favoritePreference = .favoritesOnly
        XCTAssertFalse(eligible())
        node.isFavorite = true
        XCTAssertTrue(eligible())
        node.countryCode = "US"
        node.exitMetadata = .init(ip: "192.0.2.2", countryCode: "JP")
        XCTAssertFalse(eligible())
        node.exitMetadata = nil
        XCTAssertFalse(eligible())
    }

    func testIndependentMeasurementsSurviveUnchangedSubscriptionButNotPortRotation() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let settings = AppSettings()
        let policy = ApplicationNodePolicy(selection: .automatic)
        let id = AppProbeTarget.chatgpt.id
        var node = measuredApplicationNode(at: now.addingTimeInterval(-20))
        let source = try XCTUnwrap(node.subscriptionID)
        node.recordIndependentProbe(for: id, latency: 30, at: now.addingTimeInterval(-10))
        func refresh(port: Int) throws -> ProxyNode {
            let incoming = ProxyNode(name: node.name, protocolType: .socks5, server: node.server,
                                     port: port, subscriptionID: source)
            let plan = SubscriptionMerger.buildPlan(mode: .smartMerge, oldNodes: [node], newNodes: [incoming],
                                                    missingLimit: 3, mergeByName: true)
            XCTAssertEqual(plan.resultingNodes.count, 1)
            return try XCTUnwrap(plan.resultingNodes.first)
        }
        func latency(_ candidate: ProxyNode) -> Int? {
            policy.candidates(in: [candidate], target: .chatgpt, settings: settings,
                              now: now).first?.appProbeLatencies?[id]
        }
        let unchanged = try refresh(port: node.port)
        XCTAssertEqual(latency(unchanged), 30)
        var latest = node
        latest.recordIndependentProbe(for: id, latency: 15, at: now)
        let committed = try XCTUnwrap(SubscriptionMerger.commitRefresh(
            subscriptionID: source, baseline: [node], proposed: [unchanged], current: [latest]))
        XCTAssertEqual(latency(try XCTUnwrap(committed.first)), 15)
        var rotated = try refresh(port: node.port + 1)
        XCTAssertEqual(rotated.id, node.id)
        XCTAssertNil(latency(rotated))
        // A new successful speed test alone must not restore the old port's application score.
        rotated.lastTestStatus = .fast
        rotated.lastLatency = 70
        rotated.lastTestDate = now
        rotated.exitMetadata = node.exitMetadata
        XCTAssertNil(latency(rotated))
    }

    func testClaudeAutomaticRegionsFollowMeasuredIPInsteadOfNameForPreferredAndBackup() throws {
        var settings = AppSettings()
        let app = try JSONDecoder().decode(ProxyApplication.self, from:
            Data(#"{"path":"/Applications/Claude.app","name":"Claude","isBundle":true}"#.utf8))
        settings.proxyApplications = [app]
        let target = AppProbeTarget.application(path: app.path, name: app.name, url: URL(string: "https://claude.ai"))
        let other = AppProbeTarget.application(path: "/Applications/Other.app", name: "Claude", url: URL(string: "https://claude.ai"))
        func sample(_ name: String, _ code: String?, _ latency: Int) -> ProxyNode {
            var node = ProxyNode(name: name, protocolType: .socks5, server: "tokyo.example", port: 1080)
            CountryResolver.applyNameHeuristics(to: &node)
            node.lastTestStatus = .fast
            node.lastLatency = 35
            node.exitMetadata = NodeExitMetadata(ip: "192.0.2.\(latency)", countryCode: code)
            AppProbeSummary(results: [target, other, .claude].map {
                .init(target: $0, status: .ok, latencyMs: latency, testedAt: Date())
            }).store(on: &node, at: Date())
            return node
        }
        let hk = sample("美国 US", "HK", 1)
        let sg = sample("香港 HK", " sg ", 10)
        let tw = sample("俄罗斯 RU", "TW", 20)
        let unknown = sample("日本 JP", nil, 2)
        var invalid = sample("新加坡 SG", "SG", 3)
        invalid.exitMetadata?.ip = "not-an-ip"
        let nodes = [hk, unknown, invalid, tw, sg]
        XCTAssertEqual(hk.countryCode, "US")
        XCTAssertEqual(sg.countryCode, "HK")
        var policy = ApplicationNodePolicy(selection: .automatic)
        func ranked(_ target: AppProbeTarget) -> [UUID] {
            policy.candidates(in: nodes, target: target, settings: settings).map(\.id)
        }
        XCTAssertEqual(ranked(target), [sg.id, tw.id])
        XCTAssertEqual(ranked(.claude), [sg.id, tw.id])
        XCTAssertEqual(ranked(other).first, hk.id)
        policy.included = ["HK", "TW"]
        XCTAssertEqual(ranked(target), [tw.id])
        policy.excluded = ["TW"]
        XCTAssertTrue(ranked(target).isEmpty)
        policy.excluded.removeAll()
        XCTAssertEqual(ranked(target), [tw.id])
        policy = try JSONDecoder().decode(ApplicationNodePolicy.self, from: JSONEncoder().encode(policy))
        XCTAssertEqual(ranked(target), [tw.id])
        policy.selection = .fixed(hk.id)
        XCTAssertTrue(ranked(target).isEmpty)
        XCTAssertTrue(policy.candidates(in: nodes, target: nil, settings: settings, application: app).isEmpty)
        XCTAssertEqual(ranked(other), [hk.id])
        policy.selection = .fixed(sg.id)
        XCTAssertEqual(policy.candidates(in: nodes, target: nil, settings: settings, application: app).first?.id, sg.id)
    }

    func testClaudeRegionsRequireIPMeasurementsAfterUpgradingLegacyRecords() throws {
        let legacy = Data(#"{"selection":{"automatic":{}},"included":[],"excluded":["TW"]}"#.utf8)
        let policy = try JSONDecoder().decode(ApplicationNodePolicy.self, from: legacy)
        XCTAssertEqual(policy.excluded, ["TW"])
        var node = ProxyNode(name: "日本", protocolType: .socks5, server: "127.0.0.1", port: 1080)
        node.exitMetadata = try JSONDecoder().decode(NodeExitMetadata.self, from:
            Data(#"{"ip":"192.0.2.42","city":"Tokyo","countryCode":"JP"}"#.utf8))
        XCTAssertNil(node.exitMetadata?.measuredIPCountryCode)
        XCTAssertTrue(AppProbeExitPolicy.missing.needsExit(for: node))
        XCTAssertFalse(ClaudeRegionPolicy.allowsExit(node.exitMetadata))
        SoftwareRouteExit(country: nil, countryCode: "HK", city: "Hong Kong", ip: "192.0.2.42").fillMissingExit(on: &node)
        XCTAssertEqual(node.exitMetadata?.measuredIPCountryCode, "HK")
        XCTAssertFalse(ClaudeRegionPolicy.allowsExit(node.exitMetadata))
        node.exitMetadata = .init(ip: "2001:db8::1", countryCode: "JP")
        let measured = try JSONDecoder().decode(ProxyNode.self, from: JSONEncoder().encode(node))
        XCTAssertTrue(ClaudeRegionPolicy.allowsExit(measured.exitMetadata))
        XCTAssertFalse(AppProbeExitPolicy.missing.needsExit(for: measured))
    }

    func testClaudeRegionRecheckDoesNotCarryCountryOverToChangedExitIP() {
        let initial = NodeExitMetadata(ip: "203.0.113.1", countryCode: "JP")
        let trace = NodeExitMetadata(ip: initial.ip)
        XCTAssertTrue(ClaudeRegionPolicy.allowsExit(trace.updatingIPRegion(previous: initial)))
        let moved = NodeExitMetadata(ip: "203.0.113.2")
        XCTAssertFalse(ClaudeRegionPolicy.allowsExit(moved.updatingIPRegion(previous: initial)))
        let corrected = NodeExitMetadata(ip: initial.ip, countryCode: "HK")
        XCTAssertFalse(ClaudeRegionPolicy.allowsExit(corrected.updatingIPRegion(previous: initial)))
        let previous = NodeExitMetadata(ip: initial.ip, countryCode: "UA", region: "Kyiv")
        let changed = NodeExitMetadata(ip: initial.ip, countryCode: "UA", region: "Donetsk")
        XCTAssertFalse(ClaudeRegionPolicy.allowsExit(changed.updatingIPRegion(previous: previous)))
    }

    func testClaudeRegionsCoverDependenciesAndRequireEvidenceForPartialCountries() {
        func allowed(_ code: String, region: String? = nil) -> Bool {
            ClaudeRegionPolicy.allowsExit(.init(ip: "203.0.113.14", countryCode: code, region: region))
        }
        for code in ["HK", "CN", "MO", "RU", "BY", "IR", "KP", "XX", "ZZ", ""] {
            XCTAssertFalse(allowed(code), code)
        }
        for code in ["TW", "SG", "PR", "JP", "GB", "US", "KR", "DE"] {
            XCTAssertTrue(allowed(code), code)
        }
        XCTAssertFalse(allowed("UA"))
        XCTAssertFalse(allowed("UA", region: "unknown"))
        for region in ["Crimea", "Donetsk", "Kherson", "Luhansk", "Zaporizhzhia", "UA-14", "UA-43"] {
            XCTAssertFalse(allowed("UA", region: region), region)
        }
        XCTAssertTrue(allowed("UA", region: "Kyiv City"))
        XCTAssertTrue(allowed("UA", region: "Lviv Oblast"))
        XCTAssertTrue(allowed("UA", region: "UA-30"))
    }

    /// Use real authenticated SOCKS and local HTTP, with controlled exit observations.
    /// No TUN, system proxy, public website or installed instance participates.
    @MainActor
    func testClaudeMainGateAndManualNodeTrafficWithLocalCores() async throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        guard let binary = try CoreValidationFixture.copyXray(to: directory) else { throw XCTSkip("缺少本地 Xray") }
        let app = try JSONDecoder().decode(ProxyApplication.self, from:
            Data(#"{"path":"/Applications/Claude.app","name":"Claude","isBundle":true}"#.utf8))
        let other = try ProxyApplication(url: URL(fileURLWithPath: "/usr/bin/curl"))
        let identity = ApplicationTrafficIdentity(application: app)
        let otherUser = ApplicationTrafficIdentity(application: other)
        var settings = AppSettings()
        settings.connectionCaptureMode = .applications
        settings.proxyApplications = [app, other]
        let ports = try LocalTestPorts(count: 4)
        let upstream = ApplicationNodeEndpoint(port: ports.ports[0], password: UUID().uuidString)
        let probe = ports.ports[1], stats = ports.ports[2], web = ports.ports[3]
        let node = ProxyNode(name: "HK", protocolType: .http, server: "127.0.0.1", port: web)
        var config = try ApplicationNodeRoutes.config(node: node, user: identity.user, endpoint: upstream,
            probePort: probe, statsPort: stats, meterPort: 0)
        config["outbounds"] = [["protocol": "freedom", "tag": "proxy"]]
        let file = directory.appendingPathComponent("local.json")
        try XrayConfigBuilder.writeJSON(config, to: file)
        let http = Process()
        http.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        http.arguments = ["-c", """
        from http.server import BaseHTTPRequestHandler, HTTPServer
        class Local(BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response(200)
                self.send_header("Content-Length", "7")
                self.end_headers()
                self.wfile.write(b'fixture')
        HTTPServer(('127.0.0.1', \(web)), Local).serve_forever()
        """]
        let xray = Process()
        xray.executableURL = binary
        xray.arguments = ["run", "-config", file.path]
        let routes = ApplicationNodeRoutes()
        XCTAssertThrowsError(try routes.prepare(settings: settings, identities: [identity, otherUser], binary: binary))
        try routes.prepare(settings: settings, identities: [identity, otherUser], binary: binary,
                           mainEndpoint: upstream, mainProbePort: probe)
        let endpoint = try XCTUnwrap(routes.endpoints[identity.user])
        XCTAssertNotEqual(endpoint.port, upstream.port)
        XCTAssertNil(routes.endpoints[otherUser.user])
        let approved = ExitIPTester.ExitInfo(ip: "192.0.2.1", countryCode: "JP")
        var answer: ExitIPTester.ExitInfo? = approved
        var hold = true
        var attempts = 0
        routes.claudeRecheckInterval = .seconds(2)
        routes.verifyClaudeExit = { port in
            XCTAssertEqual(port, probe)
            attempts += 1
            let reply = answer
            while hold && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(20)) }
            return reply
        }
        func waitUntil(_ ready: () -> Bool) async throws {
            for _ in 0..<160 {
                if ready() { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTFail(routes.sharedStatuses[app.path]?.message ?? "未接管")
            throw XrayProcessError.notRunning
        }
        func response() async throws -> String? {
            let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/curl"),
                arguments: ["-q", "-fsS", "--max-time", "2", "--noproxy", "", "--socks5-hostname",
                            "127.0.0.1:\(endpoint.port)", "--proxy-user", "\(identity.user):\(endpoint.password)",
                            "http://127.0.0.1:\(web)/"], timeout: 3)
            return result.status == 0 ? String(decoding: result.output, as: UTF8.self) : nil
        }
        ports.release()
        defer {
            for server in [http, xray] where server.isRunning { server.terminate() }
        }
        for server in [http, xray] {
            server.standardError = FileHandle.nullDevice
            server.standardOutput = FileHandle.nullDevice
            try server.run()
        }
        for port in [web, upstream.port, stats] {
            let deadline = ContinuousClock.now.advanced(by: .seconds(6))
            while await TCPTester.measure(host: "127.0.0.1", port: port, timeout: 0.2) == nil {
                guard http.isRunning, xray.isRunning, ContinuousClock.now < deadline else { throw XrayProcessError.notRunning }
                try await Task.sleep(for: .milliseconds(40))
            }
        }
        routes.activate(mainNode: node.id)
        do {
            try await waitUntil { attempts == 1 }
            XCTAssertEqual(routes.sharedStatuses[app.path]?.phase, .verifying)
            XCTAssertNil(routes.probePort(for: .claude, main: probe))
            let before = try await response()
            XCTAssertNil(before)
            hold = false
            try await waitUntil { routes.sharedStatuses[app.path]?.isRunning == true }
            XCTAssertEqual(routes.sharedStatuses[app.path]?.exitCountryCode, "JP")
            XCTAssertEqual(routes.probePort(for: .claude, main: probe), probe)
            let allowed = try await response()
            XCTAssertEqual(allowed, "fixture")
            let snapshot = await XrayStatsClient.queryInboundTraffic(apiPort: stats, binaryURL: binary)
            XCTAssertGreaterThan(snapshot?.applications[identity.user]?.total ?? 0, 0)
            if let snapshot { routes.recordMainTraffic(snapshot, epoch: routes.egressEpoch) }
            XCTAssertNotNil(routes.sharedStatuses[app.path]?.lastTrafficAt)
            XCTAssertNil(routes.sharedStatuses[other.path]?.lastTrafficAt)
            answer = .init(ip: "192.0.2.2", countryCode: "HK")
            try await waitUntil { routes.sharedStatuses[app.path]?.phase == .paused }
            XCTAssertNil(routes.sharedStatuses[app.path]?.lastTrafficAt)
            XCTAssertNil(routes.probePort(for: .claude, main: probe))
            let revoked = try await response()
            XCTAssertNil(revoked)
            XCTAssertEqual(routes.sharedStatuses[other.path]?.isRunning, true)

            // A valid result from a cancelled, pre-change lookup must not unlock the new route.
            let oldCount = attempts
            hold = true
            answer = approved
            routes.invalidateEgress()
            try await waitUntil { attempts > oldCount }
            answer = nil
            routes.invalidateEgress()
            hold = false
            try await waitUntil { routes.sharedStatuses[app.path]?.phase == .paused }
            let unknown = try await response()
            XCTAssertNil(unknown)

            answer = approved
            routes.claudeRecheckInterval = .seconds(1)
            routes.claudeValidity = .seconds(3)
            routes.invalidateEgress()
            try await waitUntil { routes.sharedStatuses[app.path]?.isRunning == true }
            hold = true
            let recovered = try await response()
            XCTAssertEqual(recovered, "fixture")
            try await waitUntil { routes.sharedStatuses[app.path]?.phase == .paused }
            let expired = try await response()
            XCTAssertNil(expired)
        } catch {
            await routes.stop()
            throw error
        }
        await routes.stop()
        XCTAssertTrue(routes.endpoints.isEmpty)
    }

    @MainActor
    func testClaudeIndependentRouteReevaluatesExitBeforeSwitchingOrPinning() async throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        guard let binary = try CoreValidationFixture.copyXray(to: directory) else { throw XCTSkip("缺少本地 Xray") }
        let app = try JSONDecoder().decode(ProxyApplication.self, from:
            Data(#"{"path":"/Applications/Claude.app","name":"Claude","isBundle":true}"#.utf8))
        var settings = AppSettings()
        settings.connectionCaptureMode = .applications
        settings.proxyApplications = [app]
        settings.applicationNodePolicies = [app.path: .init(selection: .automatic)]
        let target = try XCTUnwrap(settings.automaticAppProbeTargets.first { $0.id == app.path })
        let ports = try LocalTestPorts(count: 3)
        defer { ports.release() }
        var nodes = ["HK", "JP", "SG"].enumerated().map { index, code in
            var node = ProxyNode(name: "美国 \(index)", protocolType: .http, server: "127.0.0.1", port: ports.ports[index])
            node.lastLatency = 50
            node.lastTestStatus = .fast
            node.exitMetadata = .init(ip: "192.0.2.\(index + 1)", countryCode: code)
            AppProbeSummary(results: [.init(target: target, status: .ok, latencyMs: 10 + index, testedAt: .now)])
                .store(on: &node, at: .now)
            return node
        }
        let routes = ApplicationNodeRoutes()
        routes.availableNodes = { nodes }
        var observations = ["JP", "HK", "SG", "SG", "CN"]
        routes.verifyClaudeExit = { _ in
            guard !observations.isEmpty else { return nil }
            return .init(ip: "203.0.113.\(observations.count)", countryCode: observations.removeFirst(),
                         city: "Fixture", latitude: 1, longitude: 2, timeZoneID: "Asia/Tokyo")
        }
        routes.onExitMetadata = { id, exit in
            if let index = nodes.firstIndex(where: { $0.id == id }) { nodes[index].exitMetadata = exit }
        }
        try routes.prepare(settings: settings, identities: [ApplicationTrafficIdentity(application: app)],
                           binary: binary)
        func waitFor(_ id: UUID?) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(12))
            while (routes.statuses[app.path]?.nodeID != id || (id != nil && routes.statuses[app.path]?.isRunning != true)),
                  ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(100))
            }
            XCTAssertEqual(routes.statuses[app.path]?.nodeID, id, routes.statuses[app.path]?.message ?? "")
            XCTAssertEqual(routes.statuses[app.path]?.isRunning, id != nil)
        }
        routes.activate()
        do {
            try await waitFor(nodes[1].id)
            XCTAssertEqual(routes.statuses[app.path]?.exitCountryCode, "JP")
            XCTAssertThrowsError(try routes.changePolicy(.init(selection: .fixed(nodes[0].id)), for: app.path))
            routes.invalidateEgress()
            XCTAssertNil(routes.probePort(path: app.path))
            try await waitFor(nodes[2].id)
            XCTAssertEqual(nodes[1].exitMetadata?.measuredIPCountryCode, "HK")
            XCTAssertEqual(routes.statuses[app.path]?.exitCountryCode, "SG")
            try routes.changePolicy(.init(selection: .fixed(nodes[2].id)), for: app.path)
            try await waitFor(nodes[2].id)
            routes.invalidateEgress()
            XCTAssertNil(routes.probePort(path: app.path))
            try await waitFor(nil)
            XCTAssertEqual(nodes[2].exitMetadata?.measuredIPCountryCode, "CN")
            XCTAssertTrue(observations.isEmpty)
            XCTAssertThrowsError(try routes.changePolicy(.init(selection: .automatic, included: ["HK"]), for: app.path))
        } catch {
            await routes.stop()
            throw error
        }
        await routes.stop()
    }

    func testIndependentApplicationEndpointsDoNotCarryOverToSharedRoutes() throws {
        let apps = try ["/usr/bin/curl", "/usr/bin/dig", "/usr/bin/true"].map { try ProxyApplication(url: URL(fileURLWithPath: $0)) }
        let identities = apps.map { ApplicationTrafficIdentity(application: $0,
            outsidePatterns: $0 == apps[0] ? [apps[1].pathRegex] : []) }
        let endpoints = [
            identities[0].user: ApplicationNodeEndpoint(port: 11001, password: "a"),
            identities[1].user: ApplicationNodeEndpoint(port: 11002, password: "b")
        ]
        let config = try ApplicationProxyConfig.build(applications: apps, socksPort: 11003, password: "main",
            bypassExecutables: ["/fixture/xray"], trafficApplications: identities, applicationEndpoints: endpoints)
        let rules = try XCTUnwrap((config["route"] as? [String: Any])?["rules"] as? [[String: Any]])
        let outbounds = try XCTUnwrap(config["outbounds"] as? [[String: Any]])
        for (index, identity) in identities.enumerated() {
            let rule = try XCTUnwrap(rules.first { ($0["process_path_regex"] as? [String]) == [identity.pathRegex] })
            XCTAssertEqual(rule["outbound"] as? String, identity.user)
            let outbound = try XCTUnwrap(outbounds.first { $0["tag"] as? String == identity.user })
            XCTAssertEqual(outbound["server_port"] as? Int, 11001 + index)
            XCTAssertEqual(outbound["username"] as? String, identity.user)
            XCTAssertEqual(outbound["password"] as? String, ["a", "b", "main"][index])
        }
        XCTAssertThrowsError(try ApplicationProxyConfig.build(applications: apps, socksPort: 11003, password: "main",
            bypassExecutables: [], captureAll: true, trafficApplications: identities, applicationEndpoints: endpoints))
        XCTAssertThrowsError(try ApplicationProxyConfig.build(applications: apps, socksPort: 11003, password: "main",
            bypassExecutables: [], trafficApplications: [], applicationEndpoints: endpoints))
    }

    func testIndependentTrafficExcludesProbesAndRestartsWithTheRoute() throws {
        func snapshot(_ count: Int) throws -> XrayTrafficSnapshot {
            let stats = [
                ["name": "inbound>>>application-in>>>traffic>>>uplink", "value": "\(count)"],
                ["name": "inbound>>>application-in>>>traffic>>>downlink", "value": "\(count * 2)"],
                ["name": "inbound>>>probe-in>>>traffic>>>downlink", "value": "400"],
                ["name": "inbound>>>subscription-traffic-in>>>traffic>>>uplink", "value": "500"],
                ["name": "inbound>>>api>>>traffic>>>downlink", "value": "700"]
            ]
            return try XCTUnwrap(XrayStatsClient.parse(JSONSerialization.data(withJSONObject: ["stat": stats])))
        }
        let now = Date()
        var status = ApplicationNodeStatus(nodeID: UUID(), started: now)
        XCTAssertNil(status.applicationTraffic)
        XCTAssertTrue(status.recordApplicationTraffic(try snapshot(0), at: now).isEmpty)
        XCTAssertNil(status.lastTrafficAt)
        let time = now.addingTimeInterval(1)
        XCTAssertEqual(status.recordApplicationTraffic(try snapshot(300), at: time), TrafficBytes(upload: 300, download: 600))
        XCTAssertTrue(status.recordApplicationTraffic(try snapshot(300), at: now.addingTimeInterval(2)).isEmpty)
        XCTAssertEqual(status.lastTrafficAt, time)
        XCTAssertEqual(status.recordApplicationTraffic(try snapshot(320), at: now.addingTimeInterval(3)).total, 60)
        XCTAssertEqual(status.applicationTraffic?.total, 960)
        status = .init(nodeID: UUID(), started: Date())
        XCTAssertNil(status.lastTrafficAt)
        XCTAssertEqual(status.recordApplicationTraffic(try snapshot(10), at: Date()).total, 30)
    }

    /// Test each forwarding path even on runners that cannot resolve other process owners.
    private static func useLocalEntrances(_ config: inout [String: Any], ports: [Int], identities: [ApplicationTrafficIdentity]) {
        config["inbounds"] = ports.enumerated().map { index, port -> [String: Any] in
            ["type": "http", "tag": "app-\(index)", "listen": "127.0.0.1", "listen_port": port]
        }
        config["route"] = ["rules": identities.enumerated().map { index, identity -> [String: Any] in
            ["inbound": ["app-\(index)"], "action": "route", "outbound": identity.user]
        }]
    }

    /// Both clients connect to the same socket. Keep the production process rules and
    /// authenticated outbounds, rejecting anything that did not match one of the apps.
    private static func useSharedListener(_ config: inout [String: Any], port: Int,
                                          identities: [ApplicationTrafficIdentity]) throws {
        let route = try XCTUnwrap(config["route"] as? [String: Any])
        let original = try XCTUnwrap(route["rules"] as? [[String: Any]])
        let users = Set(identities.map(\.user))
        var rules = original.filter { users.contains($0["outbound"] as? String ?? "") }
        XCTAssertEqual(rules.count, identities.count)
        rules.append(["action": "reject"])
        config["inbounds"] = [["type": "http", "tag": "shared", "listen": "127.0.0.1", "listen_port": port]]
        config["route"] = ["rules": rules]
    }

    /// /usr/bin/python3 is a launcher. Match the executable that actually owns the socket.
    private func pythonApplication() async throws -> ProxyApplication {
        let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: ["-I", "-c", """
                import ctypes, os
                path = ctypes.create_string_buffer(4096)
                assert ctypes.CDLL(None).proc_pidpath(os.getpid(), path, len(path)) > 0
                print(os.fsdecode(path.value))
                """], timeout: 5)
        let path = String(decoding: result.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.status == 0, path.hasPrefix("/") else {
            throw ApplicationProxyError.failed("未找到真实 Python 可执行路径")
        }
        return try ProxyApplication(url: URL(fileURLWithPath: path))
    }

    @MainActor
    func testSharedProcessFixture() async throws {
        // The standalone process test consumes only disposable, loopback-only configurations.
        let env = ProcessInfo.processInfo.environment
        let export = env["HOPWORLD_TEST_PROCESS_FIXTURE"].map { URL(fileURLWithPath: $0) }
        let dir = try export ?? fixtureDirectory()
        if export != nil {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        defer { if export == nil { try? FileManager.default.removeItem(at: dir) } }
        let upstream = try applicationTestPorts(env["HOPWORLD_TEST_APPLICATION_HTTP_PORTS"] ?? "10809,17890")
        let apps = try await [ProxyApplication(url: URL(fileURLWithPath: "/usr/bin/curl")), pythonApplication()]
        let identities = apps.map { ApplicationTrafficIdentity(application: $0) }
        let ports = try LocalTestPorts(count: 8)
        var settings = AppSettings()
        settings.connectionCaptureMode = .applications
        settings.proxyApplications = apps
        let nodes = upstream.map { ProxyNode(name: "local", protocolType: .http, server: "127.0.0.1", port: $0) }
        settings.applicationNodePolicies = Dictionary(uniqueKeysWithValues: zip(apps, nodes).map {
            ($0.path, ApplicationNodePolicy(selection: .fixed($1.id)))
        })
        let routes = ApplicationNodeRoutes()
        try routes.prepare(settings: settings, identities: identities, binary: dir.appendingPathComponent("xray"))
        let endpoints = routes.endpoints
        var config = try ApplicationProxyConfig.build(applications: apps, socksPort: ports.ports[1], password: "unused",
            bypassExecutables: [dir.appendingPathComponent("xray").path], trafficApplications: identities, applicationEndpoints: endpoints)
        try Self.useSharedListener(&config, port: ports.ports[0], identities: identities)
        try XrayConfigBuilder.writeJSON(config, to: dir.appendingPathComponent("shared.json"))
        for (slot, upstream) in [(0, 0), (0, 1), (1, 1)] {
            let identity = identities[slot]
            let end = try XCTUnwrap(endpoints[identity.user])
            let xray = try ApplicationNodeRoutes.config(node: nodes[upstream], user: identity.user, endpoint: end,
                probePort: ports.ports[2 + slot], statsPort: ports.ports[4 + slot], meterPort: ports.ports[6 + slot])
            try XrayConfigBuilder.writeJSON(xray, to: dir.appendingPathComponent("app\(slot)-node\(upstream).json"))
        }
        await routes.stop()
    }

    private func applicationTestPorts(_ raw: String) throws -> [Int] {
        let fields = raw.split(separator: ",", omittingEmptySubsequences: false)
        let ports = fields.compactMap { Int($0) }
        guard fields.count == 2, Set(ports).count == 2, ports.allSatisfy({ (1...65535).contains($0) }) else {
            throw ApplicationProxyError.invalid("请指定两个不同的本地端口")
        }
        return ports
    }

    /// Opt in with two local HTTP proxies whose public exits differ. No TUN, system
    /// proxy, saved settings or subscription credentials are changed or required.
    @MainActor
    func testIndependentPublicExitsAndManualChanges() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let raw = env["HOPWORLD_TEST_APPLICATION_HTTP_PORTS"] else {
            throw XCTSkip("公网双出口测试需要显式指定两个本地 HTTP 代理端口")
        }
        let upstream = try applicationTestPorts(raw)
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let binary = try XCTUnwrap(CoreValidationFixture.copyXray(to: directory))
        let sing = env["HOPWORLD_TEST_SING_BOX"].map { URL(fileURLWithPath: $0) }
            ?? SingBoxBridgeBinary.installedURL(version: SingBoxInstaller.selectedVersion)
        let apps = try await [ProxyApplication(url: URL(fileURLWithPath: "/usr/bin/curl")), pythonApplication()]
        let identities = apps.map { ApplicationTrafficIdentity(application: $0) }
        let nodes = upstream.map { ProxyNode(name: "local", protocolType: .http, server: "127.0.0.1", port: $0) }
        var settings = AppSettings()
        settings.connectionCaptureMode = .applications
        settings.proxyApplications = apps
        settings.installedAppProbes = apps.map { InstalledAppProbe(application: $0, endpoint: ExitIPTester.traceURL) }
        settings.applicationNodePolicies = Dictionary(uniqueKeysWithValues: zip(apps, nodes).map {
            ($0.path, ApplicationNodePolicy(selection: .fixed($1.id)))
        })

        let routes = ApplicationNodeRoutes()
        routes.availableNodes = { nodes }
        try routes.prepare(settings: settings, identities: identities, binary: binary)
        let ports = try LocalTestPorts(count: 3)
        let entry = Array(ports.ports.prefix(2))
        var config = try ApplicationProxyConfig.build(applications: apps, socksPort: ports.ports[2], password: "unused",
            bypassExecutables: [binary.path], trafficApplications: identities, applicationEndpoints: routes.endpoints)
        Self.useLocalEntrances(&config, ports: entry, identities: identities)
        let file = directory.appendingPathComponent("forwarder.json")
        try XrayConfigBuilder.writeJSON(config, to: file)
        let forwarder = Process()
        forwarder.executableURL = sing
        forwarder.arguments = ["run", "-c", file.path]
        forwarder.standardOutput = FileHandle.nullDevice
        ports.release()
        try forwarder.run()
        defer { if forwarder.isRunning { forwarder.terminate() } }

        @Sendable func readExit(_ port: Int, python: Bool) async throws -> String {
            let args = python ? ["-I", "-c", """
                import http.client,sys
                c = http.client.HTTPSConnection("127.0.0.1", int(sys.argv[1]), timeout=8)
                c.set_tunnel("www.cloudflare.com", 443)
                c.request("GET", "/cdn-cgi/trace", headers={"Host": "www.cloudflare.com"})
                sys.stdout.buffer.write(c.getresponse().read())
                """, String(port)]
                : ["-q", "-fsS", "--max-time", "8", "--noproxy", "", "--proxy", "http://127.0.0.1:\(port)", ExitIPTester.traceURL]
            let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: python ? "/usr/bin/python3" : "/usr/bin/curl"),
                                                     arguments: args, timeout: 10)
            guard result.status == 0, let ip = ExitIPTester.parseTrace(result.output)?.ip else {
                throw ApplicationProxyError.failed("出口测试失败，端口 \(port)，退出码 \(result.status)")
            }
            return ip
        }

        func exits(_ ports: [Int]) async throws -> [String] {
            async let a = readExit(ports[0], python: false)
            async let b = readExit(ports[1], python: true)
            return try await [a, b]
        }

        let expected = try await exits(upstream)
        XCTAssertEqual(Set(expected).count, 2, "测试上游必须使用不同的公网出口")
        routes.activate()
        do {
            var unchanged: Date?
            for index in [0, 1, 0] {
                if unchanged != nil {
                    try routes.changePolicy(.init(selection: .fixed(nodes[index].id)), for: apps[0].path)
                }
                for _ in 0..<200 {
                    if routes.statuses.values.allSatisfy({ $0.latency != nil && $0.exitIP != nil }) { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                let current = try XCTUnwrap(routes.statuses[apps[0].path])
                XCTAssertTrue(try XCTUnwrap(current.applicationTraffic).isEmpty, "探测和出口查询不应产生应用流量")
                XCTAssertNil(current.lastTrafficAt)
                let actual = try await exits(entry)
                for _ in 0..<80 {
                    if apps.allSatisfy({ routes.statuses[$0.path]?.lastTrafficAt != nil }) { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                XCTAssertTrue(apps.allSatisfy { (routes.statuses[$0.path]?.applicationTraffic?.download ?? 0) > 0 })
                let expectedNow = [expected[index], expected[1]]
                XCTAssertTrue(actual == expectedNow, "应用的实际出口和指定上游不一致")
                XCTAssertTrue(apps.map { routes.statuses[$0.path]?.exitIP } == expectedNow.map(Optional.some),
                              "面板探测出口与两个客户端的实测出口不一致")
                XCTAssertTrue(apps.allSatisfy { routes.statuses[$0.path]?.latency != nil })
                let start = try XCTUnwrap(routes.statuses[apps[1].path]?.started)
                if let unchanged {
                    XCTAssertEqual(start, unchanged)
                } else {
                    let firstCheck = try XCTUnwrap(routes.statuses[apps[0].path]?.testedAt)
                    let otherCheck = try XCTUnwrap(routes.statuses[apps[1].path]?.testedAt)
                    XCTAssertTrue(routes.requestProbe(for: apps[0].path))
                    XCTAssertFalse(routes.requestProbe(for: apps[0].path))
                    for _ in 0..<100 {
                        if routes.statuses[apps[0].path]?.isProbing == false { break }
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    let refreshed = try XCTUnwrap(routes.statuses[apps[0].path])
                    XCTAssertGreaterThan(try XCTUnwrap(refreshed.testedAt), firstCheck)
                    XCTAssertEqual(refreshed.testedHost, "www.cloudflare.com")
                    XCTAssertEqual(routes.statuses[apps[1].path]?.testedAt, otherCheck)
                }
                unchanged = start
            }
        } catch {
            await routes.stop()
            throw error
        }
        await routes.stop()
    }

    @MainActor
    func testIndependentRoutesWithRealCoresAndIsolatedFailover() async throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await Self.verifyIndependentRoutes(in: directory, supervisor: nil)
    }

    @MainActor
    static func verifyIndependentRoutes(in directory: URL, supervisor: URL?) async throws {
        guard let binary = try CoreValidationFixture.copyXray(to: directory) else { throw XCTSkip("缺少本地 Xray") }
        let cached = SingBoxBridgeBinary.installedURL(version: SingBoxInstaller.selectedVersion)
        let sing = ProcessInfo.processInfo.environment["HOPWORLD_TEST_SING_BOX"].map { URL(fileURLWithPath: $0) } ?? cached
        guard FileManager.default.isExecutableFile(atPath: sing.path) else { throw XCTSkip("缺少本地 sing-box") }
        let apps = try ["/usr/bin/curl", "/usr/bin/nc"].map { try ProxyApplication(url: URL(fileURLWithPath: $0)) }
        let identities = apps.map { ApplicationTrafficIdentity(application: $0) }
        let ports = try LocalTestPorts(count: 6)
        let entry = Array(ports.ports[3...4])
        var settings = AppSettings()
        settings.connectionCaptureMode = .applications
        settings.proxyApplications = apps
        settings.installedAppProbes = apps.map { InstalledAppProbe(application: $0, endpoint: "https://app.example/") }
        let targets = settings.automaticAppProbeTargets
        var nodes = (0..<3).map { i -> ProxyNode in
            var node = ProxyNode(name: "test-\(i)", protocolType: .http, server: "127.0.0.1", port: ports.ports[i])
            node.lastLatency = 40
            node.lastTestStatus = .fast
            if i == 1 { node.subscriptionID = UUID() }
            AppProbeSummary(results: targets.map {
                AppProbeResult(target: $0, status: .ok, latencyMs: [10, 30, 20][i], testedAt: Date())
            }).store(on: &node, at: Date())
            return node
        }
        settings.applicationNodePolicies = [apps[0].path: .init(selection: .automatic),
                                            apps[1].path: .init(selection: .fixed(nodes[1].id))]
        let routes = ApplicationNodeRoutes()
        routes.availableNodes = { nodes }
        var metered = TrafficBytes()
        routes.onUsage = { usage, subscription, id, _ in
            XCTAssertEqual(subscription, nodes[1].subscriptionID)
            XCTAssertEqual(id, nodes[1].id)
            metered.add(usage.bytes)
        }
        routes.canProbe = { false } // Loopback only. Do not make public health/exit requests.
        try routes.prepare(settings: settings, identities: identities, binary: binary)
        let endpoints = routes.endpoints
        XCTAssertEqual(endpoints.count, 2)
        let independent = try XCTUnwrap(endpoints[identities[0].user])
        let pinned = try XCTUnwrap(endpoints[identities[1].user])
        XCTAssertNotEqual(independent.password, pinned.password)
        XCTAssertNotEqual(independent.port, pinned.port)
        var config = try ApplicationProxyConfig.build(applications: apps, socksPort: ports.ports[5], password: "fixture",
            bypassExecutables: [binary.path], trafficApplications: identities, applicationEndpoints: endpoints)
        let file = directory.appendingPathComponent("sing.json")
        try XrayConfigBuilder.writeJSON(config, to: file)
        let valid = try await ProcessRunner.run(executable: sing, arguments: ["check", "-c", file.path], timeout: 10)
        XCTAssertEqual(valid.status, 0, String(decoding: valid.output, as: UTF8.self))

        let scoped = try ApplicationProxyPrivilegedTests.scopedConfiguration(config)
        try XrayConfigBuilder.writeJSON(scoped, to: file)
        let checked = try await ProcessRunner.run(executable: sing, arguments: ["check", "-c", file.path], timeout: 10)
        guard checked.status == 0 else { return XCTFail(String(decoding: checked.output, as: UTF8.self)) }
        if supervisor == nil {
            Self.useLocalEntrances(&config, ports: entry, identities: identities)
            try XrayConfigBuilder.writeJSON(config, to: file)
        }
        let fixture = Process()
        fixture.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        fixture.arguments = ["-c", """
        import socketserver, sys, threading
        class Handler(socketserver.StreamRequestHandler):
            def handle(self):
                if not self.rfile.readline().startswith(b'CONNECT '): return
                while self.rfile.readline().strip(): pass
                self.wfile.write(b'HTTP/1.1 200 OK\\r\\n\\r\\n')
                if not self.rfile.readline().startswith(b'GET '): return
                while self.rfile.readline().strip(): pass
                self.wfile.write(b'HTTP/1.1 200 OK\\r\\nContent-Length: 1\\r\\nConnection: close\\r\\n\\r\\n'+self.server.label)
        servers = []
        for i, port in enumerate(sys.argv[1:]):
            server = socketserver.ThreadingTCPServer(('127.0.0.1',int(port)),Handler)
            server.label = str(i).encode()
            servers.append(server)
            threading.Thread(target=server.serve_forever, daemon=True).start()
        threading.Event().wait(200)
        """] + ports.ports.prefix(3).map(String.init)
        ports.release()
        try fixture.run()
        defer { if fixture.isRunning { fixture.terminate() } }

        func response(_ index: Int) async throws -> String {
            if index == 1 {
                let command = supervisor == nil
                    ? #"printf 'GET http://203.0.113.7/fixture HTTP/1.1\r\nHost: 203.0.113.7\r\nConnection: close\r\n\r\n' | /usr/bin/nc -w 3 127.0.0.1 \#(entry[index])"#
                    : #"printf 'GET /fixture HTTP/1.0\r\n\r\n' | /usr/bin/nc -w 3 203.0.113.7 80"#
                let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/zsh"),
                                                         arguments: ["-fc", command], timeout: 5)
                let body = String(decoding: result.output, as: UTF8.self).components(separatedBy: "\r\n\r\n")
                return body.count == 2 ? body[1] : "缺少 HTTP 响应"
            }
            let proxy = supervisor == nil ? ["--noproxy", "", "--proxy", "http://127.0.0.1:\(entry[index])"] : ["--noproxy", "*"]
            let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/curl"),
                arguments: ["-q", "-fsS", "--max-time", "3"] + proxy + ["http://203.0.113.7/fixture"], timeout: 5)
            return String(decoding: result.output, as: UTF8.self)
        }
        func waitForNode(_ id: UUID) async throws {
            for _ in 0..<100 {
                if routes.statuses[apps[0].path]?.nodeID == id, routes.statuses[apps[1].path]?.isRunning == true { return }
                try await Task.sleep(for: .milliseconds(100))
            }
            XCTFail("独立路由未就绪 \(routes.statuses)")
        }
        func verifyRouting() async throws {
            routes.activate()
            try await waitForNode(nodes[0].id)
            let first = try await response(0)
            let second = try await response(1)
            XCTAssertEqual(first, "0")
            XCTAssertEqual(second, "1")
            let unchanged = routes.statuses[apps[1].path]?.started
            if supervisor == nil {
                let running = routes.statuses[apps[0].path]?.started
                // A faster measurement changes the next pick, not the healthy route.
                nodes[2].recordIndependentProbe(for: apps[0].path, latency: 2, at: Date())
                // An even faster stale score must not beat the fresh backup on failover.
                nodes[1].lastAppProbeDate = Date().addingTimeInterval(-Double(settings.testResultTTLMinutes + 1) * 60)
                nodes[1].appProbeLatencies?[apps[0].path] = 1
                try await Task.sleep(for: .milliseconds(2300))
                XCTAssertEqual(routes.statuses[apps[0].path]?.nodeID, nodes[0].id)
                XCTAssertEqual(routes.statuses[apps[0].path]?.started, running)
            }
            nodes[0].enabled = false
            try await waitForNode(nodes[2].id)
            let changed = try await response(0)
            let same = try await response(1)
            XCTAssertEqual(changed, "2")
            XCTAssertEqual(same, "1")
            XCTAssertEqual(routes.statuses[apps[1].path]?.started, unchanged)
            XCTAssertFalse(routes.requestProbe(for: apps[0].path))
            XCTAssertThrowsError(try routes.changePolicy(.init(), for: apps[0].path))
            XCTAssertThrowsError(try routes.changePolicy(.init(selection: .fixed(nodes[0].id)), for: apps[0].path))
            XCTAssertEqual(routes.statuses[apps[0].path]?.nodeID, nodes[2].id)
            nodes[0].enabled = true
            // Edits racing a previous restart must leave only the latest choice running.
            try routes.changePolicy(.init(selection: .fixed(nodes[1].id)), for: apps[0].path)
            try routes.changePolicy(.init(selection: .fixed(nodes[0].id)), for: apps[0].path)
            XCTAssertNil(routes.statuses[apps[0].path]?.nodeID)
            try await waitForNode(nodes[0].id)
            let edited = try await response(0)
            XCTAssertEqual(edited, "0")
            XCTAssertEqual(routes.statuses[apps[1].path]?.started, unchanged)
            XCTAssertEqual(routes.endpoints[identities[0].user]?.port, independent.port)
            XCTAssertEqual(routes.endpoints[identities[0].user]?.password, independent.password)
            try routes.changePolicy(.init(selection: .automatic), for: apps[0].path)
        }
        do {
            if let supervisor {
                try await ApplicationProxyPrivilegedTests.withRealTUN(in: directory, core: sing,
                    supervisor: supervisor, config: file, verify: verifyRouting)
            } else {
                let forwarder = Process()
                forwarder.executableURL = sing
                forwarder.arguments = ["run", "-c", file.path]
                forwarder.standardOutput = FileHandle.nullDevice
                try forwarder.run()
                defer { if forwarder.isRunning { forwarder.terminate() } }
                try await verifyRouting()
            }
        } catch {
            await routes.stop()
            throw error
        }
        await routes.stop()
        XCTAssertTrue(routes.statuses.isEmpty)
        XCTAssertGreaterThan(metered.total, 0)
        for endpoint in [independent, pinned] {
            let open = await TCPTester.measure(host: "127.0.0.1", port: endpoint.port, timeout: 0.2)
            XCTAssertNil(open)
        }
    }

    func testSettingsMigrationKeepsExistingValuesAndPersistsWhitelist() throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var settings = AppSettings()
        settings.httpPort = 11809
        settings.routingMode = .direct
        var oldJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as! [String: Any]
        oldJSON.removeValue(forKey: "proxyApplications")
        let file = directory.appendingPathComponent("settings.json")
        try JSONSerialization.data(withJSONObject: oldJSON).write(to: file)
        let store = PersistenceStore(directory: directory)
        XCTAssertEqual(store.loadSettings().httpPort, 11809)
        XCTAssertEqual(store.loadSettings().routingMode, .direct)
        XCTAssertTrue(store.loadSettings().proxyApplications.isEmpty)
        settings.connectionCaptureMode = .applications
        settings.routingMode = .rules
        settings.proxyApplications = [try ProxyApplication(url: URL(fileURLWithPath: "/usr/bin/curl"))]
        try JSONEncoder().encode(settings).write(to: file)
        XCTAssertEqual(store.loadSettings().connectionCaptureMode, .applications)
        XCTAssertEqual(store.loadSettings().proxyApplications, settings.proxyApplications)
    }

    private func fixtureDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tun-fixture-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return url
    }

    private func controlFiles(_ directory: URL) throws -> (URL, URL) {
        let lease = directory.appendingPathComponent("lease")
        let status = directory.appendingPathComponent("status")
        for file in [lease, status] {
            XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: Data("pulse".utf8), attributes: [.posixPermissions: 0o600]))
        }
        return (lease, status)
    }

    func testExactExecutableAndBundleRegexDoNotMatchOtherApps() throws {
        let app = try JSONDecoder().decode(ProxyApplication.self, from: Data(
            #"{"path":"/Applications/Code[x]+.app","name":"fixture","isBundle":true}"#.utf8))
        let regex = try NSRegularExpression(pattern: app.pathRegex)
        func matches(_ path: String) -> Bool { regex.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)) != nil }
        XCTAssertTrue(matches("/Applications/Code[x]+.app/Contents/MacOS/Codex"))
        XCTAssertTrue(matches("/Applications/Code[x]+.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper"))
        XCTAssertFalse(matches("/Applications/Code[x]+.app.evil/Contents/MacOS/Codex"))
        XCTAssertFalse(matches("/Applications/Other.app/Contents/MacOS/Codex"))
        XCTAssertFalse(matches("/usr/bin/curl"))
        let executable = try ProxyApplication(url: URL(fileURLWithPath: "/usr/bin/curl"))
        XCTAssertFalse(executable.isBundle)
        XCTAssertTrue(executable.pathRegex.hasSuffix("$"))
        XCTAssertThrowsError(try ProxyApplication(url: URL(fileURLWithPath: "/Applications")))
    }

    func testSafariPagesMatchWebKitNetworkingRatherThanTheAppBundle() throws {
        let safari = try ProxyApplication(url: URL(fileURLWithPath: "/Applications/Safari.app"))
        let networking = "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.Networking.xpc/Contents/MacOS/com.apple.WebKit.Networking"
        let identities = ApplicationTrafficIdentity.identities(configured: [safari], running: [], processes: [
            OutsideBundleTraffic.Process(executable: networking, responsibleExecutable: safari.path + "/Contents/MacOS/Safari")
        ])
        XCTAssertNil(identities.first { $0.name == safari.name })
        let identity = try XCTUnwrap(identities.first { $0.name == ApplicationTrafficIdentity.systemWebName })
        XCTAssertEqual(identity.pathRegexes, [safari.pathRegex, ProxyApplication.webKitNetworkingPattern])
        let pattern = try NSRegularExpression(pattern: ProxyApplication.webKitNetworkingPattern)
        func matches(_ path: String, _ regex: NSRegularExpression) -> Bool {
            regex.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)) != nil
        }
        let cryptex = "/System/Volumes/Preboot/Cryptexes/OS/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.Networking.xpc/Contents/MacOS/com.apple.WebKit.Networking"
        let webContent = "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent"
        XCTAssertTrue(matches(networking, pattern))
        XCTAssertTrue(matches(cryptex, pattern))
        XCTAssertFalse(matches(webContent, pattern))
        XCTAssertFalse(matches(safari.path + "/Contents/MacOS/Safari", pattern))
        let bundle = try NSRegularExpression(pattern: safari.pathRegex)
        XCTAssertTrue(matches(safari.path + "/Contents/MacOS/Safari", bundle))
        XCTAssertFalse(matches(networking, bundle))

        let routes = ApplicationProxyConfig.processRoutes(applications: [safari], bypassExecutables: [],
                                                          captureAll: false, trafficApplications: [identity])
        XCTAssertTrue(routes.proxiesPublicTraffic(executable: networking))
        XCTAssertFalse(routes.proxiesPublicTraffic(executable: webContent))
        let curl = try ProxyApplication(url: URL(fileURLWithPath: "/usr/bin/curl"))
        let curlRoutes = ApplicationProxyConfig.processRoutes(applications: [curl], bypassExecutables: [],
            captureAll: false, trafficApplications: [ApplicationTrafficIdentity(application: curl)])
        XCTAssertFalse(curlRoutes.proxiesPublicTraffic(executable: networking))
        XCTAssertEqual(curl.pathRegexes, [curl.pathRegex])

        let config = try ApplicationProxyConfig.build(applications: [safari], socksPort: 12001, password: "fixture",
            bypassExecutables: ["/fixture/xray"], trafficApplications: [identity])
        let rules = try XCTUnwrap((config["route"] as? [String: Any])?["rules"] as? [[String: Any]])
        XCTAssertEqual(rules.first { $0["outbound"] as? String == identity.user }?["process_path_regex"] as? [String],
                       identity.pathRegexes)
        let idle = try XCTUnwrap(ApplicationTrafficIdentity.identities(configured: [safari], running: [], processes: []).first { $0.name == identity.name })
        XCTAssertEqual(idle.pathRegexes, identity.pathRegexes)
    }

    func testOutsideBundleConnectionsFollowTheResponsibleApp() throws {
        let safari = try ProxyApplication(url: URL(fileURLWithPath: "/Applications/Safari.app"))
        let cursor = try decodeBundle("/Applications/Cursor.app", name: "Cursor")
        let mail = try decodeBundle("/Applications/Mail.app", name: "Mail")
        let store = try decodeBundle("/Applications/App Store.app", name: "App Store")
        let networking = "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.Networking.xpc/Contents/MacOS/com.apple.WebKit.Networking"
        let cryptex = "/System/Volumes/Preboot/Cryptexes/Incoming/OS/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.Networking.xpc/Contents/MacOS/com.apple.WebKit.Networking"
        let node = "/opt/homebrew/Cellar/node/23.11.0/bin/node"
        let shared = "/System/Library/PrivateFrameworks/SafariPlatformSupport.framework/Versions/A/XPCServices/com.apple.SafariPlatformSupport.Helper.xpc/Contents/MacOS/com.apple.SafariPlatformSupport.Helper"
        func owns(_ app: ProxyApplication, _ executable: String, among applications: [ProxyApplication], _ processes: [OutsideBundleTraffic.Process]) -> Bool {
            let identities = ApplicationTrafficIdentity.identities(configured: applications, running: [], processes: processes)
            guard let identity = identities.first(where: { $0.name == app.name && $0.pathRegex == app.pathRegex }) else { return false }
            return identity.pathRegexes.contains { executable.range(of: $0, options: .regularExpression) == executable.startIndex..<executable.endIndex }
        }

        let mailOnly = [OutsideBundleTraffic.Process(executable: cryptex, responsibleExecutable: mail.path + "/Contents/MacOS/Mail")]
        XCTAssertTrue(owns(mail, networking, among: [safari, mail], mailOnly))
        XCTAssertFalse(owns(safari, networking, among: [safari, mail], mailOnly))

        let bothBrowsers = mailOnly + [OutsideBundleTraffic.Process(executable: networking, responsibleExecutable: safari.path + "/Contents/MacOS/Safari")]
        XCTAssertFalse(owns(safari, cryptex, among: [safari, mail], bothBrowsers))
        XCTAssertFalse(owns(mail, cryptex, among: [safari, mail], bothBrowsers))
        let sharedWithSafari = ApplicationTrafficIdentity.identities(configured: [safari, mail], running: [], processes: bothBrowsers)
        XCTAssertTrue(sharedWithSafari.contains { $0.name == ApplicationTrafficIdentity.systemWebName && $0.pathRegexes.contains(ProxyApplication.webKitNetworkingPattern) })

        let sharedWebKit = [
            OutsideBundleTraffic.Process(executable: networking, responsibleExecutable: mail.path + "/Contents/MacOS/Mail"),
            OutsideBundleTraffic.Process(executable: cryptex, responsibleExecutable: store.path + "/Contents/MacOS/App Store")
        ]
        XCTAssertFalse(owns(mail, networking, among: [mail, store, safari], sharedWebKit))
        XCTAssertFalse(owns(store, networking, among: [mail, store, safari], sharedWebKit))
        XCTAssertFalse(owns(safari, networking, among: [mail, store, safari], sharedWebKit))
        let sharedIdentities = ApplicationTrafficIdentity.identities(configured: [mail, store, safari], running: [], processes: sharedWebKit)
        let systemWeb = try XCTUnwrap(sharedIdentities.first { $0.name == ApplicationTrafficIdentity.systemWebName })
        XCTAssertEqual(systemWeb.user, ApplicationTrafficIdentity.systemWebUser)
        XCTAssertEqual(systemWeb.pathRegexes, [safari.pathRegex, ProxyApplication.webKitNetworkingPattern])
        XCTAssertTrue(systemWeb.pathRegexes.contains { networking.range(of: $0, options: .regularExpression) == networking.startIndex..<networking.endIndex })
        let sharedConfig = try ApplicationProxyConfig.build(applications: [], socksPort: 12001, password: "fixture",
            bypassExecutables: [], captureAll: true, trafficApplications: sharedIdentities)
        let sharedRules = try XCTUnwrap((sharedConfig["route"] as? [String: Any])?["rules"] as? [[String: Any]])
        XCTAssertEqual(sharedRules.first { $0["outbound"] as? String == systemWeb.user }?["process_path_regex"] as? [String], systemWeb.pathRegexes)

        let cursorNode = [OutsideBundleTraffic.Process(executable: node, responsibleExecutable: cursor.path + "/Contents/Frameworks/Cursor Helper.app/Contents/MacOS/Cursor Helper")]
        XCTAssertTrue(owns(cursor, node, among: [cursor], cursorNode))
        XCTAssertFalse(owns(cursor, node + "2", among: [cursor], cursorNode))
        let splitNode = cursorNode + [OutsideBundleTraffic.Process(executable: node, responsibleExecutable: "/bin/zsh")]
        XCTAssertFalse(owns(cursor, node, among: [cursor], splitNode))

        let inside = [OutsideBundleTraffic.Process(
            executable: cursor.path + "/Contents/MacOS/Cursor",
            responsibleExecutable: cursor.path + "/Contents/MacOS/Cursor")]
        XCTAssertEqual(ApplicationTrafficIdentity.identities(configured: [cursor], running: [], processes: inside)[0].pathRegexes, [cursor.pathRegex])

        let daemon = [OutsideBundleTraffic.Process(executable: "/usr/libexec/nsurlsessiond", responsibleExecutable: "/usr/libexec/nsurlsessiond")]
        XCTAssertFalse(owns(cursor, "/usr/libexec/nsurlsessiond", among: [cursor], daemon))
        let sharedHelper = [
            OutsideBundleTraffic.Process(executable: shared, responsibleExecutable: cursor.path + "/Contents/MacOS/Cursor"),
            OutsideBundleTraffic.Process(executable: shared, responsibleExecutable: mail.path + "/Contents/MacOS/Mail")
        ]
        XCTAssertFalse(owns(cursor, shared, among: [cursor, mail], sharedHelper))
        XCTAssertFalse(owns(mail, shared, among: [cursor, mail], sharedHelper))
    }

    func testRunningProcessScanReadsExecutablePaths() {
        let processes = OutsideBundleTraffic.runningProcesses()
        XCTAssertFalse(processes.isEmpty)
        XCTAssertTrue(processes.allSatisfy { $0.executable.hasPrefix("/") && $0.responsibleExecutable.hasPrefix("/") })
    }

    private func decodeBundle(_ path: String, name: String) throws -> ProxyApplication {
        try JSONDecoder().decode(ProxyApplication.self, from: Data(
            #"{"path":"\#(path)","name":"\#(name)","isBundle":true}"#.utf8))
    }

    func testApplicationWhitelistKeepsSharedDNSDirectEvenWhenNodeIsUnavailable() throws {
        let app = try ProxyApplication(url: URL(fileURLWithPath: "/usr/bin/curl"))
        let config = try ApplicationProxyConfig.build(applications: [app], socksPort: 12001, password: "fixture", bypassExecutables: ["/fixture/xray"])
        let route = try XCTUnwrap(config["route"] as? [String: Any])
        XCTAssertEqual(route["final"] as? String, "direct")
        XCTAssertEqual(route["auto_detect_interface"] as? Bool, true)
        let rules = try XCTUnwrap(route["rules"] as? [[String: Any]])
        XCTAssertEqual(rules.first?["process_path"] as? [String], ["/fixture/xray"])
        XCTAssertEqual(rules.first?["outbound"] as? String, "direct")
        XCTAssertEqual(rules.last?["process_path_regex"] as? [String], [app.pathRegex])
        XCTAssertEqual(rules.last?["outbound"] as? String, "selected-apps")
        XCTAssertNil(config["dns"])
        XCTAssertNil(route["default_domain_resolver"])
        XCTAssertEqual(rules[1]["port"] as? [Int], [53])
        XCTAssertEqual(rules[1]["action"] as? String, "route")
        XCTAssertEqual(rules[1]["outbound"] as? String, "direct")
        XCTAssertEqual(rules[2]["ip_is_private"] as? Bool, true)
        let tun = try XCTUnwrap((config["inbounds"] as? [[String: Any]])?.first)
        XCTAssertEqual(tun["dns_mode"] as? String, "disabled")
        XCTAssertEqual((tun["address"] as? [String])?.count, 2)
        XCTAssertNil(tun["platform"])
        XCTAssertThrowsError(try ApplicationProxyConfig.build(applications: [], socksPort: 12001, password: "fixture", bypassExecutables: []))
    }


    func testGlobalTunIgnoresWhitelistAndCapturesUnknownProcessesWithDNS() throws {
        let stale = try JSONDecoder().decode(ProxyApplication.self, from: Data(
            #"{"path":"/missing/Cursor.app","name":"Cursor","isBundle":true}"#.utf8))
        for apps in [[], [stale]] {
            let config = try ApplicationProxyConfig.build(applications: apps, socksPort: 12001,
                password: "fixture", bypassExecutables: ["/fixture/xray"], captureAll: true,
                bootstrapDomains: ["node.example"])
            let route = try XCTUnwrap(config["route"] as? [String: Any])
            XCTAssertEqual(route["final"] as? String, "selected-apps")
            let rules = try XCTUnwrap(route["rules"] as? [[String: Any]])
            XCTAssertEqual(rules.first?["process_path"] as? [String], ["/fixture/xray"])
            XCTAssertEqual(rules.first?["outbound"] as? String, "direct")
            XCTAssertFalse(rules.contains { $0["process_path_regex"] != nil || $0["ip_is_private"] != nil })
            XCTAssertEqual(rules.last?["action"] as? String, "hijack-dns")
            let tun = try XCTUnwrap((config["inbounds"] as? [[String: Any]])?.first)
            XCTAssertEqual(tun["dns_mode"] as? String, "hijack")
            XCTAssertEqual(tun["auto_route"] as? Bool, true)
            XCTAssertEqual((tun["address"] as? [String])?.count, 2)
            let dns = try XCTUnwrap(config["dns"] as? [String: Any])
            XCTAssertEqual(dns["final"] as? String, "remote-dns")
            XCTAssertEqual((dns["rules"] as? [[String: Any]])?.first?["domain"] as? [String], ["node.example"])
            let servers = try XCTUnwrap(dns["servers"] as? [[String: Any]])
            XCTAssertEqual(servers.first?["detour"] as? String, "selected-apps")
        }
    }

    func testSubscriptionTrafficKeepsGroupsDatesAndApplicationDeltasSeparate() async throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PersistenceStore(directory: directory)
        let app = try ProxyApplication(url: URL(fileURLWithPath: "/usr/bin/curl"))
        let identity = ApplicationTrafficIdentity(application: app)
        let groupA = UUID()
        let groupB = UUID()
        var session = SubscriptionTrafficSession(subscriptionID: groupA, applications: [identity])
        var history = store.loadSubscriptionTraffic()
        let today = Date()
        let yesterday = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -1, to: today))
        let first = XrayTrafficSnapshot(proxy: TrafficBytes(upload: 100, download: 400),
            applications: [identity.user: TrafficBytes(upload: 60, download: 250)])
        history.record(session.delta(first), subscriptionID: groupA, at: yesterday)
        XCTAssertTrue(session.delta(first).bytes.isEmpty)
        let next = XrayTrafficSnapshot(proxy: TrafficBytes(upload: 140, download: 500),
            applications: [identity.user: TrafficBytes(upload: 90, download: 320)])
        history.record(session.delta(next), subscriptionID: groupA, at: today)

        var replacement = SubscriptionTrafficSession(subscriptionID: groupB, applications: [])
        history.record(replacement.delta(first), subscriptionID: groupB, at: today)
        store.saveSubscriptionTraffic(history)
        await store.flush()

        let loaded = store.loadSubscriptionTraffic()
        let day = SubscriptionTraffic.day(today)
        let current = loaded.usage(for: groupA, days: day...day)
        XCTAssertEqual(current.bytes, TrafficBytes(upload: 40, download: 100))
        XCTAssertEqual(current.applications[identity.user]?.bytes, TrafficBytes(upload: 30, download: 70))
        XCTAssertEqual(current.unattributed, TrafficBytes(upload: 10, download: 30))
        let card = loaded.cardTotals(for: groupA, today: day)
        XCTAssertEqual(card.total, next.proxy)
        XCTAssertEqual(card.today, current.bytes)
        let dateRange = SubscriptionTraffic.day(yesterday)...day
        XCTAssertEqual(loaded.usage(for: groupA, days: dateRange).applications[identity.user]?.bytes,
                       next.applications[identity.user])
        XCTAssertEqual(loaded.usage(for: groupB).bytes, first.proxy)
        XCTAssertTrue(loaded.usage(for: groupB).applications.isEmpty)
    }

    func testSubscriptionQuotaCombinesIndependentSessionsAndWarnsOncePerMonth() throws {
        let calendar = Calendar.current
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 27)))
        let nextMonth = try XCTUnwrap(calendar.date(byAdding: .month, value: 1, to: now))
        let id = UUID()
        var history = SubscriptionTraffic()
        history.setQuota(.init(bytes: 101, warningPercent: 80), for: id)
        var main = SubscriptionTrafficSession(subscriptionID: id, applications: [])
        var router = SubscriptionTrafficSession(subscriptionID: id, applications: [])
        history.record(main.delta(.init(proxy: .init(upload: 20, download: 30))), subscriptionID: id, at: now)
        history.record(router.delta(.init(proxy: .init(upload: 10, download: 20))), subscriptionID: id, at: now)
        XCTAssertEqual(history.quotaUsage(for: id, schedule: .init(), now: now).bytes.total, 80)
        XCTAssertNil(history.takeWarning(for: id, now: now))

        history.record(router.delta(.init(proxy: .init(upload: 10, download: 21))), subscriptionID: id, at: now)
        XCTAssertEqual(history.takeWarning(for: id, now: now)?.used, 81)
        var restored = try JSONDecoder().decode(SubscriptionTraffic.self, from: JSONEncoder().encode(history))
        XCTAssertNil(restored.takeWarning(for: id, now: now))
        XCTAssertEqual(restored.quotaUsage(for: id, schedule: .init(), now: nextMonth).bytes.total, 0)
        restored.record(.init(bytes: .init(download: 100)), subscriptionID: id, at: nextMonth)
        XCTAssertNotNil(restored.takeWarning(for: id, now: nextMonth))
        restored.setQuota(nil, for: id)
        XCTAssertNil(restored.takeWarning(for: id, now: nextMonth))
    }

    func testQuotaResetClampsShortMonthAndSeparatesTrafficAtTheConfiguredMinute() throws {
        let schedule = SubscriptionTraffic.ResetSchedule(day: 31, hour: 8, minute: 30)
        let calendar = Calendar(identifier: .gregorian)
        let before = try XCTUnwrap(calendar.date(from: DateComponents(year: 2027, month: 2, day: 28, hour: 8, minute: 29)))
        let reset = before.addingTimeInterval(60)
        let next = try XCTUnwrap(calendar.date(from: DateComponents(year: 2027, month: 3, day: 31, hour: 8, minute: 30)))
        XCTAssertEqual(schedule.cycle(containing: before).next, reset)
        XCTAssertEqual(schedule.cycle(containing: reset).next, next)

        let id = UUID()
        var history = SubscriptionTraffic()
        history.setQuota(.init(bytes: 100, warningPercent: 50, reset: schedule), for: id)
        history.record(.init(bytes: .init(upload: 55)), subscriptionID: id, at: before)
        XCTAssertNotNil(history.takeWarning(for: id, now: before))

        history.record(.init(bytes: .init(download: 40)), subscriptionID: id, at: reset)
        let usage = history.quotaUsage(for: id, schedule: schedule, now: reset)
        XCTAssertEqual(usage.bytes, TrafficBytes(download: 40))
        XCTAssertFalse(usage.incompleteBoundary)
        XCTAssertNil(history.takeWarning(for: id, now: reset))
        history.record(.init(bytes: .init(download: 10)), subscriptionID: id, at: reset.addingTimeInterval(1))
        XCTAssertNotNil(history.takeWarning(for: id, now: reset.addingTimeInterval(1)))
    }

    func testQuotaResetUsesLegacyDefaultAndMarksUnpartitionedHistory() throws {
        let encoded = Data(#"{"bytes":100,"warningPercent":80,"warnedMonth":202611}"#.utf8)
        let legacy = try JSONDecoder().decode(SubscriptionTraffic.Quota.self, from: encoded)
        XCTAssertEqual(legacy.schedule, .init())
        XCTAssertEqual(legacy.warnedMonth, 202611)

        let calendar = Calendar(identifier: .gregorian)
        let old = try XCTUnwrap(calendar.date(from: DateComponents(year: 2027, month: 2, day: 1, hour: 8, minute: 31)))
        let id = UUID()
        var history = SubscriptionTraffic()
        history.record(.init(bytes: .init(download: 80)), subscriptionID: id, at: old)
        let usage = history.quotaUsage(for: id, schedule: .init(day: 1, hour: 8, minute: 30), now: old)
        XCTAssertEqual(usage.bytes.total, 0)
        XCTAssertTrue(usage.incompleteBoundary)
    }

    func testNodeMultiplierBillsBothSourcesWithoutChangingActualUsageOrPastCharges() throws {
        let id = UUID()
        let japan = UUID()
        let other = UUID()
        let calendar = Calendar(identifier: .gregorian)
        let reset = try XCTUnwrap(calendar.date(from: DateComponents(year: 2027, month: 2, day: 1, hour: 8, minute: 30)))
        let schedule = SubscriptionTraffic.ResetSchedule(day: 1, hour: 8, minute: 30)
        var history = SubscriptionTraffic()
        history.setQuota(.init(bytes: 100, warningPercent: 50, reset: schedule), for: id)
        XCTAssertEqual(history.multiplier(for: japan, subscriptionID: id), 100)
        history.setMultipliers([japan: 300, other: 50], for: id)

        var main = SubscriptionTrafficSession(subscriptionID: id, applications: [], nodeID: japan)
        var router = SubscriptionTrafficSession(subscriptionID: id, applications: [], nodeID: other)
        history.record(main.delta(.init(proxy: .init(download: 10))), subscriptionID: id,
                       at: reset.addingTimeInterval(-1), nodeID: main.nodeID)
        history.record(main.delta(.init(proxy: .init(download: 25))), subscriptionID: id,
                       at: reset, nodeID: main.nodeID)
        history.record(router.delta(.init(proxy: .init(upload: 1, download: 1))), subscriptionID: id,
                       at: reset, nodeID: router.nodeID)
        XCTAssertEqual(history.quotaUsage(for: id, schedule: schedule, now: reset).bytes.total, 46)
        XCTAssertNil(history.takeWarning(for: id, now: reset))

        history.setMultipliers([japan: 100], for: id)
        let after = reset.addingTimeInterval(1)
        history.record(main.delta(.init(proxy: .init(download: 29))), subscriptionID: id,
                       at: after, nodeID: main.nodeID)
        let restored = try JSONDecoder().decode(SubscriptionTraffic.self, from: JSONEncoder().encode(history))
        XCTAssertEqual(restored.multiplier(for: japan, subscriptionID: id), 100)
        XCTAssertEqual(restored.multiplier(for: other, subscriptionID: id), 50)
        XCTAssertEqual(restored.quotaUsage(for: id, schedule: schedule, now: after).bytes.total, 50)
        XCTAssertEqual(restored.usage(for: id).bytes, TrafficBytes(upload: 1, download: 30))
        var warningHistory = restored
        XCTAssertEqual(warningHistory.takeWarning(for: id, now: after)?.used, 50)
    }

    func testSubscriptionApplicationIconIdentitySurvivesLegacyAggregation() throws {
        let legacyJSON = Data(#"{"id":"app","name":"Calculator","bytes":{"upload":2,"download":3}}"#.utf8)
        let legacy = try JSONDecoder().decode(SubscriptionTraffic.Application.self, from: legacyJSON)
        XCTAssertNil(legacy.bundleIdentifier)

        var usage = SubscriptionTraffic.Usage(applications: [legacy.id: legacy])
        var current = legacy
        current.bundleIdentifier = "com.apple.calculator"
        usage.add(.init(applications: [current.id: current]))
        usage.add(.init(applications: [legacy.id: legacy]))
        XCTAssertEqual(usage.applications[legacy.id]?.bundleIdentifier, current.bundleIdentifier)
        XCTAssertEqual(usage.applications[legacy.id]?.bytes, TrafficBytes(upload: 6, download: 9))
    }

    func testApplicationWaveformUsesMeasuredHoursWithoutReassigningLegacyBytes() throws {
        struct LegacyHistory: Codable {
            let groups: [UUID: [Int: SubscriptionTraffic.Usage]]
        }
        let group = UUID()
        let now = try XCTUnwrap(Calendar.current.date(bySettingHour: 10, minute: 30, second: 0, of: Date()))
        let day = SubscriptionTraffic.day(now)
        let application = SubscriptionTraffic.Application(id: "fixture", name: "App",
                                                          bytes: TrafficBytes(upload: 2, download: 3))
        let legacy = SubscriptionTraffic.Usage(bytes: TrafficBytes(upload: 10, download: 20),
            applications: [application.id: application], hourlyBytes: [10: TrafficBytes(upload: 10, download: 20)])
        let encoded = try JSONEncoder().encode(LegacyHistory(groups: [group: [day: legacy]]))
        var history = try JSONDecoder().decode(SubscriptionTraffic.self, from: encoded)

        let before = history.applicationWaveform(for: group, days: day...day, now: now)
        XCTAssertEqual(before.interval, .day)
        XCTAssertEqual(before.buckets.first?[application.id], application.bytes)
        history.record(.init(bytes: TrafficBytes(upload: 6, download: 8),
                             applications: [application.id: application]), subscriptionID: group, at: now)

        let decoded = try JSONDecoder().decode(SubscriptionTraffic.self, from: JSONEncoder().encode(history))
        let intraday = decoded.applicationWaveform(for: group, days: day...day, now: now)
        XCTAssertEqual(intraday.interval, .second)
        XCTAssertEqual(intraday.buckets.count, 1)
        XCTAssertEqual(intraday.buckets.first?[application.id], application.bytes)
        XCTAssertEqual(intraday.buckets.first?[SubscriptionTraffic.unattributedApplicationID],
                       TrafficBytes(upload: 4, download: 5))
        let historical = decoded.applicationWaveform(for: group, days: day...day, now: now.addingTimeInterval(86400))
        XCTAssertEqual(historical.interval, .hour)
        XCTAssertEqual(historical.buckets.first?[application.id], application.bytes)
        let total = decoded.applicationWaveform(for: group, days: nil, now: now)
        XCTAssertEqual(total.interval, .second)
        XCTAssertEqual(decoded.usage(for: group).applications[application.id]?.bytes, TrafficBytes(upload: 4, download: 6))
    }

    func testTodayApplicationWaveformIncreasesResolutionAndPreservesTraffic() throws {
        let group = UUID()
        let start = Calendar.current.startOfDay(for: Date())
        let day = SubscriptionTraffic.day(start)
        let app = SubscriptionTraffic.Application(id: "fixture", name: "App", bytes: TrafficBytes(upload: 2, download: 3))
        let unattributed = SubscriptionTraffic.unattributedApplicationID
        var history = SubscriptionTraffic()
        history.record(.init(bytes: app.bytes, applications: [app.id: app]), subscriptionID: group, at: start)
        history.record(.init(bytes: TrafficBytes(upload: 1, download: 5)), subscriptionID: group,
                       at: start.addingTimeInterval(1))

        let initial = history.applicationWaveform(for: group, days: day...day, now: start.addingTimeInterval(1))
        XCTAssertEqual(initial.interval, .second)
        XCTAssertEqual(initial.buckets[0][app.id], app.bytes)
        XCTAssertEqual(initial.buckets[1][unattributed], TrafficBytes(upload: 1, download: 5))

        let fiveSeconds = history.applicationWaveform(for: group, days: day...day, now: start.addingTimeInterval(61))
        XCTAssertEqual(fiveSeconds.interval, .fiveSeconds)
        XCTAssertEqual(fiveSeconds.buckets.count, 13)
        XCTAssertEqual(fiveSeconds.buckets[0][app.id], app.bytes)
        XCTAssertEqual(fiveSeconds.buckets[0][unattributed], TrafficBytes(upload: 1, download: 5))
        XCTAssertTrue(fiveSeconds.buckets[12].isEmpty)

        let minuteSix = start.addingTimeInterval(301)
        history.record(.init(bytes: app.bytes, applications: [app.id: app]), subscriptionID: group, at: minuteSix)
        let restored = try JSONDecoder().decode(SubscriptionTraffic.self, from: JSONEncoder().encode(history))
        let tenSeconds = restored.applicationWaveform(for: group, days: day...day, now: minuteSix)
        XCTAssertEqual(tenSeconds.interval, .tenSeconds)
        XCTAssertEqual(tenSeconds.buckets.count, 31)
        XCTAssertEqual(tenSeconds.buckets[0][app.id], app.bytes)
        XCTAssertEqual(tenSeconds.buckets[30][app.id], app.bytes)

        let hourly = restored.applicationWaveform(for: group, days: day...day, now: start.addingTimeInterval(16 * 3600))
        XCTAssertEqual(hourly.interval, .hour)
        XCTAssertEqual(hourly.buckets.count, 17)
        XCTAssertEqual(hourly.buckets[0][app.id], TrafficBytes(upload: 4, download: 6))
        XCTAssertEqual(hourly.buckets[0][unattributed], TrafficBytes(upload: 1, download: 5))
    }

    func testWideApplicationWaveformRangeUsesAvailableDetailForOneRecordedDay() throws {
        let group = UUID()
        let calendar = Calendar.current
        let now = try XCTUnwrap(calendar.date(bySettingHour: 10, minute: 31, second: 10, of: Date()))
        let yesterday = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: now))
        let range = SubscriptionTraffic.day(yesterday)...SubscriptionTraffic.day(now)
        let bytes = TrafficBytes(upload: 1, download: 2)
        let unattributed = SubscriptionTraffic.unattributedApplicationID
        var history = SubscriptionTraffic()
        history.record(.init(bytes: bytes), subscriptionID: group, at: now.addingTimeInterval(-1))
        history.record(.init(bytes: TrafficBytes(upload: 3, download: 4)), subscriptionID: group, at: now)

        let singleDay = history.applicationWaveform(for: group, days: range, now: now)
        XCTAssertEqual(singleDay.interval, .second)
        XCTAssertEqual(singleDay.buckets.compactMap { $0[unattributed] },
                       [bytes, TrafficBytes(upload: 3, download: 4)])

        var twoDays = SubscriptionTraffic()
        twoDays.record(.init(bytes: bytes), subscriptionID: group, at: yesterday)
        twoDays.record(.init(bytes: TrafficBytes(upload: 4, download: 6)), subscriptionID: group, at: now)
        let multipleDays = twoDays.applicationWaveform(for: group, days: range, now: now)
        XCTAssertEqual(multipleDays.interval, .day)
        XCTAssertEqual(multipleDays.buckets.compactMap { $0[unattributed] },
                       [bytes, TrafficBytes(upload: 4, download: 6)])
    }

    func testTodayApplicationWaveformKeepsExistingFiveMinuteRecords() throws {
        struct LegacyIntraday: Codable {
            let day: Int
            let buckets: [Int: SubscriptionTraffic.ApplicationUsageBucket]
        }
        struct LegacyHistory: Codable {
            let intradayApplications: [UUID: LegacyIntraday]
            let groups: [UUID: [Int: SubscriptionTraffic.Usage]]
        }
        let group = UUID()
        let now = try XCTUnwrap(Calendar.current.date(bySettingHour: 10, minute: 31, second: 0, of: Date()))
        let day = SubscriptionTraffic.day(now)
        let recordedBytes = TrafficBytes(upload: 8, download: 13)
        let legacy = LegacyHistory(intradayApplications: [
            group: LegacyIntraday(day: day, buckets: [126: .init(total: recordedBytes)])
        ], groups: [:])
        var history = try JSONDecoder().decode(SubscriptionTraffic.self, from: JSONEncoder().encode(legacy))
        history.record(.init(bytes: TrafficBytes(upload: 1)), subscriptionID: group, at: now)

        let trend = history.applicationWaveform(for: group, days: day...day, now: now)
        XCTAssertEqual(trend.interval, .fiveMinutes)
        XCTAssertEqual(trend.buckets.count, 1)
        XCTAssertEqual(trend.buckets[0][SubscriptionTraffic.unattributedApplicationID], TrafficBytes(upload: 9, download: 13))
    }

    func testSubscriptionWaveformUsesAdaptiveTotalsUntilThereAreMultipleRecordedDays() throws {
        let group = UUID()
        let midnight = Calendar.current.startOfDay(for: Date())
        let now = midnight.addingTimeInterval(2)
        let yesterday = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -1, to: midnight))
        let day = SubscriptionTraffic.day(now)
        let earlier = TrafficBytes(upload: 40, download: 80)
        let first = TrafficBytes(upload: 10, download: 20)
        let last = TrafficBytes(upload: 13, download: 27)
        var history = SubscriptionTraffic()
        XCTAssertTrue(history.totalsWaveform(for: group, days: day...day, now: now).buckets.isEmpty)

        let app = SubscriptionTraffic.Application(id: "app", name: "App", bytes: TrafficBytes(upload: 50, download: 90))
        history.record(.init(bytes: first, applications: [app.id: app]), subscriptionID: group, at: midnight)
        history.record(.init(bytes: last), subscriptionID: group, at: now)
        let decoded = try JSONDecoder().decode(SubscriptionTraffic.self, from: JSONEncoder().encode(history))
        let today = decoded.totalsWaveform(for: group, days: day...day, now: now)
        let cumulative = decoded.totalsWaveform(for: group, days: nil, now: now)
        XCTAssertEqual(today.interval, .second)
        XCTAssertEqual(today.buckets, [first, TrafficBytes(), last])
        XCTAssertEqual(cumulative.interval, today.interval)
        XCTAssertEqual(cumulative.buckets, today.buckets)

        var multiDay = SubscriptionTraffic()
        multiDay.record(.init(bytes: earlier), subscriptionID: group, at: yesterday)
        multiDay.record(.init(bytes: last), subscriptionID: group, at: now)
        let older = multiDay.totalsWaveform(for: group, days: nil, now: now)
        XCTAssertEqual(older.interval, .day)
        XCTAssertEqual(older.buckets, [earlier, last])
        let legacy = Data(#"{"bytes":{"upload":2,"download":3},"applications":{}}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(SubscriptionTraffic.Usage.self, from: legacy).hourlyBytes)
    }

    func testSubscriptionWaveformSamplesTimedDeltasAndClearsStaleRates() {
        let start = Date()
        var session = SubscriptionTrafficSession(subscriptionID: UUID(), applications: [])
        _ = session.delta(XrayTrafficSnapshot(proxy: TrafficBytes(upload: 100, download: 400)), at: start)
        XCTAssertTrue(session.rates.isEmpty)

        let second = XrayTrafficSnapshot(proxy: TrafficBytes(upload: 140, download: 500))
        _ = session.delta(second, at: start.addingTimeInterval(2), lossRate: 0.05, jitterMs: 12.5)
        XCTAssertEqual(session.rates.last?.bytesPerSecond, TrafficBytes(upload: 20, download: 50))
        XCTAssertEqual(session.rates.last?.lossRate, 0.05)
        XCTAssertEqual(session.rates.last?.jitterMs, 12.5)
        _ = session.delta(second, at: start.addingTimeInterval(3))
        XCTAssertEqual(session.rates.last?.bytesPerSecond, TrafficBytes())
        XCTAssertNil(session.rates.last?.lossRate)
        XCTAssertNil(session.rates.last?.jitterMs)
        XCTAssertEqual(session.rates.count, 2)

        let afterGap = XrayTrafficSnapshot(proxy: TrafficBytes(upload: 180, download: 600))
        let delta = session.delta(afterGap, at: start.addingTimeInterval(34))
        XCTAssertEqual(delta.bytes, TrafficBytes(upload: 40, download: 100))
        XCTAssertTrue(session.rates.isEmpty)
    }

    func testSubscriptionCountersIgnoreDirectBackgroundAndUnrelatedUsers() throws {
        let data = Data("""
            {"stat":[
              {"name":"user>>>hopworld-subscription-total>>>traffic>>>uplink","value":"1200"},
              {"name":"user>>>hopworld-subscription-total>>>traffic>>>downlink","value":2400},
              {"name":"outbound>>>proxy-node>>>traffic>>>downlink","value":99999},
              {"name":"outbound>>>direct>>>traffic>>>downlink","value":99999},
              {"name":"user>>>hopworld-traffic-fixture>>>traffic>>>downlink","value":"1600"},
              {"name":"user>>>hopworld>>>traffic>>>downlink","value":"6000"}
            ]}
            """.utf8)
        let stats = try XCTUnwrap(XrayStatsClient.parse(data))
        XCTAssertEqual(stats.proxy, TrafficBytes(upload: 1200, download: 2400))
        XCTAssertEqual(stats.applications, ["hopworld-traffic-fixture": TrafficBytes(download: 1600)])
    }

    func testRealSingBoxAcceptsGeneratedConfigurationWithoutStartingTUN() async throws {
        guard let path = ProcessInfo.processInfo.environment["HOPWORLD_TEST_SING_BOX"] else {
            throw XCTSkip("设置 HOPWORLD_TEST_SING_BOX 可运行真实核心配置校验")
        }
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        for (captureAll, follow) in [(false, false), (false, true), (true, false)] {
            let app = try ProxyApplication(url: URL(fileURLWithPath: "/usr/bin/curl"))
            let identity = ApplicationTrafficIdentity(application: app)
            let config = try ApplicationProxyConfig.build(applications: [app],
                socksPort: 12001, password: "fixture", bypassExecutables: ["/fixture/xray"],
                captureAll: captureAll, bootstrapDomains: ["node.example"], trafficApplications: [identity],
                locationPaths: follow ? [app.path] : [])
            let route = try XCTUnwrap(config["route"] as? [String: Any])
            let rules = try XCTUnwrap(route["rules"] as? [[String: Any]])
            XCTAssertEqual(rules.first { $0["action"] as? String == "route" && ($0["process_path_regex"] as? [String]) == [app.pathRegex] }?["outbound"] as? String,
                           identity.user)
            let file = directory.appendingPathComponent("config.json")
            try XrayConfigBuilder.writeJSON(config, to: file)
            let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: path), arguments: ["check", "-c", file.path], timeout: 5)
            XCTAssertEqual(result.status, 0, String(decoding: result.output, as: UTF8.self))
            XCTAssertFalse(result.timedOut)
        }
    }

    func testBlockListComesBeforeEveryApplicationRule() throws {
        let app = try ProxyApplication(url: URL(fileURLWithPath: "/usr/bin/curl"))
        let file = URL(fileURLWithPath: "/fixture/blocked.json")
        let config = try ApplicationProxyConfig.build(applications: [app], socksPort: 12001, password: "fixture",
            bypassExecutables: ["/fixture/xray"], locationPaths: [app.path], blockList: file)
        let route = try XCTUnwrap(config["route"] as? [String: Any])
        let rules = try XCTUnwrap(route["rules"] as? [[String: Any]])
        XCTAssertEqual(rules[0]["process_path"] as? [String], ["/fixture/xray"])
        XCTAssertEqual(rules[1]["rule_set"] as? [String], ["blocked-apps"])
        XCTAssertEqual(rules[1]["action"] as? String, "reject")
        XCTAssertEqual((route["rule_set"] as? [[String: Any]])?.first?["path"] as? String, file.path)
    }

    func testBlockedApplicationConnectionsAreFoundByProcess() throws {
        let app = try ProxyApplication(url: URL(fileURLWithPath: "/usr/bin/curl"))
        let control = TunConnectionControl(port: 12002, secret: "fixture")
        let config = try ApplicationProxyConfig.build(applications: [app], socksPort: 12001, password: "fixture",
            bypassExecutables: ["/fixture/xray"], control: control)
        let api = (config["experimental"] as? [String: Any])?["clash_api"] as? [String: String]
        XCTAssertEqual(api, ["external_controller": "127.0.0.1:12002", "secret": "fixture"])
        let paths = ["/usr/bin/curl (leroy)", "/usr/bin/curl", "/usr/bin/curlier (leroy)", "", "/opt/usr/bin/curl (leroy)",
                     "/Applications/Fixture.app/Contents/Resources/codex (leroy)", "/Applications/Fixture (2).app/Contents/MacOS/a (leroy)"]
        let ids = paths.map { _ in UUID() }
        let data = try JSONSerialization.data(withJSONObject: ["connections": zip(ids, paths).map {
            ["id": $0.uuidString.lowercased(), "metadata": ["processPath": $1]] as [String: Any]
        }])
        let found = try TunConnectionControl.connectionIDs(in: data, matching: app.pathRegexes + [#"^/Applications/Fixture\.app/Contents/.*$"#])
        XCTAssertEqual(found, [ids[0], ids[1], ids[5]].map { $0.uuidString.lowercased() })
        XCTAssertEqual(try TunConnectionControl.connectionIDs(in: Data(#"{"connections":null}"#.utf8), matching: [".*"]), [])
    }

    func testRealLocationDNSReachesAuthenticatedProxyOverTCPAndUDP() async throws {
        guard let path = ProcessInfo.processInfo.environment["HOPWORLD_TEST_SING_BOX"] else {
            throw XCTSkip("设置 HOPWORLD_TEST_SING_BOX 可运行定位 DNS 回环测试")
        }
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let ports = try LocalTestPorts(count: 2)
        let (entry, node) = (ports.ports[0], ports.ports[1])
        let app = try ProxyApplication(url: URL(fileURLWithPath: "/usr/bin/dig"))
        var config = try ApplicationProxyConfig.build(applications: [app], socksPort: node,
            password: "fixture", bypassExecutables: ["/fixture/xray"], locationPaths: [app.path])
        // Keep production routing and detour. Only the authenticated mock node can answer.
        // Replace TUN with loopback so no system routes or resolver settings change.
        config["inbounds"] = [
            ["type": "direct", "tag": "entry", "listen": "127.0.0.1", "listen_port": entry,
             "override_address": "127.0.0.1", "override_port": 53],
            ["type": "socks", "tag": "node", "listen": "127.0.0.1", "listen_port": node,
             "users": [["username": "hopworld", "password": "fixture"]]]
        ] as [[String: Any]]
        var dns = try XCTUnwrap(config["dns"] as? [String: Any])
        var servers = try XCTUnwrap(dns["servers"] as? [[String: Any]])
        servers[0]["server"] = "127.0.0.1"
        servers.append(["type": "hosts", "tag": "fixture-dns",
                        "predefined": ["tcp.example": ["192.0.2.123"], "udp.example": ["2001:db8::123"]]])
        dns["servers"] = servers
        dns["rules"] = [["inbound": "node", "action": "route", "server": "fixture-dns"]]
        config["dns"] = dns
        let file = directory.appendingPathComponent("config.json")
        try XrayConfigBuilder.writeJSON(config, to: file)
        ports.release()
        // Avoid an unbounded waitUntilExit on a different executor after dig.
        let core = Task {
            try await ProcessRunner.run(executable: URL(fileURLWithPath: path),
                                        arguments: ["run", "-c", file.path], timeout: 25)
        }
        defer { core.cancel() }
        for (transport, name, type, expected) in [("+tcp", "tcp.example", "A", "192.0.2.123"),
                                                  ("+notcp", "udp.example", "AAAA", "2001:db8::123")] {
            var answer = ""
            for _ in 0..<5 {
                try await Task.sleep(for: .milliseconds(100))
                let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/dig"),
                    arguments: ["+short", "+tries=1", "+timeout=1", transport, "@127.0.0.1", "-p", String(entry), name, type],
                    timeout: 2)
                answer = String(decoding: result.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if result.status == 0 { break }
            }
            XCTAssertEqual(answer, expected)
        }
        core.cancel()
        let result = try await core.value
        XCTAssertTrue(result.cancelled, String(decoding: result.output.suffix(1200), as: UTF8.self))
    }

    func testIsolatedDNSKeepsNodeAndLocalNamesRealAndRotatesPlaceholders() throws {
        let ranges = (0..<ApplicationDNSIsolation.slots).map { ApplicationDNSIsolation(slot: $0).range }
        XCTAssertEqual(ranges.first, "198.18.0.0/18")
        XCTAssertEqual(ranges.last, "198.19.192.0/18")
        XCTAssertEqual(Set(ranges).count, ranges.count)
        XCTAssertEqual(ApplicationDNSIsolation(slot: 0, servers: ["127.0.0.1", "::1", "fe80::1%en0", "192.168.1.1"]).localServer,
                       "192.168.1.1")

        let app = try ProxyApplication(url: URL(fileURLWithPath: "/usr/bin/curl"))
        func config(slot: Int = 1, servers: [String] = ["192.168.1.1"], follow: Bool = false, captureAll: Bool = false) throws -> [String: Any] {
            try ApplicationProxyConfig.build(applications: [app], socksPort: 12001, password: "fixture",
                bypassExecutables: ["/fixture/xray"], captureAll: captureAll, bootstrapDomains: ["node.example"],
                locationPaths: follow ? [app.path] : [],
                dnsIsolation: ApplicationDNSIsolation(slot: slot, servers: servers, domains: ["Office.Example."]))
        }
        let isolated = try config()
        let route = try XCTUnwrap(isolated["route"] as? [String: Any])
        XCTAssertEqual(route["default_domain_resolver"] as? String, "bootstrap-dns")
        let rules = try XCTUnwrap(route["rules"] as? [[String: Any]])
        XCTAssertEqual(rules[1]["action"] as? String, "hijack-dns")
        // Isolation alone must not add the stricter rules of location and Claude protection.
        XCTAssertFalse(rules.contains { $0["action"] as? String == "reject" })
        let dns = try XCTUnwrap(isolated["dns"] as? [String: Any])
        let dnsRules = try XCTUnwrap(dns["rules"] as? [[String: Any]])
        XCTAssertEqual(dnsRules.map { $0["server"] as? String }, ["bootstrap-dns", "local-dns", "app-dns", nil])
        XCTAssertEqual(dnsRules[0]["domain"] as? [String], ["node.example"])
        XCTAssertEqual((dnsRules[1]["domain_suffix"] as? [String])?.contains("office.example"), true)
        XCTAssertEqual(dnsRules[2]["rewrite_ttl"] as? Int, 1)

        let withoutLocal = try XCTUnwrap((try config(servers: [])["dns"] as? [String: Any])?["rules"] as? [[String: Any]])
        XCTAssertEqual(withoutLocal[1]["server"] as? String, "bootstrap-dns")
        let followed = try XCTUnwrap((try config(follow: true)["route"] as? [String: Any])?["rules"] as? [[String: Any]])
        XCTAssertEqual(followed.last?["action"] as? String, "reject")
        // Global mode has one exit for everything and keeps resolving through it.
        let global = try XCTUnwrap((try config(captureAll: true)["dns"] as? [String: Any])?["servers"] as? [[String: Any]])
        XCTAssertFalse(global.contains { $0["type"] as? String == "fakeip" })
    }

    @MainActor
    func testIndependentRoutesPinEveryAvailableNodeForHotSwitching() async throws {
        let app = try ProxyApplication(url: URL(fileURLWithPath: "/usr/bin/curl"))
        let nodes = ["A.example", "b.example", "192.0.2.10", "late.example"].map {
            ProxyNode(name: $0, protocolType: .http, server: $0, port: 443)
        }
        var settings = AppSettings()
        settings.connectionCaptureMode = .applications
        settings.proxyApplications = [app]
        settings.applicationNodePolicies = [app.path: .init(selection: .fixed(nodes[0].id))]
        let routes = ApplicationNodeRoutes()
        var available = Array(nodes.prefix(3))
        routes.availableNodes = { available }
        try routes.prepare(settings: settings, identities: [ApplicationTrafficIdentity(application: app)],
                           binary: URL(fileURLWithPath: "/fixture/xray"))
        XCTAssertEqual(routes.bootstrapDomains, ["a.example", "b.example"])
        available = nodes
        XCTAssertTrue(routes.canResolve(.init(selection: .fixed(nodes[1].id)), for: app.path))
        XCTAssertTrue(routes.canResolve(.init(selection: .fixed(nodes[2].id)), for: app.path))
        XCTAssertFalse(routes.canResolve(.init(selection: .fixed(nodes[3].id)), for: app.path))
        XCTAssertFalse(routes.canResolve(.init(selection: .fixed(nodes[1].id)), for: "/usr/bin/true"))
        await routes.stop()
        XCTAssertTrue(routes.bootstrapDomains.isEmpty)
    }

    func testRealIsolatedDNSHandsTheOriginalNameToTheApplicationNode() async throws {
        guard let path = ProcessInfo.processInfo.environment["HOPWORLD_TEST_SING_BOX"] else {
            throw XCTSkip("设置 HOPWORLD_TEST_SING_BOX 可运行独立解析回环测试")
        }
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let ports = try LocalTestPorts(count: 3)
        let (entry, traffic, node) = (ports.ports[0], ports.ports[1], ports.ports[2])
        let app = try ProxyApplication(url: URL(fileURLWithPath: "/usr/bin/curl"))
        let identity = ApplicationTrafficIdentity(application: app)
        var config = try ApplicationProxyConfig.build(applications: [app], socksPort: 9, password: "main",
            bypassExecutables: ["/fixture/xray"], bootstrapDomains: ["node.example"], trafficApplications: [identity],
            applicationEndpoints: [identity.user: ApplicationNodeEndpoint(port: node, password: "fixture")],
            dnsIsolation: ApplicationDNSIsolation(slot: 1, servers: ["192.0.2.53"]))
        // Loopback listeners replace the TUN, so no system routes or resolver settings change.
        config["log"] = ["level": "info", "timestamp": false]
        config["inbounds"] = [
            ["type": "direct", "tag": "entry", "listen": "127.0.0.1", "listen_port": entry,
             "override_address": "127.0.0.1", "override_port": 53],
            ["type": "socks", "tag": "traffic", "listen": "127.0.0.1", "listen_port": traffic],
            ["type": "socks", "tag": "node", "listen": "127.0.0.1", "listen_port": node,
             "users": [["username": identity.user, "password": "fixture"]]]
        ] as [[String: Any]]
        var route = try XCTUnwrap(config["route"] as? [String: Any])
        var rules = try XCTUnwrap(route["rules"] as? [[String: Any]])
        rules.insert(["inbound": ["node"], "action": "reject"], at: 0)
        // The core cannot look up processes under xctest. check_application_process_routes.py covers that part.
        rules.append(["inbound": ["traffic"], "action": "route", "outbound": identity.user])
        route["rules"] = rules
        config["route"] = route
        var dns = try XCTUnwrap(config["dns"] as? [String: Any])
        dns["servers"] = try XCTUnwrap(dns["servers"] as? [[String: Any]]).map { server -> [String: Any] in
            switch server["tag"] as? String {
            case "bootstrap-dns": ["type": "hosts", "tag": "bootstrap-dns", "predefined": ["node.example": ["192.0.2.9"]]]
            case "local-dns": ["type": "hosts", "tag": "local-dns", "predefined": ["nas.lan": ["192.168.1.9"]]]
            default: server
            }
        }
        config["dns"] = dns
        let file = directory.appendingPathComponent("config.json")
        try XrayConfigBuilder.writeJSON(config, to: file)
        ports.release()
        let core = Task {
            try await ProcessRunner.run(executable: URL(fileURLWithPath: path),
                                        arguments: ["run", "-c", file.path], timeout: 25)
        }
        defer { core.cancel() }
        func dig(_ name: String, _ type: String) async throws -> String {
            for _ in 0..<8 {
                let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/dig"),
                    arguments: ["+noall", "+answer", "+tries=1", "+timeout=1", "@127.0.0.1", "-p", String(entry), name, type], timeout: 2)
                if result.status == 0 { return String(decoding: result.output, as: UTF8.self) }
                try await Task.sleep(for: .milliseconds(150))
            }
            return "unavailable"
        }
        let answer = try await dig("app.example", "A").split(whereSeparator: \.isWhitespace).map(String.init)
        XCTAssertEqual(answer.count, 5, answer.joined(separator: " "))
        let placeholder = try XCTUnwrap(answer.last)
        XCTAssertTrue(placeholder.hasPrefix("198.18."), placeholder)
        XCTAssertEqual(answer[1], "1")
        let ipv6 = try await dig("app.example", "AAAA")
        XCTAssertEqual(ipv6, "")
        let nodeAnswer = try await dig("node.example", "A")
        XCTAssertTrue(nodeAnswer.contains("192.0.2.9"), nodeAnswer)
        let localAnswer = try await dig("nas.lan", "A")
        XCTAssertTrue(localAnswer.contains("192.168.1.9"), localAnswer)
        _ = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/curl"),
            arguments: ["-q", "-s", "-m", "3", "--socks5", "127.0.0.1:\(traffic)", "http://\(placeholder)/"], timeout: 5)
        core.cancel()
        let output = String(decoding: try await core.value.output, as: UTF8.self)
        XCTAssertTrue(output.contains("inbound/socks[node]: [\(identity.user)] inbound connection to app.example:80"), String(output.suffix(2000)))
    }

    @MainActor
    func testTunCoreReusesVerifiedExecutableAndRebuildsAfterTampering() async throws {
        guard SingBoxInstaller.installedVersion != nil else { throw XCTSkip("本地缺少已验证的 sing-box 安装包") }
        let manager = ApplicationProxyManager()
        let first = try await manager.prepareCore()
        let expected = try SingBoxInstaller.digest(first)
        let firstID = try FileManager.default.attributesOfItem(atPath: first.path)[.systemFileNumber] as? NSNumber
        let started = ProcessInfo.processInfo.systemUptime
        let second = try await manager.prepareCore()
        XCTAssertEqual(second, first)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: second.path)[.systemFileNumber] as? NSNumber, firstID)
        print("TUN 已验证核心复用耗时：\(Int((ProcessInfo.processInfo.systemUptime - started) * 1000)) ms")
        try Data("tampered".utf8).write(to: first)
        let rebuilt = try await manager.prepareCore()
        XCTAssertNotEqual(rebuilt, first)
        XCTAssertEqual(try SingBoxInstaller.digest(rebuilt), expected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
    }

    func testRealGlobalDNSAndOutboundsStartWithoutPrivilegedCapture() async throws {
        guard let path = ProcessInfo.processInfo.environment["HOPWORLD_TEST_SING_BOX"] else {
            throw XCTSkip("设置 HOPWORLD_TEST_SING_BOX 可运行真实核心启动校验")
        }
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var config = try ApplicationProxyConfig.build(applications: [], socksPort: 12001,
            password: "fixture", bypassExecutables: ["/fixture/xray"], captureAll: true,
            bootstrapDomains: ["node.example"])
        // Initialize the real DNS/outbound services, without creating a TUN,
        // changing host routes/DNS, or opening any listening socket.
        config.removeValue(forKey: "inbounds")
        let file = directory.appendingPathComponent("config.json")
        try XrayConfigBuilder.writeJSON(config, to: file)
        let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: path),
            arguments: ["run", "-c", file.path], timeout: 2)
        let output = String(decoding: result.output, as: UTF8.self)
        XCTAssertTrue(output.contains("sing-box started"), output)
        XCTAssertTrue(result.timedOut, "Healthy core must remain alive until test teardown: " + output)
    }

    func testXrayApplicationInboundForcesProxyAndUsesPrivateCredentials() async throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let binary = try CoreValidationFixture.copyXray(to: directory)
        let node = ProxyNode(name: "fixture", protocolType: .vless, server: "127.0.0.1", port: 443,
                             uuid: "11111111-1111-4111-8111-111111111111")
        for mode in RoutingMode.allCases {
            let config = try XrayConfigBuilder.build(node: node,
                ports: .init(socksHost: "127.0.0.1", socksPort: 10808, httpHost: "127.0.0.1", httpPort: 10809),
                routingMode: mode, probePort: 12000, applicationProxy: (12001, "fixture-only-password"),
                subscriptionTrafficProxy: (12002, "fixture-only-password"), applicationTrafficUsers: ["hopworld-traffic-fixture"])
            let inbounds = try XCTUnwrap(config["inbounds"] as? [[String: Any]])
            let app = try XCTUnwrap(inbounds.first { $0["tag"] as? String == "application-in" })
            XCTAssertEqual(app["listen"] as? String, "127.0.0.1")
            let settings = try XCTUnwrap(app["settings"] as? [String: Any])
            XCTAssertEqual(settings["auth"] as? String, "password")
            let accounts = try XCTUnwrap(settings["accounts"] as? [[String: String]])
            XCTAssertEqual(accounts.compactMap { $0["user"] }, ["hopworld", "hopworld-traffic-fixture"])
            let rules = try XCTUnwrap((config["routing"] as? [String: Any])?["rules"] as? [[String: Any]])
            let applicationRoute = rules.first { ($0["inboundTag"] as? [String]) == ["application-in"] }
            let probeRoute = rules.first { ($0["inboundTag"] as? [String]) == ["probe-in"] }
            let meterRoute = rules.first { ($0["inboundTag"] as? [String]) == ["subscription-traffic-in"] }
            XCTAssertEqual(applicationRoute?["outboundTag"] as? String, "proxy")
            XCTAssertEqual(meterRoute?["outboundTag"] as? String, "proxy-node")
            XCTAssertEqual(probeRoute?["outboundTag"] as? String, mode == .direct ? "direct" : "proxy-node")
            let file = directory.appendingPathComponent("config.json")
            try XrayConfigBuilder.writeJSON(config, to: file)
            if let binary {
                let valid = try await XrayValidator.validateConfigFile(at: file, xrayURL: binary)
                XCTAssertTrue(valid)
            }
        }
    }

    func testLeaseUsesMonotonicTimeAndRequiresChangingHeartbeat() {
        var lease = TunLeaseWatchdog(lastChange: 0, timeout: 10)
        XCTAssertTrue(lease.isAlive(value: Data([1]), now: 0))
        XCTAssertTrue(lease.isAlive(value: Data([1]), now: 9))
        XCTAssertFalse(lease.isAlive(value: Data([1]), now: 10))
        XCTAssertTrue(lease.isAlive(value: Data([2]), now: 10))
        XCTAssertFalse(lease.isAlive(value: nil, now: 11))
    }

    func testPrivilegedControlRejectsSymlinksHardlinksAndWorldWritableFiles() throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (lease, _) = try controlFiles(directory)
        let symbolic = directory.appendingPathComponent("symbolic")
        try FileManager.default.createSymbolicLink(at: symbolic, withDestinationURL: lease)
        XCTAssertThrowsError(try TunControlFile(path: symbolic.path, uid: getuid(), writable: true))
        let hard = directory.appendingPathComponent("hard")
        try FileManager.default.linkItem(at: lease, to: hard)
        XCTAssertThrowsError(try TunControlFile(path: lease.path, uid: getuid(), writable: true))
        try FileManager.default.removeItem(at: hard)
        try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: lease.path)
        XCTAssertThrowsError(try TunControlFile(path: lease.path, uid: getuid(), writable: true))
    }

    func testSupervisorStopsOwnedChildWhenHeartbeatStops() async throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (leaseURL, statusURL) = try controlFiles(directory)
        let lease = try TunControlFile(path: leaseURL.path, uid: getuid(), writable: false)
        let status = try TunControlFile(path: statusURL.path, uid: getuid(), writable: true)
        let start = ProcessInfo.processInfo.systemUptime
        try await Task.detached {
            try TunSupervisor().run(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"],
                                    lease: lease, status: status, leaseTimeout: 0.2)
        }.value
        let result = try JSONDecoder().decode(TunSessionStatus.self, from: Data(contentsOf: statusURL))
        XCTAssertEqual(result.state, "stopped")
        XCTAssertEqual(result.stopReason, .leaseExpired)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 4)
    }

    func testSupervisorReportsCoreFailureAndStartupTimeout() async throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (leaseURL, statusURL) = try controlFiles(directory)
        let lease = try TunControlFile(path: leaseURL.path, uid: getuid(), writable: false)
        let status = try TunControlFile(path: statusURL.path, uid: getuid(), writable: true)
        try await Task.detached {
            try TunSupervisor().run(executable: URL(fileURLWithPath: "/usr/bin/false"), arguments: [], lease: lease, status: status)
        }.value
        var result = try JSONDecoder().decode(TunSessionStatus.self, from: Data(contentsOf: statusURL))
        XCTAssertEqual(result.state, "failed")
        try await Task.detached {
            try TunSupervisor().run(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"],
                                    lease: lease, status: status, startupTimeout: 0.1)
        }.value
        result = try JSONDecoder().decode(TunSessionStatus.self, from: Data(contentsOf: statusURL))
        XCTAssertEqual(result.state, "failed")
        XCTAssertTrue(result.message.contains("超时"))
    }

    func testStaleLeaseCannotStartCoreAfterDelayedAuthorization() async throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (leaseURL, statusURL) = try controlFiles(directory)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-60)], ofItemAtPath: leaseURL.path)
        let lease = try TunControlFile(path: leaseURL.path, uid: getuid(), writable: false)
        let status = try TunControlFile(path: statusURL.path, uid: getuid(), writable: true)
        // Invalid executable proves it is never launched.
        try await Task.detached {
            try TunSupervisor().run(executable: URL(fileURLWithPath: "/does-not-exist"), arguments: [], lease: lease, status: status)
        }.value
        let result = try JSONDecoder().decode(TunSessionStatus.self, from: Data(contentsOf: statusURL))
        XCTAssertEqual(result.state, "stopped")
        XCTAssertEqual(result.stopReason, .leaseExpired)
    }

    func testSupervisorSignalStopDoesNotLaunchPendingCore() async throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (leaseURL, statusURL) = try controlFiles(directory)
        let lease = try TunControlFile(path: leaseURL.path, uid: getuid(), writable: false)
        let status = try TunControlFile(path: statusURL.path, uid: getuid(), writable: true)
        for signal in [SIGTERM, SIGINT] {
            let supervisor = TunSupervisor()
            supervisor.requestStop(signal: signal)
            let result = try await Task.detached {
                try supervisor.run(executable: URL(fileURLWithPath: "/does-not-exist"), arguments: [],
                                   lease: lease, status: status)
            }.value

            XCTAssertEqual(result.state, "stopped")
            XCTAssertEqual(result.stopReason, .systemSignal)
            XCTAssertEqual(result.signal, signal)
            XCTAssertTrue(result.message.contains(signal == SIGTERM ? "SIGTERM" : "SIGINT"))
        }
    }

    func testSupervisorKeepsFirstSignalAndItsSender() async throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (leaseURL, statusURL) = try controlFiles(directory)
        let lease = try TunControlFile(path: leaseURL.path, uid: getuid(), writable: false)
        let status = try TunControlFile(path: statusURL.path, uid: getuid(), writable: true)
        let supervisor = TunSupervisor()
        supervisor.requestStop(signal: SIGTERM, senderPID: 12345, senderUID: 501, senderName: "first-sender")
        supervisor.requestStop(signal: SIGINT, senderPID: 54321, senderUID: 0, senderName: "later-sender")

        let result = try await Task.detached {
            try supervisor.run(executable: URL(fileURLWithPath: "/does-not-exist"), arguments: [],
                               lease: lease, status: status)
        }.value
        let published = try JSONDecoder().decode(TunSessionStatus.self, from: Data(contentsOf: statusURL))
        for value in [result, published] {
            XCTAssertEqual(value.state, "stopped")
            XCTAssertEqual(value.stopReason, .systemSignal)
            XCTAssertEqual(value.signal, SIGTERM)
            XCTAssertEqual(value.signalSenderPID, 12345)
            XCTAssertEqual(value.signalSenderUID, 501)
            XCTAssertEqual(value.signalSenderName, "first-sender")
            XCTAssertTrue(value.message.contains("first-sender"))
            XCTAssertTrue(value.message.contains("12345"))
            XCTAssertFalse(value.message.contains("later-sender"))
            XCTAssertFalse(value.allowsAutomaticRecovery)
        }
    }

    func testSupervisorExplicitStopIsNotOverwrittenByLaterSignal() async throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (leaseURL, statusURL) = try controlFiles(directory)
        let lease = try TunControlFile(path: leaseURL.path, uid: getuid(), writable: false)
        let status = try TunControlFile(path: statusURL.path, uid: getuid(), writable: true)
        let supervisor = TunSupervisor()
        supervisor.requestStop()
        supervisor.requestStop(signal: SIGTERM, senderPID: 12345, senderUID: 501, senderName: "later-sender")

        let result = try await Task.detached {
            try supervisor.run(executable: URL(fileURLWithPath: "/does-not-exist"), arguments: [],
                               lease: lease, status: status)
        }.value
        XCTAssertEqual(result.state, "stopped")
        XCTAssertEqual(result.stopReason, .requested)
        XCTAssertNil(result.signal)
        XCTAssertNil(result.signalSenderPID)
        XCTAssertNil(result.signalSenderUID)
        XCTAssertNil(result.signalSenderName)
        XCTAssertFalse(result.message.contains("later-sender"))
        XCTAssertFalse(result.allowsAutomaticRecovery)
    }

    func testSupervisorUnlinkStopsImmediatelyAndStatusWriteStaysOnOpenedFile() async throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (leaseURL, statusURL) = try controlFiles(directory)
        let lease = try TunControlFile(path: leaseURL.path, uid: getuid(), writable: false)
        let status = try TunControlFile(path: statusURL.path, uid: getuid(), writable: true)
        let task = Task.detached {
            try TunSupervisor().run(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"], lease: lease, status: status)
        }
        try await Task.sleep(nanoseconds: 150_000_000)
        try FileManager.default.removeItem(at: leaseURL)
        try await task.value
        let result = try JSONDecoder().decode(TunSessionStatus.self, from: Data(contentsOf: statusURL))
        XCTAssertEqual(result.state, "stopped")
        let victim = directory.appendingPathComponent("untouched")
        try Data("unchanged".utf8).write(to: victim)
        try FileManager.default.removeItem(at: statusURL)
        try FileManager.default.createSymbolicLink(at: statusURL, withDestinationURL: victim)
        status.publish(.init(state: "stopped", message: "fixture"))
        XCTAssertEqual(try String(contentsOf: victim), "unchanged")
    }

    func testRuntimeDirectoryAcceptsBothMacOSPathSpellings() {
        for path in ["/private/var/run/hopworld-tun.fixture", "/var/run/hopworld-tun.fixture"] {
            let directory = URL(fileURLWithPath: path, isDirectory: true)
            XCTAssertTrue(TunRuntimeDirectory.hasExpectedLocation(directory), path)
            XCTAssertTrue(TunRuntimeDirectory.hasExpectedLocation(directory.resolvingSymlinksInPath()), path)
        }
        for path in ["/tmp/hopworld-tun.fixture", "/private/var/run/hopworld-tun.",
                     "/private/var/run/hopworld-tun.fixture/nested", "/private/var/run/hopworld-tun-evil"] {
            XCTAssertFalse(TunRuntimeDirectory.hasExpectedLocation(URL(fileURLWithPath: path)), path)
        }
    }

    func testRuntimeDirectoryStillRequiresRootPrivateDirectory() {
        XCTAssertTrue(TunRuntimeDirectory.hasSafeOwnership(owner: 0, mode: mode_t(S_IFDIR | 0o700)))
        XCTAssertFalse(TunRuntimeDirectory.hasSafeOwnership(owner: 501, mode: mode_t(S_IFDIR | 0o700)))
        XCTAssertFalse(TunRuntimeDirectory.hasSafeOwnership(owner: 0, mode: mode_t(S_IFDIR | 0o750)))
        XCTAssertFalse(TunRuntimeDirectory.hasSafeOwnership(owner: 0, mode: mode_t(S_IFREG | 0o700)))
        XCTAssertFalse(TunRuntimeDirectory.hasSafeOwnership(owner: 0, mode: mode_t(S_IFLNK | 0o700)))
    }

    func testLaunchReportsEarlySupervisorExitWithoutWaitingForTunTimeout() async throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        // Use the system shell directly so first-execution policy scanning of
        // a freshly created executable does not consume the startup deadline.
        try FileManager.default.createSymbolicLink(atPath: directory.appendingPathComponent("supervisor").path,
                                                   withDestinationPath: "/bin/sh")
        let executable = directory.appendingPathComponent("fixture.sh")
        try Data("#!/bin/sh\necho fixture-startup-error >&2\nexit 42\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let command = (["set -eu", "runtime=" + TunAuthorizationCommand.shellQuote(directory.path)] +
            TunAuthorizationCommand.launchCommands(lease: executable,
                status: directory.appendingPathComponent("status"), uid: getuid())).joined(separator: "\n")
        let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", command], timeout: 4)
        XCTAssertEqual(result.status, 1)
        XCTAssertFalse(result.timedOut)
        let output = String(decoding: result.output, as: UTF8.self)
        XCTAssertTrue(output.contains("42"), output)
        XCTAssertTrue(output.contains("fixture-startup-error"), output)
    }

    func testBackgroundLaunchSurvivesParentExitAndHangupWithoutTerminal() async throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        // Use the system shell directly so first-execution policy scanning of
        // a freshly created executable does not consume the startup deadline.
        try FileManager.default.createSymbolicLink(atPath: directory.appendingPathComponent("supervisor").path,
                                                   withDestinationPath: "/bin/sh")
        let executable = directory.appendingPathComponent("fixture.sh")
        let pidFile = directory.appendingPathComponent("pid")
        let completed = directory.appendingPathComponent("completed")
        let fixture = "#!/bin/sh\necho $$ > " + TunAuthorizationCommand.shellQuote(pidFile.path) +
            "\n/bin/sleep 3\necho done > " + TunAuthorizationCommand.shellQuote(completed.path) + "\n"
        try Data(fixture.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let command = (["set -eu", "runtime=" + TunAuthorizationCommand.shellQuote(directory.path)] +
            TunAuthorizationCommand.launchCommands(lease: executable,
                status: directory.appendingPathComponent("status"), uid: getuid())).joined(separator: "\n")
        // ProcessRunner uses pipes, with no PTY. The launching shell must exit
        // while its child stays alive and has no inherited output pipe open.
        let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", command], timeout: 4)
        XCTAssertEqual(result.status, 0, String(decoding: result.output, as: UTF8.self))
        XCTAssertFalse(result.timedOut)
        let pid = try XCTUnwrap(Int32(String(contentsOf: pidFile).trimmingCharacters(in: .whitespacesAndNewlines)))
        guard pid > 1 else { return XCTFail("Invalid fixture PID") }
        XCTAssertEqual(kill(pid, SIGHUP), 0)
        for _ in 0..<30 {
            if FileManager.default.fileExists(atPath: completed.path) { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertEqual(try String(contentsOf: completed).trimmingCharacters(in: .whitespacesAndNewlines), "done")
    }

    func testSupervisorPublishesReadyBeforeQuietChildExits() async throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (leaseURL, statusURL) = try controlFiles(directory)
        let lease = try TunControlFile(path: leaseURL.path, uid: getuid(), writable: false)
        let status = try TunControlFile(path: statusURL.path, uid: getuid(), writable: true)
        let supervisor = TunSupervisor()
        let task = Task.detached {
            try supervisor.run(executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", """
                    echo 'INFO[0000] [123 1ms] router: found process path: /private/test-client, user: fixture'
                    echo 'INFO[0000] [456 1ms] router: failed to search process: process not found'
                    echo 'sing-box started'
                    exec /bin/sleep 5
                    """],
                lease: lease, status: status, startupTimeout: 2)
        }
        var running = false
        for _ in 0..<15 {
            try await Task.sleep(nanoseconds: 100_000_000)
            if let data = try? Data(contentsOf: statusURL),
               let value = try? JSONDecoder().decode(TunSessionStatus.self, from: data), value.state == "running" {
                XCTAssertEqual(value.processCounts, .init(identified: 1, unidentified: 1))
                XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("test-client"))
                running = true
                break
            }
        }
        supervisor.requestStop()
        let result = try await task.value
        XCTAssertTrue(running, "Must see readiness without waiting for EOF or a full output buffer")
        XCTAssertEqual(result.state, "stopped")
        XCTAssertEqual(result.stopReason, .requested)
        XCTAssertNil(result.signal)
    }

    func testShellQuotingRoundTripDoesNotExecuteInjectedText() async throws {
        let value = "space ' \" ; $(echo INJECTED) `id`\n中文"
        let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "printf %s " + TunAuthorizationCommand.shellQuote(value)], timeout: 3)
        XCTAssertEqual(String(decoding: result.output, as: UTF8.self), value)
        let script = TunAuthorizationCommand.appleScript("echo \"value\"\nexit 0")
        XCTAssertTrue(script.contains("with administrator privileges"))
        XCTAssertTrue(script.contains("\\n"))
    }

    func testHelperLaunchScriptDoesNotEmbedASession() throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let supervisor = directory.appendingPathComponent("HopWorldTunSupervisor")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: supervisor)
        let script = try TunAuthorizationCommand.makeHelper(supervisor: supervisor, uid: getuid())
        XCTAssertTrue(script.contains("--serve \(getuid())"))
        XCTAssertTrue(script.contains(TunHelperChannel.socketPath))
        XCTAssertTrue(script.contains("with administrator privileges"))
        XCTAssertFalse(script.contains("config.json"))
        let framed = try TunHelperChannel.frame(TunHelperRequest(op: "ping"))
        let payload = try TunHelperChannel.payload(from: framed)
        XCTAssertEqual(try JSONDecoder().decode(TunHelperRequest.self, from: payload).op, "ping")
    }

    func testAuthorizationWaitUsesHelperBeforeScriptExits() async throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let socket = "/tmp/hw-auth-\(getpid()).sock"
        unlink(socket)
        defer { unlink(socket) }
        let server = TunHelperServer()
        let finished = expectation(description: "helper exit")
        Thread {
            _ = server.serve(owner: getuid(), socketPath: socket, idleTimeout: 5)
            finished.fulfill()
        }.start()
        let start = ProcessInfo.processInfo.systemUptime
        let client = try await TunHelperAuthorizationWait.wait(timeout: 3, connect: {
            try TunHelperClient.connect(socket, timeout: 0.3)
        }, authorization: { nil })
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 2)
        XCTAssertTrue(client.ping())
        client.quitAndClose()
        await fulfillment(of: [finished], timeout: 3)
    }

    func testAuthorizationWaitReportsDeniedScriptImmediately() async throws {
        let result = ProcessRunResult(status: 1, output: Data("不允许".utf8), timedOut: false, cancelled: false)
        let start = ProcessInfo.processInfo.systemUptime
        do {
            _ = try await TunHelperAuthorizationWait.wait(timeout: 10, connect: {
                throw CocoaError(.fileReadNoPermission)
            }, authorization: { .success(result) })
            XCTFail("拒绝授权应立即失败")
        } catch let error as ApplicationProxyError {
            XCTAssertTrue(error.localizedDescription.contains("不允许"))
            XCTAssertTrue(error.localizedDescription.contains("退出码 1"))
        }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 2)
    }

    func testStageRejectsMismatchedDigest() throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = directory.appendingPathComponent("runtime")
        try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let files = try sessionFiles(directory)
        var request = try startRequest(files)
        request.binaryDigest = String(repeating: "ab", count: 32)
        XCTAssertThrowsError(try TunHelperServer.stage(request, owner: getuid(), runtime: runtime))
        request = try startRequest(files)
        request.binary = directory.path + "/../" + directory.lastPathComponent + "/" + files.binary.lastPathComponent
        XCTAssertThrowsError(try TunHelperServer.stage(request, owner: getuid(), runtime: runtime))
    }

    func testResidentHelperServesSecondStartWithoutAnotherLaunch() async throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let socket = "/tmp/hw-tun-\(getpid()).sock"
        unlink(socket)
        defer { unlink(socket) }
        let server = TunHelperServer()
        let finished = expectation(description: "helper exit")
        Thread {
            _ = server.serve(owner: getuid(), socketPath: socket, idleTimeout: 8) {
                let runtime = directory.appendingPathComponent("run-" + UUID().uuidString)
                try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                return runtime
            }
            finished.fulfill()
        }.start()
        let client = try TunHelperClient.connect(socket, timeout: 3)
        XCTAssertTrue(client.ping())
        let rejected = try sessionFiles(directory.appendingPathComponent("bad"))
        var bad = try startRequest(rejected)
        bad.binaryDigest = String(repeating: "cd", count: 32)
        let refusal = try client.request(bad, timeout: 3)
        XCTAssertFalse(refusal.ok)
        XCTAssertTrue(client.ping())
        let executed = directory.appendingPathComponent("executed-cores")
        for name in ["one", "two", "updated"] {
            let files = try sessionFiles(directory.appendingPathComponent(name), recordExecutableAt: executed)
            if name == "updated" {
                let handle = try FileHandle(forWritingTo: files.binary)
                try handle.seekToEnd()
                try handle.write(contentsOf: Data("# updated core\n".utf8))
                try handle.close()
            }
            let lease = try FileHandle(forUpdating: files.lease)
            let pulse = Task {
                while !Task.isCancelled {
                    var value = DispatchTime.now().uptimeNanoseconds
                    _ = withUnsafeBytes(of: &value) { pwrite(lease.fileDescriptor, $0.baseAddress, $0.count, 0) }
                    do { try await Task.sleep(nanoseconds: 200_000_000) } catch { return }
                }
            }
            let response = try client.request(try startRequest(files), timeout: 5)
            XCTAssertTrue(response.ok, response.message)
            var running = false
            for _ in 0..<40 {
                if let data = try? Data(contentsOf: files.status),
                   let state = try? JSONDecoder().decode(TunSessionStatus.self, from: data), state.state == "running" {
                    running = true
                    break
                }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            XCTAssertTrue(running, name)
            pulse.cancel()
            try? FileManager.default.removeItem(at: files.lease)
            try? lease.close()
            var stopped = false
            for _ in 0..<40 {
                if let data = try? Data(contentsOf: files.status),
                   let state = try? JSONDecoder().decode(TunSessionStatus.self, from: data),
                   state.state == "stopped" || state.state == "failed" {
                    stopped = true
                    break
                }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            XCTAssertTrue(stopped, name)
            let stop = try client.request(TunHelperRequest(op: "stop"), timeout: 3)
            XCTAssertTrue(stop.ok, stop.message)
            let paths = try String(contentsOf: executed).split(separator: "\n").map(String.init)
            XCTAssertEqual(paths.count, name == "one" ? 1 : name == "two" ? 2 : 3)
            XCTAssertFalse(FileManager.default.fileExists(atPath: URL(fileURLWithPath: paths.last!).deletingLastPathComponent()
                .appendingPathComponent("config.json").path), "会话结束不能保留含密码的配置")
            let originalDigest = try SingBoxInstaller.digest(files.binary)
            try Data("tampered".utf8).write(to: files.binary)
            var tampered = try startRequest(files)
            tampered.binaryDigest = originalDigest
            XCTAssertFalse(try client.request(tampered, timeout: 3).ok, "复用已验证核心也必须检查每次请求的源文件")
        }
        let paths = try String(contentsOf: executed).split(separator: "\n").map(String.init)
        XCTAssertEqual(paths[0], paths[1], "重复连接必须使用同一个已验证可执行文件")
        XCTAssertNotEqual(paths[1], paths[2], "核心变化必须建立新的验证副本")
        client.quitAndClose()
        await fulfillment(of: [finished], timeout: 3)
        XCTAssertTrue(paths.allSatisfy { !FileManager.default.fileExists(atPath: $0) })
    }

    func testResidentHelperShutdownDuringPreparationRejectsStart() async throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let socket = "/tmp/hw-stop-start-\(getpid()).sock"
        unlink(socket)
        defer { unlink(socket) }
        let files = try sessionFiles(directory.appendingPathComponent("session"))
        let originalStatus = try Data(contentsOf: files.status)
        let server = TunHelperServer()
        let finished = expectation(description: "stopped helper exit")
        Thread {
            _ = server.serve(owner: getuid(), socketPath: socket, idleTimeout: 8) {
                let runtime = directory.appendingPathComponent("run")
                try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                server.requestStop()
                return runtime
            }
            finished.fulfill()
        }.start()
        let client = try TunHelperClient.connect(socket, timeout: 3)
        defer { client.close() }
        let response = try client.request(try startRequest(files), timeout: 3)

        XCTAssertFalse(response.ok, "整体停止后不能接受待启动会话")
        XCTAssertTrue(response.message.contains("正在停止"), response.message)
        await fulfillment(of: [finished], timeout: 3)
        XCTAssertEqual(try Data(contentsOf: files.status), originalStatus, "未启动核心，不应发布运行状态")
    }

    @MainActor
    func testSlowTunStopKeepsAuthorizedHelperReusable() async throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let socket = "/tmp/hw-slow-stop-\(getpid()).sock"
        unlink(socket)
        defer { unlink(socket) }
        let server = TunHelperServer()
        let finished = expectation(description: "helper exit")
        Thread {
            _ = server.serve(owner: getuid(), socketPath: socket, idleTimeout: 8) {
                let runtime = directory.appendingPathComponent("run-" + UUID().uuidString)
                try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                return runtime
            }
            finished.fulfill()
        }.start()
        let client = try TunHelperClient.connect(socket, timeout: 3)
        defer { client.quitAndClose() }
        let files = try sessionFiles(directory.appendingPathComponent("slow"), ignoresTermination: true)
        let response = try client.request(try startRequest(files), timeout: 5)
        XCTAssertTrue(response.ok, response.message)
        var running = false
        for _ in 0..<40 {
            if let data = try? Data(contentsOf: files.status),
               let state = try? JSONDecoder().decode(TunSessionStatus.self, from: data), state.state == "running" {
                running = true
                break
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertTrue(running)

        let manager = ApplicationProxyManager(helper: client, activeSession: files.lease.deletingLastPathComponent())
        let started = ProcessInfo.processInfo.systemUptime
        let stopped = await manager.stop()

        XCTAssertTrue(stopped)
        XCTAssertGreaterThanOrEqual(ProcessInfo.processInfo.systemUptime - started, 2.5)
        XCTAssertTrue(client.ping(), "慢停止不能把已授权辅助服务误判失效，否则下次连接会重复授权")
        client.quitAndClose()
        await fulfillment(of: [finished], timeout: 3)
    }

    private struct SessionFiles {
        let binary: URL
        let config: URL
        let lease: URL
        let status: URL
    }

    private func sessionFiles(_ directory: URL, ignoresTermination: Bool = false, recordExecutableAt: URL? = nil) throws -> SessionFiles {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let binary = directory.appendingPathComponent("core.sh")
        let trap = ignoresTermination ? "trap '' TERM\n" : ""
        let record = recordExecutableAt.map { "printf '%s\\n' \"$0\" >> \(TunAuthorizationCommand.shellQuote($0.path))\n" } ?? ""
        try Data("#!/bin/sh\n\(trap)\(record)echo 'sing-box started'\nexec /bin/sleep 30\n".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        let config = directory.appendingPathComponent("config.json")
        XCTAssertTrue(FileManager.default.createFile(atPath: config.path, contents: Data("{}\n".utf8), attributes: [.posixPermissions: 0o600]))
        let lease = directory.appendingPathComponent("lease")
        let status = directory.appendingPathComponent("status.json")
        for file in [lease, status] {
            XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: Data("pulse".utf8), attributes: [.posixPermissions: 0o600]))
        }
        return SessionFiles(binary: binary, config: config, lease: lease, status: status)
    }

    private func startRequest(_ files: SessionFiles) throws -> TunHelperRequest {
        TunHelperRequest(op: "start", binary: files.binary.path, config: files.config.path, lease: files.lease.path,
                         status: files.status.path, binaryDigest: try SingBoxInstaller.digest(files.binary),
                         configDigest: try SingBoxInstaller.digest(files.config))
    }
}
