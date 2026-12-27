import AppKit
import Darwin
import Foundation

/// 同一用户只保留一份跃界。后启动的进程把已有窗口叫到前面，然后退出。
enum HopWorldSingleInstance {
    private static var lockDescriptor: Int32 = -1

    static func isTestHost(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        environment["XCTestConfigurationFilePath"] != nil || environment["XCTestBundlePath"] != nil
    }

    static func existingProcessID(
        currentPID: pid_t,
        others: [(pid: pid_t, launchDate: Date?, terminated: Bool, prohibited: Bool)]
    ) -> pid_t? {
        others
            .filter { $0.pid != currentPID && !$0.terminated && !$0.prohibited }
            .min { ($0.launchDate ?? .distantFuture) < ($1.launchDate ?? .distantFuture) }?
            .pid
    }

    static func claim(lockURL: URL) -> Bool {
        let directory = lockURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        // 锁文件建不出来时仍允许启动，避免把应用卡死在目录权限上。
        guard descriptor >= 0 else { return true }
        if flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            close(descriptor)
            return false
        }
        lockDescriptor = descriptor
        return true
    }

    static func exitIfAlreadyRunning() {
        guard !isTestHost() else { return }
        if activateExisting() {
            exit(EXIT_SUCCESS)
        }
        let lockURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HopWorld", isDirectory: true)
            .appendingPathComponent("instance.lock")
        guard !claim(lockURL: lockURL) else { return }
        _ = activateExisting()
        exit(EXIT_SUCCESS)
    }

    @discardableResult
    private static func activateExisting() -> Bool {
        guard let bundleID = Bundle.main.bundleIdentifier else { return false }
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        let others = apps.map {
            (pid: $0.processIdentifier, launchDate: $0.launchDate, terminated: $0.isTerminated,
             prohibited: $0.activationPolicy == .prohibited)
        }
        guard let pid = existingProcessID(currentPID: currentPID, others: others),
              let existing = apps.first(where: { $0.processIdentifier == pid }) else { return false }
        existing.unhide()
        if #available(macOS 14.0, *) {
            existing.activate()
        } else {
            existing.activate(options: [.activateIgnoringOtherApps, .activateAllWindows])
        }
        return true
    }
}

/// Per-launch choices. Browser positioning sessions and the host's own
/// environment are intentionally independent of these child process options.
struct ApplicationLaunchOptions: Equatable {
    var timeZone = true
    var language = true

    func variables(_ environment: LocationEnvironment) -> [String: String] {
        environment.variables.filter { $0.key == "TZ" ? timeZone : language }
    }

    func arguments(_ environment: LocationEnvironment, chromium: Bool) -> [String] {
        language ? environment.launchArguments(chromium: chromium) : []
    }

    static func webRTCArguments(_ mode: WebRTCProtectionMode, chromium: Bool) -> [String] {
        guard chromium else { return [] }
        switch mode {
        case .off: return []
        // TUN is an OS route. Let ICE use that route without requesting every NIC.
        case .smart: return ["--webrtc-ip-handling-policy=default_public_interface_only"]
        case .strict: return [ChromiumWebRTC.restrictUDP, "--disable-quic"]
        }
    }
}

/// The region values a running process received at launch. They never change afterwards,
/// so this also works for applications opened from the Dock or before HopWorld restarted.
struct LaunchedRegion: Equatable {
    let timeZoneID: String?
    let localeID: String?

    init?(pid: pid_t) {
        var name = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&name, 3, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var data = [UInt8](repeating: 0, count: size)
        guard sysctl(&name, 3, &data, &size, nil, 0) == 0 else { return nil }
        self.init(processArguments: data.prefix(size))
    }

    /// `KERN_PROCARGS2`: an argument count, then NUL separated arguments and variables.
    init?(processArguments data: some Collection<UInt8>) {
        let strings = data.dropFirst(MemoryLayout<Int32>.size).split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        func value(_ key: String) -> String? {
            strings.first { $0.hasPrefix(key + "=") }.map { String($0.dropFirst(key.count + 1)) }
        }
        // macOS and Chrome can hide the variables. That is unknown, not "nothing was passed".
        guard value("HOME") != nil else { return nil }
        timeZoneID = value("TZ")
        localeID = value("LANGUAGE")
    }

    func matches(_ target: LocationEnvironment, systemTimeZone: String = TimeZone.current.identifier,
                 systemLanguage: String? = Locale.preferredLanguages.first) -> Bool {
        // Passing only one value is a choice made in the launch settings. Do not compare the other.
        if timeZoneID != nil || localeID != nil {
            return (timeZoneID ?? target.timeZoneID) == target.timeZoneID && (localeID ?? target.localeID) == target.localeID
        }
        func code(_ language: String) -> Locale.LanguageCode? { Locale.Language(identifier: language).languageCode }
        return systemTimeZone == target.timeZoneID && systemLanguage.map(code) == code(target.languageTag)
    }
}

/// A change to a dedicated proxy may cause a reconnect. Only accept the new
/// session if the same node still has the region and IP the user reviewed.
struct ApplicationLaunchTarget: Equatable {
    let marker: String
    let node: UUID
    let ip: String
    let environment: LocationEnvironment?

    func accepts(_ current: Self, afterReapplying: Bool) -> Bool {
        node == current.node && ip == current.ip && environment == current.environment &&
            (afterReapplying || marker == current.marker)
    }
}

/// Capture the expected exit before making a network request. A successful
/// request from an old session cannot authorize a new launch.
struct ClaudeLaunchCheck: Equatable {
    let rule: ClaudePrivacyRule
    let marker: String
    let targetIP: String
    let requiresFilter: Bool

    init?(rule: ClaudePrivacyRule, applied: ClaudePrivacyRule?, marker: String, targetIP: String?,
          requiresFilter: Bool, filterConfigured: Bool) {
        guard rule == applied, !marker.isEmpty, let targetIP, !targetIP.isEmpty,
              !requiresFilter || filterConfigured else { return nil }
        self.rule = rule
        self.marker = marker
        self.targetIP = targetIP
        self.requiresFilter = requiresFilter
    }

    func permits(observedIP: String?, current: Self?) -> Bool {
        current == self && observedIP == targetIP
    }
}

/// Opens a saved application, with optional region values from the location plugin. No global or persistent writes.
@MainActor
final class ApplicationLauncher: ObservableObject {
    private struct Launch {
        let environment: LocationEnvironment?
        let settings: ApplicationLaunchOptions
        let application: NSRunningApplication?
        let process: Process?
        var pid: pid_t? { application?.processIdentifier ?? process?.processIdentifier }
        var running: Bool { application.map { !$0.isTerminated } ?? (process?.isRunning == true) }
    }

    enum Status { case ready, launching, alreadyRunning, launched, needsRestart }
    @Published private var launches: [String: Launch] = [:]
    @Published private var launching: Set<String> = []
    /// Lifts the network restriction before the application makes its first request.
    var willOpen: (@MainActor () async -> Void)?

    func status(path: String, environment: LocationEnvironment?) -> Status {
        if launching.contains(path) { return .launching }
        let entry = launches[path].flatMap { $0.running ? $0 : nil }
        guard let pid = entry?.pid ?? Self.runningApplication(path: path)?.processIdentifier else { return .ready }
        // Without a confirmed target there is nothing to compare.
        guard let environment else { return entry == nil ? .alreadyRunning : .launched }
        if let entry, entry.environment != nil, !entry.settings.timeZone, !entry.settings.language { return .launched }
        if let region = LaunchedRegion(pid: pid) { return region.matches(environment) ? .launched : .needsRestart }
        guard let entry else { return .alreadyRunning }
        return entry.environment == environment ? .launched : .needsRestart
    }

    /// False while the application is closed, so one opened from the Dock is refused from its first request.
    func isOpenedHere(path: String) -> Bool {
        if launching.contains(path) { return true }
        let running = Self.runningApplications(path: path)
        return !running.isEmpty && running.allSatisfy { app in
            if let entry = launches[path], entry.running, entry.pid == app.processIdentifier { return true }
            // Hidden variables prove nothing. Do not cut off an application because of them.
            guard let region = LaunchedRegion(pid: app.processIdentifier) else { return true }
            return region.timeZoneID != nil || region.localeID != nil
        }
    }

    nonisolated static func runningApplication(path: String) -> NSRunningApplication? { runningApplications(path: path).first }

    /// Cursor and Grok Build share a bundle identifier. Match the saved app path.
    nonisolated private static func runningApplications(path: String) -> [NSRunningApplication] {
        // Resolve the saved path once. Resolving every running app hits the disk on the main thread.
        let resolvedPath = resolvedApplicationPath(path)
        return NSWorkspace.shared.runningApplications.filter { app in
            !app.isTerminated && matches(bundleURL: app.bundleURL, path: path, resolvedPath: resolvedPath)
        }
    }

    nonisolated static func isSameApplication(bundleURL: URL?, path: String) -> Bool {
        matches(bundleURL: bundleURL, path: path, resolvedPath: resolvedApplicationPath(path))
    }

    nonisolated private static func matches(bundleURL: URL?, path: String, resolvedPath: String) -> Bool {
        guard let bundlePath = bundleURL?.path else { return false }
        let candidate = trimmedApplicationPath(bundlePath)
        return candidate == trimmedApplicationPath(path) || candidate == resolvedPath
    }

    nonisolated private static func resolvedApplicationPath(_ path: String) -> String {
        trimmedApplicationPath(URL(fileURLWithPath: path).resolvingSymlinksInPath().path)
    }

    nonisolated private static func trimmedApplicationPath(_ path: String) -> String {
        var value = path
        while value.count > 1 && value.hasSuffix("/") { value.removeLast() }
        return value
    }

    /// Asks the application to quit, so it can still save or refuse. Never forces it.
    func quit(_ app: ProxyApplication, timeout: Duration = .seconds(20)) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        for running in Self.runningApplications(path: app.path) { running.terminate() }
        if let process = launches[app.path]?.process, process.isRunning { process.terminate() }
        while status(path: app.path, environment: nil) != .ready {
            guard ContinuousClock.now < deadline else {
                throw ApplicationProxyError.failed("\(app.name) 还没有退出，可能在等你保存或确认。请到 \(app.name) 中处理后再试，跃界不会强制结束它。")
            }
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    func launch(_ app: ProxyApplication, environment: LocationEnvironment?, privacy: ClaudePrivacyRule? = nil,
                settings: ApplicationLaunchOptions = .init(), webRTC: WebRTCProtectionMode = .off) async throws {
        try Task.checkCancellation()
        try app.validate()
        if let privacy {
            guard app.isBundle, app.path == privacy.path,
                  Bundle(path: app.path)?.bundleIdentifier == ClaudePrivacyRule.bundleID else {
                throw ApplicationProxyError.invalid("Claude 路径已更改，请重新选择。")
            }
        }
        guard status(path: app.path, environment: environment) == .ready else {
            throw ApplicationProxyError.invalid("\(app.name) 已运行，请完全退出后再打开。")
        }
        launching.insert(app.path)
        defer { launching.remove(app.path) }
        await willOpen?()
        try Task.checkCancellation()
        let url = URL(fileURLWithPath: app.path)
        if app.isBundle {
            let options = NSWorkspace.OpenConfiguration()
            options.allowsRunningApplicationSubstitution = false
            let variables = environment.map(settings.variables) ?? [:]
            options.environment = variables
            let frameworks = url.appendingPathComponent("Contents/Frameworks")
            let chromium = ["Electron Framework.framework", "Google Chrome Framework.framework",
                            "Microsoft Edge Framework.framework", "Brave Browser Framework.framework", "Chromium Framework.framework"]
                .contains { FileManager.default.fileExists(atPath: frameworks.appendingPathComponent($0).path) }
            options.arguments = environment.map { settings.arguments($0, chromium: chromium) } ?? []
            if let privacy {
                options.environment = variables.merging(privacy.launchEnvironment) { _, new in new }
                options.arguments += privacy.launchArguments
            } else {
                options.arguments += ApplicationLaunchOptions.webRTCArguments(webRTC, chromium: chromium)
            }
            let started = Date()
            let running = try await NSWorkspace.shared.openApplication(at: url, configuration: options)
            guard running.bundleURL?.resolvingSymlinksInPath().standardizedFileURL.path == app.path,
                  let date = running.launchDate, date >= started.addingTimeInterval(-1) else {
                throw ApplicationProxyError.invalid("无法确认是新启动的 \(app.name)，请退出后重试。")
            }
            launches[app.path] = Launch(environment: environment, settings: settings, application: running, process: nil)
        } else {
            let process = Process()
            process.executableURL = url
            process.environment = ProcessInfo.processInfo.environment.merging(environment.map(settings.variables) ?? [:]) { _, new in new }
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            launches[app.path] = Launch(environment: environment, settings: settings, application: nil, process: process)
        }
    }
}
