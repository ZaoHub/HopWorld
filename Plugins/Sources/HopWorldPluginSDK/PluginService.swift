import Foundation
import Darwin

/// User-process SDK. Implementations receive Host data only through typed requests.
public protocol PluginService {
    var id: String { get }
    var version: PluginVersion { get }
    var capabilities: [String] { get }
    var values: [String: String] { get }
    var requiredHostCapabilities: Set<String> { get }
    mutating func negotiate(_ handshake: PluginHandshake) throws
    func evaluate(_ inputs: [String: String]) throws -> String
    mutating func start() throws
    mutating func restore() throws
    mutating func apply(_ patch: [String: String]) throws
    mutating func receive(_ event: PluginConnectionEvent) throws
    mutating func revoke(_ permission: PluginPermission) throws
    mutating func prepareUpdate(to version: PluginVersion) throws
}

public extension PluginService {
    var requiredHostCapabilities: Set<String> { [] }
    mutating func negotiate(_ handshake: PluginHandshake) throws {}
    func evaluate(_ inputs: [String: String]) throws -> String { throw PluginFailure(.unsupportedAPI) }
    mutating func start() throws {}
    mutating func restore() throws {}
    mutating func apply(_ patch: [String: String]) throws { throw PluginFailure(.invalidArgument) }
    mutating func receive(_ event: PluginConnectionEvent) throws {}
    mutating func revoke(_ permission: PluginPermission) throws { try restore() }
    mutating func prepareUpdate(to version: PluginVersion) throws {}
}

public enum PluginServiceHost {
    public static func run(_ service: some PluginService) {
        signal(SIGPIPE, SIG_IGN)
        var service = service
        let input = FileHandle.standardInput
        let output = FileHandle.standardOutput
        var negotiated = false
        var running = false
        var revision: UInt64 = 0
        var lastEvent: PluginConnectionEvent?
        var replay: [UUID: (PluginMethod, PluginReply)] = [:]
        var operations: [UUID] = []

        defer { if running { try? service.restore() } }
        do {
            while let header = try read(4, from: input) {
                guard let data = try read(try PluginWire.length(header), from: input) else { return }
                let request = try PluginWire.decode(PluginRequest.self, body: data)
                var reply = PluginReply(requestId: request.requestId)
                do {
                    guard request.schemaVersion == PluginWire.schemaVersion else {
                        throw PluginFailure(.unsupportedAPI)
                    }
                    if let id = request.operationId, let (method, previous) = replay[id] {
                        guard method == request.method else { throw PluginFailure(.invalidArgument) }
                        reply = previous.correlated(to: request.requestId)
                    } else {
                        switch request.method {
                        case .negotiate:
                            guard !negotiated, let handshake = request.handshake,
                                  handshake.apiMajor == PluginWire.apiMajor, handshake.apiMinor >= 0 else {
                                throw PluginFailure(.unsupportedAPI)
                            }
                            guard service.requiredHostCapabilities.isSubset(of: handshake.hostCapabilities) else {
                                throw PluginFailure(.missingCapability)
                            }
                            try service.negotiate(handshake)
                            reply.negotiated = PluginCapabilities(
                                pluginID: service.id, pluginVersion: service.version,
                                negotiatedMinor: min(PluginWire.apiMinor, handshake.apiMinor),
                                capabilities: service.capabilities, nonce: handshake.nonce
                            )
                            negotiated = true
                        // One-shot policy queries never change config, enter snapshots, or reuse a decision.
                        case .evaluate:
                            guard negotiated, running, request.operationId == nil,
                                  let inputs = request.inputs, inputs.count <= 16,
                                  inputs.allSatisfy({ $0.key.utf8.count <= 64 && $0.value.utf8.count <= 128 }) else {
                                throw PluginFailure(.invalidArgument)
                            }
                            reply.decision = try service.evaluate(inputs)
                        case .getStatus, .getSnapshot:
                            guard negotiated else { throw PluginFailure(.unsupportedAPI) }
                            reply.running = running
                            if request.method == .getSnapshot {
                                reply.snapshot = PluginSnapshot(revision: revision, generatedAt: Date(), values: service.values)
                            }
                        default:
                            guard negotiated, request.operationId != nil else { throw PluginFailure(.invalidArgument) }
                            switch request.method {
                            case .start:
                                if !running { try service.start(); running = true }
                            case .stop, .restore, .prepareUpdate:
                                if request.method == .prepareUpdate, request.targetVersion == nil {
                                    throw PluginFailure(.invalidArgument)
                                }
                                try service.restore()
                                if request.method == .prepareUpdate {
                                    guard let target = request.targetVersion else { throw PluginFailure(.invalidArgument) }
                                    try service.prepareUpdate(to: target)
                                }
                                if request.method != .restore { running = false }
                                reply.recoveryComplete = true
                            case .applyConfig:
                                guard running else { throw PluginFailure(.busy, retryable: true) }
                                guard request.configRevision == revision else { throw PluginFailure(.revisionConflict) }
                                guard let patch = request.patch, patch.count <= 32,
                                      patch.allSatisfy({ $0.key.utf8.count <= 64 && $0.value.utf8.count <= 65536 }) else {
                                    throw PluginFailure(.invalidArgument)
                                }
                                try service.apply(patch)
                                revision += 1
                                reply.snapshot = PluginSnapshot(revision: revision, generatedAt: Date(), values: service.values)
                            case .revokePermission:
                                guard let permission = request.permissionId else { throw PluginFailure(.invalidArgument) }
                                try service.revoke(permission)
                            case .connectionEvent:
                                guard running, let event = request.event, event.schemaVersion == PluginWire.schemaVersion,
                                      event.sessionId == event.payload.sessionId,
                                      event.generation == event.payload.generation,
                                      event.sequence == event.payload.sequence else { throw PluginFailure(.invalidArgument) }
                                if let lastEvent, event.generation < lastEvent.generation
                                    || (event.generation == lastEvent.generation
                                        && (event.sequence <= lastEvent.sequence || event.sessionId != lastEvent.sessionId)) {
                                    throw PluginFailure(.staleGeneration)
                                }
                                try service.receive(event)
                                lastEvent = event
                                reply.snapshot = PluginSnapshot(revision: revision, generatedAt: Date(), values: service.values)
                            default:
                                throw PluginFailure(.invalidArgument)
                            }
                            reply.accepted = true
                        }
                    }
                } catch {
                    let failure = error as? PluginFailure ?? PluginFailure(.internalError)
                    reply.failure = PluginFailure(failure.code, retryable: failure.retryable, correlationId: request.requestId)
                }
                if let id = request.operationId, replay[id] == nil, request.method != .connectionEvent {
                    if operations.count == 128 {
                        replay.removeValue(forKey: operations.removeFirst())
                    }
                    operations.append(id)
                    replay[id] = (request.method, reply)
                }
                try output.write(contentsOf: PluginWire.frame(reply))
            }
        } catch {
            // EOF, malformed frames, and I/O failures close the private channel.
        }
    }

    private static func read(_ size: Int, from input: FileHandle) throws -> Data? {
        var result = Data()
        while result.count < size {
            guard let chunk = try input.read(upToCount: size - result.count), !chunk.isEmpty else {
                if result.isEmpty { return nil }
                throw PluginFailure(.invalidArgument)
            }
            result.append(chunk)
        }
        return result
    }
}

private extension PluginReply {
    func correlated(to requestId: UUID) -> Self {
        var reply = Self(requestId: requestId)
        reply.failure = failure.map { PluginFailure($0.code, retryable: $0.retryable, correlationId: requestId) }
        reply.negotiated = negotiated
        reply.accepted = accepted
        reply.running = running
        reply.recoveryComplete = recoveryComplete
        reply.snapshot = snapshot
        return reply
    }
}
