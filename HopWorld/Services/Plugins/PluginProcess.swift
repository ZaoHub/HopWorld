import Darwin
import Foundation

/// An inherited socket authenticates the child launched from the verified executable.
/// Neither side listens on a discoverable port or accepts other clients.
actor PluginProcess {
    private let process: Process
    private let socket: FileHandle
    private var closed = false

    init(executable: URL, arguments: [String], onExit: @escaping @Sendable () -> Void) throws {
        var descriptors: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
            throw PluginFailure(.internalError)
        }
        socket = FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true)
        let peer = FileHandle(fileDescriptor: descriptors[1], closeOnDealloc: true)
        defer { try? peer.close() }

        var yes: Int32 = 1
        guard fcntl(descriptors[0], F_SETFD, FD_CLOEXEC) != -1,
              fcntl(descriptors[1], F_SETFD, FD_CLOEXEC) != -1,
              fcntl(descriptors[0], F_SETFL, O_NONBLOCK) != -1,
              setsockopt(descriptors[0], SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size)) == 0
        else { throw PluginFailure(.internalError) }

        process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.environment = ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"]
        process.standardInput = peer
        process.standardOutput = peer
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in onExit() }
        try process.run()
    }

    func call(_ request: PluginRequest) throws -> PluginReply {
        guard !closed else { throw PluginFailure(.internalError, retryable: true) }
        // Initial negotiation also waits for macOS to launch the freshly installed executable.
        // Keep normal requests bounded even when cold-start verification takes several seconds.
        let deadline = ProcessInfo.processInfo.systemUptime + (request.method == .negotiate ? 8 : 3)
        let fd = socket.fileDescriptor
        var frame = try PluginWire.frame(request)
        do {
            try Self.transfer(&frame, on: fd, writing: true, deadline: deadline)
            var header = Data(count: 4)
            try Self.transfer(&header, on: fd, writing: false, deadline: deadline)
            var body = Data(count: try PluginWire.length(header))
            try Self.transfer(&body, on: fd, writing: false, deadline: deadline)
            let reply = try PluginWire.decode(PluginReply.self, body: body)
            guard reply.schemaVersion == PluginWire.schemaVersion, reply.requestId == request.requestId else {
                throw PluginFailure(.unsupportedAPI)
            }
            return reply
        } catch {
            close()
            throw error
        }
    }

    /// Closing the private channel first gives the SDK its EOF recovery path.
    func close() {
        guard !closed else { return }
        closed = true
        shutdown(socket.fileDescriptor, SHUT_RDWR)
        try? socket.close()
        let deadline = ProcessInfo.processInfo.systemUptime + 0.3
        while process.isRunning && ProcessInfo.processInfo.systemUptime < deadline { usleep(10_000) }
        if process.isRunning { process.terminate() }
        let killDeadline = ProcessInfo.processInfo.systemUptime + 0.2
        while process.isRunning && ProcessInfo.processInfo.systemUptime < killDeadline { usleep(10_000) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }

    private static func transfer(_ data: inout Data, on fd: Int32, writing: Bool, deadline: TimeInterval) throws {
        var offset = 0
        let size = data.count
        while offset < size {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw PluginFailure(.timeout, retryable: true) }
            var descriptor = pollfd(fd: fd, events: Int16(writing ? POLLOUT : POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, Int32((remaining * 1000).rounded(.up)))
            if ready < 0 && errno == EINTR { continue }
            if ready == 0 { throw PluginFailure(.timeout, retryable: true) }
            guard ready > 0 else { throw PluginFailure(.internalError, retryable: true) }
            let count = data.withUnsafeMutableBytes { bytes in
                let base = bytes.baseAddress?.advanced(by: offset)
                return writing ? Darwin.write(fd, base, size - offset) : Darwin.read(fd, base, size - offset)
            }
            if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard count > 0 else { throw PluginFailure(.internalError, retryable: true) }
            offset += count
        }
    }
}
