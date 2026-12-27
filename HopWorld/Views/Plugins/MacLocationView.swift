import SwiftUI

struct MacLocationCard: View {
    @ObservedObject var controller: MacLocationController
    let palette: PluginPalette
    var recoveryOnly = false
    var bridge: LocationHostBridge?
    var enablePlugin: (() -> Void)?
    @State private var showingCheck = false

    var body: some View {
        if !recoveryOnly || controller.phase == .recovery || controller.phase == .restoring {
            PluginBayCard(title: bridge?.snapshot?.panel("mac", kind: "system")?.title ?? "Mac 定位", icon: "location.circle", palette: palette) {
                if controller.phase == .recovery {
                    Label("上次定位可能仍在生效。请先恢复 Mac 原有设置，再开启 Mac 定位。", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(palette.text)
                } else {
                    Text(controller.target?.isFixed == true
                         ? "使用下方指定的坐标，无需连接节点。所有有定位权限的应用都受影响。"
                         : bridge?.snapshot?.panel("mac", kind: "system")?.help ?? "Mac 定位会影响所有有定位权限的应用。")
                        .foregroundStyle(palette.subtext)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        status
                        Spacer(minLength: 0)
                        if controller.phase == .off && controller.hasReusableAuthorization && !controller.switchIsOn {
                            Button("结束授权") { controller.disable() }
                                .controlSize(.small)
                                .help("退出定位助手。下次开启 Mac 定位时需要重新授权。")
                                .disabled(controller.awaitingPlugin || controller.dialog != nil)
                        }
                        if controller.phase == .active && !controller.conflicts.isEmpty {
                            Button("查看 \(controller.conflicts.count) 个应用的地区差异") { controller.dialog = .conflicts }
                                .controlSize(.small)
                        }
                    }
                    if let target = controller.target {
                        LabeledContent(target.isFixed ? "定位来源" : "主节点出口", value: target.area)
                        DisclosureGroup(target.isFixed ? "查看指定坐标" : "出口估算坐标") {
                            Text("\(target.fix.latitude, specifier: "%.4f")，\(target.fix.longitude, specifier: "%.4f")")
                                .textSelection(.enabled).monospacedDigit().frame(maxWidth: .infinity, alignment: .leading)
                            Text("模拟精度半径 \(Int(target.fix.accuracy)) 米")
                                .foregroundStyle(palette.subtext).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                if let message = controller.message {
                    Text(message).foregroundStyle(palette.subtext).font(.callout)
                }
                if controller.phase == .active || controller.phase == .recovery || controller.message != nil {
                    HStack {
                        Text("请确保「地图」有定位权限。恢复设置也会短暂重启所有账户的偏好缓存和定位服务。")
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Button("定位服务…") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices") {
                                NSWorkspace.shared.open(url)
                            }
                        }.controlSize(.small)
                    }
                    .foregroundStyle(palette.subtext).font(.callout)
                }
            } accessory: {
                if controller.phase == .recovery {
                    Button("恢复原有设置…") { controller.recover() }
                        .controlSize(.small)
                } else {
                    if bridge != nil && !recoveryOnly {
                        Button { showingCheck = true } label: {
                            Image(systemName: "scope")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(controller.conflicts.isEmpty ? palette.accent : Color.orange)
                                .frame(width: 24, height: 24).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("定位一致性检测")
                        .accessibilityLabel("定位一致性检测")
                        .disabled(controller.dialog != nil || controller.awaitingPlugin)
                    }
                    if controller.awaitingPlugin || [.authorizing, .restoring, .updating].contains(controller.phase) {
                        ProgressView().controlSize(.small)
                    }
                    Toggle("Mac 定位", isOn: Binding(
                        get: { bridge != nil && controller.switchIsOn },
                        set: { controller.setSwitch($0, enablePlugin: enablePlugin) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .disabled(controller.awaitingPlugin || controller.phase == .restoring ||
                              (enablePlugin == nil && (bridge == nil || (!controller.isEnabled && !controller.canStart))))
                }
            }
            .sheet(isPresented: $showingCheck) {
                if let bridge {
                    LocationConsistencySheet(bridge: bridge, controller: controller, safari: bridge.safariLocation, palette: palette)
                }
            }
            .onChange(of: controller.dialog) { if $0 != nil { showingCheck = false } }
            .onChange(of: bridge == nil) { if $0 { showingCheck = false } }
        }
    }

    @ViewBuilder private var status: some View {
        switch controller.phase {
        case .off:
            if bridge != nil && controller.switchIsOn {
                Label(controller.target == nil ? "等待主节点或指定坐标，系统位置尚未更改" : "等待确认开启 Mac 定位",
                      systemImage: "clock")
                    .foregroundStyle(palette.subtext)
            } else {
                Label(controller.hasReusableAuthorization ? "使用系统原有定位，已保留授权" : "使用系统原有定位", systemImage: "location")
            }
        case .authorizing: Text("等待管理员授权…")
        case .updating: Text("正在写入坐标并刷新定位服务…")
        case .active:
            Label("定位服务已刷新", systemImage: "checkmark.circle")
                .foregroundStyle(.green)
        case .waiting:
            if controller.usesSystemLocation && controller.target?.fix.valid(at: .now) == true {
                Text("正在等待系统定位服务就绪，将自动重试。")
            } else {
                Text(controller.usesSystemLocation
                     ? "原设置已恢复，取得有效的主节点坐标后将自动继续。"
                     : "等待有效的主节点坐标，系统位置尚未更改。")
            }
        case .restoring: Text(controller.hasReusableAuthorization ? "正在结束授权…" : "正在恢复原有设置并刷新定位服务…")
        case .recovery: EmptyView()
        }
    }
}

/// Attached to the window so a later route switch can warn even when the plugin page is closed.
struct MacLocationDialogs: View {
    @ObservedObject var controller: MacLocationController

    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .sheet(item: $controller.dialog) { dialog in
                if dialog == .waitForTarget {
                    VStack(alignment: .leading, spacing: 16) {
                        Label("等待定位坐标？", systemImage: "location.circle").font(.title2.bold())
                        Text("可连接主节点，或在「指定坐标」中直接设置位置。坐标就绪后还需确认开启，当前 Mac 定位保持不变。")
                            .fixedSize(horizontal: false, vertical: true)
                        HStack {
                            Spacer()
                            Button("取消", role: .cancel) { controller.dialog = nil }
                            Button("继续") { controller.confirmWaitingForTarget() }
                                .keyboardShortcut(.defaultAction)
                        }
                    }
                    .frame(width: 380)
                    .padding(24)
                } else {
                    MacLocationAdvice(controller: controller, confirming: dialog == .confirm)
                }
            }
    }
}

private struct MacLocationAdvice: View {
    @ObservedObject var controller: MacLocationController
    @EnvironmentObject private var connection: ConnectionManager
    let confirming: Bool

    var body: some View {
        let conflicts = controller.conflicts
        VStack(alignment: .leading, spacing: 16) {
            Label(confirming ? "开启 Mac 定位？" : "应用出口与 Mac 定位不一致",
                  systemImage: confirming ? "location.circle" : "exclamationmark.triangle")
                .font(.title2.bold())
            if let target = controller.target {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text("Mac 定位").font(.headline)
                    Text(target.area).font(.headline)
                    Spacer(minLength: 12)
                    if confirming {
                        Text("\(target.fix.latitude, specifier: "%.6f")，\(target.fix.longitude, specifier: "%.6f")")
                            .font(.headline.monospacedDigit())
                            .fixedSize()
                    }
                }
                if confirming {
                    Text(controller.hasReusableAuthorization
                         ? "定位助手已获授权，本次可直接确认开启。"
                         : "需要管理员授权。手动关闭后可保留授权，直到你点「结束授权」、停用插件或退出跃界。")
                    Text("整台 Mac 上有定位权限的应用都会使用此位置。每次应用或恢复位置时会重启所有账户的偏好缓存和系统定位服务，可能短暂影响地图、天气和「查找」。")
                    Text(target.isFixed ? "断开或更换节点不影响指定坐标。关闭 Mac 定位或退出跃界时会恢复原设置。"
                         : "切换主节点会自动刷新。关闭、断开连接或退出时会恢复原设置。")
                        .foregroundStyle(.secondary)
                }
                if !conflicts.isEmpty {
                    Divider()
                    Text(verbatim: controller.advice)
                    ScrollView {
                        VStack(spacing: 8) {
                            ForEach(conflicts) { conflict in
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(conflict.app.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                                        Text(conflict.area).font(.callout).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    ApplicationNodeButton(routes: connection.applicationRoutes, app: conflict.app)
                                        .frame(width: 200)
                                }
                                .padding(12)
                                .background(.quaternary, in: RoundedRectangle(cornerRadius: 9))
                            }
                        }
                    }
                    .frame(height: min(248, CGFloat(conflicts.count) * 72))
                } else if !confirming {
                    Text("当前没有检测到地区差异。")
                }
            } else {
                Text("主节点出口正在更新，请稍后再试。")
            }
            HStack {
                if !confirming {
                    Button("关闭 Mac 定位") { controller.setSwitch(false) }
                }
                Spacer()
                if confirming {
                    Button("取消", role: .cancel) { controller.onAction?(.cancel) }
                    let startTitle = controller.hasReusableAuthorization ? "确认开启" : "授权并开启"
                    Button(conflicts.isEmpty ? startTitle : "保留现有线路并开启") { controller.onAction?(.enable) }
                        .disabled(controller.target == nil)
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("知道了") { controller.onAction?(.acknowledge) }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .frame(width: 500, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .padding(24)
        .disabled(controller.awaitingPlugin)
        .interactiveDismissDisabled()
    }
}
