import AppKit
import SwiftUI

struct SubscriptionTrafficAmounts: View {
    let bytes: TrafficBytes
    var stacked = false

    var body: some View {
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2)) : AnyLayout(HStackLayout(spacing: 8))
        layout {
            Label(Self.format(bytes.upload), systemImage: "arrow.up")
                .accessibilityLabel("上行 \(Self.format(bytes.upload))")
            Label(Self.format(bytes.download), systemImage: "arrow.down")
                .accessibilityLabel("下行 \(Self.format(bytes.download))")
        }
        .monospacedDigit()
        .fixedSize()
    }

    static func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .binary)
    }
}

private struct TrafficQualityReadout: View {
    let quality: AIConnectionQuality?
    var compact = false

    private var loss: String {
        if let rate = quality?.datagrams?.lossRate {
            return String(format: "%.1f%%", rate * 100)
        }
        if quality?.datagrams != nil { return "未验证" }
        return quality == nil ? "—" : "待测"
    }

    private var jitter: String {
        if let milliseconds = quality?.jitterMs {
            return String(format: "%.1f ms", milliseconds)
        }
        return quality == nil ? "—" : "待测"
    }

    var body: some View {
        let lossReading = Text("\(compact ? "丢包" : "UDP 丢包") \(loss)")
            .fixedSize()
            .help("STUN 探测的 UDP 往返丢包率")
            .accessibilityLabel("UDP 往返丢包 \(loss)")
        let jitterReading = Text("\(compact ? "抖动" : "HTTPS 抖动") \(jitter)")
            .fixedSize()
            .help("相邻成功的 HTTPS 请求延迟差的平均值")
            .accessibilityLabel("HTTPS 延迟抖动 \(jitter)")
        ViewThatFits(in: .horizontal) {
            HStack(spacing: compact ? 6 : 16) {
                lossReading
                jitterReading
            }
            VStack(alignment: .leading, spacing: 3) {
                lossReading
                jitterReading
            }
        }
        .font(compact ? .caption2 : .callout)
        .monospacedDigit()
    }
}

struct SubscriptionTrafficView: View {
    let subscription: Subscription
    let connection: ConnectionManager
    @Binding var mainWindowSize: CGSize
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var draft = Presentation()
    @State private var didRestorePresentation = false
    @State private var selectedMultiplierNode: UUID?
    @State private var multiplierEdits: [UUID: String] = [:]
    @State private var quotaText = ""
    @State private var warningPercentText = "80"
    @State private var isEditingQuota = false
    @State private var resetDay = 1
    @State private var resetTime = Date(timeIntervalSinceReferenceDate: 0)
    @State private var reportHeight: CGFloat = 0

    var configuredApplications: [ProxyApplication] = []
    var subscriptionNodes: [ProxyNode] = []
    @AppStorage("subscriptionTraffic.presentation") private var savedPresentation = Data()
    @AppStorage("subscriptionTraffic.applicationDisplayMode") private var legacyDisplayMode: ApplicationDisplayMode = .table
    @State private var applicationURLs: [String: URL] = [:]
    private static let applicationIcons = NSCache<NSURL, NSImage>()

    private enum ApplicationDisplayMode: String, CaseIterable, Codable {
        case table, cards, bars, waveform

        var title: String {
            switch self {
            case .table: return "表格"
            case .cards: return "卡片"
            case .bars: return "条形图"
            case .waveform: return "电波"
            }
        }

        var symbol: String {
            switch self {
            case .table: return "tablecells"
            case .cards: return "square.grid.2x2"
            case .bars: return "chart.bar.xaxis"
            case .waveform: return "waveform"
            }
        }
    }

    private enum Period: String, Codable {
        case total, month, today, week, custom

        var title: String {
            switch self {
            case .total: return "总流量"
            case .month: return "当月"
            case .today: return "今日"
            case .week: return "近 7 天"
            case .custom: return "自定义"
            }
        }
    }

    private struct Presentation: Codable {
        var period: Period = .today
        var start = Date()
        var end = Date()
        var displayMode: ApplicationDisplayMode = .table
    }

    var body: some View {
        let palette = SubPalette(scheme: scheme)
        let controlRowHeight: CGFloat = 28
        let padding: CGFloat = 24
        let spacing: CGFloat = 16
        let heightLimit = max(520, mainWindowSize.height * 0.84) - 2 * (controlRowHeight + padding + spacing)
        VStack(alignment: .leading, spacing: spacing) {
            HStack(spacing: 10) {
                Text("流量监控").font(.title2.bold())
                quotaTitleControls
                Spacer(minLength: 8)
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("关闭")
                .accessibilityLabel("关闭流量监控")
                .keyboardShortcut(.cancelAction)
            }
            .frame(minHeight: controlRowHeight)

            ScrollView(.vertical, showsIndicators: false) {
                TimelineView(.periodic(from: .now, by: 2)) { context in
                    VStack(alignment: .leading, spacing: 12) {
                        subscriptionSummary(now: context.date)
                        quotaSection(now: context.date)
                        nodeMultiplierSection
                        report(now: context.date, palette: palette)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) {
                        reportHeight = $0.rounded(.up)
                    }
                }
            }
            .frame(height: reportHeight > 0 ? min(reportHeight, heightLimit) : heightLimit)

            HStack(spacing: 12) {
                applicationUsageNote
                Spacer(minLength: 0)
                Button("完成") {
                    if let encoded = try? JSONEncoder().encode(draft) { savedPresentation = encoded }
                    let quota = quotaBytes.map {
                        SubscriptionTraffic.Quota(bytes: $0, warningPercent: warningPercent, reset: resetSchedule)
                    }
                    connection.setSubscriptionNodeMultipliers(multiplierEdits.compactMapValues(parseMultiplier), for: subscription.id)
                    connection.setSubscriptionQuota(quota, for: subscription.id)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(quotaInputError != nil || multiplierEdits.values.contains { parseMultiplier($0) == nil })
            }
            .frame(height: controlRowHeight)
        }
        .padding(padding)
        .frame(width: max(680, mainWindowSize.width * 0.84))
        .onAppear {
            guard !didRestorePresentation else { return }
            draft = (try? JSONDecoder().decode(Presentation.self, from: savedPresentation))
                ?? Presentation(displayMode: legacyDisplayMode)
            let quota = connection.subscriptionTraffic.quota(for: subscription.id)
            let schedule = quota?.schedule ?? SubscriptionTraffic.ResetSchedule()
            resetDay = schedule.day
            resetTime = Calendar.current.date(bySettingHour: schedule.hour, minute: schedule.minute, second: 0,
                                              of: Date(timeIntervalSinceReferenceDate: 0)) ?? resetTime
            if let quota {
                quotaText = ProviderTraffic.editingGigabytes(quota.bytes)
                warningPercentText = quota.warningPercent.map(String.init) ?? ""
            }
            didRestorePresentation = true
        }
        .task { await loadApplicationURLs() }
    }

    private var quotaBytes: Int64? {
        let separator = Locale.current.decimalSeparator ?? "."
        let value = quotaText.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: separator, with: ".")
        guard let gigabytes = Double(value), gigabytes.isFinite, gigabytes > 0, gigabytes <= 1_000_000_000 else { return nil }
        let bytes = ProviderTraffic.bytes(fromGigabytes: gigabytes)
        return bytes > 0 ? bytes : nil
    }

    private var warningPercent: Int? {
        Int(warningPercentText.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { (1...100).contains($0) ? $0 : nil }
    }

    private var quotaInputError: String? {
        guard !quotaText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        guard quotaBytes != nil else { return "请输入有效的可用流量（GB）。" }
        if !warningPercentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, warningPercent == nil {
            return "预警百分比需为 1 到 100 的整数，留空关闭预警。"
        }
        return nil
    }

    private var resetSchedule: SubscriptionTraffic.ResetSchedule {
        let time = Calendar.current.dateComponents([.hour, .minute], from: resetTime)
        return SubscriptionTraffic.ResetSchedule(day: resetDay, hour: time.hour ?? 0, minute: time.minute ?? 0)
    }

    private var quotaTitleControls: some View {
        HStack(spacing: 8) {
            if isEditingQuota {
                HStack(spacing: 4) {
                    Text("月可用流量").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField("选填", text: $quotaText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 72)
                        .help("按重置周期累计经过该订阅节点的上下行流量，包含内置软路由。单位 GB。")
                        .accessibilityLabel("月可用流量，单位 GB")
                    Text("GB").font(.caption).foregroundStyle(.secondary)
                }
                HStack(spacing: 4) {
                    Text("预警").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField("留空关闭", text: $warningPercentText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 56)
                        .disabled(quotaText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityLabel("预警百分比")
                    Text("%").font(.caption).foregroundStyle(.secondary)
                }
                if quotaBytes != nil {
                    Picker("每月重置", selection: $resetDay) {
                        ForEach(1...31, id: \.self) { day in Text("\(day) 日").tag(day) }
                    }
                    .fixedSize()
                    .help("按本机时区重置。当月天数不足时使用月末。")
                    DatePicker("重置时间", selection: $resetTime, displayedComponents: .hourAndMinute)
                        .fixedSize()
                }
            } else {
                Text("月可用流量 \(quotaSummaryText)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("月可用流量 \(quotaSummaryText)")
                Text("预警 \(warningSummaryText)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("预警百分比 \(warningSummaryText)")
                if quotaBytes != nil {
                    Text("每月重置 \(resetDay) 日")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("每月重置 \(resetDay) 日")
                    Text("重置时间 \(resetTimeSummaryText)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("重置时间 \(resetTimeSummaryText)")
                }
            }
            Button(isEditingQuota ? "完成" : "编辑") {
                if isEditingQuota {
                    guard quotaInputError == nil else { return }
                    isEditingQuota = false
                } else {
                    isEditingQuota = true
                }
            }
            .controlSize(.small)
            .disabled(isEditingQuota && quotaInputError != nil)
            .help(isEditingQuota ? "确认额度设置，保存请点下方完成" : "编辑流量额度与重置时间")
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var quotaSummaryText: String {
        if quotaText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "未设置" }
        if let bytes = quotaBytes {
            return ProviderTraffic.gigabyteText(bytes)
        }
        return "无效"
    }

    private var warningSummaryText: String {
        if quotaText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "—" }
        if warningPercentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "关闭" }
        if let percent = warningPercent { return "\(percent)%" }
        return "无效"
    }

    private var resetTimeSummaryText: String {
        let time = Calendar.current.dateComponents([.hour, .minute], from: resetTime)
        return String(format: "%02d:%02d", time.hour ?? 0, time.minute ?? 0)
    }

    @ViewBuilder
    private func quotaSection(now: Date) -> some View {
        let error = isEditingQuota ? quotaInputError : nil
        if error != nil || quotaBytes != nil {
            VStack(alignment: .leading, spacing: 7) {
                if let error {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
                if let limit = quotaBytes {
                    let usage = connection.subscriptionTraffic.quotaUsage(for: subscription.id, schedule: resetSchedule, now: now)
                    let used = usage.bytes.total
                    let usedText = ByteCountFormatter.string(fromByteCount: used, countStyle: .binary)
                    let limitText = ProviderTraffic.gigabyteText(limit)
                    ProgressView(value: min(1, Double(used) / Double(limit))) {
                        HStack {
                            Text("本周期计费用量 \(usedText) / \(limitText)")
                            Spacer()
                            Text("下次重置 \(usage.nextReset.formatted(date: .abbreviated, time: .shortened))")
                                .foregroundStyle(.secondary)
                        }
                        .font(.caption)
                    }
                    if usage.incompleteBoundary {
                        Text("重置当天的部分旧记录缺少分时明细，已用量只计入可确认的部分。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var nodeMultiplierSection: some View {
        DisclosureGroup("节点流量倍率") {
            VStack(alignment: .leading, spacing: 6) {
                if subscriptionNodes.isEmpty {
                    Text("此订阅暂无节点").font(.caption).foregroundStyle(.secondary)
                } else {
                    let nodeID = selectedMultiplierNode ?? subscriptionNodes.first?.id
                    HStack(spacing: 10) {
                        Picker("节点", selection: Binding(get: { nodeID }, set: { selectedMultiplierNode = $0 })) {
                            ForEach(subscriptionNodes) { node in
                                Text(node.name + " · " + multiplierText(for: node.id) + "×").tag(Optional(node.id))
                            }
                        }
                        if let nodeID {
                            TextField("流量倍率", text: Binding(
                                get: { multiplierText(for: nodeID) },
                                set: { multiplierEdits[nodeID] = $0 }
                            ))
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 70)
                            .id(nodeID)
                            Text("×").foregroundStyle(.secondary)
                        }
                    }
                    Text("默认 1×。保存后按节点倍率计入额度和预警，已记账的用量保留原倍率。")
                        .font(.caption).foregroundStyle(.secondary)
                    if multiplierEdits.values.contains(where: { parseMultiplier($0) == nil }) {
                        Text("倍率需为 0 到 100，最多两位小数。").font(.caption).foregroundStyle(.red)
                    }
                }
            }
            .padding(.top, 6)
        }
    }

    private func multiplierText(for nodeID: UUID) -> String {
        if let value = multiplierEdits[nodeID] { return value }
        let value = connection.subscriptionTraffic.multiplier(for: nodeID, subscriptionID: subscription.id)
        return (Double(value) / 100).formatted(.number.grouping(.never).precision(.fractionLength(0...2)))
    }

    private func parseMultiplier(_ value: String) -> Int? {
        let separator = Locale.current.decimalSeparator ?? "."
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: separator, with: ".")
        guard let number = Double(text), (0...100).contains(number) else { return nil }
        let scaled = number * 100
        let rounded = scaled.rounded()
        return abs(scaled - rounded) < 0.000_001 ? Int(rounded) : nil
    }

    private func subscriptionSummary(now: Date) -> some View {
        let quality = connection.trafficQuality(for: subscription.id, now: now)
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(subscription.name)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .help(subscription.name)
            Spacer(minLength: 0)
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Label("当前链路", systemImage: "waveform.path.ecg")
                    .font(.callout.weight(.semibold))
                TrafficQualityReadout(quality: quality)
            }
            .fixedSize(horizontal: true, vertical: false)
            .help(quality == nil ? "连接此订阅的代理节点后显示" : "")
        }
    }

    private func report(now: Date, palette: SubPalette) -> some View {
        let history = connection.subscriptionTraffic
        let calendar = Calendar.current
        let today = SubscriptionTraffic.day(now)
        let weekStart = calendar.date(byAdding: .day, value: -6, to: now) ?? now
        let monthStart = today - today % 100 + 1
        let ranges: [Period: ClosedRange<Int>] = [
            .month: monthStart...today,
            .today: today...today,
            .week: SubscriptionTraffic.day(weekStart)...today,
            .custom: SubscriptionTraffic.day(draft.start)...max(SubscriptionTraffic.day(draft.start), SubscriptionTraffic.day(draft.end))
        ]
        let summaries = [Period.total, .month, .today, .week].map { choice in
            (choice, history.usage(for: subscription.id, days: ranges[choice]))
        }
        let selected = summaries.first { $0.0 == draft.period }?.1
            ?? history.usage(for: subscription.id, days: ranges[.custom])
        var applications = selected.applications.values.sorted {
            let lhs = $0.bytes.total
            let rhs = $1.bytes.total
            return lhs == rhs ? $0.name.localizedStandardCompare($1.name) == .orderedAscending : lhs > rhs
        }
        let unattributed = selected.unattributed
        if !unattributed.isEmpty {
            applications.append(.init(id: SubscriptionTraffic.unattributedApplicationID, name: "未归属应用", bytes: unattributed))
        }

        let trends = draft.displayMode == .waveform
            ? history.applicationWaveform(for: subscription.id, days: ranges[draft.period], now: now)
            : nil
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                ForEach(summaries, id: \.0) { choice, usage in
                    periodCard(choice, bytes: usage.bytes, palette: palette)
                }
                periodCard(.custom, bytes: nil, palette: palette)
            }
            if draft.period == .custom {
                HStack(spacing: 12) {
                    DatePicker("开始日期", selection: $draft.start, in: ...max(now, draft.start), displayedComponents: .date)
                    DatePicker("结束日期", selection: $draft.end, in: draft.start...max(now, draft.start, draft.end), displayedComponents: .date)
                }
                .fixedSize()
                .onChange(of: draft.start) { if draft.end < $0 { draft.end = $0 } }
            }

            HStack {
                Text("应用用量").font(.headline)
                Spacer()
                Picker("应用用量显示方式", selection: $draft.displayMode) {
                    ForEach(ApplicationDisplayMode.allCases, id: \.self) { mode in
                        Image(systemName: mode.symbol)
                            .accessibilityLabel(mode.title)
                            .help(mode.title)
                            .tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
            }

            if applications.isEmpty {
                Text("所选时段暂无流量记录").foregroundStyle(.secondary)
            } else {
                applicationUsage(applications, palette: palette, trends: trends)
            }
        }
    }

    private var applicationUsageNote: some View {
        Text("流量从启用监控后累计。能识别的应用单独列出，Safari 与分不清归属的苹果网页进程记为「系统应用」，其余归入「未归属应用」。")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func periodCard(_ choice: Period, bytes: TrafficBytes?, palette: SubPalette) -> some View {
        let selected = draft.period == choice
        return Button { draft.period = choice } label: {
            VStack(alignment: .leading, spacing: 5) {
                if let bytes {
                    Text(choice.title)
                        .font(.system(size: 15, weight: .semibold))
                    ViewThatFits(in: .horizontal) {
                        SubscriptionTrafficAmounts(bytes: bytes)
                        SubscriptionTrafficAmounts(bytes: bytes, stacked: true)
                    }
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                } else {
                    Label(choice.title, systemImage: "calendar")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(selected ? palette.accent : .primary)
                }
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(selected ? palette.accent.opacity(0.14) : palette.card, in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(selected ? palette.accent : palette.cardBorder)
            }
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private func applicationUsage(_ apps: [SubscriptionTraffic.Application], palette: SubPalette,
                                  trends: SubscriptionTraffic.ApplicationWaveform?) -> some View {
        switch draft.displayMode {
        case .table:
            VStack(spacing: 0) {
                applicationTableRow {
                    Text("应用").frame(maxWidth: .infinity, alignment: .leading)
                    tableValue("上行")
                    tableValue("下行")
                    tableValue("合计")
                }
                .font(.callout.weight(.semibold))
                .background(palette.card)
                .accessibilityAddTraits(.isHeader)

                Divider()

                ForEach(Array(apps.enumerated()), id: \.element.id) { index, app in
                    applicationTableRow {
                        applicationLabel(app, iconSize: 24)
                            .font(.body.weight(.medium))
                            .frame(maxWidth: .infinity, alignment: .leading)
                        tableValue(SubscriptionTrafficAmounts.format(app.bytes.upload), label: "上行")
                        tableValue(SubscriptionTrafficAmounts.format(app.bytes.download), label: "下行")
                        tableValue(SubscriptionTrafficAmounts.format(app.bytes.total), label: "合计")
                    }
                    .background(index.isMultiple(of: 2) ? Color.clear : palette.card, in: RoundedRectangle(cornerRadius: 6))
                }
            }
        case .cards:
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 195), spacing: 10)], spacing: 10) {
                ForEach(apps) { app in
                    HStack(spacing: 12) {
                        applicationIconView(app, size: 40)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(app.name)
                                .font(.system(size: 15, weight: .semibold))
                                .lineLimit(1)
                                .help(app.name)
                            Text(SubscriptionTrafficAmounts.format(app.bytes.total))
                                .font(.title3.weight(.semibold).monospacedDigit())
                                .accessibilityLabel("合计 \(SubscriptionTrafficAmounts.format(app.bytes.total))")
                            ViewThatFits(in: .horizontal) {
                                SubscriptionTrafficAmounts(bytes: app.bytes)
                                SubscriptionTrafficAmounts(bytes: app.bytes, stacked: true)
                            }
                            .font(.callout)
                            .foregroundStyle(palette.subtext)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(12)
                    .frame(minHeight: 96, alignment: .leading)
                    .background(palette.card, in: RoundedRectangle(cornerRadius: 8))
                    .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.cardBorder) }
                }
            }
        case .bars, .waveform:
            let maximum = Double(max(1, apps.map(\.bytes.total).max() ?? 1))
            LazyVStack(alignment: .leading, spacing: 10) {
                if let trends {
                    Text(applicationWaveformCaption(trends))
                        .font(.caption)
                        .foregroundStyle(palette.subtext)
                }
                ForEach(apps) { app in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 10) {
                            applicationLabel(app, iconSize: 26)
                                .font(.system(size: 15, weight: .semibold))
                                .frame(maxWidth: .infinity, alignment: .leading)
                            SubscriptionTrafficAmounts(bytes: app.bytes)
                                .font(.callout)
                                .foregroundStyle(palette.subtext)
                            Text(SubscriptionTrafficAmounts.format(app.bytes.total))
                                .font(.system(size: 15, weight: .semibold).monospacedDigit())
                                .lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                                .accessibilityLabel("合计 \(SubscriptionTrafficAmounts.format(app.bytes.total))")
                        }
                        if let trends {
                            if trends.buckets.count > 1 {
                                let points = trends.buckets.map { $0[app.id] ?? TrafficBytes() }
                                TrafficWaveChart(points: evenlySpacedWave(points))
                            }
                        } else {
                            GeometryReader { geometry in
                                HStack(spacing: 0) {
                                    Color.orange.frame(width: geometry.size.width * Double(app.bytes.upload) / maximum)
                                    Color.blue.frame(width: geometry.size.width * Double(app.bytes.download) / maximum)
                                }
                                .clipShape(Capsule())
                            }
                            .frame(height: 7)
                            .background(palette.cardBorder, in: Capsule())
                            .accessibilityHidden(true)
                        }
                    }
                }
            }
        }
    }

    private func applicationWaveformCaption(_ waveform: SubscriptionTraffic.ApplicationWaveform) -> String {
        let interval = waveformIntervalTitle(waveform.interval)
        return waveform.buckets.count == 1 ? interval + " · 仅 1 个采样时段，暂无趋势" : interval
    }

    private func applicationTableRow(@ViewBuilder content: () -> some View) -> some View {
        HStack(spacing: 12, content: content)
            .padding(.horizontal, 12)
            .frame(minHeight: 32)
    }

    private func tableValue(_ value: String, label: String? = nil) -> some View {
        Text(value)
            .monospacedDigit()
            .lineLimit(1)
            .frame(width: 112, alignment: .leading)
            .accessibilityLabel(label.map { "\($0) \(value)" } ?? value)
    }

    private func applicationLabel(_ app: SubscriptionTraffic.Application, iconSize: CGFloat) -> some View {
        HStack(spacing: 8) {
            applicationIconView(app, size: iconSize)
            Text(app.name).lineLimit(1).help(app.name)
        }
    }

    private func applicationIconView(_ app: SubscriptionTraffic.Application, size: CGFloat) -> some View {
        Group {
            if let icon = applicationIcon(for: app) {
                Image(nsImage: icon).resizable().scaledToFit()
            } else {
                Image(systemName: applicationSymbol(for: app.id))
                    .resizable().scaledToFit().foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private func applicationSymbol(for id: String) -> String {
        if id == SubscriptionTraffic.unattributedApplicationID { return "questionmark.app" }
        if id == ApplicationTrafficIdentity.systemWebUser { return "globe" }
        return "app.dashed"
    }

    private func applicationIcon(for app: SubscriptionTraffic.Application) -> NSImage? {
        let url = applicationURLs[app.id]
            ?? app.bundleIdentifier.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
        guard let url else { return nil }
        if let icon = Self.applicationIcons.object(forKey: url as NSURL) { return icon }
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        Self.applicationIcons.setObject(icon, forKey: url as NSURL)
        return icon
    }

    private func loadApplicationURLs() async {
        let configured = configuredApplications.map { URL(fileURLWithPath: $0.path) }
        let running = NSWorkspace.shared.runningApplications.compactMap(\.bundleURL)
        applicationURLs = await Task.detached(priority: .utility) {
            Self.indexApplicationURLs(configured + running)
        }.value
    }

    nonisolated private static func indexApplicationURLs(_ known: [URL]) -> [String: URL] {
        let directories = [URL(fileURLWithPath: "/Applications"), URL(fileURLWithPath: "/System/Applications"),
                           FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")]
        var urls = known
        for directory in directories {
            guard let entries = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil,
                                                               options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for case let url as URL in entries where url.pathExtension.lowercased() == "app" {
                urls.append(url)
            }
        }
        return Dictionary(urls.map { url in
            let canonical = url.resolvingSymlinksInPath().standardizedFileURL
            return (ApplicationTrafficIdentity.user(forPath: canonical.path), canonical)
        }, uniquingKeysWith: { first, _ in first })
    }
}

struct SidebarTrafficCard: View {
    private enum DisplayMode: String {
        case numbers, waveform
    }

    @EnvironmentObject private var appState: AppState
    @AppStorage("sidebar.trafficDisplayMode") private var displayMode: DisplayMode = .numbers
    @State private var selectedSubscription: Subscription?
    let connection: ConnectionManager
    let mainWindowSize: Binding<CGSize>

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                Label("流量监控", systemImage: displayMode == .waveform ? "waveform" : "chart.bar")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 2)
                Button {
                    displayMode = displayMode == .numbers ? .waveform : .numbers
                } label: {
                    Image(systemName: displayMode == .numbers ? "waveform" : "text.alignleft")
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.borderless)
                .help(displayMode == .numbers ? "切换到电波式" : "切换到数字式")
                .accessibilityLabel(displayMode == .numbers ? "切换到电波式" : "切换到数字式")
            }

            TimelineView(.periodic(from: .now, by: 1)) { context in
                if let id = connection.activeTrafficSubscriptionID ?? appState.softwareRouter.activeTrafficSubscriptionID, let subscription = appState.subscription(for: id) {
                    let history = connection.subscriptionTraffic
                    let day = SubscriptionTraffic.day(context.date)
                    let totals = history.cardTotals(for: id, today: day)
                    let today = displayMode == .waveform
                        ? history.totalsWaveform(for: id, days: day...day, now: context.date) : nil
                    let cumulative = displayMode == .waveform
                        ? history.totalsWaveform(for: id, days: nil, now: context.date) : nil
                    VStack(alignment: .leading, spacing: 7) {
                        subscriptionHeading(subscription)
                        if displayMode == .waveform {
                            waveform(now: context.date, samples: connection.activeTrafficSubscriptionID == id
                                ? connection.subscriptionTrafficRates : appState.softwareRouter.subscriptionTrafficRates)
                        } else {
                            TrafficQualityReadout(quality: connection.trafficQuality(for: id, now: context.date), compact: true)
                                .foregroundStyle(.secondary)
                        }
                        usageRow("今日", bytes: totals.today, trend: today)
                        usageRow("累计", bytes: totals.total, trend: cumulative)
                    }
                } else {
                    Text("连接订阅节点后显示用量")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.08)) }
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
        .sheet(item: $selectedSubscription) { subscription in
            SubscriptionTrafficView(subscription: subscription, connection: connection, mainWindowSize: mainWindowSize,
                                    configuredApplications: appState.settings.proxyApplications,
                                    subscriptionNodes: appState.nodes.filter { $0.subscriptionID == subscription.id && !$0.pendingRemoval })
        }
    }

    private func subscriptionHeading(_ subscription: Subscription) -> some View {
        let link = Button { selectedSubscription = subscription } label: {
            Text(subscription.name).lineLimit(1)
        }
        .buttonStyle(.link)
        .help("查看流量明细 · \(subscription.name)")
        let caption = Text("近 30 秒速率").font(.caption2).foregroundStyle(.secondary)

        return Group {
            if displayMode == .waveform {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        link.fixedSize()
                        Spacer(minLength: 0)
                        caption.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        link
                        caption
                    }
                }
            } else {
                link
            }
        }
    }

    private func usageRow(_ title: String, bytes: TrafficBytes,
                          trend: SubscriptionTraffic.Waveform<TrafficBytes>?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text(title)
                if let trend, trend.buckets.count > 1 {
                    Text(waveformIntervalTitle(trend.interval))
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 2)
                Text(SubscriptionTrafficAmounts.format(bytes.total))
                    .fontWeight(.semibold)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            if let trend {
                if trend.buckets.count > 1 {
                    TrafficWaveChart(points: evenlySpacedWave(trend.buckets))
                } else {
                    Text("暂无趋势").font(.caption2).foregroundStyle(.secondary)
                }
            }
            directions(bytes).font(.caption2)
        }
        .monospacedDigit()
    }

    private func directions(_ bytes: TrafficBytes, isRate: Bool = false) -> some View {
        let suffix = isRate ? "/s" : ""
        let upload = SubscriptionTrafficAmounts.format(bytes.upload) + suffix
        let download = SubscriptionTrafficAmounts.format(bytes.download) + suffix
        return HStack(spacing: 4) {
            Text("↑ " + upload)
                .foregroundStyle(displayMode == .waveform ? Color.orange : Color.secondary)
                .accessibilityLabel("上行 " + upload)
            Spacer(minLength: 2)
            Text("↓ " + download)
                .foregroundStyle(displayMode == .waveform ? Color.blue : Color.secondary)
                .accessibilityLabel("下行 " + download)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
    }

    private func waveform(now: Date, samples: [SubscriptionTrafficSession.RateSample]) -> some View {
        let duration = SubscriptionTrafficSession.rateWindow
        let samples = samples.filter { now.timeIntervalSince($0.time) <= duration }
        let points: [TrafficWavePoint] = samples.map {
            (1 - max(0, now.timeIntervalSince($0.time)) / duration, $0.bytesPerSecond)
        }

        return VStack(alignment: .leading, spacing: 3) {
            if let latest = samples.last {
                TrafficWaveChart(points: points, quality: samples)
                    .help("下方电波：红色虚线表示 UDP 丢包，紫色实线表示 HTTPS 抖动，灰色表示零值。")
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("近 30 秒网络电波")
                    .accessibilityValue(waveformQualityDescription(latest))
                directions(latest.bytesPerSecond, isRate: true).font(.caption2).monospacedDigit()
            } else {
                Text("正在采样…").font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private func waveformQualityDescription(_ sample: SubscriptionTrafficSession.RateSample) -> String {
        let loss = sample.lossRate.map { String(format: "%.1f%%", $0 * 100) } ?? "未测得"
        let jitter = sample.jitterMs.map { String(format: "%.1f ms", $0) } ?? "未测得"
        return "UDP 丢包 \(loss)，HTTPS 抖动 \(jitter)"
    }

}

private func waveformIntervalTitle(_ interval: SubscriptionTraffic.WaveformInterval) -> String {
    switch interval {
    case .second: return "每秒"
    case .fiveSeconds, .tenSeconds, .thirtySeconds: return "每 \(interval.rawValue) 秒"
    case .minute: return "每分钟"
    case .fiveMinutes, .fifteenMinutes: return "每 \(interval.rawValue / 60) 分钟"
    case .hour: return "按小时"
    case .day: return "按记录日"
    }
}

private typealias TrafficWavePoint = (position: Double, bytes: TrafficBytes)

private func evenlySpacedWave(_ buckets: [TrafficBytes]) -> [TrafficWavePoint] {
    let steps = Double(max(1, buckets.count - 1))
    return buckets.enumerated().map { (Double($0.offset) / steps, $0.element) }
}

private struct TrafficWaveChart: View {
    let points: [TrafficWavePoint]
    var quality: [SubscriptionTrafficSession.RateSample] = []

    var body: some View {
        let ceiling = max(1, points.map { max($0.bytes.upload, $0.bytes.download) }.max() ?? 0)
        let hasQualityTrack = !quality.isEmpty
        let jitterCeiling = max(1, quality.compactMap(\.jitterMs).max() ?? 0)
        let positions = points.map(\.position)

        return Canvas { context, size in
            let rateHeight: CGFloat = 28
            drawWave(in: context, size: CGSize(width: size.width, height: rateHeight), top: 0, color: .blue,
                     dash: [], positions: positions, ratios: points.map { Double($0.bytes.download) / Double(ceiling) })
            drawWave(in: context, size: CGSize(width: size.width, height: rateHeight), top: 0, color: .orange,
                     dash: [3, 2], positions: positions, ratios: points.map { Double($0.bytes.upload) / Double(ceiling) })

            if hasQualityTrack {
                var separator = Path()
                separator.move(to: CGPoint(x: 2, y: rateHeight + 3))
                separator.addLine(to: CGPoint(x: size.width - 2, y: rateHeight + 3))
                context.stroke(separator, with: .color(.secondary.opacity(0.3)), lineWidth: 0.5)
                let track = CGSize(width: size.width, height: 23)
                drawWave(in: context, size: track, top: rateHeight + 6, color: .purple, zeroColor: .secondary.opacity(0.6), dash: [],
                         positions: positions, ratios: quality.map { $0.jitterMs.map { $0 / jitterCeiling } })
                drawWave(in: context, size: track, top: rateHeight + 6, color: .red, zeroColor: .secondary.opacity(0.6), dash: [3, 2],
                         positions: positions, ratios: quality.map(\.lossRate))
            }
        }
        .frame(height: hasQualityTrack ? 57 : 28)
        .accessibilityHidden(!hasQualityTrack)
    }

    private func drawWave(in context: GraphicsContext, size: CGSize, top: CGFloat, color: Color,
                          zeroColor: Color? = nil, dash: [CGFloat], positions: [Double], ratios: [Double?]) {
        var highlight = Path()
        var baseline = Path()
        var previous: (point: CGPoint, ratio: Double)?
        var lastSegmentWasBaseline: Bool?

        func drawPoint(_ sample: (point: CGPoint, ratio: Double), diameter: CGFloat) {
            let rect = CGRect(x: sample.point.x - diameter / 2, y: sample.point.y - diameter / 2,
                              width: diameter, height: diameter)
            context.fill(Path(ellipseIn: rect), with: .color(sample.ratio == 0 ? zeroColor ?? color : color))
        }

        func appendSegment(to path: inout Path, from start: CGPoint, to end: CGPoint, startsSegment: Bool) {
            if startsSegment { path.move(to: start) }
            path.addLine(to: end)
        }

        for (position, ratio) in zip(positions, ratios) {
            guard let ratio else {
                previous = nil
                lastSegmentWasBaseline = nil
                continue
            }
            let point = CGPoint(x: position * (size.width - 4) + 2,
                                y: top + (1 - ratio) * (size.height - 4) + 2)
            if let previous {
                let isBaseline = zeroColor != nil && previous.ratio == 0 && ratio == 0
                let startsSegment = lastSegmentWasBaseline != isBaseline
                if isBaseline {
                    appendSegment(to: &baseline, from: previous.point, to: point, startsSegment: startsSegment)
                } else {
                    appendSegment(to: &highlight, from: previous.point, to: point, startsSegment: startsSegment)
                }
                lastSegmentWasBaseline = isBaseline
            } else {
                drawPoint((point, ratio), diameter: 2)
            }
            previous = (point, ratio)
        }
        let style = StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: dash)
        if let zeroColor {
            context.stroke(baseline, with: .color(zeroColor), style: style)
        }
        context.stroke(highlight, with: .color(color), style: style)
        if let previous { drawPoint(previous, diameter: 3) }
    }
}
