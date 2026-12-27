import Foundation

/// Some providers encode account notices as several Trojan entries using
/// identical connection settings. A single node name isn't enough evidence.
struct SubscriptionNotices {
    private let fingerprints: Set<String>

    init(_ nodes: [ProxyNode]) {
        let groups = Dictionary(grouping: nodes.filter { $0.protocolType == .trojan },
                                by: NodeFingerprint.make(from:))
        fingerprints = Set(groups.compactMap { fp, group in
            guard group.contains(where: Self.isQuota),
                  group.contains(where: { $0.name.contains("到期") && !Self.isQuota($0) }) else { return nil }
            return fp
        })
    }

    static func isQuota(_ node: ProxyNode) -> Bool {
        node.protocolType == .trojan && node.name.contains("剩余") && node.name.contains(where: \.isNumber)
    }

    func contains(_ node: ProxyNode) -> Bool {
        node.protocolType == .trojan && fingerprints.contains(NodeFingerprint.make(from: node))
    }

    /// Before notice detection only the first row survived deduplication.
    /// Quotas change on each download, so the old label can differ.
    func replaces(_ node: ProxyNode) -> Bool {
        Self.isQuota(node) && contains(node) && node.lastAvailableAt == nil && !node.lastTestStatus.isUsable
    }
}

/// Some feeds publish all AnyTLS and Hysteria2 nodes on one short-lived
/// hostname, but offer multiple independent entry points in another profile.
enum SubscriptionEndpoints {
    static func sharedHost(_ nodes: [ProxyNode]) -> String? {
        let paired = nodes.filter { $0.protocolType == .anytls || $0.protocolType == .hysteria2 }
        guard let host = paired.first?.server,
              paired.contains(where: { $0.protocolType == .anytls }),
              paired.contains(where: { $0.protocolType == .hysteria2 }),
              paired.allSatisfy({ $0.server == host && BridgeAddresses.eligible($0)
                  && !($0.sni ?? "").isEmpty && !($0.password ?? "").isEmpty }) else { return nil }
        return host
    }

    /// Only the dial address and port may change. Require a unique, complete
    /// match, retaining the primary list, TLS policy and subscription metadata.
    static func replacingSharedHost(in primary: [ProxyNode], with alternate: [ProxyNode]) -> [ProxyNode]? {
        guard let host = sharedHost(primary) else { return nil }
        let candidates = Dictionary(grouping: alternate) { NodeFingerprint.identityKey(from: $0, mergeByName: true) }
        var seen = Set<String>()
        var replacements = Set<String>()
        var result = primary
        for (index, node) in primary.enumerated() where node.server == host && BridgeAddresses.eligible(node) {
            let key = NodeFingerprint.identityKey(from: node, mergeByName: true)
            guard seen.insert(key).inserted, let matches = candidates[key], matches.count == 1,
                  let other = matches.first, other.server != host, BridgeAddresses.eligible(other),
                  (1...65535).contains(other.port) else { return nil }
            result[index].server = other.server
            result[index].port = other.port
            let fingerprint = NodeFingerprint.make(from: result[index])
            guard fingerprint == NodeFingerprint.make(from: other) else { return nil }
            result[index].nodeFingerprint = fingerprint
            replacements.insert(other.server)
        }
        return replacements.count > 1 ? result : nil
    }

    /// A transient resolver failure should not undo a working split. Require a
    /// successful connection on each host, using credentials still in the feed.
    static func verifiedPreviousSplit(in primary: [ProxyNode], existing: [ProxyNode]) -> [ProxyNode]? {
        let active = existing.filter { !$0.pendingRemoval && $0.missingCount == 0 }
        guard let matched = replacingSharedHost(in: primary, with: active) else { return nil }
        let working = Set(active.filter { $0.lastTestStatus.isUsable }.map(NodeFingerprint.make(from:)))
        let entries = matched.filter(BridgeAddresses.eligible)
        let verifiedHosts = Set(entries.compactMap { node in
            working.contains(NodeFingerprint.make(from: node)) ? node.server : nil
        })
        return entries.allSatisfy { verifiedHosts.contains($0.server) } ? matched : nil
    }
}

@MainActor
final class SubscriptionManager: ObservableObject {
    @Published var updateState: SubscriptionUpdateState = .idle

    private let fetcher: SubscriptionFetcher
    private let logger = AppLogger.shared

    init(fetcher: SubscriptionFetcher = SubscriptionFetcher()) {
        self.fetcher = fetcher
    }

    func detectDateTemplate(for urlString: String) -> DateTemplateDetection {
        SubscriptionDateTemplateDetector.detect(from: urlString)
    }

    func candidateDates(
        offset: Int,
        fallbackDays: Int,
        timeZoneID: String
    ) -> [Date] {
        let timeZone = TimeZone(identifier: timeZoneID) ?? .current
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let base = calendar.startOfDay(for: Date())
        let start = calendar.date(byAdding: .day, value: offset, to: base) ?? base

        var dates: [Date] = []
        for day in 0...max(0, fallbackDays) {
            if let date = calendar.date(byAdding: .day, value: -day, to: start) {
                dates.append(date)
            }
        }
        return dates
    }

    func resolveURL(for subscription: Subscription, date: Date) -> String {
        let timeZone = TimeZone(identifier: subscription.urlDateTimeZoneID) ?? TimeZone(identifier: "Asia/Shanghai")!
        if subscription.urlMode == .dateTemplate, let template = subscription.urlTemplate {
            return SubscriptionDateTemplate(template: template).resolve(date: date, timeZone: timeZone)
        }
        return subscription.resolvedURL ?? subscription.originalURL
    }

    func nextPreviewURL(for subscription: Subscription) -> String {
        // Fixed addresses don't rotate by date — preview is the configured URL itself.
        guard subscription.urlMode == .dateTemplate else {
            return subscription.originalURL
        }
        let timeZone = TimeZone(identifier: subscription.urlDateTimeZoneID) ?? .current
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        // Next update starts from "today + dateOffset" (usually today).
        let target = calendar.date(byAdding: .day, value: subscription.dateOffset, to: Date()) ?? Date()
        return resolveURL(for: subscription, date: target)
    }

    func computeNextUpdateAt(for subscription: Subscription, from date: Date = Date()) -> Date? {
        guard subscription.autoUpdate, subscription.updateInterval != .manual else { return nil }
        let timeZone = TimeZone(identifier: subscription.timeZoneID) ?? .current
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone

        switch subscription.updateInterval {
        case .days, .weeks:
            var components = calendar.dateComponents([.year, .month, .day], from: date)
            components.hour = subscription.updateHour
            components.minute = subscription.updateMinute
            components.second = 0
            let candidate = calendar.date(from: components) ?? date
            if candidate <= date {
                let component: Calendar.Component = subscription.updateInterval.unit == .weeks ? .weekOfYear : .day
                return calendar.date(byAdding: component, value: subscription.updateInterval.count, to: candidate)
            }
            return candidate
        case .hours:
            guard let interval = subscription.updateInterval.seconds else { return nil }
            return date.addingTimeInterval(interval)
        case .manual:
            return nil
        }
    }

    /// Documented backoff after failed updates: 1 → 5 → 30 minutes.
    func scheduleFailureRetry(for subscription: inout Subscription, from date: Date = Date()) {
        subscription.updateFailureCount += 1
        let minutes: TimeInterval = {
            switch subscription.updateFailureCount {
            case 1: return 1
            case 2: return 5
            default: return 30
            }
        }()
        subscription.nextRetryAt = date.addingTimeInterval(minutes * 60)
    }

    func clearFailureRetry(for subscription: inout Subscription) {
        subscription.updateFailureCount = 0
        subscription.nextRetryAt = nil
    }

    func diversifiedEndpoints(for nodes: [ProxyNode], url: String, existing: [ProxyNode],
                              fallbackNodes: [ProxyNode],
                              resolve: ([ProxyNode]) async -> [String: [String]] = BridgeAddresses.resolve) async -> [ProxyNode]? {
        guard !Task.isCancelled, URL(string: url)?.scheme?.lowercased() == "https",
              SubscriptionEndpoints.sharedHost(nodes) != nil else { return nil }
        // Multiple DNS answers for one shared host can all rotate together.
        // Always check the independent entries, including on the first refresh
        // after an older version removed some aliases from the saved list.
        let previous = SubscriptionEndpoints.verifiedPreviousSplit(in: nodes, existing: existing)
        var profiles = previous == nil ? [existing.filter { !$0.pendingRemoval && $0.missingCount == 0 }] : []
        if let response = try? await fetcher.fetchAlternateProfile(urlString: url, fallbackNodes: fallbackNodes),
           SubscriptionPayloadValidator.validateBasic(response.data),
           let parsed = try? await Task.detached(priority: .utility, operation: {
               try SubscriptionContentParser.parse(data: response.data)
           }).value {
            profiles.insert(parsed.validNodes, at: 0)
        }
        for profile in profiles {
            guard let updated = SubscriptionEndpoints.replacingSharedHost(in: nodes, with: profile) else { continue }
            let addresses = await resolve(updated)
            if updated.filter(BridgeAddresses.eligible).allSatisfy({ addresses[$0.server] != nil }) {
                return updated
            }
        }
        if previous != nil, !Task.isCancelled {
            logger.info("订阅备用入口暂时无法验证，沿用上次已连通的多入口配置", category: .subscription)
        } else if !Task.isCancelled {
            logger.info("未匹配到完整可解析的多入口配置，本次使用订阅原始入口", category: .subscription)
        }
        return Task.isCancelled ? nil : previous
    }

    func update(
        _ subscription: Subscription,
        existingNodes: [ProxyNode],
        preserveNodeIDs: Set<UUID> = []
    ) async -> (Subscription, [ProxyNode], SubscriptionUpdateLog) {
        defer { updateState = .idle }
        if subscription.isShareLinksBundle {
            return await updateShareLinksBundle(subscription, existingNodes: existingNodes, preserveNodeIDs: preserveNodeIDs)
        }

        var sub = subscription
        sub.lastAttemptAt = Date()
        updateState = .resolvingURL
        logger.debug("开始更新订阅：\(sub.name)", category: .subscription)

        let dates = candidateDates(
            offset: sub.dateOffset,
            fallbackDays: sub.urlMode == .dateTemplate ? sub.fallbackDays : 0,
            timeZoneID: sub.urlDateTimeZoneID
        )

        let previousNodes = existingNodes.filter { $0.subscriptionID == sub.id }
        let missingNames = Set(previousNodes.lazy.filter {
            !$0.pendingRemoval && $0.missingCount > 0 && subscription.mergeByName == true
        }.map { NodeFingerprint.identityKey(from: $0, mergeByName: true) })
        let recheck = !missingNames.isEmpty || previousNodes.contains {
            !$0.pendingRemoval && SubscriptionNotices.isQuota($0) && $0.lastAvailableAt == nil && !$0.lastTestStatus.isUsable
        }
        var accepted: (parsed: ParseResult, hash: String, notices: SubscriptionNotices)?
        var actualURL: String?
        var httpStatus: Int?
        var usedFallback = false
        var resolvedDateText: String?
        var etag: String?
        var lastModified: String?
        var lastFailureReason: String?

        for (index, date) in dates.enumerated() {
                let resolved = resolveURL(for: sub, date: date)
            updateState = .fetching
            do {
                // Never reuse validators across different dated URLs — otherwise a date
                // change can get a spurious 304 and skip merge entirely.
                let sameURL = sub.lastResolvedURL == resolved
                let useValidators = sameURL && !recheck && SubscriptionEndpoints.sharedHost(previousNodes) == nil
                var response = try await fetcher.fetch(
                    urlString: resolved,
                    etag: useValidators ? sub.etag : nil,
                    lastModified: useValidators ? sub.lastModified : nil,
                    fallbackNodes: existingNodes
                )
                if response.usedTemporaryProxy {
                    logger.info("订阅 \(sub.name) 已通过临时下载通道获取，未切换系统代理", category: .subscription)
                }
                httpStatus = response.statusCode
                if response.notModified {
                    if useValidators {
                        if let userInfo = response.userInfo { sub.providerTraffic = userInfo }
                        sub.lastSuccessAt = Date()
                        sub.lastHTTPStatus = 304
                        sub.lastError = nil
                        sub.statusMessage = "订阅没有变化"
                        sub.nextUpdateAt = computeNextUpdateAt(for: sub)
                        clearFailureRetry(for: &sub)
                        let log = SubscriptionUpdateLog(
                            subscriptionID: sub.id,
                            finishedAt: Date(),
                            requestedURL: resolved,
                            httpStatus: 304,
                            success: true,
                            contentHash: sub.contentHash,
                            resolvedDateText: formatDate(date, timeZoneID: sub.urlDateTimeZoneID)
                        )
                        updateState = .completed
                        return (sub, existingNodes, log)
                    }
                    // URL changed but server still 304'd — refetch without validators.
                    response = try await fetcher.fetch(
                        urlString: resolved,
                        etag: nil,
                        lastModified: nil,
                        fallbackNodes: existingNodes
                    )
                    httpStatus = response.statusCode
                    if response.notModified {
                        lastFailureReason = "日期地址返回 304，已跳过"
                        continue
                    }
                }

                updateState = .validating
                guard SubscriptionPayloadValidator.validateBasic(response.data) else {
                    lastFailureReason = "内容校验失败（可能是空页面或 HTML）"
                    continue
                }

                // Probe parse before accepting.
                updateState = .parsing
                let (parsed, notices) = try await Task.detached(priority: .utility) {
                    var parsed = try SubscriptionContentParser.parse(data: response.data)
                    let notices = SubscriptionNotices(parsed.validNodes)
                    parsed.validNodes.removeAll(where: notices.contains)
                    return (parsed, notices)
                }.value
                guard !parsed.validNodes.isEmpty else {
                    lastFailureReason = "未解析到有效节点"
                    continue
                }

                var effective = parsed
                var hash = CryptoUtil.sha256Hex(response.data)
                if let diversified = await diversifiedEndpoints(for: parsed.validNodes, url: resolved,
                                                                existing: sameURL ? previousNodes : [], fallbackNodes: existingNodes) {
                    effective.validNodes = diversified
                    hash = CryptoUtil.sha256Hex(hash + diversified.map { NodeFingerprint.make(from: $0) }.joined())
                    // Validators only cover the primary body, not the selected ports.
                    response.etag = nil
                    response.lastModified = nil
                    logger.info("订阅 \(sub.name) 已匹配同一订阅的多入口配置", category: .subscription)
                }
                try Task.checkCancellation()
                accepted = (effective, hash, notices)
                actualURL = resolved
                etag = response.etag
                lastModified = response.lastModified
                if let userInfo = response.userInfo { sub.providerTraffic = userInfo }
                usedFallback = index > 0
                resolvedDateText = formatDate(date, timeZoneID: sub.urlDateTimeZoneID)
                sub.lastResolvedDate = date
                break
            } catch {
                if let failure = error as? SubscriptionFetcherError, case .httpError(let code) = failure {
                    httpStatus = code
                }
                lastFailureReason = error.localizedDescription
                logger.debug("候选地址失败 \(resolved)：\(error.localizedDescription)", category: .subscription)
                continue
            }
        }

        guard let (parsed, newHash, notices) = accepted, let actualURL else {
            let detail = lastFailureReason.map { "（\($0)）" } ?? ""
            sub.lastError = "更新失败，仍使用上次成功数据\(detail)"
            sub.lastHTTPStatus = httpStatus
            sub.statusMessage = sub.lastError
            scheduleFailureRetry(for: &sub)
            sub.nextUpdateAt = computeNextUpdateAt(for: sub)
            let log = SubscriptionUpdateLog(
                subscriptionID: sub.id,
                finishedAt: Date(),
                requestedURL: resolveURL(for: sub, date: Date()),
                httpStatus: httpStatus,
                success: false,
                errorMessage: sub.lastError
            )
            updateState = .failed(sub.lastError ?? "失败")
            return (sub, existingNodes, log)
        }

        // Only re-merge an unchanged body if it can actually repair a legacy
        // row. Otherwise each refresh ages unrelated missing nodes again.
        let canRepair = recheck && (previousNodes.contains { !$0.pendingRemoval && notices.replaces($0) }
            || (!missingNames.isEmpty && parsed.validNodes.contains {
                missingNames.contains(NodeFingerprint.identityKey(from: $0, mergeByName: true))
            }))
        if !canRepair, newHash == sub.contentHash {
            // Same body as last time — still refresh resolved URL / message, but no merge work.
            let previousURL = sub.lastResolvedURL
            sub.lastSuccessAt = Date()
            sub.lastError = nil
            sub.resolvedURL = actualURL
            sub.lastResolvedURL = actualURL
            sub.etag = etag
            sub.lastModified = lastModified
            if previousURL != actualURL {
                sub.statusMessage = usedFallback
                    ? "今日订阅尚未发布，沿用 \(resolvedDateText ?? "")（节点内容与上次相同）"
                    : "日期已切换，节点内容与上次相同（无需合并）"
            } else {
                sub.statusMessage = usedFallback
                    ? "今日订阅尚未发布，当前使用：\(resolvedDateText ?? "")（内容未变化）"
                    : "订阅没有变化"
            }
            sub.nextUpdateAt = computeNextUpdateAt(for: sub)
            clearFailureRetry(for: &sub)
            updateState = .completed
            let existingCount = existingNodes.filter { $0.subscriptionID == sub.id }.count
            let log = SubscriptionUpdateLog(
                subscriptionID: sub.id,
                finishedAt: Date(),
                requestedURL: actualURL,
                httpStatus: httpStatus,
                success: true,
                fetchedCount: existingCount,
                contentHash: newHash,
                usedFallbackDate: usedFallback,
                resolvedDateText: resolvedDateText
            )
            return (sub, existingNodes, log)
        }

        do {
            try Task.checkCancellation()

            // Destructive overwrite protection
            let oldForSub = existingNodes.filter { $0.subscriptionID == sub.id }
            if sub.updateMode == .overwrite,
               !oldForSub.isEmpty,
               Double(parsed.validNodes.count) < Double(oldForSub.count) * 0.1 {
                sub.lastError = "订阅节点数量异常下降 \(oldForSub.count) → \(parsed.validNodes.count)，已保留旧节点"
                sub.statusMessage = sub.lastError
                scheduleFailureRetry(for: &sub)
                updateState = .failed(sub.lastError ?? "")
                let log = SubscriptionUpdateLog(
                    subscriptionID: sub.id,
                    finishedAt: Date(),
                    requestedURL: actualURL,
                    httpStatus: httpStatus,
                    success: false,
                    fetchedCount: parsed.validNodes.count,
                    errorMessage: sub.lastError
                )
                return (sub, existingNodes, log)
            }

            updateState = .deduplicating
            let mergeInput = sub
            let normalized = await Task.detached(priority: .utility) {
                parsed.validNodes.map { node -> ProxyNode in
                    var copy = node
                    copy.subscriptionID = mergeInput.id
                    copy.sourceName = mergeInput.name
                    CountryResolver.applyNameHeuristics(to: &copy)
                    copy.nodeFingerprint = NodeFingerprint.make(from: copy)
                    KeychainStore.storeNodeCredentials(&copy)
                    return copy
                }
            }.value

            updateState = .merging
            let oldNodes = previousNodes.filter { !notices.replaces($0) }
            let retired = previousNodes.filter(notices.replaces)
            let otherNodes = existingNodes.filter { $0.subscriptionID != sub.id }
            let incoming = SubscriptionMerger.excludingCleanedNodes(
                normalized, oldNodes: oldNodes,
                suppressedFingerprints: mergeInput.suppressedUnavailableFingerprints
            )
            let plan = await Task.detached(priority: .utility) {
                SubscriptionMerger.buildPlan(
                    mode: mergeInput.updateMode, oldNodes: oldNodes, newNodes: incoming,
                    missingLimit: mergeInput.smartMergeMissingLimit, preserveNodeIDs: preserveNodeIDs,
                    mergeByName: mergeInput.mergeByName == true
                )
            }.value

            let retained = retired.compactMap { node -> ProxyNode? in
                guard node.isFavorite || preserveNodeIDs.contains(node.id) || !(node.note ?? "").isEmpty else { return nil }
                var copy = node
                copy.pendingRemoval = true
                return copy
            }
            let resulting = otherNodes + plan.resultingNodes + retained
            let removed = plan.removedCount + retired.filter { !$0.pendingRemoval }.count
            sub.contentHash = newHash
            sub.etag = etag
            sub.lastModified = lastModified
            sub.resolvedURL = actualURL
            sub.lastResolvedURL = actualURL
            sub.lastSuccessAt = Date()
            sub.lastHTTPStatus = httpStatus
            sub.lastError = nil
            sub.nodeCount = plan.resultingNodes.count
            sub.nextUpdateAt = computeNextUpdateAt(for: sub)
            clearFailureRetry(for: &sub)
            if usedFallback {
                sub.statusMessage = "今日订阅尚未发布，当前使用：\(resolvedDateText ?? "")"
            } else {
                sub.statusMessage =
                    "更新成功 · 新增 \(plan.addedCount) · 更新 \(plan.updatedCount) · 移除 \(removed)"
            }

            let log = SubscriptionUpdateLog(
                subscriptionID: sub.id,
                finishedAt: Date(),
                requestedURL: actualURL,
                httpStatus: httpStatus,
                success: true,
                fetchedCount: parsed.validNodes.count,
                addedCount: plan.addedCount,
                updatedCount: plan.updatedCount,
                removedCount: removed,
                duplicateCount: plan.duplicateCount,
                invalidCount: parsed.invalidCount,
                contentHash: newHash,
                usedFallbackDate: usedFallback,
                resolvedDateText: resolvedDateText
            )

            updateState = .completed
            logger.info(
                "订阅 \(sub.name) 更新成功：+\(plan.addedCount) ~\(plan.updatedCount) -\(removed)",
                category: .subscription
            )
            return (sub, resulting, log)
        } catch {
            sub.lastError = error.localizedDescription
            sub.statusMessage = "更新失败，仍使用上次成功数据"
            scheduleFailureRetry(for: &sub)
            updateState = .failed(error.localizedDescription)
            let log = SubscriptionUpdateLog(
                subscriptionID: sub.id,
                finishedAt: Date(),
                requestedURL: actualURL,
                httpStatus: httpStatus,
                success: false,
                errorMessage: error.localizedDescription
            )
            return (sub, existingNodes, log)
        }
    }

    func importShareLinks(
        _ text: String,
        sourceName: String = "手动导入",
        subscriptionID: UUID? = nil
    ) -> [ProxyNode] {
        let parsed = NodeLinkParser.parseLines(text)
        return SubscriptionMerger.deduplicate(parsed.validNodes).map { node in
            var copy = node
            copy.sourceName = sourceName
            copy.subscriptionID = subscriptionID
            CountryResolver.applyNameHeuristics(to: &copy)
            copy.nodeFingerprint = NodeFingerprint.make(from: copy)
            KeychainStore.storeNodeCredentials(&copy)
            return copy
        }
    }

    private func updateShareLinksBundle(
        _ subscription: Subscription,
        existingNodes: [ProxyNode],
        preserveNodeIDs: Set<UUID>
    ) async -> (Subscription, [ProxyNode], SubscriptionUpdateLog) {
        var sub = subscription
        sub.lastAttemptAt = Date()
        updateState = .parsing
        logger.debug("解析节点分享链接：\(sub.name)", category: .subscription)

        let text = sub.shareLinksText ?? ""
        let parsed = await Task.detached(priority: .utility) { NodeLinkParser.parseLines(text) }.value
        guard !parsed.validNodes.isEmpty else {
            sub.lastError = "未解析到有效节点" + parsed.skippedLinksSummary
            sub.statusMessage = sub.lastError
            scheduleFailureRetry(for: &sub)
            updateState = .failed(sub.lastError ?? "")
            let log = SubscriptionUpdateLog(
                subscriptionID: sub.id,
                requestedURL: "share://links",
                success: false,
                invalidCount: parsed.invalidCount,
                errorMessage: sub.lastError
            )
            return (sub, existingNodes, log)
        }

        let mergeInput = sub
        let imported = await Task.detached(priority: .utility) {
            parsed.validNodes.map { node -> ProxyNode in
                var copy = node
                copy.subscriptionID = mergeInput.id
                copy.sourceName = mergeInput.name
                CountryResolver.applyNameHeuristics(to: &copy)
                copy.nodeFingerprint = NodeFingerprint.make(from: copy)
                KeychainStore.storeNodeCredentials(&copy)
                return copy
            }
        }.value

        updateState = .merging
        let others = existingNodes.filter { $0.subscriptionID != sub.id }
        let oldForSub = existingNodes.filter { $0.subscriptionID == sub.id }
        let incoming = SubscriptionMerger.excludingCleanedNodes(
            imported, oldNodes: oldForSub,
            suppressedFingerprints: mergeInput.suppressedUnavailableFingerprints
        )
        let plan = await Task.detached(priority: .utility) {
            SubscriptionMerger.buildPlan(
                mode: mergeInput.updateMode, oldNodes: oldForSub, newNodes: incoming,
                missingLimit: mergeInput.smartMergeMissingLimit, preserveNodeIDs: preserveNodeIDs,
                mergeByName: mergeInput.mergeByName == true
            )
        }.value
        let merged = others + plan.resultingNodes
        let kept = plan.resultingNodes.filter { !$0.pendingRemoval }.count
        sub.nodeCount = kept
        sub.lastSuccessAt = Date()
        sub.lastError = nil
        clearFailureRetry(for: &sub)
        sub.lastHTTPStatus = nil
        // 文案跟实际入库数对齐，避免「已导入 153」但列表为 0（例如被清理指纹全部压制）。
        if kept == 0 {
            sub.statusMessage = "解析到 \(parsed.validNodes.count) 个链接，当前无节点" + parsed.skippedLinksSummary
        } else if kept == parsed.validNodes.count {
            sub.statusMessage = "已导入 \(kept) 个分享节点" + parsed.skippedLinksSummary
        } else {
            sub.statusMessage = "已导入 \(kept) 个分享节点（解析 \(parsed.validNodes.count)）" + parsed.skippedLinksSummary
        }
        sub.contentHash = String(text.hashValue)
        sub.nextUpdateAt = nil
        sub.autoUpdate = false

        let log = SubscriptionUpdateLog(
            subscriptionID: sub.id,
            finishedAt: Date(),
            requestedURL: "share://links",
            success: true,
            fetchedCount: parsed.validNodes.count,
            addedCount: plan.addedCount,
            updatedCount: plan.updatedCount,
            removedCount: plan.removedCount,
            duplicateCount: plan.duplicateCount,
            invalidCount: parsed.invalidCount,
            contentHash: sub.contentHash
        )
        updateState = .completed
        return (sub, merged, log)
    }

    private func formatDate(_ date: Date, timeZoneID: String) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(identifier: timeZoneID) ?? .current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}
