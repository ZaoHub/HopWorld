import Foundation
import SystemConfiguration

/// macOS sends every lookup from one shared process, so a lookup cannot be matched to an
/// application. Answer with a placeholder address instead: the connection that follows does
/// carry its process, and the application's own node then resolves the original name.
struct ApplicationDNSIsolation {
    static let slots = 8
    /// Sessions rotate through separate ranges. A placeholder kept by an application after
    /// a reconnect then fails, and never leads to another site.
    let slot: Int
    /// The network's own resolver, for names that exist only there.
    let localServer: String?
    let searchDomains: [String]

    var range: String { "198.\(18 + slot % Self.slots / 4).\(slot % 4 * 64).0/18" }

    static func current(slot: Int) -> Self {
        let state = SCDynamicStoreCopyValue(nil, "State:/Network/Global/DNS" as CFString) as? [String: Any]
        return Self(slot: slot, servers: state?["ServerAddresses"] as? [String] ?? [],
                    domains: (state?["SearchDomains"] as? [String] ?? []) + [state?["DomainName"] as? String].compactMap { $0 })
    }

    init(slot: Int, servers: [String] = [], domains: [String] = []) {
        self.slot = slot
        // A loopback or link-local resolver is unreachable from the direct outbound.
        localServer = servers.first {
            LocationRouteEvidence.family(of: $0) != nil && !$0.hasPrefix("127.") && $0 != "::1" && !$0.lowercased().hasPrefix("fe80")
        }
        searchDomains = Set(domains.map { $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) }
            .filter { !$0.isEmpty }).sorted()
    }

    func dns(bootstrapDomains: [String]) -> [String: Any] {
        var servers: [[String: Any]] = [
            ["type": "udp", "tag": "bootstrap-dns", "server": "223.5.5.5"],
            ["type": "tcp", "tag": "remote-dns", "server": "1.1.1.1", "detour": "selected-apps"],
            ["type": "fakeip", "tag": "app-dns", "inet4_range": range]
        ]
        if let localServer { servers.append(["type": "udp", "tag": "local-dns", "server": localServer]) }
        let suffixes = ["local", "lan", "home", "home.arpa", "internal", "intranet", "corp", "localdomain", "localhost",
                        "in-addr.arpa", "ip6.arpa"]
        var rules: [[String: Any]] = [
            ["domain_suffix": Set(suffixes + searchDomains).sorted(), "domain_regex": ["^[^.]+$"], "action": "route",
             "server": localServer == nil ? "bootstrap-dns" : "local-dns"],
            // The system can keep a placeholder after disconnecting. Let it expire at once.
            ["query_type": ["A"], "action": "route", "server": "app-dns", "rewrite_ttl": 1],
            // Real IPv6 addresses and service hints would bypass the placeholder. The node still
            // picks IPv6 by itself when a name has nothing else.
            ["query_type": ["AAAA", "HTTPS", "SVCB"], "action": "predefined", "rcode": "NOERROR"]
        ]
        if !bootstrapDomains.isEmpty {
            rules.insert(["domain": bootstrapDomains, "action": "route", "server": "bootstrap-dns"], at: 0)
        }
        return ["servers": servers, "rules": rules, "final": "remote-dns", "strategy": "prefer_ipv4"]
    }
}

/// The running core's loopback endpoint. The block list only stops new connections, so the
/// existing ones of a blocked application are closed here.
struct TunConnectionControl {
    let port: Int
    let secret: String

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 2
        configuration.connectionProxyDictionary = [:]
        return URLSession(configuration: configuration)
    }()

    /// Returns how many connections were found.
    func close(matching patterns: [String]) async throws -> Int {
        let ids = try Self.connectionIDs(in: try await request("GET", "connections"), matching: patterns)
        for id in ids { _ = try await request("DELETE", "connections/" + id) }
        return ids.count
    }

    private func request(_ method: String, _ path: String) async throws -> Data {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/\(path)")!)
        request.httpMethod = method
        request.setValue("Bearer " + secret, forHTTPHeaderField: "Authorization")
        let (data, response) = try await Self.session.data(for: request)
        guard let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status) else {
            throw URLError(.badServerResponse)
        }
        return data
    }

    static func connectionIDs(in data: Data, matching patterns: [String]) throws -> [String] {
        struct List: Decodable {
            struct Connection: Decodable {
                struct Metadata: Decodable { let processPath: String? }
                let id: UUID
                let metadata: Metadata
            }
            let connections: [Connection]?
        }
        return try (JSONDecoder().decode(List.self, from: data).connections ?? []).filter { connection in
            // The core reports "/path/to/executable (user)".
            guard let path = connection.metadata.processPath?.replacingOccurrences(of: #" \([^()/]*\)$"#, with: "", options: .regularExpression),
                  !path.isEmpty else { return false }
            return patterns.contains { path.range(of: $0, options: .regularExpression) != nil }
        }.map { $0.id.uuidString.lowercased() }
    }
}

enum ApplicationProxyConfig {
    /// The running core reloads this file by itself, so blocking one application needs no reconnect.
    static func writeBlockList(_ patterns: [String], to url: URL) throws {
        let rules: [[String: Any]] = patterns.isEmpty ? [] : [["process_path_regex": patterns]]
        try XrayConfigBuilder.writeJSON(["version": 3, "rules": rules], to: url)
    }

    struct ProcessRoutes {
        let bypassExecutables: [String]
        let selectedPatterns: [String]
        let attributedPatterns: [String]
        let captureAll: Bool
        let locationPaths: Set<String>
        let locationPatterns: [String]
        let claudePrivacy: ClaudePrivacyRule?
        let isolatesDNS: Bool
        let webRTC: WebRTCProtection
        let smartUDPPatterns: [String]
        let strictUDPPatterns: [String]
        let protectedSafariPattern: String?

        var protectsApplications: Bool { !locationPaths.isEmpty || claudePrivacy != nil }
        var protectsWebRTC: Bool { captureAll ? webRTC.mode != .off : !smartUDPPatterns.isEmpty || !strictUDPPatterns.isEmpty }
        var capturesDNS: Bool { captureAll || protectsApplications || isolatesDNS || protectsWebRTC }
        let privateDestinationPatterns: [String]

        func proxiesPublicTraffic(executable: String) -> Bool {
            guard !bypassExecutables.contains(executable) else { return false }
            return captureAll || (selectedPatterns + attributedPatterns).contains {
                executable.range(of: $0, options: .regularExpression) == executable.startIndex..<executable.endIndex
            }
        }
    }

    static func processRoutes(applications: [ProxyApplication], bypassExecutables: [String], captureAll: Bool,
                              trafficApplications: [ApplicationTrafficIdentity], locationPaths: Set<String> = [],
                              claudePrivacy: ClaudePrivacyRule? = nil, isolatesDNS: Bool = false,
                              webRTC: WebRTCProtection = .init()) -> ProcessRoutes {
        let selected = captureAll ? [] : applications
        let followed = selected.filter { locationPaths.contains($0.path) }
        let followedPatterns = Set(followed.map(\.pathRegex))
        var protected = Set(followed.flatMap(\.pathRegexes))
        for identity in trafficApplications where followedPatterns.contains(identity.pathRegex) {
            protected.formUnion(identity.pathRegexes)
        }
        // WebKit.Networking can start after the TUN. Reserve it for Safari when Safari needs
        // protection, even if another app currently owns the shared process.
        let webKit = ProxyApplication.webKitNetworkingPattern
        let protectedSafari = selected.first {
            (locationPaths.contains($0.path) || webRTC.mode(for: $0.path) != .off) &&
                $0.isBundle && Bundle(path: $0.path)?.bundleIdentifier == "com.apple.Safari"
        }
        if let protectedSafari, locationPaths.contains(protectedSafari.path) {
            protected.insert(webKit)
        }
        let explicit = Set(selected.map(\.pathRegex))
        var smart = Set<String>(), strict = Set<String>()
        for app in selected {
            let mode = webRTC.mode(for: app.path)
            guard mode != .off else { continue }
            var paths = Set(app.pathRegexes)
            for identity in trafficApplications where identity.pathRegex == app.pathRegex {
                // An explicitly listed executable has its own policy.
                paths.formUnion(identity.pathRegexes.filter { !explicit.contains($0) })
            }
            if let protectedSafari {
                if app == protectedSafari { paths.insert(webKit) }
                else { paths.remove(webKit) }
            }
            if mode == .strict { strict.formUnion(paths) }
            else { smart.formUnion(paths) }
        }
        let dedicated = selected.first { $0.isBundle && $0.path == claudePrivacy?.path }
        var privatePatterns = protected
        if let dedicated {
            privatePatterns.formUnion(dedicated.pathRegexes)
            for identity in trafficApplications where identity.pathRegex == dedicated.pathRegex {
                privatePatterns.formUnion(identity.pathRegexes)
            }
        }
        return ProcessRoutes(bypassExecutables: Array(Set(bypassExecutables)).sorted(),
                             selectedPatterns: Set(selected.flatMap(\.pathRegexes)).union(protected)
                                 .union(smart).union(strict).sorted(),
                             attributedPatterns: trafficApplications.flatMap(\.pathRegexes),
                             captureAll: captureAll, locationPaths: Set(followed.map(\.path)),
                             locationPatterns: protected.sorted(),
                             claudePrivacy: dedicated == nil ? nil : claudePrivacy,
                             isolatesDNS: isolatesDNS && !captureAll,
                             webRTC: webRTC, smartUDPPatterns: smart.subtracting(strict).sorted(),
                             strictUDPPatterns: strict.sorted(), protectedSafariPattern: protectedSafari?.pathRegex,
                             privateDestinationPatterns: privatePatterns.sorted())
    }

    static func build(applications: [ProxyApplication], socksPort: Int, password: String,
                      bypassExecutables: [String], captureAll: Bool = false,
                      bootstrapDomains: [String] = [],
                      trafficApplications: [ApplicationTrafficIdentity] = [],
                      applicationEndpoints: [String: ApplicationNodeEndpoint] = [:],
                      locationPaths: Set<String> = [], claudePrivacy: ClaudePrivacyRule? = nil,
                      dnsIsolation: ApplicationDNSIsolation? = nil, blockList: URL? = nil,
                      control: TunConnectionControl? = nil, webRTC: WebRTCProtection = .init()) throws -> [String: Any] {
        guard captureAll || !applications.isEmpty else { throw ApplicationProxyError.invalid("请先选择至少一个代理应用。") }
        guard (1...65535).contains(socksPort), !password.isEmpty else {
            throw ApplicationProxyError.invalid("应用代理本地入口无效。")
        }
        if !captureAll {
            for application in applications { try application.validate() }
        }
        var proxy: [String: Any] = [
            "type": "socks", "tag": "selected-apps", "server": "127.0.0.1",
            "server_port": socksPort, "version": "5", "username": "hopworld",
            "password": password, "bind_interface": "lo0",
            "tcp_keep_alive": "30s", "tcp_keep_alive_interval": "15s"
        ]
        var outbounds: [[String: Any]] = [["type": "direct", "tag": "direct"], proxy]
        let processRoutes = processRoutes(applications: applications, bypassExecutables: bypassExecutables,
                                          captureAll: captureAll, trafficApplications: trafficApplications,
                                          locationPaths: locationPaths, claudePrivacy: claudePrivacy,
                                          isolatesDNS: dnsIsolation != nil, webRTC: webRTC)
        // macOS shares its resolver. A process-only DNS rule would miss mDNSResponder.
        var rules: [[String: Any]] = [
            ["process_path": processRoutes.bypassExecutables, "action": "route", "outbound": "direct"]
        ]
        // Before every other application rule, so a blocked application cannot go direct either.
        if blockList != nil { rules.append(["rule_set": ["blocked-apps"], "action": "reject"]) }
        if processRoutes.capturesDNS {
            rules.append(["port": [53], "action": "hijack-dns"])
        } else {
            rules.append(["port": [53], "action": "route", "outbound": "direct"])
        }
        if !processRoutes.privateDestinationPatterns.isEmpty {
            // Never forward a local destination to the remote node's private network.
            rules.append(["ip_is_private": true, "process_path_regex": processRoutes.privateDestinationPatterns,
                          "action": "reject"])
        }
        if let privacy = processRoutes.claudePrivacy,
           let app = applications.first(where: { $0.path == privacy.path }) {
            guard privacy.port != socksPort else { throw ApplicationProxyError.invalid("Claude 专用入口端口冲突。") }
            let identity = trafficApplications.first { $0.pathRegex == app.pathRegex }
            // An HTTP inbound is served by sing-box itself. Match it before
            // every bypass (including private addresses and core processes).
            rules.insert(contentsOf: privacy.routingRules(outbound: identity?.user ?? "selected-apps"), at: 0)
            // Direct UDP, including QUIC/STUN, is unnecessary for this launch.
            // Shared DNS has already been intercepted. Avoid blocking shared helpers.
            rules.append(["network": "udp", "process_path_regex": app.pathRegexes, "action": "reject"])
        }
        // ICE can use arbitrary ports. Reject before the private-network bypass and before
        // per-app routing, leaving DNS interception and the proxy core's own traffic intact.
        if processRoutes.protectsWebRTC {
            if captureAll {
                var reject: [String: Any] = ["network": "udp", "action": "reject"]
                if webRTC.mode == .smart { reject["ip_is_private"] = true }
                rules.append(reject)
            } else {
                if !processRoutes.strictUDPPatterns.isEmpty {
                    rules.append(["network": "udp", "process_path_regex": processRoutes.strictUDPPatterns, "action": "reject"])
                }
                if !processRoutes.smartUDPPatterns.isEmpty {
                    rules.append(["network": "udp", "ip_is_private": true,
                                  "process_path_regex": processRoutes.smartUDPPatterns, "action": "reject"])
                }
                // Invert the process test alone. Inverting the whole rule would block TCP.
                let unknownUDP: [[String: Any]] = [
                    ["network": "udp"], ["process_path_regex": ["^/"], "invert": true]
                ]
                rules.append(["type": "logical", "mode": "and", "rules": unknownUDP, "action": "reject"])
            }
        }
        if !captureAll {
            rules.append(["ip_is_private": true, "action": "route", "outbound": "direct"])
        }
        guard applicationEndpoints.isEmpty || (!captureAll &&
            Set(applicationEndpoints.keys).isSubset(of: Set(trafficApplications.map(\.user)))) else {
            throw ApplicationProxyError.invalid("独立节点与接管应用不匹配。")
        }
        let explicitPaths = Set(trafficApplications.map(\.pathRegex))
        let webKit = ProxyApplication.webKitNetworkingPattern
        for identity in trafficApplications {
            let endpoint = applicationEndpoints[identity.user]
            proxy["server_port"] = endpoint?.port ?? socksPort
            proxy["password"] = endpoint?.password ?? password
            proxy["tag"] = identity.user
            proxy["username"] = identity.user
            outbounds.append(proxy)
            // An explicitly listed executable wins over attribution to the app that launched it.
            var paths = applicationEndpoints.isEmpty ? identity.pathRegexes : identity.pathRegexes.filter {
                $0 == identity.pathRegex || !explicitPaths.contains($0)
            }
            if let safariPattern = processRoutes.protectedSafariPattern,
               !applicationEndpoints.isEmpty || processRoutes.protectsWebRTC {
                paths.removeAll { $0 == webKit }
                if identity.pathRegex == safariPattern { paths.append(webKit) }
            }
            rules.append(["process_path_regex": paths, "action": "route", "outbound": identity.user])
        }
        if !captureAll {
            rules.append(["process_path_regex": processRoutes.selectedPatterns,
                          "action": "route", "outbound": "selected-apps"])
            if processRoutes.protectsApplications {
                // Public flows with no identifiable owner must not fall through to direct.
                rules.append(["process_path_regex": ["^/"], "invert": true, "action": "reject"])
            }
        }
        var route: [String: Any] = [
            "auto_detect_interface": true,
            "final": captureAll ? "selected-apps" : "direct",
            "rules": rules
        ]
        if let blockList {
            route["rule_set"] = [["type": "local", "tag": "blocked-apps", "format": "source", "path": blockList.path]]
        }
        // Other applications connect directly, so their placeholder names are resolved directly too.
        if processRoutes.capturesDNS { route["default_domain_resolver"] = processRoutes.isolatesDNS ? "bootstrap-dns" : "remote-dns" }
        var inbounds: [[String: Any]] = [[
                "type": "tun", "tag": captureAll ? "global-tun" : "application-tun",
                // Leave interface_name unset: the OS allocates a free utun.
                "address": ["172.31.255.1/30", "fdfe:dcba:9876::1/126"],
                "mtu": 1500, "auto_route": true, "stack": "system",
                "dns_mode": processRoutes.capturesDNS ? "hijack" : "disabled"
            ]]
        if let privacy = processRoutes.claudePrivacy { inbounds.append(privacy.listener) }
        var config: [String: Any] = [
            "log": ["level": "info", "timestamp": false, "disabled": false],
            "inbounds": inbounds,
            "outbounds": outbounds,
            "route": route
        ]
        if let control {
            config["experimental"] = ["clash_api": ["external_controller": "127.0.0.1:\(control.port)", "secret": control.secret]]
        }
        guard processRoutes.capturesDNS else { return config }
        if processRoutes.isolatesDNS, let dnsIsolation {
            config["dns"] = dnsIsolation.dns(bootstrapDomains: bootstrapDomains)
            return config
        }
        // Bootstrap only the node hostname outside the proxy. Resolving it
        // through Xray itself after a DNS cache expiry would deadlock.
        var dns: [String: Any] = [
            "servers": [
                ["type": "tcp", "tag": "remote-dns", "server": "1.1.1.1", "detour": "selected-apps"],
                // DNS dialers are direct by default; an explicit detour to
                // an empty direct outbound is rejected during core startup.
                ["type": "udp", "tag": "bootstrap-dns", "server": "223.5.5.5"]
            ],
            "final": "remote-dns",
            "strategy": "prefer_ipv4"
        ]
        if !bootstrapDomains.isEmpty {
            dns["rules"] = [["domain": bootstrapDomains, "action": "route", "server": "bootstrap-dns"]]
        }
        config["dns"] = dns
        return config
    }
}
