import AppKit
import SwiftUI

struct WebRTCProtectionView: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var connection: ConnectionManager
    @State private var draft: WebRTCProtection?
    @State private var showingEditor = false
    @State private var saving = false
    @State private var exportMessage: String?

    private var saved: WebRTCProtection { app.settings.webRTCProtection ?? .init() }
    private var selection: WebRTCProtection { draft ?? saved }
    private var capture: ConnectionCaptureMode { app.settings.connectionCaptureMode }
    private var applications: [ProxyApplication] { app.settings.proxyApplications }
    private var busy: Bool {
        saving || connection.isBusy || connection.state.status == .connecting || connection.state.status == .disconnecting
    }
    private var saveTitle: String {
        capture.usesTun && capture == connection.effectiveCaptureMode ? "保存并重连" : "保存设置"
    }

    static let help = """
    智能保护让进入 TUN 的公网 UDP 随节点转发，阻止受保护应用通过 TUN 访问私网 UDP。严格保护会拦截这些应用进入 TUN 的全部非 DNS UDP，可能影响通话、游戏与 QUIC。

    按应用保护会接管系统共享 DNS，并拦截无法识别进程的 UDP，其他应用也可能受影响。Safari 与其他应用可能共用 WebKit 网络进程。全局 TUN 使用默认值，忽略单独设置。

    通过「启动设置」重新打开 Chromium 浏览器后，智能模式限制 WebRTC 使用默认公网接口，严格模式限制使用非代理 UDP。日常 Chrome 可单独安装扩展。已有连接、绕过 TUN 的接口、断线与重连间隙仍有风险。关闭此处设置会保留 Claude 专用代理、定位保护和浏览器扩展各自的限制。
    """

    private var status: String {
        guard capture.usesTun else { return "当前使用\(capture.displayName)，WebRTC 网络规则仅在 TUN 下生效。" }
        guard connection.effectiveCaptureMode == capture, let routes = connection.locationProcessRoutes else {
            return "TUN 未接管，连接后应用已保存的设置。"
        }
        guard routes.webRTC == app.settings.webRTCForConnection else { return "设置已保存，尚未应用。请重新连接。" }
        if routes.captureAll { return "当前全局 TUN · \(routes.webRTC.mode.title)" }
        let count = (connection.applicationHealthSettings?.proxyApplications ?? []).filter {
            routes.webRTC.mode(for: $0.path) != .off
        }.count
        return "当前按应用 TUN · \(count) 个应用启用保护"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("WebRTC 默认设置")
                    .foregroundStyle(.secondary)
                Text(saved.mode.title)
                    .fontWeight(.medium)
                Spacer(minLength: 6)
                Button("检查泄露…") {
                    app.openNetworkHealthCenter()
                    app.networkHealthTab = .privacy
                }
                Button("编辑") {
                    draft = saved
                    showingEditor = true
                }
                .disabled(showingEditor)
            }
            HStack {
                Text(status).font(.caption).foregroundStyle(.secondary)
                if capture == .applications, !applications.isEmpty, !saved.overrides.isEmpty {
                    Spacer()
                    Text("已单独设置 \(saved.overrides.count) 个应用").font(.caption).foregroundStyle(.secondary)
                }
            }
            if app.claudePrivacy.supportsFilter {
                PersistentUDPSettings(controller: app.claudePrivacy, applications: applications)
            }
            Divider()
            HStack {
                Label("日常 Chrome", systemImage: "puzzlepiece.extension")
                Spacer()
                Button("导出浏览器扩展…") { exportExtension() }
                    .help("导出到固定位置，在 chrome://extensions/ 中加载并开启。扩展独立于 TUN 设置。")
            }.font(.callout)
            if let exportMessage {
                Text(exportMessage).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
        .disabled(busy)
        .sheet(isPresented: $showingEditor, onDismiss: { draft = nil }) {
            WebRTCApplicationSheet(applications: capture == .applications ? applications : [],
                                   saved: saved, draft: draft ?? saved,
                                   saveTitle: saveTitle, busy: busy, onSave: save)
        }
        .onChange(of: applications) { _ in resetEditor() }
        .onChange(of: capture) { _ in resetEditor() }
        .onChange(of: saved) { _ in resetEditor() }
    }

    private func resetEditor() {
        showingEditor = false
        draft = nil
    }

    private func save(_ change: WebRTCProtection) {
        guard !busy else { return }
        showingEditor = false
        saving = true
        Task {
            await app.applyWebRTCProtection(change)
            draft = nil
            saving = false
        }
    }

    private func exportExtension() {
        guard let source = Bundle.main.url(forResource: "HopWorld-WebRTC", withExtension: nil) else {
            exportMessage = "未找到内置扩展资源。"
            return
        }
        let panel = NSOpenPanel()
        panel.message = "选择固定位置来存放 HopWorld-WebRTC 文件夹。"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        let target = folder.appendingPathComponent(source.lastPathComponent, isDirectory: true)
        do {
            try FileManager.default.copyItem(at: source, to: target)
            NSWorkspace.shared.activateFileViewerSelecting([target])
            exportMessage = "打开 chrome://extensions/，开启开发者模式，点「加载已解压的扩展程序」并选择导出的文件夹。在扩展中点「限制非代理 UDP」。"
        } catch {
            exportMessage = "导出失败。\(error.localizedDescription)"
        }
    }
}

private struct WebRTCApplicationSheet: View {
    @Environment(\.dismiss) private var dismiss
    let applications: [ProxyApplication]
    let saved: WebRTCProtection
    @State var draft: WebRTCProtection
    let saveTitle: String
    let busy: Bool
    let onSave: (WebRTCProtection) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("编辑隐私保护").font(.title3.bold())
                Spacer()
                if !applications.isEmpty {
                    Button("全部跟随默认") { draft.overrides.removeAll() }
                        .disabled(draft.overrides.isEmpty)
                }
            }
            Picker("WebRTC 默认设置", selection: $draft.mode) {
                ForEach(WebRTCProtectionMode.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            if !applications.isEmpty {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(applications) { application in
                            HStack(spacing: 10) {
                                Image(nsImage: NSWorkspace.shared.icon(forFile: application.path))
                                    .resizable().frame(width: 24, height: 24).accessibilityHidden(true)
                                Text(application.name).lineLimit(1).truncationMode(.middle).help(application.path)
                                Spacer()
                                Picker(application.name, selection: $draft.overrides[application.path]) {
                                    Text("跟随默认 · \(draft.mode.title)").tag(WebRTCProtectionMode?.none)
                                    ForEach(WebRTCProtectionMode.allCases, id: \.self) { mode in
                                        Text(mode.title).tag(Optional(mode))
                                    }
                                }.labelsHidden().frame(width: 186)
                            }
                            .padding(.horizontal, 12).frame(height: 44)
                            if application.id != applications.last?.id { Divider().padding(.leading, 46) }
                        }
                    }
                }
                .frame(height: CGFloat(min(applications.count, 7)) * 45)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
            }
            if draft.mode != saved.mode {
                Text("同时保存默认设置「\(draft.mode.title)」。").font(.callout)
            }
            if draft != saved {
                WebRTCChangeNotice(protection: draft, applications: applications)
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(saveTitle) { onSave(draft) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy || draft == saved)
            }
        }
        .padding(20)
        .frame(width: 500)
    }
}

private struct WebRTCChangeNotice: View {
    let protection: WebRTCProtection
    let applications: [ProxyApplication]

    var body: some View {
        let modes = applications.isEmpty ? [protection.mode] : applications.map { protection.mode(for: $0.path) }
        if modes.contains(.strict) {
            Label("严格保护会拦截非 DNS UDP，可能影响通话、游戏和 QUIC。", systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(.orange)
        }
        if !applications.isEmpty, modes.contains(where: { $0 != .off }) {
            Text("将接管系统 DNS 并拦截无法识别进程的 UDP。Safari 的规则可能影响共用 WebKit 的应用。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// Independent of the TUN. Only an explicit action can change the system rule.
private struct PersistentUDPSettings: View {
    @ObservedObject var controller: ClaudePrivacyController
    let applications: [ProxyApplication]
    @State private var pending: String?

    private var paths: [String] {
        let listed = applications.filter { $0.isBundle }.map(\.path)
        return controller.udpBundles.union(listed).sorted()
    }

    var body: some View {
        DisclosureGroup("系统 UDP 断线保护（\(controller.udpBundles.count) 个应用）") {
            VStack(alignment: .leading, spacing: 8) {
                Text("独立于 TUN。开启后持续拦截指定应用及可识别辅助进程的新 UDP 连接，退出跃界、移除应用或关闭上方设置后仍保留。")
                    .foregroundStyle(.secondary)
                if paths.isEmpty { Text("先在按应用代理中添加应用。").foregroundStyle(.secondary) }
                ForEach(paths, id: \.self) { path in
                    let active = controller.udpBundles.contains(path)
                    HStack {
                        Text(URL(fileURLWithPath: path).lastPathComponent).lineLimit(1).help(path)
                        Spacer()
                        if active { Text(controller.udpFilterConfirmed ? "系统已配置" : "待核对").foregroundStyle(.secondary) }
                        Button(active ? "移除系统规则…" : "拦截 UDP…") { pending = path }
                    }
                }
                Button("刷新系统状态") { Task { await controller.refresh() } }
                if let message = controller.message { Text(message).foregroundStyle(.orange) }
            }
            .padding(.top, 6)
            .disabled(controller.busy)
        }
        .font(.callout)
        .confirmationDialog("更改系统 UDP 过滤？", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }
        ), titleVisibility: .visible, presenting: pending) { path in
            let removing = controller.udpBundles.contains(path)
            Button(removing ? "移除系统规则" : "持续拦截 UDP") {
                var paths = controller.udpBundles
                if removing { paths.remove(path) } else { paths.insert(path) }
                Task { await controller.setUDPFilter(paths) }
            }
            Button("取消", role: .cancel) {}
        } message: { path in
            Text(controller.udpBundles.contains(path)
                 ? "移除后，\(path) 在 TUN 断开时可能重新使用 UDP 直连。"
                 : "\(path) 的 UDP 将持续受限，可能影响音视频、游戏和域名解析。系统可能要求授权。请重新打开应用以关闭旧连接。此规则不拦截 TCP。")
        }
    }
}
