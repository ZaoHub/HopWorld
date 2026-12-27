import Darwin
import Foundation
import OSLog

/// This sequence is fixed at build time. The plugin cannot supply a command, user or PID.
enum MacLocationRefresh {
    struct Failed: Error {}

    static func perform(uid: String, run: (String, [String]) async throws -> Data,
                        sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) async throws {
        func locationPID() async throws -> Int32 {
            let data = try await run("/usr/bin/pgrep", ["-x", "-u", uid, "locationd"])
            guard let pid = Int32(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)),
                  pid > 1 else { throw Failed() }
            return pid
        }
        do {
            let previous = try await locationPID()
            _ = try await run("/usr/bin/killall", ["-9", "cfprefsd"])
            try await sleep(.milliseconds(2500))
            _ = try await run("/usr/bin/killall", ["-9", "-u", "_locationd", "locationd"])
            // launchd can throttle relaunch after a quick off/on or node switch.
            for _ in 0..<26 {
                try await sleep(.milliseconds(500))
                if let pid = try? await locationPID(), pid != previous { return }
            }
        } catch { throw Failed() }
        throw Failed()
    }
}

/// The only writable keys are the three simulation preferences in each current-host domain.
/// XML plist scalars preserve the original types and precision. An empty entry means absent.
final class MacLocationPreferences {
    typealias Snapshot = [String: [String: String]]
    static let domains = ["com.apple.locationd", "com.apple.locationd.notbackedup"]
    static let keys = ["SimulatedLocationLatitude", "SimulatedLocationLongitude", "SimulatedLocationAccuracy"]
    private let backup: URL
    private let defaults: ([String]) async throws -> Data
    private let notify: () async throws -> Void
    private(set) var applied: MacLocationFix?
    // Only a completed restoration of a live fix opens a retry window.
    // Repeated pauses and heartbeats must not replenish it.
    private var resumeReadRetries: Int?
    private static let log = Logger(subsystem: "com.hopworld.app", category: "MacLocation")

    init(backup: URL, defaults: @escaping ([String]) async throws -> Data, notify: @escaping () async throws -> Void) {
        self.backup = backup
        self.defaults = defaults
        self.notify = notify
    }

    static func system() throws -> MacLocationPreferences {
        guard let account = getpwnam("_locationd"), account.pointee.pw_uid != 0 else { throw CocoaError(.fileReadUnknown) }
        let uid = String(account.pointee.pw_uid)
        func run(_ path: String, _ args: [String], reading: Bool = false) async throws -> Data {
            // The per-user preferences agent may still be waiting to relaunch
            // after a refresh. A five-second cutoff can kill its first reader.
            let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: path), arguments: args,
                                                      timeout: reading ? 12 : 5, outputLimit: 1_048_576)
            guard !result.timedOut, !result.cancelled, result.status == 0 else {
                if reading {
                    log.error("Mac 定位偏好读取失败，超时=\(result.timedOut, privacy: .public)，退出码=\(result.status, privacy: .public)")
                    throw CocoaError(.fileReadUnknown)
                }
                throw CocoaError(.fileWriteUnknown)
            }
            return result.output
        }
        return MacLocationPreferences(backup: MacLocationChannel.backup, defaults: { args in
            try await run("/bin/launchctl", ["asuser", uid, "/usr/bin/sudo", "-n", "-H", "-u", "_locationd",
                                             "/usr/bin/defaults", "-currentHost"] + args, reading: args.first == "export")
        }, notify: {
            try await MacLocationRefresh.perform(uid: uid, run: { try await run($0, $1) })
        })
    }

    private static func scalar(_ value: Any?) throws -> String {
        guard let value else { return "" }
        guard value is NSNumber || value is String else { throw CocoaError(.fileReadCorruptFile) }
        let xml = try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0)
        guard xml.count < 2048 else { throw CocoaError(.fileReadCorruptFile) }
        return String(decoding: xml, as: UTF8.self)
    }

    /// A failed read must never be mistaken for an absent key. Discard unrelated values immediately.
    private func snapshot() async throws -> Snapshot {
        var values = Snapshot()
        for domain in Self.domains {
            let data = try await defaults(["export", domain, "-"])
            guard let dictionary = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
                throw CocoaError(.fileReadCorruptFile)
            }
            for key in Self.keys { values[domain, default: [:]][key] = try Self.scalar(dictionary[key]) }
        }
        return values
    }

    private func original() throws -> Snapshot {
        var info = stat()
        guard lstat(backup.path, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o077 == 0, info.st_size <= 32768 else {
            throw CocoaError(.fileReadNoPermission)
        }
        let saved = try PropertyListDecoder().decode(Snapshot.self, from: Data(contentsOf: backup))
        guard Set(saved.keys) == Set(Self.domains) else { throw CocoaError(.fileReadCorruptFile) }
        for values in saved.values {
            guard Set(values.keys) == Set(Self.keys) else { throw CocoaError(.fileReadCorruptFile) }
            for xml in values.values where !xml.isEmpty {
                let value = try PropertyListSerialization.propertyList(from: Data(xml.utf8), format: nil)
                guard try Self.scalar(value) == xml else { throw CocoaError(.fileReadCorruptFile) }
            }
        }
        return saved
    }

    private func replace(_ current: Snapshot, with desired: Snapshot) async throws {
        for domain in Self.domains {
            for key in Self.keys {
                guard let xml = desired[domain]?[key], current[domain]?[key] != xml else { continue }
                _ = try await defaults(xml.isEmpty ? ["delete", domain, key] : ["write", domain, key, xml])
            }
        }
        guard try await snapshot() == desired else { throw CocoaError(.fileWriteUnknown) }
        try await notify()
    }

    private func restore() async throws {
        if MacLocationChannel.hasBackup(at: backup) {
            let saved = try original()
            try await replace(snapshot(), with: saved)
            try FileManager.default.removeItem(at: backup)
        } else if applied != nil {
            throw CocoaError(.fileReadNoSuchFile)
        }
        if applied != nil { resumeReadRetries = 2 }
        applied = nil
    }

    private func preferences(for fix: MacLocationFix) throws -> Snapshot {
        let entries = try Dictionary(uniqueKeysWithValues: zip(Self.keys, [fix.latitude, fix.longitude, fix.accuracy])
            .map { ($0, try Self.scalar($1)) })
        return Dictionary(uniqueKeysWithValues: Self.domains.map { ($0, entries) })
    }

    func handle(_ request: MacLocationRequest) async -> MacLocationReply {
        // Never adopt an orphaned backup on a normal start or heartbeat.
        if applied == nil, MacLocationChannel.hasBackup(at: backup) {
            guard case .recover = request else { return .recoveryRequired }
        }
        do {
            if case .heartbeat = request {
                if let applied, !applied.valid(at: .now) { try await restore() }
                return .alive
            }
            guard case .follow(let fix) = request else {
                try await restore()
                return .restored
            }
            guard fix.valid(at: .now) else { throw CocoaError(.coderInvalidValue) }
            if fix.canRenew(applied) {
                guard MacLocationChannel.hasBackup(at: backup) else { return .recoveryRequired }
                applied = fix
                return .applied
            }
            let current: Snapshot
            do {
                current = try await snapshot()
            } catch {
                // No new backup or write yet. Never infer missing keys from an
                // unsuccessful export, or replay this target after waiting.
                guard applied == nil, let retries = resumeReadRetries else { throw error }
                guard !MacLocationChannel.hasBackup(at: backup) else { return .recoveryRequired }
                guard retries > 0 else { return .readFailed }
                resumeReadRetries = retries - 1
                Self.log.notice("Mac 定位恢复跟随前未能读取系统偏好，等待主应用重新确认目标")
                return .retryRead
            }
            guard fix.valid(at: .now) else { throw CocoaError(.coderInvalidValue) }
            if applied == nil {
                let data = try PropertyListEncoder().encode(current)
                try data.write(to: backup, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
            }
            _ = try original()
            try await replace(current, with: preferences(for: fix))
            applied = fix
            resumeReadRetries = nil
            return .applied
        } catch {
            if case .follow = request {
                let failure: MacLocationReply = error is MacLocationRefresh.Failed ? .refreshFailed : .failed
                do { try await restore(); return failure } catch { return .recoveryRequired }
            }
            return .recoveryRequired
        }
    }
}

enum MacLocationService {
    /// One authenticated host connection. No listening root socket or start-at-login service.
    static func run(owner: uid_t, host: pid_t, id: UUID) async -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return 77 }
        defer { close(fd) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        guard TunHelperSocket.connect(fd, MacLocationChannel.directory(id) + "/session"),
              MacLocationChannel.checkPeer(fd, uid: owner, pid: host) else { return 77 }
        let lock = open("/private/var/run/hopworld-location.lock", O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { return 77 }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            _ = TunHelperSocket.send(MacLocationReply.busy, fd)
            return 75
        }
        guard let preferences = try? MacLocationPreferences.system() else { return 77 }
        await serve(fd: fd, preferences: preferences)
        return 0
    }

    private static let log = Logger(subsystem: "com.hopworld.app", category: "MacLocation")

    static func serve(fd: Int32, preferences: MacLocationPreferences,
                      timeout: TimeInterval = MacLocationChannel.idleTimeout) async {
        var lastContact = ProcessInfo.processInfo.systemUptime
        while true {
            let idle = timeout - (ProcessInfo.processInfo.systemUptime - lastContact)
            let remaining = preferences.applied?.expiresAt.timeIntervalSinceNow ?? .infinity
            if idle <= 0 || remaining <= 0 {
                // Restore on the original deadline. A delayed UI can resume on the same
                // authenticated socket for one more idle interval with a validated follow.
                guard preferences.applied != nil else { return }
                if remaining <= 0 { log.notice("Mac 定位坐标已过期，恢复原设置") }
                else { log.notice("Mac 定位心跳超时，恢复原设置并等待主应用重新确认") }
                guard await preferences.handle(.pause) == .restored else { return }
                lastContact = ProcessInfo.processInfo.systemUptime
                continue
            }
            var pollFD = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pollFD, 1, Int32(ceil(min(idle, remaining) * 1000)))
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            // EOF, malformed input and partial frames never receive a grace period.
            let budget = min(timeout - (ProcessInfo.processInfo.systemUptime - lastContact),
                             preferences.applied?.expiresAt.timeIntervalSinceNow ?? .infinity)
            guard ready > 0 else { break }
            if budget <= 0 { continue }
            guard let data = TunHelperSocket.readFrame(fd, timeout: budget),
                  let request = try? JSONDecoder().decode(MacLocationRequest.self, from: data) else { break }
            let reply = await preferences.handle(request)
            guard TunHelperSocket.send(reply, fd) else { break }
            if case .finish = request { return }
            if case .recover = request { return }
            if reply != .applied && reply != .restored && reply != .alive && reply != .retryRead { return }
            lastContact = ProcessInfo.processInfo.systemUptime
        }
        if preferences.applied != nil {
            log.notice("Mac 定位连接已断开或请求不完整，恢复原设置")
            _ = await preferences.handle(.finish)
        }
    }
}
