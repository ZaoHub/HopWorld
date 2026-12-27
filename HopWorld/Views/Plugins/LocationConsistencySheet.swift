import SwiftUI

struct LocationConsistencySheet: View {
    @ObservedObject var bridge: LocationHostBridge
    @ObservedObject var controller: MacLocationController
    @ObservedObject var safari: SafariLocationSession
    let palette: PluginPalette

    @Environment(\.dismiss) private var dismiss
    @StateObject private var check = LocationConsistencyCheck()
    @State private var comparison: String?
    @State private var showingCoordinates = false

    private func appliedTarget(at now: Date) -> LocationCheckTarget? {
        guard controller.phase == .active, controller.usesSystemLocation else { return nil }
        return LocationCheckTarget(controller.target, applied: controller.applied, now: now)
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 2)) { _ in
            let now = Date()
            let target = appliedTarget(at: now)
            VStack(alignment: .leading, spacing: 14) {
                Label("定位一致性检测", systemImage: "scope")
                    .font(.title2.bold()).foregroundStyle(palette.text, palette.accent)
                summary(target, now: now)
                PluginBayCard(title: "系统实际位置", icon: "location", palette: palette) {
                    if let target {
                        reading(target, now: now)
                    } else {
                        Text(controller.phase == .off ? "开启 Mac 定位后可检测系统位置。" : "等待 Mac 定位应用有效坐标。")
                            .foregroundStyle(palette.subtext)
                    }
                } accessory: {
                    if check.state.busy {
                        ProgressView().controlSize(.small)
                        Button("取消") { check.cancel() }
                    } else {
                        Button(check.state == .idle ? "检测系统位置" : "重新检测") {
                            guard let current = appliedTarget(at: .now) else { return }
                            showingCoordinates = false
                            check.start(current, evaluate: bridge.checkMeasurement)
                        }
                        .disabled(target == nil)
                    }
                }
                if target != nil {
                    DisclosureGroup("用苹果地图链接核对") {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("在苹果地图中点「我的位置」蓝点 →「更多」→「拷贝链接」。")
                                .foregroundStyle(palette.subtext)
                            HStack {
                                Button("粘贴地图链接核对", action: compareLink)
                                if let comparison { Text(comparison) }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
                    }.font(.callout)
                }
                HStack {
                    Spacer()
                    Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }
            .onChange(of: target) { _ in
                check.cancel()
                showingCoordinates = false
                comparison = nil
            }
            .onChange(of: now) { time in
                check.refresh(for: target, now: time)
            }
        }
        .foregroundStyle(palette.text)
        .tint(palette.accent)
        .frame(width: 468, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .padding(22)
        .background(PluginBackdrop(palette: palette))
        .onDisappear { check.cancel() }
    }

    private func summary(_ target: LocationCheckTarget?, now: Date) -> some View {
        let info = bridge.locationCheckSummary(at: now)
        return PluginBayCard(title: "当前定位", icon: "mappin.and.ellipse", palette: palette) {
            LabeledContent("主节点出口", value: info.main)
            LabeledContent("Mac 定位目标") {
                if let target {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(target.fixed ? "指定坐标" : (controller.target?.area ?? "跟随主节点"))
                        coordinates(target.latitude, target.longitude).foregroundStyle(palette.subtext)
                    }
                } else {
                    Text("未应用").foregroundStyle(palette.subtext)
                }
            }
            Divider()
            LabeledContent("Safari 网页定位", value: safariStatus(at: now))
            LabeledContent("应用独立节点", value: info.independent)
            if target != nil && !info.conflicts.isEmpty {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(info.conflicts) { conflict in
                            // The card's metadata labels use intrinsic width. App names
                            // can be much longer, so give both parts room to truncate.
                            HStack(spacing: 12) {
                                Text(conflict.app.name)
                                    .foregroundStyle(palette.subtext)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Text(conflict.area)
                                    .frame(maxWidth: 242, alignment: .trailing)
                            }
                            .lineLimit(1).truncationMode(.middle)
                            .help("\(conflict.app.name) · \(conflict.area)")
                        }
                    }
                }
                .frame(height: min(68, CGFloat(info.conflicts.count) * 23))
                .foregroundStyle(palette.scheme == .dark ? Color.orange : Color(red: 0.52, green: 0.32, blue: 0.04))
            }
        }
    }

    private func safariStatus(at now: Date) -> String {
        if controller.usesSystemLocation { return "跟随系统 · 网页未验证" }
        if safari.hasRecentReceipt(at: now) { return "独立定位 · 已收到网页回执" }
        switch safari.phase {
        case .inactive: return "跟随系统 · 网页未验证"
        case .requiresSigning: return "签名不可用 · 未验证"
        case .requiresExtension: return "扩展未启用 · 未验证"
        case .failed: return "扩展连接失败 · 未验证"
        case .sent: return "已发送 · 网页未验证"
        case .ready, .active, .waiting: return "独立定位 · 暂无有效回执"
        }
    }

    @ViewBuilder private func reading(_ target: LocationCheckTarget, now: Date) -> some View {
        switch check.state.refreshed(for: target, now: now) {
        case .idle:
            Text("点击检测后读取一次系统位置，仅在本机比较，关闭后清除。")
                .foregroundStyle(palette.subtext)
        case .requestingPermission:
            Text("等待系统定位授权…")
        case .reading:
            Text("正在读取系统位置…")
        case .denied:
            HStack {
                Text("请开启定位服务并允许跃界访问位置。")
                Button("定位服务…") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
        case .timeout: Text("定位请求超时，请重试。")
        case .unavailable: Text("暂时无法获取系统位置，请稍后重试。")
        case .stale: Text("未获取到本次请求的有效位置，请重试。")
        case .expired:
            Label("检测结果已过期", systemImage: "clock").foregroundStyle(palette.subtext)
        case .measured(let result):
            HStack {
                switch result.verdict {
                case .match: Label("与目标一致", systemImage: "checkmark.circle").foregroundStyle(.green)
                case .different: Label("与目标不一致", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                case .unavailable: Label("插件未能确认，请重新检测", systemImage: "questionmark.circle")
                case .uncertain: Label("精度不足，无法确认", systemImage: "questionmark.circle")
                }
                Spacer()
                Text(result.date, style: .time).foregroundStyle(palette.subtext)
            }
            Text("距目标 \(distance(result.distance)) · 系统报告精度 \(distance(result.accuracy))")
                .monospacedDigit()
            DisclosureGroup("查看系统坐标", isExpanded: $showingCoordinates) {
                coordinates(result.latitude, result.longitude)
            }
        }
    }

    private func coordinates(_ latitude: Double, _ longitude: Double) -> some View {
        Text("\(latitude, specifier: "%.6f"), \(longitude, specifier: "%.6f")")
            .monospacedDigit().textSelection(.enabled)
    }

    private func distance(_ meters: Double) -> String {
        meters < 1000 ? String(format: "%.1f 米", meters) : String(format: "%.2f 公里", meters / 1000)
    }

    private func compareLink() {
        guard appliedTarget(at: .now) != nil, let target = controller.target else { return }
        let link = NSPasteboard.general.string(forType: .string) ?? ""
        if let meters = MacLocationReference(target).distance(fromMapsLink: link) {
            comparison = "地图链接与目标相距 \(distance(meters))。"
        } else {
            comparison = "请拷贝含坐标的苹果地图链接。"
        }
    }
}
