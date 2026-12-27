import Darwin
import Foundation

/// Only the host can request this session. The plugin contract has no privileged operations.
struct MacLocationFix: Codable, Equatable, Sendable {
    /// Horizontal accuracy in metres reported to Core Location for a simulated fix.
    /// The uncertainty of a node's IP-derived coordinates is independent of this value.
    var accuracy: Double = 10
    let latitude: Double
    let longitude: Double
    let expiresAt: Date
    // The plugin identifies the node, never an executable or a process.
    var refreshNodeId: UUID? = nil

    func valid(at now: Date) -> Bool {
        (-90...90).contains(latitude) && (-180...180).contains(longitude)
            && accuracy.isFinite && (1...10000).contains(accuracy)
            && expiresAt > now && expiresAt.timeIntervalSince(now) <= 930
    }

    func canRenew(_ other: Self?) -> Bool {
        samePosition(as: other) && refreshNodeId == other?.refreshNodeId
    }

    func samePosition(as other: Self?) -> Bool {
        latitude == other?.latitude && longitude == other?.longitude && accuracy == other?.accuracy
    }
}

enum MacLocationRequest: Codable, Sendable {
    case follow(MacLocationFix)
    /// Transport liveness only. Cannot install, replace or extend a fix.
    case heartbeat
    case pause
    case finish
    case recover
}

enum MacLocationReply: String, Codable, Sendable {
    case applied, alive, restored, busy, failed, refreshFailed, recoveryRequired
    /// Original settings are intact. Only a new, validated follow can resume the session.
    case retryRead, readFailed
}

enum MacLocationChannel {
    static let idleTimeout: TimeInterval = 25
    static let backup = URL(fileURLWithPath: "/private/var/db/com.hopworld.location.original.plist")

    static func hasBackup(at url: URL = backup) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 || errno != ENOENT
    }

    static func directory(_ id: UUID) -> String { "/private/tmp/hopworld-location-" + id.uuidString }

    static func checkPeer(_ fd: Int32, uid: uid_t, pid: pid_t? = nil) -> Bool {
        var user = uid_t(), group = gid_t()
        guard getpeereid(fd, &user, &group) == 0, user == uid else { return false }
        guard let pid else { return true }
        var peer = pid_t()
        var size = socklen_t(MemoryLayout<pid_t>.size)
        return getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peer, &size) == 0 && peer == pid
    }
}
