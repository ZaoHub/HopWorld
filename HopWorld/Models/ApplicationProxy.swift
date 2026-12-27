import Foundation
#if os(macOS)
import Darwin
#endif

/// Match canonical executable paths, never a loose process name (e.g. “Helper”).
struct ProxyApplication: Codable, Hashable, Identifiable, Sendable {
    var path: String
    var name: String
    var isBundle: Bool
    var id: String { path }

    var isClaude: Bool {
        let url = URL(fileURLWithPath: path)
        if url.pathComponents.contains(where: { $0.caseInsensitiveCompare("Claude.app") == .orderedSame }) {
            return true
        }
        let bundleName = Bundle(path: path)?.object(forInfoDictionaryKey: "CFBundleName") as? String
        return bundleName?.caseInsensitiveCompare("Claude") == .orderedSame
            || (!isBundle && url.lastPathComponent.caseInsensitiveCompare("claude") == .orderedSame)
    }

    init(url: URL) throws {
        let canonical = url.resolvingSymlinksInPath().standardizedFileURL
        let bundle = canonical.pathExtension.lowercased() == "app"
        var directory: ObjCBool = false
        guard canonical.isFileURL,
              FileManager.default.fileExists(atPath: canonical.path, isDirectory: &directory),
              bundle ? (Bundle(url: canonical)?.executableURL != nil) :
                (!directory.boolValue && FileManager.default.isExecutableFile(atPath: canonical.path)) else {
            throw ApplicationProxyError.invalid("请选择有效的 .app 或可执行文件。")
        }
        path = canonical.path
        name = canonical.deletingPathExtension().lastPathComponent
        isBundle = bundle
    }

    func validate() throws {
        let checked = try ProxyApplication(url: URL(fileURLWithPath: path))
        guard checked.path == path, checked.isBundle == isBundle else {
            throw ApplicationProxyError.invalid("应用路径已改变，请重新添加：\(name)")
        }
    }

    var pathRegex: String {
        "^" + Self.escapedLiteral(path) + (isBundle ? "/Contents/.*$" : "$")
    }

    /// Known paths only. Other sockets owned outside the bundle are added per connection.
    var pathRegexes: [String] {
        guard isBundle, Bundle(path: path)?.bundleIdentifier == "com.anthropic.claudefordesktop" else { return [pathRegex] }
        return [pathRegex, Self.claudeComponentsPattern]
    }

    /// Claude downloads Claude Code and other tools here and starts them after the connection
    /// exists, through a helper that drops its responsibility. Only the location identifies them.
    static let claudeComponentsPattern = "^" + escapedLiteral(
        URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path + "/Library/Application Support/Claude/") + ".*$"

    static func anchoredExecutableRegex(_ path: String) -> String {
        "^" + escapedLiteral(path) + "$"
    }

    /// Covers both `/System/Library` and the cryptex vnode path sing-box reads via `proc_pidpath`.
    static let webKitNetworkingPattern = #"^/.*/WebKit\.framework/.*/com\.apple\.WebKit\.Networking$"#

    // Go/RE2 literals: escape only characters supported by both RE2 and ICU.
    private static func escapedLiteral(_ path: String) -> String {
        let special = Set("\\.+*?()|[]{}^$")
        return path.map { special.contains($0) ? "\\\($0)" : String($0) }.joined()
    }
}

/// Sockets whose owning executable lives outside the app bundle.
///
/// sing-box matches that executable path, not the app which launched it. A path is
/// attached to one monitored app only when every live process using it is responsible
/// to that app. WebKit.Networking is shared by Safari and other Apple apps, so it is
/// never given to Safari; the caller records that traffic as 系统应用.
enum OutsideBundleTraffic {
    struct Process: Equatable, Sendable {
        var executable: String
        var responsibleExecutable: String
    }

    static func patterns(applications: [ProxyApplication], processes: [Process]) -> [String: [String]] {
        let monitored = Set(applications.map(\.path))
        guard !monitored.isEmpty else { return [:] }
        let webKit = ProxyApplication.webKitNetworkingPattern
        var ownersByKey: [String: Set<String>] = [:]
        for process in processes {
            let executable = process.executable
            guard !executable.isEmpty else { continue }
            let key: String
            if executable.range(of: webKit, options: .regularExpression) != nil {
                key = webKit
            } else if outermostAppBundle(executable) != nil {
                continue
            } else {
                key = executable
            }
            let owner = monitoredOwner(process.responsibleExecutable, monitored: monitored) ?? ""
            ownersByKey[key, default: []].insert(owner)
        }

        let safariPath = applications.first {
            $0.isBundle && Bundle(path: $0.path)?.bundleIdentifier == "com.apple.Safari"
        }?.path
        var result: [String: Set<String>] = [:]
        for (key, owners) in ownersByKey {
            let claimed = owners.filter { !$0.isEmpty }
            if key == webKit {
                if claimed.count == 1, let owner = claimed.first, owner != safariPath {
                    result[owner, default: []].insert(webKit)
                }
                continue
            }
            // shortcut: one executable path can belong to only one app, and only while every live process using it is that app; upgrade when sing-box can match the responsible process instead of the socket path. A shared service, including nsurlsessiond (it is responsible for itself), stays unassigned.
            guard claimed.count == 1, owners.count == 1, let owner = claimed.first else { continue }
            result[owner, default: []].insert(ProxyApplication.anchoredExecutableRegex(key))
        }
        return result.mapValues { $0.sorted() }
    }

#if os(macOS)
    static func runningProcesses() -> [Process] {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else {
            return []
        }
        let responsible = unsafeBitCast(symbol, to: (@convention(c) (pid_t) -> pid_t).self)
        var capacity = 4096
        var pids = [pid_t](repeating: 0, count: capacity)
        var listed = Int(proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.size)))
        if listed > capacity {
            capacity = listed
            pids = [pid_t](repeating: 0, count: capacity)
            listed = Int(proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.size)))
        }
        guard listed > 0 else { return [] }
        var processes: [Process] = []
        processes.reserveCapacity(min(listed, capacity))
        for pid in pids.prefix(min(listed, capacity)) where pid > 0 {
            let executable = executablePath(pid)
            guard !executable.isEmpty else { continue }
            let responsiblePID = responsible(pid)
            let responsiblePath = responsiblePID > 0 ? executablePath(responsiblePID) : ""
            processes.append(Process(
                executable: executable,
                responsibleExecutable: responsiblePath.isEmpty ? executable : responsiblePath
            ))
        }
        return processes
    }

    private static func executablePath(_ pid: pid_t) -> String {
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return "" }
        return String(cString: buffer)
    }
#endif

    private static func outermostAppBundle(_ path: String) -> String? {
        let parts = (path as NSString).pathComponents
        guard let index = parts.firstIndex(where: { $0.lowercased().hasSuffix(".app") }) else { return nil }
        return NSString.path(withComponents: Array(parts[...index]))
    }

    private static func monitoredOwner(_ path: String, monitored: Set<String>) -> String? {
        guard let bundle = outermostAppBundle(path) else { return nil }
        if monitored.contains(bundle) { return bundle }
        let canonical = URL(fileURLWithPath: bundle).resolvingSymlinksInPath().standardizedFileURL.path
        return monitored.contains(canonical) ? canonical : nil
    }
}

/// Connections opened before TUN started keep the old route. The core never sees them.
enum ApplicationDirectTraffic {
    static let tunnelIPv4 = "172.31.255.1"
    static let tunnelIPv6Prefix = "fdfe:dcba:9876:"

    static func isDirectPublicFlow(local: String, remote: String) -> Bool {
        // The LAN address is the normal source of a bypassed socket. Only the destination
        // being local, or the source already being the TUN address, means this is not a leak.
        func canonical(_ address: String) -> String {
            let value = address.lowercased()
            return value.hasPrefix("::ffff:") && value.contains(".") ? String(value.dropFirst(7)) : value
        }
        let source = canonical(local), destination = canonical(remote)
        guard !["", "::", "0.0.0.0"].contains(source), !["", "::", "0.0.0.0"].contains(destination),
              !isTunnelLocal(source), !isLoopback(source), !isLocalAddress(destination) else { return false }
        // Ignore IPv4 multicast/broadcast and IPv6 multicast (e.g. mDNS).
        if destination.contains(":") { return !destination.hasPrefix("ff") }
        guard let octet = destination.split(separator: ".").first.flatMap({ UInt8($0) }) else { return false }
        return (1..<224).contains(octet)
    }

    static func isLoopback(_ address: String) -> Bool {
        let value = address.lowercased()
        return value == "localhost" || value == "::1" || value.hasPrefix("127.")
    }

    static func isTunnelLocal(_ address: String) -> Bool {
        let value = address.lowercased()
        return value == tunnelIPv4 || value.hasPrefix(tunnelIPv6Prefix)
    }

    static func isLocalAddress(_ address: String) -> Bool {
        let value = address.lowercased()
        if value == "localhost" || value == "::1" || value.hasPrefix("127.") || value.hasPrefix("10.")
            || value.hasPrefix("192.168.") || value.hasPrefix("169.254.") || value.hasPrefix("fe80:")
            || value.hasPrefix("fc") || value.hasPrefix("fd") { return true }
        if value.hasPrefix("172.") {
            let parts = value.split(separator: ".")
            if parts.count >= 2, let second = Int(parts[1]), (16...31).contains(second) { return true }
        }
        return false
    }

#if os(macOS)
    struct Sample: Sendable, Equatable {
        var inspected = Set<String>()
        var direct = Set<String>()
    }

    static func sample(applications: [ProxyApplication], includeWebKit: Bool) -> Sample {
        guard !applications.isEmpty else { return Sample() }
        let safari = includeWebKit ? applications.first {
            $0.isBundle && Bundle(path: $0.path)?.bundleIdentifier == "com.apple.Safari"
        }?.path : nil
        var capacity = 4096
        var pids = [pid_t](repeating: 0, count: capacity)
        var listed = Int(proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.size)))
        if listed > capacity {
            capacity = listed
            pids = [pid_t](repeating: 0, count: capacity)
            listed = Int(proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.size)))
        }
        guard listed > 0 else { return Sample() }
        var sample = Sample()
        let owners = applications.flatMap { app in app.pathRegexes.compactMap { pattern in
            (try? NSRegularExpression(pattern: pattern)).map { ($0, app.path) }
        } }
        for pid in pids.prefix(min(listed, capacity)) where pid > 0 {
            let executable = executablePath(pid)
            guard !executable.isEmpty else { continue }
            let range = NSRange(executable.startIndex..., in: executable)
            let owner = owners.first { $0.0.firstMatch(in: executable, range: range) != nil }?.1
            let shared = safari != nil && executable.range(of: ProxyApplication.webKitNetworkingPattern, options: .regularExpression) != nil
            guard let path = shared ? safari : owner, !sample.direct.contains(path),
                  let direct = hasDirectPublicConnection(pid) else { continue }
            sample.inspected.insert(path)
            if direct { sample.direct.insert(path) }
        }
        return sample
    }

    private static func executablePath(_ pid: pid_t) -> String {
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return "" }
        return String(cString: buffer)
    }

    private static func hasDirectPublicConnection(_ pid: pid_t) -> Bool? {
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else { return nil }
        let count = Int(bytes) / MemoryLayout<proc_fdinfo>.size
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: count)
        let got = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, bytes)
        guard got > 0 else { return nil }
        let n = Int(got) / MemoryLayout<proc_fdinfo>.size
        var observed = false
        for fd in fds.prefix(n) where fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var info = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
                  let endpoints = connectedEndpoints(info.psi),
                  let flow = addresses(endpoints) else { continue }
            observed = true
            if isDirectPublicFlow(local: flow.local, remote: flow.remote) { return true }
        }
        return observed ? false : nil
    }

    /// Unconnected sendto() UDP sockets have no peer here. Do not infer that
    /// an application without inspectable sockets is protected.
    static func connectedEndpoints(_ socket: socket_info) -> in_sockinfo? {
        if socket.soi_kind == SOCKINFO_TCP, socket.soi_proto.pri_tcp.tcpsi_state == TSI_S_ESTABLISHED {
            return socket.soi_proto.pri_tcp.tcpsi_ini
        }
        if socket.soi_kind == SOCKINFO_IN, socket.soi_protocol == IPPROTO_UDP,
           socket.soi_proto.pri_in.insi_fport != 0 {
            return socket.soi_proto.pri_in
        }
        return nil
    }

    private static func addresses(_ ini: in_sockinfo) -> (local: String, remote: String)? {
        if ini.insi_vflag & UInt8(INI_IPV4) != 0 {
            return (numeric(ini.insi_laddr.ina_46.i46a_addr4), numeric(ini.insi_faddr.ina_46.i46a_addr4))
        }
        if ini.insi_vflag & UInt8(INI_IPV6) != 0 {
            return (numeric(ini.insi_laddr.ina_6), numeric(ini.insi_faddr.ina_6))
        }
        return nil
    }

    private static func numeric(_ address: in_addr) -> String {
        var value = address
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &value, &buffer, socklen_t(INET_ADDRSTRLEN))
        return String(cString: buffer)
    }

    private static func numeric(_ address: in6_addr) -> String {
        var value = address
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        inet_ntop(AF_INET6, &value, &buffer, socklen_t(INET6_ADDRSTRLEN))
        return String(cString: buffer)
    }
#endif
}

enum ApplicationProxyError: LocalizedError {
    case invalid(String)
    case failed(String)
    var errorDescription: String? {
        switch self {
        case .invalid(let message), .failed(let message): return message
        }
    }
}
