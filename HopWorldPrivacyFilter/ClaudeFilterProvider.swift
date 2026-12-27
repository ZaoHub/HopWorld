import Darwin
import Foundation
import Network
import NetworkExtension

/// Deliberately independent of the UI, TUN health and Xray session. The sole
/// exception goes away when sing-box releases its loopback listener.
final class ClaudeFilterProvider: NEFilterDataProvider {
    private var policy: ApplicationFilterPolicy?

    override func startFilter(completionHandler: @escaping (Error?) -> Void) {
        guard let configured = ApplicationFilterPolicy(settings: filterConfiguration.vendorConfiguration) else {
            completionHandler(NSError(domain: "HopWorldPrivacy", code: 1))
            return
        }
        policy = configured
        apply(NEFilterSettings(rules: [], defaultAction: .filterData), completionHandler: completionHandler)
    }

    override func handleNewFlow(_ flow: NEFilterFlow) -> NEFilterNewFlowVerdict {
        guard flow.direction == .outbound, let policy,
              let socket = flow as? NEFilterSocketFlow else { return .allow() }
        // The responsible app and socket owner can differ (e.g. XPC). Match
        // either one, never global process names such as "node" or "curl".
        let app = flow.sourceAppAuditToken
        let process = flow.sourceProcessAuditToken
        if socket.socketProtocol == IPPROTO_UDP, !policy.udpBundles.isEmpty,
           Self.matches(app, uid: policy.uid, owns: policy.blocksUDP) ||
            (app != process && Self.matches(process, uid: policy.uid, owns: policy.blocksUDP)) {
            return .drop()
        }
        guard let rule = policy.claude,
              Self.matches(app, uid: rule.uid, owns: rule.owns) ||
                (app != process && Self.matches(process, uid: rule.uid, owns: rule.owns)) else { return .allow() }
        let address: String
        let port: Int?
        if #available(macOS 15, *) {
            guard case let .hostPort(.ipv4(ip), value) = socket.remoteFlowEndpoint,
                  ip.rawValue == Data([127, 0, 0, 1]) else { return .drop() }
            address = "127.0.0.1"
            port = Int(value.rawValue)
        } else {
            guard let endpoint = socket.remoteEndpoint as? NWHostEndpoint else { return .drop() }
            address = endpoint.hostname
            port = Int(endpoint.port)
        }
        return rule.allowsConnection(tcp: socket.socketProtocol == IPPROTO_TCP,
                                     address: address, destinationPort: port) ? .allow() : .drop()
    }

    private static func matches(_ data: Data?, uid: UInt32, owns: (String, UInt32) -> Bool) -> Bool {
        guard let data, data.count == MemoryLayout<audit_token_t>.size else { return false }
        var token = data.withUnsafeBytes { $0.loadUnaligned(as: audit_token_t.self) }
        let user = token.val.1 // effective UID
        guard user == uid else { return false }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath_audittoken(&token, &path, UInt32(path.count)) > 0 else { return false }
        if owns(String(cString: path), user) { return true }

        // A CLI launched by Claude may live outside its bundle. Inspect live,
        // same-user ancestors, with a hard limit on work per new socket.
        var pid = pid_t(token.val.5)
        for _ in 0..<12 {
            var info = proc_bsdshortinfo()
            let size = Int32(MemoryLayout.size(ofValue: info))
            guard proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, size) == size,
                  info.pbsi_uid == user, info.pbsi_ppid > 1, info.pbsi_ppid != pid else { break }
            pid = pid_t(info.pbsi_ppid)
            guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { break }
            if owns(String(cString: path), user) { return true }
        }
        return false
    }
}
