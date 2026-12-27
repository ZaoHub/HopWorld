import SwiftUI

struct ApplicationProcessReadout: View {
    @ObservedObject var monitor: ApplicationProcessMonitor

    var body: some View {
        if let counts = monitor.counts {
            let noPaths = counts.identified == 0 && counts.unidentified > 0
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Label("本次 TUN 进程识别", systemImage: "network")
                    if counts.identified == 0 && counts.unidentified == 0 {
                        Text("等待新连接")
                    } else {
                        Text("已识别 \(counts.identified) 次 · 未识别 \(counts.unidentified) 次")
                            .monospacedDigit()
                    }
                }
                if noPaths {
                    Text("尚未识别到进程路径。请在目标应用中发起新请求，再查看应用流量。")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .font(.caption)
            .foregroundStyle(noPaths ? Color.orange : Color.secondary)
            .help("统计本次 TUN 所有进程的路径查找结果。未识别路径的连接无法按应用路径分流。请结合各应用的流量判断接管是否生效。")
        }
    }
}

private struct NodePolicyRequest: Identifiable {
    let app: ProxyApplication
    var fixed: UUID?
    var id: String { app.path }
}

private extension ApplicationNodePolicy.Selection {
    var label: String {
        switch self {
        case .main: return "跟随主节点"
        case .automatic: return "独立优选"
        case .fixed: return "固定节点"
        }
    }
}

private struct ApplicationConnectionSummary {
    let selection: ApplicationNodePolicy.Selection
    let route: ApplicationNodeStatus?
    let usesMain: Bool
    let indicator: ApplicationIndicator
    var text: String { indicator.text }
    var color: Color {
        switch indicator.light {
        case .gray: return .secondary
        case .yellow: return .yellow
        case .green: return .green
        case .red: return .red
        case .blue: return .blue
        }
    }

    @MainActor init(_ app: ProxyApplication, connection: ConnectionManager, appState: AppState) {
        let live = connection.applicationHealthSettings
        let active = connection.effectiveCaptureMode == .applications &&
            live?.proxyApplications.contains(where: { $0.path == app.path }) == true
        selection = (active ? live ?? appState.settings : appState.settings).applicationPolicy(app.path).selection
        usesMain = active && selection == .main
        let status = usesMain ? connection.applicationRoutes.sharedStatuses[app.path] : connection.applicationRoutes.statuses[app.path]
        route = active && appState.networkAvailable ? status : nil
        indicator = ApplicationIndicator.resolve(network: appState.networkAvailable, connection: connection.state.status,
            cleanupFailed: connection.captureCleanupFailed, captured: active, status: route,
            directTraffic: active && connection.applicationsWithDirectTraffic.contains(app.path))
    }
}

struct ApplicationStatusStrip: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var connection: ConnectionManager
    @State private var selected: String?

    var body: some View {
        let apps = appState.settings.proxyApplications
        if !apps.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 3) {
                    ForEach(apps) { app in
                        statusButton(app)
                    }
                }
            }
            .onChange(of: apps) { updated in
                if !updated.contains(where: { $0.path == selected }) { selected = nil }
            }
        }
    }

    private func statusButton(_ app: ProxyApplication) -> some View {
        let summary = ApplicationConnectionSummary(app, connection: connection, appState: appState)
        let dimmed = summary.indicator.light == .gray || summary.route?.isRunning != true
        return Button { selected = app.path } label: {
            ApplicationStatusIcon(path: app.path)
                .saturation(dimmed ? 0.0 : 1.0)
                .opacity(dimmed ? 0.5 : 1.0)
                .overlay(alignment: .bottomTrailing) {
                    Circle().fill(summary.color)
                        .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1))
                        .frame(width: 7, height: 7)
                }
                .frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(app.name + " · " + summary.selection.label + " · " + summary.text)
        .accessibilityLabel(app.name + "，" + summary.text)
        .popover(isPresented: Binding(get: { selected == app.path }, set: { show in
            if !show && selected == app.path { selected = nil }
        }), arrowEdge: .bottom) {
            ApplicationStatusPopover(app: app, connection: connection, routes: connection.applicationRoutes)
                .environmentObject(appState)
        }
    }
}

private struct ApplicationStatusIcon: View {
    let path: String
    @State private var icon: NSImage?
    var body: some View {
        Group {
            if let icon { Image(nsImage: icon).resizable() }
            else { Image(systemName: "app").resizable() }
        }
        .frame(width: 20, height: 20)
        .onAppear { icon = NSWorkspace.shared.icon(forFile: path) }
    }
}

private struct ApplicationStatusPopover: View {
    @EnvironmentObject private var appState: AppState
    let app: ProxyApplication
    @ObservedObject var connection: ConnectionManager
    @ObservedObject var routes: ApplicationNodeRoutes

    var body: some View {
        let summary = ApplicationConnectionSummary(app, connection: connection, appState: appState)
        let id = summary.route?.nodeID
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                ApplicationStatusIcon(path: app.path)
                Text(app.name).font(.headline).lineLimit(1)
                Spacer()
                Circle().fill(summary.color).frame(width: 7, height: 7)
                Text(summary.text).font(.callout)
            }
            Divider()
            LabeledContent("连接策略", value: summary.selection.label)
            if let id, let node = appState.nodes.first(where: { $0.id == id }) {
                LabeledContent("当前节点", value: appState.settings.nodeDisplayTitle(node))
            }
            if let route = summary.route {
                ApplicationRouteReadout(status: route, followsMain: summary.usesMain,
                    mainExit: connection.locationEgress.last?.ip)
            } else if !appState.networkAvailable {
                Text("网络恢复后将重新验证线路。").font(.caption).foregroundStyle(.secondary)
            } else if connection.effectiveCaptureMode != .applications {
                Text("仅在「仅指定应用」TUN 生效后显示线路详情。").font(.caption).foregroundStyle(.secondary)
            }
            if summary.route != nil {
                Divider()
                ApplicationProcessReadout(monitor: connection.applicationProcessMonitor)
            }
        }
        .font(.callout).padding(14).frame(width: 315).fixedSize(horizontal: false, vertical: true)
    }
}

struct ApplicationNodeButton: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var connection: ConnectionManager
    @ObservedObject var routes: ApplicationNodeRoutes
    let app: ProxyApplication
    @State private var editing = false

    var body: some View {
        let summary = ApplicationConnectionSummary(app, connection: connection, appState: appState)
        Button { editing = true } label: {
            HStack(spacing: 5) {
                Image(systemName: "arrow.triangle.branch")
                Text(summary.selection.label)
                Spacer(minLength: 2)
                Circle().fill(summary.color).frame(width: 6, height: 6)
                Text(summary.text).foregroundStyle(.secondary)
                Image(systemName: "chevron.right")
            }
            .lineLimit(1).font(.caption).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.accentColor)
        .accessibilityLabel("\(app.name) 节点设置，\(summary.selection.label)，\(summary.text)")
        .sheet(isPresented: $editing) {
            ApplicationNodeSheet(request: NodePolicyRequest(app: app), settings: appState.settings, bridge: appState.locationBridge)
        }
    }
}

private struct ApplicationRouteReadout: View {
    let status: ApplicationNodeStatus
    var followsMain = false
    var mainExit: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text([status.message, status.latency.map { "\($0) ms" }].compactMap { $0 }.joined(separator: " · "))
                .foregroundStyle(status.isRunning && status.failureSince == nil ? Color.secondary : .orange)
            if let time = status.testedAt, let host = status.testedHost {
                HStack(spacing: 5) {
                    Text(host).lineLimit(1).truncationMode(.middle)
                    Text(time, style: .time).monospacedDigit()
                }.foregroundStyle(.secondary)
            }
            if status.isRunning {
                let ip = status.exitIP ?? (followsMain ? mainExit : nil)
                Text((followsMain ? "主节点出口  " : "探测出口  ") + (ip ?? "待验证") + (status.exitCountryCode.map { " · " + $0 } ?? ""))
                    .monospacedDigit().foregroundStyle(.secondary).textSelection(.enabled)
                if let bytes = status.applicationTraffic, let last = status.lastTrafficAt {
                    HStack(spacing: 5) {
                        Text("应用流量")
                        Text(SubscriptionTrafficAmounts.format(bytes.total)).monospacedDigit()
                        Text("·")
                        Text(last, style: .time).monospacedDigit()
                    }
                    .foregroundStyle(.secondary)
                    .help("本次节点连接已收到的应用流量及最近变化时间。上行 \(SubscriptionTrafficAmounts.format(bytes.upload))，下行 \(SubscriptionTrafficAmounts.format(bytes.download))。不含线路探测。")
                } else {
                    Text(status.applicationTraffic == nil ? "等待流量统计" : "暂未收到应用流量")
                        .foregroundStyle(.secondary)
                        .help("打开该应用并发起新请求。测试中心的线路探测不会计入应用流量。")
                }
            }
        }
        .font(.caption)
        .help(followsMain ? "主节点延迟和出口由主线路探测，流量按此应用的接管账号统计。" : "通过当前应用的独立节点入口探测。共享 DNS、包外进程和已有连接可能走其他路径。")
    }
}

private struct ApplicationNodeSheet: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var connection: ConnectionManager
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var bridge: LocationHostBridge
    let request: NodePolicyRequest
    @State private var draft: ApplicationNodePolicy
    @State private var search = ""
    @State private var saving = false
    @State private var error: String?

    init(request: NodePolicyRequest, settings: AppSettings, bridge: LocationHostBridge) {
        self.request = request
        self.bridge = bridge
        var policy = settings.applicationPolicy(request.app.path)
        if let fixed = request.fixed { policy.selection = .fixed(fixed) }
        _draft = State(initialValue: policy)
    }

    private var target: AppProbeTarget? {
        appState.settings.automaticAppProbeTargets.first { $0.id == request.app.path }
    }

    private func save() {
        saving = true
        error = nil
        Task {
            defer { saving = false }
            do {
                try await appState.applyNodePolicy(draft, for: request.app)
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }

    private var eligible: [ProxyNode] {
        appState.nodes.filter {
            $0.enabled && !$0.pendingRemoval && !appState.settings.isTemporarilyBlocked($0.id) && appState.nodeSubscriptionEnabled($0)
        }
    }

    private var isClaude: Bool { HealthApplication.claude.matches(request.app) }

    @ViewBuilder private func regions(_ label: String, countries: [String], codes: Binding<Set<String>>,
                                     automatic: Set<String> = [], excluding: Bool = false) -> some View {
        let effective = excluding ? codes.wrappedValue.union(automatic) : codes.wrappedValue
        let summary = effective.count > 4 ? "\(effective.count) 个地区" : effective.sorted().joined(separator: " ")
        Menu {
            Button(excluding && isClaude ? "清空手动排除" : "清空") { codes.wrappedValue.removeAll() }
                .disabled(codes.wrappedValue.isEmpty)
            Divider()
            ForEach(countries, id: \.self) { code in
                let blocked = automatic.contains(code)
                let name = "\(FlagResolver.flag(for: code)) \(CountryResolver.displayName(for: code))"
                if blocked && excluding {
                    Toggle(name + " · 官方排除（锁定）", isOn: .constant(true)).disabled(true)
                } else {
                    Toggle(name + (blocked ? " · 官方范围外" : ""), isOn: Binding(
                        get: { codes.wrappedValue.contains(code) },
                        set: { value in
                            if value && !blocked { codes.wrappedValue.insert(code) } else { codes.wrappedValue.remove(code) }
                        }))
                        .disabled(blocked && !codes.wrappedValue.contains(code))
                }
            }
        } label: {
            let empty = excluding && isClaude ? "官方规则" : "未限制"
            Text(label + " · " + (effective.isEmpty ? empty : summary)).lineLimit(1)
        }
    }

    @ViewBuilder private func regionOptions(_ nodes: [ProxyNode]) -> some View {
        let countries = Set(nodes.compactMap { $0.exitMetadata?.measuredIPCountryCode })
            .union(draft.included).union(draft.excluded).sorted()
        let blocked = isClaude ? Set(countries.filter { !ClaudeRegionPolicy.listsCountry($0) }) : []
        HStack {
            regions("指定地区", countries: countries, codes: $draft.included, automatic: blocked)
            regions("排除地区", countries: countries, codes: $draft.excluded, automatic: blocked, excluding: true)
        }
    }

    @ViewBuilder private func claudeNotice(_ nodes: [ProxyNode]) -> some View {
        let pending = nodes.filter { $0.exitMetadata?.measuredIPCountryCode == nil }.count
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label("仅限 Claude 支持的出口 IP 地区，官方排除已锁定", systemImage: "lock.fill")
                Spacer()
                Link("官方名单", destination: ClaudeRegionPolicy.url)
                    .help("内置名单依据 Anthropic 2026 年 11 月 12 日的地区政策。")
            }
            if pending > 0 {
                Text("\(pending) 个节点的出口地区待确认，请在「应用连通」点击「测试可用节点」。")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }.font(.caption)
    }

    private var selection: Binding<Int> {
        Binding(get: {
            switch draft.selection {
            case .main: return 0
            case .automatic: return 1
            case .fixed: return 2
            }
        }, set: { value in
            switch value {
            case 0: draft.selection = .main
            case 1: draft.selection = .automatic
            default:
                if let id = request.fixed ?? eligible.first(where: { !isClaude || ClaudeRegionPolicy.allowsExit($0.exitMetadata) })?.id {
                    draft.selection = .fixed(id)
                }
            }
        })
    }

    private func timestamp(_ date: Date?) -> String {
        guard let date else { return "—" }
        let today = Calendar.current.isDateInToday(date)
        return date.formatted(date: today ? .omitted : .numeric, time: today ? .standard : .shortened)
    }

    private func sourceName(_ node: ProxyNode) -> String {
        node.subscriptionID.flatMap { appState.subscription(for: $0)?.name } ?? node.sourceName ?? "手动添加"
    }

    private func currentLine(_ summary: ApplicationConnectionSummary, route: ApplicationNodeStatus?) -> some View {
        HStack(spacing: 7) {
            Text("当前线路").fontWeight(.medium).fixedSize()
            Circle().fill(summary.color).frame(width: 7, height: 7).help(summary.text)
            if let route, route.isRunning, let node = appState.nodes.first(where: { $0.id == route.nodeID }) {
                Text(appState.settings.nodeDisplayTitle(node)).truncationMode(.middle)
                    .help(summary.selection.label + " · " + sourceName(node) + " · " + node.name)
                Spacer(minLength: 0)
                if route.isProbing {
                    ProgressView().controlSize(.mini).accessibilityLabel("正在探测当前线路")
                }
                if let time = route.testedAt {
                    Text("上次探测 " + timestamp(time)).font(.caption).foregroundStyle(.secondary)
                        .fixedSize()
                        .help(route.testedHost ?? route.message)
                }
                if let ms = route.latency {
                    Text(verbatim: "\(ms) ms").fontWeight(.medium).fixedSize()
                } else if !route.isProbing || route.failureSince != nil {
                    Text(route.failureSince == nil ? route.message : "未响应")
                        .foregroundStyle(route.failureSince == nil ? Color.secondary : .orange)
                }
            } else if route?.isRunning == true {
                Text("节点已移除，等待重新选择").foregroundStyle(.secondary)
                Spacer(minLength: 0)
            } else {
                let followsMain = summary.usesMain && appState.networkAvailable
                    && connection.state.status == .connected && !connection.captureCleanupFailed
                Text(followsMain ? "跟随主节点" : route?.message ?? summary.text).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
        }
        .font(.callout).monospacedDigit().lineLimit(1)
        .help("这里显示已生效的线路及其实时探测结果。刷新候选排名不会主动切换正常线路。")
    }

    private func rankedNode(_ node: ProxyNode, rank: Int, current: Bool) -> some View {
        let source = sourceName(node)
        let code = node.exitMetadata?.measuredIPCountryCode
        return HStack(spacing: 8) {
            Text("\(rank)").frame(width: 14).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(appState.settings.nodeDisplayTitle(node)).truncationMode(.middle)
                    if current { Text("在用").font(.caption).foregroundStyle(Color.accentColor).fixedSize() }
                }
                HStack(spacing: 5) {
                    Text(code.map { "出口 " + $0 } ?? "出口待确认").fixedSize()
                        .help(code.map { CountryResolver.displayName(for: $0) + " · " + (node.exitMetadata?.ip ?? "") } ?? "尚无实测出口地区")
                    Text("·")
                    Text(source).truncationMode(.middle)
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            .help(source + " · " + node.name)
            Spacer(minLength: 0)
            VStack(alignment: .trailing, spacing: 2) {
                Text(node.probeLabel(request.app.path)).fontWeight(.medium)
                Text(timestamp(node.lastAppProbeDate)).font(.caption).foregroundStyle(.secondary)
            }
            .fixedSize()
        }
        .font(.callout).monospacedDigit().lineLimit(1)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func automaticRanking(_ ranking: ApplicationNodeRanking) -> some View {
        let summary = ApplicationConnectionSummary(request.app, connection: connection, appState: appState)
        let route = !summary.usesMain && !connection.captureCleanupFailed && connection.state.status == .connected
            ? summary.route : nil
        currentLine(summary, route: route)
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text("候选排名").fontWeight(.semibold)
                        Text("共 \(ranking.candidates.count) 个").foregroundStyle(.secondary)
                        Text("\(ranking.pendingCount) 个待复测")
                            .foregroundStyle(ranking.pendingCount > 0 ? Color.orange : .secondary)
                            .help("排名仅采用最近 \(max(1, appState.settings.testResultTTLMinutes)) 分钟内通过此应用测试的结果。")
                    }
                    Text("订阅同步 " + timestamp(ranking.lastSync) + "  ·  最近探测 " + timestamp(ranking.lastTest))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .help("已启用订阅最近一次同步成功的时间，以及符合条件的节点中最近一次探测此应用的时间。")
                }
                .monospacedDigit()
                Spacer(minLength: 4)
                Button {
                    appState.refreshApplicationRanking(for: request.app, policy: draft)
                } label: {
                    HStack(spacing: 4) {
                        if ranking.refreshing { ProgressView().controlSize(.mini) }
                        else { Image(systemName: "arrow.clockwise") }
                        Text(ranking.refreshing ? "刷新中…" : "刷新排名")
                    }
                }
                .disabled(!ranking.canRefresh || ranking.refreshing || target == nil)
                .fixedSize()
                .help("复测符合条件的可用节点，仅更新此应用的排名。其他测速或订阅更新期间暂不可用。")
            }
            Divider()
            if target == nil {
                Text("请在「测试中心 → 应用连通」选择按应用代理名单并启用该应用。没有测试地址时，点「编辑」填写测试网址。")
                    .foregroundStyle(.orange)
            } else if ranking.candidates.isEmpty {
                if ranking.refreshing {
                    Text("正在检测应用连通性，结果将自动显示。").foregroundStyle(.secondary)
                } else if ranking.canRefresh {
                    Text("暂无有效排名，点击「刷新排名」检测符合条件的节点。").foregroundStyle(.secondary)
                } else {
                    Text("暂无合格节点，请先测速或调整筛选条件。").foregroundStyle(.secondary)
                }
            } else {
                ForEach(Array(ranking.candidates.prefix(3).enumerated()), id: \.element.id) { index, node in
                    if index > 0 { Divider().padding(.leading, 22) }
                    rankedNode(node, rank: index + 1, current: route?.isRunning == true && route?.nodeID == node.id)
                }
            }
        }
        .font(.callout).padding(10)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        Text("正常线路不会随排名切换。开启自动故障切换后，目标持续不通时会尝试备用节点。")
            .font(.caption).foregroundStyle(.secondary)
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { _ in
            content(appState.applicationRanking(for: request.app, policy: draft, now: Date()))
        }
        .disabled(saving)
        .padding(20).frame(width: 510).fixedSize(horizontal: false, vertical: true)
        .onChange(of: draft) { _ in error = nil }
    }

    private func content(_ ranking: ApplicationNodeRanking) -> some View {
        let nodes = eligible
        let claude = isClaude
        return VStack(alignment: .leading, spacing: 10) {
            Label(request.app.name + " · 节点设置", systemImage: "arrow.triangle.branch").font(.headline).lineLimit(1)
            Picker("节点策略", selection: selection) {
                Text("跟随主节点").tag(0)
                Text("独立优选").tag(1)
                Text("固定节点").tag(2).disabled(!nodes.contains { !claude || ClaudeRegionPolicy.allowsExit($0.exitMetadata) })
            }
            .pickerStyle(.segmented).labelsHidden()
            if claude && draft.selection != .main { claudeNotice(nodes) }
            switch draft.selection {
            case .main:
                Text(claude
                    ? "使用主连接的出口。Claude 会先验证主节点出口，不符合官方地区要求时仅暂停 Claude。"
                    : "使用概览中的主节点，随主连接一起切换。")
            case .automatic:
                regionOptions(nodes)
                Text("按最近 \(max(1, appState.settings.testResultTTLMinutes)) 分钟内的应用延迟排序。按实测出口筛选，遵循全局地区、速度和仅收藏限制。")
                    .font(.caption).foregroundStyle(.secondary)
                automaticRanking(ranking)
            case .fixed(let id):
                TextField("搜索节点或订阅", text: $search)
                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(nodes.filter { search.isEmpty || ($0.name + " " + ($0.sourceName ?? "")).localizedCaseInsensitiveContains(search) }) { node in
                            let blocked = claude && !ClaudeRegionPolicy.allowsExit(node.exitMetadata)
                            Button { draft.selection = .fixed(node.id) } label: {
                                HStack {
                                    Image(systemName: node.id == id ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(node.id == id ? Color.accentColor : .secondary)
                                    VStack(alignment: .leading) {
                                        Text(appState.appProbeNodeDescription(for: node)).lineLimit(1)
                                        Text((node.sourceName ?? "手动添加") + " · " + String(node.id.uuidString.prefix(6)))
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if claude {
                                        Text(node.exitMetadata?.measuredIPCountryCode.map { "出口 " + $0 } ?? "待复测")
                                            .foregroundStyle(.secondary)
                                        if blocked { Image(systemName: "lock.fill") }
                                    }
                                    Text(node.probeLabel(request.app.path)).monospacedDigit()
                                }.padding(5).contentShape(Rectangle())
                            }.buttonStyle(.plain).disabled(blocked)
                        }
                    }
                }.frame(height: 205)
                Text("仅使用所选节点。节点失效时暂停该应用的转发。")
            }
            if draft.selection != .main {
                Text("独立节点仅在「仅指定应用」TUN 下生效。没有可用节点时不会改用主节点。")
                    .foregroundStyle(.secondary).font(.caption)
                if bridge.follows(path: request.app.path) {
                    Label("虚拟定位会改用 \(request.app.name) 独立节点的出口。", systemImage: "location")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            if let error { Text(error).foregroundStyle(.red) }
            Divider()
            HStack {
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                let connected = appState.connection.state.status == .connected
                let isolated = appState.connection.canChangeApplicationNode(draft, for: request.app.path)
                Button(isolated ? "仅切换此应用" : (connected ? "保存并重连" : "保存")) {
                    save()
                }.keyboardShortcut(.defaultAction)
                    .disabled(appState.connection.isBusy || draft == appState.settings.applicationPolicy(request.app.path)
                        || (draft.selection != .main && (ranking.candidates.isEmpty || bridge.isConfiguring)))
            }
        }
    }
}

private extension ProxyNode {
    func probeLabel(_ id: String) -> String {
        if let ms = appProbeLatencies?[id] { return "\(ms) ms" }
        guard let passed = lastAppProbePassedIDs else { return "未测" }
        return passed.contains(id) ? "已通过 · 待复测" : "未通过"
    }
}

struct ApplicationProbeMatrix: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var routes: ApplicationNodeRoutes
    let scope: NodeListFilter.Source
    let selectedNode: ProxyNode?
    let selectNode: (UUID) -> Void
    @State private var byApp = false
    @State private var selection = ""
    @State private var request: NodePolicyRequest?
    @State private var page = 0
    @State private var sortBySuccess = false
    private let pageSize = 8

    var body: some View {
        let targets = appState.settings.automaticAppProbeTargets
        if !targets.isEmpty {
            Divider()
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Picker("测试结果", selection: $byApp) {
                        Text("按节点查看").tag(false)
                        Text("按应用查看").tag(true)
                    }.pickerStyle(.segmented).labelsHidden().frame(width: 210)
                    Spacer()
                    Text("近期通过次数 / 探测次数").font(.caption).foregroundStyle(.secondary)
                }
                if byApp, let target = targets.first(where: { $0.id == selection }) ?? targets.first {
                    ranking(target, targets: targets)
                } else if let node = selectedNode {
                    HStack {
                        Text(appState.appProbeNodeDescription(for: node)).lineLimit(1)
                        Spacer()
                        if let date = node.lastAppProbeDate { Text(date, style: .time).foregroundStyle(.secondary) }
                    }
                    ForEach(targets) { target in
                        HStack {
                            AppProbeIcon(target: target, outcome: node.appProbeOutcome(for: target.id), size: 16)
                            Text(target.displayName).lineLimit(1)
                            Spacer()
                            measurement(node, id: target.id)
                        }
                    }
                } else {
                    Text("选择一个节点查看已保存结果，或按应用查看排名。").foregroundStyle(.secondary)
                }
                Text("最多保留最近 10 次探测。收到 HTTP 响应（包括 403）即算地址可达，业务状态见网络健康中心。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .font(.callout)
            .onChange(of: scope) { _ in page = 0 }
            .onChange(of: sortBySuccess) { _ in page = 0 }
            .sheet(item: $request) { item in
                ApplicationNodeSheet(request: item, settings: appState.settings, bridge: appState.locationBridge)
            }
        }
    }

    private func measurement(_ node: ProxyNode, id: String) -> some View {
        let samples = node.appProbeHistory?[id] ?? []
        let ok = node.lastAppProbePassedIDs?.contains(id)
        return HStack(spacing: 10) {
            Text(node.probeLabel(id))
                .foregroundStyle(ok == nil ? Color.secondary : (ok == true ? .green : .orange))
            Text(samples.isEmpty ? "—" : "\(samples.filter { $0 }.count)/\(samples.count)")
                .frame(width: 52, alignment: .trailing).foregroundStyle(.secondary)
        }.monospacedDigit()
    }

    private func sortedNodes(_ id: String) -> [ProxyNode] {
        let nodes = NodeListFilter.nodes(in: appState.nodes, source: scope, subscriptions: appState.subscriptions)
        return nodes.sorted { a, b in
            if sortBySuccess {
                let x = a.appProbeHistory?[id] ?? []
                let y = b.appProbeHistory?[id] ?? []
                if x.isEmpty != y.isEmpty { return y.isEmpty }
                let delta = x.filter { $0 }.count * y.count - y.filter { $0 }.count * x.count
                if delta != 0 { return delta > 0 }
            }
            return ApplicationNodePolicy.faster(a, b, target: id)
        }
    }

    @ViewBuilder private func ranking(_ target: AppProbeTarget, targets: [AppProbeTarget]) -> some View {
        let nodes = sortedNodes(target.id)
        let app = appState.settings.proxyApplications.first { $0.path == target.id }
        let claude = target == .claude || app.map(HealthApplication.claude.matches) == true
        let canBind = app != nil && appState.settings.connectionCaptureMode == .applications
        let lastPage = max(0, (nodes.count - 1) / pageSize)
        let offset = min(lastPage, page) * pageSize
        HStack {
            Picker("目标", selection: Binding(get: { target.id }, set: { selection = $0; page = 0 })) {
                ForEach(targets) { item in Text(item.displayName).tag(item.id) }
            }.frame(maxWidth: 210)
            Spacer()
            Picker("排序", selection: $sortBySuccess) {
                Text("延迟").tag(false)
                Text("通过率").tag(true)
            }.pickerStyle(.segmented).labelsHidden().frame(width: 135)
            if let app, canBind {
                Button("节点设置…") { request = .init(app: app) }
            }
        }
        if let app, canBind {
            if let status = routes.statuses[app.path] {
                if let node = appState.nodes.first(where: { $0.id == status.nodeID }) {
                    HStack {
                        Text("当前线路 · " + appState.settings.nodeDisplayTitle(node)).lineLimit(1)
                        Spacer()
                        Button(status.isProbing ? "探测中…" : "测当前线路") {
                            if !routes.requestProbe(for: app.path) {
                                appState.statusBanner = "当前线路暂时无法探测，请检查网络和接管状态。"
                            }
                        }
                        .controlSize(.small)
                        .disabled(!status.isRunning || status.isProbing)
                        .help("仅通过该应用当前的独立节点探测测试地址，不改写下方节点排名。")
                    }
                }
                ApplicationRouteReadout(status: status)
                ApplicationProcessReadout(monitor: appState.connection.applicationProcessMonitor)
            } else if appState.settings.applicationPolicy(app.path).selection == .main {
                Text("跟随主节点 · " + (appState.currentNode.map { appState.settings.nodeDisplayTitle($0) } ?? "未连接"))
                if let status = routes.sharedStatuses[app.path], appState.networkAvailable {
                    ApplicationRouteReadout(status: status, followsMain: true, mainExit: appState.connection.locationEgress.last?.ip)
                }
            } else {
                Text("已设置独立节点，等待接管")
            }
        } else {
            Text("要绑定节点，请在路由中保存应用，并将测试来源切换到按应用代理名单。").foregroundStyle(.secondary)
        }
        Text("节点测试记录 · " + (target.probeURLs.first?.host ?? target.displayName))
            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
        if nodes.isEmpty { Text("当前组没有可用的节点记录").foregroundStyle(.secondary) }
        ForEach(Array(nodes.dropFirst(offset).prefix(pageSize).enumerated()), id: \.element.id) { index, node in
            HStack(spacing: 7) {
                Text("\(offset + index + 1)").monospacedDigit().foregroundStyle(.secondary)
                Button {
                    selectNode(node.id)
                    byApp = false
                } label: {
                    if claude {
                        let region = node.exitMetadata?.measuredIPCountryCode.map { "出口 " + $0 } ?? "出口待确认"
                        Text(region + " · " + appState.settings.nodeDisplayTitle(node)).lineLimit(1).truncationMode(.middle)
                    } else {
                        Text(appState.appProbeNodeDescription(for: node)).lineLimit(1).truncationMode(.middle)
                    }
                }
                .buttonStyle(.link)
                .disabled(appState.testManager.isProbingApps)
                .help("查看此节点的全部应用 · " + (node.sourceName ?? "手动添加") + " · " + node.name)
                Spacer(minLength: 0)
                if let date = node.lastAppProbeDate {
                    Text(date, style: .time).font(.caption).foregroundStyle(.secondary)
                }
                measurement(node, id: target.id)
                if let app, canBind {
                    let locked = claude && !ClaudeRegionPolicy.allowsExit(node.exitMetadata)
                    Button("固定…") { request = .init(app: app, fixed: node.id) }
                        .controlSize(.small).disabled(locked || appState.settings.isTemporarilyBlocked(node.id))
                        .help(locked ? "出口地区未确认或不在 Claude 官方支持范围内" : "将该应用固定到此节点")
                }
            }
        }
        if lastPage > 0 {
            HStack {
                Spacer()
                Button("上一页") { page = max(0, min(lastPage, page) - 1) }.disabled(offset == 0)
                Text("\(min(lastPage, page) + 1) / \(lastPage + 1)").monospacedDigit()
                Button("下一页") { page += 1 }.disabled(page >= lastPage)
            }.controlSize(.small)
        }
    }
}
