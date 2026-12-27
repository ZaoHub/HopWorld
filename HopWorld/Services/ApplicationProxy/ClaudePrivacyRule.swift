import Foundation

/// Chrome reads this switch at startup. Other Chromium embedders can ignore
/// switches, so neither TUN rejection nor the system filter depends on it.
enum ChromiumWebRTC {
    static let restrictUDP = "--webrtc-ip-handling-policy=disable_non_proxied_udp"
}

/// The host and the optional system extension share only this policy. Never pass
/// the node, the local SOCKS password or a subscription to the system extension.
struct ClaudePrivacyRule: Equatable {
    static let bundleID = "com.anthropic.claudefordesktop"
    static let inbound = "claude-private-http"
    static let ports = 20000...44999
    let path: String
    let port: Int
    let uid: UInt32

    init?(path: String, port: Int, uid: UInt32) {
        guard uid > 0, Self.ports.contains(port), path.hasPrefix("/"), path.hasSuffix(".app"),
              URL(fileURLWithPath: path).standardizedFileURL.path == path else { return nil }
        self.path = path
        self.port = port
        self.uid = uid
    }

    init?(settings: [String: Any]?) {
        guard let settings, settings["version"] as? Int == 1,
              let path = settings["path"] as? String, let port = settings["port"] as? Int,
              let owner = settings["uid"] as? Int, let uid = UInt32(exactly: owner) else { return nil }
        self.init(path: path, port: port, uid: uid)
    }

    var settings: [String: Any] { ["version": 1, "path": path, "port": port, "uid": Int(uid)] }
    var endpoint: String { "http://127.0.0.1:\(port)" }

    func owns(_ executable: String, user: UInt32) -> Bool {
        user == uid && executable.hasPrefix(path + "/Contents/")
    }

    func allowsConnection(tcp: Bool, address: String?, destinationPort: Int?) -> Bool {
        tcp && address == "127.0.0.1" && destinationPort == port
    }

    var launchArguments: [String] {
        ["--proxy-server=\(endpoint)", "--proxy-bypass-list=<-loopback>",
         "--disable-quic", ChromiumWebRTC.restrictUDP,
         "--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1"]
    }

    var launchEnvironment: [String: String] {
        ["HTTP_PROXY": endpoint, "HTTPS_PROXY": endpoint, "ALL_PROXY": endpoint,
         "http_proxy": endpoint, "https_proxy": endpoint, "all_proxy": endpoint,
         "NO_PROXY": "", "no_proxy": ""]
    }

    /// Keep the only allowed port stable across node switches. This listener
    /// belongs to the TUN process and disappears when the session stops.
    var listener: [String: Any] {
        ["type": "http", "tag": Self.inbound, "listen": "127.0.0.1", "listen_port": port]
    }

    func routingRules(outbound: String) -> [[String: Any]] {
        let source = [Self.inbound]
        return [
            ["inbound": source, "ip_is_private": true, "action": "reject"],
            ["inbound": source, "domain_suffix": ["localhost", ".local", ".home.arpa"], "action": "reject"],
            ["inbound": source, "network": "tcp", "port": [443], "action": "route", "outbound": outbound],
            ["inbound": source, "action": "reject"]
        ]
    }
}

/// One NEFilterManager configuration serves both opt-in protections. Read the
/// previous Claude-only format, and never discard one policy to change the other.
struct ApplicationFilterPolicy: Equatable {
    let uid: UInt32
    var claude: ClaudePrivacyRule?
    var udpBundles: Set<String>
    var enabled: Bool { claude != nil || !udpBundles.isEmpty }

    init(uid: UInt32) {
        self.uid = uid
        udpBundles = []
    }

    init?(settings: [String: Any]?) {
        if let legacy = ClaudePrivacyRule(settings: settings) {
            self.init(uid: legacy.uid)
            claude = legacy
            return
        }
        guard let settings, settings["version"] as? Int == 2,
              let owner = settings["uid"] as? Int, let uid = UInt32(exactly: owner), uid > 0,
              let paths = settings["udpBundles"] as? [String], !paths.isEmpty,
              paths.allSatisfy({ path in
                  path.hasPrefix("/") && path.hasSuffix(".app") && !path.contains("\0") &&
                  URL(fileURLWithPath: path).standardizedFileURL.path == path
              }) else { return nil }
        self.init(uid: uid)
        udpBundles = Set(paths)
        if let value = settings["claude"] {
            guard let rule = ClaudePrivacyRule(settings: value as? [String: Any]), rule.uid == uid else { return nil }
            claude = rule
        }
    }

    var settings: [String: Any] {
        if udpBundles.isEmpty { return claude?.settings ?? [:] }
        var result: [String: Any] = ["version": 2, "uid": Int(uid), "udpBundles": udpBundles.sorted()]
        if let claude { result["claude"] = claude.settings }
        return result
    }

    func blocksUDP(executable: String, user: UInt32) -> Bool {
        user == uid && udpBundles.contains { executable.hasPrefix($0 + "/Contents/") }
    }
}
