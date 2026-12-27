import Darwin
import Foundation

/// Independent of IP observations. Never use a fixed position as evidence for a route.
struct FixedLocationPosition: Codable, Equatable {
    static let capability = "location.fixed.v2"
    static let browserIDs = ["com.apple.Safari", "com.google.Chrome", "com.microsoft.edgemac",
                             "com.brave.Browser", "org.chromium.Chromium"]
    let latitude: Double
    let longitude: Double
    var valid: Bool { (-90...90).contains(latitude) && (-180...180).contains(longitude) }

    init?(latitude: String, longitude: String) {
        guard let lat = Double(latitude.trimmingCharacters(in: .whitespacesAndNewlines)),
              let lon = Double(longitude.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        self.latitude = lat
        self.longitude = lon
        guard valid else { return nil }
    }
}

/// Only the local picker sees installed paths. The plugin receives a supported browser ID or "mac".
enum FixedLocationScope: Hashable {
    case mac
    case browser(String)
    case application(path: String, name: String)

    init(_ app: ApplicationPickerEntry, browserPaths: [String: String]) {
        let id = app.bundleIdentifier
        if FixedLocationPosition.browserIDs.contains(id), browserPaths[id] == app.id {
            self = .browser(id)
        } else {
            self = .application(path: app.id, name: app.name)
        }
    }

    var pluginIdentifier: String {
        if case .browser(let id) = self { return id }
        return "mac"
    }

    var isInstalled: Bool {
        guard case .application(let path, _) = self else { return true }
        return FileManager.default.fileExists(atPath: path)
    }
}

/// The whole-Mac shortcut is exclusive. Bulk edits operate on visible applications only.
struct FixedLocationSelection: Hashable {
    private(set) var items: Set<FixedLocationScope> = [.mac]
    var isSystemOnly: Bool { items.contains(.mac) }
    var usesMac: Bool { items.contains { $0.pluginIdentifier == "mac" } }
    var browserIDs: Set<String> { Set(items.map(\.pluginIdentifier)).subtracting(["mac"]) }

    static func browser(_ id: String) -> Self {
        Self(items: [.browser(id)])
    }

    /// Losing the last selected app must never turn an app edit into a Mac edit.
    func available(browserIDs installed: Set<String>) -> Self {
        Self(items: items.filter { scope in
            if case .browser(let id) = scope { return installed.contains(id) }
            return scope.isInstalled
        })
    }

    mutating func retainPickerEntries(_ available: Set<FixedLocationScope>) {
        if !isSystemOnly { items.formIntersection(available) }
    }

    mutating func removeBrowser(_ id: String) {
        guard items.remove(.browser(id)) != nil else { return }
        if items.isEmpty { self = Self() }
    }

    /// Mixed selections already include an explicit Mac target. When the browser
    /// switch is off, leave stored overrides untouched. Never silently broaden a
    /// browser-only selection to the entire Mac.
    func targets(browserEnabled: Bool) -> Self {
        guard usesMac, !browserEnabled else { return self }
        return Self(items: items.filter { $0.pluginIdentifier == "mac" })
    }

    mutating func toggle(_ scope: FixedLocationScope) {
        if scope == .mac {
            items = isSystemOnly ? [] : [.mac]
        } else {
            invert([scope])
        }
    }

    mutating func selectAll(_ visible: Set<FixedLocationScope>) {
        let apps = visible.subtracting([.mac])
        guard !apps.isEmpty else { return }
        items.remove(.mac)
        items.formUnion(apps)
    }

    mutating func invert(_ visible: Set<FixedLocationScope>) {
        let apps = visible.subtracting([.mac])
        guard !apps.isEmpty else { return }
        items.remove(.mac)
        items.formSymmetricDifference(apps)
    }

    func commonPosition(mac: FixedLocationPosition?, browsers: [String: FixedLocationPosition]) -> FixedLocationPosition? {
        let ids = browserIDs
        let first = usesMac ? mac : ids.first.flatMap { browsers[$0] }
        guard let first, ids.allSatisfy({ browsers[$0] == first }) else { return nil }
        return first
    }

    /// All native selections share one system write, even for a selection of hundreds of apps.
    /// Unchanged targets are skipped so a browser edit never interrupts a matching Mac session.
    func changes(to position: FixedLocationPosition?, mac: FixedLocationPosition?,
                 browsers: [String: FixedLocationPosition]) -> [String] {
        let web = browserIDs.filter { browsers[$0] != position }.sorted()
        return usesMac && mac != position ? ["mac"] + web : web
    }
}

/// Use the same change list as the host so confirmations never include untouched scopes.
struct FixedLocationChange: Equatable {
    let position: FixedLocationPosition?
    let changesMac: Bool
    let restoreMac: Bool
    let browserIDs: [String]
    let previousBrowsers: [String: FixedLocationPosition]
    let confirmsOverwrite: Bool
    private let previousMac: FixedLocationPosition?

    init(targets: FixedLocationSelection, position: FixedLocationPosition?, mac: FixedLocationPosition?,
         browsers: [String: FixedLocationPosition], macEnabled: Bool) {
        let changes = targets.changes(to: position, mac: mac, browsers: browsers)
        self.position = position
        changesMac = changes.contains("mac")
        restoreMac = changesMac && macEnabled
        previousMac = changesMac ? mac : nil
        let web = changes.filter { $0 != "mac" }
        browserIDs = web
        previousBrowsers = browsers.filter { web.contains($0.key) }
        confirmsOverwrite = position != nil && targets.browserIDs.count > 1 && !previousBrowsers.isEmpty
    }

    var removesBrowsers: Bool { position == nil && !browserIDs.isEmpty }
    var requiresConfirmation: Bool { removesBrowsers || restoreMac || confirmsOverwrite }
}

/// One acknowledged plugin revision commits every target in the batch.
struct FixedLocationWriteResult {
    let succeeded: Bool
    var completed: [String] = []

    static func patch(_ changes: [String], position: FixedLocationPosition?) -> [String: String] {
        var patch = ["fixedApps": changes.joined(separator: ",")]
        if let position {
            patch["latitude"] = String(position.latitude)
            patch["longitude"] = String(position.longitude)
        }
        return patch
    }
}

/// Keep the picker selection as the draft key even when the browser switch filters its write targets.
struct FixedLocationDrafts {
    private var values: [FixedLocationSelection: FixedLocationDraft] = [:]

    subscript(selection: FixedLocationSelection) -> FixedLocationDraft? {
        get { values[selection] }
        set { values[selection] = newValue }
    }

    /// Drop matches before another selection can replace their saved coordinates.
    /// Do this outside the text field setter to preserve partially typed decimals.
    mutating func discardUnchanged(mac: FixedLocationPosition?, browsers: [String: FixedLocationPosition]) {
        values = values.filter { selection, draft in
            let saved = selection.commonPosition(mac: mac, browsers: browsers)
            if let saved { return draft.position != saved }
            return draft != FixedLocationDraft()
        }
    }

    mutating func discardEdits(forRemovedBrowsers ids: Set<String>) {
        guard !ids.isEmpty else { return }
        values = values.filter { ids.isDisjoint(with: $0.key.browserIDs) }
    }
}

/// Browsing always reads the saved configuration. Keep other unfinished
/// selections across successful saves, and roll back this edit on Cancel.
struct FixedLocationEditorState {
    var selection = FixedLocationSelection()
    var drafts = FixedLocationDrafts()
    private var checkpoint: FixedLocationDrafts?
    var isEditing: Bool { checkpoint != nil }

    mutating func begin(_ target: FixedLocationSelection = FixedLocationSelection()) {
        if !isEditing { checkpoint = drafts }
        selection = target
    }

    mutating func cancel() {
        if let checkpoint { drafts = checkpoint }
        finish()
    }

    mutating func finish() {
        checkpoint = nil
        selection = FixedLocationSelection()
    }

    mutating func removeBrowser(_ id: String) {
        drafts.discardEdits(forRemovedBrowsers: [id])
        checkpoint?.discardEdits(forRemovedBrowsers: [id])
        selection.removeBrowser(id)
    }
}

/// A draft belongs to one scope in the editor. Only a validated pair can leave the view.
struct FixedLocationDraft: Equatable {
    enum Axis: Hashable {
        case latitude, longitude
        var limit: Int { self == .latitude ? 90 : 180 }
        var label: String { self == .latitude ? "纬度" : "经度" }
        var range: String { "−\(limit) 至 \(limit)" }
    }

    var latitude: String
    var longitude: String

    init(_ saved: FixedLocationPosition? = nil) {
        latitude = saved.map { String($0.latitude) } ?? ""
        longitude = saved.map { String($0.longitude) } ?? ""
    }

    private func decimal(_ axis: Axis) -> String {
        (axis == .latitude ? latitude : longitude)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "−", with: "-")
    }

    func error(for axis: Axis) -> String? {
        let text = decimal(axis)
        guard !text.isEmpty else { return nil }
        guard let number = Double(text), number.isFinite, !text.lowercased().contains("x") else {
            return "请输入十进制\(axis.label)"
        }
        return abs(number) <= Double(axis.limit) ? nil : "\(axis.label)应在 \(axis.range) 之间"
    }

    var position: FixedLocationPosition? {
        guard error(for: .latitude) == nil, error(for: .longitude) == nil else { return nil }
        return FixedLocationPosition(latitude: decimal(.latitude), longitude: decimal(.longitude))
    }

    static func pasted(_ value: String) -> Self? {
        guard value.utf8.count <= 8192 else { return nil }
        if let point = MacLocationReference.appleMapsPosition(value) { return Self(point) }
        let text = value.replacingOccurrences(of: "，", with: ",")
        let parts = text.contains(",") ? text.split(separator: ",", omittingEmptySubsequences: false)
                                      : text.split(whereSeparator: \.isWhitespace)
        guard parts.count == 2 else { return nil }
        var draft = Self()
        draft.latitude = String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
        draft.longitude = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
        return draft.position == nil ? nil : draft
    }
}

extension PluginSnapshot {
    var fixedBrowsers: [String: FixedLocationPosition] {
        guard let json = values[FixedLocationPosition.capability],
              let positions = try? JSONDecoder().decode([String: FixedLocationPosition].self, from: Data(json.utf8))
        else { return [:] }
        return positions.filter { FixedLocationPosition.browserIDs.contains($0.key) && $0.value.valid }
    }
}

/// Native Host adapter for the versioned state emitted by the independent plugin.
struct LocationHostReadout: Decodable {
    enum TargetStatus: String, Decodable {
        case disabled, pending, observed, stale, ambiguous
    }

    struct Route: Decodable {
        let status: TargetStatus
        let observationId: UUID?
        let expiresAt: Date?
        let fix: PluginSafariPlan.Fix?
    }

    let applicationRefs: [String]
    let followsApplication: Bool
    let target: PluginEgress?
    let sessionId: UUID?
    let generation: UInt64?
    let sequence: UInt64?
    let targetStatus: TargetStatus?
    let targetExpiresAt: Date?
    let independent: [String: Route]

    func matches(_ connection: PluginConnectionSnapshot) -> Bool {
        sessionId == connection.sessionId && generation == connection.generation && sequence == connection.sequence
    }

    /// The service selects an opaque observation. Only the host has the independent exit IP.
    func resolved(_ reference: String, connection: PluginConnectionSnapshot, now: Date = .now) -> Self? {
        guard matches(connection), followsApplication, applicationRefs.contains(reference),
              connection.routeScope == .explicitProxyRoute, connection.connectionState == "connected" else { return nil }
        let selection = independent[reference]
        let exit = connection.observations.first { $0.id == selection?.observationId }
        if selection?.status == .observed {
            guard let exit, let expiry = selection?.expiresAt, expiry > now,
                  expiry <= exit.observedAt.addingTimeInterval(900),
                  (-30..<900).contains(now.timeIntervalSince(exit.observedAt)),
                  LocationRouteEvidence.family(of: exit.ip) == exit.family else { return nil }
        }
        return Self(applicationRefs: [reference], followsApplication: true,
                    target: selection?.status == .observed ? exit : nil,
                    sessionId: sessionId, generation: generation, sequence: sequence,
                    targetStatus: selection?.status ?? .pending, targetExpiresAt: selection?.expiresAt, independent: [:])
    }

    func validated(_ fix: PluginSafariPlan.Fix?, connection: PluginConnectionSnapshot, now: Date = .now) -> PluginSafariPlan.Fix? {
        guard matches(connection), followsApplication, targetStatus == .observed,
              connection.routeScope == .explicitProxyRoute, connection.connectionState == "connected",
              let target, let evidence = connection.observations.first(where: { $0.id == target.id }),
              target.ip == evidence.ip, evidence.family == target.family,
              let deadline = targetExpiresAt, let fix, fix.allowedToForward,
              fix.expiresAt > now, fix.expiresAt <= deadline, deadline <= evidence.observedAt.addingTimeInterval(900),
              (-30..<900).contains(now.timeIntervalSince(evidence.observedAt)),
              fix.latitude == evidence.latitude, fix.longitude == evidence.longitude,
              fix.latitude == target.latitude, fix.longitude == target.longitude else { return nil }
        return fix
    }
}

/// The editor keeps the service identity and config revision it opened with.
/// Routine exit observations do not invalidate an edit.
struct LocationFollowDraft: Equatable {
    var references: [String]
    var enabled: Bool
    var requiresLaunchHere: Bool

    struct Source: Equatable {
        let service: UUID
        let revision: UInt64
        let grants: Set<PluginPermission>
    }
    var source: Source? = nil

    var selection: LocationFollowSelection {
        LocationFollowSelection(references: references, enabled: enabled)
    }

    var protectedReferences: Set<String> { enabled ? Set(references) : [] }

    func canReplace(_ original: Self, current: Self?, available: Set<String>) -> Bool {
        guard let source, source == original.source, current == original,
              source.grants.isSuperset(of: [.connectionEvents, .egress]) else { return false }
        return Set(references).isSubset(of: available)
    }
}

struct LocationFollowSelection: Equatable {
    let references: [String]
    let enabled: Bool

    init(references: [String], enabled: Bool) {
        var seen = Set<String>()
        self.references = references.filter { seen.insert($0).inserted }
        self.enabled = enabled && !references.isEmpty
    }

    var patch: [String: String] {
        ["applicationRefs": references.joined(separator: ","), "followsApplication": enabled ? "true" : "false"]
    }

    func matches(_ location: LocationHostReadout?) -> Bool {
        guard let location else { return false }
        return location.applicationRefs == references && location.followsApplication == enabled
    }
}

/// The installed plugin decides which browser bundles it supports and supplies the location command.
struct PluginBrowserPlan: Decodable {
    struct Command: Decodable, Equatable {
        let method: String
        let params: [String: Double]

        var allowedToForward: Bool {
            guard method == "Emulation.setGeolocationOverride", params.count == 3,
                  let latitude = params["latitude"], let longitude = params["longitude"],
                  let accuracy = params["accuracy"] else { return false }
            return (-90...90).contains(latitude) && (-180...180).contains(longitude)
                && accuracy.isFinite && accuracy >= 0
        }
    }

    let bundleIdentifiers: Set<String>
    let safari: String
    let fix: PluginSafariPlan.Fix?
    let fixed: [String: PluginSafariPlan.Fix]
    var command: Command? { fix?.command }
    var expiresAt: Date? { fix?.expiresAt }

    func fixedFix(for id: String, matching position: FixedLocationPosition, now: Date = .now) -> PluginSafariPlan.Fix? {
        guard let value = fixed[id], value.allowedToForward, value.expiresAt > now,
              value.expiresAt.timeIntervalSince(now) <= 120, value.latitude == position.latitude,
              value.longitude == position.longitude else { return nil }
        return value
    }

    func supports(applicationPath: String) -> Bool {
        guard let id = Bundle(path: applicationPath)?.bundleIdentifier else { return false }
        return id != "com.apple.Safari" && FixedLocationPosition.browserIDs.contains(id) && bundleIdentifiers.contains(id)
    }
}

struct PluginSafariPlan: Decodable {
    struct Fix: Decodable, Equatable {
        let latitude: Double
        let longitude: Double
        let accuracy: Double
        let expiresAt: Date

        var command: PluginBrowserPlan.Command {
            .init(method: "Emulation.setGeolocationOverride",
                  params: ["latitude": latitude, "longitude": longitude, "accuracy": accuracy])
        }

        var allowedToForward: Bool {
            (-90...90).contains(latitude) && (-180...180).contains(longitude)
                && accuracy.isFinite && (1...10000).contains(accuracy) && expiresAt > .now
        }
    }

    let bundleIdentifier: String
    let fix: Fix?

    func supports(applicationPath: String) -> Bool {
        guard let bundle = Bundle(path: applicationPath), bundle.bundleIdentifier == bundleIdentifier,
              bundleIdentifier == "com.apple.Safari" else { return false }
        return Self.supportsWebExtension(bundle)
    }

    static func supportsWebExtension(_ bundle: Bundle) -> Bool {
        guard let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let major = version.split(separator: ".").first.flatMap({ Int($0) }) else { return false }
        return major >= 18
    }
}

extension PluginSnapshot {
    var safariPlan: PluginSafariPlan? {
        guard let plan = browserPlan, plan.safari == "com.apple.Safari" else { return nil }
        return PluginSafariPlan(bundleIdentifier: plan.safari, fix: plan.fix)
    }

    var browserPlan: PluginBrowserPlan? {
        guard let json = values["location.browser.v2"] else { return nil }
        return try? JSONDecoder().decode(PluginBrowserPlan.self, from: Data(json.utf8))
    }

    var location: LocationHostReadout? {
        guard let json = values["location.routes.v2"] else { return nil }
        return try? JSONDecoder().decode(LocationHostReadout.self, from: Data(json.utf8))
    }
}

extension PluginConnectionSnapshot {
    func canKeepBrowserTarget(during refresh: PluginConnectionSnapshot) -> Bool {
        routeScope == .explicitProxyRoute && hasSameMainExit(as: refresh)
    }

    /// A new observation ID or timestamp alone does not invalidate a live fix.
    func hasSameMainExit(as refresh: PluginConnectionSnapshot) -> Bool {
        guard connectionState == ConnectionStatus.connected.rawValue, refresh.connectionState == connectionState,
              routeScope == refresh.routeScope,
              sessionId == refresh.sessionId, generation == refresh.generation,
              opaqueNodeId == refresh.opaqueNodeId, routePolicyRevision == refresh.routePolicyRevision,
              !observations.isEmpty, observations.count == refresh.observations.count else { return false }
        return observations.allSatisfy { old in
            refresh.observations.contains { new in
                old.family == new.family && old.ip == new.ip
                    && old.latitude == new.latitude && old.longitude == new.longitude
                    && old.countryCode == new.countryCode && old.country == new.country
                    && old.region == new.region && old.city == new.city
            }
        }
    }
}

/// Last drawn exit. Kept across a routine observation refresh so the snapshot is not torn down.
enum ExitMapHold {
    struct Pin: Equatable {
        var ip: String
        var latitude: Double
        var longitude: Double
        var expiresAt: Date?
    }

    static func live(bridgeReady: Bool, target: PluginEgress?, expiresAt: Date?, now: Date) -> Pin? {
        guard bridgeReady, let target, expiresAt.map({ $0 > now }) ?? true,
              let latitude = target.latitude, let longitude = target.longitude else { return nil }
        return Pin(ip: target.ip, latitude: latitude, longitude: longitude, expiresAt: expiresAt)
    }

    /// `stateMissing` is the gap after a new observation, before the plugin replies with a matching sequence.
    static func visible(live: Pin?, held: Pin?, stateMissing: Bool, connected: Bool,
                        observationIPs: Set<String>, now: Date) -> Pin? {
        if let live { return live }
        guard stateMissing, connected, let held, observationIPs.contains(held.ip),
              held.expiresAt.map({ $0 > now }) ?? true else { return nil }
        return held
    }
}

enum ClaudeRegionPolicy {
    static let url = URL(string: "https://www.anthropic.com/legal/supported-regions")!

    // Anthropic's November 12, 2026 list, including dependencies of listed countries.
    // shortcut: update this snapshot when Anthropic revises its supported regions policy.
    private static let supported = Set("""
        AD AE AG AL AM AO AR AT AU AZ BA BB BD BE BF BG BH BI BJ BN BO BR BS BT BW BZ
        CA CD CF CG CH CI CL CM CO CR CV CY CZ DE DJ DK DM DO DZ EC EE EG ER ES ET FI FJ FM FR GA GB GD GE GH GM GN GQ GR GT GW GY
        HN HR HT HU ID IE IL IN IQ IS IT JM JO JP KE KG KH KI KM KN KR KW KZ LA LB LC LI LK LR LS LT LU LV LY
        MA MC MD ME MG MH MK ML MN MR MT MU MV MW MX MY MZ NA NE NG NI NL NO NP NR NZ OM PA PE PG PH PK PL PS PT PW PY QA RO RS RW
        SA SB SC SD SE SG SI SK SL SM SN SO SR SS ST SV SZ TD TG TH TJ TL TM TN TO TR TT TV TW TZ UA UG US UY UZ VA VC VN VU WS ZA ZM ZW
        AI AS AW AX BL BM BQ BV CC CK CW CX FK FO GF GG GI GL GP GS GU HM IM IO JE KY MF MP MQ MS NC NF NU PF PM PN PR RE SH SJ SX TC TF TK UM VG VI WF YT
        """.split(whereSeparator: \.isWhitespace).map(String.init))
    private static let knownRegions = Set(Locale.Region.isoRegions.map(\.identifier))

    /// Only fully unlisted countries belong in the country-level exclusion menu.
    static func listsCountry(_ code: String) -> Bool {
        supported.contains(code.uppercased())
    }

    static func allowsExit(_ exit: NodeExitMetadata?) -> Bool {
        guard let code = exit?.measuredIPCountryCode, listsCountry(code) else { return false }
        guard code == "UA" else { return true }
        // Anthropic excludes Crimea, Donetsk, Kherson, Luhansk and Zaporizhzhia.
        // Require a recognized subdivision when the country alone is ambiguous.
        guard let region = exit?.region?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        let name = region.replacingOccurrences(of: #" (oblast|region|city)$"#, with: "", options: .regularExpression)
        return supportedUkrainianRegions.contains(name)
    }

    // ISO 3166-2 and common names returned by IP geolocation providers.
    private static let supportedUkrainianRegions = Set("""
        ua-05 ua-07 ua-12 ua-18 ua-21 ua-26 ua-30 ua-32 ua-35 ua-46 ua-48 ua-51 ua-53 ua-56 ua-59 ua-61 ua-63 ua-68 ua-71 ua-74 ua-77
        vinnytsia volyn dnipropetrovsk zhytomyr zakarpattia ivano-frankivsk kyiv kiev kirovohrad lviv mykolaiv odesa odessa
        poltava rivne sumy ternopil kharkiv khmelnytskyi cherkasy chernihiv chernivtsi
        vinnytska volynska dnipropetrovska zhytomyrska zakarpatska ivano-frankivska kyivska kirovohradska lvivska mykolaivska
        odeska poltavska rivnenska sumska ternopilska kharkivska khmelnytska cherkaska chernihivska chernivetska
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    static func unsupportedRegions(in observations: [PluginEgress], now: Date = .now) -> [String] {
        let fresh = observations.filter { (-30..<900).contains(now.timeIntervalSince($0.observedAt)) }
        let codes = fresh.compactMap { $0.countryCode?.uppercased() }
        guard codes.count == fresh.count,
              codes.allSatisfy({ knownRegions.contains($0) && !listsCountry($0) }) else { return [] }
        return Set(codes).sorted()
    }
}

extension PluginRouteScope {
    static func scope(status: ConnectionStatus, mode: ConnectionCaptureMode?, routing: RoutingMode?) -> PluginRouteScope {
        guard status == .connected, let mode, let routing else { return .unknown }
        if routing == .direct { return .directByPolicy }
        switch mode {
        case .globalTun: return .defaultTunnel
        case .systemVPN: return routing == .global ? .defaultTunnel : .explicitProxyRoute
        case .applications, .systemProxy: return .explicitProxyRoute
        }
    }
}

enum LocationRouteEvidence {
    static func family(of ip: String) -> String? {
        var ipv4 = in_addr()
        if inet_pton(AF_INET, ip, &ipv4) == 1 { return "IPv4" }
        var ipv6 = in6_addr()
        return inet_pton(AF_INET6, ip, &ipv6) == 1 ? "IPv6" : nil
    }

    static func judgment(selection: String?, executable: String?, saved: Bool, draft: Bool?,
                         status: ConnectionStatus, mode: ConnectionCaptureMode?, routing: RoutingMode?,
                         processRoutes: ApplicationProxyConfig.ProcessRoutes?,
                         requiredLocationPath: String? = nil) -> PluginApplicationRoute.Judgment {
        guard selection != nil else { return .selectionRequired }
        guard let executable else { return .unrecognized }
        if status == .connected, routing == .direct { return .directByPolicy }
        if status == .connected, mode == .applications, let processRoutes {
            if processRoutes.proxiesPublicTraffic(executable: executable) {
                if let requiredLocationPath, !processRoutes.locationPaths.contains(requiredLocationPath) {
                    return .pendingCapture
                }
                return .matched
            }
            if processRoutes.bypassExecutables.contains(executable) { return .directByPolicy }
            if !saved, draft == true { return .pendingSave }
            return saved ? .pendingCapture : .directByPolicy
        }
        if !saved, draft == true { return .pendingSave }
        if !saved { return .unrecognized }
        if status == .disconnected || status == .connecting || status == .connected { return .pendingCapture }
        return .unavailable
    }

    /// 跟随选择只保留仍在当前名单里的应用，并维持原来的顺序。
    static func retainedFollowedApplications(_ followed: [String], available: [String]) -> [String] {
        let listed = Set(available)
        return followed.filter { listed.contains($0) }
    }

    /// 多个跟随应用里，只要有一个已经命中当前代理，就采用它的出口。
    static func combinedJudgment(of judgments: [PluginApplicationRoute.Judgment], hasSelection: Bool) -> PluginApplicationRoute.Judgment {
        guard hasSelection else { return .selectionRequired }
        let precedence: [PluginApplicationRoute.Judgment] = [
            .matched, .pendingCapture, .pendingSave, .directByPolicy, .unavailable, .unrecognized
        ]
        return precedence.first { judgments.contains($0) } ?? .unrecognized
    }
}

/// Every Xcode build registers its own copy of the extension under the same identifier, and macOS
/// uses the newest one. Safari then reports nothing about the copy inside the running HopWorld.
enum SafariExtensionRegistration {
    private static let tool = URL(fileURLWithPath: "/usr/bin/pluginkit")

    /// Returns true when another copy was in use and this one was put back. Only registrations change, never files.
    static func reclaim(_ extensionID: String, own: URL) async -> Bool {
        let own = own.resolvingSymlinksInPath().path
        guard FileManager.default.fileExists(atPath: own) else { return false }
        // Removing one copy can bring up the next. Adding this one alone does not replace a newer copy.
        for attempt in 0..<10 {
            guard let result = try? await ProcessRunner.run(executable: tool, arguments: ["-m", "-v", "-i", extensionID], timeout: 5),
                  result.status == 0, let current = registeredPath(in: String(decoding: result.output, as: UTF8.self)) else { return false }
            if URL(fileURLWithPath: current).resolvingSymlinksInPath().path == own { return attempt > 0 }
            await AppLogger.shared.info("Safari 扩展登记指向另一份跃界，正在恢复：\(current)", category: .app)
            for arguments in [["-r", current], ["-a", own]] {
                _ = try? await ProcessRunner.run(executable: tool, arguments: arguments, timeout: 5)
            }
        }
        return false
    }

    /// `pluginkit -m -v` separates the columns with tabs. The path is the last one.
    static func registeredPath(in output: String) -> String? {
        output.split(separator: "\n").compactMap { $0.split(separator: "\t").last.map(String.init) }
            .first { $0.hasPrefix("/") && $0.hasSuffix(".appex") }
    }
}
