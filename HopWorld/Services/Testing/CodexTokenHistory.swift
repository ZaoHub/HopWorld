import Foundation

struct CodexAccountDailyTokens: Sendable, Equatable {
    let startDate: String
    let tokens: Int64
}

struct CodexTokenEvent: Sendable {
    let timestamp: Date
    let inputTokens: Int64
    let outputTokens: Int64
    let cachedInputTokens: Int64
    let model: String?
    let reasoningEffort: String?
    let accountID: String?
    /// Account daily totals have no input/output split. They are stored as input so the chart total stays exact.
    var isAccountSupplement: Bool = false
    var modelID: String { CodexTokenModelUsage.identifier(model: model, reasoningEffort: reasoningEffort) }

    init(timestamp: Date, inputTokens: Int64, outputTokens: Int64, cachedInputTokens: Int64,
         model: String? = nil, reasoningEffort: String? = nil, accountID: String? = nil,
         isAccountSupplement: Bool = false) {
        self.timestamp = timestamp
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cachedInputTokens = cachedInputTokens
        self.model = model
        self.reasoningEffort = reasoningEffort
        self.accountID = accountID
        self.isAccountSupplement = isAccountSupplement
    }
}

struct CodexTokenModelUsage: Identifiable, Sendable {
    let model: String?
    let reasoningEffort: String?
    var inputTokens: Int64 = 0
    var outputTokens: Int64 = 0
    var cachedInputTokens: Int64 = 0
    var eventCount: Int = 0
    var id: String { Self.identifier(model: model, reasoningEffort: reasoningEffort) }
    var displayName: String {
        if model == Self.accountSupplementModel { return "账号按日合计" }
        // Official picker keeps the version on GPT and puts the codename after a space: GPT-6.1 Sol.
        let modelName: String
        if let model {
            let parts = model.split(separator: "-")
            if parts.count >= 2, parts[0].lowercased() == "gpt" {
                modelName = "GPT-" + parts[1] + parts.dropFirst(2).map { " " + $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
            } else {
                modelName = parts.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
            }
        } else {
            modelName = "未记录模型"
        }
        let effortName = reasoningEffort.map { Self.effortNames[$0] ?? $0 } ?? "未记录档位"
        return modelName + " " + effortName
    }

    /// Desktop picker labels. `low` is 轻度 there; the CLI calls the same slug Low.
    static let effortNames = ["none": "None", "minimal": "Minimal", "low": "轻度", "medium": "中",
                              "high": "高", "xhigh": "极高", "max": "Max", "ultra": "Ultra",
                              "persistent": "Persistent"]

    static let accountSupplementModel = "账号按日合计"

    static func identifier(model: String?, reasoningEffort: String?) -> String {
        // Length prefixes distinguish absent values from literal names and names containing delimiters.
        [model, reasoningEffort].map { $0.map { "\($0.utf8.count):\($0)" } ?? "-" }.joined(separator: "/")
    }
}

struct CodexTokenBucket: Identifiable, Sendable {
    var id: Date { start }
    let start: Date
    let end: Date
    var inputTokens: Int64 = 0
    var outputTokens: Int64 = 0
    var cachedInputTokens: Int64 = 0
    var supplementalTokens: Int64 = 0
}

struct CodexQuotaComparison: Identifiable, Sendable {
    enum Status: Sendable {
        case observed, insufficient, unknownAccount, conflicting, resetChanged, mixedModels, noSelectedModel, capped
    }
    var id: Date { start }
    let start: Date
    let end: Date
    var sampledInterval: DateInterval?
    var observationCount = 0
    var fromPercent: Double?
    var toPercent: Double?
    var decline: Double?
    var transientRollbackCount = 0
    var uncachedInputTokens: Int64 = 0
    var cachedInputTokens: Int64 = 0
    var outputTokens: Int64 = 0
    var status: Status = .insufficient
}

struct CodexTokenHistorySnapshot: Sendable {
    let events: [CodexTokenEvent]
    let scannedFiles: Int
    let unreadableFiles: Int
    let skippedRecords: Int
    let resetObservations: [CodexResetObservation]
    var firstEventAt: Date? { events.first?.timestamp }
    var isPartial: Bool { unreadableFiles > 0 || skippedRecords > 0 }

    init(events: [CodexTokenEvent], scannedFiles: Int, unreadableFiles: Int, skippedRecords: Int,
         resetObservations: [CodexResetObservation] = []) {
        self.events = events
        self.scannedFiles = scannedFiles
        self.unreadableFiles = unreadableFiles
        self.skippedRecords = skippedRecords
        self.resetObservations = resetObservations
    }

    /// Adds the part of each account daily total that local session files do not already contain.
    /// Noon is a display anchor for weekly totals. It cannot establish when the tokens were used.
    func includingAccountDailyTokens(_ days: [CodexAccountDailyTokens], accountID: String?,
                                     calendar: Calendar = .current) -> CodexTokenHistorySnapshot {
        var merged = events
        var seenDays: Set<String> = []
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        for day in days {
            guard seenDays.insert(day.startDate).inserted,
                  day.tokens > 0, day.tokens <= 1_000_000_000_000,
                  let start = formatter.date(from: day.startDate),
                  let end = calendar.date(byAdding: .day, value: 1, to: start), end > start else { continue }
            let recorded = events.reduce(Int64(0)) { partial, event in
                guard !event.isAccountSupplement, event.timestamp >= start, event.timestamp < end else { return partial }
                if let accountID, let recordedAccount = event.accountID, accountID != recordedAccount { return partial }
                return partial + event.inputTokens + event.outputTokens
            }
            let missing = day.tokens - recorded
            guard missing > 0 else { continue }
            let stamp = min(start.addingTimeInterval(12 * 3600), end.addingTimeInterval(-1))
            merged.append(CodexTokenEvent(timestamp: stamp, inputTokens: missing, outputTokens: 0, cachedInputTokens: 0,
                                          model: CodexTokenModelUsage.accountSupplementModel, accountID: accountID,
                                          isAccountSupplement: true))
        }
        merged.sort { $0.timestamp < $1.timestamp }
        return CodexTokenHistorySnapshot(events: merged, scannedFiles: scannedFiles, unreadableFiles: unreadableFiles,
                                         skippedRecords: skippedRecords, resetObservations: resetObservations)
    }

    /// Live rate-limit reads are not written into session files. Keep them beside the file observations.
    func includingQuotaObservations(_ extra: [CodexResetObservation]) -> CodexTokenHistorySnapshot {
        guard !extra.isEmpty else { return self }
        return CodexTokenHistorySnapshot(events: events, scannedFiles: scannedFiles, unreadableFiles: unreadableFiles,
                                         skippedRecords: skippedRecords, resetObservations: resetObservations + extra)
    }

    /// Half-open intervals keep events on a boundary in exactly one bucket.
    func buckets(in interval: DateInterval, bucketDuration: TimeInterval, modelID: String? = nil,
                 accountID: String? = nil, includeDailyTotals: Bool = true) -> [CodexTokenBucket] {
        guard interval.duration.isFinite, interval.duration > 0,
              bucketDuration.isFinite, bucketDuration > 0 else { return [] }
        let count = ceil(interval.duration / bucketDuration)
        guard count <= 10_000 else { return [] }
        var buckets = (0..<Int(count)).map { index in
            let start = interval.start.addingTimeInterval(Double(index) * bucketDuration)
            return CodexTokenBucket(start: start, end: min(interval.end, start.addingTimeInterval(bucketDuration)))
        }
        for event in events where event.timestamp >= interval.start && event.timestamp < interval.end {
            if event.isAccountSupplement && !includeDailyTotals { continue }
            if let modelID, event.modelID != modelID { continue }
            if let accountID, event.accountID != accountID { continue }
            let index = min(buckets.count - 1, Int(event.timestamp.timeIntervalSince(interval.start) / bucketDuration))
            buckets[index].inputTokens += event.inputTokens
            buckets[index].outputTokens += event.outputTokens
            buckets[index].cachedInputTokens += event.cachedInputTokens
            if event.isAccountSupplement { buckets[index].supplementalTokens += event.inputTokens }
        }
        return buckets
    }

    func models(in interval: DateInterval, accountID: String? = nil, includeDailyTotals: Bool = true) -> [CodexTokenModelUsage] {
        var models: [String: CodexTokenModelUsage] = [:]
        for event in events where event.timestamp >= interval.start && event.timestamp < interval.end {
            if event.isAccountSupplement && !includeDailyTotals { continue }
            if let accountID, event.accountID != accountID { continue }
            let id = event.modelID
            var usage = models[id] ?? CodexTokenModelUsage(model: event.model, reasoningEffort: event.reasoningEffort)
            usage.inputTokens += event.inputTokens
            usage.outputTokens += event.outputTokens
            usage.cachedInputTokens += event.cachedInputTokens
            usage.eventCount += 1
            models[id] = usage
        }
        return models.values.sorted {
            let lhs = $0.inputTokens + $0.outputTokens
            let rhs = $1.inputTokens + $1.outputTokens
            return lhs == rhs ? $0.id < $1.id : lhs > rhs
        }
    }

    /// Tokens and quota deltas cover the same (first observation, last observation] interval.
    func quotaComparisons(in interval: DateInterval, bucketDuration: TimeInterval, minutes: Int,
                          accountID: String?, modelID: String? = nil) -> [CodexQuotaComparison] {
        guard [300, 10080].contains(minutes), interval.duration.isFinite, interval.duration > 0,
              bucketDuration.isFinite, bucketDuration > 0 else { return [] }
        let count = ceil(interval.duration / bucketDuration)
        guard count <= 10_000 else { return [] }
        let candidates = resetObservations.filter {
            $0.limitID == "codex" && $0.accountID == accountID && $0.timestamp >= interval.start && $0.timestamp < interval.end
        }
        // A 0% opening read is useful only if an active reading confirms the same deadline.
        let activeResets = candidates.compactMap { sample -> Date? in
            guard !sample.isIdle(minutes: minutes) else { return nil }
            return sample.deadline(minutes: minutes)
        }
        let observations = candidates.filter { sample in
            guard sample.isIdle(minutes: minutes), let reset = sample.deadline(minutes: minutes) else { return true }
            return activeResets.contains { abs($0.timeIntervalSince(reset)) <= CodexResetHistory.tolerance }
        }
        func sample(at time: Date, in group: [CodexResetObservation]) -> (time: Date, used: Double, reset: Date)? {
            let values = group.compactMap { observation -> (Double, Date)? in
                let used = minutes == 300 ? observation.fiveHourUsedPercent : observation.weeklyUsedPercent
                let reset = observation.deadline(minutes: minutes)
                guard let used, used.isFinite, (0...100).contains(used), let reset,
                      reset.timeIntervalSince1970.isFinite,
                      reset.timeIntervalSince(time) >= -60,
                      reset.timeIntervalSince(time) <= Double(minutes * 60) + 60 else { return nil }
                return (used, reset)
            }
            guard let first = values.first else { return nil }
            guard values.allSatisfy({ abs($0.0 - first.0) < 0.01 && abs($0.1.timeIntervalSince(first.1)) <= CodexResetHistory.tolerance }) else {
                return (time, -1, first.1)
            }
            return (time, first.0, first.1)
        }
        return (0..<Int(count)).map { index in
            let start = interval.start.addingTimeInterval(Double(index) * bucketDuration)
            let end = min(interval.end, start.addingTimeInterval(bucketDuration))
            var row = CodexQuotaComparison(start: start, end: end)
            guard let accountID, !accountID.isEmpty else { row.status = .unknownAccount; return row }
            let raw = observations.filter { $0.timestamp >= start && $0.timestamp <= end }
            let grouped = Dictionary(grouping: raw, by: \.timestamp)
            var samples: [(time: Date, used: Double, reset: Date)] = []
            for time in grouped.keys.sorted() {
                guard let resolved = sample(at: time, in: grouped[time] ?? []) else { continue }
                guard resolved.used >= 0 else { row.status = .conflicting; return row }
                samples.append(resolved)
            }
            // A later bucket keeps the previous reading in the same quota window as its opening value.
            if let opening = samples.first, opening.time > start {
                let priorTimes = observations.filter { $0.timestamp < start }.map(\.timestamp)
                if let priorTime = priorTimes.max(),
                   let baseline = sample(at: priorTime, in: observations.filter { $0.timestamp == priorTime }),
                   baseline.used >= 0,
                   abs(baseline.reset.timeIntervalSince(opening.reset)) <= CodexResetHistory.tolerance {
                    samples.insert(baseline, at: 0)
                }
            }
            row.observationCount = samples.count
            guard let first = samples.first, let last = samples.last, last.time > first.time else { return row }
            row.sampledInterval = DateInterval(start: first.time, end: last.time)
            row.fromPercent = first.used
            row.toPercent = last.used
            let recorded = events.filter {
                !$0.isAccountSupplement && $0.accountID == accountID && $0.timestamp > first.time && $0.timestamp <= last.time
            }
            for event in recorded where modelID == nil || event.modelID == modelID {
                row.uncachedInputTokens += event.inputTokens - event.cachedInputTokens
                row.cachedInputTokens += event.cachedInputTokens
                row.outputTokens += event.outputTokens
            }
            guard samples.allSatisfy({ abs($0.reset.timeIntervalSince(first.reset)) <= CodexResetHistory.tolerance }) else {
                row.status = .resetChanged
                return row
            }
            // Recovered intermediate regressions do not invalidate the observed first-to-last net change.
            guard samples.allSatisfy({ $0.used + 0.01 >= first.used && $0.used <= last.used + 0.01 }) else {
                row.status = .conflicting
                return row
            }
            row.transientRollbackCount = zip(samples, samples.dropFirst()).filter { $1.used + 0.01 < $0.used }.count
            guard last.used < 100 else { row.status = .capped; return row }
            if let modelID {
                guard recorded.contains(where: { $0.modelID == modelID }) else { row.status = .noSelectedModel; return row }
                guard recorded.allSatisfy({ $0.modelID == modelID }) else { row.status = .mixedModels; return row }
            }
            row.decline = max(0, last.used - first.used)
            row.status = .observed
            return row
        }
    }
}

/// Reads only local usage events. No authentication, conversation content, or log copies are retained.
enum CodexTokenHistoryReader {
    private struct Counts: Decodable, Hashable {
        let input_tokens: Int64
        let output_tokens: Int64
        let cached_input_tokens: Int64?
        var cached: Int64 { cached_input_tokens ?? 0 }
        var isValid: Bool {
            // Keep malformed counters out of sums while allowing far more than a lifetime of normal use.
            (0...1_000_000_000_000).contains(input_tokens)
                && (0...1_000_000_000_000).contains(output_tokens)
                && (0...input_tokens).contains(cached)
        }
    }
    private struct Envelope: Decodable {
        struct Payload: Decodable {
            struct Info: Decodable {
                let total_token_usage: Counts?
                let last_token_usage: Counts?
            }
            struct RateLimits: Decodable {
                struct Window: Decodable {
                    let used_percent: Double?
                    let window_minutes: Int?
                    let resets_at: Double?
                    var resetDate: Date? {
                        resets_at.flatMap { $0.isFinite && $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
                    }
                    var usedPercent: Double? {
                        used_percent.flatMap { $0.isFinite && (0...100).contains($0) ? $0 : nil }
                    }
                }
                let limit_id: String?
                let primary: Window?
                let secondary: Window?
                func window(minutes: Int) -> Window? {
                    [primary, secondary].compactMap { $0 }.first { $0.window_minutes == minutes }
                }
            }
            let type: String?
            let info: Info?
            let rate_limits: RateLimits?
            // token_usage_record carries one response, independent of the UI's token_count snapshots.
            let response_id: String?
            let thread_id: String?
            let turn_id: String?
            let model: String?
            let reasoning_effort: String?
            let usage: Counts?
            let thread_token_usage: Counts?
        }
        let timestamp: String?
        let ordinal: Int64?
        let type: String
        let payload: Payload
    }
    private struct Record {
        let threadID: String
        let accountID: String?
        let timestamp: Date
        let ordinal: Int64?
        let total: Counts?
        let last: Counts?
        var response: Envelope.Payload? = nil
        var baselineOnly = false
    }
    private struct TurnContextEnvelope: Decodable {
        struct Payload: Decodable {
            let turn_id: String?
            let model: String?
            let effort: String?
        }
        let type: String
        let timestamp: String?
        let ordinal: Int64?
        let payload: Payload
    }
    private struct ModelContext {
        let threadID: String
        let turnID: String?
        let timestamp: Date
        let ordinal: Int64?
        let model: String?
        let reasoningEffort: String?
    }
    private struct Fingerprint: Hashable {
        let threadID: String
        let timestamp: Date
        let total: Counts?
        let last: Counts?
    }
    private struct ResponseID: Hashable {
        let threadID: String
        let id: String
    }
    private struct UsageKey: Hashable {
        let threadID: String
        let turnID: String?
        let turnStart: Date?
        let counts: Counts

        init(threadID: String, context: ModelContext?, counts: Counts) {
            self.threadID = threadID
            turnID = context?.turnID
            turnStart = turnID == nil ? context?.timestamp : nil
            self.counts = counts
        }
    }
    private static func name(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty, value.utf8.count <= 200 else { return nil }
        return value
    }
    private struct Inheritance {
        let parentID: String
        let beforeOrdinal: Int64?
        let beforeDate: Date?
        func contains(timestamp: Date, ordinal: Int64?) -> Bool {
            if let beforeOrdinal, let ordinal { return ordinal < beforeOrdinal }
            return beforeDate.map { timestamp < $0 } ?? false
        }
    }

    static func read(codexHomeURL: URL? = nil) throws -> CodexTokenHistorySnapshot {
        let fileManager = FileManager.default
        let environmentHome = ProcessInfo.processInfo.environment["CODEX_HOME"].flatMap { $0.isEmpty ? nil : $0 }
        let home = codexHomeURL ?? environmentHome.map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true)
        var files: [URL] = []
        var unreadableFiles = 0
        for directory in ["sessions", "archived_sessions"] {
            let root = home.appendingPathComponent(directory, isDirectory: true)
            guard fileManager.fileExists(atPath: root.path) else { continue }
            guard let enumerator = fileManager.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles], errorHandler: { _, _ in unreadableFiles += 1; return true }) else {
                unreadableFiles += 1
                continue
            }
            for case let url as URL in enumerator where url.pathExtension == "jsonl" {
                if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { files.append(url) }
            }
        }

        let decoder = JSONDecoder()
        let fractionalDate = ISO8601DateFormatter()
        fractionalDate.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let wholeDate = ISO8601DateFormatter()
        var records: [Record] = []
        var contexts: [ModelContext] = []
        var resetObservations: [CodexResetObservation] = []
        var accountsByThread: [String: String] = [:]
        var inheritance: [String: [Inheritance]] = [:]
        var skippedRecords = 0
        let tokenMarker = Data(#""token_count""#.utf8)
        let responseMarker = Data(#""token_usage_record""#.utf8)
        let metadataMarker = Data(#""session_meta""#.utf8)
        let contextMarker = Data(#""turn_context""#.utf8)
        for file in files.sorted(by: { $0.path < $1.path }) {
            try Task.checkCancellation()
            var threadID = file.lastPathComponent
            var accountID: String?
            var subagentStart: Int64?
            var foundMetadata = false
            do {
                try readLines(file) { line in
                    if !foundMetadata, line.range(of: metadataMarker) != nil,
                       let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                       object["type"] as? String == "session_meta",
                       let payload = object["payload"] as? [String: Any], let id = payload["id"] as? String {
                        threadID = id
                        accountID = payload["creator_account_id"] as? String
                        subagentStart = payload["subagent_history_start_ordinal"] as? Int64
                        if let accountID { accountsByThread[threadID] = accountID }
                        foundMetadata = true
                        if let base = payload["history_base"] as? [String: Any],
                           let parent = base["thread_id"] as? String, parent != id,
                           let cutoff = base["end_ordinal_exclusive"] as? Int64 {
                            inheritance[id, default: []].append(Inheritance(parentID: parent, beforeOrdinal: cutoff, beforeDate: nil))
                        }
                        if let parent = payload["forked_from_id"] as? String, parent != id {
                            if let date = payload["timestamp"] as? String,
                               let cutoff = fractionalDate.date(from: date) ?? wholeDate.date(from: date) {
                                inheritance[id, default: []].append(Inheritance(parentID: parent, beforeOrdinal: nil, beforeDate: cutoff))
                            } else {
                                skippedRecords += 1
                            }
                        }
                    }
                    if line.range(of: contextMarker) != nil,
                       let context = try? decoder.decode(TurnContextEnvelope.self, from: line), context.type == "turn_context",
                       let rawDate = context.timestamp,
                       let date = fractionalDate.date(from: rawDate) ?? wholeDate.date(from: rawDate) {
                        contexts.append(ModelContext(threadID: threadID, turnID: context.payload.turn_id,
                                                     timestamp: date, ordinal: context.ordinal,
                                                     model: name(context.payload.model), reasoningEffort: name(context.payload.effort)))
                    }
                    guard line.range(of: tokenMarker) != nil || line.range(of: responseMarker) != nil else { return }
                    guard let record = try? decoder.decode(Envelope.self, from: line) else {
                        skippedRecords += 1
                        return
                    }
                    let isResponse = record.type == "token_usage_record"
                    guard isResponse || (record.type == "event_msg" && record.payload.type == "token_count") else { return }
                    // Resumed subagents can start with a copy of the preceding task's last usage.
                    let baselineOnly = record.ordinal.map { $0 < (subagentStart ?? .min) } ?? false
                    guard let rawDate = record.timestamp,
                          let date = fractionalDate.date(from: rawDate) ?? wholeDate.date(from: rawDate) else {
                        skippedRecords += 1
                        return
                    }
                    if isResponse {
                        guard !baselineOnly else { return }
                        guard let usage = record.payload.usage, usage.isValid else { skippedRecords += 1; return }
                        guard usage.input_tokens > 0 || usage.output_tokens > 0 else { return }
                        let id = foundMetadata ? threadID : name(record.payload.thread_id) ?? threadID
                        records.append(Record(threadID: id, accountID: accountID, timestamp: date, ordinal: record.ordinal,
                                              total: record.payload.thread_token_usage, last: usage, response: record.payload))
                        return
                    }
                    if !baselineOnly, let limits = record.payload.rate_limits, limits.limit_id == "codex" {
                        let fiveHour = limits.window(minutes: 300)
                        let weekly = limits.window(minutes: 10080)
                        if fiveHour != nil || weekly != nil {
                            let hasUsage = record.payload.info?.last_token_usage.map {
                                $0.isValid && ($0.input_tokens > 0 || $0.output_tokens > 0)
                            } ?? false
                            resetObservations.append(CodexResetObservation(timestamp: date, accountID: accountID,
                                limitID: "codex", fiveHourResetsAt: fiveHour?.resetDate,
                                fiveHourUsedPercent: fiveHour?.usedPercent, weeklyResetsAt: weekly?.resetDate,
                                weeklyUsedPercent: weekly?.usedPercent, hasTokenUsage: hasUsage))
                        }
                    }
                    // Rate-limit-only notifications legitimately have no token usage.
                    guard let info = record.payload.info else { return }
                    guard info.total_token_usage?.isValid != false,
                          info.last_token_usage?.isValid != false,
                          info.total_token_usage != nil || info.last_token_usage != nil else {
                        skippedRecords += 1
                        return
                    }
                    records.append(Record(threadID: threadID, accountID: accountID, timestamp: date, ordinal: record.ordinal,
                                          total: info.total_token_usage, last: info.last_token_usage, baselineOnly: baselineOnly))
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                unreadableFiles += 1
            }
        }

        func origin(threadID: String, timestamp: Date, ordinal: Int64?) -> String {
            var id = threadID
            var visited: Set<String> = []
            while visited.insert(id).inserted,
                  let parent = inheritance[id]?.first(where: { $0.contains(timestamp: timestamp, ordinal: ordinal) }) {
                id = parent.parentID
            }
            return id
        }
        var contextsByThread: [String: [ModelContext]] = [:]
        for context in contexts.sorted(by: {
            $0.timestamp == $1.timestamp ? ($0.ordinal ?? .min) < ($1.ordinal ?? .min) : $0.timestamp < $1.timestamp
        }) {
            let id = origin(threadID: context.threadID, timestamp: context.timestamp, ordinal: context.ordinal)
            contextsByThread[id, default: []].append(context)
        }
        records.sort {
            $0.timestamp == $1.timestamp ? ($0.ordinal ?? .min) < ($1.ordinal ?? .min) : $0.timestamp < $1.timestamp
        }
        func context(for record: Record, originID: String) -> ModelContext? {
            let turn = record.response?.turn_id
            return contextsByThread[originID]?.last {
                if let turn, let contextTurn = $0.turnID, turn != contextTurn { return false }
                if $0.timestamp != record.timestamp { return $0.timestamp < record.timestamp }
                if let contextOrdinal = $0.ordinal, let eventOrdinal = record.ordinal { return contextOrdinal <= eventOrdinal }
                return true
            }
        }
        var events: [CodexTokenEvent] = []
        func append(_ record: Record, _ counts: Counts, originID: String, context: ModelContext?) {
            events.append(CodexTokenEvent(timestamp: record.timestamp, inputTokens: counts.input_tokens,
                                          outputTokens: counts.output_tokens, cachedInputTokens: counts.cached,
                                          model: name(record.response?.model) ?? context?.model,
                                          reasoningEffort: name(record.response?.reasoning_effort) ?? context?.reasoningEffort,
                                          accountID: accountsByThread[originID] ?? record.accountID))
        }
        // Compaction can advance thread_token_usage without advancing total_token_usage.
        // Match mirrors one-for-one by the actual request counters within a turn, not by lifetime totals.
        var responseIDs: Set<ResponseID> = []
        var anonymousResponses: Set<Fingerprint> = []
        var mirrors: [UsageKey: Int] = [:]
        var responseTotals: [String: [Counts: UsageKey]] = [:]
        for record in records where record.response != nil {
            guard let counts = record.last else { continue }
            let id = origin(threadID: record.threadID, timestamp: record.timestamp, ordinal: record.ordinal)
            if let responseID = name(record.response?.response_id) {
                guard responseIDs.insert(ResponseID(threadID: id, id: responseID)).inserted else { continue }
            } else {
                let key = Fingerprint(threadID: id, timestamp: record.timestamp, total: record.total, last: counts)
                guard anonymousResponses.insert(key).inserted else { continue }
            }
            let turn = context(for: record, originID: id)
            let key = UsageKey(threadID: id, context: turn, counts: counts)
            mirrors[key, default: 0] += 1
            if let total = record.total, total.isValid { responseTotals[id, default: [:]][total] = key }
            append(record, counts, originID: id, context: turn)
        }
        var seen: Set<Fingerprint> = []
        var previousTotals: [String: Counts] = [:]
        for record in records where record.response == nil {
            let originID = origin(threadID: record.threadID, timestamp: record.timestamp, ordinal: record.ordinal)
            let fingerprint = Fingerprint(threadID: originID, timestamp: record.timestamp, total: record.total, last: record.last)
            let previous = previousTotals[record.threadID]
            if let total = record.total {
                previousTotals[record.threadID] = total
            }
            // An inherited event still establishes the child's counter baseline after global de-duplication.
            guard !record.baselineOnly, seen.insert(fingerprint).inserted else { continue }
            if let total = record.total {
                // Codex can repeat the same inference usage when publishing a second rate-limit bucket.
                if total == previous { continue }
                // A delayed snapshot can arrive after the next turn_context, or omit last_token_usage.
                if let key = responseTotals[originID]?[total], record.last == nil || record.last == key.counts,
                   let remaining = mirrors[key], remaining > 0 {
                    mirrors[key] = remaining - 1
                    continue
                }
            }
            let counts: Counts
            if let last = record.last {
                // A resumed log may start with a large lifetime total; only its last inference belongs here.
                counts = last
            } else if let total = record.total, let previous,
                      total.input_tokens >= previous.input_tokens,
                      total.output_tokens >= previous.output_tokens, total.cached >= previous.cached {
                counts = Counts(input_tokens: total.input_tokens - previous.input_tokens,
                                output_tokens: total.output_tokens - previous.output_tokens,
                                cached_input_tokens: total.cached - previous.cached)
            } else {
                skippedRecords += 1
                continue
            }
            guard counts.isValid else {
                skippedRecords += 1
                continue
            }
            if counts.input_tokens > 0 || counts.output_tokens > 0 {
                let turn = context(for: record, originID: originID)
                let key = UsageKey(threadID: originID, context: turn, counts: counts)
                if let remaining = mirrors[key], remaining > 0 {
                    mirrors[key] = remaining - 1
                    continue
                }
                append(record, counts, originID: originID, context: turn)
            }
        }
        events.sort { $0.timestamp < $1.timestamp }
        return CodexTokenHistorySnapshot(events: events, scannedFiles: files.count,
                                         unreadableFiles: unreadableFiles, skippedRecords: skippedRecords,
                                         resetObservations: resetObservations)
    }

    private static func readLines(_ url: URL, consume: (Data) -> Void) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var buffer = Data()
        var discardingLongLine = false
        let newlineMarker = Data([10])
        while let chunk = try handle.read(upToCount: 128 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            if discardingLongLine {
                guard let newline = chunk.range(of: newlineMarker) else { continue }
                buffer.append(chunk.suffix(from: newline.upperBound))
                discardingLongLine = false
            } else {
                buffer.append(chunk)
            }
            var start = buffer.startIndex
            while let newline = buffer.range(of: newlineMarker, in: start..<buffer.endIndex) {
                consume(buffer.subdata(in: start..<newline.lowerBound))
                start = newline.upperBound
            }
            if start > buffer.startIndex { buffer.removeSubrange(buffer.startIndex..<start) }
            // Embedded media can make conversation lines huge; usage events fit comfortably in this bound.
            if buffer.count > 8 * 1024 * 1024 {
                buffer.removeAll(keepingCapacity: false)
                discardingLongLine = true
            }
        }
        // A final, still-being-written JSONL record is intentionally retried on the next refresh.
    }
}
