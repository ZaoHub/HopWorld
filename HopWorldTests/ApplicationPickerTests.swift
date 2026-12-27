import XCTest

final class ApplicationPickerTests: XCTestCase {
    private let app = ApplicationPickerEntry(url: URL(fileURLWithPath: "/Applications/Codex.app"),
                                             name: "Codex", bundleIdentifier: "com.example.codex")

    func testCoordinateCardBrowsesByDefaultAndCancelRestoresEveryDraft() throws {
        var editor = FixedLocationEditorState()
        let mac = FixedLocationSelection()
        let safari = FixedLocationSelection.browser("com.apple.Safari")
        let previous = try XCTUnwrap(FixedLocationDraft.pasted("35.68, 139.69"))
        XCTAssertFalse(editor.isEditing)
        editor.drafts[safari] = previous
        editor.begin()
        XCTAssertTrue(editor.isEditing)
        editor.drafts[mac] = FixedLocationDraft.pasted("37.5, 127.0")
        editor.begin(safari)
        XCTAssertEqual(editor.selection, safari)
        editor.drafts[safari] = nil
        editor.cancel()
        XCTAssertFalse(editor.isEditing)
        XCTAssertEqual(editor.selection, mac)
        XCTAssertNil(editor.drafts[mac])
        XCTAssertEqual(editor.drafts[safari], previous)
    }

    func testCoordinateSaveReturnsToSummaryAndCancelCannotUndoBrowserRemoval() throws {
        var editor = FixedLocationEditorState()
        let safari = "com.apple.Safari"
        let other = FixedLocationSelection.browser("com.google.Chrome")
        editor.begin(.browser(safari))
        editor.drafts[.browser(safari)] = FixedLocationDraft.pasted("35, 139")
        editor.drafts[other] = FixedLocationDraft.pasted("48, 2")
        editor.finish()
        XCTAssertFalse(editor.isEditing)
        XCTAssertNotNil(editor.drafts[other])
        editor.begin(.browser(safari))
        editor.removeBrowser(safari)
        editor.cancel()
        XCTAssertNil(editor.drafts[.browser(safari)])
        XCTAssertNotNil(editor.drafts[other])
        XCTAssertFalse(editor.isEditing)
    }

    func testEmptyAndWhitespaceQueriesShowApplications() {
        XCTAssertTrue(app.matches(""))
        XCTAssertTrue(app.matches("  \n\t"))
    }

    func testSearchMatchesNameIdentifierAndPathCaseInsensitively() {
        XCTAssertTrue(app.matches("CODEX"))
        XCTAssertTrue(app.matches("example.codex"))
        XCTAssertTrue(app.matches("/Applications/"))
        XCTAssertTrue(app.matches(" codex   example "))
        XCTAssertFalse(app.matches("codex safari"))
        XCTAssertFalse(app.matches("Safari"))
    }

    func testLocalizedNameStillMatchesOriginalBundleName() {
        let app = ApplicationPickerEntry(url: URL(fileURLWithPath: "/Applications/HopWorld.app"),
                                         name: "跃界", bundleIdentifier: "com.hopworld.app")
        XCTAssertTrue(app.matches("跃界"))
        XCTAssertTrue(app.matches("HopWorld"))
        XCTAssertTrue(app.matches("跃界 hopworld"))
    }

    func testInstalledAppsDoNotNeedRunningProcessesOrProxyRules() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        func bundle(_ path: String, _ id: String) throws -> URL {
            let url = root.appendingPathComponent(path)
            let content = url.appendingPathComponent("Contents")
            let executable = content.appendingPathComponent("MacOS/Demo")
            try files.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
            let info = ["CFBundleIdentifier": id, "CFBundleExecutable": "Demo", "CFBundlePackageType": "APPL"]
            try PropertyListEncoder().encode(info).write(to: content.appendingPathComponent("Info.plist"))
            XCTAssertTrue(files.createFile(atPath: executable.path, contents: Data(), attributes: [.posixPermissions: 0o755]))
            return url
        }
        let first = try bundle("Example.app", "org.example.one")
        _ = try bundle("Tools/Example Two.app", "org.example.two")
        _ = try bundle("Example.app/Contents/Helpers/Private.app", "org.example.helper")
        _ = try bundle(".Hidden.app", "org.example.hidden")
        let apps = await ApplicationPickerEntry.installed(in: [root], including: [first, first])
        XCTAssertEqual(Set(apps.map(\.bundleIdentifier)), ["org.example.one", "org.example.two"])
        XCTAssertEqual(apps.count, 2)
        XCTAssertEqual(apps.filter { $0.matches("example two") }.count, 1)
        XCTAssertNil(ApplicationPickerEntry.installed(at: root))
        XCTAssertNil(ApplicationPickerEntry.installed(at: root.appendingPathComponent("Gone.app")))
    }

    func testOnlySupportedInstalledBrowserGetsItsOwnWebCoordinates() {
        let safari = ApplicationPickerEntry(url: URL(fileURLWithPath: "/Applications/Safari.app"),
                                           name: "Safari", bundleIdentifier: "com.apple.Safari")
        let supported = [safari.bundleIdentifier: safari.id]
        XCTAssertEqual(FixedLocationScope(safari, browserPaths: supported), .browser(safari.bundleIdentifier))
        XCTAssertEqual(FixedLocationScope(safari, browserPaths: supported).pluginIdentifier, safari.bundleIdentifier)
        XCTAssertEqual(FixedLocationScope(safari, browserPaths: [:]).pluginIdentifier, "mac")
        XCTAssertEqual(FixedLocationScope(app, browserPaths: [app.bundleIdentifier: app.id]).pluginIdentifier, "mac")
        let copy = ApplicationPickerEntry(url: URL(fileURLWithPath: "/tmp/Safari.app"),
                                         name: "Safari", bundleIdentifier: safari.bundleIdentifier)
        XCTAssertEqual(FixedLocationScope(copy, browserPaths: supported).pluginIdentifier, "mac")
        XCTAssertNotEqual(FixedLocationScope(app, browserPaths: [:]), .mac)
        XCTAssertNotEqual(FixedLocationScope(app, browserPaths: [:]), FixedLocationScope(copy, browserPaths: [:]))
    }

    func testBulkSelectionAndInversionOnlyChangeVisibleApplications() {
        let first = FixedLocationScope(app, browserPaths: [:])
        let safari = FixedLocationScope.browser("com.apple.Safari")
        let chrome = FixedLocationScope.browser("com.google.Chrome")
        var selection = FixedLocationSelection()
        selection.selectAll([])
        XCTAssertTrue(selection.isSystemOnly)
        selection.selectAll([.mac, first, safari])
        XCTAssertEqual(selection.items, [first, safari])
        selection.invert([safari, chrome])
        XCTAssertEqual(selection.items, [first, chrome])
        selection.invert([first, safari, chrome])
        XCTAssertEqual(selection.items, [safari])
        selection.selectAll([first, safari, chrome])
        XCTAssertEqual(selection.items.count, 3)
        selection.invert([first, safari, chrome])
        XCTAssertTrue(selection.items.isEmpty)
        selection.toggle(first)
        selection.toggle(.mac)
        XCTAssertEqual(selection.items, [.mac])
        selection.toggle(chrome)
        XCTAssertEqual(selection.items, [chrome])
        let confirmed = selection
        selection.invert([chrome, safari])
        XCTAssertEqual(confirmed.items, [chrome])
    }

    func testMixedSelectionSharesMacWithoutAlteringSavedBrowserPositions() throws {
        let safari = "com.apple.Safari", chrome = "com.google.Chrome"
        let point = try XCTUnwrap(FixedLocationPosition(latitude: "35", longitude: "139"))
        let previous = try XCTUnwrap(FixedLocationPosition(latitude: "37", longitude: "126"))
        let saved = [safari: previous, chrome: previous]
        var all = FixedLocationSelection()
        all.selectAll([.application(path: "/example", name: "Example"), .browser(safari), .browser(chrome)])
        let shared = all.targets(browserEnabled: false)
        XCTAssertTrue(shared.usesMac)
        XCTAssertTrue(shared.browserIDs.isEmpty)
        XCTAssertEqual(shared.changes(to: point, mac: nil, browsers: saved), ["mac"])
        XCTAssertEqual(shared.changes(to: nil, mac: previous, browsers: saved), ["mac"])
        XCTAssertEqual(all.targets(browserEnabled: true).changes(to: point, mac: nil, browsers: saved),
                       ["mac", safari, chrome])
        let one = FixedLocationSelection.browser(safari)
        XCTAssertFalse(one.targets(browserEnabled: false).usesMac)
        XCTAssertEqual(one.changes(to: nil, mac: previous, browsers: saved), [safari])
    }

    func testUnavailablePickerEntriesCannotBlockOrBroadenBrowserChanges() throws {
        let safari = "com.apple.Safari", chrome = "com.google.Chrome"
        let missingPath = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        let moved = FixedLocationScope.application(path: missingPath, name: "Moved")
        let point = try XCTUnwrap(FixedLocationPosition(latitude: "35", longitude: "139"))
        var selection = FixedLocationSelection()
        selection.selectAll([.browser(chrome), .browser(safari), moved])
        let available = selection.available(browserIDs: [safari])
        XCTAssertEqual(available, .browser(safari))
        XCTAssertFalse(available.targets(browserEnabled: false).usesMac)
        XCTAssertEqual(available.changes(to: point, mac: nil, browsers: [chrome: point]), [safari])
        let none = selection.available(browserIDs: [])
        XCTAssertTrue(none.items.isEmpty)
        XCTAssertTrue(none.changes(to: point, mac: nil, browsers: [:]).isEmpty)

        selection.retainPickerEntries([.browser(safari)])
        XCTAssertEqual(selection, available)
        selection.invert([.browser(safari)])
        XCTAssertTrue(selection.items.isEmpty)
        selection.selectAll([.browser(safari)])
        XCTAssertEqual(selection, .browser(safari))
        var system = FixedLocationSelection()
        system.retainPickerEntries([])
        XCTAssertTrue(system.isSystemOnly)
    }

    func testRemovingBrowserFromListKeepsOtherSelectedApps() {
        let safari = "com.apple.Safari", chrome = "com.google.Chrome"
        var selection = FixedLocationSelection.browser(safari)
        selection.toggle(.browser(chrome))
        selection.removeBrowser(chrome)
        XCTAssertEqual(selection, .browser(safari))
        selection.removeBrowser(chrome)
        XCTAssertEqual(selection, .browser(safari))
        selection.removeBrowser(safari)
        XCTAssertTrue(selection.isSystemOnly)
    }

    func testBrowserBatchConfirmsOnlyRealOverwritesAndRechecksSavedValues() throws {
        let safari = "com.apple.Safari", chrome = "com.google.Chrome", edge = "com.microsoft.edgemac"
        let point = try XCTUnwrap(FixedLocationPosition(latitude: "35", longitude: "139"))
        let old = try XCTUnwrap(FixedLocationPosition(latitude: "37", longitude: "126"))
        let other = try XCTUnwrap(FixedLocationPosition(latitude: "48", longitude: "2"))
        var selection = FixedLocationSelection.browser(safari)
        func write(_ saved: [String: FixedLocationPosition]) -> FixedLocationChange {
            FixedLocationChange(targets: selection, position: point, mac: old, browsers: saved, macEnabled: true)
        }
        XCTAssertFalse(write([safari: old]).requiresConfirmation)
        selection.toggle(.browser(chrome))
        XCTAssertFalse(write([:]).requiresConfirmation)
        XCTAssertFalse(write([safari: point]).requiresConfirmation)
        let one = write([safari: old, chrome: point])
        XCTAssertTrue(one.confirmsOverwrite)
        XCTAssertEqual(one.browserIDs, [safari])
        XCTAssertNotEqual(one, write([safari: other, chrome: point]))
        let both = write([safari: old, chrome: other])
        XCTAssertTrue(both.requiresConfirmation)
        XCTAssertFalse(both.restoreMac)
        XCTAssertEqual(both.previousBrowsers, [safari: old, chrome: other])
        selection.toggle(.browser(edge))
        selection.toggle(.application(path: "/example", name: "Example"))
        let mixed = write([safari: old, chrome: point])
        XCTAssertTrue(mixed.confirmsOverwrite)
        XCTAssertTrue(mixed.restoreMac)
        XCTAssertEqual(mixed.browserIDs, [safari, edge])
        XCTAssertEqual(mixed.previousBrowsers, [safari: old])
    }

    func testBrowserBatchDropsUnchangedDraftsButKeepsUnfinishedAndDifferentEdits() throws {
        let safari = "com.apple.Safari", chrome = "com.google.Chrome"
        let old = try XCTUnwrap(FixedLocationPosition(latitude: "37.45", longitude: "126.7"))
        let next = try XCTUnwrap(FixedLocationPosition(latitude: "35", longitude: "139"))
        var batch = FixedLocationSelection.browser(safari)
        batch.toggle(.browser(chrome))
        var drafts = FixedLocationDrafts()
        drafts[.browser(safari)] = try XCTUnwrap(FixedLocationDraft.pasted("37.4500,126.700"))
        var partial = FixedLocationDraft(old)
        partial.longitude = "-"
        drafts[.browser(chrome)] = partial
        drafts[batch] = FixedLocationDraft(next)
        drafts.discardUnchanged(mac: nil, browsers: [safari: old, chrome: old])
        XCTAssertNil(drafts[.browser(safari)])
        XCTAssertEqual(drafts[.browser(chrome)], partial)
        XCTAssertEqual(drafts[batch], FixedLocationDraft(next))
        let updated = [safari: next, chrome: next]
        drafts.discardUnchanged(mac: nil, browsers: updated)
        XCTAssertNil(drafts[batch])
        XCTAssertEqual(drafts[.browser(chrome)], partial)
        XCTAssertEqual(batch.commonPosition(mac: nil, browsers: updated), next)
        XCTAssertNil(batch.commonPosition(mac: nil, browsers: [safari: old, chrome: next]))
    }

    func testRemovalConfirmsExactlyTheSavedBrowserAndMacChanges() throws {
        let point = try XCTUnwrap(FixedLocationPosition(latitude: "35", longitude: "139"))
        let safari = "com.apple.Safari", chrome = "com.google.Chrome"
        var selection = FixedLocationSelection()
        selection.selectAll([.browser(safari), .browser(chrome), .browser("com.microsoft.edgemac")])
        func removal(_ targets: FixedLocationSelection, macEnabled: Bool) -> FixedLocationChange {
            FixedLocationChange(targets: targets, position: nil, mac: point,
                                browsers: [safari: point, chrome: point], macEnabled: macEnabled)
        }

        let web = removal(selection, macEnabled: true)
        XCTAssertTrue(web.requiresConfirmation)
        XCTAssertEqual(web.browserIDs, [safari, chrome])
        XCTAssertFalse(web.changesMac)
        XCTAssertFalse(web.restoreMac)

        selection.toggle(.application(path: "/example", name: "Example"))
        let mixed = removal(selection, macEnabled: true)
        XCTAssertTrue(mixed.requiresConfirmation)
        XCTAssertTrue(mixed.restoreMac)
        XCTAssertEqual(mixed.browserIDs, [safari, chrome])
        let off = removal(selection, macEnabled: false)
        XCTAssertTrue(off.changesMac)
        XCTAssertFalse(off.restoreMac)
        XCTAssertTrue(off.requiresConfirmation)
        let shared = removal(selection.targets(browserEnabled: false), macEnabled: true)
        XCTAssertTrue(shared.restoreMac)
        XCTAssertFalse(shared.removesBrowsers)
        XCTAssertTrue(shared.browserIDs.isEmpty)
        XCTAssertFalse(removal(selection.targets(browserEnabled: false), macEnabled: false).requiresConfirmation)

        let unchanged = FixedLocationChange(targets: selection, position: point, mac: point,
                                           browsers: [safari: point, chrome: point], macEnabled: true)
        XCTAssertFalse(unchanged.requiresConfirmation)
        XCTAssertFalse(unchanged.changesMac)
        XCTAssertEqual(unchanged.browserIDs, ["com.microsoft.edgemac"])
    }

    func testBatchUsesOnePatchForAllChangedScopes() {
        let keys = ["mac", "com.apple.Safari", "com.google.Chrome", "com.microsoft.edgemac"]
        let position = FixedLocationPosition(latitude: "37.5", longitude: "126.7")
        let key = keys.joined(separator: ",")
        XCTAssertEqual(FixedLocationWriteResult.patch(keys, position: position),
                       ["fixedApps": key, "latitude": "37.5", "longitude": "126.7"])
        XCTAssertEqual(FixedLocationWriteResult.patch(keys, position: nil), ["fixedApps": key])
    }

    func testMixedDraftSurvivesSwitchAndRemovalDiscardsOnlyRelatedEdits() throws {
        let safari = "com.apple.Safari", chrome = "com.google.Chrome"
        let app = FixedLocationScope.application(path: "/example", name: "Example")
        var selection = FixedLocationSelection()
        selection.selectAll([app, .browser(safari)])
        let native = selection.targets(browserEnabled: false)
        var drafts = FixedLocationDrafts()
        let draft = try XCTUnwrap(FixedLocationDraft.pasted("37.45,126.7"))
        let other = try XCTUnwrap(FixedLocationDraft.pasted("35.68,139.6"))
        drafts[selection] = draft
        drafts[native] = other
        drafts[.browser(safari)] = draft
        drafts[.browser(chrome)] = other
        for enabled in [true, false, true] {
            XCTAssertEqual(selection.targets(browserEnabled: enabled).usesMac, true)
            XCTAssertEqual(drafts[selection], draft)
        }
        drafts.discardEdits(forRemovedBrowsers: [safari])
        XCTAssertNil(drafts[.browser(safari)])
        XCTAssertNil(drafts[selection])
        XCTAssertEqual(drafts[native], other)
        XCTAssertEqual(drafts[.browser(chrome)], other)
    }

    func testMultipleNativeAppsOnlyChangeOneMacSourceAndSkipUnchangedScopes() throws {
        let safari = "com.apple.Safari", chrome = "com.google.Chrome"
        let point = try XCTUnwrap(FixedLocationPosition(latitude: "0", longitude: "-89.1"))
        var selection = FixedLocationSelection()
        selection.selectAll([.browser(safari), .browser(chrome), .application(path: "one", name: "A"),
                             .application(path: "two", name: "B")])
        XCTAssertEqual(selection.changes(to: point, mac: nil, browsers: [:]), ["mac", safari, chrome])
        XCTAssertEqual(selection.changes(to: point, mac: point, browsers: [safari: point]), [chrome])
        XCTAssertEqual(selection.changes(to: nil, mac: nil, browsers: [chrome: point]), [chrome])
        XCTAssertTrue(selection.changes(to: point, mac: point, browsers: [safari: point, chrome: point]).isEmpty)
        selection.invert([.application(path: "one", name: "A"), .application(path: "two", name: "B")])
        XCTAssertEqual(selection.changes(to: nil, mac: point, browsers: [safari: point]), [safari])
        XCTAssertFalse(selection.usesMac)
    }
}


final class AutomaticAppProbeSelectionTests: XCTestCase {
    func testAutomaticProbesDefaultOffAndRespectSavedChoice() throws {
        XCTAssertFalse(AppSettings().autoAppProbeUsableNodes)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("settings.json")
        let store = PersistenceStore(directory: directory)
        try Data("{}".utf8).write(to: file)
        XCTAssertFalse(store.loadSettings().autoAppProbeUsableNodes)
        try Data("{\"autoAppProbeUsableNodes\":true}".utf8).write(to: file)
        XCTAssertTrue(store.loadSettings().autoAppProbeUsableNodes)
        try Data("{\"autoAppProbeUsableNodes\":false}".utf8).write(to: file)
        XCTAssertFalse(store.loadSettings().autoAppProbeUsableNodes)
    }

    func testAvailableProbeGroupsUseActiveNodesAndKeepOrphanSourcesSeparate() {
        let subscription = Subscription(name: "同名组", originalURL: "https://example.com")
        func node() -> ProxyNode {
            ProxyNode(name: "grouped", protocolType: .vless, server: "example.com", port: 443,
                      subscriptionID: subscription.id, lastTestStatus: .fast)
        }
        let grouped = node()
        var unavailable = node()
        unavailable.lastTestStatus = .unavailable
        var disabled = node()
        disabled.enabled = false
        var removed = node()
        removed.pendingRemoval = true
        var orphan = node()
        orphan.subscriptionID = UUID()
        orphan.sourceName = subscription.name
        var manual = node()
        manual.subscriptionID = nil
        let nodes = [grouped, unavailable, disabled, removed, orphan, manual]
        func available(_ source: NodeListFilter.Source) -> [UUID] {
            NodeListFilter.nodes(in: nodes, source: source, subscriptions: [subscription])
                .filter { $0.lastTestStatus.isUsable }.map(\.id)
        }
        XCTAssertEqual(available(.all), [grouped.id, orphan.id, manual.id])
        var disabledSubscription = subscription
        disabledSubscription.isEnabled = false
        XCTAssertEqual(
            NodeListFilter.nodes(in: nodes, source: .all, subscriptions: [disabledSubscription]).map(\.id),
            [orphan.id, manual.id]
        )
        XCTAssertEqual(available(.subscription(subscription.id)), [grouped.id])
        XCTAssertEqual(available(.namedSource(subscription.name)), [orphan.id])
        XCTAssertEqual(available(.manual), [manual.id])
        XCTAssertTrue(available(.subscription(UUID())).isEmpty)
    }

    private func application(_ name: String) throws -> ProxyApplication {
        let data = try JSONSerialization.data(withJSONObject: [
            "path": "/Applications/\(name).app", "name": name, "isBundle": true
        ])
        return try JSONDecoder().decode(ProxyApplication.self, from: data)
    }

    func testDefaultsRetainOriginalServices() {
        XCTAssertEqual(AppSettings().automaticAppProbeTargets, AppProbeTarget.allCases)
    }

    func testRuleApplicationsTakePriorityAndCustomTargetsDeduplicate() throws {
        var settings = AppSettings()
        let github = try application("GitHub")
        settings.proxyApplications = [github]
        XCTAssertEqual(settings.automaticAppProbeTargets.map(\.displayName), ["GitHub"])
        settings.installedAppProbes = [InstalledAppProbe(application: github, endpoint: "https://example.com")]
        XCTAssertEqual(settings.automaticAppProbeTargets.count, 1)
        XCTAssertEqual(settings.automaticAppProbeTargets.first?.probeURL.host, "example.com")
    }

    func testCustomApplicationAndInvalidEndpoint() throws {
        var settings = AppSettings()
        let custom = try application("Custom")
        settings.appProbeSource = .custom
        settings.installedAppProbes = [InstalledAppProbe(application: custom, endpoint: "https://example.com")]
        XCTAssertEqual(settings.automaticAppProbeTargets.map(\.displayName), ["Custom"])
        settings.proxyApplications = [custom]
        settings.installedAppProbes[0].endpoint = "file:///tmp/test"
        XCTAssertTrue(settings.automaticAppProbeTargets.isEmpty)
        XCTAssertEqual(settings.allAppProbeTargets.count, 1, "未配置目标应保留供用户编辑")
    }

    func testBlankRuleOverridePreservesRecognizedServiceEndpoint() throws {
        var settings = AppSettings()
        let chatgpt = try application("ChatGPT")
        settings.appProbeSource = .rules
        settings.proxyApplications = [chatgpt]
        for endpoint in ["", "   ", "file:///tmp/test"] {
            settings.installedAppProbes = [InstalledAppProbe(application: chatgpt, endpoint: endpoint)]
            XCTAssertEqual(settings.automaticAppProbeTargets.count, 1)
            XCTAssertEqual(settings.automaticAppProbeTargets.first?.probeURLs, [AppProbeTarget.chatgpt.probeURL])
        }
        settings.appProbeDisabledTargetIDs = [chatgpt.id]
        XCTAssertTrue(settings.automaticAppProbeTargets.isEmpty)
    }

    func testExcludedRuleApplicationSurvivesSettingsApply() throws {
        var baseline = AppSettings()
        let chatgpt = try application("ChatGPT")
        let claude = try application("Claude")
        baseline.appProbeSource = .rules
        baseline.proxyApplications = [chatgpt, claude]
        var draft = baseline
        draft.appProbeDisabledTargetIDs = [chatgpt.id]
        var current = baseline
        current.appProbeTimeoutSeconds = 9
        let saved = current.applyingSettingsEdits(from: draft, comparedTo: baseline)
        XCTAssertEqual(saved.appProbeDisabledTargetIDs, [chatgpt.id])
        XCTAssertEqual(saved.automaticAppProbeTargets.map(\.displayName), ["Claude"])
        XCTAssertEqual(saved.allAppProbeTargets.map(\.displayName), ["ChatGPT", "Claude"])
        XCTAssertEqual(saved.appProbeTimeoutSeconds, 9)
    }

    func testUnknownRuleApplicationRequiresConfiguredEndpoint() throws {
        var settings = AppSettings()
        let unknown = try application("Unknown")
        settings.appProbeSource = .rules
        settings.proxyApplications = [unknown]
        settings.installedAppProbes = [InstalledAppProbe(application: unknown, endpoint: "")]
        XCTAssertTrue(settings.automaticAppProbeTargets.isEmpty)
        XCTAssertEqual(settings.allAppProbeTargets.map(\.id), [unknown.id])
        XCTAssertEqual(settings.ruleApplicationsWithoutDefaultProbeEndpoint.map(\.id), [unknown.id])
        settings.setRuleAppProbeEndpoint(for: unknown, endpoint: "https://example.com/")
        XCTAssertEqual(settings.effectiveAppProbeSource, .rules)
        XCTAssertEqual(settings.automaticAppProbeTargets.first?.probeURL.host, "example.com")
        XCTAssertEqual(settings.ruleApplicationsWithoutDefaultProbeEndpoint.map(\.id), [unknown.id])
    }

    func testGrokRuleApplicationUsesDefaultEndpoint() throws {
        var settings = AppSettings()
        let grok = try application("Grok Bot")
        settings.appProbeSource = .rules
        settings.proxyApplications = [grok]
        XCTAssertEqual(settings.automaticAppProbeTargets.map(\.displayName), ["Grok Bot"])
        XCTAssertEqual(settings.automaticAppProbeTargets.first?.probeURL.host, "grok.com")
        XCTAssertTrue(settings.ruleApplicationsWithoutDefaultProbeEndpoint.isEmpty)
    }

    func testAppProbeOutcomeMarksFailedTargetsSeparatelyFromUntested() {
        var node = ProxyNode(name: "probe", protocolType: .vless, server: "example.com", port: 443)
        XCTAssertEqual(node.appProbeOutcome(for: "ChatGPT"), .untested)
        XCTAssertFalse(node.appProbeCompleted)
        AppProbeSummary(results: [
            .init(target: .chatgpt, status: .ok, latencyMs: 80, testedAt: .now),
            .init(target: .claude, status: .failed, latencyMs: nil, testedAt: .now)
        ]).store(on: &node, at: .now)
        XCTAssertTrue(node.appProbeCompleted)
        XCTAssertEqual(node.appProbeOutcome(for: "ChatGPT"), .passed)
        XCTAssertEqual(node.appProbeOutcome(for: "Claude"), .failed)
        XCTAssertEqual(node.appProbeOutcome(for: "Google"), .failed)
    }

    func testUnconfiguredApplicationIsUntestedInsteadOfUnreachable() async {
        let target = AppProbeTarget.application(path: "/fixture/unknown", name: "Unknown", url: nil)
        let result = await AppProbeRunner.probeOne(target: target, proxyHost: "127.0.0.1",
                                                 httpPort: 1, socksPort: nil, timeout: 1)
        XCTAssertEqual(result.status, .untested)
        XCTAssertNil(result.testedAt)
        XCTAssertNil(result.latencyMs)
    }
}


extension AutomaticAppProbeSelectionTests {
    func testSourceDefaultsToRulesButRespectsManualOverride() throws {
        var settings = AppSettings()
        XCTAssertEqual(settings.effectiveAppProbeSource, .defaults)
        settings.proxyApplications = [try application("GitHub")]
        XCTAssertEqual(settings.effectiveAppProbeSource, .rules)
        settings.appProbeSource = .defaults
        XCTAssertEqual(settings.automaticAppProbeTargets, AppProbeTarget.allCases)
        settings.appProbeSource = .custom
        XCTAssertTrue(settings.automaticAppProbeTargets.isEmpty)
        XCTAssertTrue(settings.customAppProbeListIsEmpty)
        XCTAssertEqual(AppSettings.emptyCustomAppProbeNote, "自定义应用为空，不测试应用。")
        let restored = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(restored.effectiveAppProbeSource, .custom)
    }
}


final class AppProbePriorityTests: XCTestCase {
    func testEarlierApplicationWinsEvenWithHigherLatencyAndFewerPasses() {
        var codex = ProxyNode(name: "Codex node", protocolType: .vless, server: "example.com", port: 443)
        codex.lastLatency = 900
        codex.lastAppProbePassedIDs = ["codex"]
        var google = ProxyNode(name: "Google node", protocolType: .vless, server: "example.com", port: 443)
        google.lastLatency = 10
        google.lastAppProbePassedIDs = ["google", "github", "cursor"]
        let order = ["codex", "google", "github", "cursor"]
        XCTAssertTrue(ProxyNode.autoSelectLessThan(codex, google, considerAppProbe: true, appOrder: order))
        XCTAssertFalse(ProxyNode.autoSelectLessThan(google, codex, considerAppProbe: true, appOrder: order))
        XCTAssertTrue(ProxyNode.autoSelectLessThan(google, codex, considerAppProbe: false, appOrder: order))
        XCTAssertTrue(ProxyNode.autoSelectLessThan(google, codex, considerAppProbe: true, appOrder: ["google", "codex"]))
        google.lastAppProbePassedIDs = codex.lastAppProbePassedIDs
        XCTAssertTrue(ProxyNode.autoSelectLessThan(google, codex, considerAppProbe: true, appOrder: order))
    }

    func testSavedApplicationOrderSurvivesReload() throws {
        var settings = AppSettings()
        settings.appProbeSource = .defaults
        settings.appProbeOrder[AppProbeSource.defaults.rawValue] = ["GitHub", "Google"]
        let restored = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(Array(restored.automaticAppProbeTargets.prefix(2)), [.github, .google])
        XCTAssertEqual(Set(restored.automaticAppProbeTargets), Set(AppProbeTarget.allCases))
    }
}


final class SettingsDraftCommitTests: XCTestCase {
    func testCommitPreservesBackgroundUpdatesAndUneditedFields() {
        let baseline = AppSettings()
        var draft = baseline
        draft.scheduledTestIntervalMinutes = 60
        draft.autoSelectCountryScope = .specified
        draft.autoSelectIncludedCountryCodes = ["US"]
        var current = baseline
        current.lastScheduledTestAt = Date(timeIntervalSince1970: 1234)
        current.testConcurrency = 8
        current.nodeListCategoryRaw = "available@@all"
        let saved = current.applyingSettingsEdits(from: draft, comparedTo: baseline)
        XCTAssertEqual(saved.scheduledTestIntervalMinutes, 60)
        XCTAssertEqual(saved.autoSelectIncludedCountryCodes, ["US"])
        XCTAssertEqual(saved.lastScheduledTestAt, current.lastScheduledTestAt)
        XCTAssertEqual(saved.testConcurrency, 8)
        XCTAssertEqual(saved.nodeListCategoryRaw, current.nodeListCategoryRaw)
        XCTAssertEqual(baseline.scheduledTestIntervalMinutes, 30)
    }

    func testUnchangedDraftDoesNotOverwriteConcurrentChanges() {
        let baseline = AppSettings()
        var current = baseline
        current.autoFailover = !baseline.autoFailover
        XCTAssertEqual(current.applyingSettingsEdits(from: baseline, comparedTo: baseline), current)
    }
}


extension SettingsDraftCommitTests {
    func testApplicationAndPortDraftsOnlyCommitEditedFields() {
        let baseline = AppSettings()
        var draft = baseline
        draft.appProbeSource = .custom
        draft.appProbeOrder = ["custom": ["codex", "google"]]
        draft.httpPort = 13000
        var current = baseline
        current.appProbeTimeoutSeconds = 12
        current.socksPort = 14000
        current.lastScheduledTestAt = Date(timeIntervalSince1970: 5678)
        let saved = current.applyingSettingsEdits(from: draft, comparedTo: baseline)
        XCTAssertEqual(saved.appProbeSource, .custom)
        XCTAssertEqual(saved.appProbeOrder, draft.appProbeOrder)
        XCTAssertEqual(saved.httpPort, 13000)
        XCTAssertEqual(saved.socksPort, 14000)
        XCTAssertEqual(saved.appProbeTimeoutSeconds, 12)
        XCTAssertEqual(saved.lastScheduledTestAt, current.lastScheduledTestAt)
        draft = baseline
        XCTAssertEqual(baseline.applyingSettingsEdits(from: draft, comparedTo: baseline), baseline)
    }
}
