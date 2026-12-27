import Foundation

enum WebRTCProtectionMode: String, Codable, CaseIterable, Sendable {
    case off, smart, strict

    var title: String {
        switch self {
        case .off: return "关闭"
        case .smart: return "智能保护"
        case .strict: return "严格保护"
        }
    }
}

struct WebRTCProtection: Codable, Hashable, Sendable {
    var mode: WebRTCProtectionMode = .off
    /// An explicit .off opts out even if the default changes later.
    var overrides: [String: WebRTCProtectionMode] = [:]

    func mode(for path: String) -> WebRTCProtectionMode { overrides[path] ?? mode }

    func scoped(to capture: ConnectionCaptureMode, applications: [ProxyApplication]) -> Self {
        switch capture {
        case .globalTun: return Self(mode: mode)
        case .applications:
            let paths = Set(applications.map(\.path))
            return Self(mode: mode, overrides: overrides.filter { paths.contains($0.key) })
        case .systemProxy, .systemVPN: return Self()
        }
    }
}

extension AppSettings {
    var webRTCForConnection: WebRTCProtection {
        (webRTCProtection ?? .init()).scoped(to: connectionCaptureMode, applications: proxyApplications)
    }
}
