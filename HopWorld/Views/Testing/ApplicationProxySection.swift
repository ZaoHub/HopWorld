import AppKit
import SwiftUI

/// 按应用代理卡片内容：容器无关（由路由页的卡片包裹），逻辑与原来一致。
struct ApplicationProxySection: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var connection: ConnectionManager
    @Environment(\.colorScheme) private var colorScheme
    @Binding var applications: [ProxyApplication]
    @State private var isEditing = false
    @State private var saving = false
    @State private var error: String?
    @State private var showingRunningApplications = false
    @State private var confirmingRestore = false

    private var subtext: Color {
        colorScheme == .dark ? Color(red: 0.60, green: 0.68, blue: 0.70) : Color(red: 0.42, green: 0.49, blue: 0.51)
    }

    private var currentWholeMachineMode: String {
        appState.settings.connectionCaptureMode == .systemVPN
            ? "系统 VPN：所有应用都会走节点"
            : "系统代理：所有遵循系统代理的应用都会走节点"
    }

    private var rowFill: Color {
        colorScheme == .dark ? Color.white.opacity(0.05) : Color.black.opacity(0.03)
    }

    private var savedApplications: [ProxyApplication] { appState.settings.proxyApplications }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("\(savedApplications.count) 个应用")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(subtext)
                Text(CaptureStatusPresentation.text(
                    status: connection.state.status,
                    activeMode: connection.effectiveCaptureMode,
                    cleanupPending: connection.captureCleanupFailed
                ))
                .font(.caption)
                .foregroundStyle(subtext)
                Spacer(minLength: 8)
                if appState.settings.connectionCaptureMode == .applications {
                    Button("恢复系统代理模式") { confirmingRestore = true }
                    .buttonStyle(.bordered)
                } else {
                    Button(saving ? "正在应用…" : "切换为应用代理") {
                        Task { await saveApplications() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(savedApplications.isEmpty || isEditing)
                    .help("保存应用列表并切换为应用代理；已连接时会重新连接。")
                }
                Button("编辑") {
                    applications = savedApplications
                    error = nil
                    isEditing = true
                }
                .buttonStyle(.bordered)
                .disabled(isEditing)
            }
            if appState.settings.connectionCaptureMode != .applications {
                Label(
                    savedApplications.isEmpty
                        ? "当前仍是\(currentWholeMachineMode)。添加应用并切换后，才仅名单生效。"
                        : "名单尚未生效：当前仍是\(currentWholeMachineMode)。请点击「切换为应用代理」。",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            }
            applicationGrid(savedApplications, editing: false)
            if appState.settings.connectionCaptureMode == .applications {
                Toggle("各应用使用自己的节点解析域名（实验性）", isOn: Binding(
                    get: { appState.settings.isolatesApplicationDNS == true },
                    set: { enabled in
                        Task {
                            saving = true
                            await appState.setApplicationDNSIsolation(enabled)
                            saving = false
                        }
                    }
                ))
                .toggleStyle(.checkbox)
                .font(.callout)
                Text("直连应用改用公共 DNS（223.5.5.5）解析，局域网名称仍用本地 DNS。切换时会重新连接。如有应用无法联网，请关闭此项并重启该应用。")
                    .font(.caption).foregroundStyle(subtext)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ClaudePrivacyManagementButton(controller: appState.claudePrivacy, listedPaths: savedApplications.map(\.path)) {
                appState.applicationLaunchRequest = ApplicationLaunchRequest(applications: [], usesLocation: false)
            }
            if let error, !isEditing { Text(error).font(.caption).foregroundStyle(.red) }
            if connection.state.status == .error, let message = connection.state.lastError, message != error {
                Text(message).font(.caption).foregroundStyle(.red)
            }
        }
        .onChange(of: appState.settings.proxyApplications) { saved in
            if !isEditing { applications = saved }
        }
        .disabled(saving || appState.connection.isBusy)
        .onAppear { if hasUnsavedChanges { isEditing = true } }
        .sheet(isPresented: $isEditing, onDismiss: cancelEditing) {
            editorSheet
        }
        .confirmationDialog("恢复系统代理模式？", isPresented: $confirmingRestore, titleVisibility: .visible) {
            Button("恢复系统代理模式") {
                Task {
                    saving = true
                    await appState.setConnectionCaptureMode(.systemProxy)
                    saving = false
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(restoreMessage)
        }
    }

    private var restoreMessage: String {
        let reconnect = connection.state.status == .connected
            ? "当前连接会先断开，再按系统代理重新连接。"
            : "下次连接时生效。"
        return "将停止仅指定应用接管，已保存的应用名单会保留。\(reconnect)之后，所有遵循系统代理的应用都会走节点。"
    }

    private var editorSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("编辑按应用代理")
                .font(.headline)
            Text("保存后按新名单重新连接。")
                .font(.caption)
                .foregroundStyle(subtext)
            ScrollView {
                applicationGrid(applications, editing: true)
            }
            HStack(spacing: 10) {
                Button("添加应用 / 可执行文件…") { chooseApplication() }
                    .buttonStyle(.bordered)
                Button { showingRunningApplications = true } label: {
                    Label("添加运行中的应用", systemImage: "magnifyingglass")
                }
                .buttonStyle(.bordered)
                .popover(isPresented: $showingRunningApplications, arrowEdge: .bottom) {
                    RunningApplicationPicker(selectedPaths: Set(applications.map(\.path)), onSelect: add)
                }
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Button("取消") { isEditing = false }
                    .keyboardShortcut(.cancelAction)
                    .disabled(saving)
                Spacer()
                applyButton
            }
        }
        .padding(22)
        .frame(width: 640, height: 560)
        .disabled(saving || appState.connection.isBusy)
        .interactiveDismissDisabled(saving)
    }

    private func applicationGrid(_ items: [ProxyApplication], editing: Bool) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 8)], spacing: 8) {
            ForEach(items) { application in
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 10) {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: application.path))
                            .resizable().frame(width: 24, height: 24)
                        Text(application.name)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        if !editing {
                            Button("启动设置…") {
                                appState.showApplicationLaunchSettings(paths: [application.path])
                            }
                            .controlSize(.small).buttonStyle(.bordered)
                            .accessibilityLabel("\(application.name) 启动设置")
                        } else {
                            Button { applications.removeAll { $0.id == application.id } } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("移除\(application.name)")
                            .accessibilityLabel("移除\(application.name)")
                        }
                    }
                    .help("\(application.path)（\(matchKind(application))）")
                    if !editing && appState.settings.connectionCaptureMode == .applications {
                        ApplicationNodeButton(routes: connection.applicationRoutes, app: application)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(rowFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
    }

    private func cancelEditing() {
        applications = savedApplications
        appState.applicationProxyDraft = nil
        error = nil
        showingRunningApplications = false
    }

    private var applyButton: some View {
        Button(saving ? "正在应用…" : saveButtonTitle) {
            Task { await saveApplications() }
        }
        .buttonStyle(.borderedProminent)
        .disabled(applications.isEmpty)
        .help("保存应用列表并切换为应用代理；已连接时会重新连接。")
    }

    private func saveApplications() async {
        saving = true
        defer { saving = false }
        do {
            try await appState.applyApplicationProxy(isEditing ? applications : savedApplications)
            appState.applicationProxyDraft = nil
            error = nil
            isEditing = false
        } catch { self.error = error.localizedDescription }
    }

    private func matchKind(_ application: ProxyApplication) -> String {
        application.path.hasSuffix(".app") || application.path.contains(".app/") ? "应用包" : "可执行文件"
    }

    private var hasUnsavedChanges: Bool {
        Set(applications) != Set(appState.settings.proxyApplications)
    }

    private var saveButtonTitle: String {
        if !isEditing { return "切换为应用代理" }
        return appState.settings.connectionCaptureMode == .applications ? "保存并应用" : "保存并切换为应用代理"
    }

    private func chooseApplication() {
        let panel = NSOpenPanel()
        panel.title = "选择要走代理的应用或可执行文件"
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.treatsFilePackagesAsDirectories = false
        panel.begin { response in
            guard response == .OK else { return }
            for url in panel.urls { add(url) }
        }
    }

    private func add(_ url: URL) {
        do {
            let application = try ProxyApplication(url: url)
            if !applications.contains(where: { $0.id == application.id }) { applications.append(application) }
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}
