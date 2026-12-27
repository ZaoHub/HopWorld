import Combine
import Darwin
import Foundation

@MainActor
final class PluginManager: ObservableObject {
    /// Host adapters own resources (such as active connections) that cannot live in a service.
    enum Interruption { case disable, revoke, replace, shutdown, unexpected }
    struct Adapter {
        let interrupt: (Interruption) async -> Void
        let synchronize: () -> Void
        let removed: () async -> Void
        /// The service's recoveryComplete reply does not cover resources owned by the host.
        var restorationConfirmed: @MainActor () -> Bool = { true }
    }
    var adapters: [String: Adapter] = [:]

    enum Phase: String {
        case downloading, verifying, installing, starting, stopping, restoring, uninstalling
    }

    struct Installed: Codable {
        let directory: UUID
        let manifest: PluginManifest
    }

    /// A request from a plugin control expires if the installation or grants change.
    struct ActivationRequest: Equatable {
        let id: String
        let directory: UUID
        let grants: Set<PluginPermission>
    }

    struct Record: Codable {
        var current: Installed
        var previous: Installed?
        var grants: Set<PluginPermission>
        var recoveryOwed = false
        var provisional = false
        var enabled: Bool?
        var rollbackGrants: Set<PluginPermission>?

        func applyingDefaults(for entry: PluginCatalogEntry) -> Self {
            guard entry.id == current.manifest.id else { return self }
            var record = self
            let allowed = current.manifest.permissions.intersection(entry.allowedPermissions)
            record.grants = grants.union(entry.defaultPermissions).intersection(allowed)
            return record
        }
    }

    struct CatalogCache: Codable {
        let checkedAt: Date
        let release: PluginRelease?
        var revokedVersions: [PluginVersion]?
    }

    private struct Running {
        let token: UUID
        let process: PluginProcess
    }

    @Published private(set) var records: [String: Record] = [:]
    @Published private(set) var cache: [String: CatalogCache] = [:]
    @Published private(set) var phases: [String: Phase] = [:]
    @Published private(set) var progress: [String: Double] = [:]
    @Published private(set) var failures: [String: PluginFailure] = [:]
    @Published private(set) var releaseCheckFailures: [String: PluginReleaseCheckFailure] = [:]
    var checkFailures: Set<String> { Set(releaseCheckFailures.keys) }
    @Published private(set) var isChecking = false
    @Published private(set) var checkingIDs: Set<String> = []
    @Published private(set) var runningIDs: Set<String> = []

    let catalog: [PluginCatalogEntry]
    private let root: URL
    private let source: PluginReleaseSource
    private let arguments: (PluginManifest) -> [String]
    private var running: [String: Running] = [:]
    private var lockDescriptor: Int32 = -1
    private var recoveredOnLaunch = false
    private var stopping = false
    private var network: Network?
    private var networkID = UUID()
    private var networkGeneration: UInt64 = 0
    private var eventSequence: UInt64 = 0
    private var queuedUpdates: [String: PluginConnectionEventType] = [:]
    private var sendingUpdates: Set<String> = []

    convenience init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        self.init(root: base.appendingPathComponent("HopWorld/Plugins", isDirectory: true),
                  catalog: PluginCatalogEntry.official,
                  source: PluginReleaseSource(hostVersion: version.flatMap(PluginVersion.init) ?? PluginVersion("0.0.0")!))
    }

    init(root: URL, catalog: [PluginCatalogEntry], source: PluginReleaseSource,
         arguments: @escaping (PluginManifest) -> [String] = { _ in [] }) {
        self.root = root
        self.catalog = catalog
        self.source = source
        self.arguments = arguments
        for entry in catalog {
            if let record: Record = load("installed.json", id: entry.id) {
                records[entry.id] = record.applyingDefaults(for: entry)
            }
            if let cached: CatalogCache = load("catalog.json", id: entry.id) {
                cache[entry.id] = cached
            }
        }
    }

    deinit {
        if lockDescriptor >= 0 { Darwin.close(lockDescriptor) }
    }

    func recoverInterruptedOperations() async {
        guard !recoveredOnLaunch else { return }
        do { try acquireLock() } catch { return }
        recoveredOnLaunch = true
        for entry in catalog {
            let id = entry.id
            guard let record = records[id] else { continue }
            if record.recoveryOwed || record.provisional {
                await perform(id, phase: .restoring) {
                    try await self.recover(id)
                }
            }
            if records[id]?.enabled == true, failures[id] == nil, !requiresUpdate(id) {
                await start(id)
            }
        }
        for entry in catalog where phases[entry.id] == nil { purgeUnusedVersions(entry.id) }
    }

    func refresh() async {
        guard !stopping, !isChecking, !catalog.isEmpty else { return }
        isChecking = true
        checkingIDs = Set(catalog.map(\.id))
        defer {
            checkingIDs = []
            isChecking = false
        }
        do {
            try acquireLock()
        } catch {
            for id in checkingIDs { releaseCheckFailures[id] = .unavailable }
            return
        }
        await withTaskGroup(of: Void.self) { tasks in
            var pending = catalog.makeIterator()
            for _ in 0..<3 {
                guard let entry = pending.next() else { break }
                tasks.addTask { await self.checkRelease(entry) }
            }
            while await tasks.next() != nil {
                if !Task.isCancelled, let entry = pending.next() {
                    tasks.addTask { await self.checkRelease(entry) }
                }
            }
        }
    }

    private func checkRelease(_ entry: PluginCatalogEntry) async {
        defer { checkingIDs.remove(entry.id) }
        do {
            let base = directory(for: entry.id)
            try PluginReleaseSource.makeDirectory(base)
            let (release, announced) = try await source.check(entry, in: base)
            let revoked = (cache[entry.id]?.revokedVersions ?? []) + announced
            let result = CatalogCache(checkedAt: .now, release: release, revokedVersions: revoked.reduce(into: []) {
                if !$0.contains($1) { $0.append($1) }
            })
            try save(result, as: "catalog.json", id: entry.id)
            cache[entry.id] = result
            releaseCheckFailures[entry.id] = nil
            if let version = records[entry.id]?.current.manifest.version, isRevoked(version, id: entry.id),
               runningIDs.contains(entry.id) {
                await stop(entry.id)
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            if let failure = error as? PluginReleaseCheckFailure {
                releaseCheckFailures[entry.id] = failure
            } else if error is URLError {
                releaseCheckFailures[entry.id] = .network
            } else if let failure = error as? PluginFailure, failure.code == .signatureInvalid {
                releaseCheckFailures[entry.id] = .verification
            } else if let failure = error as? PluginFailure,
                      [.unsupportedAPI, .unsupportedPlatform, .hostTooOld, .missingCapability].contains(failure.code) {
                releaseCheckFailures[entry.id] = .incompatible(failure.code)
            } else {
                releaseCheckFailures[entry.id] = .unavailable
            }
        }
    }

    func inspectLocalPackage(_ url: URL, id: String) throws -> PluginRelease {
        let release = try source.inspectLocalPackage(url, entry: entry(id))
        guard !isRevoked(release.manifest.version, id: id) else { throw PluginFailure(.signatureInvalid) }
        return release
    }

    func install(_ release: PluginRelease, id: String, grants: Set<PluginPermission>, localPackage: URL? = nil) async {
        await perform(id, phase: .downloading) {
            let entry = try self.entry(id)
            let old = self.records[id]
            guard !self.isRevoked(release.manifest.version, id: id),
                  old.map({ $0.current.manifest.version < release.manifest.version }) ?? true else {
                throw PluginFailure(.invalidArgument)
            }
            guard !entry.requiresAllPermissions || grants == entry.allowedPermissions,
                  grants.isSubset(of: release.manifest.permissions),
                  grants.isSubset(of: entry.allowedPermissions) else { throw PluginFailure(.permissionDenied) }
            let staged = UUID()
            let url = self.versionDirectory(staged, id: id)
            try PluginReleaseSource.makeDirectory(url)
            let manifest: PluginManifest
            if let localPackage {
                manifest = try await self.source.stageLocalPackage(localPackage, release: release, entry: entry, in: url)
            } else {
                manifest = try await self.source.stage(release, entry: entry, in: url) { [weak self] fraction in
                    Task { @MainActor in
                        if self?.phases[id] == .downloading { self?.progress[id] = fraction }
                    }
                }
            }
            self.phases[id] = .verifying
            _ = try await self.source.verifyFiles(in: url, entry: entry, checkNotary: true)
            try Task.checkCancellation()

            let wasRunning = self.runningIDs.contains(id)
            if old != nil {
                self.phases[id] = .restoring
                try await self.stopAndRestore(id, targetVersion: manifest.version)
            }
            self.phases[id] = .installing
            let cleanOld = self.records[id]
            let installed = Installed(directory: staged, manifest: manifest)
            // Inline permissions are owned by the relevant host control and survive updates.
            let inherited = cleanOld?.grants.intersection(entry.managedPermissions) ?? []
            let installedGrants = grants.subtracting(entry.managedPermissions)
                .union(inherited).intersection(manifest.permissions)
            let startAfterUpdate = wasRunning || (self.requiresUpdate(id) && cleanOld?.enabled == true)
            let next = Record(current: installed, previous: cleanOld?.current, grants: installedGrants, provisional: true,
                              enabled: cleanOld?.enabled, rollbackGrants: cleanOld?.grants)
            do {
                try self.commit(next, id: id)
                try await self.activate(id, start: startAfterUpdate)
                guard var committed = self.records[id] else { throw PluginFailure(.internalError) }
                committed.provisional = false
                committed.rollbackGrants = nil
                try self.commit(committed, id: id)
            } catch {
                let failure = error
                if self.records[id]?.current.directory == staged, self.records[id]?.recoveryOwed == true {
                    try await self.stopAndRestore(id)
                }
                if let cleanOld {
                    try self.commit(cleanOld, id: id)
                    if wasRunning, !self.isRevoked(cleanOld.current.manifest.version, id: id) {
                        try await self.activate(id, start: true)
                    }
                } else if self.records[id]?.current.directory == staged {
                    try self.removeRecord(id)
                }
                throw failure
            }
        }
    }

    func activationRequest(_ id: String) -> ActivationRequest? {
        guard !stopping, phases[id] == nil, !runningIDs.contains(id), let record = records[id],
              !record.recoveryOwed, !record.provisional, !isRevoked(record.current.manifest.version, id: id),
              let entry = try? entry(id), entry.meetsActivationRequirements(record.current.manifest),
              !entry.requiresAllPermissions || record.grants == entry.allowedPermissions else { return nil }
        return ActivationRequest(id: id, directory: record.current.directory, grants: record.grants)
    }

    func confirmActivation(_ request: ActivationRequest) async -> Bool {
        guard activationRequest(request.id) == request else { return false }
        await start(request.id)
        return records[request.id]?.current.directory == request.directory && activeToken(request.id) != nil
    }

    func start(_ id: String) async {
        await perform(id, phase: .starting) {
            guard self.records[id] != nil, !self.runningIDs.contains(id) else { return }
            if self.records[id]?.recoveryOwed == true || self.records[id]?.provisional == true {
                try await self.recover(id)
            }
            try await self.activate(id, start: true)
            if var record = self.records[id] {
                record.enabled = true
                try self.commit(record, id: id)
            }
        }
    }

    func stop(_ id: String) async {
        await perform(id, phase: .stopping) {
            if var record = self.records[id], !self.stopping {
                record.enabled = false
                try self.commit(record, id: id)
            }
            await self.adapters[id]?.interrupt(self.stopping ? .shutdown : .disable)
            try await self.recover(id)
        }
    }

    func rollback(_ id: String) async {
        await perform(id, phase: .restoring) {
            guard let record = self.records[id], let previous = record.previous,
                  !self.isRevoked(previous.manifest.version, id: id) else { throw PluginFailure(.invalidArgument) }
            guard try self.entry(id).meetsActivationRequirements(previous.manifest) else {
                throw PluginFailure(.missingCapability)
            }
            let wasRunning = self.runningIDs.contains(id)
            try await self.stopAndRestore(id, targetVersion: previous.manifest.version)
            let restored = Record(current: previous, previous: record.current,
                                  grants: record.grants.intersection(previous.manifest.permissions), provisional: true,
                                  enabled: record.enabled, rollbackGrants: record.grants)
            try self.commit(restored, id: id)
            do {
                try await self.activate(id, start: wasRunning)
                guard var validated = self.records[id] else { throw PluginFailure(.internalError) }
                validated.provisional = false
                validated.rollbackGrants = nil
                try self.commit(validated, id: id)
            } catch {
                if self.records[id]?.recoveryOwed == true { try await self.stopAndRestore(id) }
                try self.commit(Record(current: record.current, previous: previous, grants: record.grants,
                                       enabled: record.enabled), id: id)
                if wasRunning, !self.isRevoked(record.current.manifest.version, id: id) {
                    try await self.activate(id, start: true)
                }
                throw error
            }
        }
    }

    func uninstall(_ id: String) async {
        await perform(id, phase: .restoring) {
            guard var record = self.records[id] else { return }
            record.enabled = false
            try self.commit(record, id: id)
            await self.adapters[id]?.interrupt(.disable)
            try await self.stopAndRestore(id)
            self.phases[id] = .uninstalling
            try self.removeRecord(id)
            await self.adapters[id]?.removed()
        }
    }

    /// Manual host recovery clears only its own warning. A separate service
    /// recovery must still finish, and removal always needs another user action.
    func hostDidRecover(_ id: String) {
        guard phases[id] == nil, failures[id]?.code == .recoveryRequired,
              let record = records[id], !record.recoveryOwed, !record.provisional,
              adapters[id]?.restorationConfirmed() == true else { return }
        failures[id] = nil
    }

    func changePermission(_ permission: PluginPermission, granted: Bool, id: String) async {
        await perform(id, phase: .restoring) {
            let entry = try self.entry(id)
            guard var record = self.records[id], record.current.manifest.permissions.contains(permission),
                  entry.allowedPermissions.contains(permission) else {
                throw PluginFailure(.invalidArgument)
            }
            if entry.defaultPermissions.contains(permission) {
                guard granted else { throw PluginFailure(.permissionDenied) }
                return
            }
            if granted {
                record.grants.insert(permission)
                try self.commit(record, id: id)
            } else if record.grants.contains(permission) {
                record.grants.remove(permission)
                if entry.requiresAllPermissions {
                    record.enabled = false
                    try self.commit(record, id: id)
                    await self.adapters[id]?.interrupt(.revoke)
                    try await self.stopAndRestore(id)
                    return
                }
                try self.commit(record, id: id)
                if entry.managedPermissions.contains(permission) { return }
                if let process = self.running[id]?.process {
                    var request = PluginRequest(.revokePermission, operationId: UUID())
                    request.permissionId = permission
                    do {
                        let reply = try await self.call(process, request)
                        guard reply.accepted == true else { throw PluginFailure(.recoveryRequired) }
                    } catch {
                        await self.close(id)
                        throw PluginFailure(.recoveryRequired, retryable: true)
                    }
                }
            }
        }
    }

    func shutdown() async {
        stopping = true
        let deadline = Date().addingTimeInterval(8)
        while !phases.isEmpty, Date() < deadline {
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
        await withTaskGroup(of: Void.self) { tasks in
            for id in runningIDs where phases[id] == nil {
                tasks.addTask { [weak self] in await self?.stop(id) }
            }
        }
    }

    func centerPermissions(_ manifest: PluginManifest) -> Set<PluginPermission> {
        (try? entry(manifest.id))?.centerPermissions(manifest) ?? manifest.permissions
    }

    func activeToken(_ id: String) -> UUID? {
        guard !stopping, phases[id] == nil, runningIDs.contains(id), let record = records[id],
              record.enabled == true, !record.provisional, !isRevoked(record.current.manifest.version, id: id),
              let entry = try? entry(id),
              !entry.requiresAllPermissions || record.grants == entry.allowedPermissions else { return nil }
        return running[id]?.token
    }

    func evaluate(_ id: String, inputs: [String: String]) async throws -> String {
        guard let service = running[id], activeToken(id) == service.token else { throw PluginFailure(.permissionDenied) }
        var request = PluginRequest(.evaluate)
        request.inputs = inputs
        let reply = try await call(service.process, request)
        guard activeToken(id) == service.token, let decision = reply.decision else {
            throw PluginFailure(.staleGeneration)
        }
        return decision
    }

    func snapshot(_ id: String) async throws -> PluginSnapshot {
        guard let process = running[id]?.process, phases[id] == nil else { throw PluginFailure(.busy, retryable: true) }
        guard let snapshot = try await call(process, PluginRequest(.getSnapshot)).snapshot else {
            throw PluginFailure(.invalidArgument)
        }
        return snapshot
    }

    func runningToken(_ id: String) -> UUID? { running[id]?.token }

    func isInstalled(_ id: String) -> Bool {
        guard let record = records[id] else { return false }
        return !record.provisional || record.previous != nil
    }

    func requiresUpdate(_ id: String) -> Bool {
        guard let record = records[id], let descriptor = try? entry(id) else { return false }
        return !descriptor.meetsActivationRequirements(record.current.manifest)
    }

    func configure(_ id: String, patch: [String: String], revision: UInt64) async throws -> PluginSnapshot {
        guard let process = running[id]?.process, phases[id] == nil else { throw PluginFailure(.busy, retryable: true) }
        var request = PluginRequest(.applyConfig, operationId: UUID())
        request.configRevision = revision
        request.patch = patch
        guard let snapshot = try await call(process, request).snapshot else { throw PluginFailure(.invalidArgument) }
        return snapshot
    }

    func deliver(_ event: PluginConnectionEvent, id: String) async throws -> PluginSnapshot? {
        guard let process = running[id]?.process, phases[id] == nil else { throw PluginFailure(.busy, retryable: true) }
        let grants = records[id].map { $0.grants.intersection($0.current.manifest.permissions) } ?? []
        guard grants.contains(.connectionEvents),
              event.regionContext == nil || (grants.contains(.egress) && (try? entry(id))?.offeredCapabilities.contains("routes.regions.v2") == true),
              grants.contains(.egress) || (event.payload.observations.isEmpty && event.applicationRoute?.observationIds.isEmpty != false)
        else { throw PluginFailure(.permissionDenied) }
        var request = PluginRequest(.connectionEvent, operationId: UUID())
        request.event = event
        return try await call(process, request).snapshot
    }

    private func perform(_ id: String, phase: Phase, operation: () async throws -> Void) async {
        guard phases[id] == nil, !stopping || phase == .stopping else { return }
        phases[id] = phase
        failures[id] = nil
        defer {
            if lockDescriptor >= 0 { purgeUnusedVersions(id) }
            phases[id] = nil
            progress[id] = nil
            adapters[id]?.synchronize()
            enqueueNetwork(id, reason: .permissionChanged)
        }
        do {
            _ = try entry(id)
            try acquireLock()
            if records[id] == nil,
               FileManager.default.fileExists(atPath: directory(for: id).appendingPathComponent("installed.json").path) {
                throw PluginFailure(.recoveryRequired)
            }
            try await operation()
        } catch {
            failures[id] = error as? PluginFailure ?? PluginFailure(.internalError, retryable: true)
        }
    }

    private func recover(_ id: String) async throws {
        try await stopAndRestore(id)
        guard var record = records[id], record.provisional else { return }
        if let previous = record.previous {
            record.current = previous
            record.previous = nil
            record.provisional = false
            record.grants = (record.rollbackGrants ?? record.grants).intersection(previous.manifest.permissions)
            record.rollbackGrants = nil
            try commit(record, id: id)
        } else {
            try removeRecord(id)
        }
    }

    private func stopAndRestore(_ id: String, targetVersion: PluginVersion? = nil) async throws {
        guard var record = records[id], record.recoveryOwed || running[id] != nil || targetVersion != nil else { return }
        do {
            if targetVersion != nil {
                await adapters[id]?.interrupt(.replace)
                // A cleanly stopped plugin need not be relaunched to replace it.
                if !record.recoveryOwed, running[id] == nil {
                    guard adapters[id]?.restorationConfirmed() != false else { throw PluginFailure(.recoveryRequired) }
                    return
                }
            }
            let process: PluginProcess
            if let live = running[id]?.process {
                process = live
            } else {
                // A journaled service may need to acknowledge stop even when its
                // feature set is no longer eligible for installation or activation.
                process = try await launch(record.current, id: id, purpose: .recovery)
            }
            var request = PluginRequest(targetVersion == nil ? .stop : .prepareUpdate, operationId: UUID())
            request.targetVersion = targetVersion
            let reply = try await call(process, request)
            guard reply.accepted == true, reply.recoveryComplete == true else {
                throw PluginFailure(.recoveryRequired)
            }
            await close(id)
            record.recoveryOwed = false
            try commit(record, id: id)
            if targetVersion != nil, adapters[id]?.restorationConfirmed() == false { throw PluginFailure(.recoveryRequired) }
        } catch {
            await close(id)
            if !record.recoveryOwed, targetVersion != nil { throw error }
            throw PluginFailure(.recoveryRequired, retryable: true)
        }
    }

    private func activate(_ id: String, start: Bool) async throws {
        guard var record = records[id] else { throw PluginFailure(.invalidArgument) }
        do {
            let descriptor = try entry(id)
            guard !start || !descriptor.requiresAllPermissions || record.grants == descriptor.allowedPermissions else {
                throw PluginFailure(.permissionDenied)
            }
            let process = try await launch(record.current, id: id)
            if start {
                // Negotiation is read-only. Journal before the first request that can change state.
                record.recoveryOwed = true
                try commit(record, id: id)
                let reply = try await call(process, PluginRequest(.start, operationId: UUID()))
                guard reply.accepted == true else { throw PluginFailure(.internalError) }
            }
            let health = try await call(process, PluginRequest(.getStatus))
            guard health.running == start else { throw PluginFailure(.internalError) }
            if start { runningIDs.insert(id) } else { await close(id) }
        } catch {
            await close(id)
            throw error
        }
    }

    private func launch(_ installed: Installed, id: String,
                        purpose: PluginReleaseSource.Purpose = .activation) async throws -> PluginProcess {
        if purpose == .recovery {
            guard let record = records[id], record.recoveryOwed, record.current.directory == installed.directory,
                  running[id] == nil, !runningIDs.contains(id), phases[id] != nil else {
                throw PluginFailure(.recoveryRequired)
            }
        }
        guard !isRevoked(installed.manifest.version, id: id) else { throw PluginFailure(.signatureInvalid) }
        let entry = try entry(id)
        let url = versionDirectory(installed.directory, id: id)
        let verified = try await source.verifyFiles(in: url, entry: entry, checkNotary: false, purpose: purpose)
        guard verified == installed.manifest, !isRevoked(verified.version, id: id) else {
            throw PluginFailure(.signatureInvalid)
        }
        let token = UUID()
        let process = try PluginProcess(executable: url.appendingPathComponent(PluginReleaseSource.serviceName),
                                        arguments: arguments(verified)) { [weak self] in
            Task { @MainActor in self?.exited(id, token: token) }
        }
        running[id] = Running(token: token, process: process)
        var request = PluginRequest(.negotiate)
        let handshake = PluginHandshake(hostVersion: source.hostVersion, hostCapabilities: entry.offeredCapabilities)
        request.handshake = handshake
        let reply = try await call(process, request)
        guard let negotiated = reply.negotiated, negotiated.nonce == handshake.nonce,
              negotiated.pluginID == id, negotiated.pluginVersion.rawValue == verified.version.rawValue,
              negotiated.negotiatedMinor == min(verified.apiMinor, handshake.apiMinor),
              Set(negotiated.capabilities) == Set(verified.capabilities) else { throw PluginFailure(.unsupportedAPI) }
        return process
    }

    private func call(_ process: PluginProcess, _ request: PluginRequest) async throws -> PluginReply {
        let reply = try await process.call(request)
        if let failure = reply.failure { throw failure }
        return reply
    }

    private func close(_ id: String) async {
        let service = running.removeValue(forKey: id)
        runningIDs.remove(id)
        await service?.process.close()
    }

    private func exited(_ id: String, token: UUID) {
        guard running[id]?.token == token else { return }
        running[id] = nil
        runningIDs.remove(id)
        adapters[id]?.synchronize()
        if let adapter = adapters[id] {
            Task { @MainActor in
                guard self.running[id] == nil else { return }
                await adapter.interrupt(.unexpected)
            }
        }
        failures[id] = PluginFailure(records[id]?.recoveryOwed == true ? .recoveryRequired : .internalError, retryable: true)
    }

    private func entry(_ id: String) throws -> PluginCatalogEntry {
        guard let found = catalog.first(where: { $0.id == id }),
              PluginCatalogEntry.validID(id)
        else { throw PluginFailure(.invalidArgument) }
        return found
    }

    private func isRevoked(_ version: PluginVersion, id: String) -> Bool {
        cache[id]?.revokedVersions?.contains(version) == true
    }

    private func acquireLock() throws {
        guard lockDescriptor < 0 else { return }
        try PluginReleaseSource.makeDirectory(root)
        let path = root.appendingPathComponent("registry.lock").path
        let descriptor = open(path, O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_RDWR, 0o600)
        guard descriptor >= 0 else { throw PluginFailure(.internalError) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(descriptor)
            throw PluginFailure(.busy, retryable: true)
        }
        lockDescriptor = descriptor
        for item in catalog {
            let record: Record? = load("installed.json", id: item.id)
            records[item.id] = record?.applyingDefaults(for: item)
            cache[item.id] = load("catalog.json", id: item.id)
        }
    }

    private func directory(for id: String) -> URL { root.appendingPathComponent(id, isDirectory: true) }

    private func versionDirectory(_ version: UUID, id: String) -> URL {
        directory(for: id).appendingPathComponent("versions", isDirectory: true)
            .appendingPathComponent(version.uuidString, isDirectory: true)
    }

    private func commit(_ record: Record, id: String) throws {
        let record = record.applyingDefaults(for: try entry(id))
        try save(record, as: "installed.json", id: id)
        records[id] = record
    }

    private func removeRecord(_ id: String) throws {
        // Check after stopping the service, including retries where it is already
        // stopped. Do not discard the installed version while host recovery is pending.
        guard adapters[id]?.restorationConfirmed() != false else {
            throw PluginFailure(.recoveryRequired, retryable: true)
        }
        try FileManager.default.removeItem(at: directory(for: id).appendingPathComponent("installed.json"))
        records[id] = nil
    }

    private func purgeUnusedVersions(_ id: String) {
        let versions = directory(for: id).appendingPathComponent("versions", isDirectory: true)
        let record = records[id]
        // A corrupt record may still be needed for recovery.
        if record == nil, FileManager.default.fileExists(atPath: directory(for: id).appendingPathComponent("installed.json").path) { return }
        let kept = [record?.current.directory, record?.previous?.directory].compactMap { $0 }
        let files = (try? FileManager.default.contentsOfDirectory(at: versions, includingPropertiesForKeys: nil)) ?? []
        for file in files {
            guard let version = UUID(uuidString: file.lastPathComponent), !kept.contains(version) else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    private func load<T: Decodable>(_ name: String, id: String) -> T? {
        let file = directory(for: id).appendingPathComponent(name)
        return (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    private func save<T: Encodable>(_ value: T, as name: String, id: String) throws {
        let file = directory(for: id).appendingPathComponent(name)
        try JSONEncoder().encode(value).write(to: file, options: .atomic)
    }
}

/// Safe, data-only controls shared by all plugin pages. IDs may refer only to the plugin's own settings.
extension PluginSnapshot {
    var panels: [PluginPanelDescriptor]? {
        guard let raw = values[PluginPanelDescriptor.capability], raw.utf8.count <= 32768,
              let list = try? JSONDecoder().decode([PluginPanelDescriptor].self, from: Data(raw.utf8)),
              (1...32).contains(list.count), Set(list.map(\.id)).count == list.count,
              list.allSatisfy({ panel in
                  panel.id.range(of: #"^[a-z][a-z0-9_.-]{0,47}$"#, options: .regularExpression) != nil
                    && (1...64).contains(panel.title.count) && panel.help.count <= 500
                    && !panel.title.contains(where: \.isNewline)
              }) else { return nil }
        return list
    }

    func panel(_ id: String, kind: String) -> PluginPanelDescriptor? {
        panels?.first { $0.id == id && $0.kind == kind }
    }

    var settingControls: [PluginPanelDescriptor]? {
        guard let panels else { return nil }
        let controls = panels.filter { ["toggle", "choice", "text", "status"].contains($0.kind) }
        guard !controls.isEmpty, controls.allSatisfy({ control in
            guard let value = values["settings." + control.id], value.utf8.count <= 1024 else { return false }
            switch control.kind {
            case "toggle": return value == "true" || value == "false"
            case "choice":
                guard let options = control.options else { return false }
                return (1...32).contains(options.count) && Set(options).count == options.count
                    && options.contains(value) && options.allSatisfy { (1...64).contains($0.count) }
            default: return true
            }
        }) else { return nil }
        return controls
    }

    func settingsPatch(_ changes: [String: String]) throws -> [String: String] {
        guard let controls = settingControls, !changes.isEmpty else { throw PluginFailure(.invalidArgument) }
        var patch = [String: String]()
        for (id, value) in changes {
            guard let control = controls.first(where: { $0.id == id }), value.utf8.count <= 1024 else {
                throw PluginFailure(.invalidArgument)
            }
            switch control.kind {
            case "toggle" where ["true","false"].contains(value), "text": break
            case "choice" where control.options?.contains(value) == true: break
            default: throw PluginFailure(.invalidArgument)
            }
            patch["settings." + id] = value
        }
        return patch
    }
}

extension PluginManager {
    func settingsToken(_ id: String) -> UUID? {
        guard let token = activeToken(id), let record = records[id], record.grants.contains(.registerUI),
              record.current.manifest.uiRoutes.contains("plugin.settings"),
              record.current.manifest.capabilities.contains(PluginPanelDescriptor.capability) else { return nil }
        return token
    }

    func saveSettings(_ id: String, token: UUID, changes: [String: String], snapshot: PluginSnapshot) async throws -> PluginSnapshot {
        guard settingsToken(id) == token else { throw PluginFailure(.permissionDenied) }
        let result = try await configure(id, patch: snapshot.settingsPatch(changes), revision: snapshot.revision)
        guard settingsToken(id) == token else { throw PluginFailure(.staleGeneration) }
        return result
    }
}


extension PluginManager {
    /// Read-only connection updates for opt-in services without a custom adapter.
    /// No local app paths, credentials, route samples, or node configuration cross this boundary.
    struct Network: Equatable {
        let marker: String
        let state: String
        let scope: PluginRouteScope
        let node: UUID?
        let observations: [PluginEgress]
    }

    func publishNetwork(_ next: Network) {
        guard !stopping, network != next else { return }
        let replaced = network?.marker != next.marker || network?.node != next.node
        let reason: PluginConnectionEventType
        switch next.state {
        case "connected" where network?.state != "connected": reason = .connectionEstablished
        case "connected" where replaced: reason = .nodeSwitchCommitted
        case "connecting": reason = .connectionStarting
        case "disconnected": reason = .connectionDisconnected
        case "error": reason = .connectionLost
        default: reason = .networkChanged
        }
        if replaced || (network?.state == "connected" && next.state != "connected") {
            networkID = UUID()
            networkGeneration += 1
        }
        network = next
        for id in runningIDs { enqueueNetwork(id, reason: reason) }
    }

    private func enqueueNetwork(_ id: String, reason: PluginConnectionEventType) {
        guard network != nil, adapters[id] == nil, activeToken(id) != nil,
              let record = records[id], record.grants.contains(.connectionEvents),
              record.current.manifest.capabilities.contains("connection.events.v1") else {
            queuedUpdates[id] = nil
            return
        }
        queuedUpdates[id] = reason
        guard sendingUpdates.insert(id).inserted else { return }
        Task { [weak self] in
            guard let self else { return }
            defer { self.sendingUpdates.remove(id) }
            while let reason = self.queuedUpdates.removeValue(forKey: id),
                  let network = self.network, let token = self.activeToken(id),
                  let record = self.records[id], record.grants.contains(.connectionEvents) {
                let online = network.state == "connected"
                let exits = online && record.grants.contains(.egress) ? network.observations : []
                self.eventSequence += 1
                let snapshot = PluginConnectionSnapshot(sessionId: self.networkID, generation: self.networkGeneration,
                    sequence: self.eventSequence, connectionState: network.state, routeScope: online ? network.scope : .unknown,
                    opaqueNodeId: online ? network.node : nil, routePolicyRevision: self.networkGeneration, observedAt: .now,
                    supportedFamilies: Array(Set(exits.map(\.family))).sorted(), observations: exits)
                do {
                    _ = try await self.deliver(.init(type: reason, payload: snapshot), id: id)
                } catch {
                    if self.activeToken(id) == token {
                        self.failures[id] = error as? PluginFailure ?? PluginFailure(.internalError, retryable: true)
                    }
                }
            }
        }
    }
}
