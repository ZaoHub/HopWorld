import XCTest

final class LocationRouteTests: XCTestCase {
    func testSafariExtensionRegistrationReadsThePathColumn() {
        let path = "/private/tmp/Hop World/HopWorld.app/Contents/PlugIns/HopWorldSafariLocation.appex"
        XCTAssertEqual(SafariExtensionRegistration.registeredPath(
            in: "     com.hopworld.app.SafariLocation(2.1.1)\t98E2F711\t2026-12-25 16:57:48 +0000\t\(path)\n (1 plug-in)\n"), path)
        XCTAssertNil(SafariExtensionRegistration.registeredPath(in: "  (no matches)\n"))
    }

    func testLaunchSheetSeparatesTimeZoneAndLanguageForEachApp() throws {
        let region = try XCTUnwrap(LocationEnvironment(countryCode: "KR", timeZoneID: "Asia/Seoul"))
        let defaults = ApplicationLaunchOptions()
        var byApp = ["first": defaults, "second": defaults]
        byApp["first"]?.language = false
        byApp["second"]?.timeZone = false
        let zone = try XCTUnwrap(byApp["first"])
        let language = try XCTUnwrap(byApp["second"])
        XCTAssertEqual(zone.variables(region), ["TZ": "Asia/Seoul"])
        XCTAssertNil(language.variables(region)["TZ"])
        XCTAssertEqual(language.variables(region)["LANGUAGE"], "ko_KR")
        XCTAssertEqual(defaults.variables(region), region.variables)
        for chromium in [true, false] {
            XCTAssertEqual(zone.arguments(region, chromium: chromium), [])
            XCTAssertEqual(language.arguments(region, chromium: chromium), region.launchArguments(chromium: chromium))
        }
        XCTAssertEqual(ApplicationLaunchOptions(timeZone: false, language: false).variables(region), [:])
    }

    func testLaunchConfirmationAllowsOnlyAnExpectedReconnectToTheSameExit() throws {
        let region = try XCTUnwrap(LocationEnvironment(countryCode: "KR", timeZoneID: "Asia/Seoul"))
        let target = ApplicationLaunchTarget(marker: "initial", node: UUID(), ip: "192.0.2.2", environment: region)
        let same = ApplicationLaunchTarget(marker: "reconnected", node: target.node, ip: target.ip, environment: region)
        XCTAssertTrue(target.accepts(target, afterReapplying: false))
        XCTAssertFalse(target.accepts(same, afterReapplying: false))
        XCTAssertTrue(target.accepts(same, afterReapplying: true))
        let other = try XCTUnwrap(LocationEnvironment(countryCode: "JP", timeZoneID: "Asia/Tokyo"))
        for changed in [
            ApplicationLaunchTarget(marker: same.marker, node: UUID(), ip: target.ip, environment: region),
            ApplicationLaunchTarget(marker: same.marker, node: target.node, ip: "192.0.2.3", environment: region),
            ApplicationLaunchTarget(marker: same.marker, node: target.node, ip: target.ip, environment: other)
        ] {
            XCTAssertFalse(target.accepts(changed, afterReapplying: true))
        }
    }

    func testRegionalSettingsUseObservedZoneAndOnlyUnambiguousFallbacks() throws {
        let korean = try XCTUnwrap(LocationEnvironment(countryCode: "kr", timeZoneID: "Asia/Seoul"))
        XCTAssertEqual(korean.languageTag, "ko-KR")
        XCTAssertEqual(korean.localeID, "ko_KR")
        XCTAssertEqual(korean.acceptLanguage, "ko-KR,ko")
        XCTAssertEqual(korean.variables["TZ"], "Asia/Seoul")
        XCTAssertEqual(korean.launchArguments(chromium: true), ["--lang=ko-KR", "--accept-lang=ko-KR,ko"])
        XCTAssertEqual(korean.launchArguments(chromium: false), ["-AppleLanguages", "(\"ko-KR\")", "-AppleLocale", "ko_KR"])
        XCTAssertEqual(LocationEnvironment(countryCode: "KR", timeZoneID: nil), korean)
        XCTAssertNil(LocationEnvironment(countryCode: "US", timeZoneID: nil))
        XCTAssertNil(LocationEnvironment(countryCode: "KR", timeZoneID: "America/New_York"))
        XCTAssertNil(LocationEnvironment(countryCode: "KR", timeZoneID: "../../etc"))
        XCTAssertNil(LocationEnvironment(countryCode: "ko-KR", timeZoneID: "Asia/Seoul"))
        XCTAssertEqual(LocationEnvironment(countryCode: "US", timeZoneID: "America/Los_Angeles")?.languageTag, "en-US")
        XCTAssertEqual(LocationEnvironment(countryCode: "JP", timeZoneID: "Asia/Tokyo")?.languageTag, "ja-JP")
    }

    @MainActor
    func testStandaloneLaunchConfinesSettingsToTheChildProcess() async throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("report")
        let output = directory.appendingPathComponent("report.txt")
        let script = """
        #!/bin/sh
        printf '%s/%s' "$TZ" "$LANGUAGE" > "$0.txt"
        """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let selection = try ProxyApplication(url: executable)
        let launcher = ApplicationLauncher()
        let host = ProcessInfo.processInfo.environment
        let region = try XCTUnwrap(LocationEnvironment(countryCode: "KR", timeZoneID: "Asia/Seoul"))
        try await launcher.launch(selection, environment: region)
        for _ in 0..<100 {
            if launcher.status(path: selection.path, environment: region) == .ready { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(try String(contentsOf: output, encoding: .utf8), "Asia/Seoul/ko_KR")
        XCTAssertEqual(ProcessInfo.processInfo.environment["TZ"], host["TZ"])
        XCTAssertEqual(ProcessInfo.processInfo.environment["LANGUAGE"], host["LANGUAGE"])
    }

    func testRunningApplicationIsComparedWithTheCurrentNodeRegion() throws {
        let seoul = try XCTUnwrap(LocationEnvironment(countryCode: "KR", timeZoneID: "Asia/Seoul"))
        let tokyo = try XCTUnwrap(LocationEnvironment(countryCode: "JP", timeZoneID: "Asia/Tokyo"))
        func launched(_ variables: [String]) -> LaunchedRegion? {
            LaunchedRegion(processArguments: [1, 0, 0, 0] + (["/App", "", "", "App"] + variables).flatMap { Array($0.utf8) + [0] })
        }
        func matches(_ variables: [String], _ target: LocationEnvironment) throws -> Bool {
            try XCTUnwrap(launched(["HOME=/u"] + variables)).matches(target, systemTimeZone: "Asia/Shanghai", systemLanguage: "zh-Hans-CN")
        }
        XCTAssertTrue(try matches(["TZ=Asia/Seoul", "LANGUAGE=ko_KR"], seoul))
        XCTAssertFalse(try matches(["TZ=Asia/Seoul", "LANGUAGE=ko_KR"], tokyo))
        // Only the value the user chose to pass is compared.
        XCTAssertTrue(try matches(["TZ=Asia/Seoul"], seoul))
        XCTAssertFalse(try matches(["LANGUAGE=ko_KR"], tokyo))
        // Opened from the Dock: the system values apply.
        XCTAssertFalse(try matches([], seoul))
        XCTAssertTrue(try matches([], XCTUnwrap(LocationEnvironment(countryCode: "CN", timeZoneID: "Asia/Shanghai"))))
        XCTAssertNil(launched([]), "读不到环境变量时不能判断")
    }

    func testRunningProcessReportsTheRegionItWasLaunchedWith() throws {
        // System binaries hide their variables, so read this test host.
        let own = try XCTUnwrap(LaunchedRegion(pid: getpid()))
        XCTAssertEqual(own.timeZoneID, ProcessInfo.processInfo.environment["TZ"])
        XCTAssertEqual(own.localeID, ProcessInfo.processInfo.environment["LANGUAGE"])
    }

    func testProviderTimeZoneFieldsAndEnrichment() async throws {
        for fields in [#""location":{"timezone":"Asia/Seoul"}"#, #""timezone":"Asia/Seoul""#, #""time_zone":"Asia/Seoul""#] {
            let detail = try XCTUnwrap(ExitIPTester.parseGeoJSON(Data("{\"ip\":\"192.0.2.12\",\"country_code\":\"KR\",\(fields)}".utf8)))
            XCTAssertEqual(detail.timeZoneID, "Asia/Seoul")
            let same = await ExitIPTester.completingNetworkType(.init(ip: detail.ip, countryCode: "KR")) { _ in detail }
            XCTAssertEqual(same.timeZoneID, "Asia/Seoul")
            let different = await ExitIPTester.completingNetworkType(.init(ip: detail.ip, countryCode: "US")) { _ in detail }
            XCTAssertNil(different.timeZoneID)
        }
    }

    func testRegionalSettingsRequireLiveMatchingEvidenceAndConsistentFamilies() {
        let now = Date()
        let exit = PluginEgress(ip: "192.0.2.1", family: "IPv4", country: "US", city: nil, observedAt: now, countryCode: "US")
        let v6 = PluginEgress(ip: "2001:db8::1", family: "IPv6", country: "US", city: nil, observedAt: now, countryCode: "US")
        let connection = PluginConnectionSnapshot(sessionId: UUID(), generation: 9, sequence: 12,
            connectionState: "connected", routeScope: .explicitProxyRoute, opaqueNodeId: UUID(), routePolicyRevision: 2,
            observedAt: now, supportedFamilies: ["IPv4", "IPv6"], observations: [exit, v6])
        func resolve(sequence: UInt64 = 12, status: LocationHostReadout.TargetStatus = .observed,
                     expiry: TimeInterval = 60, otherZone: String? = nil, target: PluginEgress? = nil) -> LocationEnvironment? {
            let state = LocationHostReadout(applicationRefs: ["app"], followsApplication: true, target: target ?? exit, sessionId: connection.sessionId,
                generation: 9, sequence: sequence, targetStatus: status, targetExpiresAt: now.addingTimeInterval(expiry), independent: [:])
            var zones = [exit.id: "America/New_York"]
            zones[v6.id] = otherZone
            return LocationEnvironment.resolve(state, connection: connection, timeZones: zones, now: now)
        }
        XCTAssertEqual(resolve()?.timeZoneID, "America/New_York")
        XCTAssertNil(resolve(sequence: 11))
        XCTAssertNil(resolve(status: .ambiguous))
        XCTAssertNil(resolve(expiry: -1))
        XCTAssertNil(resolve(otherZone: "America/Chicago"))
        XCTAssertNil(resolve(target: PluginEgress(ip: exit.ip, family: exit.family, country: "US", city: nil, observedAt: now)))
    }

    func testBrowserEnvironmentOnlyIssuesFixedCommandsAndPreservesUserAgent() throws {
        let params = ["latitude": 37.5, "longitude": 127.0, "accuracy": 5000.0]
        let region = try XCTUnwrap(LocationEnvironment(countryCode: "KR", timeZoneID: "Asia/Seoul"))
        let input = PluginBrowserPlan.Command(method: "Emulation.setGeolocationOverride", params: params)
        let plan = try XCTUnwrap(BrowserLocationOverride(position: input, environment: region))
        XCTAssertEqual(plan.operations.map(\.method), ["Emulation.setTimezoneOverride", "Emulation.setLocaleOverride",
                                                     "Emulation.setUserAgentOverride", "Emulation.setGeolocationOverride"])
        XCTAssertEqual(plan.operations[0].params["timezoneId"] as? String, "Asia/Seoul")
        XCTAssertEqual(plan.operations[1].params["locale"] as? String, "ko_KR")
        XCTAssertEqual(plan.operations[2].params["acceptLanguage"] as? String, "ko-KR,ko")
        XCTAssertEqual(plan.operations[2].params["userAgent"] as? String, "")
        XCTAssertNil(BrowserLocationOverride(position: .init(method: "Runtime.evaluate", params: params), environment: region))
        let clear = try XCTUnwrap(BrowserLocationOverride(position: input, environment: nil))
        XCTAssertEqual(clear.operations[0].params["timezoneId"] as? String, "")
        XCTAssertEqual(clear.operations[2].params["acceptLanguage"] as? String, "")
    }

    func testLocationRequiresTheLiveProtectedRouteForEachFollowedApplication() throws {
        let app = try ProxyApplication(url: URL(fileURLWithPath: "/usr/bin/curl"))
        let other = try ProxyApplication(url: URL(fileURLWithPath: "/usr/bin/true"))
        func judgment(_ protected: Set<String>, bypass: [String] = []) -> PluginApplicationRoute.Judgment {
            let routes = ApplicationProxyConfig.processRoutes(applications: [app, other], bypassExecutables: bypass,
                captureAll: false, trafficApplications: [], locationPaths: protected)
            return LocationRouteEvidence.judgment(selection: "id", executable: app.path, saved: true, draft: nil,
                status: .connected, mode: .applications, routing: .rules, processRoutes: routes,
                requiredLocationPath: app.path)
        }
        XCTAssertEqual(judgment([]), .pendingCapture)
        XCTAssertEqual(judgment([other.path]), .pendingCapture)
        XCTAssertEqual(judgment([app.path]), .matched)
        XCTAssertEqual(judgment([app.path, other.path], bypass: [app.path]), .directByPolicy)
    }

    func testLocationCapturesSharedDNSBeforePrivateBypassAndProtectsOnlyFollowedPaths() throws {
        let safari = try ProxyApplication(url: URL(fileURLWithPath: "/Applications/Safari.app"))
        let other = try ProxyApplication(url: URL(fileURLWithPath: "/usr/bin/curl"))
        let apps = [safari, other]
        let identities = ApplicationTrafficIdentity.identities(configured: apps, running: [], processes: [])
        let config = try ApplicationProxyConfig.build(applications: apps, socksPort: 12001, password: "fixture",
            bypassExecutables: ["/fixture/xray"], bootstrapDomains: ["node.example"],
            trafficApplications: identities, locationPaths: [safari.path, "/missing"])
        let tun = try XCTUnwrap((config["inbounds"] as? [[String: Any]])?.first)
        XCTAssertEqual(tun["dns_mode"] as? String, "hijack")
        XCTAssertEqual((tun["address"] as? [String])?.count, 2)
        let route = try XCTUnwrap(config["route"] as? [String: Any])
        XCTAssertEqual(route["default_domain_resolver"] as? String, "remote-dns")
        XCTAssertEqual(route["final"] as? String, "direct")
        let rules = try XCTUnwrap(route["rules"] as? [[String: Any]])
        XCTAssertEqual(rules[0]["process_path"] as? [String], ["/fixture/xray"])
        XCTAssertEqual(rules[1]["port"] as? [Int], [53])
        XCTAssertEqual(rules[1]["action"] as? String, "hijack-dns")
        XCTAssertNil(rules[1]["network"])
        XCTAssertNil(rules[1]["process_path_regex"])
        XCTAssertFalse(rules.contains { $0["port"] != nil && $0["outbound"] as? String == "direct" })
        XCTAssertEqual(rules[2]["action"] as? String, "reject")
        XCTAssertEqual(rules[2]["ip_is_private"] as? Bool, true)
        XCTAssertEqual(Set(try XCTUnwrap(rules[2]["process_path_regex"] as? [String])),
                       [safari.pathRegex, ProxyApplication.webKitNetworkingPattern])
        XCTAssertEqual(rules[3]["ip_is_private"] as? Bool, true)
        XCTAssertEqual(rules[3]["outbound"] as? String, "direct")
        for identity in identities {
            XCTAssertEqual(rules.first { $0["outbound"] as? String == identity.user }?["process_path_regex"] as? [String],
                           identity.pathRegexes)
        }
        XCTAssertEqual(rules.last?["action"] as? String, "reject")
        XCTAssertEqual(rules.last?["invert"] as? Bool, true)
        XCTAssertEqual(rules.last?["process_path_regex"] as? [String], ["^/"])
        let dns = try XCTUnwrap(config["dns"] as? [String: Any])
        XCTAssertEqual(dns["final"] as? String, "remote-dns")
        XCTAssertEqual((dns["servers"] as? [[String: Any]])?.first?["detour"] as? String, "selected-apps")
        let dnsRules = try XCTUnwrap(dns["rules"] as? [[String: Any]])
        XCTAssertEqual(dnsRules.count, 1)
        XCTAssertEqual(dnsRules.first?["domain"] as? [String], ["node.example"])
        XCTAssertEqual(dnsRules.first?["server"] as? String, "bootstrap-dns")
    }

    func testStaleFollowedPathCannotChangeOrdinaryCapture() throws {
        let app = try ProxyApplication(url: URL(fileURLWithPath: "/usr/bin/curl"))
        let config = try ApplicationProxyConfig.build(applications: [app], socksPort: 12001, password: "fixture",
            bypassExecutables: ["/fixture/xray"], locationPaths: ["/missing"])
        let rules = try XCTUnwrap((config["route"] as? [String: Any])?["rules"] as? [[String: Any]])
        XCTAssertNil(config["dns"])
        XCTAssertFalse(rules.contains { $0["action"] as? String == "reject" })
        XCTAssertEqual(rules.last?["outbound"] as? String, "selected-apps")
    }

    func testFollowedSafariCoversWebKitWithoutSubscriptionAttribution() throws {
        let safari = try ProxyApplication(url: URL(fileURLWithPath: "/Applications/Safari.app"))
        let routes = ApplicationProxyConfig.processRoutes(applications: [safari], bypassExecutables: [],
            captureAll: false, trafficApplications: [], locationPaths: [safari.path])
        XCTAssertTrue(routes.locationPatterns.contains(ProxyApplication.webKitNetworkingPattern))
        XCTAssertTrue(routes.proxiesPublicTraffic(executable:
            "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.Networking.xpc/Contents/MacOS/com.apple.WebKit.Networking"))
    }

    func testUsesLiveApplicationRuleIncludingHelpersAndBypass() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("Example + [Test].app")
        let binary = app.appendingPathComponent("Contents/MacOS/Main")
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": "Main"], format: .xml, options: 0)
        try plist.write(to: app.appendingPathComponent("Contents/Info.plist"))
        let selection = try ProxyApplication(url: app)
        let canonical = binary.resolvingSymlinksInPath().path
        let helper = selection.path + "/Contents/Helpers/Helper"
        let bypass = selection.path + "/Contents/Helpers/Core"
        let separate = try ProxyApplication(url: URL(fileURLWithPath: "/usr/bin/true"))
        let rules = ApplicationProxyConfig.processRoutes(applications: [selection, separate], bypassExecutables: [bypass],
                                                       captureAll: false, trafficApplications: [])
        XCTAssertTrue(rules.proxiesPublicTraffic(executable: canonical))
        XCTAssertTrue(rules.proxiesPublicTraffic(executable: helper))
        XCTAssertTrue(rules.proxiesPublicTraffic(executable: separate.path))
        XCTAssertFalse(rules.proxiesPublicTraffic(executable: separate.path + "-other"))
        XCTAssertFalse(rules.proxiesPublicTraffic(executable: bypass))
        XCTAssertFalse(rules.proxiesPublicTraffic(executable: selection.path + ".other/Contents/Helpers/Helper"))
        XCTAssertFalse(rules.proxiesPublicTraffic(executable: "/usr/bin/unlisted"))
        XCTAssertEqual(LocationRouteEvidence.judgment(selection: "id", executable: helper, saved: false, draft: nil,
                                                       status: .connected, mode: .applications, routing: .rules,
                                                       processRoutes: rules), .matched)
        XCTAssertEqual(LocationRouteEvidence.judgment(selection: "id", executable: bypass, saved: true, draft: nil,
                                                       status: .connected, mode: .applications, routing: .rules,
                                                       processRoutes: rules), .directByPolicy)
        XCTAssertEqual(LocationRouteEvidence.judgment(selection: "id", executable: "/usr/bin/unlisted", saved: false, draft: true,
                                                       status: .connected, mode: .applications, routing: .rules,
                                                       processRoutes: rules), .pendingSave)
        XCTAssertEqual(LocationRouteEvidence.judgment(selection: "id", executable: "/usr/bin/unlisted", saved: true, draft: nil,
                                                       status: .connected, mode: .applications, routing: .rules,
                                                       processRoutes: rules), .pendingCapture)
        XCTAssertEqual(LocationRouteEvidence.judgment(selection: "id", executable: nil, saved: true, draft: nil,
                                                       status: .connected, mode: .applications, routing: .rules,
                                                       processRoutes: rules), .unrecognized)
        XCTAssertEqual(LocationRouteEvidence.judgment(selection: "id", executable: helper, saved: true, draft: nil,
                                                       status: .connected, mode: .systemProxy, routing: .direct,
                                                       processRoutes: nil), .directByPolicy)
    }

    func testBrowserTransportOnlyForwardsValidGeolocationCommands() {
        let params = ["latitude": 37.3541, "longitude": -121.9552, "accuracy": 5_000]
        XCTAssertTrue(PluginBrowserPlan.Command(method: "Emulation.setGeolocationOverride", params: params).allowedToForward)
        XCTAssertFalse(PluginBrowserPlan.Command(method: "Browser.setPermission", params: params).allowedToForward)
        XCTAssertFalse(PluginBrowserPlan.Command(method: "Emulation.setGeolocationOverride",
                                                params: ["latitude": 91, "longitude": 0, "accuracy": 3]).allowedToForward)
    }

    func testRouteCandidatesRequireCurrentSessionObservationAndUnexpiredLease() throws {
        let now = Date(), session = UUID()
        let exit = PluginEgress(ip: "192.0.2.10", family: "IPv4", country: "KR", city: "Seoul",
                                observedAt: now, latitude: 37.5, longitude: 127, countryCode: "KR")
        let connection = PluginConnectionSnapshot(sessionId: session, generation: 1, sequence: 2,
            connectionState: "connected", routeScope: .explicitProxyRoute, opaqueNodeId: UUID(), routePolicyRevision: 1,
            observedAt: now, supportedFamilies: ["IPv4"], observations: [exit])
        let due = now.addingTimeInterval(120)
        let fix = PluginSafariPlan.Fix(latitude: 37.5, longitude: 127, accuracy: 18, expiresAt: due)
        func snapshot(id: UUID = session, sequence: UInt64 = 2, observation: UUID? = nil,
                      deadline: Date = due, status: LocationHostReadout.TargetStatus = .observed) -> LocationHostReadout {
            .init(applicationRefs: ["a"], followsApplication: true, target: nil, sessionId: id, generation: 1, sequence: sequence,
                  targetStatus: .pending, targetExpiresAt: nil,
                  independent: ["a": .init(status: status, observationId: observation ?? exit.id, expiresAt: deadline, fix: fix)])
        }
        let resolved = try XCTUnwrap(snapshot().resolved("a", connection: connection))
        XCTAssertEqual(resolved.target, exit)
        XCTAssertEqual(resolved.validated(fix, connection: connection)?.command.params["accuracy"], 18)
        XCTAssertNil(snapshot(id: UUID()).resolved("a", connection: connection))
        XCTAssertNil(snapshot(sequence: 1).resolved("a", connection: connection))
        XCTAssertNil(snapshot(observation: UUID()).resolved("a", connection: connection))
        XCTAssertNil(snapshot(deadline: now.addingTimeInterval(901)).resolved("a", connection: connection))
        XCTAssertNil(snapshot().resolved("a", connection: connection, now: due))
        XCTAssertNil(snapshot().resolved("unknown", connection: connection))
        XCTAssertNil(snapshot(status: .ambiguous).resolved("a", connection: connection)?.target)
        XCTAssertNil(resolved.validated(.init(latitude: 37, longitude: 127, accuracy: 10, expiresAt: due), connection: connection))
        XCTAssertNil(resolved.validated(.init(latitude: 37.5, longitude: 127, accuracy: 10, expiresAt: due.addingTimeInterval(1)), connection: connection))
        XCTAssertNil(resolved.validated(fix, connection: connection, now: due))
    }

    func testFixedBrowserCandidateRequiresExactSavedPositionAndBoundedLease() throws {
        let now = Date(), id = "com.apple.Safari"
        let saved = try XCTUnwrap(FixedLocationPosition(latitude: "37.5", longitude: "127"))
        func candidate(_ duration: Double = 60, _ latitude: Double = 37.5, accuracy: Double = 20) -> PluginSafariPlan.Fix? {
            let fix = PluginSafariPlan.Fix(latitude: latitude, longitude: 127, accuracy: accuracy,
                                          expiresAt: now.addingTimeInterval(duration))
            let plan = PluginBrowserPlan(bundleIdentifiers: [], safari: id, fix: nil, fixed: [id: fix])
            return plan.fixedFix(for: id, matching: saved, now: now)
        }
        XCTAssertEqual(candidate()?.accuracy, 20)
        XCTAssertNil(candidate(60, 12))
        XCTAssertNil(candidate(0))
        XCTAssertNil(candidate(121))
        XCTAssertNil(candidate(accuracy: .nan))
    }

    @MainActor
    func testDetachedBrowserWaitIsBoundedAndCancelledByAnUpdateOrRevocation() async throws {
        let session = PluginBrowserSession(applicationPath: "/fixture/Browser.app")
        defer { session.stop() }
        let command = PluginBrowserPlan.Command(method: "Emulation.setGeolocationOverride",
            params: ["latitude": 37.45, "longitude": 126.7, "accuracy": 10])
        let expiry = Date().addingTimeInterval(60)
        session.update(command: command, expiresAt: expiry, proxyPort: 8100)
        XCTAssertFalse(session.waitForBrowserPlan(proxyPort: 8100, until: expiry))
        session.useSystemLocation()
        XCTAssertFalse(session.waitForBrowserPlan(proxyPort: 8101, until: expiry))
        XCTAssertFalse(session.waitForBrowserPlan(proxyPort: 8100, until: .distantPast))
        XCTAssertTrue(session.waitForBrowserPlan(proxyPort: 8100, until: expiry))
        let deadline = try XCTUnwrap(session.waitingForPlanUntil)
        XCTAssertLessThanOrEqual(deadline.timeIntervalSinceNow, 3)
        XCTAssertTrue(session.waitForBrowserPlan(proxyPort: 8100, until: expiry))
        XCTAssertEqual(session.waitingForPlanUntil, deadline)
        XCTAssertEqual(session.phase, .waiting)
        session.update(command: command, expiresAt: expiry, proxyPort: 8100)
        XCTAssertNil(session.waitingForPlanUntil)
        XCTAssertEqual(session.phase, .ready)
        session.useSystemLocation()
        XCTAssertTrue(session.waitForBrowserPlan(proxyPort: 8100, until: expiry))
        session.stop()
        XCTAssertNil(session.waitingForPlanUntil)
        XCTAssertFalse(session.waitForBrowserPlan(proxyPort: 8100, until: expiry))

        session.update(command: command, expiresAt: expiry, proxyPort: 8100)
        session.useSystemLocation()
        XCTAssertTrue(session.waitForBrowserPlan(proxyPort: 8100, until: Date().addingTimeInterval(0.1)))
        for _ in 0..<100 where session.waitingForPlanUntil != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(session.waitingForPlanUntil)
        XCTAssertFalse(session.waitForBrowserPlan(proxyPort: 8100, until: expiry))
    }

    func testBrowserTargetSurvivesOnlyUnchangedExitRefresh() {
        let session = UUID()
        let node = UUID()
        let now = Date()
        func observation(_ ip: String = "198.51.100.2", latitude: Double = 37, at date: Date) -> PluginEgress {
            PluginEgress(ip: ip, family: "IPv4", country: "US", city: nil,
                         observedAt: date, latitude: latitude, longitude: -121)
        }
        func connection(_ sequence: UInt64, sessionId: UUID = session, nodeId: UUID = node,
                        policyRevision: UInt64 = 1, status: ConnectionStatus = .connected,
                        observations: [PluginEgress]) -> PluginConnectionSnapshot {
            PluginConnectionSnapshot(sessionId: sessionId, generation: 1, sequence: sequence,
                                     connectionState: status.rawValue, routeScope: .explicitProxyRoute,
                                     opaqueNodeId: nodeId, routePolicyRevision: policyRevision,
                                     observedAt: now, supportedFamilies: ["IPv4"], observations: observations)
        }
        let original = connection(1, observations: [observation(at: now)])
        let fresh = [observation(at: now.addingTimeInterval(60))]

        XCTAssertTrue(original.canKeepBrowserTarget(during: connection(2, observations: fresh)))
        XCTAssertFalse(original.canKeepBrowserTarget(during: connection(2, observations: [])))
        XCTAssertFalse(original.canKeepBrowserTarget(during: connection(2, status: .disconnected, observations: fresh)))
        XCTAssertFalse(original.canKeepBrowserTarget(during: connection(2, sessionId: UUID(), observations: fresh)))
        XCTAssertFalse(original.canKeepBrowserTarget(during: connection(2, nodeId: UUID(), observations: fresh)))
        XCTAssertFalse(original.canKeepBrowserTarget(during: connection(2, policyRevision: 2, observations: fresh)))
        XCTAssertFalse(original.canKeepBrowserTarget(during: connection(2, observations: [observation("198.51.100.3", at: now)])))
        XCTAssertFalse(original.canKeepBrowserTarget(during: connection(2, observations: [observation(latitude: 38, at: now)])))
    }

    func testExitMapKeepsLastPinDuringObservationCatchUp() {
        let now = Date()
        let pin = ExitMapHold.Pin(ip: "203.0.113.8", latitude: 35.6812, longitude: 139.7671,
                                  expiresAt: now.addingTimeInterval(60))
        let sameIP: Set<String> = ["203.0.113.8"]
        XCTAssertEqual(ExitMapHold.visible(live: pin, held: nil, stateMissing: false, connected: true,
                                           observationIPs: sameIP, now: now), pin)
        XCTAssertEqual(ExitMapHold.visible(live: nil, held: pin, stateMissing: true, connected: true,
                                           observationIPs: sameIP, now: now), pin)
        XCTAssertNil(ExitMapHold.visible(live: nil, held: pin, stateMissing: true, connected: true,
                                         observationIPs: ["203.0.113.9"], now: now))
        XCTAssertNil(ExitMapHold.visible(live: nil, held: pin, stateMissing: false, connected: true,
                                         observationIPs: sameIP, now: now))
        XCTAssertNil(ExitMapHold.visible(live: nil, held: pin, stateMissing: true, connected: false,
                                         observationIPs: sameIP, now: now))
        XCTAssertNil(ExitMapHold.visible(live: nil, held: pin, stateMissing: true, connected: true,
                                         observationIPs: [], now: now))
        XCTAssertNil(ExitMapHold.visible(live: nil, held: pin, stateMissing: true, connected: true,
                                         observationIPs: sameIP, now: now.addingTimeInterval(61)))
    }

    func testClaudeWarningRequiresFreshKnownUnsupportedRegions() {
        let now = Date()
        func exit(_ code: String?, family: String = "IPv4", age: TimeInterval = 0) -> PluginEgress {
            PluginEgress(ip: family == "IPv4" ? "198.51.100.1" : "2001:db8::1", family: family,
                         country: nil, city: nil, observedAt: now.addingTimeInterval(-age), countryCode: code)
        }
        XCTAssertEqual(ClaudeRegionPolicy.unsupportedRegions(in: [exit("cn")], now: now), ["CN"])
        XCTAssertEqual(ClaudeRegionPolicy.unsupportedRegions(in: [exit("JP")], now: now), [])
        XCTAssertEqual(ClaudeRegionPolicy.unsupportedRegions(in: [exit("US"), exit("PR", family: "IPv6")], now: now), [])
        XCTAssertEqual(ClaudeRegionPolicy.unsupportedRegions(in: [exit("CN"), exit("US", family: "IPv6")], now: now), [])
        XCTAssertEqual(ClaudeRegionPolicy.unsupportedRegions(in: [exit("CN"), exit("HK", family: "IPv6")], now: now), ["CN", "HK"])
        XCTAssertEqual(ClaudeRegionPolicy.unsupportedRegions(in: [exit("CN"), exit(nil, family: "IPv6")], now: now), [])
        XCTAssertEqual(ClaudeRegionPolicy.unsupportedRegions(in: [exit("ZZ")], now: now), [])
        XCTAssertEqual(ClaudeRegionPolicy.unsupportedRegions(in: [exit("CN", age: 900)], now: now), [])
    }

    func testExitFamiliesAndScope() {
        XCTAssertEqual(LocationRouteEvidence.family(of: "198.51.100.2"), "IPv4")
        XCTAssertEqual(LocationRouteEvidence.family(of: "2001:db8::2"), "IPv6")
        XCTAssertNil(LocationRouteEvidence.family(of: "example.org"))
        XCTAssertEqual(PluginRouteScope.scope(status: .connected, mode: .applications, routing: .rules), .explicitProxyRoute)
        XCTAssertEqual(PluginRouteScope.scope(status: .connected, mode: .globalTun, routing: .global), .defaultTunnel)
        XCTAssertEqual(PluginRouteScope.scope(status: .disconnecting, mode: .applications, routing: .rules), .unknown)
    }

    func testFollowedSelectionDropsAppsThatLeftTheCurrentList() {
        XCTAssertEqual(LocationRouteEvidence.retainedFollowedApplications(["a", "b", "c"], available: ["c", "a"]), ["a", "c"])
        XCTAssertEqual(LocationRouteEvidence.retainedFollowedApplications(["gone"], available: []), [])
        XCTAssertEqual(LocationRouteEvidence.retainedFollowedApplications([], available: ["a"]), [])
    }

    func testFollowSelectionStoresEveryReferenceInTheService() {
        let selection = LocationFollowSelection(references: ["first", "b"], enabled: true)
        XCTAssertEqual(selection.patch, ["applicationRefs": "first,b", "followsApplication": "true"])
        XCTAssertFalse(selection.matches(nil))
        XCTAssertFalse(LocationFollowSelection(references: [], enabled: true).enabled)
    }

    func testFollowDraftKeepsLaunchRuleLocalAndAppliesOnlyEffectiveProtectionChanges() {
        let original = LocationFollowDraft(references: [], enabled: false, requiresLaunchHere: true)
        var draft = original
        draft.references = ["b", "a", "b"]
        XCTAssertEqual(draft.selection.patch, ["applicationRefs": "b,a", "followsApplication": "false"])
        XCTAssertEqual(draft.protectedReferences, original.protectedReferences)
        draft.enabled = true
        draft.requiresLaunchHere = false
        XCTAssertEqual(draft.selection.patch, ["applicationRefs": "b,a", "followsApplication": "true"])
        XCTAssertEqual(draft.protectedReferences, ["a", "b"])
        let active = draft
        draft.references = ["a", "b"]
        draft.requiresLaunchHere = true
        XCTAssertEqual(draft.protectedReferences, active.protectedReferences)
        draft.references = []
        XCTAssertEqual(draft.selection.patch, ["applicationRefs": "", "followsApplication": "false"])
        XCTAssertTrue(draft.protectedReferences.isEmpty)
        XCTAssertEqual(original, LocationFollowDraft(references: [], enabled: false, requiresLaunchHere: true))
    }

    func testFollowDraftRejectsStaleServicePermissionsAndRemovedApplications() {
        let token = UUID()
        let grants: Set<PluginPermission> = [.connectionEvents, .egress]
        let original = LocationFollowDraft(references: ["a"], enabled: true, requiresLaunchHere: true,
                                         source: .init(service: token, revision: 3, grants: grants))
        var draft = original
        draft.references.append("b")
        draft.requiresLaunchHere = false
        func accepted(_ current: LocationFollowDraft?) -> Bool {
            draft.canReplace(original, current: current, available: ["a", "b"])
        }
        XCTAssertTrue(accepted(original))
        XCTAssertFalse(accepted(nil))
        XCTAssertFalse(draft.canReplace(original, current: original, available: ["a"]))
        var changed = original
        changed.source = .init(service: UUID(), revision: 3, grants: grants)
        XCTAssertFalse(accepted(changed))
        changed.source = .init(service: token, revision: 4, grants: grants)
        XCTAssertFalse(accepted(changed))
        changed.source = .init(service: token, revision: 3, grants: grants.union([.browserTest]))
        XCTAssertFalse(accepted(changed))
        changed.source = .init(service: token, revision: 3, grants: [.connectionEvents])
        XCTAssertFalse(changed.canReplace(changed, current: changed, available: ["a"]))
        changed = original
        changed.requiresLaunchHere = false
        XCTAssertFalse(accepted(changed))
        changed = original
        changed.references = []
        XCTAssertFalse(accepted(changed))
    }

    func testFollowDraftRequiresAcknowledgementOfBothListAndSwitch() {
        let draft = LocationFollowDraft(references: ["a", "b"], enabled: true, requiresLaunchHere: false)
        func reply(_ refs: [String], _ enabled: Bool) -> LocationHostReadout {
            .init(applicationRefs: refs, followsApplication: enabled, target: nil, sessionId: nil, generation: nil,
                  sequence: nil, targetStatus: nil, targetExpiresAt: nil, independent: [:])
        }
        XCTAssertFalse(draft.selection.matches(nil))
        XCTAssertFalse(draft.selection.matches(reply(["a"], true)))
        XCTAssertFalse(draft.selection.matches(reply(["a", "b"], false)))
        XCTAssertTrue(draft.selection.matches(reply(["a", "b"], true)))
    }

    func testIndependentEvidencePreservesLocatedAddressesAndReplacesCountryCentroids() throws {
        let now = Date()
        var node = ApplicationNodeStatus(nodeID: UUID(), started: now)
        node.recordEgress(.init(ip: "192.0.2.11", countryCode: "US", countryName: "United States",
                               latitude: 37.751, longitude: -97.822, timeZoneID: "America/Chicago"), at: now)
        XCTAssertNil(node.located("192.0.2.11"))
        node.recordEgress(.init(ip: "192.0.2.11", countryCode: "MY", countryName: "Malaysia", city: "Kuala Lumpur",
                               latitude: 3.14, longitude: 101.69, timeZoneID: "Asia/Kuala_Lumpur"), at: now)
        let id = try XCTUnwrap(node.egress.first?.id)
        node.recordEgress(.init(ip: "192.0.2.11", countryCode: "KR", countryName: "Korea", city: "Seoul",
                               latitude: 37.5, longitude: 127, timeZoneID: "Asia/Seoul"), at: now.addingTimeInterval(60))
        XCTAssertEqual(node.egress.first?.id, id)
        XCTAssertEqual(node.egress.first?.latitude, 3.14)
        XCTAssertEqual(node.egressTimeZones[id], "Asia/Kuala_Lumpur")
        XCTAssertEqual(node.egress.first?.observedAt, now.addingTimeInterval(60))
    }

    func testFollowedSafariKeepsSharedWebKitOnItsIndependentNode() throws {
        let safari = try ProxyApplication(url: URL(fileURLWithPath: "/Applications/Safari.app"))
        let other = try ProxyApplication(url: URL(fileURLWithPath: "/usr/bin/curl"))
        let webKit = ProxyApplication.webKitNetworkingPattern
        let identities = [ApplicationTrafficIdentity(application: other, outsidePatterns: [webKit]),
                          ApplicationTrafficIdentity(application: safari)]
        let endpoints = [identities[1].user: ApplicationNodeEndpoint(port: 12002, password: "own")]
        func owner(following paths: Set<String>) throws -> [String] {
            let config = try ApplicationProxyConfig.build(applications: [safari, other], socksPort: 12001, password: "fixture",
                bypassExecutables: ["/fixture/xray"], trafficApplications: identities, applicationEndpoints: endpoints,
                locationPaths: paths)
            let rules = try XCTUnwrap((config["route"] as? [String: Any])?["rules"] as? [[String: Any]])
            return rules.filter { ($0["process_path_regex"] as? [String])?.contains(webKit) == true }
                .compactMap { $0["outbound"] as? String }
        }
        XCTAssertEqual(try owner(following: [safari.path]).first, identities[1].user)
        XCTAssertFalse(try owner(following: [safari.path]).contains(identities[0].user))
        XCTAssertEqual(try owner(following: []).first, identities[0].user)
    }

    @MainActor
    func testFollowedApplicationsCanUseIndependentNodes() async throws {
        let apps = try ["/usr/bin/curl", "/usr/bin/true"].map { try ProxyApplication(url: URL(fileURLWithPath: $0)) }
        let identities = apps.map { ApplicationTrafficIdentity(application: $0) }
        let binary = FileManager.default.temporaryDirectory.appendingPathComponent("unused-xray")
        var settings = AppSettings()
        settings.connectionCaptureMode = .applications
        settings.proxyApplications = apps
        for selection in [ApplicationNodePolicy.Selection.automatic, .fixed(UUID())] {
            let routes = ApplicationNodeRoutes()
            settings.applicationNodePolicies = [apps[0].path: ApplicationNodePolicy(selection: selection)]
            try routes.prepare(settings: settings, identities: identities, binary: binary)
            let config = try ApplicationProxyConfig.build(applications: apps, socksPort: 12001, password: "fixture",
                bypassExecutables: [binary.path], trafficApplications: identities, applicationEndpoints: routes.endpoints,
                locationPaths: Set(apps.map(\.path)))
            let outbounds = try XCTUnwrap(config["outbounds"] as? [[String: Any]])
            func port(_ user: String) -> Int? { outbounds.first { $0["tag"] as? String == user }?["server_port"] as? Int }
            XCTAssertEqual(port(identities[0].user), routes.endpoints[identities[0].user]?.port)
            XCTAssertEqual(port(identities[1].user), 12001)
            XCTAssertNotNil(routes.endpoints[identities[0].user])
            XCTAssertNil(routes.endpoints[identities[1].user])
            await routes.stop()
        }
    }

    func testSecondLaunchYieldsToTheEarlierInstance() {
        let earlier = Date(timeIntervalSince1970: 10)
        let later = Date(timeIntervalSince1970: 20)
        XCTAssertEqual(
            HopWorldSingleInstance.existingProcessID(
                currentPID: 30,
                others: [
                    (pid: 30, launchDate: later, terminated: false, prohibited: false),
                    (pid: 10, launchDate: earlier, terminated: false, prohibited: false),
                    (pid: 20, launchDate: later, terminated: true, prohibited: false),
                    (pid: 40, launchDate: earlier, terminated: false, prohibited: true)
                ]
            ),
            10
        )
        XCTAssertNil(
            HopWorldSingleInstance.existingProcessID(
                currentPID: 30,
                others: [(pid: 30, launchDate: later, terminated: false, prohibited: false)]
            )
        )
        XCTAssertTrue(HopWorldSingleInstance.isTestHost(["XCTestConfigurationFilePath": "/tmp/HopWorldTests.xctestconfiguration"]))
        XCTAssertFalse(HopWorldSingleInstance.isTestHost([:]))
    }

    func testRunningApplicationMatchUsesBundlePath() throws {
        let grok = "/Applications/Grok Build.app"
        XCTAssertTrue(ApplicationLauncher.isSameApplication(bundleURL: URL(fileURLWithPath: grok), path: grok))
        XCTAssertTrue(ApplicationLauncher.isSameApplication(bundleURL: URL(fileURLWithPath: grok + "/"), path: grok))
        XCTAssertFalse(ApplicationLauncher.isSameApplication(
            bundleURL: URL(fileURLWithPath: "/Applications/Cursor.app"), path: grok))
        XCTAssertFalse(ApplicationLauncher.isSameApplication(bundleURL: nil, path: grok))

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let real = directory.appendingPathComponent("Real.app", isDirectory: true)
        let link = directory.appendingPathComponent("Alias.app")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        XCTAssertTrue(ApplicationLauncher.isSameApplication(bundleURL: real, path: link.path))
        XCTAssertFalse(ApplicationLauncher.isSameApplication(bundleURL: real, path: directory.appendingPathComponent("Other.app").path))
    }

    func testCombinedJudgmentFollowsAnyMatchedApplication() {
        XCTAssertEqual(LocationRouteEvidence.combinedJudgment(of: [], hasSelection: false), .selectionRequired)
        XCTAssertEqual(LocationRouteEvidence.combinedJudgment(of: [.pendingCapture, .matched], hasSelection: true), .matched)
        XCTAssertEqual(LocationRouteEvidence.combinedJudgment(of: [.unrecognized, .pendingSave], hasSelection: true), .pendingSave)
        XCTAssertEqual(LocationRouteEvidence.combinedJudgment(of: [], hasSelection: true), .unrecognized)
    }
}
