import Combine
import CoreLocation
import Foundation

/// Match the plugin's comparison to the *same* live observations. A fresh
/// replacement exit has not been checked by the previous reply.
struct LocationRouteCheck {
    let conflictIDs: Set<UUID>
    let conflicting: Int
    let verified: Int

    init(samples: [PluginRegionContext.Sample], submitted: Set<UUID>, differences: Set<UUID>, now: Date) {
        let fresh = samples.filter { (-30..<900).contains(now.timeIntervalSince($0.observedAt)) }
        let conflicts = submitted.intersection(differences).intersection(fresh.map(\.id))
        conflictIDs = conflicts
        let affected = Set(fresh.filter { conflicts.contains($0.id) }.map(\.applicationRef))
        conflicting = affected.count
        let complete = Dictionary(grouping: fresh, by: \.applicationRef).filter { _, group in
            group.allSatisfy { sample in
                guard submitted.contains(sample.id), let lat = sample.latitude, let lon = sample.longitude else { return false }
                return (-90...90).contains(lat) && (-180...180).contains(lon)
            }
        }
        verified = affected.union(complete.keys).count
    }

    func summary(total: Int) -> String {
        let missing = total - verified
        if conflicting > 0 {
            return "\(conflicting) 个应用地区不一致" + (missing > 0 ? " · \(missing) 个未验证" : "")
        }
        if missing > 0 { return "\(missing) / \(total) 个应用未验证" }
        return "\(total) 个应用未发现地区差异"
    }
}

/// A check belongs to one applied source. Renewals can extend its lease without
/// changing its identity. Two nodes in the same city must still be distinguished.
struct LocationCheckTarget: Equatable {
    let latitude: Double
    let longitude: Double
    let nodeID: UUID?
    let fixed: Bool
    let radius: Double

    init?(_ target: MacLocationTarget?, applied: MacLocationFix?, now: Date) {
        guard let target, let applied, target.fix.valid(at: now), applied.valid(at: now),
              target.fix.canRenew(applied) else { return nil }
        latitude = applied.latitude
        longitude = applied.longitude
        nodeID = applied.refreshNodeId
        fixed = target.isFixed
        radius = applied.accuracy
    }
}

struct LocationMeasurement: Equatable {
    enum Verdict: String { case match, different, uncertain, unavailable }
    var verdict: Verdict = .unavailable

    let target: LocationCheckTarget
    let date: Date
    let latitude: Double
    let longitude: Double
    let accuracy: Double
    let distance: Double

    init?(target: LocationCheckTarget, sample: CLLocation, requested: Date, now: Date) {
        guard sample.timestamp >= requested, (-1...15).contains(now.timeIntervalSince(sample.timestamp)),
              CLLocationCoordinate2DIsValid(sample.coordinate),
              sample.horizontalAccuracy.isFinite, sample.horizontalAccuracy > 0 else { return nil }
        let distance = sample.distance(from: CLLocation(latitude: target.latitude, longitude: target.longitude))
        guard distance.isFinite, distance >= 0 else { return nil }
        self.target = target
        self.date = sample.timestamp
        self.latitude = sample.coordinate.latitude
        self.longitude = sample.coordinate.longitude
        self.accuracy = sample.horizontalAccuracy
        self.distance = distance
    }

    /// The plugin gets only relative distance and reported accuracy, never the user's coordinates.
    func inputs(session: UUID) -> [String: String] {
        ["kind": "location.check.v2", "session": session.uuidString,
         "accuracy": String(accuracy), "distance": String(distance)]
    }

    func isCurrent(for target: LocationCheckTarget?, now: Date) -> Bool {
        self.target == target && (-1..<60).contains(now.timeIntervalSince(date))
    }
}

/// Created by the plugin sheet. No location manager exists until the explicit
/// button press. Raw samples stay in this sheet and are cleared when it closes.
@MainActor
final class LocationConsistencyCheck: NSObject, ObservableObject, @preconcurrency CLLocationManagerDelegate {
    enum State: Equatable {
        case idle, requestingPermission, reading, denied, timeout, stale, expired, unavailable
        case measured(LocationMeasurement)

        var busy: Bool { self == .requestingPermission || self == .reading }

        func refreshed(for target: LocationCheckTarget?, now: Date) -> Self {
            guard case .measured(let result) = self else { return self }
            guard result.target == target else { return .idle }
            return result.isCurrent(for: target, now: now) ? self : .expired
        }
    }

    @Published private(set) var state = State.idle
    private var manager: CLLocationManager?
    private var timeout: Task<Void, Never>?
    private var target: LocationCheckTarget?
    private var requested = Date.distantPast

    private var assessment: Task<Void, Never>?
    private var evaluate: (@MainActor (LocationMeasurement) async -> LocationMeasurement.Verdict)?

    func start(_ target: LocationCheckTarget,
               evaluate: @escaping @MainActor (LocationMeasurement) async -> LocationMeasurement.Verdict) {
        cancel()
        self.evaluate = evaluate
        self.target = target
        let manager = CLLocationManager()
        self.manager = manager
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.delegate = self
        if manager.authorizationStatus == .notDetermined {
            state = .requestingPermission
            armTimeout(seconds: 60)
            manager.requestWhenInUseAuthorization()
        } else {
            locationManagerDidChangeAuthorization(manager)
        }
    }

    func cancel() { finish(.idle) }

    func refresh(for target: LocationCheckTarget?, now: Date) {
        let next = state.refreshed(for: target, now: now)
        if next != state { state = next }
    }

    private func finish(_ state: State) {
        timeout?.cancel()
        timeout = nil
        assessment?.cancel()
        assessment = nil
        evaluate = nil
        manager?.delegate = nil
        manager?.stopUpdatingLocation()
        manager = nil
        target = nil
        self.state = state
    }

    private func armTimeout(seconds: Int) {
        timeout?.cancel()
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.finish(.timeout)
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard self.manager === manager else { return }
        switch manager.authorizationStatus {
        case .notDetermined: return
        case .denied, .restricted: finish(.denied)
        case .authorizedAlways:
            guard state != .reading else { return }
            requested = .now
            state = .reading
            armTimeout(seconds: 15)
            manager.requestLocation()
        @unknown default: finish(.unavailable)
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard self.manager === manager, state == .reading, let target else { return }
        let now = Date()
        for sample in locations.reversed() {
            if var result = LocationMeasurement(target: target, sample: sample, requested: requested, now: now) {
                guard let evaluate, assessment == nil else { return }
                manager.delegate = nil
                manager.stopUpdatingLocation()
                assessment = Task { [weak self] in
                    result.verdict = await evaluate(result)
                    guard !Task.isCancelled, let self, self.target == target else { return }
                    self.finish(.measured(result))
                }
                return
            }
        }
        finish(.stale)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        guard self.manager === manager else { return }
        finish((error as? CLError)?.code == .denied ? .denied : .unavailable)
    }
}
