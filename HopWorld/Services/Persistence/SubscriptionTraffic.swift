import Foundation

#if os(macOS)
import AppKit
import CryptoKit

struct ApplicationTrafficIdentity {
    let user: String
    let pathRegex: String
    let pathRegexes: [String]
    let name: String
    let bundleIdentifier: String?

    init(application: ProxyApplication, outsidePatterns: [String] = []) {
        user = Self.user(forPath: application.path)
        pathRegex = application.pathRegex
        var patterns = application.pathRegexes
        for pattern in outsidePatterns where !patterns.contains(pattern) {
            patterns.append(pattern)
        }
        pathRegexes = patterns
        name = application.name
        bundleIdentifier = application.isBundle ? Bundle(path: application.path)?.bundleIdentifier : nil
    }

    private init(user: String, pathRegex: String, pathRegexes: [String], name: String, bundleIdentifier: String?) {
        self.user = user
        self.pathRegex = pathRegex
        self.pathRegexes = pathRegexes
        self.name = name
        self.bundleIdentifier = bundleIdentifier
    }

    static let systemWebName = "系统应用"
    static let systemWebUser = user(forPath: "hopworld:system-web")

    static func user(forPath path: String) -> String {
        let hash = SHA256.hash(data: Data(path.utf8))
        return "hopworld-traffic-" + hash.map { String(format: "%02x", $0) }.joined()
    }

    static func systemApplications(patterns: [String]) -> Self {
        let regexes = patterns.isEmpty ? [ProxyApplication.webKitNetworkingPattern] : patterns
        return Self(user: systemWebUser, pathRegex: regexes[0], pathRegexes: regexes, name: systemWebName, bundleIdentifier: nil)
    }

    @MainActor
    static func forCaptureMode(_ mode: ConnectionCaptureMode, configured: [ProxyApplication]) -> [Self] {
        let running: [ProxyApplication] = mode == .globalTun
            ? NSWorkspace.shared.runningApplications.compactMap { app in
                guard let bundleURL = app.bundleURL else { return nil }
                let components = bundleURL.pathComponents
                guard let outerBundle = components.firstIndex(where: { $0.lowercased().hasSuffix(".app") }) else {
                    return nil
                }
                let path = NSString.path(withComponents: Array(components[...outerBundle]))
                return try? ProxyApplication(url: URL(fileURLWithPath: path))
            }
            : []
        return identities(configured: configured, running: running,
                          processes: OutsideBundleTraffic.runningProcesses())
    }

    static func identities(configured: [ProxyApplication], running: [ProxyApplication],
                           processes: [OutsideBundleTraffic.Process]) -> [Self] {
        var paths = Set<String>()
        let apps = (configured + running)
            .filter { paths.insert($0.path).inserted }
            .sorted { $0.path.count > $1.path.count }
        let outside = OutsideBundleTraffic.patterns(applications: apps, processes: processes)
        let safari = apps.first { $0.isBundle && Bundle(path: $0.path)?.bundleIdentifier == "com.apple.Safari" }
        let safariPath = safari?.path
        var result = apps.filter { app in
            guard let safariPath else { return true }
            return app.path != safariPath
        }.map { Self(application: $0, outsidePatterns: outside[$0.path] ?? []) }
        let webKit = ProxyApplication.webKitNetworkingPattern
        let webKitRunning = processes.contains { $0.executable.range(of: webKit, options: .regularExpression) != nil }
        let webKitTaken = result.contains { $0.pathRegexes.contains(webKit) }
        var systemPatterns: [String] = []
        if let safari {
            systemPatterns.append(safari.pathRegex)
            systemPatterns.append(contentsOf: (outside[safari.path] ?? []).filter { $0 != webKit && !systemPatterns.contains($0) })
        }
        if safari != nil || (webKitRunning && !webKitTaken) {
            if !webKitTaken, !systemPatterns.contains(webKit) { systemPatterns.append(webKit) }
            result.append(.systemApplications(patterns: systemPatterns))
        }
        return result
    }
}

#endif

struct SubscriptionTraffic: Codable, Sendable {
    static let unattributedApplicationID = "unattributed"

    struct ResetSchedule: Codable, Equatable, Sendable {
        var day = 1
        var hour = 0
        var minute = 0

        func cycle(containing now: Date) -> (start: Date, next: Date) {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .current
            let month = calendar.dateInterval(of: .month, for: now)?.start ?? now

            func boundary(_ month: Date) -> Date {
                let lastDay = calendar.range(of: .day, in: .month, for: month)?.count ?? 31
                let date = calendar.date(byAdding: .day, value: min(lastDay, max(1, day)) - 1, to: month) ?? month
                return calendar.date(bySettingHour: min(23, max(0, hour)), minute: min(59, max(0, minute)),
                                     second: 0, of: date, matchingPolicy: .nextTime) ?? date
            }

            let current = boundary(month)
            if now < current {
                let previousMonth = calendar.date(byAdding: .month, value: -1, to: month) ?? month
                return (boundary(previousMonth), current)
            }
            let nextMonth = calendar.date(byAdding: .month, value: 1, to: month) ?? month
            return (current, boundary(nextMonth))
        }
    }

    struct Quota: Codable, Equatable, Sendable {
        let bytes: Int64
        let warningPercent: Int?
        var reset: ResetSchedule? = nil
        var warnedMonth: Int? = nil

        var schedule: ResetSchedule { reset ?? ResetSchedule() }
    }

    struct QuotaWarning {
        let subscriptionID: UUID
        let used: Int64
        let limit: Int64
        let percent: Int
    }

    static let standardMultiplier = 100

    struct QuotaAdjustment: Codable, Sendable {
        var total = TrafficBytes()
        var hours: [Int: TrafficBytes] = [:]
        var minutes: [Int: TrafficBytes] = [:]
    }

    private var nodeMultipliers: [UUID: [UUID: Int]]?

    func multiplier(for nodeID: UUID, subscriptionID: UUID) -> Int {
        nodeMultipliers?[subscriptionID]?[nodeID] ?? Self.standardMultiplier
    }

    mutating func setMultipliers(_ updates: [UUID: Int], for id: UUID) {
        guard !updates.isEmpty else { return }
        if nodeMultipliers == nil { nodeMultipliers = [:] }
        for (node, multiplier) in updates where (0...10_000).contains(multiplier) {
            nodeMultipliers?[id, default: [:]][node] = multiplier == Self.standardMultiplier ? nil : multiplier
        }
    }

    private var quotas: [UUID: Quota]?

    func quota(for id: UUID) -> Quota? { quotas?[id] }

    mutating func setQuota(_ quota: Quota?, for id: UUID) {
        if quotas == nil { quotas = [:] }
        quotas?[id] = quota
    }

    func quotaUsage(for id: UUID, schedule: ResetSchedule, now: Date)
        -> (bytes: TrafficBytes, incompleteBoundary: Bool, nextReset: Date) {
        let cycle = schedule.cycle(containing: now)
        let firstDay = Self.day(cycle.start)
        let lastDay = Self.day(now)
        let time = Calendar.current.dateComponents([.hour, .minute], from: cycle.start)
        let hour = time.hour ?? 0
        let minute = time.minute ?? 0
        var total = TrafficBytes()
        var adjustment = TrafficBytes()
        var incomplete = false

        for (day, entry) in groups[id, default: [:]] where (firstDay...lastDay).contains(day) {
            guard day == firstDay, hour != 0 || minute != 0 else {
                total.add(entry.bytes)
                if let delta = entry.quotaAdjustment { adjustment.add(delta.total) }
                continue
            }
            let hours = entry.hourlyBytes ?? [:]
            var knownHours = TrafficBytes()
            for (index, bytes) in hours {
                knownHours.add(bytes)
                if index > hour || index == hour && minute == 0 {
                    total.add(bytes)
                    if let delta = entry.quotaAdjustment?.hours[index] { adjustment.add(delta) }
                }
            }
            incomplete = knownHours != entry.bytes
            if minute != 0 {
                var knownMinutes = TrafficBytes()
                for (index, bytes) in entry.quotaMinutes ?? [:] where index / 60 == hour {
                    knownMinutes.add(bytes)
                    if index % 60 >= minute {
                        total.add(bytes)
                        if let delta = entry.quotaAdjustment?.minutes[index] { adjustment.add(delta) }
                    }
                }
                if knownMinutes != hours[hour, default: TrafficBytes()] { incomplete = true }
            }
        }
        // Keep hundredths until the whole billing period has been summed.
        let upload = total.upload * 100 + adjustment.upload
        let download = total.download * 100 + adjustment.download
        var billed = TrafficBytes(upload: upload / 100, download: download / 100)
        if upload % 100 + download % 100 >= 100 {
            if upload % 100 >= download % 100 { billed.upload += 1 } else { billed.download += 1 }
        }
        return (billed, incomplete, cycle.next)
    }

    mutating func takeWarning(for id: UUID, now: Date) -> QuotaWarning? {
        guard let quota = quota(for: id), quota.bytes > 0,
              let percent = quota.warningPercent, (1...100).contains(percent) else { return nil }
        let month = Self.day(quota.schedule.cycle(containing: now).start) / 100
        guard quota.warnedMonth != month else { return nil }
        let used = quotaUsage(for: id, schedule: quota.schedule, now: now).bytes.total
        let threshold = quota.bytes / 100 * Int64(percent) + (quota.bytes % 100 * Int64(percent) + 99) / 100
        guard used >= threshold else { return nil }
        quotas?[id]?.warnedMonth = month
        return QuotaWarning(subscriptionID: id, used: used, limit: quota.bytes, percent: percent)
    }

    struct Application: Codable, Identifiable, Sendable {
        let id: String
        var name: String
        var bytes: TrafficBytes
        var bundleIdentifier: String? = nil
    }

    struct ApplicationUsageBucket: Codable, Sendable {
        var total = TrafficBytes()
        var applications: [String: TrafficBytes] = [:]

        var includingUnattributed: [String: TrafficBytes] {
            var attributed = TrafficBytes()
            for bytes in applications.values { attributed.add(bytes) }
            var values = applications
            values[SubscriptionTraffic.unattributedApplicationID] = total.delta(since: attributed)
            return values
        }

        mutating func merge(_ bucket: Self) {
            total.add(bucket.total)
            for (id, bytes) in bucket.applications {
                applications[id, default: TrafficBytes()].add(bytes)
            }
        }

        mutating func add(_ usage: Usage) {
            total.add(usage.bytes)
            for app in usage.applications.values {
                applications[app.id, default: TrafficBytes()].add(app.bytes)
            }
        }
    }

    struct Usage: Codable, Sendable {
        var bytes = TrafficBytes()
        var applications: [String: Application] = [:]
        var hourlyBytes: [Int: TrafficBytes]?
        var hourlyApplications: [Int: ApplicationUsageBucket]?
        var quotaMinutes: [Int: TrafficBytes]?
        var quotaAdjustment: QuotaAdjustment?

        var unattributed: TrafficBytes {
            var attributed = TrafficBytes()
            for application in applications.values { attributed.add(application.bytes) }
            return bytes.delta(since: attributed)
        }

        mutating func add(_ other: Usage) {
            bytes.add(other.bytes)
            for application in other.applications.values {
                if var previous = applications[application.id] {
                    previous.bytes.add(application.bytes)
                    previous.bundleIdentifier = previous.bundleIdentifier ?? application.bundleIdentifier
                    applications[application.id] = previous
                } else {
                    applications[application.id] = application
                }
            }
        }
    }

    enum WaveformInterval: Int {
        case second = 1, fiveSeconds = 5, tenSeconds = 10, thirtySeconds = 30
        case minute = 60, fiveMinutes = 300, fifteenMinutes = 900, hour = 3600, day = 86400
    }

    struct Waveform<Bucket> {
        let interval: WaveformInterval
        let buckets: [Bucket]
    }

    typealias ApplicationWaveform = Waveform<[String: TrafficBytes]>

    private struct IntradayApplicationUsage: Codable, Sendable {
        private static let resolutions = [1, 5, 10, 30, 60, 300, 900, 3600]
        private static let targetBuckets = 60

        let day: Int
        var buckets: [Int: ApplicationUsageBucket] = [:]
        // Files from the five-minute-only version have no resolution field.
        var secondsPerBucket: Int?
        var firstSecond: Int?

        mutating func compact(through second: Int) -> Int {
            let previous = secondsPerBucket ?? 300
            let beginning = firstSecond ?? buckets.keys.min().map { $0 * previous } ?? second
            let span = max(1, second - beginning + 1)
            let resolution = Self.resolutions.first {
                $0 >= previous && span <= Self.targetBuckets * $0
            } ?? 3600
            if resolution > previous {
                var combined: [Int: ApplicationUsageBucket] = [:]
                for (slot, usage) in buckets {
                    combined[slot * previous / resolution, default: ApplicationUsageBucket()].merge(usage)
                }
                buckets = combined
            }
            secondsPerBucket = resolution
            firstSecond = beginning
            return resolution
        }

        mutating func add(_ usage: Usage, at second: Int) {
            if let start = firstSecond { firstSecond = min(start, second) }
            let resolution = compact(through: second)
            buckets[second / resolution, default: ApplicationUsageBucket()].add(usage)
        }
    }

    private static func secondOfDay(_ date: Date) -> Int {
        let parts = Calendar.current.dateComponents([.hour, .minute, .second], from: date)
        return (parts.hour ?? 0) * 3600 + (parts.minute ?? 0) * 60 + (parts.second ?? 0)
    }

    private var intradayApplications: [UUID: IntradayApplicationUsage]?

    // Keep day labels stable when the system time zone changes after recording.
    private var groups: [UUID: [Int: Usage]] = [:]

    static func day(_ date: Date, timeZone: TimeZone = .current) -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        return (components.year ?? 0) * 10_000 + (components.month ?? 0) * 100 + (components.day ?? 0)
    }

    mutating func record(_ usage: Usage, subscriptionID: UUID, at date: Date, nodeID: UUID? = nil) {
        let day = Self.day(date)
        let hour = Calendar.current.component(.hour, from: date)
        var entry = groups[subscriptionID, default: [:]][day, default: Usage()]
        entry.add(usage)
        if !usage.bytes.isEmpty {
            let multiplier = nodeID.map { self.multiplier(for: $0, subscriptionID: subscriptionID) } ?? Self.standardMultiplier
            let difference = Int64(multiplier - Self.standardMultiplier)
            let adjustment = TrafficBytes(upload: usage.bytes.upload * difference, download: usage.bytes.download * difference)
            if difference != 0 {
                if entry.quotaAdjustment == nil { entry.quotaAdjustment = QuotaAdjustment() }
                entry.quotaAdjustment?.total.add(adjustment)
                entry.quotaAdjustment?.hours[hour, default: TrafficBytes()].add(adjustment)
            }
            var hours = entry.hourlyBytes ?? [:]
            hours[hour, default: TrafficBytes()].add(usage.bytes)
            entry.hourlyBytes = hours
            if let schedule = quota(for: subscriptionID)?.schedule,
               schedule.minute != 0 || entry.quotaMinutes != nil {
                let cycle = schedule.cycle(containing: date)
                if Self.day(cycle.start) == day || Self.day(cycle.next) == day {
                    if entry.quotaMinutes == nil { entry.quotaMinutes = [:] }
                    let minute = Self.secondOfDay(date) / 60
                    entry.quotaMinutes?[minute, default: TrafficBytes()].add(usage.bytes)
                    if difference != 0 { entry.quotaAdjustment?.minutes[minute, default: TrafficBytes()].add(adjustment) }
                }
            }
        }
        if !usage.bytes.isEmpty || !usage.applications.isEmpty {
            if entry.hourlyApplications == nil { entry.hourlyApplications = [:] }
            entry.hourlyApplications?[hour, default: ApplicationUsageBucket()].add(usage)

            let second = Self.secondOfDay(date)
            if intradayApplications == nil { intradayApplications = [:] }
            if intradayApplications?[subscriptionID]?.day != day {
                intradayApplications?[subscriptionID] = IntradayApplicationUsage(day: day, secondsPerBucket: 1, firstSecond: second)
            }
            intradayApplications?[subscriptionID]?.add(usage, at: second)
        }
        groups[subscriptionID, default: [:]][day] = entry
    }

    func usage(for subscriptionID: UUID, days: ClosedRange<Int>? = nil) -> Usage {
        var usage = Usage()
        for (day, entry) in groups[subscriptionID, default: [:]] {
            if days?.contains(day) ?? true { usage.add(entry) }
        }
        return usage
    }

    func applicationWaveform(for subscriptionID: UUID, days range: ClosedRange<Int>?, now: Date) -> ApplicationWaveform {
        waveform(for: subscriptionID, days: range, now: now, empty: [:],
                 intraday: \.includingUnattributed,
                 hourly: { $0.hourlyApplications?.mapValues(\.includingUnattributed) },
                 daily: { usage in
                     var apps = usage.applications.mapValues(\.bytes)
                     apps[Self.unattributedApplicationID] = usage.unattributed
                     return apps
                 })
    }

    func totalsWaveform(for subscriptionID: UUID, days range: ClosedRange<Int>?, now: Date) -> Waveform<TrafficBytes> {
        waveform(for: subscriptionID, days: range, now: now, empty: TrafficBytes(), intraday: \.total,
                 hourly: \.hourlyBytes, daily: \.bytes)
    }

    private func waveform<Bucket>(for subscriptionID: UUID, days range: ClosedRange<Int>?, now: Date, empty: Bucket,
                                  intraday: (ApplicationUsageBucket) -> Bucket,
                                  hourly: (Usage) -> [Int: Bucket]?, daily: (Usage) -> Bucket) -> Waveform<Bucket> {
        let days = groups[subscriptionID, default: [:]]
        let recordedDays = days.keys.filter { range?.contains($0) ?? true }.sorted()
        if recordedDays.count == 1, let day = recordedDays.first {
            if day == Self.day(now), var today = intradayApplications?[subscriptionID], today.day == day {
                let second = Self.secondOfDay(now)
                let resolution = today.compact(through: second)
                if let first = today.buckets.keys.min(), let last = today.buckets.keys.max(),
                   let interval = WaveformInterval(rawValue: resolution) {
                    return Waveform(interval: interval, buckets: (first...max(last, second / resolution)).map {
                        today.buckets[$0].map(intraday) ?? empty
                    })
                }
            }
            if let hours = days[day].flatMap(hourly), let first = hours.keys.min(), let last = hours.keys.max() {
                return Waveform(interval: .hour, buckets: (first...last).map { hours[$0] ?? empty })
            }
        }
        return Waveform(interval: .day, buckets: recordedDays.compactMap { days[$0].map(daily) })
    }

    func cardTotals(for subscriptionID: UUID, today: Int) -> (total: TrafficBytes, today: TrafficBytes) {
        let days = groups[subscriptionID, default: [:]]
        var total = TrafficBytes()
        for entry in days.values { total.add(entry.bytes) }
        return (total, days[today]?.bytes ?? TrafficBytes())
    }
}

#if os(macOS)
struct SubscriptionTrafficSession {
    struct RateSample {
        let time: Date
        let bytesPerSecond: TrafficBytes
        var lossRate: Double? = nil
        var jitterMs: Double? = nil
    }

    static let rateWindow: TimeInterval = 30

    let subscriptionID: UUID
    let applications: [ApplicationTrafficIdentity]
    let nodeID: UUID?
    private var previous = XrayTrafficSnapshot()
    private var sampledAt: Date?
    private(set) var rates: [RateSample] = []

    init(subscriptionID: UUID, applications: [ApplicationTrafficIdentity], nodeID: UUID? = nil) {
        self.subscriptionID = subscriptionID
        self.applications = applications
        self.nodeID = nodeID
    }

    mutating func delta(_ snapshot: XrayTrafficSnapshot, at now: Date = Date(),
                        lossRate: Double? = nil, jitterMs: Double? = nil) -> SubscriptionTraffic.Usage {
        var usage = SubscriptionTraffic.Usage(bytes: snapshot.proxy.delta(since: previous.proxy))
        for identity in applications {
            guard let current = snapshot.applications[identity.user] else { continue }
            let amount = current.delta(since: previous.applications[identity.user, default: TrafficBytes()])
            if !amount.isEmpty {
                usage.applications[identity.user] = .init(id: identity.user, name: identity.name, bytes: amount, bundleIdentifier: identity.bundleIdentifier)
            }
            previous.applications[identity.user] = current
        }
        previous.proxy = snapshot.proxy
        if let sampledAt {
            let elapsed = now.timeIntervalSince(sampledAt)
            if elapsed < 0 || elapsed > Self.rateWindow { rates.removeAll() }
            if elapsed >= 1, elapsed <= Self.rateWindow {
                rates.append(RateSample(time: now, bytesPerSecond: TrafficBytes(
                    upload: Int64(Double(usage.bytes.upload) / elapsed),
                    download: Int64(Double(usage.bytes.download) / elapsed)
                ), lossRate: lossRate, jitterMs: jitterMs))
            }
        }
        rates.removeAll { now.timeIntervalSince($0.time) > Self.rateWindow }
        sampledAt = now
        return usage
    }
}
#endif
