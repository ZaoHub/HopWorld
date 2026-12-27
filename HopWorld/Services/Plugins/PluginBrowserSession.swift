import AppKit
import Combine
import Foundation

@MainActor
/// Owns the disposable browser process and transports the approved plugin command.
final class PluginBrowserSession: ObservableObject {
    enum Phase { case waiting, ready, applying, active, failed }

    @Published private(set) var phase: Phase = .waiting
    var acceptedEnvironment: LocationEnvironment? { phase == .active ? command?.environment : nil }
    private let applicationPath: String
    let regularChrome: RegularChromeLocation?

    private struct PageConnection {
        let socket: URLSessionWebSocketTask
        var appliedGeneration: Int?
    }

    private let session: URLSession
    private var browser: Process?
    private var profile: URL?
    private var proxyPort: Int?
    private var loop: Task<Void, Never>?
    private var pages: [URL: PageConnection] = [:]
    private var command: BrowserLocationOverride?
    private var expiresAt: Date?
    private var commandID = 0
    private var generation = 0
    private var applicationDeadline: ContinuousClock.Instant?
    private var resumeTimeout: Task<Void, Never>?
    private(set) var waitingForPlanUntil: Date?

    init(applicationPath: String) {
        self.applicationPath = applicationPath
        regularChrome = Bundle(path: applicationPath)?.bundleIdentifier == "com.google.Chrome" ? RegularChromeLocation() : nil
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 2
        configuration.connectionProxyDictionary = [:]
        session = URLSession(configuration: configuration)
    }

    func update(command: PluginBrowserPlan.Command?, expiresAt: Date?, proxyPort: Int?, environment: LocationEnvironment? = nil) {
        guard let command = BrowserLocationOverride(position: command, environment: environment),
              let expiresAt, expiresAt > .now, let proxyPort, (1...65535).contains(proxyPort) else {
            clearTarget()
            return
        }
        apply(command, expiresAt: expiresAt, proxyPort: proxyPort)
    }

    /// Only the explicitly selected fixed mode may use the browser's normal network settings.
    func updateFixed(_ position: PluginSafariPlan.Fix?) {
        guard let position, position.allowedToForward,
              let command = BrowserLocationOverride(position: position.command, environment: nil) else {
            clearTarget()
            return
        }
        apply(command, expiresAt: position.expiresAt, proxyPort: nil)
    }

    private func apply(_ command: BrowserLocationOverride, expiresAt: Date, proxyPort: Int?) {
        cancelPlanWait()
        regularChrome?.update(command: command, expiresAt: expiresAt)
        let proxyChanged = self.proxyPort != proxyPort
        if proxyChanged {
            closeWindow()
            self.proxyPort = proxyPort
        }
        if self.command != command || proxyChanged {
            generation += 1
            if browser?.isRunning == true {
                beginApplying()
            } else {
                setPhase(.ready)
            }
        }
        self.command = command
        self.expiresAt = expiresAt
        if loop == nil { loop = Task { [weak self] in await self?.run() } }
    }

    func stop() {
        clearTarget()
    }

    /// Keep the user's browser window and its proxy. Detaching the page session
    /// releases the old geolocation override without sending any new coordinates.
    func useSystemLocation() {
        cancelPlanWait()
        regularChrome?.useSystemLocation()
        guard command != nil || loop != nil else { return }
        generation += 1
        command = nil
        expiresAt = nil
        applicationDeadline = nil
        loop?.cancel()
        loop = nil
        disconnectPages()
        setPhase(.waiting)
    }

    /// While the off reply is in flight, leave the old override detached. The
    /// same window can resume only on its existing proxy, within one plugin call.
    func waitForBrowserPlan(proxyPort: Int?, until expiry: Date) -> Bool {
        let now = Date()
        guard command == nil, let proxyPort, self.proxyPort == proxyPort, expiry > now else { return false }
        if let waitingForPlanUntil, waitingForPlanUntil <= expiry { return waitingForPlanUntil > now }
        cancelPlanWait()
        let deadline = min(expiry, now.addingTimeInterval(3))
        waitingForPlanUntil = deadline
        resumeTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow))) }
            catch { return }
            guard !Task.isCancelled else { return }
            self?.clearTarget()
        }
        return true
    }

    private func cancelPlanWait() {
        resumeTimeout?.cancel()
        resumeTimeout = nil
        waitingForPlanUntil = nil
    }

    private func closeWindow() {
        if let browser, browser.isRunning { browser.terminate() }
        browser = nil
        profile = nil
        applicationDeadline = nil
        disconnectPages()
    }

    func open() {
        guard command != nil, expiresAt.map({ $0 > .now }) == true else { return }
        if let browser, browser.isRunning {
            NSRunningApplication(processIdentifier: browser.processIdentifier)?.activate(options: [])
            return
        }
        guard let executable = Bundle(path: applicationPath)?.executableURL?.resolvingSymlinksInPath() else {
            setPhase(.failed)
            return
        }
        do {
            try launch(executable: executable, proxyPort: proxyPort)
            beginApplying()
        } catch {
            setPhase(.failed)
        }
    }

    private func launch(executable: URL, proxyPort: Int?) throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("HopWorld-Location-Browser-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let process = Process()
        process.executableURL = executable
        process.arguments = [
            "--user-data-dir=\(directory.path)", "--remote-debugging-port=0", "--no-first-run",
            "--no-default-browser-check", "--disable-background-mode", ChromiumWebRTC.restrictUDP, "about:blank"
        ]
        if let proxyPort {
            process.arguments?.insert(contentsOf: ["--proxy-server=http://127.0.0.1:\(proxyPort)", "--disable-quic"], at: 0)
        }
        if let environment = command?.environment {
            process.environment = ProcessInfo.processInfo.environment.merging(environment.variables) { _, new in new }
            process.arguments?.insert(contentsOf: environment.launchArguments(chromium: true), at: 0)
        }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in try? FileManager.default.removeItem(at: directory) }
        do {
            try process.run()
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        browser = process
        profile = directory
    }

    private static func message(id: Int, command: BrowserLocationOverride.Operation) -> String? {
        let body: [String: Any] = ["id": id, "method": command.method, "params": command.params]
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private func clearTarget() {
        cancelPlanWait()
        regularChrome?.update(command: nil, expiresAt: nil)
        guard command != nil || phase != .waiting || browser != nil || proxyPort != nil else { return }
        generation += 1
        command = nil
        expiresAt = nil
        proxyPort = nil
        loop?.cancel()
        loop = nil
        closeWindow()
        setPhase(.waiting)
    }

    private func setPhase(_ newPhase: Phase) {
        if phase != newPhase { phase = newPhase }
    }

    private func beginApplying() {
        applicationDeadline = ContinuousClock.now.advanced(by: .seconds(8))
        setPhase(.applying)
    }

    private func disconnectPages() {
        // Chrome restores page geolocation when the owning DevTools session detaches.
        for page in pages.values { page.socket.cancel(with: .normalClosure, reason: nil) }
        pages.removeAll()
    }

    private func run() async {
        while !Task.isCancelled, let command {
            guard expiresAt.map({ $0 > .now }) == true else {
                clearTarget()
                return
            }
            await poll(command, generation: generation)
            let untilExpiry = expiresAt?.timeIntervalSinceNow ?? 0
            let untilFailure = applicationDeadline.map { ContinuousClock.now.duration(to: $0) } ?? .seconds(1)
            try? await Task.sleep(for: max(.zero, min(.seconds(1), .seconds(untilExpiry), untilFailure)))
        }
    }

    private func poll(_ command: BrowserLocationOverride, generation token: Int) async {
        guard phase != .failed else { return }
        guard browser?.isRunning == true else {
            disconnectPages()
            applicationDeadline = nil
            setPhase(phase == .applying ? .failed : .ready)
            return
        }
        if applicationDeadline.map({ $0 <= ContinuousClock.now }) == true {
            closeWindow()
            setPhase(.failed)
            return
        }
        let availableSockets = try? await pageSockets()
        guard !Task.isCancelled, token == generation, let expiresAt, expiresAt > .now else { return }
        if phase == .active, availableSockets == nil || availableSockets?.contains(where: {
            guard let page = pages[$0] else { return false }
            return page.appliedGeneration != nil && page.socket.state != .running
        }) == true {
            closeWindow()
            setPhase(.failed)
            return
        }
        let sockets = availableSockets ?? []
        for url in Array(pages.keys) where !sockets.contains(url) {
            pages.removeValue(forKey: url)?.socket.cancel(with: .normalClosure, reason: nil)
        }

        let needsCommand = sockets.filter {
            pages[$0]?.socket.state != .running || pages[$0]?.appliedGeneration != token
        }
        if sockets.isEmpty || !needsCommand.isEmpty, applicationDeadline == nil { beginApplying() }
        for url in needsCommand {
            guard let deadline = applicationDeadline else { break }
            let remaining = min(ContinuousClock.now.duration(to: deadline), .seconds(expiresAt.timeIntervalSinceNow))
            guard remaining > .zero else { break }
            if pages[url]?.socket.state != .running {
                let socket = session.webSocketTask(with: url)
                socket.resume()
                pages[url] = PageConnection(socket: socket)
            }
            guard let page = pages[url] else { continue }
            var accepted = true
            for operation in command.operations {
                let left = min(ContinuousClock.now.duration(to: deadline), .seconds(expiresAt.timeIntervalSinceNow))
                guard left > .zero, token == generation, !Task.isCancelled,
                      await forward(operation, to: page.socket, timeout: min(.seconds(2), left)) else {
                    accepted = false
                    break
                }
            }
            guard !Task.isCancelled, token == generation, self.expiresAt.map({ $0 > .now }) == true else { return }
            if accepted {
                pages[url]?.appliedGeneration = token
            } else {
                pages.removeValue(forKey: url)?.socket.cancel(with: .goingAway, reason: nil)
            }
        }
        if applicationDeadline.map({ $0 <= ContinuousClock.now }) == true {
            closeWindow()
            setPhase(.failed)
        } else if !sockets.isEmpty && sockets.allSatisfy({ pages[$0]?.appliedGeneration == token }) {
            applicationDeadline = nil
            setPhase(.active)
        }
    }

    private func pageSockets() async throws -> [URL] {
        guard let browser, browser.isRunning, let profile,
              let portFile = try? String(contentsOf: profile.appendingPathComponent("DevToolsActivePort"), encoding: .utf8),
              let firstLine = portFile.split(whereSeparator: \.isNewline).first,
              let port = UInt16(firstLine), port > 0 else { return [] }
        let base = "127.0.0.1:\(port)"
        let url = URL(string: "http://\(base)/json/list")!
        var request = URLRequest(url: url)
        request.timeoutInterval = 1.2
        let (data, response) = try await session.data(for: request)
        guard response.url == url, (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode([DebugPage].self, from: data).compactMap { page in
            guard page.type == "page", page.id.count == 32, page.id.allSatisfy(\.isHexDigit) else { return nil }
            return URL(string: "ws://\(base)/devtools/page/\(page.id)")
        }
    }

    private func forward(_ command: BrowserLocationOverride.Operation, to socket: URLSessionWebSocketTask, timeout: Duration) async -> Bool {
        commandID += 1
        let id = commandID
        guard let message = Self.message(id: id, command: command) else { return false }
        let timeout = Task {
            try await Task.sleep(for: timeout)
            socket.cancel(with: .goingAway, reason: nil)
        }
        defer { timeout.cancel() }
        do {
            try await socket.send(.string(message))
            while !Task.isCancelled {
                guard case .string(let response) = try await socket.receive(),
                      let body = try? JSONDecoder().decode(CommandReply.self, from: Data(response.utf8)),
                      body.id == id else { continue }
                return body.result != nil
            }
        } catch {}
        return false
    }
}

private struct DebugPage: Decodable {
    let id: String
    let type: String
}

private struct CommandReply: Decodable {
    struct Result: Decodable {}
    let id: Int
    let result: Result?
}

/// Connects to Chrome's user-approved browser WebSocket. Only host-approved regional and geolocation commands are applied to page sessions.
@MainActor
final class RegularChromeLocation: ObservableObject {
    enum Phase { case idle, connecting, active, permissionRequired, fileAccessRequired, failed }

    @Published private(set) var phase: Phase = .idle
    var acceptedEnvironment: LocationEnvironment? { phase == .active ? command?.environment : nil }
    private let dataDirectory: URL
    private let transport: URLSession
    private var socket: URLSessionWebSocketTask?
    private var task: Task<Void, Never>?
    private var pollDelay: Task<Void, Never>?
    private var command: BrowserLocationOverride?
    private var expiresAt: Date?
    private var nextID = 0
    private(set) var usesSystemLocation = false
    private var exportedConnectionFile: (url: URL, data: Data)?

    var connectionDirectoryPath: String {
        (dataDirectory.path as NSString).abbreviatingWithTildeInPath
    }

    private var connectionFile: URL {
        dataDirectory.appendingPathComponent("DevToolsActivePort").standardizedFileURL
    }

    init(dataDirectory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Google/Chrome", isDirectory: true)) {
        self.dataDirectory = dataDirectory
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        transport = URLSession(configuration: configuration)
    }

    func update(command: BrowserLocationOverride?, expiresAt: Date?) {
        usesSystemLocation = false
        guard let command, let expiresAt, expiresAt > .now else {
            self.command = nil
            self.expiresAt = nil
            disconnect()
            return
        }
        if self.command != command, socket != nil {
            phase = .connecting
            pollDelay?.cancel()
        }
        self.command = command
        self.expiresAt = expiresAt
    }

    func useSystemLocation() {
        guard !usesSystemLocation else { return }
        usesSystemLocation = true
        command = nil
        expiresAt = nil
        phase = socket == nil ? .idle : .connecting
        pollDelay?.cancel()
    }

    func chooseConnectionFile() {
        guard let file = selectConnectionFile(prompt: "连接 Chrome") else { return }
        connect(from: file)
    }

    func downloadConnectionFile() throws -> URL? {
        let data: Data
        do {
            data = try readConnectionFile()
        } catch where Self.isFileAccessDenied(error) {
            guard let file = selectConnectionFile(prompt: "读取连接文件") else { return nil }
            guard file.standardizedFileURL == connectionFile else { throw CocoaError(.fileReadNoPermission) }
            data = try readConnectionFile(file)
        }
        guard let contents = String(data: data, encoding: .utf8), Self.endpoint(contents) != nil else {
            throw CocoaError(.fileReadCorruptFile)
        }

        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        if let savedCopy = downloads?.appendingPathComponent(connectionFile.lastPathComponent),
           let attributes = try? savedCopy.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
           attributes.isRegularFile == true, attributes.isSymbolicLink == false {
            let alert = NSAlert()
            alert.messageText = "替换下载目录中的 DevToolsActivePort？"
            alert.informativeText = "会用 Chrome 当前的连接文件更新这份下载副本。"
            alert.addButton(withTitle: "替换副本")
            alert.addButton(withTitle: "另存为…")
            alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                do {
                    try saveConnectionCopy(data, to: savedCopy)
                    return savedCopy
                } catch CocoaError.fileWriteNoPermission {
                    // Use the save panel to let the user grant access to the destination.
                }
            case .alertSecondButtonReturn:
                break
            default:
                return nil
            }
        }

        let panel = NSSavePanel()
        panel.title = "保存 Chrome 连接文件副本"
        panel.message = "已读取 Chrome 原文件。保留文件名并点「保存」。如果此处已有同名副本，按提示点「替换」。"
        panel.nameFieldStringValue = connectionFile.lastPathComponent
        panel.directoryURL = downloads
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        try saveConnectionCopy(data, to: url)
        return url
    }

    private func selectConnectionFile(prompt: String) -> URL? {
        let panel = NSOpenPanel()
        panel.directoryURL = dataDirectory
        panel.message = "请选择 Chrome 的 DevToolsActivePort 文件，以读取本地调试连接地址。"
        panel.prompt = prompt
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func readConnectionFile(_ chosenFile: URL? = nil) throws -> Data {
        let file = chosenFile ?? connectionFile
        let original = file.standardizedFileURL == connectionFile
        guard original || file.standardizedFileURL == exportedConnectionFile?.url else {
            throw CocoaError(.fileReadNoPermission)
        }
        let scoped = chosenFile?.startAccessingSecurityScopedResource() == true
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: file)
        guard original || data == exportedConnectionFile?.data else { throw CocoaError(.fileReadCorruptFile) }
        return data
    }

    private func saveConnectionCopy(_ data: Data, to url: URL) throws {
        let target = url.standardizedFileURL
        guard target.resolvingSymlinksInPath() != connectionFile.resolvingSymlinksInPath() else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let files = FileManager.default
        let staging = try files.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                    appropriateFor: target, create: true)
        defer { try? files.removeItem(at: staging) }
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: staging.path)
        let copy = staging.appendingPathComponent(connectionFile.lastPathComponent)
        try data.write(to: copy)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy.path)
        if files.fileExists(atPath: target.path) {
            _ = try files.replaceItemAt(target, withItemAt: copy, backupItemName: nil, options: .usingNewMetadataOnly)
        } else {
            try files.moveItem(at: copy, to: target)
        }
        exportedConnectionFile = (target, data)
    }

    private static func isFileAccessDenied(_ error: Error) -> Bool {
        let failure = error as NSError
        return failure.domain == NSCocoaErrorDomain && failure.code == NSFileReadNoPermissionError
    }

    func connect(from selectedFile: URL? = nil) {
        guard task == nil, command != nil, expiresAt.map({ $0 > .now }) == true else { return }
        let data: Data
        do {
            data = try readConnectionFile(selectedFile)
        } catch {
            phase = Self.isFileAccessDenied(error) ? .fileAccessRequired : .permissionRequired
            return
        }
        guard let contents = String(data: data, encoding: .utf8), let endpoint = Self.endpoint(contents) else {
            phase = .permissionRequired
            return
        }

        let socket = transport.webSocketTask(with: endpoint)
        self.socket = socket
        phase = .connecting
        socket.resume()
        task = Task { [weak self] in await self?.run(socket) }
    }

    func disconnect() {
        pollDelay?.cancel()
        pollDelay = nil
        task?.cancel()
        task = nil
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        phase = .idle
    }

    private static func endpoint(_ contents: String) -> URL? {
        let lines = contents.split(whereSeparator: \.isNewline)
        guard lines.count == 2, let port = UInt16(lines[0]), port > 0,
              lines[1].hasPrefix("/devtools/browser/"),
              UUID(uuidString: String(lines[1].dropFirst("/devtools/browser/".count))) != nil else { return nil }
        return URL(string: "ws://127.0.0.1:\(port)\(lines[1])")
    }

    /// Wake the existing reader on a mode change without cancelling its socket
    /// or starting a second reader while a reply is in flight.
    private func waitForNextPoll(_ socket: URLSessionWebSocketTask) async {
        let delay = Task<Void, Never> { try? await Task.sleep(for: .milliseconds(600)) }
        pollDelay = delay
        await delay.value
        if self.socket === socket { pollDelay = nil }
    }

    private func run(_ socket: URLSessionWebSocketTask) async {
        var pages: [String: (sessionID: String, applied: BrowserLocationOverride)] = [:]
        var firstRequest = true
        do {
            while !Task.isCancelled, self.socket === socket {
                if usesSystemLocation {
                    // Leave the authorized browser connection idle. Do not attach new pages.
                    // A failed detach tears down the socket and releases the remaining sessions.
                    for page in pages.values {
                        _ = try await request("Emulation.clearGeolocationOverride", in: page.sessionID, to: socket, timeout: 2)
                        _ = try await request("Target.detachFromTarget", params: ["sessionId": page.sessionID], to: socket, timeout: 2)
                    }
                    pages.removeAll()
                    guard !Task.isCancelled, self.socket === socket else { return }
                    guard usesSystemLocation else { continue }
                    if phase != .idle { phase = .idle }
                    await waitForNextPoll(socket)
                    continue
                }
                guard let command, let expiresAt, expiresAt > .now else { break }
                let targets = try await request("Target.getTargets", to: socket, timeout: firstRequest ? 30 : 3)
                firstRequest = false
                guard self.command == command else { continue }
                let list = (targets["targetInfos"] as? [[String: Any]] ?? []).compactMap { info -> String? in
                    guard info["type"] as? String == "page", let id = info["targetId"] as? String,
                          let url = info["url"] as? String,
                          url.isEmpty || url == "about:blank" || ["http", "https"].contains(URL(string: url)?.scheme ?? "") else { return nil }
                    return id
                }
                guard !Task.isCancelled, self.socket === socket else { return }
                // Detach pages that switched to a non-web URL as well as pages that were closed.
                for id in Array(pages.keys) where !list.contains(id) {
                    guard let page = pages.removeValue(forKey: id) else { continue }
                    _ = try? await request("Target.detachFromTarget", params: ["sessionId": page.sessionID], to: socket, timeout: 2)
                }
                for id in list where pages[id]?.applied != command {
                    guard !Task.isCancelled, self.socket === socket,
                          self.command == command, self.expiresAt.map({ $0 > .now }) == true else { break }
                    let sessionID: String
                    if let page = pages[id] {
                        sessionID = page.sessionID
                    } else {
                        let result = try await request("Target.attachToTarget",
                                                       params: ["targetId": id, "flatten": true], to: socket, timeout: 3)
                        guard let id = result["sessionId"] as? String else { throw URLError(.badServerResponse) }
                        sessionID = id
                    }
                    guard !Task.isCancelled, self.socket === socket, self.command == command,
                          self.expiresAt.map({ $0 > .now }) == true else {
                        _ = try? await request("Target.detachFromTarget", params: ["sessionId": sessionID], to: socket, timeout: 2)
                        pages[id] = nil
                        break
                    }
                    for operation in command.operations {
                        guard !Task.isCancelled, self.socket === socket, self.command == command,
                              self.expiresAt.map({ $0 > .now }) == true else { break }
                        _ = try await request(operation.method, params: operation.params, in: sessionID, to: socket, timeout: 3)
                    }
                    guard self.command == command, self.expiresAt.map({ $0 > .now }) == true else {
                        _ = try? await request("Target.detachFromTarget", params: ["sessionId": sessionID], to: socket, timeout: 2)
                        pages[id] = nil
                        break
                    }
                    pages[id] = (sessionID, command)
                }
                guard !Task.isCancelled, self.socket === socket else { return }
                guard self.command == command, self.expiresAt.map({ $0 > .now }) == true else { continue }
                phase = !list.isEmpty && list.allSatisfy { pages[$0]?.applied == command } ? .active : .connecting
                await waitForNextPoll(socket)
            }
            if self.socket === socket { disconnect() }
        } catch {
            if self.socket === socket {
                disconnect()
                phase = .failed
            }
        }
    }

    private func request(_ method: String, params: [String: Any] = [:], in sessionID: String? = nil,
                         to socket: URLSessionWebSocketTask, timeout: Int) async throws -> [String: Any] {
        nextID += 1
        let id = nextID
        var body: [String: Any] = ["id": id, "method": method, "params": params]
        if let sessionID { body["sessionId"] = sessionID }
        let message = try JSONSerialization.data(withJSONObject: body)
        let watchdog = Task {
            try await Task.sleep(for: .seconds(timeout))
            socket.cancel(with: .goingAway, reason: nil)
        }
        defer { watchdog.cancel() }
        try await socket.send(.string(String(decoding: message, as: UTF8.self)))
        while !Task.isCancelled {
            guard case .string(let text) = try await socket.receive(),
                  let response = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                  response["id"] as? Int == id else { continue }
            guard let result = response["result"] as? [String: Any] else { throw URLError(.badServerResponse) }
            return result
        }
        throw CancellationError()
    }
}
