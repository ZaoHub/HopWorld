#!/usr/bin/env python3
"""Exercise independent ranking maintenance with in-memory subscriptions and a fake probe core."""
import subprocess
import tempfile
from pathlib import Path

from check_app_probe_batches import app, declaration, root

routes = (root / "HopWorld/Services/ApplicationProxy/ApplicationNodeRoutes.swift").read_text()
node = (root / "HopWorld/Models/ProxyNode.swift").read_text()

fixture = r'''
import Foundation

struct ProxyApplication: Equatable {
    let path: String
    var name: String { path }
}
struct AppProbeTarget: Equatable {
    let id: String
    static let claude = Self(id: "Claude")
}
enum HealthApplication {
    case claude
    func matches(_ app: ProxyApplication) -> Bool { app.path == AppProbeTarget.claude.id }
}
struct Exit {
    var measuredIPCountryCode: String? = "US"
    func fillMissingExit(on node: inout ProxyNode) { node.exitMetadata = self }
}
enum ClaudeRegionPolicy { static func allowsExit(_ exit: Exit?) -> Bool { exit != nil } }
struct Subscription {
    let id = UUID()
    var isEnabled = true
    var lastSuccessAt: Date?
}
struct ProxyNode {
    let id = UUID()
    let subscriptionID: UUID?
    var enabled = true, isFavorite = false, pendingRemoval = false, usable = true
    var exitMetadata: Exit? = Exit()
    var fingerprint = "initial"
    var lastTestDate: Date?
    var lastAppProbeDate: Date?
    var lastAppProbePassedIDs: Set<String>?
    var appProbeLatencies: [String: Int]?
    var independentProbes: [String: IndependentProbe]?
__PROBES__
}
enum NodeFingerprint { static func make(from node: ProxyNode) -> String { node.fingerprint } }
struct AppSettings {
    enum Mode { case applications, all }
    enum Preference { case all, favoritesOnly }
    var connectionCaptureMode = Mode.applications
    var favoritePreference = Preference.all
    var proxyApplications = [ProxyApplication(path: "Weather"), ProxyApplication(path: "Notes")]
    var automaticAppProbeTargets = [AppProbeTarget(id: "Weather"), AppProbeTarget(id: "Notes")]
    var applicationNodePolicies: [String: ApplicationNodePolicy]? =
        ["Weather": .init(selection: .automatic, included: ["US"])]
    var scheduledTestEnabled = true, autoAppProbeUsableNodes = true
    var scheduledTestSubscriptionRaw = "all"
    var testResultTTLMinutes = 5, appProbeTimeoutSeconds = 3
    func allowsAutoSelectSpeed(_ node: ProxyNode) -> Bool { node.usable }
    func allowsAutoSelectCountry(of node: ProxyNode) -> Bool { true }
    func isTemporarilyBlocked(_ id: UUID) -> Bool { false }
}
__POLICY__

enum ProbeLoadBudget {
    static func plan(requestedConcurrency: Int) -> (batchSize: Int, concurrency: Int) {
        (2, requestedConcurrency)
    }
}
@MainActor final class TestManager {
    enum Phase { case idle, paused }
    enum ExitPolicy { case missing }
    struct Summary {
        let testedIDs: Set<String>
        let latencies: [String: Int]
        var measuredAt: Date?
        var exit: Exit?
    }
    var isTesting = false, isProbingApps = false, startupFailure = false
    var phase = Phase.idle
    var calls: [UUID] = []
    var beforeReturn: (() -> Void)?
    func measureAppProbes(for nodes: [ProxyNode], timeout: TimeInterval, targets: [AppProbeTarget],
                          exitPolicy: ExitPolicy, concurrency: Int) async -> [UUID: Summary] {
        precondition(targets.map(\.id) == ["Weather"], "a ranking refresh must only probe its requested target")
        precondition(nodes.count <= 2)
        calls += nodes.map(\.id)
        beforeReturn?()
        if startupFailure { return [:] }
        return Dictionary(uniqueKeysWithValues: nodes.map {
            ($0.id, Summary(testedIDs: ["Weather"], latencies: ["Weather": 25]))
        })
    }
}

@MainActor final class AppState {
    // No connection-control API is available to the extracted ranking code.
    struct Connection { let currentNodeID = UUID() }
    struct Batch { var isRunning = false }
    struct Router { var probeRunning = false }
    let connection = Connection()
    let testManager = TestManager()
    var settings = AppSettings(), appProbeBatch = Batch(), softwareRouter = Router()
    var isTerminating = false, isClearingAutoSelectResults = false, networkAvailable = true, isLibraryReady = true
    var subscriptionRefreshInProgress = false, isRefreshingAllSubscriptions = false
    var scheduledTestRunning = false, softwareRouteMaintenanceRunning = false
    var automaticAppProbeTask: Task<Void, Never>?, rankingTask: Task<Void, Never>?
    var refreshingApplicationPaths = Set<String>(), rankingSubscriptions = Set<UUID>()
    var rankingRetryAfter = Date.distantPast
    var autoSelectResultsGeneration = 0
    var subscriptions = [Subscription(), Subscription(), Subscription(isEnabled: false)]
    var nodes = [ProxyNode]()
    var statusBanner: String?
    var checks: [Bool] = []
    func requireInternet(userInitiated: Bool) async -> Bool { checks.append(userInitiated); return true }
    func persist() {}
    func maintain(at now: Date) { maintainApplicationRankings(now: now) }
    func ranking(at now: Date) -> ApplicationNodeRanking {
        applicationRanking(for: settings.proxyApplications[0], policy: settings.applicationPolicy("Weather"), now: now)
    }
__STATE__
}

@main @MainActor struct Check {
    static func main() async {
        let now = Date().addingTimeInterval(-1)
        let app = AppState()
        let active = app.connection.currentNodeID
        app.settings.scheduledTestSubscriptionRaw = "subscription:" + app.subscriptions[0].id.uuidString
        app.subscriptions[0].lastSuccessAt = now.addingTimeInterval(-10)
        app.subscriptions[1].lastSuccessAt = now
        app.subscriptions[2].lastSuccessAt = now.addingTimeInterval(1)
        func sample(_ group: Int, age: TimeInterval? = nil) -> ProxyNode {
            var node = ProxyNode(subscriptionID: app.subscriptions[group].id)
            if let age {
                node.lastAppProbeDate = now.addingTimeInterval(-age)
                node.lastAppProbePassedIDs = ["Weather", "Notes"]
                node.appProbeLatencies = ["Weather": 80, "Notes": 90]
            }
            return node
        }
        let fresh = sample(0, age: 10), expiring = sample(0, age: 240)
        let expired = sample(1, age: 300), missing = sample(1)
        var wrongRegion = sample(1), unusable = sample(0)
        wrongRegion.exitMetadata = Exit(measuredIPCountryCode: "JP")
        unusable.usable = false
        app.nodes = [fresh, expiring, expired, missing, sample(2), wrongRegion, unusable]
        let before = app.ranking(at: now)
        precondition(before.lastSync == now && before.lastTest == fresh.lastAppProbeDate)
        precondition(before.pendingCount == 2 && Set(before.candidates.map(\.id)) == [fresh.id, expiring.id])

        app.testManager.phase = .paused
        app.maintain(at: now)
        precondition(app.rankingTask == nil && !app.ranking(at: now).canRefresh)
        app.testManager.phase = .idle
        app.testManager.beforeReturn = { [unowned app] in
            let ranking = app.ranking(at: Date())
            precondition(ranking.refreshing && !ranking.canRefresh)
            precondition(ranking.candidates.contains { $0.id == expiring.id }, "still-valid backup lost during probe")
        }
        app.maintain(at: now)
        app.maintain(at: now)
        await app.rankingTask?.value
        precondition(app.testManager.calls == [expiring.id, expired.id, missing.id], "wrong scope or duplicate work")
        precondition(app.checks == [false] && app.connection.currentNodeID == active)
        let after = app.ranking(at: Date())
        precondition(!after.refreshing && after.canRefresh && after.pendingCount == 0 && after.candidates.count == 4)
        precondition(app.nodes[2].independentProbe(for: "Notes")?.date == expired.lastAppProbeDate)

        app.testManager.beforeReturn = nil
        app.testManager.calls.removeAll()
        app.settings.autoAppProbeUsableNodes = false
        app.maintain(at: now.addingTimeInterval(600))
        precondition(app.rankingTask == nil)
        app.refreshApplicationRanking(for: app.settings.proxyApplications[0], policy: app.settings.applicationPolicy("Weather"))
        await app.rankingTask?.value
        precondition(app.checks == [false, true] && app.testManager.calls == [fresh.id, expiring.id, expired.id, missing.id])
        precondition(!app.settings.autoAppProbeUsableNodes && app.connection.currentNodeID == active)

        app.settings.autoAppProbeUsableNodes = true
        app.settings.scheduledTestEnabled = false
        app.nodes = [sample(0), sample(1)]
        app.testManager.calls.removeAll()
        app.maintain(at: now)
        precondition(app.rankingTask == nil)
        app.rankingSubscriptions.insert(app.subscriptions[1].id)
        app.maintain(at: now)
        await app.rankingTask?.value
        precondition(app.testManager.calls == [app.nodes[1].id], "a subscription-only request must stay scoped")

        for change in ["config", "speed", "target", "disabled", "generation", "newer"] {
            let state = AppState()
            state.nodes = [ProxyNode(subscriptionID: state.subscriptions[0].id)]
            state.testManager.beforeReturn = { [unowned state] in
                switch change {
                case "config": state.nodes[0].fingerprint = "changed"
                case "speed": state.nodes[0].lastTestDate = Date()
                case "target": state.settings.automaticAppProbeTargets.removeAll()
                case "disabled": state.subscriptions[0].isEnabled = false
                case "generation": state.autoSelectResultsGeneration += 1
                default: state.nodes[0].recordIndependentProbe(for: "Weather", latency: 9, at: Date().addingTimeInterval(1))
                }
            }
            state.maintain(at: now)
            await state.rankingTask?.value
            precondition(state.testManager.calls.count == 1 && state.refreshingApplicationPaths.isEmpty)
            let result = state.nodes[0].independentProbe(for: "Weather")
            precondition(change == "newer" ? result?.latency == 9 : result == nil, "stale write after " + change)
        }
        let failed = AppState()
        failed.nodes = [ProxyNode(subscriptionID: nil)]
        failed.testManager.startupFailure = true
        failed.maintain(at: now)
        await failed.rankingTask?.value
        failed.maintain(at: Date())
        precondition(failed.testManager.calls.count == 1 && failed.rankingTask == nil)
        precondition(failed.nodes[0].independentProbe(for: "Weather") == nil, "startup failure is not an app failure")
        print("Independent ranking checks passed")
    }
}
'''

fixture = fixture.replace("__PROBES__", "\n".join(declaration(node, name) for name in [
    "struct IndependentProbe:", "mutating func recordIndependentProbe(", "func independentProbe(",
]))
fixture = fixture.replace("__POLICY__", "\n".join(declaration(routes, name, "") for name in [
    "struct ApplicationNodePolicy:", "extension ProxyNode.IndependentProbe", "struct ApplicationNodeRanking",
    "struct ApplicationRankingPlan", "extension AppSettings",
]))
fixture = fixture.replace("__STATE__", "\n".join(declaration(app, name) for name in [
    "func subscription(for", "func nodeSubscriptionEnabled(", "private var rankingWorkAllowed:",
    "func applicationRanking(", "private struct RankingRequest", "func refreshApplicationRanking(",
    "private func maintainApplicationRankings(", "private func startRankingWork(", "private func runRankingProbes(",
]))

if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="hopworld-rankings-") as directory:
        source = Path(directory) / "Check.swift"
        binary = Path(directory) / "check"
        source.write_text(fixture)
        subprocess.run(["xcrun", "swiftc", "-parse-as-library", str(source), "-o", str(binary)], check=True)
        subprocess.run([str(binary)], check=True)
