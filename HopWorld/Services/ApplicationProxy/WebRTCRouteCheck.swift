import Darwin
import Foundation

/// Inspect the kernel's path without sending packets or trusting proxy settings.
/// A route through the TUN still needs a matching app rule inside sing-box.
struct WebRTCRouteCheck: Equatable, Sendable {
    enum Path: Equatable, Sendable {
        case tunnel, outside, unknown
        var title: String {
            switch self {
            case .tunnel: return "路由进入跃界 TUN"
            case .outside: return "路由在跃界 TUN 外"
            case .unknown: return "无法验证"
            }
        }
    }

    let ipv4: Path
    let ipv6: Path
    let dns: Path

    static func inspect() async -> Self {
        let interfaces = tunnelInterfaces()
        async let ipv4 = path(to: "1.1.1.1", interfaces: interfaces)
        async let ipv6 = path(to: "2606:4700:4700::1111", interfaces: interfaces)
        let output = await read("/usr/sbin/scutil", ["--dns"]) ?? ""
        let servers = defaultResolvers(output)
        var paths = [Path]()
        for address in servers.prefix(6) {
            paths.append(await path(to: address, interfaces: interfaces))
        }
        if servers.count > paths.count { paths.append(.unknown) }
        return await Self(ipv4: ipv4, ipv6: ipv6, dns: summarize(paths))
    }

    static func summarize(_ paths: [Path]) -> Path {
        if paths.contains(.outside) { return .outside }
        return paths.isEmpty || paths.contains(.unknown) ? .unknown : .tunnel
    }

    // Exclude scoped and supplemental resolvers (mDNS, domain-specific VPNs).
    static func defaultResolvers(_ output: String) -> [String] {
        var result = [String]()
        for block in output.components(separatedBy: "DNS configuration (for scoped queries)").first?
            .components(separatedBy: "resolver #").dropFirst() ?? [] {
            let lines = block.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            if lines.contains(where: { $0.hasPrefix("domain ") || $0.contains("Supplemental") || $0.contains("Scoped") }) { continue }
            for line in lines where line.hasPrefix("nameserver[") {
                guard let separator = line.firstIndex(of: ":") else { continue }
                let address = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
                if !result.contains(address) { result.append(address) }
            }
        }
        return result
    }

    private static func read(_ path: String, _ args: [String]) async -> String? {
        guard let result = try? await ProcessRunner.run(executable: URL(fileURLWithPath: path),
                  arguments: args, timeout: 2, environment: ["LC_ALL": "C"]),
              result.status == 0, !result.cancelled, !result.timedOut else { return nil }
        return String(decoding: result.output, as: UTF8.self)
    }

    private static func path(to address: String, interfaces: Set<String>) async -> Path {
        guard !interfaces.isEmpty, !address.contains("\0"), LocationRouteEvidence.family(of: address) != nil,
              !ApplicationDirectTraffic.isLoopback(address) else { return .unknown }
        let args = ["-n", "get"] + (address.contains(":") ? ["-inet6"] : []) + [address]
        guard let output = await read("/sbin/route", args) else { return .unknown }
        for line in output.split(separator: "\n") {
            let fields = line.split(whereSeparator: { $0.isWhitespace })
            if fields.count == 2 && fields[0] == "interface:" {
                return interfaces.contains(String(fields[1])) ? .tunnel : .outside
            }
        }
        return .unknown
    }

    private static func tunnelInterfaces() -> Set<String> {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return [] }
        defer { freeifaddrs(head) }
        var names = Set<String>()
        for item in sequence(first: head, next: { $0.pointee.ifa_next }) {
            let entry = item.pointee
            guard let address = entry.ifa_addr, Int32(address.pointee.sa_family) == AF_INET else { continue }
            let name = String(cString: entry.ifa_name)
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            if name.hasPrefix("utun"),
               getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0,
               String(cString: buffer) == ApplicationDirectTraffic.tunnelIPv4 {
                names.insert(name)
            }
        }
        return names
    }
}
