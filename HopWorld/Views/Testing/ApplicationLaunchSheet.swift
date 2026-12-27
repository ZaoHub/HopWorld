import AppKit
import SwiftUI

/// Keep a way to remove the persistent filter if the app or plugin is removed.
struct ClaudePrivacyManagementButton: View {
    @ObservedObject var controller: ClaudePrivacyController
    let listedPaths: [String]
    let show: () -> Void

    var body: some View {
        if controller.rule.map({ !listedPaths.contains($0.path) }) ?? controller.requiresFilter {
            Button(action: show) {
                Label("管理 Claude 网络保护…", systemImage: "lock.shield")
            }
            .buttonStyle(.bordered).controlSize(.small)
        }
    }
}

/// Host-owned settings. The location plugin can supply optional region values only.
struct ApplicationLaunchSheet: View {
    @ObservedObject var controller: ClaudePrivacyController
    let launch: ApplicationLaunchRequest
    private var choices: [ProxyApplication] { launch.applications }
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var connection: ConnectionManager
    @Environment(\.dismiss) private var dismiss
    @State private var options: [String: ApplicationLaunchOptions] = [:]
    @State private var dedicatedDraft: Bool?
    @State private var strictDraft = false
    @State private var confirmDisable = false
    @State private var confirmReopen = false
    @State private var pendingTarget: ApplicationLaunchTarget?
    @State private var pendingQuit: [ProxyApplication] = []
    @State private var operation: Task<Void, Never>?
    @State private var progress: String?
    @State private var savingOnly = false
    @State private var failure: String?

    private var management: Bool { choices.isEmpty }
    private var claude: ProxyApplication? {
        choices.first { ClaudePrivacyController.isClaude($0.path) || $0.path == controller.rule?.path }
    }
    private var showsProtection: Bool { management || claude != nil }
    private var hasProtection: Bool { controller.rule != nil || controller.requiresFilter }
    private var dedicated: Bool { dedicatedDraft ?? hasProtection }
    private var strict: Bool { dedicated && (controller.requiresFilter || strictDraft) }
    private var changingProxy: Bool { showsProtection && dedicated != hasProtection }
    private var reapply: Bool {
        showsProtection && !management && app.applicationProtectionPending(for: launch)
    }
    private var needsFilter: Bool { showsProtection && strict && !controller.filterConfigured }
    private var busy: Bool {
        operation != nil || (launch.usesLocation && app.locationBridge.isConfiguring) || connection.isBusy || (showsProtection && controller.busy)
    }
    private var wrongBundle: Bool {
        guard !management, let claude else { return false }
        return !ClaudePrivacyController.isClaude(claude.path) ||
            choices.filter { ClaudePrivacyController.isClaude($0.path) }.count > 1 ||
            (controller.rule != nil && controller.rule?.path != claude.path)
    }
    private var claudeRunning: Bool {
        NSRunningApplication.runningApplications(withBundleIdentifier: ClaudePrivacyRule.bundleID)
            .contains { !$0.isTerminated }
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let target = app.launchTarget(for: launch)
            let running = choices.filter {
                app.applicationLauncher.status(path: $0.path, environment: target?.environment) != .ready
            }
            VStack(alignment: .leading, spacing: 14) {
                header(target)
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(choices) { choice in
                            settings(for: choice, environment: target?.environment)
                        }
                        if management {
                            protection
                                .padding(14).background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
                        }
                        permissionLinks
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 2)
                }
                .frame(maxHeight: choices.count > 1 || showsProtection ? 440 : 320)
                .disabled(busy)
                feedback(target: target, running: running)
                Divider().overlay(Color.secondary.opacity(0.15))
                actions(target: target, running: running)
            }
        }
        .padding(20)
        .frame(width: 530)
        .background(Color(nsColor: .windowBackgroundColor))
        .tint(Color.accentColor)
        .interactiveDismissDisabled(operation != nil)
        .onDisappear { operation?.cancel() }
        .task { if showsProtection { await controller.refresh() } }
        .confirmationDialog("关闭 Claude 网络保护？", isPresented: $confirmDisable, titleVisibility: .visible) {
            Button(pendingTarget == nil ? "关闭保护" : (pendingQuit.isEmpty ? "关闭保护并打开" : "关闭保护并重新打开"), role: .destructive) {
                submit(target: pendingTarget, quitting: pendingQuit)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("这会停用专用代理和已启用的系统过滤，Claude 可能恢复直连。" + (pendingQuit.isEmpty ? "" : "\n" + reopenNotice))
        }
        .confirmationDialog("重新打开 \(names(pendingQuit))？", isPresented: $confirmReopen, titleVisibility: .visible) {
            Button("退出并重新打开") { submit(target: pendingTarget, quitting: pendingQuit) }
            Button("取消", role: .cancel) {}
        } message: {
            Text(reopenNotice)
        }
    }

    private var reopenNotice: String {
        "跃界会先退出 \(names(pendingQuit))，再按当前设置打开。正在进行的任务会中断，请先保存内容。"
    }

    private func names(_ applications: [ProxyApplication]) -> String {
        applications.map(\.name).joined(separator: "、")
    }

    private func header(_ target: ApplicationLaunchTarget?) -> some View {
        HStack(spacing: 12) {
            if choices.count == 1, let choice = choices.first {
                Image(nsImage: NSWorkspace.shared.icon(forFile: choice.path))
                    .resizable().frame(width: 40, height: 40).accessibilityHidden(true)
            } else {
                Image(systemName: management ? "lock.shield" : "square.stack.3d.up")
                    .font(.title).foregroundStyle(Color.accentColor).frame(width: 38)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(management ? "Claude 网络保护" :
                        (choices.count == 1 ? "\(choices[0].name) 启动设置" : "\(choices.count) 个应用的启动设置"))
                    .font(.title3.weight(.semibold)).lineLimit(1).foregroundStyle(Color.primary)
                if management {
                    Text("在此管理已保存的保护设置，不会打开应用。")
                } else if let target {
                    Text("节点出口  \(target.ip)").monospacedDigit().textSelection(.enabled)
                } else {
                    Text("等待节点出口和应用路由就绪")
                }
            }
            .font(.callout).foregroundStyle(Color.secondary)
        }
    }

    private func settings(for choice: ProxyApplication, environment: LocationEnvironment?) -> some View {
        let selection = Binding(get: { options[choice.id] ?? ApplicationLaunchOptions() },
                                set: { options[choice.id] = $0 })
        return VStack(alignment: .leading, spacing: 9) {
            if choices.count > 1 {
                HStack(spacing: 8) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: choice.path)).resizable().frame(width: 22, height: 22)
                    Text(choice.name).fontWeight(.semibold).lineLimit(1)
                }
            }
            if launch.usesLocation {
                Label("虚拟定位插件 · 本次启动", systemImage: "location")
                    .font(.callout.weight(.semibold)).foregroundStyle(.secondary)
                HStack {
                    Toggle("传入时区", isOn: selection.timeZone)
                    Spacer()
                    Text(environment?.timeZoneID ?? "待确认").foregroundStyle(.secondary)
                }
                HStack {
                    Toggle("传入语言与地区", isOn: selection.language)
                    Spacer()
                    Text(environment?.languageTag ?? "待确认").foregroundStyle(.secondary)
                }
            } else {
                Label("按应用代理 · 主程序", systemImage: "network")
                    .font(.callout.weight(.semibold))
                Text("按已保存的应用名单走当前节点，保留应用原有的时区和语言。")
                    .foregroundStyle(.secondary)
            }
            if choice.id == claude?.id {
                Divider().overlay(Color.secondary.opacity(0.15)).padding(.vertical, 3)
                if launch.usesLocation { Text("按应用代理 · 主程序").font(.callout.weight(.semibold)).foregroundStyle(.secondary) }
                protection
            }
        }
        .font(.callout).toggleStyle(.checkbox)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14).background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Color.secondary.opacity(0.18)) }
        .help(choice.path)
    }

    private var protection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Claude 专用代理", systemImage: "lock.shield")
                    .font(.headline).foregroundStyle(Color.primary)
                Spacer()
                Toggle("Claude 专用代理", isOn: Binding(get: { dedicated }, set: { new in
                    dedicatedDraft = new
                    if !new { strictDraft = false }
                    failure = nil
                }))
                .labelsHidden().toggleStyle(.switch).controlSize(.small)
            }
            if wrongBundle {
                Text("Claude 路径与已保存设置不同，或同时选择了多个副本。请检查应用名单和路由页的网络保护设置。")
                    .foregroundStyle(.orange)
            } else if dedicated {
                if let rule = controller.rule, connection.locationProcessRoutes?.claudePrivacy == rule {
                    Text("专用入口已配置  ·  127.0.0.1:\(String(rule.port))").monospacedDigit()
                }
                Text("打开前核对专用入口的出口 IP，并限制 TUN 内 Claude 的 UDP 流量。")
                if controller.requiresFilter {
                    Label(controller.filterConfigured ? "系统过滤已启用，实际效果待验证" : "系统过滤未确认，打开前需重新启用",
                          systemImage: "shield")
                    if controller.supportsFilter {
                        Button("刷新过滤状态") { Task { await controller.refresh() } }.controlSize(.small)
                    }
                } else if controller.supportsFilter {
                    Toggle("启用系统断线保护", isOn: $strictDraft).toggleStyle(.checkbox)
                }
                if strict && controller.supportsFilter {
                    Text("需批准系统过滤。断开节点或退出跃界后，过滤规则仍会保留。")
                } else {
                    Text(controller.supportsFilter ? "未启用系统过滤，断线时仍可能直连。" :
                            "此版本缺少签名过滤扩展，断线时仍可能直连。")
                        .foregroundStyle(.orange)
                }
            } else {
                Text("开启后会保存设置。每次打开前核对出口 IP，并限制 TUN 内 Claude 的 UDP 流量。")
            }
            if changingProxy || reapply {
                Text("变更时会重连当前分应用节点。启用保护后，系统共享 DNS 也经节点解析。").foregroundStyle(.orange)
            }
        }
        .font(.callout)
        .foregroundStyle(Color.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var permissionLinks: some View {
        let subject = choices.count > 1 ? "所选应用" : (choices.first?.name ?? "Claude")
        return VStack(alignment: .leading, spacing: 10) {
            if !management {
                Text(launch.usesLocation ? "地区选项只影响本次启动。应用可能忽略这些设置，物理网卡和原生定位仍由系统提供。" : "网络代理不会隐藏物理网卡或修改系统定位。")
            }
            Divider()
            Label("\(subject) 的系统权限（可选）", systemImage: "hand.raised")
                .fontWeight(.semibold).foregroundStyle(.primary)
            VStack(alignment: .leading, spacing: 4) {
                Text(choices.count > 1
                     ? "在系统设置中逐个检查所选应用，按需关闭以下权限。已关闭可跳过。"
                     : "在系统设置中找到 \(subject)，按需关闭以下权限。已关闭可跳过。")
                Text("无需为 HopWorld 开启这些权限。下方按钮仅打开系统设置，不会更改权限。")
                    .foregroundStyle(.primary)
            }
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Button { privacySettings("Privacy_LocationServices") } label: {
                        Label("查看定位服务", systemImage: "arrow.up.right.square")
                    }
                    Text("关闭后，应用无法通过定位服务获取你的位置。")
                }
                if #available(macOS 15, *) {
                    GridRow {
                        Button { privacySettings("Privacy_LocalNetwork") } label: {
                            Label("查看本地网络", systemImage: "arrow.up.right.square")
                        }
                        Text("关闭后，应用查找和连接局域网设备会受限。")
                    }
                }
            }
            .buttonStyle(.bordered).controlSize(.small)
            if #available(macOS 15, *) {
                Text("点「查看本地网络」后，在「隐私与安全」中选「本地网络」。若停在定位页，请先返回。")
                    .font(.caption)
            }
        }
        .font(.callout).foregroundStyle(Color.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func feedback(target: ApplicationLaunchTarget?, running: [ProxyApplication]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let progress {
                HStack { ProgressView().controlSize(.small); Text(progress) }
            }
            if let failure {
                Text(failure).foregroundStyle(.red)
            } else if progress == nil {
                if !management && target == nil {
                    Text(launch.usesLocation ? "请检查按应用代理连接和虚拟定位插件的跟随状态。" : "请连接按应用代理节点并等待出口确认。")
                } else if !running.isEmpty {
                    Text("\(names(running)) 正在运行。这些设置要重新打开后才会生效，跃界可以帮你退出并重新打开。")
                } else if showsProtection && claudeRunning && (changingProxy || needsFilter) {
                    Text("修改保护前请先完全退出 Claude。")
                }
            }
            if showsProtection, let message = controller.message { Text(message).foregroundStyle(.orange) }
        }
        .font(.callout).foregroundStyle(Color.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func actions(target: ApplicationLaunchTarget?, running: [ProxyApplication]) -> some View {
        let requiresExit = showsProtection && (changingProxy || needsFilter) && claudeRunning
        // Reopening quits the listed Claude first. Another running copy still has to be closed by the user.
        let otherClaude = requiresExit && !running.contains { $0.id == claude?.id }
        let verb = running.isEmpty ? "应用并打开" : "重新打开"
        let canChange = !busy && !wrongBundle && (!needsFilter || controller.supportsFilter)
        return HStack {
            Button(operation == nil || savingOnly ? "取消" : "停止打开") {
                operation?.cancel()
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
            .disabled(operation != nil && (connection.isBusy || savingOnly))
            Spacer()
            if changingProxy || needsFilter || reapply {
                Button(management ? "保存" : "仅应用保护设置") { request(target: nil, running: []) }
                    .disabled(!canChange || requiresExit)
            }
            if !management {
                Button(choices.count == 1 ? "\(verb) \(choices[0].name)" : "\(verb) \(choices.count) 个应用") {
                    if let target { request(target: target, running: running) }
                }
                .lineLimit(1)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(target == nil || !canChange || otherClaude)
            }
        }
        .buttonStyle(.bordered)
    }

    private func request(target: ApplicationLaunchTarget?, running: [ProxyApplication]) {
        pendingTarget = target
        pendingQuit = running
        if changingProxy && !dedicated {
            confirmDisable = true
        } else if !running.isEmpty {
            confirmReopen = true
        } else {
            submit(target: target, quitting: [])
        }
    }

    private func submit(target: ApplicationLaunchTarget?, quitting: [ProxyApplication]) {
        guard operation == nil, !busy, !wrongBundle else { return }
        let changes = changingProxy
        let reconnect = changes || reapply
        let wantsProxy = showsProtection && dedicated
        let wantsFilter = showsProtection && strict
        let selected = Dictionary(uniqueKeysWithValues: choices.map { ($0.id, options[$0.id] ?? ApplicationLaunchOptions()) })
        failure = nil
        savingOnly = target == nil
        operation = Task { @MainActor in
            defer { operation = nil; progress = nil }
            do {
                try Task.checkCancellation()
                if let target, app.launchTarget(for: launch) != target {
                    throw ApplicationProxyError.invalid("出口已变化，请确认最新设置后重试。")
                }
                for application in quitting {
                    progress = "正在等待 \(application.name) 退出，如有保存提示请先处理…"
                    try await app.applicationLauncher.quit(application)
                }
                if changes {
                    progress = "正在应用网络保护设置…"
                    if wantsProxy {
                        guard let claude else { throw ApplicationProxyError.invalid("找不到所选 Claude。") }
                        try await app.setClaudePrivacy(claude)
                    } else {
                        try await app.setClaudePrivacy(nil)
                    }
                    dedicatedDraft = nil
                } else if reconnect {
                    progress = "正在重新连接节点…"
                    await app.reapplyApplicationProtection()
                }
                try Task.checkCancellation()
                if wantsFilter && !controller.filterConfigured {
                    progress = "正在确认系统断线保护…"
                    await controller.enableFilter()
                    guard controller.filterConfigured else {
                        throw ApplicationProxyError.failed("系统过滤未启用，已停止。")
                    }
                }
                try Task.checkCancellation()
                guard let target else { dismiss(); return }
                let rule = wantsProxy ? controller.rule : nil
                if showsProtection {
                    guard wantsProxy == (rule != nil), rule == controller.rule,
                          !wantsProxy || rule?.path == claude?.path, wantsFilter == controller.requiresFilter else {
                        throw ApplicationProxyError.invalid("保护设置已变化，请重新确认。")
                    }
                }
                progress = wantsProxy ? "正在核对专用代理出口…" : "正在核对路由并打开应用…"
                try await app.openConfirmedApplications(launch, settings: selected, target: target,
                                                          afterReapplying: reconnect, expectedPrivacy: rule,
                                                          requireFilter: wantsFilter)
                dismiss()
            } catch is CancellationError {
                return
            } catch {
                failure = error.localizedDescription
            }
        }
    }

    private func privacySettings(_ pane: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)"),
              NSWorkspace.shared.open(url) else {
            failure = "无法打开系统设置。请手动前往「系统设置 → 隐私与安全」查看相应权限。"
            return
        }
    }
}
