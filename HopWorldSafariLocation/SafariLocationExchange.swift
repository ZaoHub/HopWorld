import Foundation

struct SafariLocationExchange {
    static let bundleID = "com.apple.Safari"
    static let extensionSuffix = ".SafariLocation"
    static let leaseDuration: TimeInterval = 12
    static let directMessage = "hopworld.safari.location.v1"

    static func hasConfiguredGroup(bundle: Bundle = .main) -> Bool {
        (bundle.object(forInfoDictionaryKey: "HopWorldSafariLocationGroup") as? String)?.isEmpty == false
    }

    struct Fix: Codable, Equatable {
        let revision: UUID
        let latitude: Double
        let longitude: Double
        let accuracy: Double
        let validUntil: Date
        var timeZoneID: String?
        var languageTag: String?

        var isValid: Bool {
            (-90...90).contains(latitude) && (-180...180).contains(longitude)
                && accuracy.isFinite && accuracy >= 0 && validUntil > .now
        }

        var message: [String: Any] {
            var result: [String: Any] = ["state": "ready", "revision": revision.uuidString,
                                         "latitude": latitude, "longitude": longitude, "accuracy": accuracy,
                                         "validUntil": validUntil.timeIntervalSince1970 * 1000]
            if let languageTag, let timeZoneID {
                result["languageTag"] = languageTag
                result["timeZoneID"] = timeZoneID
            }
            return result
        }
    }

    let directory: URL

    init?(bundle: Bundle = .main) {
        guard let group = bundle.object(forInfoDictionaryKey: "HopWorldSafariLocationGroup") as? String,
              !group.isEmpty, let directory = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else { return nil }
        self.directory = directory
    }

    private var leaseURL: URL { directory.appendingPathComponent("safari-location.json") }
    private var acknowledgementURL: URL { directory.appendingPathComponent("safari-location-ack.json") }

    struct Lease: Codable {
        let fix: Fix?
    }

    /// Only an uninterrupted renewal of the same fix may keep a page receipt.
    struct LeaseRevision {
        private(set) var id = UUID()
        private var deadline: Date?

        mutating func renew(until next: Date, now: Date) {
            if let deadline, deadline <= now { id = UUID() }
            deadline = next
        }
    }

    func publish(_ fix: Fix?) throws {
        try JSONEncoder().encode(Lease(fix: fix)).write(to: leaseURL, options: .atomic)
    }

    func clear() {
        try? FileManager.default.removeItem(at: leaseURL)
        try? FileManager.default.removeItem(at: acknowledgementURL)
    }

    func lease() throws -> Lease? {
        do {
            return try JSONDecoder().decode(Lease.self, from: Data(contentsOf: leaseURL))
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    private struct Receipt: Codable {
        let revision: UUID
        let date: Date
    }

    func acknowledge(_ revision: UUID) {
        try? JSONEncoder().encode(Receipt(revision: revision, date: .now))
            .write(to: acknowledgementURL, options: .atomic)
    }

    func hasAcknowledged(_ revision: UUID, now: Date = .now) -> Bool {
        guard let data = try? Data(contentsOf: acknowledgementURL),
              let receipt = try? JSONDecoder().decode(Receipt.self, from: data) else { return false }
        return receipt.revision == revision && (0..<60).contains(now.timeIntervalSince(receipt.date))
    }
}
