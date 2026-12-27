import Foundation

struct SubscriptionMergePlan: Sendable {
    var resultingNodes: [ProxyNode]
    var addedCount: Int
    var updatedCount: Int
    var removedCount: Int
    var duplicateCount: Int
}

enum SubscriptionMerger {
    /// Merge counters include unchanged matches; compare the committed node content for prompts.
    static func hasNodeChanges(before: [ProxyNode], after: [ProxyNode]) -> Bool {
        guard before.count == after.count else { return true }
        let previous = Dictionary(uniqueKeysWithValues: before.map { ($0.id, $0) })
        return after.contains { node in
            guard let old = previous[node.id] else { return true }
            return old.name != node.name || old.pendingRemoval != node.pendingRemoval
                || fingerprint(of: old) != fingerprint(of: node)
        }
    }

    /// Fields that may change during an in-flight refresh (tests, probes) without
    /// rejecting the downloaded merge.
    private struct RefreshBaseline: Equatable {
        var node: ProxyNode
    }

    private static func refreshBaseline(_ node: ProxyNode) -> RefreshBaseline {
        var copy = node
        copy.lastLatency = nil
        copy.lastAvailableAt = nil
        copy.unavailableSince = nil
        copy.lastTestDate = nil
        copy.lastTestStatus = .untested
        copy.lastTestErrorMessage = nil
        copy.lastAppProbeOkCount = nil
        copy.lastAppProbeLatency = nil
        copy.lastAppProbeDate = nil
        copy.lastAppProbePassedIDs = nil
        copy.appProbeLatencies = nil
        copy.independentProbes = nil
        copy.appProbeHistory = nil
        copy.countryCode = nil
        copy.countryName = nil
        copy.exitMetadata = nil
        copy.pendingConfigUpdate = false
        return RefreshBaseline(node: copy)
    }

    /// Commit only the downloaded subscription. Concurrent edits to its nodes
    /// reject the stale proposal; edits and additions in other subscriptions survive.
    static func commitRefresh(subscriptionID: UUID, baseline: [ProxyNode],
                              proposed: [ProxyNode], current: [ProxyNode],
                              preserveNodeIDs: Set<UUID> = []) -> [ProxyNode]? {
        let currentSource = current.filter { $0.subscriptionID == subscriptionID }
        guard refreshBaselinesEqual(baseline, currentSource) else { return nil }
        let currentByID = Dictionary(uniqueKeysWithValues: currentSource.map { ($0.id, $0) })
        let baselineByID = Dictionary(uniqueKeysWithValues: baseline.map { ($0.id, $0) })
        var committed = proposed.filter { $0.subscriptionID == subscriptionID }.map { node in
            var copy = node
            if let latest = currentByID[node.id], fingerprint(of: latest) == fingerprint(of: copy) {
                copy.lastLatency = latest.lastLatency
                copy.lastTestDate = latest.lastTestDate
                copy.lastTestStatus = latest.lastTestStatus
                copy.lastTestErrorMessage = latest.lastTestErrorMessage
                copy.lastAvailableAt = latest.lastAvailableAt
                copy.unavailableSince = latest.unavailableSince
                copy.lastAppProbeOkCount = latest.lastAppProbeOkCount
                copy.lastAppProbeLatency = latest.lastAppProbeLatency
                copy.lastAppProbeDate = latest.lastAppProbeDate
                copy.lastAppProbePassedIDs = latest.lastAppProbePassedIDs
                copy.appProbeLatencies = latest.appProbeLatencies
                copy.independentProbes = latest.independentProbes
                copy.appProbeHistory = latest.appProbeHistory
                copy.exitMetadata = latest.exitMetadata
                copy.pendingConfigUpdate = latest.pendingConfigUpdate
                if latest.countryCode != baselineByID[node.id]?.countryCode { copy.countryCode = latest.countryCode }
                if latest.countryName != baselineByID[node.id]?.countryName { copy.countryName = latest.countryName }
            }
            return copy
        }
        let committedIDs = Set(committed.map(\.id))
        for node in currentSource where preserveNodeIDs.contains(node.id) && !committedIDs.contains(node.id) {
            var copy = node
            copy.pendingRemoval = true
            committed.append(copy)
        }
        return current.filter { $0.subscriptionID != subscriptionID } + committed
    }

    private static func refreshBaselinesEqual(_ lhs: [ProxyNode], _ rhs: [ProxyNode]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        let map = Dictionary(uniqueKeysWithValues: lhs.map { ($0.id, refreshBaseline($0)) })
        for node in rhs {
            guard let expected = map[node.id], expected == refreshBaseline(node) else { return false }
        }
        return true
    }

    /// Drop fingerprints already removed by unavailable-node cleanup, unless that node is still
    /// in the local library (then keep it so the merge can update it instead of treating it as missing).
    static func excludingCleanedNodes(
        _ newNodes: [ProxyNode],
        oldNodes: [ProxyNode],
        suppressedFingerprints: [String]?
    ) -> [ProxyNode] {
        guard let suppressedFingerprints, !suppressedFingerprints.isEmpty else { return newNodes }
        let blocked = Set(suppressedFingerprints)
        let kept = Set(oldNodes.map { $0.nodeFingerprint ?? NodeFingerprint.make(from: $0) })
        return newNodes.filter { node in
            let fp = node.nodeFingerprint ?? NodeFingerprint.make(from: node)
            return kept.contains(fp) || !blocked.contains(fp)
        }
    }

    static func buildPlan(
        mode: SubscriptionUpdateMode,
        oldNodes: [ProxyNode],
        newNodes: [ProxyNode],
        missingLimit: Int,
        preserveNodeIDs: Set<UUID> = [],
        mergeByName: Bool = false
    ) -> SubscriptionMergePlan {
        let dedupedNew = deduplicate(newNodes, mergeByName: mergeByName)
        let duplicateCount = max(0, newNodes.count - dedupedNew.count)

        switch mode {
        case .overwrite:
            return overwrite(
                oldNodes: oldNodes,
                newNodes: dedupedNew,
                duplicateCount: duplicateCount,
                preserveNodeIDs: preserveNodeIDs,
                mergeByName: mergeByName
            )
        case .merge:
            return merge(
                oldNodes: oldNodes,
                newNodes: dedupedNew,
                duplicateCount: duplicateCount,
                preserveNodeIDs: preserveNodeIDs,
                mergeByName: mergeByName
            )
        case .smartMerge:
            return smartMerge(
                oldNodes: oldNodes,
                newNodes: dedupedNew,
                duplicateCount: duplicateCount,
                missingLimit: missingLimit,
                preserveNodeIDs: preserveNodeIDs,
                mergeByName: mergeByName
            )
        }
    }

    /// A provider can publish several names for one dial address. Keep the
    /// real fingerprint for connection changes and scope only the merge key.
    static func mergeKey(for node: ProxyNode, mergeByName: Bool) -> String {
        let fp = fingerprint(of: node)
        guard mergeByName else { return fp }
        return fp + "|" + identityKey(of: node, mergeByName: true)
    }

    static func deduplicate(_ nodes: [ProxyNode], mergeByName: Bool = false) -> [ProxyNode] {
        var seen: Set<String> = []
        var result: [ProxyNode] = []
        for var node in nodes {
            node.nodeFingerprint = fingerprint(of: node)
            guard seen.insert(mergeKey(for: node, mergeByName: mergeByName)).inserted else { continue }
            result.append(node)
        }
        return result
    }

    private static func fingerprint(of node: ProxyNode) -> String {
        node.nodeFingerprint ?? NodeFingerprint.make(from: node)
    }

    private static func identityKey(of node: ProxyNode, mergeByName: Bool) -> String {
        NodeFingerprint.identityKey(from: node, mergeByName: mergeByName)
    }

    private struct MergeMaps {
        var byKey: [String: ProxyNode] = [:]
        var identityToKey: [String: String] = [:]
    }

    private static func seedMaps(from oldNodes: [ProxyNode], mergeByName: Bool) -> MergeMaps {
        var maps = MergeMaps()
        for node in oldNodes {
            store(node, maps: &maps, mergeByName: mergeByName)
        }
        return maps
    }

    private static func resolveOld(
        for incoming: ProxyNode,
        maps: inout MergeMaps,
        preserveNodeIDs: Set<UUID>,
        mergeByName: Bool
    ) -> ProxyNode? {
        if let old = maps.byKey[mergeKey(for: incoming, mergeByName: mergeByName)] {
            return old
        }
        let identity = identityKey(of: incoming, mergeByName: mergeByName)
        let named = maps.byKey.values.filter { identityKey(of: $0, mergeByName: mergeByName) == identity }
        return named.first { preserveNodeIDs.contains($0.id) }
            ?? named.first { $0.isFavorite }
            ?? named.first { maps.identityToKey[identity] == mergeKey(for: $0, mergeByName: mergeByName) }
    }

    /// Older server/port copies of a name that this update replaced. Absent names stay for the missing limit.
    private static func dropSupersededCopies(_ maps: inout MergeMaps, claimed: Set<String>, mergeByName: Bool) -> Int {
        let stale = maps.byKey.compactMap { key, old -> String? in
            let identity = identityKey(of: old, mergeByName: mergeByName)
            guard claimed.contains(identity),
                  let owner = maps.identityToKey[identity], owner != key else { return nil }
            return key
        }
        for key in stale { maps.byKey.removeValue(forKey: key) }
        return stale.count
    }

    private static func store(_ node: ProxyNode, maps: inout MergeMaps, mergeByName: Bool) {
        let key = mergeKey(for: node, mergeByName: mergeByName)
        var copy = node
        copy.nodeFingerprint = fingerprint(of: node)
        maps.byKey[key] = copy
        maps.identityToKey[identityKey(of: copy, mergeByName: mergeByName)] = key
    }

    private static func overwrite(
        oldNodes: [ProxyNode],
        newNodes: [ProxyNode],
        duplicateCount: Int,
        preserveNodeIDs: Set<UUID>,
        mergeByName: Bool
    ) -> SubscriptionMergePlan {
        var maps = seedMaps(from: oldNodes, mergeByName: mergeByName)

        var added = 0
        var updated = 0

        for incoming in newNodes {
            if let old = resolveOld(for: incoming, maps: &maps, preserveNodeIDs: preserveNodeIDs, mergeByName: mergeByName) {
                var merged = preserveUserMetadata(from: old, onto: incoming)
                merged.pendingRemoval = false
                merged.missingCount = 0
                maps.byKey.removeValue(forKey: mergeKey(for: old, mergeByName: mergeByName))
                store(merged, maps: &maps, mergeByName: mergeByName)
                updated += 1
            } else {
                var copy = incoming
                copy.missingCount = 0
                copy.pendingRemoval = false
                store(copy, maps: &maps, mergeByName: mergeByName)
                added += 1
            }
        }

        let mergedKeys = Set(newNodes.map { mergeKey(for: $0, mergeByName: mergeByName) })
        for (key, old) in maps.byKey where !mergedKeys.contains(key) {
            if preserveNodeIDs.contains(old.id) {
                var copy = old
                copy.pendingRemoval = true
                maps.byKey[key] = copy
            } else {
                maps.byKey.removeValue(forKey: key)
            }
        }

        let resulting = Array(maps.byKey.values)
        let removed = max(0, oldNodes.count - updated - (resulting.count - added))
        return SubscriptionMergePlan(
            resultingNodes: resulting,
            addedCount: added,
            updatedCount: updated,
            removedCount: removed,
            duplicateCount: duplicateCount
        )
    }

    private static func merge(
        oldNodes: [ProxyNode],
        newNodes: [ProxyNode],
        duplicateCount: Int,
        preserveNodeIDs: Set<UUID>,
        mergeByName: Bool
    ) -> SubscriptionMergePlan {
        var maps = seedMaps(from: oldNodes, mergeByName: mergeByName)

        var added = 0
        var updated = 0

        for incoming in newNodes {
            if let old = resolveOld(for: incoming, maps: &maps, preserveNodeIDs: preserveNodeIDs, mergeByName: mergeByName) {
                var merged = preserveUserMetadata(from: old, onto: incoming)
                merged.pendingRemoval = false
                merged.missingCount = 0
                maps.byKey.removeValue(forKey: mergeKey(for: old, mergeByName: mergeByName))
                store(merged, maps: &maps, mergeByName: mergeByName)
                updated += 1
            } else {
                store(incoming, maps: &maps, mergeByName: mergeByName)
                added += 1
            }
        }

        let removed = dropSupersededCopies(&maps, claimed: Set(newNodes.map { identityKey(of: $0, mergeByName: mergeByName) }), mergeByName: mergeByName)
        return SubscriptionMergePlan(
            resultingNodes: Array(maps.byKey.values),
            addedCount: added,
            updatedCount: updated,
            removedCount: removed,
            duplicateCount: duplicateCount
        )
    }

    private static func smartMerge(
        oldNodes: [ProxyNode],
        newNodes: [ProxyNode],
        duplicateCount: Int,
        missingLimit: Int,
        preserveNodeIDs: Set<UUID>,
        mergeByName: Bool
    ) -> SubscriptionMergePlan {
        var maps = seedMaps(from: oldNodes, mergeByName: mergeByName)

        let newKeys = Set(newNodes.map { mergeKey(for: $0, mergeByName: mergeByName) })
        var added = 0
        var updated = 0
        var removed = 0

        for incoming in newNodes {
            if let old = resolveOld(for: incoming, maps: &maps, preserveNodeIDs: preserveNodeIDs, mergeByName: mergeByName) {
                var merged = preserveUserMetadata(from: old, onto: incoming)
                merged.missingCount = 0
                merged.pendingRemoval = false
                maps.byKey.removeValue(forKey: mergeKey(for: old, mergeByName: mergeByName))
                store(merged, maps: &maps, mergeByName: mergeByName)
                updated += 1
            } else {
                var copy = incoming
                copy.missingCount = 0
                store(copy, maps: &maps, mergeByName: mergeByName)
                added += 1
            }
        }

        removed += dropSupersededCopies(&maps, claimed: Set(newNodes.map { identityKey(of: $0, mergeByName: mergeByName) }), mergeByName: mergeByName)
        for (key, old) in maps.byKey where !newKeys.contains(key) {
            var copy = old
            copy.missingCount += 1
            if copy.missingCount >= missingLimit {
                copy.pendingRemoval = true
                removed += 1
                if copy.isFavorite || preserveNodeIDs.contains(copy.id) {
                    maps.byKey[key] = copy
                } else {
                    maps.byKey.removeValue(forKey: key)
                    maps.identityToKey.removeValue(forKey: identityKey(of: copy, mergeByName: mergeByName))
                }
            } else {
                maps.byKey[key] = copy
            }
        }

        return SubscriptionMergePlan(
            resultingNodes: Array(maps.byKey.values),
            addedCount: added,
            updatedCount: updated,
            removedCount: removed,
            duplicateCount: duplicateCount
        )
    }

    private static func preserveUserMetadata(from old: ProxyNode, onto incoming: ProxyNode) -> ProxyNode {
        let replaceCredentials = [ProxyProtocolType.anytls, .masque, .tuic, .wireguard, .socks5, .http].contains(incoming.protocolType)
        var node = ProxyNode(
            id: old.id,
            name: incoming.name,
            protocolType: incoming.protocolType,
            server: incoming.server,
            port: incoming.port,
            credentialKey: replaceCredentials ? incoming.credentialKey : old.credentialKey ?? incoming.credentialKey,
            uuid: incoming.uuid ?? old.uuid,
            password: replaceCredentials ? incoming.password : incoming.password ?? old.password,
            username: incoming.username,
            masqueHeaders: incoming.masqueHeaders,
            masqueRemoteDNS: incoming.masqueRemoteDNS,
            tuicOptions: incoming.tuicOptions,
            hysteria2Options: incoming.hysteria2Options,
            wireGuardOptions: incoming.wireGuardOptions,
            httpHeaders: incoming.httpHeaders,
            method: incoming.method ?? old.method,
            alterId: incoming.alterId ?? old.alterId,
            flow: incoming.flow ?? old.flow,
            encryption: incoming.encryption ?? old.encryption,
            transport: incoming.transport,
            security: incoming.security,
            sni: incoming.sni,
            host: incoming.host,
            path: incoming.path,
            serviceName: incoming.serviceName,
            publicKey: incoming.publicKey ?? old.publicKey,
            shortID: incoming.shortID ?? old.shortID,
            fingerprint: incoming.fingerprint,
            spiderX: incoming.spiderX,
            alpn: incoming.alpn,
            allowInsecure: incoming.allowInsecure,
            pinnedCertSHA256: incoming.pinnedCertSHA256,
            finalMaskJSON: incoming.finalMaskJSON ?? old.finalMaskJSON,
            countryCode: incoming.countryCode ?? old.countryCode,
            countryName: incoming.countryName ?? old.countryName,
            city: incoming.city ?? old.city,
            subscriptionID: incoming.subscriptionID ?? old.subscriptionID,
            sourceName: incoming.sourceName ?? old.sourceName,
            nodeFingerprint: fingerprint(of: incoming),
            lastLatency: old.lastLatency,
            lastAvailableAt: old.lastAvailableAt,
            unavailableSince: old.unavailableSince,
            lastTestDate: old.lastTestDate,
            lastTestStatus: old.lastTestStatus,
            lastAppProbeOkCount: old.lastAppProbeOkCount,
            lastAppProbeLatency: old.lastAppProbeLatency,
            lastAppProbeDate: old.lastAppProbeDate,
            enabled: old.enabled,
            isFavorite: old.isFavorite,
            missingCount: 0,
            pendingRemoval: false,
            pendingConfigUpdate: old.pendingConfigUpdate,
            note: old.note
        )
        if fingerprint(of: old) == fingerprint(of: incoming) {
            node.lastTestErrorMessage = old.lastTestErrorMessage
            node.lastAppProbePassedIDs = old.lastAppProbePassedIDs
            node.appProbeLatencies = old.appProbeLatencies
            node.independentProbes = old.independentProbes
            node.appProbeHistory = old.appProbeHistory
            node.exitMetadata = old.exitMetadata
        } else {
            node.lastLatency = nil
            node.lastTestDate = nil
            node.lastAvailableAt = nil
            node.unavailableSince = nil
            node.lastTestStatus = .untested
            node.lastAppProbeOkCount = nil
            node.lastAppProbeLatency = nil
            node.lastAppProbeDate = nil
        }
        return node
    }
}
