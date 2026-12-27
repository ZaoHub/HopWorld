import Foundation

struct CodexResetObservation: Sendable {
    let timestamp: Date
    let accountID: String?
    let limitID: String
    let fiveHourResetsAt: Date?
    let fiveHourUsedPercent: Double?
    let weeklyResetsAt: Date?
    var weeklyUsedPercent: Double? = nil
    var hasTokenUsage = false

    func deadline(minutes: Int) -> Date? {
        minutes == 300 ? fiveHourResetsAt : weeklyResetsAt
    }

    /// Before the first request Codex can report a full window starting at the poll time.
    /// A real first request can also round to 0%, so preserve readings that carry usage.
    func isIdle(minutes: Int) -> Bool {
        let used = minutes == 300 ? fiveHourUsedPercent : weeklyUsedPercent
        guard !hasTokenUsage, used == 0, let reset = deadline(minutes: minutes) else { return false }
        return abs(reset.timeIntervalSince(timestamp) - Double(minutes) * 60) <= CodexResetHistory.tolerance
    }
}

struct CodexResetSummary: Sendable {
    let naturalResets: Int
    let unattributedChanges: Int
    let observationCount: Int
    let unknownAccountObservations: Int
    let firstObservationAt: Date?
    let lastObservationAt: Date?
}

enum CodexQuotaBoundaryKind: Sendable {
    case reportedReset, inferredStart, observedChange, unavailable
}

struct CodexQuotaBoundary: Sendable {
    let date: Date
    let kind: CodexQuotaBoundaryKind
    var observedBetween: DateInterval? = nil
}

struct CodexQuotaPeriod: Identifiable, Sendable {
    var id: Date { end.date }
    let accountID: String?
    var start: CodexQuotaBoundary
    var end: CodexQuotaBoundary
    let scheduledResetAt: Date?
    var interval: DateInterval { DateInterval(start: start.date, end: end.date) }
}

enum CodexResetHistory {
    // Reported deadlines can drift by over a minute between snapshots of the same window.
    static let tolerance: TimeInterval = 120
    /// An unused window reports its reset as about now plus the window length, so a poll
    /// slides that deadline by the time since the previous sample. A larger jump is another window.
    static let slidingDeadline: TimeInterval = 30 * 60

    /// Reconstruct observed quota periods instead of projecting today's deadline backwards.
    static func periods(_ observations: [CodexResetObservation], minutes: Int, now: Date,
                        latestResetsAt: Date? = nil, liveAccountID: String? = nil) -> [CodexQuotaPeriod] {
        let duration = TimeInterval(minutes) * 60
        guard [300, 10080].contains(minutes), now.timeIntervalSince1970.isFinite else { return [] }
        let valid = observations.filter {
            guard $0.limitID == "codex", $0.timestamp <= now,
                  $0.timestamp.timeIntervalSince1970.isFinite,
                  let reset = $0.deadline(minutes: minutes), reset.timeIntervalSince1970.isFinite else { return false }
            let remaining = reset.timeIntervalSince($0.timestamp)
            return remaining >= -tolerance && remaining <= duration + tolerance
        }.sorted { $0.timestamp < $1.timestamp }
        // The displayed history belongs to the most recently observed account, never a merged quota.
        let account = valid.last?.accountID ?? liveAccountID.flatMap { $0.isEmpty ? nil : $0 }
        let accountSamples = valid.filter { $0.accountID == account }
        let samples = accountSamples.filter { !$0.isIdle(minutes: minutes) }
        var result: [CodexQuotaPeriod] = []
        var previousObservation: Date?
        var followedReset: Date?
        let byTime = Dictionary(grouping: samples, by: \.timestamp)
        for timestamp in byTime.keys.sorted() {
            let deadlines = (byTime[timestamp] ?? []).compactMap { $0.deadline(minutes: minutes) }
            guard let first = deadlines.min(), let last = deadlines.max(),
                  last.timeIntervalSince(first) <= tolerance else { continue }
            if let current = result.last, let scheduled = current.scheduledResetAt {
                let step = first.timeIntervalSince(followedReset ?? scheduled)
                let elapsed = previousObservation.map { timestamp.timeIntervalSince($0) } ?? 0
                // A slide keeps pace with the clock. A reset moves the deadline farther than the time since the last sample.
                if elapsed > 0, step > tolerance, step <= slidingDeadline, abs(step - elapsed) <= tolerance {
                    followedReset = first
                    previousObservation = timestamp
                    continue
                }
                let difference = first.timeIntervalSince(scheduled)
                if abs(difference) <= tolerance {
                    previousObservation = timestamp
                    continue
                }
                // Late snapshots of an older window cannot reopen an already closed period.
                if difference < -tolerance { continue }
                let nominalStart = first.addingTimeInterval(-duration)
                let boundary: CodexQuotaBoundary
                if timestamp >= scheduled {
                    boundary = CodexQuotaBoundary(date: scheduled, kind: .reportedReset)
                } else if let previousObservation, nominalStart > previousObservation,
                          timestamp.timeIntervalSince(nominalStart) > tolerance {
                    // A response can precede its rate-limit notification. Use the inferred start
                    // when it lies inside a gap between observations of different windows.
                    boundary = CodexQuotaBoundary(date: nominalStart, kind: .inferredStart)
                } else {
                    boundary = CodexQuotaBoundary(date: timestamp, kind: .observedChange,
                        observedBetween: DateInterval(start: previousObservation ?? current.start.date, end: timestamp))
                }
                result[result.count - 1].end = boundary
                // Exclude idle gaps, but keep boundary usage when the difference is only deadline jitter.
                let start = nominalStart > boundary.date.addingTimeInterval(tolerance)
                    ? CodexQuotaBoundary(date: nominalStart, kind: .inferredStart) : boundary
                result.append(CodexQuotaPeriod(accountID: account, start: start,
                    end: CodexQuotaBoundary(date: first, kind: .reportedReset), scheduledResetAt: first))
            } else {
                result.append(CodexQuotaPeriod(accountID: account,
                    start: CodexQuotaBoundary(date: first.addingTimeInterval(-duration), kind: .inferredStart),
                    end: CodexQuotaBoundary(date: first, kind: .reportedReset), scheduledResetAt: first))
            }
            followedReset = first
            previousObservation = timestamp
        }
        if let latestResetsAt, latestResetsAt.timeIntervalSince1970.isFinite,
           latestResetsAt > now, latestResetsAt.timeIntervalSince(now) <= duration,
           !accountSamples.contains(where: { $0.isIdle(minutes: minutes) && $0.deadline(minutes: minutes) == latestResetsAt }) {
            if result.last.map({ latestResetsAt.timeIntervalSince($0.end.date) > tolerance }) ?? true {
                var start = latestResetsAt.addingTimeInterval(-duration)
                if let current = result.last, current.end.date > start {
                    // A live snapshot establishes a new window, but not the exact early-reset time.
                    let boundary = max(current.start.date, start)
                    result[result.count - 1].end = CodexQuotaBoundary(date: boundary, kind: .inferredStart)
                    start = boundary
                }
                result.append(CodexQuotaPeriod(accountID: account,
                    start: CodexQuotaBoundary(date: start, kind: .inferredStart),
                    end: CodexQuotaBoundary(date: latestResetsAt, kind: .reportedReset), scheduledResetAt: latestResetsAt))
            }
        }
        if result.last.map({ $0.end.date < now }) ?? true {
            // Show at most one window while awaiting a new deadline, even after days of inactivity.
            let earliest = now.addingTimeInterval(-duration)
            let start = result.last.flatMap { $0.end.date >= earliest ? $0.end : nil }
            result.append(CodexQuotaPeriod(accountID: account,
                start: start ?? CodexQuotaBoundary(date: earliest, kind: .inferredStart),
                end: CodexQuotaBoundary(date: now, kind: .unavailable), scheduledResetAt: nil))
        }
        return result.filter { $0.end.date > $0.start.date }
    }

    /// Counts observed window changes; snapshots contain no complete manual-redemption history.
    static func summarize(_ observations: [CodexResetObservation], in interval: DateInterval) -> CodexResetSummary {
        func isInside(_ date: Date) -> Bool { date >= interval.start && date < interval.end }
        let relevant = observations.filter {
            $0.limitID == "codex" && $0.timestamp.timeIntervalSince1970.isFinite &&
            $0.fiveHourResetsAt?.timeIntervalSince1970.isFinite == true && !$0.isIdle(minutes: 300)
        }
        let unknownAccounts = relevant.filter { ($0.accountID?.isEmpty != false) && isInside($0.timestamp) }.count
        let known = relevant.filter { $0.accountID?.isEmpty == false }
        let accounts = Dictionary(grouping: known, by: { $0.accountID! })
        var natural: [(account: String, resetAt: Date)] = []
        var unattributed = 0
        var sampledDates: Set<Date> = []

        for (accountID, samples) in accounts {
            let byTime = Dictionary(grouping: samples, by: \.timestamp)
            var previous: CodexResetObservation?
            for timestamp in byTime.keys.sorted() {
                guard let simultaneous = byTime[timestamp],
                      let earliest = simultaneous.compactMap(\.fiveHourResetsAt).min(),
                      let latest = simultaneous.compactMap(\.fiveHourResetsAt).max() else { continue }
                if isInside(timestamp) { sampledDates.insert(timestamp) }
                // Conflicting simultaneous snapshots cannot establish which quota window came first.
                guard latest.timeIntervalSince(earliest) <= tolerance else {
                    if isInside(timestamp) { unattributed += 1 }
                    previous = nil
                    continue
                }
                let weeklyDates = simultaneous.compactMap(\.weeklyResetsAt).filter { $0.timeIntervalSince1970.isFinite }
                if let firstWeek = weeklyDates.min(), let lastWeek = weeklyDates.max(),
                   lastWeek.timeIntervalSince(firstWeek) > tolerance {
                    if isInside(timestamp) { unattributed += 1 }
                    previous = nil
                    continue
                }
                let current = CodexResetObservation(timestamp: timestamp, accountID: accountID, limitID: "codex",
                    fiveHourResetsAt: latest, fiveHourUsedPercent: nil, weeklyResetsAt: weeklyDates.max())
                guard latest >= timestamp.addingTimeInterval(-tolerance) else {
                    // An already stale snapshot must not move the baseline back to an older window.
                    continue
                }
                guard let prior = previous, let priorReset = prior.fiveHourResetsAt else {
                    previous = current
                    continue
                }
                let delta = latest.timeIntervalSince(priorReset)
                if abs(delta) <= tolerance {
                    previous = CodexResetObservation(timestamp: timestamp, accountID: accountID, limitID: "codex",
                        fiveHourResetsAt: max(latest, priorReset), fiveHourUsedPercent: nil,
                        weeklyResetsAt: current.weeklyResetsAt ?? prior.weeklyResetsAt)
                    continue
                }

                let earlyWeeklyChange: Bool
                if let oldWeek = prior.weeklyResetsAt, let newWeek = current.weeklyResetsAt {
                    earlyWeeklyChange = abs(newWeek.timeIntervalSince(oldWeek)) > tolerance && timestamp < oldWeek
                } else { earlyWeeklyChange = false }
                if delta > tolerance && timestamp >= priorReset && !earlyWeeklyChange {
                    // A long unobserved gap confirms only this one change, never all elapsed 5-hour slots.
                    if isInside(priorReset), !natural.contains(where: {
                        $0.account == accountID && abs($0.resetAt.timeIntervalSince(priorReset)) <= tolerance
                    }) {
                        natural.append((accountID, priorReset))
                    }
                    previous = current
                } else {
                    if isInside(timestamp) { unattributed += 1 }
                    // A backwards jump can be a delayed snapshot; break the chain to avoid counting it twice.
                    previous = delta < -tolerance ? nil : current
                }
            }
        }
        return CodexResetSummary(naturalResets: natural.count, unattributedChanges: unattributed,
            observationCount: sampledDates.count, unknownAccountObservations: unknownAccounts,
            firstObservationAt: sampledDates.min(), lastObservationAt: sampledDates.max())
    }
}
