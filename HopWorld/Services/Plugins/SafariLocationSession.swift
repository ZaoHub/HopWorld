import AppKit
import Combine
import Foundation
import SafariServices

@MainActor
final class SafariLocationSession: ObservableObject {
    enum Phase: Equatable { case inactive, requiresSigning, requiresExtension, waiting, ready, sent, active, failed }

    @Published private(set) var phase: Phase = .inactive
    private lazy var exchange = SafariLocationExchange()
    private var selected = false
    private var position: PluginSafariPlan.Fix?
    private var environment: LocationEnvironment?
    private var revision = SafariLocationExchange.LeaseRevision()
    private var refresh: Task<Void, Never>?
    private var directEnabled = false
    private var usesSystemLocation = false
    private var latestDispatch: UUID?
    private var registrationChecked: ContinuousClock.Instant?

    /// Transport phase alone cannot establish whether a page received a still-current fix.
    func hasRecentReceipt(at now: Date) -> Bool {
        guard phase == .active, selected, !usesSystemLocation,
              let position, position.expiresAt > now,
              let exchange, let lease = try? exchange.lease(), let fix = lease.fix,
              fix.revision == revision.id, fix.isValid, fix.validUntil > now else { return false }
        return exchange.hasAcknowledged(revision.id, now: now)
    }

    func update(selected: Bool, fix: PluginSafariPlan.Fix?, environment: LocationEnvironment? = nil) {
        // A direct-message extension loses its in-memory state every time it
        // suspends. Continue announcing native mode while the host is running.
        guard selected else { useSystemLocation(); return }
        if usesSystemLocation { stop() }
        let changed = position?.latitude != fix?.latitude || position?.longitude != fix?.longitude
            || position?.accuracy != fix?.accuracy || !self.selected || self.environment != environment
        if changed {
            revision = .init()
            phase = .waiting
        }
        self.selected = selected
        position = fix
        self.environment = environment
        if let exchange {
            writeLease(to: exchange)
        } else if SafariLocationExchange.hasConfiguredGroup() {
            phase = .requiresSigning
            return
        } else if directEnabled && changed {
            dispatchLease()
        }
        guard refresh == nil else { return }
        refresh = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.selected else { return }
                await self.updateExtensionState()
                do { try await Task.sleep(for: .seconds(3)) }
                catch { return }
                guard self.selected else { return }
                if let exchange = self.exchange { self.writeLease(to: exchange) }
            }
        }
    }

    func withdrawFix() {
        guard !usesSystemLocation else { return }
        update(selected: selected, fix: nil)
    }

    /// A missing shared lease tells the extension to call Safari's native API.
    /// The nonpersistent direct port needs that same signal again each time it wakes.
    func useSystemLocation() {
        guard !usesSystemLocation else { return }
        stop()
        usesSystemLocation = true
        guard !SafariLocationExchange.hasConfiguredGroup() else { return }
        refresh = Task { [weak self] in
            while !Task.isCancelled, self?.usesSystemLocation == true {
                self?.dispatchLease(inactive: true)
                do { try await Task.sleep(for: .seconds(3)) }
                catch { return }
            }
        }
    }

    func stop() {
        usesSystemLocation = false
        if directEnabled { dispatchLease(inactive: true) }
        directEnabled = false
        latestDispatch = nil
        selected = false
        position = nil
        environment = nil
        refresh?.cancel()
        refresh = nil
        exchange?.clear()
        phase = .inactive
    }

    func openExtensionSettings() {
        guard let extensionID = Bundle.main.bundleIdentifier.map({ $0 + SafariLocationExchange.extensionSuffix }) else { return }
        SFSafariApplication.showPreferencesForExtension(withIdentifier: extensionID) { error in
            guard error != nil else { return }
            Task { @MainActor in self.phase = .requiresExtension }
        }
    }

    private func nextFix() -> SafariLocationExchange.Fix? {
        guard let position, position.allowedToForward else { return nil }
        let now = Date()
        let deadline = min(position.expiresAt, now.addingTimeInterval(SafariLocationExchange.leaseDuration))
        let oldID = revision.id
        revision.renew(until: deadline, now: now)
        if oldID != revision.id { phase = .waiting }
        return .init(revision: revision.id, latitude: position.latitude, longitude: position.longitude,
                     accuracy: position.accuracy, validUntil: deadline,
                     timeZoneID: environment?.timeZoneID, languageTag: environment?.languageTag)
    }

    private func writeLease(to exchange: SafariLocationExchange) {
        let fix = nextFix()
        do {
            try exchange.publish(fix)
            if phase == .failed || (fix == nil && phase != .requiresExtension) { phase = .waiting }
        } catch {
            revision = .init()
            phase = .failed
        }
    }

    /// With no App Group the one-way port can confirm dispatch, never a website's receipt.
    private func dispatchLease(inactive: Bool = false) {
        guard let extensionID = Bundle.main.bundleIdentifier.map({ $0 + SafariLocationExchange.extensionSuffix }),
              !NSRunningApplication.runningApplications(withBundleIdentifier: SafariLocationExchange.bundleID).isEmpty else {
            latestDispatch = nil
            if selected { phase = .waiting }
            return
        }
        let fix = inactive ? nil : nextFix()
        var payload = fix?.message ?? ["state": inactive ? "inactive" : "pending"]
        payload["sentAt"] = Date().timeIntervalSince1970 * 1000
        let id = UUID()
        latestDispatch = id
        let key = SafariLocationExchange.directMessage
        SFSafariApplication.dispatchMessage(withName: key, toExtensionWithIdentifier: extensionID,
                                            userInfo: [key: payload]) { [weak self] error in
            Task { @MainActor in
                guard let self, self.selected, self.directEnabled, self.latestDispatch == id else { return }
                if error != nil { self.phase = .failed; return }
                self.phase = fix?.isValid == true ? .sent : .waiting
            }
        }
    }

    private func isEnabled(_ extensionID: String) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            SFSafariExtensionManager.getStateOfSafariExtension(withIdentifier: extensionID) { state, _ in
                continuation.resume(returning: state?.isEnabled == true)
            }
        }
    }

    private func updateExtensionState() async {
        guard let extensionID = Bundle.main.bundleIdentifier.map({ $0 + SafariLocationExchange.extensionSuffix }) else { return }
        var enabled = await isEnabled(extensionID)
        guard selected, !Task.isCancelled else { return }
        if !enabled, registrationChecked.map({ $0.duration(to: .now) > .seconds(30) }) ?? true,
           let own = Bundle.main.builtInPlugInsURL?.appendingPathComponent("HopWorldSafariLocation.appex") {
            registrationChecked = .now
            if await SafariExtensionRegistration.reclaim(extensionID, own: own) { enabled = await isEnabled(extensionID) }
        }
        guard selected, !Task.isCancelled else { return }
        if exchange == nil {
            directEnabled = enabled
            if enabled { dispatchLease() }
            else { phase = .requiresExtension }
            return
        }
        guard let exchange, phase != .failed else { return }
        guard enabled else { phase = .requiresExtension; return }
        guard let fix = try? exchange.lease()?.fix, fix.isValid, fix.revision == revision.id else { phase = .waiting; return }
        phase = exchange.hasAcknowledged(revision.id) ? .active : .ready
    }
}
