import AppKit
import MapKit
import Security
import SwiftUI
import UniformTypeIdentifiers

struct LocationPluginView: View {
    @ObservedObject var bridge: LocationHostBridge
    @ObservedObject var manager: PluginManager
    @ObservedObject private var macLocation: MacLocationController
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var cityLibrary = ChineseCityLibrary.shared
    @Environment(\.colorScheme) private var colorScheme
    let openRouting: () -> Void
    let openPlugins: () -> Void

    init(bridge: LocationHostBridge, manager: PluginManager, openRouting: @escaping () -> Void,
         openPlugins: @escaping () -> Void) {
        self.bridge = bridge
        self.manager = manager
        self.macLocation = bridge.macLocation
        self.openRouting = openRouting
        self.openPlugins = openPlugins
    }

    private var id: String { LocationHostBridge.pluginID }
    private var running: Bool { manager.runningIDs.contains(id) }
    @State private var pendingMacActivation: PluginManager.ActivationRequest?
    private var enableFromMacSwitch: (() -> Void)? {
        guard let request = manager.activationRequest(id) else { return nil }
        return { pendingMacActivation = request }
    }
    private var configuration: LocationHostReadout? { bridge.snapshot?.location }
    private var palette: PluginPalette { PluginPalette(scheme: colorScheme) }
    private var warning: Color {
        colorScheme == .dark ? Color(red: 1, green: 0.74, blue: 0.40) : Color(red: 0.52, green: 0.32, blue: 0.04)
    }
    private var failure: Color {
        colorScheme == .dark ? Color(red: 1, green: 0.55, blue: 0.52) : Color(red: 0.68, green: 0.18, blue: 0.15)
    }
    private struct FollowRequest: Identifiable {
        let id = UUID()
        let original: LocationFollowDraft
    }
    @State private var followRequest: FollowRequest?
    @State private var positionEditor = FixedLocationEditorState()
    @State private var savingPosition = false
    @State private var removingBrowser: String?
    @State private var removalFailure: String?
    @State private var inspectedID: String?
    @State private var onlineCity: (key: String, name: String)?
    private var busy: Bool { bridge.isConfiguring || manager.phases[id] != nil || appState.applicationLaunchRequest != nil }
    private var browserEnabled: Bool { manager.records[id]?.grants.contains(.browserTest) == true }
    private var browserSetup: Bool { browserEnabled && macLocation.showsBrowserSetup }
    private var needsBrowserSettings: Bool {
        guard bridge.supportsFixedLocation else { return false }
        if positionEditor.isEditing && !positionEditor.selection.browserIDs.isEmpty { return true }
        // Missing browsers have no picker tile. Keep their removal action accessible.
        guard let saved = bridge.snapshot?.fixedBrowsers, !saved.isEmpty else { return false }
        let installed = bridge.fixedBrowserChoices.compactMap { Bundle(path: $0.path)?.bundleIdentifier }
        return !Set(saved.keys).isSubset(of: installed)
    }
    private var missingDefaults: Bool {
        manager.records[id]?.grants.isSuperset(of: [.connectionEvents, .egress]) != true
    }
    private var needsRecovery: Bool { !running && manager.records[id]?.recoveryOwed == true }
    private var showsStatus: Bool {
        manager.failures[id] != nil || bridge.error != nil || needsRecovery || missingDefaults
    }

    var body: some View {
        page
        .alert("开启 Mac 定位？", isPresented: Binding(
            get: { pendingMacActivation != nil },
            set: { if !$0 { pendingMacActivation = nil } }
        ), presenting: pendingMacActivation) { request in
            Button("启用并继续") {
                Task { @MainActor in
                    guard await manager.confirmActivation(request) else { return }
                    macLocation.continueAfterPluginActivation()
                }
            }
            .disabled(manager.activationRequest(id) != request)
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("虚拟定位插件已停用。继续将启用插件，你可以跟随主节点或直接指定坐标。确认位置并授权后，整台 Mac 才会使用该位置。")
        }
    }

    private var page: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                LazyVStack(spacing: 12) {
                    MacLocationCard(controller: macLocation, palette: palette, recoveryOnly: !bridge.supportsMacLocation,
                                    bridge: running ? bridge : nil, enablePlugin: enableFromMacSwitch)
                    if running, manager.records[id]?.current.manifest.permissions.contains(.browserTest) == true,
                       macLocation.showsBrowserSettings(enabled: browserEnabled, editingBrowser: needsBrowserSettings) {
                        browserLocationSetting
                    }
                    if running && bridge.supportsFixedLocation {
                        FixedLocationCard(bridge: bridge, controller: macLocation, palette: palette,
                                          grants: manager.records[id]?.grants ?? [], busy: busy,
                                          editor: $positionEditor, saving: $savingPosition)
                            .id("fixed-location-editor")
                    }
                    if showsStatus {
                        PluginBayCard(title: "插件状态", icon: "exclamationmark.circle", palette: palette) {
                            status
                        }
                    }
                    if let result = bridge.readout {
                        PluginBayCard(title: bridge.snapshot?.panel("follow", kind: "applications")?.title ?? "跟随指定应用", icon: "app.badge", palette: palette) {
                            follow(result)
                        } accessory: {
                            UsageHelpButton(title: "跟随指定应用", text: followHelp(result))
                            Button("编辑") {
                                if let original = bridge.followSettings {
                                    followRequest = FollowRequest(original: original)
                                }
                            }
                            .accessibilityLabel("编辑跟随指定应用")
                            .disabled(!running || bridge.followSettings == nil || busy || savingPosition)
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        if let choice = inspected(result), let location = bridge.location(for: choice) {
                            PluginBayCard(title: "\(choice.name) · \(macLocation.usesSystemLocation ? "网络出口" : "跟随目标")", icon: "location", palette: palette) {
                                if macLocation.usesSystemLocation {
                                    Text("下方为此应用的网络出口。系统位置由「Mac 定位」管理，时区和语言仍按应用设置。")
                                        .font(.callout).foregroundStyle(palette.subtext)
                                }
                                LabeledContent("应用节点", value: nodeTitle(location))
                                HStack(spacing: 12) {
                                    Text("运行状态").foregroundStyle(palette.subtext)
                                    LocationLaunchRow(bridge: bridge, launcher: appState.applicationLauncher, choice: choice, busy: busy) {
                                        showLaunchSettings([choice])
                                    }
                                }
                                Divider().overlay(palette.line)
                                TimelineView(.periodic(from: .now, by: 15)) { timeline in
                                    targetReadout(for: location, now: timeline.date)
                                }
                                .task(id: cityObservationKey(for: location)) {
                                    await resolveMissingCity(for: location)
                                }
                                ExitMapSlot(location: location, bridgeReady: currentTarget(for: location) != nil,
                                            accent: palette.accent, line: palette.line, dark: colorScheme == .dark)
                            }
                            if configuration?.followsApplication == true {
                                PluginBayCard(title: "\(choice.name) · 地区设置", icon: "globe", palette: palette) {
                                    TimelineView(.periodic(from: .now, by: 5)) { timeline in
                                        environmentReadout(choice, now: timeline.date)
                                    }
                                } accessory: {
                                    UsageHelpButton(title: "地区设置", text: regionHelp(choice))
                                }
                            }
                            PluginBayCard(title: "\(choice.name) · 路由与出口证据", icon: "arrow.triangle.branch", palette: palette) {
                                evidence(result, choice: choice, connection: location.connection)
                            } accessory: {
                                if result.protectionActive {
                                    UsageHelpButton(title: "TUN 网络保护", text: "TUN 会阻止受保护应用访问私网，并阻止无法识别进程的公网连接。代理核心和节点域名解析保留直连。已有连接可能需要重启应用，断开 TUN 后保护结束。")
                                }
                            }
                        }
                    } else if running && !showsStatus {
                        PluginBayCard(title: "虚拟定位", icon: "location", palette: palette) {
                            Text("正在读取插件状态。")
                                .font(.callout)
                                .foregroundStyle(palette.subtext)
                        }
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 12)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background { PluginBackdrop(palette: palette) }
        .tint(palette.accent)
        .sheet(item: $followRequest) { request in
            LocationFollowEditor(bridge: bridge, palette: palette, original: request.original,
                                 followLabel: followLabel, openRouting: openRouting, draft: request.original)
        }
        .onChange(of: manager.runningToken(id)) { _ in
            followRequest = nil
            positionEditor = FixedLocationEditorState()
        }
    }

    private func inspected(_ result: LocationHostBridge.Readout) -> LocationHostBridge.Choice? {
        let followed = result.choices.filter { bridge.followedApplicationRefs.contains($0.id) }
        return followed.first { $0.id == inspectedID } ?? followed.first
    }

    private func nodeTitle(_ location: LocationHostBridge.ApplicationLocation) -> String {
        let node = appState.nodes.first { $0.id == location.connection.opaqueNodeId }
        return (location.usesIndependentNode ? "独立节点" : "主节点") + " · "
            + (node.map { appState.settings.nodeDisplayTitle($0) } ?? "未连接")
    }

    private func showLaunchSettings(_ choices: [LocationHostBridge.Choice]) {
        appState.showApplicationLaunchSettings(paths: choices.map(\.path), requiresRegion: true)
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 12) {
                headerIdentity
                Spacer(minLength: 8)
                headerActions
            }
            VStack(alignment: .leading, spacing: 10) {
                headerIdentity
                HStack {
                    Spacer(minLength: 0)
                    headerActions
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 8)
    }

    private var headerIdentity: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("PAYLOAD · 载荷舱")
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(palette.accent)
            HStack(spacing: 8) {
                Image(systemName: "location")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(palette.text)
                Text("虚拟定位")
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(palette.text)
                    .fixedSize()
                    .accessibilityAddTraits(.isHeader)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var headerActions: some View {
        VStack(alignment: .trailing, spacing: 8) {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(context.date, format: .dateTime.hour().minute().second())
                    .font(.system(size: 17, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(palette.text)
            }
            Button("返回", action: openPlugins)
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .fixedSize()
    }

    private var browserLocationSetting: some View {
        let saved = bridge.snapshot?.fixedBrowsers ?? [:]
        let choices = saved.isEmpty ? [] : bridge.fixedBrowserChoices
        let locked = busy || savingPosition || macLocation.awaitingPlugin
            || ![.off, .active, .waiting].contains(macLocation.phase)
        return PluginBayCard(title: bridge.snapshot?.panel("browser", kind: "permission")?.title ?? "浏览器独立定位", icon: "globe", palette: palette) {
            ForEach(saved.keys.sorted(), id: \.self) { id in
                let choice = choices.first { Bundle(path: $0.path)?.bundleIdentifier == id }
                if let position = saved[id] {
                    Divider().overlay(palette.line)
                    SavedBrowserRow(id: id, choice: choice, position: position, palette: palette,
                                    editable: browserEnabled && choice != nil, edit: {
                        positionEditor.begin(.browser(id))
                    }, remove: { removingBrowser = id }) {
                        if browserSetup, let choice {
                            if id == SafariLocationExchange.bundleID {
                                SafariLocationCardStatus(session: bridge.safariLocation, judgment: nil, fixed: true)
                            } else if let session = bridge.browserSessions[choice.id] {
                                BrowserLocationCardStatus(browser: session, judgment: nil, busy: locked, fixed: true)
                            }
                        }
                    }
                    .disabled(locked)
                }
            }
            if let removalFailure {
                Label(removalFailure, systemImage: "exclamationmark.circle").foregroundStyle(warning)
            }
        } accessory: {
            if browserEnabled && macLocation.usesSystemLocation {
                Text("已暂停").foregroundStyle(palette.subtext).help("关闭 Mac 定位后继续使用浏览器设置。")
            } else if browserSetup && macLocation.switchIsOn {
                Text("Mac 定位生效前继续使用").foregroundStyle(palette.subtext)
            } else if !browserEnabled && !saved.isEmpty {
                Text("已保存，未启用").foregroundStyle(palette.subtext)
            }
            UsageHelpButton(title: "浏览器独立定位",
                            text: bridge.snapshot?.panel("browser", kind: "permission")?.help ?? "网页可使用指定坐标，或跟随节点的坐标、时区和语言。Mac 定位生效时自动暂停。关闭独立定位会断开网页定位并关闭跃界打开的临时浏览器窗口，已保存的坐标会保留。")
            Toggle("浏览器独立定位", isOn: Binding(
                get: { browserEnabled },
                set: { enabled in
                    Task { await manager.changePermission(.browserTest, granted: enabled, id: id) }
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .disabled(locked)
        }
        .alert("移除网页坐标？", isPresented: Binding(
            get: { removingBrowser != nil }, set: { if !$0 { removingBrowser = nil } }
        ), presenting: removingBrowser) { id in
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) {
                guard !locked else { return }
                savingPosition = true
                removalFailure = nil
                Task {
                    defer { savingPosition = false }
                    let result = await bridge.setFixedPosition(nil, for: .browser(id), restoreFirst: false)
                    if result.succeeded {
                        positionEditor.removeBrowser(id)
                    } else {
                        removalFailure = "未能移除网页坐标，请重试。"
                    }
                }
            }
        } message: { id in
            let name = choices.first { Bundle(path: $0.path)?.bundleIdentifier == id }?.name ?? id
            Text("将移除 \(name) 的指定坐标和相关草稿。Mac 定位和其他浏览器的设置会保留。")
        }
    }

    @ViewBuilder
    private var status: some View {
        if let error = manager.failures[id] ?? bridge.error {
            Label(error.displayMessage, systemImage: "exclamationmark.circle")
                .foregroundStyle(failure)
        }
        if needsRecovery {
            Text("插件需要恢复。").foregroundStyle(palette.subtext)
            Button("重试恢复") { Task { await manager.stop(id) } }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(manager.phases[id] != nil)
        } else if missingDefaults {
            Label("当前版本缺少定位所需的权限，请更新虚拟定位插件。", systemImage: "exclamationmark.triangle")
                .foregroundStyle(warning)
        }
    }

    @ViewBuilder
    private func follow(_ result: LocationHostBridge.Readout) -> some View {
        let selected = result.choices.filter { bridge.followedApplicationRefs.contains($0.id) }
        let current = inspected(result)
        if macLocation.usesSystemLocation {
            Text("Mac 定位对所有应用生效，按应用的坐标覆盖已暂停。")
                .foregroundStyle(palette.subtext)
        }
        if selected.isEmpty {
            Text(result.choices.isEmpty ? "请先在「按应用代理」中添加应用。" : "尚未选择跟随的应用。")
                .foregroundStyle(palette.subtext)
        } else {
            ForEach(selected) { choice in
                if choice.id != selected.first?.id { Divider().overlay(palette.line) }
                FollowedApplicationRow(choice: choice, node: bridge.location(for: choice).map(nodeTitle) ?? "节点 · 未连接",
                                       palette: palette, current: current == choice, multiple: selected.count > 1,
                                       inspect: { inspectedID = choice.id }) {
                    followedApplicationStatus(choice, judgment: result.applicationJudgments[choice.id])
                }
            }
            if selected.contains(where: { bridge.blockedApplicationRefs.contains($0.id) }) {
                Label("请先保存工作，再到应用详情点「重新打开…」恢复联网。", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(warning).fixedSize(horizontal: false, vertical: true)
            }
        }
        if let configuration, !bridge.followedApplicationRefs.isEmpty {
            Divider().overlay(palette.line)
            LabeledContent(followLabel, value: configuration.followsApplication ? "已开启" : "已关闭")
            if configuration.followsApplication {
                LabeledContent("启动方式或地区不符时暂停联网", value: bridge.requiresLaunchHere ? "已开启" : "已关闭")
            }
        }
        if result.protectionChangePending {
            HStack {
                Label("网络保护设置尚未生效", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(warning)
                Spacer()
                Button("重新连接并应用") { Task { await appState.reapplyApplicationProtection() } }
                    .disabled(busy || appState.connection.isBusy || appState.settings.connectionCaptureMode != .applications)
            }
        }
        if result.hasUnsavedApplications {
            Label("路由页有未保存的应用名单修改。", systemImage: "exclamationmark.circle")
                .foregroundStyle(warning)
        }
        if result.choices.isEmpty || result.savedListPending {
            HStack(spacing: 12) {
                if result.savedListPending {
                    Text("当前连接尚未应用已保存的应用名单或接管方式。")
                        .foregroundStyle(palette.subtext)
                }
                if result.choices.isEmpty {
                    Spacer(minLength: 0)
                    Button("打开按应用代理", action: openRouting).controlSize(.small)
                }
            }
        }
    }

    private var followLabel: String {
        macLocation.usesSystemLocation ? "按应用跟随地区设置与网络保护" : "跟随各应用的节点出口"
    }

    @ViewBuilder
    private func environmentReadout(_ choice: LocationHostBridge.Choice, now: Date) -> some View {
        if let environment = bridge.environment(for: choice, now: now) {
            LabeledContent("目标时区", value: environment.timeZoneID)
            Divider().overlay(palette.line)
            LabeledContent("语言与地区", value: environment.languageTag)
            let ready = (bridge.readout?.choices ?? []).filter {
                $0.path.lowercased().hasSuffix(".app") && bridge.sharesTarget(choice, $0, now: now)
                    && appState.applicationLauncher.status(path: $0.path, environment: environment) == .ready
            }
            if ready.count > 1 {
                HStack {
                    Text(ready.map(\.name).joined(separator: "、")).foregroundStyle(palette.subtext)
                    Spacer()
                    Button("设置并打开这 \(ready.count) 个应用…") {
                        showLaunchSettings(ready)
                    }
                    .disabled(busy)
                    .controlSize(.small)
                }
            }
        } else {
            Label("等待有效的应用路由和明确的出口时区", systemImage: "clock")
                .foregroundStyle(warning)
        }
        Divider().overlay(palette.line)
        LabeledContent("硬件标识与系统版本", value: "保留设备原值")
    }

    private func followHelp(_ result: LocationHostBridge.Readout) -> String {
        let dns = appState.settings.isolatesApplicationDNS == true
            ? "各应用通过自己的节点解析域名。"
            : "共享 DNS 经主节点解析，可能影响其他应用。可在「按应用代理」开启独立解析。"
        var sections = [
            bridge.snapshot?.panel("follow", kind: "applications")?.help ?? "点击应用可查看节点、出口和定位。",
            "点「编辑」修改名单和跟随设置。受保护的应用变化时，跃界会重新连接当前的按应用代理。" + dns,
            "开启暂停联网后，若应用未从跃界打开，或时区、语言与节点不符，跃界会暂停该应用联网。保存工作后点「重新打开…」即可恢复。仅限按应用代理，不影响 Chrome 和 Safari。"
        ]
        if macLocation.usesSystemLocation {
            sections.append("Mac 定位对整台 Mac 生效。无需勾选应用、连接 Chrome 或启用 Safari 扩展。")
        } else if browserSetup && result.choices.contains(where: {
            bridge.followedApplicationRefs.contains($0.id) && Bundle(path: $0.path)?.bundleIdentifier == SafariLocationExchange.bundleID
        }) {
            sections.append("Safari 需启用扩展，允许扩展访问当前网站，并允许网站定位。刷新页面后再次请求定位。扩展未生效时，网页仍可能读取本机位置。")
        }
        return sections.joined(separator: "\n\n")
    }

    private func regionHelp(_ choice: LocationHostBridge.Choice) -> String {
        let launch = "在「启动设置」中选择时区和语言，再从跃界打开应用。切换地区后需重新打开。"
        if macLocation.usesSystemLocation { return launch + "\n\n所有应用的定位均由 Mac 系统提供，启动选项不改变坐标。" }
        guard browserSetup else { return launch }
        if Bundle(path: choice.path)?.bundleIdentifier == SafariLocationExchange.bundleID {
            return launch + "\n\nSafari 仅对已授权并请求定位的网页调整语言和地区格式。切换地区后请刷新网页。"
        }
        if bridge.snapshot?.browserPlan?.supports(applicationPath: choice.path) == true {
            return launch + "\n\n请连接浏览器会话以同步网页时区和语言。切换地区后请刷新网页。"
        }
        return launch
    }

    @ViewBuilder
    private func followedApplicationStatus(_ choice: LocationHostBridge.Choice,
                                           judgment: PluginApplicationRoute.Judgment?) -> some View {
        let safari = Bundle(path: choice.path)?.bundleIdentifier == SafariLocationExchange.bundleID
        let browser = safari || bridge.snapshot?.browserPlan?.supports(applicationPath: choice.path) == true
        if !running {
            LocationApplicationStatus("插件已停用", color: .gray)
        } else if macLocation.usesSystemLocation {
            switch macLocation.phase {
            case .active: LocationApplicationStatus("使用 Mac 定位", color: .blue)
            case .waiting: LocationApplicationStatus("系统原有定位 · 等待主节点", color: .gray)
            case .recovery: LocationApplicationStatus("Mac 定位待恢复", color: .orange)
            case .restoring: LocationApplicationStatus("正在恢复系统定位", color: .gray)
            default: LocationApplicationStatus("正在更新 Mac 定位", color: .gray)
            }
            if bridge.blockedApplicationRefs.contains(choice.id) {
                LocationApplicationStatus("已暂停联网", color: .red)
            }
        } else if browser && !macLocation.showsBrowserSetup {
            LocationApplicationStatus("等待 Mac 定位", color: .gray)
        } else if browser && !browserEnabled {
            LocationApplicationStatus("使用系统原有定位", color: .gray)
        } else if bridge.fixedPosition(for: choice) != nil {
            LocationApplicationStatus("已保存网页坐标", color: .blue)
        } else if configuration == nil {
            LocationApplicationStatus("正在读取定位状态", color: .orange)
        } else if configuration?.followsApplication != true {
            LocationApplicationStatus("跟随已关闭", color: .gray)
        } else if safari, let bundle = Bundle(path: choice.path) {
            if !PluginSafariPlan.supportsWebExtension(bundle) {
                LocationApplicationStatus("需要 Safari 18 或更高版本", color: .orange)
            } else if bridge.safariPlan?.supports(applicationPath: choice.path) != true {
                LocationApplicationStatus("更新定位插件以支持 Safari", color: .orange)
            } else {
                SafariLocationCardStatus(session: bridge.safariLocation, judgment: judgment)
            }
        } else if browserSetup, let session = bridge.browserSessions[choice.id] {
            BrowserLocationCardStatus(browser: session, judgment: judgment, busy: busy)
        } else if bridge.blockedApplicationRefs.contains(choice.id) {
            LocationApplicationStatus("已暂停联网", color: .red)
        } else if judgment == .matched {
            LocationApplicationStatus("网络已接管", color: .blue)
                .help("此应用命中当前 TUN 规则。Mac 定位会影响所有获准读取系统定位的应用。")
            if Self.requestsSystemLocation(choice.path) {
                Spacer(minLength: 0)
                Button("定位权限…") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(palette.accent)
                .font(.caption)
                .fixedSize()
                .help("在「定位服务」中管理 \(choice.name) 读取 Mac 位置的权限。")
            }
        } else {
            LocationApplicationStatus.waitingForRoute(judgment)
        }
    }

    @MainActor private static var systemLocationAccess: [String: Bool] = [:]

    /// A purpose string alone is not enough: hardened applications also need the entitlement.
    @MainActor private static func requestsSystemLocation(_ path: String) -> Bool {
        if let known = systemLocationAccess[path] { return known }
        var code: SecStaticCode?
        var info: CFDictionary?
        var allowed = false
        if SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess, let code,
           SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess {
            let entitlements = (info as? [String: Any])?[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
            allowed = entitlements?["com.apple.security.personal-information.location"] as? Bool == true
        }
        systemLocationAccess[path] = allowed
        return allowed
    }


    @ViewBuilder
    private func evidence(_ result: LocationHostBridge.Readout, choice: LocationHostBridge.Choice,
                          connection: PluginConnectionSnapshot) -> some View {
        LabeledContent("当前接管方式", value: result.application.captureMode
            .flatMap(ConnectionCaptureMode.init(rawValue:))?.displayName ?? "未生效")
        Divider().overlay(palette.line)
        LabeledContent("应用路由") { Text((result.applicationJudgments[choice.id] ?? .unavailable).title) }
        Divider().overlay(palette.line)
        LabeledContent("节点出口") {
            Text(connection.routeScope == .directByPolicy ? "当前为策略直连" :
                    connection.observations.isEmpty ? "等待探测" : "已探测")
        }
        Divider().overlay(palette.line)
        LabeledContent("应用实际出口", value: "尚未验证")
        if result.application.captureMode == ConnectionCaptureMode.applications.rawValue {
            Divider().overlay(palette.line)
            LabeledContent("系统 DNS", value: appState.connection.locationProcessRoutes?.isolatesDNS == true
                ? "由各应用的节点解析" : result.protectionActive ? "已配置经主节点解析" : "本地解析")
        }
        if connection.routeScope != .directByPolicy {
            ForEach(["IPv4", "IPv6"], id: \.self) { family in
                Divider().overlay(palette.line)
                LabeledContent(family) {
                    if let observation = connection.observations.first(where: { $0.family == family }) {
                        Text(observation.ip).monospaced().textSelection(.enabled)
                    } else {
                        Text("暂无观测").foregroundStyle(palette.subtext)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func targetReadout(for location: LocationHostBridge.ApplicationLocation, now: Date) -> some View {
        let current = currentTarget(for: location)
        let expired = current?.targetExpiresAt.map { $0 <= now } == true
        if let target = current?.target, !expired {
            let key = cityObservationKey(target)
            let area = ExitMetadataLocalization.exitArea(
                country: target.country, countryCode: target.countryCode, region: target.region, city: target.city,
                latitude: target.latitude, longitude: target.longitude,
                localizedCity: onlineCity?.key == key ? onlineCity?.name : nil,
                showChinese: appState.settings.showChineseNodeMetadata, catalog: cityLibrary.catalog)
            LabeledContent("出口区域", value: area)
            Divider().overlay(palette.line)
            LabeledContent("最近观测") {
                Text(target.observedAt, format: .dateTime.hour().minute().second())
            }
            if let latitude = target.latitude, let longitude = target.longitude {
                Divider().overlay(palette.line)
                DisclosureGroup("显示出口估算坐标") {
                    Text("\(latitude, specifier: "%.4f")，\(longitude, specifier: "%.4f")")
                        .monospacedDigit()
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        } else if current?.targetStatus == .ambiguous {
            if expired {
                Text("部分出口证据已过期，等待重新判断。").foregroundStyle(palette.subtext)
            } else {
                Label("IPv4 和 IPv6 的出口地区有冲突，暂不选择跟随目标。", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(warning)
            }
        } else if current?.targetStatus == .stale || expired {
            Text("出口信息已过期，等待重新探测。").foregroundStyle(palette.subtext)
        } else {
            Text(configuration?.followsApplication == true ? "等待有效的应用代理路由及节点出口观测。" : "跟随已关闭。")
                .foregroundStyle(palette.subtext)
        }
    }

    private func cityObservationKey(for location: LocationHostBridge.ApplicationLocation) -> String {
        currentTarget(for: location)?.target.map(cityObservationKey) ?? ""
    }

    private func cityObservationKey(_ target: PluginEgress) -> String {
        let latitude = target.latitude.map { String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), $0) } ?? ""
        let longitude = target.longitude.map { String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), $0) } ?? ""
        return [target.countryCode ?? "", target.region ?? "", ChineseCityCatalog.baseName(target.city ?? ""), latitude, longitude]
            .joined(separator: "|")
    }

    /// Offline catalog first. A miss with coordinates uses the same online geocoder as node exit cities.
    private func resolveMissingCity(for location: LocationHostBridge.ApplicationLocation) async {
        guard appState.settings.showChineseNodeMetadata,
              let target = currentTarget(for: location)?.target else { return }
        let key = cityObservationKey(target)
        if cityLibrary.catalog.name(for: target.city, countryCode: target.countryCode, region: target.region,
                                     latitude: target.latitude, longitude: target.longitude) != nil {
            return
        }
        let metadata = NodeExitMetadata(ip: target.ip, city: target.city, countryCode: target.countryCode,
                                        region: target.region, latitude: target.latitude, longitude: target.longitude)
        let allowChinese = appState.settings.showChineseNodeMetadata
        let resolved = await ChineseCityResolver.shared.resolve(metadata) { @MainActor in allowChinese }
        guard !Task.isCancelled, let name = ChineseCityCatalog.chineseName(resolved.localizedCity) else { return }
        onlineCity = (key, name)
    }

    private func currentTarget(for location: LocationHostBridge.ApplicationLocation) -> LocationHostReadout? {
        guard running, manager.records[id]?.grants.contains(.egress) == true,
              manager.records[id]?.grants.contains(.connectionEvents) == true else { return nil }
        return location.state
    }
}

/// Browsing only changes which application's evidence is shown below the list.
private struct FollowedApplicationRow<Status: View>: View {
    let choice: LocationHostBridge.Choice
    let node: String
    let palette: PluginPalette
    let current: Bool
    let multiple: Bool
    let inspect: () -> Void
    @ViewBuilder var status: () -> Status

    var body: some View {
        HStack(spacing: 12) {
            if multiple {
                Button(action: inspect) { identity }
                    .buttonStyle(.plain)
                    .accessibilityLabel("查看 \(choice.name) 的定位信息")
                    .accessibilityValue(node)
                    .accessibilityAddTraits(current ? .isSelected : [])
            } else {
                identity
            }
            HStack(spacing: 6) { status() }
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
        }
    }

    private var identity: some View {
        HStack(spacing: 10) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: choice.path))
                .resizable().frame(width: 28, height: 28).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(choice.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    if multiple {
                        Image(systemName: current ? "chevron.down" : "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(current ? palette.accent : palette.subtext)
                    }
                }
                Text(node).font(.caption).foregroundStyle(palette.subtext)
                    .lineLimit(1).truncationMode(.middle).help(node)
            }
            Spacer(minLength: 0)
        }
        .frame(minWidth: 120, alignment: .leading)
        .contentShape(Rectangle())
    }
}

private struct LocationFollowEditor: View {
    @ObservedObject var bridge: LocationHostBridge
    let palette: PluginPalette
    let original: LocationFollowDraft
    let followLabel: String
    let openRouting: () -> Void
    @State var draft: LocationFollowDraft
    @Environment(\.dismiss) private var dismiss
    @State private var saving = false
    @State private var failed = false

    var body: some View {
        let choices = bridge.readout?.choices ?? []
        let stale = bridge.followSettings != original
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("编辑跟随设置").font(.title3.weight(.semibold))
                Spacer()
                Text("已选 \(draft.references.count) 个应用").foregroundStyle(palette.subtext)
            }
            if choices.isEmpty {
                Text("请先在「按应用代理」中添加应用。").foregroundStyle(palette.subtext)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), spacing: 12)], spacing: 12) {
                        ForEach(choices) { choice in
                            Toggle(isOn: selection(for: choice.id)) {
                                HStack(spacing: 8) {
                                    Image(nsImage: NSWorkspace.shared.icon(forFile: choice.path))
                                        .resizable().frame(width: 24, height: 24).accessibilityHidden(true)
                                    Text(choice.name).lineLimit(1).truncationMode(.middle)
                                }
                            }
                            .toggleStyle(.checkbox)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .help(choice.name)
                        }
                    }
                    .padding(4)
                }
                .frame(height: min(260, CGFloat((choices.count + 1) / 2) * 36 + 2))
            }
            Divider().overlay(palette.line)
            Toggle(followLabel, isOn: Binding(
                get: { draft.selection.enabled }, set: { draft.enabled = $0 }
            ))
            .disabled(draft.references.isEmpty)
            Toggle("启动方式或地区不符时暂停联网", isOn: $draft.requiresLaunchHere)
                .disabled(!draft.selection.enabled)
            if !saving && (stale || failed) {
                Label(stale ? "跟随设置已变化，请取消后重新编辑。" : "未能保存跟随设置，请检查应用名单后重试。",
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(palette.text)
            } else if draft.protectedReferences != original.protectedReferences {
                Text("如果正在使用按应用代理，保存后会重新连接。").foregroundStyle(palette.subtext)
            }
            HStack {
                Button("打开按应用代理") {
                    dismiss()
                    openRouting()
                }
                .disabled(draft != original)
                Spacer()
                if saving { ProgressView().controlSize(.small) }
                Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    saving = true
                    failed = false
                    Task {
                        defer { saving = false }
                        if await bridge.saveFollowSettings(draft, replacing: original) { dismiss() }
                        else { failed = true }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(stale || draft == original || bridge.isConfiguring)
            }
        }
        .padding(20)
        .frame(width: 520)
        .foregroundStyle(palette.text)
        .background { PluginBackdrop(palette: palette) }
        .tint(palette.accent)
        .disabled(saving)
        .interactiveDismissDisabled(saving)
    }

    private func selection(for id: String) -> Binding<Bool> {
        Binding(get: { draft.references.contains(id) }, set: { selected in
            if selected && !draft.references.contains(id) { draft.references.append(id) }
            else if !selected { draft.references.removeAll { $0 == id } }
        })
    }
}

private struct SavedBrowserRow<Status: View>: View {
    let id: String
    let choice: LocationHostBridge.Choice?
    let position: FixedLocationPosition
    let palette: PluginPalette
    let editable: Bool
    let edit: () -> Void
    let remove: () -> Void
    @ViewBuilder var status: () -> Status

    var body: some View {
        HStack(spacing: 10) {
            if let choice {
                Image(nsImage: NSWorkspace.shared.icon(forFile: choice.path))
                    .resizable().frame(width: 28, height: 28)
            } else {
                Image(systemName: "questionmark.app").frame(width: 28, height: 28)
            }
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 9) {
                    Text(choice?.name ?? id + " · 未安装").fontWeight(.medium)
                        .truncationMode(.middle).layoutPriority(1)
                    status()
                }
                .lineLimit(1)
                Text("\(position.latitude, specifier: "%.6f"), \(position.longitude, specifier: "%.6f")")
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .monospacedDigit().foregroundStyle(palette.subtext).textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button("编辑", action: edit).disabled(!editable)
                .help(editable ? "编辑此浏览器的坐标" : "请先开启浏览器独立定位并确认已安装该浏览器")
            Button(role: .destructive, action: remove) {
                Image(systemName: "trash")
            }
            .help("移除指定坐标").accessibilityLabel("移除 \(choice?.name ?? id) 的指定坐标")
        }
        .buttonStyle(.bordered).controlSize(.small)
    }
}

private struct FixedLocationCard: View {
    @ObservedObject var bridge: LocationHostBridge
    @ObservedObject var controller: MacLocationController
    let palette: PluginPalette
    let grants: Set<PluginPermission>
    let busy: Bool
    @Binding var editor: FixedLocationEditorState
    @Binding var saving: Bool
    @State private var choosing = false

    var body: some View {
        PluginBayCard(title: bridge.snapshot?.panel("fixed", kind: "coordinates")?.title ?? "指定坐标", icon: "mappin.and.ellipse", palette: palette) {
            if let snapshot = bridge.snapshot {
                LabeledContent("Mac 定位来源", value: bridge.fixedMac == nil ? "跟随主节点" : "指定坐标")
                if let position = bridge.fixedMac {
                    LabeledContent("纬度、经度") {
                        Text("\(position.latitude, specifier: "%.6f"), \(position.longitude, specifier: "%.6f")")
                            .monospacedDigit().textSelection(.enabled)
                    }
                    if controller.phase == .off {
                        Text("本次会话已指定坐标，开启「Mac 定位」后生效。").foregroundStyle(palette.subtext)
                    }
                }
                let count = snapshot.fixedBrowsers.count
                if count > 0 {
                    LabeledContent("浏览器独立坐标", value: "已保存 \(count) 项")
                }
            } else {
                Text("正在读取定位来源…").foregroundStyle(palette.subtext)
            }
        } accessory: {
            UsageHelpButton(title: "指定坐标", text: bridge.snapshot?.panel("fixed", kind: "coordinates")?.help ?? "无需连接节点。选择应用只会切换草稿。Mac 定位仅用于本次插件会话，影响所有有定位权限的应用。支持的浏览器可单独保存网页坐标，不改变出口 IP。")
            Button("编辑") { editor.begin() }
                .accessibilityLabel("编辑指定坐标")
                .disabled(busy || saving || bridge.snapshot == nil || editor.isEditing)
                .controlSize(.small)
        }
        .sheet(isPresented: Binding(
            get: { editor.isEditing },
            set: { presented in
                if !presented, editor.isEditing { editor.cancel() }
            }
        )) {
            editorSheet
        }
    }

    private var editorSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("编辑指定坐标")
                .font(.headline)
            editForm
            HStack {
                Button("取消", role: .cancel) { editor.cancel() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(saving)
                Spacer()
            }
        }
        .padding(22)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
        .interactiveDismissDisabled(saving)
    }

    @ViewBuilder private var editForm: some View {
        let selection = editor.selection
        let choices = bridge.fixedBrowserChoices
        let browsers = bridge.snapshot?.fixedBrowsers ?? [:]
        let independent = grants.contains(.browserTest)
        let paths = choices.reduce(into: [String: String]()) { result, item in
            if let id = Bundle(path: item.path)?.bundleIdentifier { result[id] = item.path }
        }
        let available = selection.available(browserIDs: Set(paths.keys))
        let targets = available.targets(browserEnabled: independent)
        let selected = targets.browserIDs
        let unavailable = selection.items.subtracting(available.items)
        let allowed = grants.isSuperset(of: [.connectionEvents, .egress])
        let needsBrowserAccess = !selected.isEmpty && !independent
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text("应用范围").foregroundStyle(palette.subtext)
                Spacer(minLength: 0)
                Text(selectionTitle(available, choices: choices)).lineLimit(1).truncationMode(.middle)
                Button("选择应用…") { choosing = true }
                    .controlSize(.small).fixedSize().disabled(saving).help("选择已安装的应用，无需连接节点")
            }
            if !unavailable.isEmpty && !available.items.isEmpty {
                let names = unavailable.map { displayName($0, choices: choices) }.sorted().joined(separator: "、")
                Label("已跳过不可用的应用（\(names)），仅更改其余所选应用。", systemImage: "exclamationmark.circle")
                    .fixedSize(horizontal: false, vertical: true)
            }
            if targets != available {
                Label("所选浏览器共享 Mac 定位，已保存的网页坐标不会更改。其他有定位权限的应用也会受到影响。",
                      systemImage: "desktopcomputer")
                    .fixedSize(horizontal: false, vertical: true)
            } else if available.usesMac && !available.isSystemOnly {
                Label(selected.isEmpty
                      ? "这些应用共享 Mac 定位，未勾选但有定位权限的应用也会受到影响。"
                      : "Mac 定位也会影响未勾选的应用。所选浏览器的网页坐标会单独保存，在关闭 Mac 定位后生效。",
                      systemImage: "desktopcomputer")
                    .foregroundStyle(palette.text).fixedSize(horizontal: false, vertical: true)
            }
            if needsBrowserAccess {
                Button("改用 Mac 上所有应用") { editor.selection = FixedLocationSelection() }
                    .disabled(saving)
            }
            FixedLocationEditor(controller: controller, palette: palette, selection: selection, targets: targets,
                                browserName: { id in
                                    choices.first { Bundle(path: $0.path)?.bundleIdentifier == id }?.name ?? id
                                },
                                fixedMac: bridge.fixedMac, browsers: browsers, installed: !targets.items.isEmpty,
                                authorized: (!targets.usesMac || allowed) && !needsBrowserAccess,
                                needsBrowserAccess: needsBrowserAccess, busy: busy || bridge.snapshot == nil,
                                drafts: $editor.drafts, saving: $saving, didSave: { editor.finish() }) { position, restore in
                await bridge.setFixedPosition(position, for: targets, restoreFirst: restore)
            }
        }
        .sheet(isPresented: $choosing) {
            FixedLocationPicker(palette: palette, browserPaths: paths,
                                choose: { editor.selection = $0; choosing = false }, draft: available)
        }
    }

    private func selectionTitle(_ available: FixedLocationSelection, choices: [LocationHostBridge.Choice]) -> String {
        guard !available.items.isEmpty else { return "请选择应用" }
        if available.items.count > 2 { return "已选 \(available.items.count) 个应用" }
        return available.items.map { displayName($0, choices: choices) }.sorted().joined(separator: "、")
    }

    private func displayName(_ scope: FixedLocationScope, choices: [LocationHostBridge.Choice]) -> String {
        switch scope {
        case .mac: return "Mac 上所有应用"
        case .browser(let id): return choices.first { Bundle(path: $0.path)?.bundleIdentifier == id }?.name ?? id
        case .application(_, let name): return name
        }
    }
}

private struct FixedLocationPicker: View {
    let palette: PluginPalette
    let browserPaths: [String: String]
    let choose: (FixedLocationSelection) -> Void
    @State var draft: FixedLocationSelection
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [ApplicationPickerEntry] = []
    @State private var loading = true
    @State private var query = ""
    @State private var browse = false
    @State private var error: String?
    @State private var hovered: FixedLocationScope?
    @FocusState private var searching: Bool

    private var results: [ApplicationPickerEntry] {
        query.isEmpty ? entries : entries.filter { $0.matches(query) }
    }

    private var visibleApps: Set<FixedLocationScope> {
        Set(results.map { FixedLocationScope($0, browserPaths: browserPaths) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("选择应用").font(.title3.weight(.semibold))
                Spacer()
                Text(draft.isSystemOnly ? "已选 Mac 定位" : "已选 \(draft.items.count) 个应用")
                    .monospacedDigit().foregroundStyle(palette.subtext)
            }
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(palette.subtext)
                TextField("搜索已安装的应用", text: $query)
                    .textFieldStyle(.plain).focused($searching)
                    .onSubmit {
                        if !query.isEmpty, let first = results.first {
                            draft.toggle(FixedLocationScope(first, browserPaths: browserPaths))
                        }
                    }
                if !query.isEmpty {
                    Button { query = ""; searching = true } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel("清除搜索")
                }
            }
            .padding(9).background(palette.card, in: RoundedRectangle(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.line) }
            HStack(spacing: 12) {
                Text(query.isEmpty ? "已安装 \(entries.count) 个应用" : "搜索结果 \(results.count) 个")
                    .foregroundStyle(palette.subtext)
                Spacer()
                Button("全选") { draft.selectAll(visibleApps) }
                    .help("勾选当前列表中的所有应用")
                Button("反选") { draft.invert(visibleApps) }
                    .help("反转当前列表的勾选状态")
            }
            .buttonStyle(.plain).foregroundStyle(palette.accent)
            .disabled(loading || results.isEmpty)
            grid.id(query)
            Label("标记的浏览器可单独定位。Mac 定位也会影响未勾选的授权应用。", systemImage: "globe")
                .font(.callout).foregroundStyle(palette.subtext).fixedSize(horizontal: false, vertical: true)
            if let error { Text(error).foregroundStyle(palette.text).font(.callout) }
            HStack {
                Button("从其他位置选择…") { browse = true }.disabled(loading)
                Button { draft.toggle(.mac) } label: {
                    Label("仅用 Mac 定位", systemImage: draft.isSystemOnly ? "checkmark.circle.fill" : "desktopcomputer")
                }
                .help("切换到整台 Mac，不修改各浏览器已保存的网页坐标")
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button { choose(draft) } label: {
                    Text("确认").foregroundStyle(draft.items.isEmpty ? palette.subtext : palette.onAccent)
                }
                .buttonStyle(.borderedProminent).disabled(draft.items.isEmpty || loading)
            }
        }
        .padding(20).frame(width: 560)
        .foregroundStyle(palette.text).tint(palette.accent)
        .background { PluginBackdrop(palette: palette) }
        .task {
            searching = true
            let directories = FileManager.default.urls(for: .applicationDirectory, in: [.userDomainMask, .localDomainMask, .systemDomainMask])
                + [URL(fileURLWithPath: "/System/Applications")]
            var extras = browserPaths.values.map { URL(fileURLWithPath: $0) }
            for case .application(let path, _) in draft.items { extras.append(URL(fileURLWithPath: path)) }
            entries = await ApplicationPickerEntry.installed(in: Array(Set(directories)), including: extras)
            let available = Set(entries.map { FixedLocationScope($0, browserPaths: browserPaths) })
            draft.retainPickerEntries(available)
            loading = false
        }
        .fileImporter(isPresented: $browse, allowedContentTypes: [.applicationBundle]) { result in
            guard case .success(let url) = result, let entry = ApplicationPickerEntry.installed(at: url) else {
                error = "无法读取应用，请重新选择有效的 .app。"
                return
            }
            if !entries.contains(where: { $0.id == entry.id }) { entries.insert(entry, at: 0) }
            draft.selectAll([FixedLocationScope(entry, browserPaths: browserPaths)])
            error = nil
            query = ""
        }
    }

    private var grid: some View {
        let matches = results
        return ScrollView {
            if loading {
                ProgressView().padding(.top, 120)
            } else if matches.isEmpty {
                Text("未找到匹配的应用").foregroundStyle(palette.subtext).padding(.top, 120)
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 5), spacing: 8) {
                    ForEach(matches) { entry in
                        let scope = FixedLocationScope(entry, browserPaths: browserPaths)
                        tile(entry.name, scope: scope, path: entry.id)
                    }
                }
                .padding(.trailing, 6)
            }
        }
        .frame(maxWidth: .infinity).frame(height: 310)
    }

    private func tile(_ name: String, scope: FixedLocationScope, path: String) -> some View {
        let current = draft.items.contains(scope)
        let browser = scope.pluginIdentifier != "mac"
        return Button { draft.toggle(scope) } label: {
            VStack(spacing: 5) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: path))
                    .resizable().renderingMode(.original).scaledToFit().frame(width: 42, height: 42)
                Text(name).font(.callout).lineLimit(2).multilineTextAlignment(.center)
                    .frame(height: 32, alignment: .top)
            }
            .padding(.top, 11).padding(.horizontal, 4)
            .frame(maxWidth: .infinity, minHeight: 96)
            .background(current ? palette.accent.opacity(0.14) : (hovered == scope ? palette.line : palette.card),
                        in: RoundedRectangle(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10).strokeBorder(current ? palette.accent : palette.cardBorder)
            }
            .overlay(alignment: .topTrailing) {
                Image(systemName: current ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(current ? palette.accent : palette.subtext.opacity(0.55)).padding(5)
            }
            .overlay(alignment: .topLeading) {
                if browser { Image(systemName: "globe").foregroundStyle(palette.accent).padding(5) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { hovered = scope } else if hovered == scope { hovered = nil }
        }
        .accessibilityLabel(name + (browser ? "，网页定位" : "，共享 Mac 定位"))
        .accessibilityAddTraits(current ? .isSelected : [])
        .help(path)
    }

}

private struct FixedLocationEditor: View {
    typealias Axis = FixedLocationDraft.Axis
    @ObservedObject var controller: MacLocationController
    let palette: PluginPalette
    let selection: FixedLocationSelection
    let targets: FixedLocationSelection
    let browserName: (String) -> String
    let fixedMac: FixedLocationPosition?
    let browsers: [String: FixedLocationPosition]
    let installed: Bool
    let authorized: Bool
    let needsBrowserAccess: Bool
    let busy: Bool
    @Binding var drafts: FixedLocationDrafts
    @Binding var saving: Bool
    let didSave: () -> Void
    let save: (FixedLocationPosition?, Bool) async -> FixedLocationWriteResult

    @State private var feedback: String?
    @State private var pendingChange: FixedLocationChange?
    @FocusState private var focused: Axis?

    private var mac: Bool { targets.usesMac }
    private var hasSaved: Bool {
        (mac && fixedMac != nil) || !targets.browserIDs.isDisjoint(with: browsers.keys)
    }
    private var saved: FixedLocationPosition? {
        targets.commonPosition(mac: fixedMac, browsers: browsers)
    }
    private var draft: FixedLocationDraft {
        get { drafts[selection] ?? FixedLocationDraft(saved) }
        nonmutating set {
            drafts[selection] = newValue == FixedLocationDraft(saved) ? nil : newValue
            feedback = nil
        }
    }
    private func change(to position: FixedLocationPosition?) -> FixedLocationChange {
        FixedLocationChange(targets: targets, position: position, mac: fixedMac,
                            browsers: browsers, macEnabled: controller.isEnabled)
    }
    private var locked: Bool {
        busy || saving || (mac && (controller.awaitingPlugin || controller.dialog != nil ||
            ![.off, .active, .waiting].contains(controller.phase)))
    }
    private var canSave: Bool {
        !locked && installed && authorized && draft.position != nil && draft.position != saved
    }
    private var canEnable: Bool {
        guard mac, installed, controller.canStart, !controller.switchIsOn,
              controller.phase == .off, let target = controller.target, let saved else { return false }
        return target.isFixed && draft.position == saved
            && target.fix.latitude == saved.latitude && target.fix.longitude == saved.longitude
    }
    private var actionTitle: String {
        if let position = draft.position, change(to: position).confirmsOverwrite { return "批量保存…" }
        if !mac { return controller.usesSystemLocation ? "保存坐标" : "应用坐标" }
        if controller.isEnabled && (draft.position == nil || change(to: draft.position).restoreMac) {
            return fixedMac == nil ? "切换到指定坐标…" : "更改坐标…"
        }
        if !targets.browserIDs.isEmpty { return "保存坐标" }
        return "设为定位来源"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            status
                .foregroundStyle(palette.subtext)
                .fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .top, spacing: 16) {
                field(.latitude, text: Binding(get: { draft.latitude }, set: { draft.latitude = $0 }))
                field(.longitude, text: Binding(get: { draft.longitude }, set: { draft.longitude = $0 }))
            }
            .disabled(saving)
            if let feedback {
                Label(feedback, systemImage: "exclamationmark.circle").foregroundStyle(warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { editing; Spacer(minLength: 10); actions }
                VStack(alignment: .trailing, spacing: 10) {
                    editing.frame(maxWidth: .infinity, alignment: .leading)
                    actions
                }
            }
        }
        .onAppear { focused = .latitude }
        .onChange(of: selection) { _ in
            focused = .latitude
            drafts.discardUnchanged(mac: fixedMac, browsers: browsers)
            feedback = nil
        }
        .alert(confirmationTitle, isPresented: Binding(
            get: { pendingChange != nil }, set: { if !$0 { pendingChange = nil } }
        ), presenting: pendingChange) { change in
            Button("取消", role: .cancel) {}
            if change.removesBrowsers {
                Button(change.changesMac ? "移除并切换" : "移除", role: .destructive) { commit(change) }
            } else if change.confirmsOverwrite {
                Button(change.restoreMac ? "关闭并覆盖" : "确认覆盖", role: .destructive) { commit(change) }
            } else {
                Button("关闭并切换") { commit(change) }
            }
        } message: { change in
            Text(confirmationMessage(change))
        }
    }

    private var confirmationTitle: String {
        if let change = pendingChange {
            if change.removesBrowsers {
                return change.changesMac ? "移除网页坐标并切换 Mac 定位来源？" : "移除网页坐标？"
            }
            if change.confirmsOverwrite {
                return change.changesMac ? "覆盖网页坐标并切换 Mac 定位来源？" : "覆盖已保存的网页坐标？"
            }
        }
        return "切换 Mac 定位来源？"
    }

    private func confirmationMessage(_ change: FixedLocationChange) -> String {
        var lines: [String] = []
        if change.restoreMac {
            lines.append("将先关闭 Mac 定位并恢复原有设置。恢复时会短暂重启所有账户的偏好缓存和定位服务。重新开启时需确认新位置。")
        }
        if change.changesMac {
            let next = change.position.map { "\($0.latitude), \($0.longitude)" } ?? "跟随主节点"
            lines.append("Mac 定位来源将切换为「\(next)」。")
        } else {
            lines.append("Mac 定位保持不变。")
        }
        if change.confirmsOverwrite, let position = change.position {
            let replaced = change.previousBrowsers.keys.sorted().map(browserName).joined(separator: "、")
            let added = change.browserIDs.filter { change.previousBrowsers[$0] == nil }.map(browserName)
            lines.append("将覆盖 \(replaced) 的网页坐标。")
            if !added.isEmpty { lines.append("将为 \(added.joined(separator: "、")) 新增网页坐标。") }
            lines.append("新的网页坐标为 \(position.latitude), \(position.longitude)。")
        } else if !change.browserIDs.isEmpty {
            let names = change.browserIDs.map(browserName).joined(separator: "、")
            lines.append(change.removesBrowsers ? "将移除 \(names) 的指定坐标和相关草稿。" : "将同步更新 \(names) 的指定坐标。")
        }
        return lines.joined(separator: "\n")
    }

    private var warning: Color {
        palette.scheme == .dark ? Color(red: 1, green: 0.74, blue: 0.40) : Color(red: 0.52, green: 0.32, blue: 0.04)
    }

    @ViewBuilder private var status: some View {
        if !authorized {
            Label(needsBrowserAccess ? "请先开启上方的「浏览器独立定位」。" : "请更新虚拟定位插件后重试。",
                  systemImage: "lock").foregroundStyle(warning)
        } else if !installed {
            Label("所选应用已不可用，请重新选择。",
                  systemImage: "exclamationmark.circle")
        } else if mac && controller.phase == .recovery {
            Label("请先在「Mac 定位」中恢复原有设置。", systemImage: "exclamationmark.triangle").foregroundStyle(warning)
        } else if mac && controller.phase == .restoring {
            Label("正在恢复原有设置…", systemImage: "clock")
        } else if hasSaved && saved == nil {
            Label("所选应用的坐标不同，保存后将统一使用新坐标。", systemImage: "mappin.and.ellipse")
        } else if !mac && controller.usesSystemLocation {
            if let saved, draft.position != saved {
                Label("更改尚未保存，关闭 Mac 定位后仍使用原坐标。", systemImage: "pencil")
                    .foregroundStyle(warning)
            } else {
                Label(saved == nil ? "可先保存，关闭 Mac 定位后生效。" : "坐标已保存，关闭 Mac 定位后生效。", systemImage: "clock")
            }
        } else if let saved {
            let state = mac ? (controller.phase == .active ? "正在使用指定坐标" : "已设为定位来源") : "已保存网页坐标"
            if draft.position == saved {
                Label(state, systemImage: "checkmark.circle")
            } else {
                Label("\(state) · \(saved.latitude, specifier: "%.6f"), \(saved.longitude, specifier: "%.6f")",
                      systemImage: "checkmark.circle").monospacedDigit().textSelection(.enabled)
            }
        } else if mac && controller.phase == .active, let target = controller.target, !target.isFixed {
            Label("跟随主节点 · \(target.area)", systemImage: "location.fill")
        } else if mac && controller.phase == .waiting {
            Label("正在等待主节点，也可直接指定坐标。", systemImage: "clock")
        } else {
            Label(mac ? "无需连接节点，坐标仅在本次插件会话有效。" : "仅更改网页位置，不改变出口 IP。", systemImage: mac ? "mappin" : "globe")
        }
    }

    private func field(_ axis: Axis, text: Binding<String>) -> some View {
        let active = focused == axis
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        let error = draft.error(for: axis)
        let showError = error != nil && (!active || !["-", "−", ".", "-.", "−."].contains(text.wrappedValue))
        let border = showError ? warning : (active ? palette.accent : palette.line)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text(axis.label).fontWeight(.medium)
                TextField(axis.label, text: text, prompt: Text(axis.range).foregroundColor(palette.subtext))
                    .textFieldStyle(.plain)
                    .accessibilityLabel(axis.label)
                    .accessibilityHint(axis.range)
                    .focused($focused, equals: axis)
                    .onSubmit {
                        if axis == .latitude { focused = .longitude }
                        else if canSave, let position = draft.position { request(position) }
                        else { endEditing() }
                    }
                    .onExitCommand { endEditing() }
                    .frame(minHeight: 28)
                    .padding(.horizontal, 9)
                    .background { Color.clear.contentShape(Rectangle()).onTapGesture { focused = axis } }
                    .font(.body.monospacedDigit())
                    .background(palette.card, in: shape)
                    .overlay { shape.strokeBorder(border, lineWidth: active ? 1.5 : 1).allowsHitTesting(false) }
            }
            if showError, let error {
                Text(error).foregroundStyle(warning).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func endEditing() {
        focused = nil
    }

    private var editing: some View {
        HStack(spacing: 12) {
            Button {
                endEditing()
                guard let value = NSPasteboard.general.string(forType: .string),
                      let pair = FixedLocationDraft.pasted(value) else {
                    feedback = "请复制「纬度, 经度」或含坐标的苹果地图链接。"
                    return
                }
                draft = pair
            } label: {
                Label("粘贴坐标", systemImage: "doc.on.clipboard")
            }
            .help("粘贴纬度、经度或苹果地图链接，仅填入输入框")
            if draft != FixedLocationDraft(saved) {
                Button(saved == nil ? "清空" : "撤销编辑") {
                    drafts[selection] = nil
                    feedback = nil
                    endEditing()
                }
            }
        }
        .buttonStyle(.plain).foregroundStyle(palette.accent).disabled(saving).fixedSize()
    }

    private var actions: some View {
        HStack(spacing: 8) {
            if saving { ProgressView().controlSize(.small) }
            if hasSaved {
                let removal = change(to: nil)
                let title = removal.removesBrowsers ? "移除坐标" : "跟随主节点"
                Button(title + (removal.requiresConfirmation ? "…" : "")) { request(nil) }
                    .disabled(locked || (removal.restoreMac && !authorized))
            }
            if canEnable {
                Button { controller.setSwitch(true) } label: {
                    Text("开启 Mac 定位…").foregroundStyle(locked || !authorized ? palette.subtext : palette.onAccent)
                }
                .buttonStyle(.borderedProminent).disabled(locked || !authorized)
            } else if saved == nil || draft.position != saved {
                Button {
                    if let position = draft.position { request(position) }
                } label: {
                    Text(actionTitle).foregroundStyle(canSave ? palette.onAccent : palette.subtext)
                }
                .buttonStyle(.borderedProminent).disabled(!canSave)
            }
        }
        .fixedSize()
    }

    private func request(_ position: FixedLocationPosition?) {
        guard !locked else { return }
        endEditing()
        let requested = change(to: position)
        if requested.requiresConfirmation {
            pendingChange = requested
        } else {
            commit(requested)
        }
    }

    private func commit(_ requested: FixedLocationChange) {
        guard !locked else { return }
        guard requested == change(to: requested.position),
              requested.position == nil || (canSave && requested.position == draft.position) else {
            feedback = "定位设置已变化，请核对后重试。"
            return
        }
        let key = selection
        drafts.discardUnchanged(mac: fixedMac, browsers: browsers)
        saving = true
        feedback = nil
        Task {
            defer { saving = false }
            let result = await save(requested.position, requested.restoreMac)
            if requested.removesBrowsers {
                drafts.discardEdits(forRemovedBrowsers: Set(result.completed).intersection(requested.browserIDs))
            }
            if result.succeeded {
                drafts[key] = nil
                didSave()
            } else if key == selection {
                feedback = "未确认本次保存，已保留草稿。请核对当前设置后重试。"
            }
        }
    }
}

private struct LocationLaunchRow: View {
    @ObservedObject var bridge: LocationHostBridge
    @ObservedObject var launcher: ApplicationLauncher
    let choice: LocationHostBridge.Choice
    let busy: Bool
    let showSettings: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 3)) { timeline in
            let environment = bridge.environment(for: choice, now: timeline.date)
            let status = launcher.status(path: choice.path, environment: environment)
            let reopen = status == .needsRestart || bridge.blockedApplicationRefs.contains(choice.id)
            HStack(spacing: 6) {
                switch status {
                case .launching:
                    Text("正在打开…")
                case _ where bridge.blockedApplicationRefs.contains(choice.id):
                    Text(bridge.hasRegionMismatch(choice) ? "时区或语言与节点不符" : "未从跃界打开")
                        .foregroundStyle(.red)
                case .launched:
                    Text("设置已生效")
                case .needsRestart:
                    Text("时区或语言与节点不符").foregroundStyle(.orange)
                case .alreadyRunning:
                    if environment != nil && bridge.browserSessions[choice.id]?.regularChrome?.acceptedEnvironment != environment {
                        Text("重新打开后生效")
                            .help("应用正在运行，重新打开后使用节点设置。")
                    } else {
                        Text("运行中")
                    }
                case .ready:
                    Text("未运行")
                }
                Spacer(minLength: 0)
                if bridge.snapshot?.location?.followsApplication == true {
                    Button(action: showSettings) {
                        Label(reopen ? "重新打开…" : "启动设置…", systemImage: reopen ? "arrow.clockwise" : "slider.horizontal.3")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                    .fixedSize()
                    .controlSize(.small)
                    .disabled(busy || status == .launching)
                    .help("\(reopen ? "退出并重新打开" : "设置并打开") \(choice.name)")
                    .accessibilityLabel(reopen ? "重新打开 \(choice.name)" : "\(choice.name) 启动设置")
                }
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .frame(minHeight: 20)
    }
}

private struct LocationApplicationStatus: View {
    let title: LocalizedStringKey
    let color: Color
    @Environment(\.colorScheme) private var scheme

    init(_ title: LocalizedStringKey, color: Color) {
        self.title = title
        self.color = color
    }

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
            Text(title)
                .font(.caption)
                .foregroundStyle(PluginPalette(scheme: scheme).subtext)
        }
        .frame(minHeight: 20, alignment: .leading)
        .help(Text(title))
    }

    static func waitingForRoute(_ judgment: PluginApplicationRoute.Judgment?) -> Self {
        switch judgment {
        case .matched: Self("等待有效的出口坐标", color: .orange)
        case .unavailable, .unrecognized: Self(judgment?.title ?? "连接不可用", color: .red)
        case .directByPolicy: Self("按生效策略直连", color: .gray)
        default: Self(judgment?.title ?? "等待应用路由", color: .orange)
        }
    }
}

private struct SafariLocationCardStatus: View {
    @ObservedObject var session: SafariLocationSession
    let judgment: PluginApplicationRoute.Judgment?
    var fixed = false

    var body: some View {
        HStack(spacing: 6) {
            switch session.phase {
            case .inactive, .waiting:
                if fixed { LocationApplicationStatus("等待 Safari 扩展连接", color: .orange) }
                else { LocationApplicationStatus.waitingForRoute(judgment) }
            case .requiresSigning: LocationApplicationStatus("无法访问 Safari 共享容器", color: .orange)
                    .help("请检查应用与扩展的签名和共享容器。")
            case .requiresExtension: LocationApplicationStatus("未检测到已启用的扩展", color: .orange)
            case .ready: LocationApplicationStatus("扩展已启用", color: .blue)
            case .sent: LocationApplicationStatus("坐标已发出，网页未确认", color: .blue)
            case .active: LocationApplicationStatus("网页已接收坐标", color: .green)
            case .failed: LocationApplicationStatus("Safari 定位连接失败", color: .red)
            }
            Spacer(minLength: 0)
            if session.phase != .requiresSigning {
                Button { session.openExtensionSettings() } label: {
                    Image(systemName: "ellipsis.circle")
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("打开 Safari 扩展设置")
                .help("在 Safari 中启用扩展，并允许需要定位的网站访问扩展和位置。")
            }
        }
    }
}

private struct BrowserLocationCardStatus: View {
    @ObservedObject var browser: PluginBrowserSession
    let judgment: PluginApplicationRoute.Judgment?
    let busy: Bool
    var fixed = false

    private var waiting: LocationApplicationStatus {
        fixed ? LocationApplicationStatus("等待应用指定坐标", color: .orange) : .waitingForRoute(judgment)
    }

    var body: some View {
        if let regularChrome = browser.regularChrome {
            RegularChromeLocationRow(chrome: regularChrome, busy: busy,
                                     waiting: browser.phase == .waiting ? waiting : nil,
                                     isolatedBrowser: fixed ? browser : nil)
        } else {
            HStack(spacing: 6) {
                switch browser.phase {
                case .waiting: waiting
                case .ready: LocationApplicationStatus("待启动浏览器测试", color: .orange)
                case .applying: LocationApplicationStatus("正在应用网页坐标", color: .orange)
                case .active:
                    if browser.acceptedEnvironment != nil {
                        LocationApplicationStatus("浏览器已接受坐标和地区设置", color: .green)
                    } else {
                        LocationApplicationStatus("隔离浏览器坐标已应用", color: .green)
                    }
                case .failed: LocationApplicationStatus("浏览器测试连接失败", color: .red)
                }
                if browser.phase == .ready || browser.phase == .failed {
                    Spacer(minLength: 0)
                    Menu {
                        Button("在隔离浏览器中测试") { browser.open() }
                            .disabled(busy)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel("浏览器定位操作")
                    .help("浏览器定位操作")
                }
            }
        }
    }
}

private struct RegularChromeLocationRow: View {
    @ObservedObject var chrome: RegularChromeLocation
    let busy: Bool
    let waiting: LocationApplicationStatus?
    var isolatedBrowser: PluginBrowserSession? = nil
    @State private var showsGuide = false
    @State private var picksFileAfterGuide = false
    @State private var guideFeedback: String?

    private static let guideTitle = "Chrome 虚拟定位"
    private static let activeStatus = "HopWorld 正在提供虚拟定位"
    private static let steps = [
        "在日常 Chrome 的地址栏输入 chrome://inspect/#remote-debugging，开启「允许远程调试」。",
        "在「插件 → 虚拟定位」为 Google Chrome 指定坐标，或开启跟随节点。点 Chrome 右侧的「⋯」，再点「连接 Chrome」。",
        "如果提示需要文件授权，点击「选择连接文件」，在弹出的窗口中选中 DevToolsActivePort，再点击「连接 Chrome」。",
        "在 Chrome 的授权弹窗中点击「允许」。连接成功后，为需要定位的网站允许位置权限。"
    ]
    private static let chromeNotice = "Chrome 可能会显示「自动测试软件正在控制 Chrome」。连接期间，HopWorld 会向普通网页发送坐标和可用的地区设置。断开后请刷新已有页面，清除缓存的语言。"

    var body: some View {
        HStack(spacing: 6) {
            if let waiting {
                waiting
            } else if let isolatedBrowser, chrome.phase == .idle, isolatedBrowser.phase != .ready {
                switch isolatedBrowser.phase {
                case .active: LocationApplicationStatus("隔离窗口已定位", color: .green)
                case .applying: LocationApplicationStatus("正在应用坐标", color: .orange)
                case .failed: LocationApplicationStatus("隔离窗口连接失败", color: .red)
                default: LocationApplicationStatus("等待连接", color: .orange)
                }
            } else {
                switch chrome.phase {
                case .idle: LocationApplicationStatus(isolatedBrowser == nil ? "待连接日常 Chrome" : "等待连接", color: .orange)
                case .connecting: LocationApplicationStatus("正在连接 Chrome", color: .orange)
                case .active:
                    if isolatedBrowser != nil {
                        LocationApplicationStatus("已应用坐标", color: .green)
                    } else if chrome.acceptedEnvironment != nil {
                        LocationApplicationStatus("已接受坐标和地区设置", color: .green)
                    } else {
                        LocationApplicationStatus(LocalizedStringKey(Self.activeStatus), color: .green)
                    }
                case .permissionRequired: LocationApplicationStatus("待开启远程调试", color: .orange)
                case .fileAccessRequired: LocationApplicationStatus("待选择连接文件", color: .orange)
                case .failed: LocationApplicationStatus("Chrome 连接失败", color: .red)
                }
            }
            Spacer(minLength: 0)
            Button {
                guideFeedback = nil
                showsGuide = true
            } label: {
                Image(systemName: "ellipsis.circle")
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityLabel("Chrome 定位操作")
            .help("Chrome 定位操作")
        }
        .onChange(of: chrome.phase) { phase in
            if phase == .failed { showsGuide = true }
        }
        .sheet(isPresented: $showsGuide, onDismiss: {
            guard picksFileAfterGuide else { return }
            picksFileAfterGuide = false
            chrome.chooseConnectionFile()
        }) {
            guide.lineLimit(nil).controlSize(.regular)
        }
    }

    private var guide: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(Self.guideTitle)
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
            switch chrome.phase {
            case .permissionRequired:
                Text("请先开启 Chrome 远程调试，再重新连接。")
                    .foregroundStyle(.secondary)
            case .fileAccessRequired:
                Text("已检测到 Chrome 的连接文件。macOS 需要你选择该文件以授权读取。")
                    .foregroundStyle(.secondary)
            case .failed:
                Text("连接未成功。请返回 Chrome 确认已批准连接，再重试。")
                    .foregroundStyle(.secondary)
            default:
                EmptyView()
            }

            VStack(alignment: .leading, spacing: 10) {
                ForEach(Self.steps.indices, id: \.self) { index in
                    Text("\(index + 1). \(Self.steps[index])")
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(Self.chromeNotice)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .textSelection(.enabled)

            DisclosureGroup("找不到 DevToolsActivePort？") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("在文件选择窗口按 ⌘⇧G，粘贴下面的目录路径并按回车，然后选择 DevToolsActivePort。")
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Text(verbatim: chrome.connectionDirectoryPath)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                        Spacer()
                        Button("复制路径") {
                            let clipboard = NSPasteboard.general
                            clipboard.clearContents()
                            guideFeedback = clipboard.setString(chrome.connectionDirectoryPath, forType: .string)
                                ? "已复制目录路径" : "复制失败。可以选中路径手动复制。"
                        }
                    }
                }
                .font(.callout)
                .padding(.top, 6)
            }

            if let browser = isolatedBrowser {
                HStack {
                    switch browser.phase {
                    case .active: LocationApplicationStatus("隔离窗口已应用坐标", color: .green)
                    case .applying: LocationApplicationStatus("正在应用网页坐标", color: .orange)
                    case .failed: LocationApplicationStatus("隔离窗口连接失败", color: .red)
                    default: Text("也可以使用独立的临时浏览器窗口。").font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(browser.phase == .active ? "显示隔离窗口" : "打开隔离窗口") {
                        browser.open()
                        showsGuide = false
                    }
                    .disabled(busy || browser.phase == .waiting || browser.phase == .applying)
                }
            }
            if let guideFeedback {
                Text(guideFeedback)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.updatesFrequently)
            }
            Divider()
            HStack {
                Button("下载 DevToolsActivePort") { downloadConnectionFile() }
                Spacer()
                Button("关闭") { showsGuide = false }
                    .keyboardShortcut(.cancelAction)
                if chrome.phase == .active || chrome.phase == .connecting {
                    Button("断开 Chrome") {
                        chrome.disconnect()
                        showsGuide = false
                    }
                } else if chrome.phase == .fileAccessRequired {
                    Button("选择连接文件") {
                        picksFileAfterGuide = true
                        showsGuide = false
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy)
                } else if waiting == nil {
                    Button("连接 Chrome") {
                        chrome.connect()
                        if chrome.phase == .connecting { showsGuide = false }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy)
                }
            }
        }
        .padding(24)
        .frame(width: 534)
    }

    private func downloadConnectionFile() {
        guideFeedback = nil
        do {
            if let file = try chrome.downloadConnectionFile() {
                guideFeedback = "已保存 \(file.lastPathComponent)"
            }
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile, CocoaError.fileReadCorruptFile {
            guideFeedback = "未找到有效的 DevToolsActivePort。请启用 Chrome 远程调试后重试。"
        } catch {
            guideFeedback = "保存失败。请确认选择了 Chrome 原始连接文件，并检查保存位置。"
        }
    }

}

/// Live MapKit keeps a display link on the main thread. A snapshot stays still until the user zooms.
enum ExitMapZoom {
    static let defaultSpan = 0.28
    static let maxLevel = 6

    static func clamped(_ level: Int) -> Int { min(max(level, 0), maxLevel) }

    static func span(level: Int) -> CLLocationDegrees {
        defaultSpan / pow(2, Double(clamped(level)))
    }
}

/// Shows the map only while the exit coordinate is still valid, and snapshots it on appear or zoom.
private struct ExitMapSlot: View {
    let location: LocationHostBridge.ApplicationLocation
    let bridgeReady: Bool
    let accent: Color
    let line: Color
    let dark: Bool
    @State private var now = Date()
    @State private var held: ExitMapHold.Pin?

    private var live: ExitMapHold.Pin? {
        ExitMapHold.live(bridgeReady: bridgeReady, target: location.state?.target,
                         expiresAt: location.state?.targetExpiresAt, now: now)
    }

    private var pin: ExitMapHold.Pin? {
        ExitMapHold.visible(live: live, held: held, stateMissing: location.state == nil,
                            connected: location.connection.connectionState == ConnectionStatus.connected.rawValue,
                            observationIPs: Set(location.connection.observations.map(\.ip)), now: now)
    }

    var body: some View {
        Group {
            if let pin {
                ExitSnapshotMap(latitude: pin.latitude, longitude: pin.longitude, accent: accent, line: line, dark: dark)
            }
        }
        .onAppear { if let live { held = live } }
        .onChange(of: live) { if let value = $0 { held = value } }
        .task(id: pin?.expiresAt) {
            now = Date()
            guard let expires = pin?.expiresAt else { return }
            let delay = expires.timeIntervalSince(now)
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            now = Date()
        }
    }
}

private struct ExitSnapshotMap: View {
    let latitude: Double
    let longitude: Double
    let accent: Color
    let line: Color
    let dark: Bool

    @State private var zoom = 0
    @State private var image: NSImage?
    @State private var failed = false
    @State private var size = CGSize.zero

    private var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    private var snapshotKey: String {
        "\(latitude),\(longitude),\(zoom),\(Int(size.width.rounded())),\(Int(size.height.rounded())),\(dark)"
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            GeometryReader { geo in
                ZStack {
                    if let image {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFill()
                    } else if failed {
                        Text("地图暂时无法显示")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .onAppear { size = geo.size }
                .onChange(of: geo.size) { size = $0 }
            }
            HStack(spacing: 6) {
                zoomButton("minus", enabled: zoom > 0) { zoom = ExitMapZoom.clamped(zoom - 1) }
                zoomButton("plus", enabled: zoom < ExitMapZoom.maxLevel) { zoom = ExitMapZoom.clamped(zoom + 1) }
            }
            .padding(8)
        }
        .frame(height: 240)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(line, lineWidth: 1)
        }
        .contentShape(Rectangle())
        .gesture(MagnificationGesture().onEnded { value in
            if value > 1.05 { zoom = ExitMapZoom.clamped(zoom + 1) }
            else if value < 0.95 { zoom = ExitMapZoom.clamped(zoom - 1) }
        })
        .task(id: snapshotKey) { await refreshSnapshot() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("出口估算位置地图")
    }

    private func zoomButton(_ symbol: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 22, height: 22)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(!enabled)
        .accessibilityLabel(symbol == "plus" ? "放大地图" : "缩小地图")
    }

    @MainActor
    private func refreshSnapshot() async {
        guard size.width > 1, size.height > 1 else { return }
        failed = false
        let options = MKMapSnapshotter.Options()
        let delta = ExitMapZoom.span(level: zoom)
        options.region = MKCoordinateRegion(center: coordinate, span: MKCoordinateSpan(latitudeDelta: delta, longitudeDelta: delta))
        options.size = size
        options.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let snapshotter = MKMapSnapshotter(options: options)
        do {
            let snapshot = try await withTaskCancellationHandler {
                try await snapshotter.start()
            } onCancel: {
                snapshotter.cancel()
            }
            guard !Task.isCancelled else { return }
            image = Self.drawn(snapshot: snapshot, coordinate: coordinate, accent: NSColor(accent))
        } catch {
            guard !Task.isCancelled else { return }
            failed = image == nil
        }
    }

    private static func drawn(snapshot: MKMapSnapshotter.Snapshot, coordinate: CLLocationCoordinate2D, accent: NSColor) -> NSImage {
        let image = snapshot.image
        let point = snapshot.point(for: coordinate)
        let output = NSImage(size: image.size)
        output.lockFocus()
        image.draw(in: NSRect(origin: .zero, size: image.size))
        let center = CGPoint(x: point.x, y: image.size.height - point.y)
        accent.setFill()
        NSBezierPath(ovalIn: NSRect(x: center.x - 6, y: center.y - 6, width: 12, height: 12)).fill()
        NSColor.white.setStroke()
        let ring = NSBezierPath(ovalIn: NSRect(x: center.x - 6, y: center.y - 6, width: 12, height: 12))
        ring.lineWidth = 2
        ring.stroke()
        output.unlockFocus()
        return output
    }
}

private extension PluginApplicationRoute.Judgment {
    var title: LocalizedStringKey {
        switch self {
        case .selectionRequired: "待选择应用"
        case .pendingSave: "名单尚未保存"
        case .pendingCapture: "已保存，等待接管生效"
        case .unrecognized: "无法识别应用或可执行文件"
        case .directByPolicy: "按生效策略直连"
        case .matched: "命中当前 TUN 规则"
        case .unavailable: "连接不可用"
        }
    }
}

