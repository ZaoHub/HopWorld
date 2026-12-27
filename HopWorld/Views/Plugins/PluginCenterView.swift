import SwiftUI

/// 插件页「载荷舱」主题调色板，和出发板、机队、补给码头同一套页头与卡片结构。
struct PluginPalette {
    var scheme: ColorScheme
    var bgTop: Color
    var bgBottom: Color
    var railLine: Color
    var card: Color
    var cardBorder: Color
    var text: Color
    var subtext: Color
    var accent: Color
    var onAccent: Color
    var line: Color

    init(scheme: ColorScheme) {
        self.scheme = scheme
        if scheme == .dark {
            bgTop = Color(red: 0.055, green: 0.045, blue: 0.075)
            bgBottom = Color(red: 0.085, green: 0.065, blue: 0.115)
            railLine = Color.white.opacity(0.035)
            card = Color.white.opacity(0.055)
            cardBorder = Color.white.opacity(0.10)
            text = Color(red: 0.95, green: 0.93, blue: 0.97)
            subtext = Color(red: 0.68, green: 0.64, blue: 0.74)
            accent = Color(red: 0.72, green: 0.58, blue: 0.98)
            onAccent = Color(red: 0.12, green: 0.08, blue: 0.20)
            line = Color.white.opacity(0.10)
        } else {
            bgTop = Color(red: 0.955, green: 0.948, blue: 0.972)
            bgBottom = Color(red: 0.918, green: 0.905, blue: 0.945)
            railLine = Color.black.opacity(0.035)
            card = .white
            cardBorder = Color.black.opacity(0.08)
            text = Color(red: 0.16, green: 0.12, blue: 0.22)
            subtext = Color(red: 0.46, green: 0.42, blue: 0.52)
            accent = Color(red: 0.42, green: 0.28, blue: 0.72)
            onAccent = .white
            line = Color.black.opacity(0.09)
        }
    }
}

/// 载荷舱背景：渐变 + 横向导轨。
struct PluginBackdrop: View {
    var palette: PluginPalette

    var body: some View {
        ZStack {
            LinearGradient(colors: [palette.bgTop, palette.bgBottom], startPoint: .top, endPoint: .bottom)
            Canvas { context, size in
                var path = Path()
                var y: CGFloat = 0
                while y <= size.height {
                    path.move(to: CGPoint(x: 0, y: y))
                    path.addLine(to: CGPoint(x: size.width, y: y))
                    y += 36
                }
                context.stroke(path, with: .color(palette.railLine), lineWidth: 0.5)
            }
        }
        .ignoresSafeArea()
    }
}

private struct PluginStatTile: View {
    var label: String
    var value: String
    var tint: Color
    var palette: PluginPalette

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(tint).frame(width: 8, height: 8)
            Text(value)
                .font(.system(size: 16, weight: .bold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(palette.text)
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(palette.subtext)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(palette.card, in: Capsule())
        .overlay { Capsule().strokeBorder(palette.cardBorder, lineWidth: 1) }
    }
}

struct PluginBayCard<Content: View, Accessory: View>: View {
    var title: String
    var icon: String
    var palette: PluginPalette
    @ViewBuilder var content: () -> Content
    @ViewBuilder var accessory: () -> Accessory

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(palette.accent)
                    .frame(width: 20)
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(palette.text)
                Spacer(minLength: 8)
                accessory()
            }
            content()
        }
        .font(.callout)
        .foregroundStyle(palette.text)
        .labeledContentStyle(PluginMetadataStyle(palette: palette))
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.cardBorder, lineWidth: 1)
        }
    }
}

extension PluginBayCard where Accessory == EmptyView {
    init(title: String, icon: String, palette: PluginPalette, @ViewBuilder content: @escaping () -> Content) {
        self.init(title: title, icon: icon, palette: palette, content: content, accessory: { EmptyView() })
    }
}

private struct PluginReleaseNotes: Identifiable {
    let id: String
    let name: String
    let version: String
    let lines: [String]

    init?(_ manifest: PluginManifest) {
        guard let notes = manifest.releaseNotes else { return nil }
        var lines = notes.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        // The release title is already in the sheet header.
        if let first = lines.first, lines.count > 1, first.hasPrefix("#") {
            let title = first.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)
            if title == manifest.name + " " + manifest.version.rawValue
                || title == manifest.name + " v" + manifest.version.rawValue { lines.removeFirst() }
        }
        guard !lines.isEmpty else { return nil }
        self.lines = lines
        self.name = manifest.name
        self.version = manifest.version.rawValue
        self.id = manifest.id + "@" + manifest.version.rawValue
    }
}

private struct PluginReleaseNotesSheet: View {
    let notes: PluginReleaseNotes
    let palette: PluginPalette
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 8) {
                Image(systemName: "doc.text").foregroundStyle(palette.accent)
                Text("更新日志").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 12)
                Text(verbatim: notes.name).foregroundStyle(palette.subtext).lineLimit(1)
                Text(verbatim: notes.version).monospacedDigit().foregroundStyle(palette.accent)
            }
            Divider().overlay(palette.line)
            ViewThatFits(in: .vertical) {
                content.fixedSize(horizontal: false, vertical: true)
                ScrollView { content.padding(.trailing, 10) }
            }
            .frame(maxHeight: 320)
            Divider().overlay(palette.line)
            HStack {
                Spacer()
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
        }
        .font(.body)
        .foregroundStyle(palette.text)
        .tint(palette.accent)
        .padding(20)
        .frame(width: 520)
        .background { PluginBackdrop(palette: palette) }
        .onExitCommand { dismiss() }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(notes.lines.indices, id: \.self) { index in
                let line = notes.lines[index]
                if line.hasPrefix("- ") || line.hasPrefix("* ") {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("•").foregroundStyle(palette.accent).accessibilityHidden(true)
                        Text(verbatim: String(line.dropFirst(2)))
                    }
                } else {
                    Text(verbatim: line)
                }
            }
        }
        .lineSpacing(3)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct PluginCenterView: View {
    @ObservedObject var manager: PluginManager
    @EnvironmentObject private var appState: AppState
    @Environment(\.colorScheme) private var colorScheme
    @State private var pendingInstall: PluginRelease?
    @State private var releaseNotes: PluginReleaseNotes?
    @State private var selectedPackage: URL?
    @State private var packageError: String?
    @State private var selectedGrants: Set<PluginPermission> = []
    @State private var pendingRemoval: PluginCatalogEntry?
    /// 插件声明的界面，留在插件页内打开，不进侧栏。
    @State private var pluginPage: String?

    private var palette: PluginPalette { PluginPalette(scheme: colorScheme) }
    private var warning: Color {
        colorScheme == .dark ? Color(red: 1, green: 0.74, blue: 0.40) : Color(red: 0.52, green: 0.32, blue: 0.04)
    }
    private var failure: Color {
        colorScheme == .dark ? Color(red: 1, green: 0.55, blue: 0.52) : Color(red: 0.68, green: 0.18, blue: 0.15)
    }
    private var checkFailureCount: Int { manager.releaseCheckFailures.count }

    var body: some View {
        Group {
            if pluginPage == "exchange.overview", offersExchangePage {
                ExchangePluginView(openPlugins: { pluginPage = nil })
            } else if pluginPage == "location.overview" {
                LocationPluginView(bridge: appState.locationBridge, manager: manager) {
                    appState.selectedSidebar = .routing
                } openPlugins: {
                    pluginPage = nil
                }
            } else {
                pluginList
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onChange(of: offersLocationPage) { offers in
            if !offers && pluginPage == "location.overview" { pluginPage = nil }
        }
        .onChange(of: offersExchangePage) { offers in
            if !offers && pluginPage == "exchange.overview" { pluginPage = nil }
        }
        .background { if pluginPage == nil { PluginBackdrop(palette: palette) } }
        .tint(palette.accent)
        .task {
            if manager.catalog.contains(where: { entry in
                manager.cache[entry.id] == nil || (manager.requiresUpdate(entry.id) && availableRelease(entry) == nil)
            }) { await manager.refresh() }
        }
        .sheet(item: $pendingInstall) { release in
            authorizationSheet(release)
        }
        .sheet(item: $releaseNotes) { notes in
            PluginReleaseNotesSheet(notes: notes, palette: palette)
        }
        .alert("卸载插件？", isPresented: Binding(
            get: { pendingRemoval != nil },
            set: { if !$0 { pendingRemoval = nil } }
        ), presenting: pendingRemoval) { entry in
            Button("卸载", role: .destructive) { Task { await manager.uninstall(entry.id) } }
            Button("取消", role: .cancel) {}
        } message: { entry in
            if entry.id == ExchangeManifest.id {
                Text("将断开 Exchange 连接，清除本机登录凭据和缓存，并移除插件。平台账户、余额和其他设备授权会保留。")
            } else if entry.id == LocationHostBridge.pluginID {
                Text("将先停用虚拟定位。确认 Mac 原有定位已恢复后才会卸载插件。若恢复失败，安装文件会保留。")
            } else {
                Text("HopWorld 将先确认 \(entry.name) 已恢复，然后移除安装文件。")
            }
        }
    }

    private var offersExchangePage: Bool {
        let id = ExchangeManifest.id
        return manager.activeToken(id) != nil &&
            manager.records[id]?.current.manifest.uiRoutes.contains("exchange.overview") == true
    }

    private var offersLocationPage: Bool {
        let id = LocationHostBridge.pluginID
        return !manager.requiresUpdate(id) && manager.records[id]?.current.manifest.uiRoutes.contains("location.overview") == true
    }

    /// Cached releases may predate a host upgrade. Never offer the incompatible
    /// version as a fresh install or as the update that would fix it.
    private func availableRelease(_ entry: PluginCatalogEntry) -> PluginRelease? {
        guard let release = manager.cache[entry.id]?.release,
              entry.meetsActivationRequirements(release.manifest) else { return nil }
        return release
    }

    private var pluginList: some View {
        VStack(spacing: 0) {
            header
            if !offersLocationPage || manager.failures[LocationHostBridge.pluginID]?.code == .recoveryRequired {
                MacLocationCard(controller: appState.locationBridge.macLocation, palette: palette, recoveryOnly: true)
                    .padding(.horizontal, 24)
            }
            Group {
                if manager.catalog.isEmpty {
                    emptyState
                } else {
                    ScrollView {
                        LazyVStack(spacing: 12) {
                            ForEach(manager.catalog) { entry in
                                PluginBayCard(title: entry.name, icon: "puzzlepiece.extension", palette: palette) {
                                    plugin(entry)
                                } accessory: {
                                    if entry.id == ExchangeManifest.id && offersExchangePage {
                                        Button { pluginPage = "exchange.overview" } label: {
                                            Label("打开 Exchange", systemImage: "arrow.left.arrow.right")
                                                .font(.system(size: 15, weight: .semibold))
                                        }
                                        .buttonStyle(.plain)
                                        .foregroundStyle(palette.accent)
                                    } else {
                                        locationLink(entry)
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 24)
                        .padding(.vertical, 12)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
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
                Image(systemName: "puzzlepiece.extension")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(palette.text)
                Text("插件")
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(palette.text)
                    .fixedSize()
                    .accessibilityAddTraits(.isHeader)
                if !manager.catalog.isEmpty {
                    statsStrip
                }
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
            Button {
                Task { await manager.refresh() }
            } label: {
                HStack(spacing: 6) {
                    if manager.isChecking {
                        ProgressView().controlSize(.small).accessibilityHidden(true)
                    } else {
                        Image(systemName: "arrow.clockwise").accessibilityHidden(true)
                    }
                    Text(manager.isChecking ? "正在检查更新" : "检查更新")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(manager.isChecking || manager.catalog.isEmpty)
        }
        .fixedSize()
    }

    private var statsStrip: some View {
        HStack(spacing: 10) {
            PluginStatTile(label: "插件", value: "\(manager.catalog.count)", tint: palette.accent, palette: palette)
            PluginStatTile(label: "运行", value: "\(manager.runningIDs.count)", tint: .green, palette: palette)
            PluginStatTile(
                label: "检查失败",
                value: "\(checkFailureCount)",
                tint: checkFailureCount > 0 ? failure : palette.subtext,
                palette: palette
            )
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "puzzlepiece.extension")
                .font(.system(size: 40, weight: .medium))
                .foregroundStyle(palette.accent.opacity(0.7))
            Text("载荷舱还是空的")
                .font(.title3.weight(.semibold))
                .foregroundStyle(palette.text)
            Text("此版本未配置插件目录。")
                .font(.callout)
                .foregroundStyle(palette.subtext)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
        }
        .padding(.horizontal, 24)
        .padding(.top, 36)
        .padding(.bottom, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func authorizationSheet(_ release: PluginRelease) -> some View {
        let updating = manager.records[release.manifest.id] != nil
        let permissions = manager.centerPermissions(release.manifest)
        let verification = requiresNotary(release) ? "安装前会重新校验签名与公证。" : "安装前会重新校验发行签名和文件完整性。"
        return VStack(alignment: .leading, spacing: 14) {
            Text(updating ? "更新插件" : "安装插件")
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            PluginBayCard(title: release.manifest.name, icon: "puzzlepiece.extension", palette: palette) {
                LabeledContent("版本", value: release.manifest.version.rawValue)
                Text(permissions.isEmpty ? verification : verification + "可在「插件」中更改授权。")
                    .foregroundStyle(palette.subtext)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !permissions.isEmpty {
                PluginBayCard(title: "授权", icon: "lock.shield", palette: palette) {
                    if release.manifest.id == ExchangeManifest.id {
                        Text("需逐项同意以下权限。安装后默认停用，启用后也不会自动兑换或共享本机网络。")
                            .foregroundStyle(palette.subtext)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if release.manifest.permissions.isEmpty {
                        Text("此版本无需 Host 权限").foregroundStyle(palette.subtext)
                    }
                    ForEach(PluginPermission.allCases.filter(permissions.contains), id: \.self) { permission in
                        Toggle(isOn: Binding(get: { selectedGrants.contains(permission) }, set: {
                            if $0 { selectedGrants.insert(permission) } else { selectedGrants.remove(permission) }
                        })) { Text(permission.title) }
                    }
                }
            }
            HStack {
                Spacer()
                Button("取消") { pendingInstall = nil }
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
                Button(updating ? "验证并更新" : "验证并安装") {
                    let grants = selectedGrants
                    let localPackage = selectedPackage
                    pendingInstall = nil
                    Task { await manager.install(release, id: release.manifest.id, grants: grants, localPackage: localPackage) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(manager.catalog.first(where: { $0.id == release.manifest.id })?.requiresAllPermissions == true
                          && selectedGrants != release.manifest.permissions)
                .keyboardShortcut(.defaultAction)
            }
        }
        .font(.callout)
        .foregroundStyle(palette.text)
        .labeledContentStyle(PluginMetadataStyle(palette: palette))
        .tint(palette.accent)
        .padding(20)
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 460)
        .background { PluginBackdrop(palette: palette) }
    }

    @ViewBuilder
    private func locationLink(_ entry: PluginCatalogEntry) -> some View {
        if entry.id == LocationHostBridge.pluginID, offersLocationPage {
            Button {
                pluginPage = "location.overview"
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "location")
                        .foregroundStyle(palette.accent)
                    Text("虚拟定位")
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.subtext)
                }
                .font(.system(size: 15, weight: .semibold))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("打开虚拟定位")
        }
    }

    private func plugin(_ entry: PluginCatalogEntry) -> some View {
        let id = entry.id
        let record = manager.records[id]
        let cache = manager.cache[id]
        let release = availableRelease(entry)
        let manifest = release?.manifest ?? record?.current.manifest
        let phase = manager.phases[id]
        let running = manager.runningIDs.contains(id)
        let recovery = record?.recoveryOwed == true && !running
        let needsUpdate = manager.requiresUpdate(id)
        let revoked = record.map { cache?.revokedVersions?.contains($0.current.manifest.version) == true } ?? false

        return VStack(alignment: .leading, spacing: 10) {
            LabeledContent("状态") {
                if let phase {
                    HStack(spacing: 6) {
                        if phase == .downloading, let progress = manager.progress[id] {
                            ProgressView(value: progress)
                                .frame(width: 76)
                                .accessibilityLabel("下载进度")
                        } else {
                            ProgressView().controlSize(.small).accessibilityHidden(true)
                        }
                        Text(phase.title)
                    }
                } else if recovery {
                    statusBadge("需要恢复", icon: "exclamationmark.triangle", color: warning)
                } else if revoked {
                    statusBadge("版本已撤销", icon: "xmark.shield", color: failure)
                } else if needsUpdate {
                    statusBadge("需要更新", icon: "arrow.up.circle", color: warning)
                } else if running {
                    statusBadge("运行中", icon: "checkmark.circle", color: palette.accent)
                } else {
                    statusBadge(record == nil ? "未安装" : "已停用", icon: "minus.circle", color: palette.subtext)
                }
            }
            Divider().overlay(palette.line)
            LabeledContent("发布来源") {
                Link(entry.repository, destination: entry.repositoryURL)
                    .foregroundStyle(palette.accent)
            }
            LabeledContent("更新检查") {
                updateCheckLabel(id, cache: cache)
            }
            versionRow(entry, recovery: recovery)
            if let manifest {
                LabeledContent("支持平台", value: manifest.platforms.map {
                    ("\($0.os) \($0.minOS)+ · " + $0.architectures.joined(separator: " / "))
                }.joined(separator: "，"))
                LabeledContent(entry.team.isEmpty ? "发行签名" : "签名与公证") {
                    if revoked {
                        Text("版本已撤销")
                    } else if entry.team.isEmpty {
                        Text(record == nil ? "发行签名已验证" : "安装时已验证发行签名")
                    } else {
                        Text(record == nil ? "发行签名已验证，安装时检查公证" : "安装时已验证")
                    }
                }
            } else if !entry.hasTrust {
                Label("此构建尚未配置官方发行签名。", systemImage: "lock.shield")
                    .foregroundStyle(palette.subtext)
            }
            if let record, !entry.centerPermissions(record.current.manifest).isEmpty {
                Divider().overlay(palette.line)
                if entry.requiresAllPermissions {
                    Text("启用需要全部权限。撤销任一权限会停用插件并断开其连接。")
                        .foregroundStyle(palette.subtext)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 172), alignment: .leading)], alignment: .leading, spacing: 10) {
                    ForEach(PluginPermission.allCases.filter(entry.centerPermissions(record.current.manifest).contains), id: \.self) { permission in
                        permissionControl(permission, id: id)
                    }
                }
                .disabled(phase != nil || recovery || revoked)
            } else if let release, !manager.centerPermissions(release.manifest).isEmpty {
                LabeledContent("所需权限", value: manager.centerPermissions(release.manifest).map { $0.title }.sorted().joined(separator: "、"))
            }
            if let token = manager.settingsToken(id) {
                Divider().overlay(palette.line)
                PluginSettingsControls(manager: manager, id: id, token: token, palette: palette)
                    .id(token)
            }
            if let error = manager.failures[id] {
                Label(error.displayMessage, systemImage: "exclamationmark.circle")
                    .foregroundStyle(failure)
                    .textSelection(.enabled)
            } else if needsUpdate && !recovery && !revoked {
                Label("已安装的插件不支持当前主应用，请更新插件后再启用。", systemImage: "info.circle")
                    .foregroundStyle(warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if record != nil || release != nil {
                Divider().overlay(palette.line)
                HStack(spacing: 8) {
                    if record != nil {
                        Button("卸载", role: .destructive) { pendingRemoval = entry }
                            .foregroundStyle(failure)
                    }
                    if let manifest, let notes = PluginReleaseNotes(manifest) {
                        Button("更新日志") { releaseNotes = notes }
                            .fixedSize()
                    }
                    Spacer(minLength: 4)
                    if let record {
                        if recovery {
                            Button("重试恢复") { Task { await manager.stop(id) } }
                        } else {
                            if let previous = record.previous, entry.meetsActivationRequirements(previous.manifest),
                               cache?.revokedVersions?.contains(previous.manifest.version) != true {
                                Button("回滚至 \(previous.manifest.version.rawValue)") { Task { await manager.rollback(id) } }
                            }
                            if !needsUpdate || running {
                                Button(running ? "停用" : "启用") {
                                    Task { if running { await manager.stop(id) } else { await manager.start(id) } }
                                }
                                .disabled(!running && (revoked || (entry.requiresAllPermissions && record.grants != entry.allowedPermissions)))
                            }
                            if let release, record.current.manifest.version < release.manifest.version {
                                Button("更新") { authorize(release, grants: record.grants) }
                                    .buttonStyle(.borderedProminent)
                            }
                        }
                    } else if let release {
                        Button("安装") { authorize(release, grants: [.connectionEvents]) }
                            .buttonStyle(.borderedProminent)
                    }
                }
                .buttonStyle(.bordered)
                .disabled(phase != nil)
            }
        }
        .font(.callout)
        .foregroundStyle(palette.text)
        .labeledContentStyle(PluginMetadataStyle(palette: palette))
    }

    private func versionRow(_ entry: PluginCatalogEntry, recovery: Bool) -> some View {
        let id = entry.id
        let record = manager.records[id]
        let cache = manager.cache[id]
        let canInstallLocally = id == LocationHostBridge.pluginID && entry.hasTrust
        let installed = metadataPair("已安装版本", value: record?.current.manifest.version.rawValue ?? "无")
        let available = HStack(spacing: 12) {
            if canInstallLocally {
                Button("从本地安装或更新…") {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = false
                    panel.canChooseDirectories = true
                    panel.allowsMultipleSelection = false
                    panel.message = "选择包含 manifest.json 的虚拟定位插件文件夹。"
                    panel.prompt = "验证插件"
                    guard panel.runModal() == .OK, let url = panel.url else { return }
                    do {
                        let local = try manager.inspectLocalPackage(url, id: id)
                        if let current = record?.current.manifest.version, local.manifest.version <= current {
                            packageError = "请选择比当前版本更新的插件。"
                            return
                        }
                        packageError = nil
                        authorize(local, grants: record?.grants ?? [.connectionEvents], package: url)
                    } catch {
                        packageError = "无法验证插件。请检查文件夹、发行签名和版本兼容性。"
                    }
                }
                .fixedSize()
                .disabled(manager.phases[id] != nil || recovery)
            }
            metadataPair("发行版本", value: availableRelease(entry)?.manifest.version.rawValue ?? (cache == nil ? "尚未获取" : "无可用发行"))
        }

        return VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 0) {
                    installed
                    Spacer(minLength: 16)
                    available
                }
                VStack(alignment: .leading, spacing: 8) {
                    installed
                    available
                }
            }
            if canInstallLocally, let packageError { Text(packageError).foregroundStyle(failure) }
        }
    }

    private func metadataPair(_ title: String, value: String) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .foregroundStyle(palette.subtext)
                .lineLimit(1)
            Text(value)
                .monospacedDigit()
                .foregroundStyle(palette.text)
                .lineLimit(1)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func permissionControl(_ permission: PluginPermission, id: String) -> some View {
        HStack(spacing: 12) {
            Text(permission.title)
                .foregroundStyle(palette.subtext)
                .lineLimit(1)
            Toggle(permission.title, isOn: Binding(
                get: { manager.records[id]?.grants.contains(permission) == true },
                set: { granted in Task { await manager.changePermission(permission, granted: granted, id: id) } }
            ))
            .labelsHidden()
            .toggleStyle(.checkbox)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func statusBadge(_ title: LocalizedStringKey, icon: String, color: Color) -> some View {
        Label(title, systemImage: icon)
            .font(.caption.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(color.opacity(0.10), in: Capsule())
    }

    @ViewBuilder
    private func updateCheckLabel(_ id: String, cache: PluginManager.CatalogCache?) -> some View {
        if manager.checkingIDs.contains(id) {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text("正在检查").foregroundStyle(palette.accent)
            }
        } else if let checkFailure = manager.releaseCheckFailures[id] {
            let tint = checkFailure.tint(warning: warning, failure: failure)
            HStack(spacing: 4) {
                Text("检查未成功").foregroundStyle(tint)
                PluginCheckHint(tint: tint, message: checkFailure.message, showsPrevious: cache != nil)
            }
        } else if let cache {
            Text(cache.checkedAt, format: .dateTime.year().month().day().hour().minute())
                .foregroundStyle(Color.green)
        } else {
            Text("尚未检查").foregroundStyle(palette.subtext)
        }
    }

    private func requiresNotary(_ release: PluginRelease) -> Bool {
        manager.catalog.first { $0.id == release.manifest.id }?.team.isEmpty == false
    }

    private func authorize(_ release: PluginRelease, grants: Set<PluginPermission>, package: URL? = nil) {
        selectedPackage = package
        selectedGrants = grants.intersection(manager.centerPermissions(release.manifest))
        pendingInstall = release
    }
}

private extension PluginReleaseCheckFailure {
    var message: LocalizedStringKey {
        switch self {
        case .http(404): "GitHub 对未登录请求返回 404。发行仓库不存在，或未对公众开放。"
        case .http(let status): "GitHub 发行接口返回 HTTP \(status)。"
        case .network: "连接 GitHub 失败，请稍后重试。"
        case .incompatible(.hostTooOld): "插件需要更新版本的跃界，请先升级主应用。"
        case .incompatible(.unsupportedPlatform): "插件不支持当前 macOS 或处理器。"
        case .incompatible(.missingCapability): "主应用和插件缺少彼此需要的功能，请检查配套版本。"
        case .incompatible: "插件接口版本不兼容，请检查配套版本。"
        case .verification: "发行清单未通过签名或完整性校验。"
        case .unavailable: "未能完成发行检查，请稍后重试。"
        }
    }

    /// 可重试或仓库不可见用提示色，签名失败和意外 HTTP 用失败色。
    func tint(warning: Color, failure: Color) -> Color {
        switch self {
        case .http(404), .network, .unavailable: warning
        case .http, .verification, .incompatible: failure
        }
    }
}

private struct PluginCheckHint: View {
    var tint: Color
    var message: LocalizedStringKey
    var showsPrevious: Bool
    @State private var shown = false

    var body: some View {
        Button { shown = true } label: {
            Image(systemName: "info.circle")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tint)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("查看检查说明")
        .popover(isPresented: $shown, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                Text(message)
                    .font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if showsPrevious {
                    Text("当前显示上次成功检查时的发行信息。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .multilineTextAlignment(.leading)
            .padding(14)
            .frame(width: 280, alignment: .leading)
        }
    }
}

struct PluginMetadataStyle: LabeledContentStyle {
    let palette: PluginPalette

    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .center, spacing: 12) {
            configuration.label
                .foregroundStyle(palette.subtext)
                .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 0)
            configuration.content
                .multilineTextAlignment(.trailing)
        }
    }
}

extension PluginRelease: Identifiable {
    var id: String { manifest.id }
}

private extension PluginManager.Phase {
    var title: LocalizedStringKey {
        switch self {
        case .downloading: "正在下载"
        case .verifying: "正在验证"
        case .installing: "正在安装"
        case .starting: "正在启动"
        case .stopping: "正在停用"
        case .restoring: "正在恢复"
        case .uninstalling: "正在卸载"
        }
    }
}

private extension PluginPermission {
    var title: String {
        switch self {
        case .connectionEvents: String(localized: "读取连接与路由状态")
        case .egress: String(localized: "读取节点出口")
        case .location: String(localized: "读取设备位置")
        case .browserTest: String(localized: "浏览器独立定位")
        case .timezone: String(localized: "修改系统时区")
        case .locationTest: String(localized: "定位测试")
        case .diagnostics: String(localized: "导出诊断")
        case .exchangeNetwork: String(localized: "访问 Exchange 平台")
        case .exchangeStorage: String(localized: "保管本机登录凭据")
        case .registerNodes: String(localized: "显示短期节点")
        case .requestConnections: String(localized: "请求连接节点")
        case .registerUI: String(localized: "显示插件页面")
        }
    }
}

extension PluginFailure {
    var displayMessage: LocalizedStringKey {
        switch code {
        case .recoveryRequired: "恢复尚未确认。恢复所需的安装文件已保留。"
        case .signatureInvalid: "签名、公证或完整性校验失败。"
        case .hostTooOld: "请先将跃界升级到插件要求的版本。"
        case .missingCapability: "主应用和插件缺少彼此需要的功能，请检查配套版本。"
        case .unsupportedAPI: "此插件版本与当前 HopWorld 的插件 API 不兼容。"
        case .unsupportedPlatform: "此版本不支持当前 macOS 或处理器。"
        case .permissionDenied, .userApprovalRequired: "此操作需要相应的插件权限。"
        case .timeout: "插件响应超时。"
        case .busy: "插件当前正在处理另一项操作。"
        case .invalidArgument: "插件拒绝了此操作。"
        case .revisionConflict: "插件设置已变化，请重新读取。"
        case .staleGeneration: "连接已经变化，已丢弃旧结果。"
        case .internalError: "插件操作失败，请重试。"
        }
    }
}


/// New services can opt into native settings without a dedicated SwiftUI target.
private struct PluginSettingsControls: View {
    @ObservedObject var manager: PluginManager
    let id: String
    let token: UUID
    let palette: PluginPalette
    @State private var snapshot: PluginSnapshot?
    @State private var edits: [String: String] = [:]
    @State private var message: LocalizedStringKey?
    @State private var saving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let controls = snapshot?.settingControls {
                ForEach(controls, id: \.id) { control in
                    HStack {
                        Text(control.title)
                        if !control.help.isEmpty { UsageHelpButton(title: control.title, text: control.help) }
                        Spacer()
                        field(control)
                    }
                }
            }
            if let message { Text(message).foregroundStyle(palette.subtext) }
            HStack {
                Button("重新读取") { Task { await load() } }
                Spacer()
                Button("保存设置") { Task { await load(save: true) } }
                    .disabled(edits.isEmpty)
            }
        }
        .disabled(saving)
        .task { await load() }
    }

    @ViewBuilder private func field(_ control: PluginPanelDescriptor) -> some View {
        let saved = snapshot?.values["settings." + control.id] ?? ""
        let value = Binding(get: { edits[control.id] ?? saved },
                            set: { edits[control.id] = $0 == saved ? nil : $0 })
        switch control.kind {
        case "toggle":
            Toggle(control.title, isOn: Binding(get: { value.wrappedValue == "true" },
                set: { value.wrappedValue = $0 ? "true" : "false" })).labelsHidden().toggleStyle(.switch)
        case "choice":
            Picker(control.title, selection: value) {
                ForEach(control.options ?? [], id: \.self) { Text($0).tag($0) }
            }.labelsHidden().fixedSize()
        case "text":
            TextField(control.title, text: value).labelsHidden().frame(maxWidth: 260)
        default:
            Text(saved).foregroundStyle(palette.subtext).textSelection(.enabled)
        }
    }

    private func load(save: Bool = false) async {
        guard !saving, manager.settingsToken(id) == token else { return }
        saving = true
        defer { saving = false }
        do {
            let result: PluginSnapshot
            if save, let snapshot {
                result = try await manager.saveSettings(id, token: token, changes: edits, snapshot: snapshot)
            } else {
                result = try await manager.snapshot(id)
            }
            guard manager.settingsToken(id) == token else { return }
            snapshot = result
            edits.removeAll()
            message = result.settingControls == nil ? "插件没有提供有效的设置项。" : nil
        } catch {
            message = (error as? PluginFailure)?.displayMessage ?? "无法读取或保存插件设置，请重新读取。"
        }
    }
}
