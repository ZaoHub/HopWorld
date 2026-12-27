import SwiftUI

#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct ExchangePluginView: View {
    @Environment(\.colorScheme) private var colorScheme
    #if os(macOS)
    var openPlugins: () -> Void
    #endif
    @ObservedObject private var model = ExchangeController.shared
    @State private var page = ExchangePluginPage.overview
    @State private var callback = ""
    @State private var showsEndpoint = false
    @State private var showsCallback = false
    #if os(iOS)
    @State private var consent: Set<String> = []
    @State private var showsConsent = false
    #endif
    @State private var draftOrigin = ""
    @State private var draftIssuer = ""
    @State private var draftClient = ""
    @State private var endpointNote = ""
    @State private var resourceID = ""
    @State private var term = 300
    @State private var securityStep: SecurityStep?
    @State private var reportNote = ""
    @State private var toast: String?
    @State private var toastID = 0

    private var face: ExchangeFace { ExchangeFace(scheme: colorScheme) }

    var body: some View {
        VStack(spacing: 0) {
            #if os(macOS)
            titleBar
            #endif
            tabBar
            stage
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(face.window.ignoresSafeArea())
        .accentColor(face.accent)
        .onAppear { showPrompt(model.status) }
        .onReceive(model.$status.dropFirst()) { showPrompt($0) }
        .overlay(alignment: .top) { promptToast }
        .sheet(isPresented: $showsEndpoint) { endpointSheet }
        .sheet(isPresented: $showsCallback) { callbackSheet }
        #if os(iOS)
        .sheet(isPresented: $showsConsent) { consentSheet }
        #endif
        .sheet(item: $securityStep) { securitySheet($0) }
    }

    #if os(macOS)
    private var titleBar: some View {
        HStack {
            Text("HopWorld-Exchange")
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(face.text)
            Spacer()
            Button(action: openPlugins) {
                Label(model.language == "en" ? "Plugins" : "返回插件中心", systemImage: "chevron.left")
            }
            .buttonStyle(.plain)
            .foregroundColor(face.accent)
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 16)
        .frame(height: 44)
    }
    #endif

    private var tabBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(ExchangePluginPage.available) { item in
                    let selected = page == item
                    Button { page = item } label: {
                        Text(model.text(item.title))
                            .font(.system(size: 13, weight: selected ? .semibold : .regular))
                            .foregroundColor(selected ? face.text : face.subtext)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 32)
                            .background {
                                if selected {
                                    RoundedRectangle(cornerRadius: 8, style: .continuous).fill(face.pill)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
    }

    #if os(iOS)
    private var consentList: some View {
        let permissions = ExchangeManifest.permissions.sorted()
        return VStack(spacing: 0) {
            ForEach(Array(permissions.enumerated()), id: \.element) { index, permission in
                switchRow(permissionTitle(permission), isOn: Binding(
                    get: { consent.contains(permission) },
                    set: { if $0 { consent.insert(permission) } else { consent.remove(permission) } }
                ))
                if index < permissions.count - 1 {
                    Rectangle().fill(face.line).frame(height: 1)
                }
            }
        }
    }
    #endif

    private enum Stage {
        case off, working, broken, signIn, account, page
    }

    private var stageKind: Stage {
        switch model.lifecycle {
        case .absent, .installedDisabled: return .off
        case .disabling, .uninstalling: return .working
        case .error, .incompatible: return .broken
        case .enabled:
            if page == .overview { return model.signedIn ? .account : .signIn }
            if !model.signedIn && page != .security && page != .devices { return .signIn }
            return .page
        }
    }

    private var stage: some View {
        GeometryReader { geo in
            ScrollView {
                Group {
                    switch stageKind {
                    case .off: gate(offGate).frame(minHeight: geo.size.height)
                    case .working: gate(workingGate).frame(minHeight: geo.size.height)
                    case .broken: gate(brokenGate).frame(minHeight: geo.size.height)
                    case .signIn: gate(signInGate).frame(minHeight: geo.size.height)
                    case .account: accountOverview.frame(maxWidth: .infinity, minHeight: geo.size.height, alignment: .top)
                    case .page: pageContent.frame(maxWidth: .infinity, minHeight: geo.size.height, alignment: .top)
                    }
                }
            }
        }
    }

    private func gate<Content: View>(_ content: Content) -> some View {
        content.frame(maxWidth: .infinity)
    }

    private var offGate: some View {
        VStack(spacing: 14) {
            iconWell("powerplug")
            heroTitle(model.language == "en" ? "Exchange is off" : "Exchange 未启用")
            heroSubtitle(model.language == "en" ? "Enabling does not share this device's network." : "启用后不会自动共享本机网络")
            #if os(macOS)
            Button("返回插件中心", action: openPlugins)
            #else
            heroButton(model.language == "en" ? "Enable Exchange" : "启用 Exchange", symbol: "arrow.right") {
                if model.lifecycle == .installedDisabled {
                    model.enable()
                } else {
                    consent = []
                    showsConsent = true
                }
            }
            #endif
        }
    }

    private var workingGate: some View {
        VStack(spacing: 14) {
            ProgressView()
            heroTitle(model.lifecycle == .uninstalling
                      ? (model.language == "en" ? "Removing Exchange" : "正在卸载")
                      : (model.language == "en" ? "Disabling Exchange" : "正在停用"))
            heroSubtitle(model.language == "en" ? "This device's network stays unshared." : "本机网络保持不共享")
        }
    }

    private var brokenGate: some View {
        VStack(spacing: 14) {
            iconWell("exclamationmark.triangle")
            heroTitle(model.language == "en" ? "Exchange is unavailable" : "Exchange 无法使用")
            heroSubtitle(model.language == "en" ? "Remove the local plugin data to continue." : "卸载本地数据后才能继续。")
            #if os(macOS)
            Button("返回插件中心", action: openPlugins)
            #else
            heroButton(model.language == "en" ? "Remove" : "卸载", symbol: "arrow.right") {
                Task { await model.uninstall() }
            }
            #endif
        }
    }

    private var signInGate: some View {
        VStack(spacing: 14) {
            iconWell("arrow.up.forward.square")
            heroTitle(model.language == "en" ? "Sign in to Exchange" : "登录 Exchange")
            heroSubtitle(model.language == "en" ? "Sign in to use the pool and see exchange rights." : "登录后可使用资源池并查看交换权益")
            heroButton(model.text("登录"), symbol: "arrow.up.right") { Task { await openLogin() } }
            Text(model.language == "en" ? "Continues in your browser" : "将在浏览器中继续")
                .font(.system(size: 13))
                .foregroundColor(face.subtext)
            Button(model.language == "en" ? "Finish sign-in" : "完成登录") {
                callback = ""
                showsCallback = true
            }
            .buttonStyle(.plain)
            .font(.system(size: 13, weight: .medium))
            .foregroundColor(face.accent)
            .frame(minHeight: 32)
        }
    }

    private var accountOverview: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(model.language == "en" ? "Signed in on this device" : "本设备已登录")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(face.accent)
            Text(model.spendableText())
                .font(.system(size: 32, weight: .semibold))
                .foregroundColor(face.text)
            Text(model.language == "en" ? "Spendable" : "可使用")
                .font(.system(size: 13))
                .foregroundColor(face.subtext)
            balance(model.language == "en" ? "Available" : "可用", model.account.map { MicroCR.display($0.available) })
            balance(model.language == "en" ? "Pending" : "待结算", model.account.map { MicroCR.display($0.pending) })
            balance(model.language == "en" ? "Reserved" : "预留", model.account.map { MicroCR.display($0.reserved) })
            balance(model.language == "en" ? "Frozen" : "冻结", model.account.map { MicroCR.display($0.frozen) })
            balance(model.language == "en" ? "Platform reserve 50%" : "平台储备 50%", Optional(model.reserveText()))
            Text(model.language == "en"
                 ? "CR is an internal resource unit, not cash and not withdrawable. Platform reserve is not part of the personal balance."
                 : "CR（暂定）是内部资源权益，不是现金，也不能提现。平台储备不计入个人可用余额。")
                .font(.system(size: 13))
                .foregroundColor(face.subtext)
                .fixedSize(horizontal: false, vertical: true)
            if let account = model.account {
                Text(model.language == "en" ? "Server time \(account.serverTime). Cached \(account.fetchedAt)." : "平台时间 \(account.serverTime)。本地缓存 \(account.fetchedAt)。")
                    .font(.system(size: 13))
                    .foregroundColor(face.subtext)
            }
            HStack(spacing: 10) {
                quietButton(model.text("刷新")) { Task { await model.refresh() } }
                quietButton(model.text("退出")) { Task { await model.signOut() } }
            }
        }
        .padding(24)
    }

    @ViewBuilder private var pageContent: some View {
        switch page {
        case .overview: EmptyView()
        case .pool: pool
        case .resources: resources
        case .ledger: ledger
        case .devices: devices
        case .security: security
        }
    }

    private var footer: some View {
        VStack(spacing: 0) {
            Rectangle().fill(face.line).frame(height: 1)
            HStack(spacing: 12) {
                Label(model.language == "en" ? "This device is not sharing its network" : "本机网络未共享", systemImage: "checkmark.shield")
                    .font(.system(size: 13))
                    .foregroundColor(face.subtext)
                    .labelStyle(.titleAndIcon)
                Spacer(minLength: 8)
                if model.lifecycle == .enabled {
                    Button {
                        draftOrigin = model.originText
                        draftIssuer = model.issuerText
                        draftClient = model.clientID
                        endpointNote = ""
                        showsEndpoint = true
                    } label: {
                        HStack(spacing: 4) {
                            Text(model.language == "en" ? "Advanced" : "高级配置")
                            Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold))
                        }
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(face.accent)
                        .frame(minHeight: 32)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
    }

    private var promptToast: some View {
        Group {
            if let toast {
                Text(toast)
                    .font(.callout)
                    .multilineTextAlignment(.center)
                    .foregroundColor(face.text)
                    .lineLimit(3)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity)
                    .background(face.pill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(face.cardBorder, lineWidth: 1))
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .onTapGesture { self.toast = nil }
            }
        }
        .accessibilityAddTraits(.isStaticText)
    }

    private func showPrompt(_ status: String) {
        guard promptText(status) != nil else { return }
        toast = status
        toastID += 1
        let shown = toastID
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            if toastID == shown { toast = nil }
        }
    }

    private func promptText(_ status: String) -> String? {
        let calm = ["未安装", "已安装并停用", "已启用。尚未登录", "已停用。", "正在停用。", "已卸载本地插件"]
        if status.isEmpty || calm.contains(where: { status.hasPrefix($0) }) { return nil }
        return status
    }

    private func iconWell(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 20, weight: .medium))
            .foregroundColor(face.accent)
            .frame(width: 52, height: 52)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(face.accent.opacity(0.08)))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(face.accent.opacity(0.45), lineWidth: 1))
            .accessibilityHidden(true)
    }

    private func heroTitle(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 24, weight: .semibold))
            .foregroundColor(face.text)
            .multilineTextAlignment(.center)
    }

    private func heroSubtitle(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 14))
            .foregroundColor(face.subtext)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 360)
    }

    private func heroButton(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(title)
                Image(systemName: symbol).font(.system(size: 13, weight: .semibold))
            }
            .font(.system(size: 15, weight: .semibold))
            .foregroundColor(face.onAccent)
            .padding(.horizontal, 18)
            .frame(minHeight: 44)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(face.hero))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }

    private var pool: some View {
        faceCard(model.text("资源池"), icon: "square.stack.3d.up") {
            if model.catalog.isEmpty {
                Text(model.language == "en" ? "No catalog yet. Refresh after signing in. Empty is not a successful integration." : "还没有目录。登录后刷新。空列表不代表已经联调成功。")
                    .foregroundColor(face.subtext)
            }
            ForEach(model.catalog) { item in
                insetRow {
                    Text("\(item.region) · \(item.protocolName) · \(item.ipAttribute)")
                        .foregroundColor(face.text)
                    Text(model.language == "en"
                         ? "Stock \(item.stock), IPv6 \(item.ipv6 ? "yes" : "no"), UDP \(item.udp ? "yes" : "no"), price \(item.priceVersion)"
                         : "库存 \(item.stock)，IPv6 \(item.ipv6 ? "有" : "无")，UDP \(item.udp ? "有" : "无")，价格版本 \(item.priceVersion)")
                        .font(.caption)
                        .foregroundColor(face.subtext)
                    Text(item.healthCheckedAt.map { model.language == "en" ? "Health \($0)" : "健康检测 \($0)" } ?? (model.language == "en" ? "No health time" : "没有健康检测时间"))
                        .font(.caption)
                        .foregroundColor(face.subtext)
                    quietButton(model.language == "en" ? "Quote" : "获取报价") {
                        resourceID = item.id
                        Task { await model.requestQuote(resourceID: item.id, termSeconds: term, quotaBytes: "1073741824") }
                    }
                }
            }
            Picker(model.language == "en" ? "Term" : "期限", selection: $term) {
                Text(model.language == "en" ? "5 minutes" : "5 分钟").tag(300)
                Text(model.language == "en" ? "1 hour" : "1 小时").tag(3600)
            }
            .pickerStyle(SegmentedPickerStyle())
            .modifier(ExchangeSegmentTint(color: face.accent))
            .id(model.language)
            Text(model.language == "en" ? "Quota request: 1 GiB. The platform quote is the maximum debit." : "申请额度 1 GiB。实际扣减上限以平台报价为准。")
                .font(.caption)
                .foregroundColor(face.subtext)
            if let quote = model.pendingQuote {
                Text(model.language == "en"
                     ? "Max \(MicroCR.display(quote.maxDebit)), price \(quote.priceVersion), until \(quote.expiresAt). \(quote.refundRule)"
                     : "上限 \(MicroCR.display(quote.maxDebit))，价格版本 \(quote.priceVersion)，\(quote.expiresAt) 前有效。\(quote.refundRule)")
                    .foregroundColor(face.text)
                    .fixedSize(horizontal: false, vertical: true)
                primaryButton(model.text("确认兑换")) { Task { await model.confirmRedeem() } }
            }
        }
    }

    private var resources: some View {
        faceCard(model.text("我的资源"), icon: "clock") {
            if model.leases.isEmpty {
                Text(model.language == "en" ? "No short-term grant on this device." : "这台设备还没有短期授权。")
                    .foregroundColor(face.subtext)
            }
            ForEach(model.leases) { lease in
                insetRow {
                    Text("\(lease.region) \(lease.protocolName) · \(lease.state)")
                        .foregroundColor(face.text)
                    Text(model.language == "en"
                         ? "Remaining quota \(lease.quotaBytes) bytes, until \(lease.expiresAt)"
                         : "配额 \(lease.quotaBytes) 字节，有效期 \(lease.expiresAt)")
                        .font(.caption)
                        .foregroundColor(face.subtext)
                    Text(lease.hostSupports
                         ? (lease.endpointAccepted ? (model.language == "en" ? "Host can connect this protocol" : "宿主可以连接此协议")
                            : (model.language == "en" ? "Address blocked" : "地址已阻断"))
                         : (model.language == "en" ? "Protocol unavailable" : "协议不可用"))
                        .font(.caption)
                        .foregroundColor(face.subtext)
                    HStack(spacing: 10) {
                        quietButton(model.text("续期")) { Task { await model.renewLease(lease.leaseID) } }
                        quietButton(model.text("关闭租约")) { Task { await model.closeLease(lease.leaseID) } }
                    }
                }
            }
            Text(model.estimateText()).font(.caption).foregroundColor(face.subtext).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var ledger: some View {
        faceCard(model.text("收益"), icon: "chart.bar") {
            Text(model.language == "en"
                 ? "Contribution is split 50/50. Personal share can be used. Platform reserve cannot."
                 : "贡献按 50% 个人到账、50% 平台储备展示。储备不能消费，也不能提现。")
                .font(.caption)
                .foregroundColor(face.subtext)
                .fixedSize(horizontal: false, vertical: true)
            if model.ledger.isEmpty {
                Text(model.language == "en" ? "No ledger rows from the platform." : "平台还没有返回流水。")
                    .foregroundColor(face.subtext)
            }
            ForEach(model.ledger) { row in
                insetRow {
                    Text("\(row.id) · \(row.kind) · \(MicroCR.display(row.amount))")
                        .foregroundColor(face.text)
                    if let personal = row.personal, let reserve = row.reserve {
                        Text(model.language == "en"
                             ? "Personal \(MicroCR.display(personal)), reserve \(MicroCR.display(reserve))"
                             : "个人 \(MicroCR.display(personal))，平台储备 \(MicroCR.display(reserve))")
                            .font(.caption)
                            .foregroundColor(face.subtext)
                    }
                    Text(row.conserved
                         ? (model.language == "en" ? "Split matches the gross amount" : "分账与总额守恒")
                         : (model.language == "en" ? "Split not verified" : "分账待验证"))
                        .font(.caption)
                        .foregroundColor(row.conserved ? face.accent : face.subtext)
                }
            }
        }
    }

    private var devices: some View {
        faceCard(model.text("贡献设备"), icon: "desktopcomputer") {
            Text(model.text("默认不共享本机网络")).foregroundColor(face.accent)
            if model.account?.routers.isEmpty != false {
                Text(model.language == "en" ? "No bound router in the latest account response." : "最近一次账户响应里没有已绑定的 Router。")
                    .foregroundColor(face.subtext)
            }
            ForEach(model.account?.routers ?? []) { router in
                Text("\(router.name) · \(router.status)").foregroundColor(face.text)
            }
            Text(model.language == "en"
                 ? "Remote router management stays closed. This plugin does not ask for the router admin password and cannot share this device."
                 : "远程管理未授权，入口关闭。插件不会索取 Router 管理密码，也不会把这台设备共享出去。")
                .font(.caption)
                .foregroundColor(face.subtext)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var security: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(model.leakNote())
                .font(.system(size: 13))
                .foregroundColor(face.subtext)
                .fixedSize(horizontal: false, vertical: true)
            if let device = model.deviceID {
                Text(model.language == "en" ? "Device \(device)" : "当前设备 \(device)")
                    .font(.system(size: 13))
                    .foregroundColor(face.text)
                    .textSelection(.enabled)
            }
            switchRow(
                model.language == "en" ? "Ask before a same-condition replacement" : "同条件更换前必须重新确认",
                isOn: Binding(get: { model.sameConditionNotice }, set: { model.setSameCondition($0) })
            )
            Picker(model.language == "en" ? "Language" : "语言", selection: Binding(
                get: { model.language },
                set: { model.setLanguage($0) }
            )) {
                Text("简体中文").tag("zh-Hans")
                Text("English").tag("en")
            }
            .pickerStyle(SegmentedPickerStyle())
            .modifier(ExchangeSegmentTint(color: face.accent))
            VStack(spacing: 0) {
                securityRow(model.text("提交举报")) {
                    reportNote = ""
                    securityStep = .report
                }
                securityRow(model.text("撤销此设备")) { securityStep = .revoke }
                securityRow(model.text("退出")) { securityStep = .signOut }
                securityRow(model.language == "en" ? "Delete account" : "注销账户") { securityStep = .deletion }
                #if os(iOS)
                securityRow(model.text("停用")) { securityStep = .disable }
                securityRow(model.text("卸载")) { securityStep = .uninstall }
                #endif
            }
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func securityRow(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Text(title)
                    .foregroundColor(face.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(face.subtext)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .bottom) { Rectangle().fill(face.line).frame(height: 1) }
    }

    @ViewBuilder private func securitySheet(_ step: SecurityStep) -> some View {
        switch step {
        case .report:
            dialog(model.text("提交举报"),
                   note: model.language == "en"
                   ? "Only the category and what happened are sent. Browsing history is not included."
                   : "只提交类别和发生了什么，不附带浏览记录。") {
                Text(model.language == "en" ? "Category" : "举报类别")
                    .font(.system(size: 13))
                    .foregroundColor(face.subtext)
                linedField(model.language == "en" ? "Category" : "举报类别", text: $model.reportCategory)
                Text(model.language == "en" ? "What happened" : "发生了什么")
                    .font(.system(size: 13))
                    .foregroundColor(face.subtext)
                linedField(model.language == "en" ? "What happened" : "发生了什么", text: $model.reportText)
                if !reportNote.isEmpty {
                    Text(reportNote).font(.system(size: 13)).foregroundColor(face.subtext)
                }
                confirmRow(cancel: { securityStep = nil }) {
                    let text = model.reportText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else {
                        reportNote = model.language == "en" ? "Describe what happened." : "请填写最少必要的说明。"
                        return
                    }
                    securityStep = nil
                    Task { await model.submitReport() }
                }
            }
        case .deletion:
            dialog(model.language == "en" ? "Delete account" : "注销账户", note: model.deletionNotice()) {
                HStack {
                    Spacer()
                    quietButton(model.language == "en" ? "OK" : "知道了") { securityStep = nil }
                }
            }
        default:
            dialog(securityTitle(step), note: securityNote(step)) {
                confirmRow(cancel: { securityStep = nil }) {
                    securityStep = nil
                    Task { await securityConfirm(step) }
                }
            }
        }
    }

    private func securityTitle(_ step: SecurityStep) -> String {
        switch step {
        case .revoke: return model.text("撤销此设备")
        case .signOut: return model.text("退出")
        #if os(iOS)
        case .disable: return model.text("停用")
        case .uninstall: return model.text("卸载")
        #endif
        case .report: return model.text("提交举报")
        case .deletion: return model.language == "en" ? "Delete account" : "注销账户"
        }
    }

    private func securityNote(_ step: SecurityStep) -> String {
        switch step {
        case .revoke:
            return model.language == "en"
                ? "This device is revoked and signed out. Other devices stay as they are."
                : "确认后撤销这台设备并退出本机会话。其他设备不受影响。"
        case .signOut:
            return model.language == "en"
                ? "This device signs out. The platform account and balance stay."
                : "只退出本机。平台账户和余额仍保留。"
        #if os(iOS)
        case .disable:
            return model.language == "en"
                ? "Exchange disconnects. The platform account and balance stay."
                : "停用会断开 Exchange 连接。平台账户和余额仍保留。"
        case .uninstall:
            return model.language == "en"
                ? "Only this device's plugin data is removed. The platform balance is not deleted."
                : "只删除本机插件数据。平台账户和余额不会删除。"
        #endif
        case .report, .deletion:
            return ""
        }
    }

    private func securityConfirm(_ step: SecurityStep) async {
        switch step {
        case .revoke: await model.revokeThisDevice()
        case .signOut: await model.signOut()
        #if os(iOS)
        case .disable: await model.disable()
        case .uninstall: await model.uninstall()
        #endif
        case .report, .deletion: break
        }
    }

    #if os(iOS)
    private var consentSheet: some View {
        dialog(model.language == "en" ? "Enable Exchange" : "启用 Exchange",
               note: model.language == "en"
               ? "Every permission stays off until you turn it on. Confirming enables the plugin and does not sign in."
               : "权限默认关闭，需要逐项打开。确认后才会启用，启用不是登录。") {
            consentList
            confirmRow(cancel: { showsConsent = false }, enabled: consent == ExchangeManifest.permissions) {
                model.install(accepted: consent)
                guard model.lifecycle == .installedDisabled else { return }
                model.enable()
                showsConsent = false
            }
        }
    }

    #endif

    private var endpointSheet: some View {
        dialog(model.language == "en" ? "Platform address" : "平台地址",
               note: model.language == "en"
               ? "Nothing is saved until you confirm. Saving does not sign in or connect."
               : "点确认后才会保存。保存不是登录，也不会联网。") {
            linedField(model.language == "en" ? "Platform HTTPS origin" : "平台 HTTPS 地址", text: $draftOrigin)
            linedField(model.language == "en" ? "Identity HTTPS origin" : "身份 HTTPS 地址", text: $draftIssuer)
            linedField(model.language == "en" ? "OAuth client id" : "OAuth 客户端标识", text: $draftClient)
            if !endpointNote.isEmpty {
                Text(endpointNote)
                    .font(.caption)
                    .foregroundColor(face.subtext)
                    .fixedSize(horizontal: false, vertical: true)
            }
            confirmRow(cancel: { showsEndpoint = false }) {
                if model.saveEndpoint(origin: draftOrigin, issuer: draftIssuer, client: draftClient) {
                    showsEndpoint = false
                } else {
                    endpointNote = model.status
                }
            }
        }
    }

    private var callbackSheet: some View {
        dialog(model.language == "en" ? "Finish sign-in" : "完成登录",
               note: model.language == "en"
               ? "Paste the identity redirect. It is sent only after you confirm."
               : "粘贴身份页回调。点确认后才会提交。") {
            linedField(model.language == "en" ? "Paste the identity redirect" : "粘贴身份页回调", text: $callback, secure: true)
            confirmRow(cancel: {
                callback = ""
                showsCallback = false
            }) {
                let value = callback
                callback = ""
                showsCallback = false
                Task { await model.completeLogin(value) }
            }
        }
    }

    private func confirmRow(cancel: @escaping () -> Void, enabled: Bool = true, confirm: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Spacer(minLength: 0)
            quietButton(model.language == "en" ? "Cancel" : "取消", action: cancel)
            primaryButton(model.language == "en" ? "Confirm" : "确认", enabled: enabled, action: confirm)
        }
    }

    private func dialog<Content: View>(_ title: String, note: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.title3.weight(.semibold))
                .foregroundColor(face.text)
            Text(note)
                .font(.callout)
                .foregroundColor(face.subtext)
                .fixedSize(horizontal: false, vertical: true)
            content()
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        #if os(macOS)
        .frame(width: 480)
        #endif
        .background {
            #if os(macOS)
            ExchangeBackdrop(face: face)
            #else
            Color(red: 0.07, green: 0.06, blue: 0.04)
            #endif
        }
    }

    private func switchRow(_ title: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 16) {
            Text(title)
                .foregroundColor(face.text)
                .multilineTextAlignment(.leading)
            Spacer(minLength: 12)
            Toggle(title, isOn: isOn)
                .labelsHidden()
                .toggleStyle(SwitchToggleStyle())
                .fixedSize()
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func balance(_ title: String, _ value: String?) -> some View {
        HStack {
            Text(title).foregroundColor(face.subtext)
            Spacer(minLength: 12)
            Text(value ?? "—").foregroundColor(face.text)
        }
        .font(.callout)
    }

    private func faceCard<Content: View>(_ title: String, icon _: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(face.subtext)
            content()
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func insetRow<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            content()
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(face.accent.opacity(0.08)))
    }

    private func linedField(_ title: String, text: Binding<String>, secure: Bool = false) -> some View {
        Group {
            if secure {
                SecureField(title, text: text)
            } else {
                TextField(title, text: text)
            }
        }
        .textFieldStyle(PlainTextFieldStyle())
        .disableAutocorrection(true)
        .foregroundColor(face.text)
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(face.line.opacity(0.45)))
    }

    private func primaryButton(_ title: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.body.weight(.semibold))
                .foregroundColor(face.onAccent)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(face.accent))
        }
        .buttonStyle(PlainButtonStyle())
        .fixedSize()
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
    }

    private func quietButton(_ title: String, wide: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .foregroundColor(face.accent)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .frame(maxWidth: wide ? .infinity : nil)
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(face.accent.opacity(0.7), lineWidth: 1))
        }
        .buttonStyle(PlainButtonStyle())
        .frame(maxWidth: wide ? .infinity : nil)
        .fixedSize(horizontal: !wide, vertical: true)
    }

    #if os(iOS)
    private func permissionTitle(_ permission: String) -> String {
        switch permission {
        case "exchange.network": return model.language == "en" ? "Talk to the Exchange platform" : "访问 Exchange 平台"
        case "exchange.secure_storage": return model.language == "en" ? "Store this plugin's secrets in the system keystore" : "把本插件密钥放进系统钥匙串"
        case "nodes.register": return model.language == "en" ? "Register temporary Exchange nodes" : "登记临时 Exchange 节点"
        case "connections.request": return model.language == "en" ? "Ask the host to connect and disconnect" : "请求宿主建立或关闭连接"
        case "ui.register": return model.language == "en" ? "Show this plugin's own pages" : "显示插件自己的页面"
        default: return permission
        }
    }
    #endif

    private func openLogin() async {
        guard let url = await model.loginURL() else { return }
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #else
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
        #endif
    }
}

/// 分段控件在文字变化后会丢掉外层强调色，退回系统蓝。直接染在控件上。
private struct ExchangeSegmentTint: ViewModifier {
    var color: Color

    func body(content: Content) -> some View {
        #if os(macOS)
        content.tint(color)
        #else
        content.accentColor(color)
        #endif
    }
}

/// 与设置页控制室同一套颜色。窗口、选中页签和主按钮分开，对应参考图里的两种门厅。
private struct ExchangeFace {
    var bgTop: Color
    var bgBottom: Color
    var grid: Color
    var card: Color
    var cardBorder: Color
    var window: Color
    var pill: Color
    var hero: Color
    var text: Color
    var subtext: Color
    var accent: Color
    var onAccent: Color
    var line: Color

    init(scheme: ColorScheme) {
        #if os(iOS)
        bgTop = .clear
        bgBottom = .clear
        grid = .clear
        card = Color.white.opacity(0.08)
        cardBorder = Color(red: 1.0, green: 0.87, blue: 0.62).opacity(0.35)
        window = Color.black.opacity(0.35)
        text = .white
        subtext = Color(red: 1.0, green: 0.87, blue: 0.62).opacity(0.78)
        accent = Color(red: 1.0, green: 0.87, blue: 0.62)
        pill = accent.opacity(0.22)
        hero = accent
        onAccent = Color(red: 0.10, green: 0.07, blue: 0.03)
        line = Color.white.opacity(0.12)
        _ = scheme
        #else
        if scheme == .dark {
            bgTop = Color(red: 0.045, green: 0.075, blue: 0.085)
            bgBottom = Color(red: 0.065, green: 0.105, blue: 0.115)
            grid = Color.white.opacity(0.035)
            card = Color.white.opacity(0.055)
            cardBorder = Color.white.opacity(0.10)
            window = Color(red: 0.075, green: 0.125, blue: 0.145)
            text = Color(red: 0.92, green: 0.95, blue: 0.95)
            subtext = Color(red: 0.60, green: 0.67, blue: 0.69)
            accent = Color(red: 0.45, green: 0.78, blue: 0.85)
            pill = Color(red: 0.14, green: 0.34, blue: 0.40)
            hero = Color(red: 0.32, green: 0.68, blue: 0.74)
            onAccent = Color(red: 0.03, green: 0.12, blue: 0.14)
            line = Color.white.opacity(0.10)
        } else {
            bgTop = Color(red: 0.942, green: 0.956, blue: 0.960)
            bgBottom = Color(red: 0.895, green: 0.918, blue: 0.926)
            grid = Color.black.opacity(0.035)
            card = .white
            cardBorder = Color.black.opacity(0.08)
            window = .white
            text = Color(red: 0.11, green: 0.15, blue: 0.17)
            subtext = Color(red: 0.43, green: 0.48, blue: 0.50)
            accent = Color(red: 0.10, green: 0.44, blue: 0.55)
            pill = accent.opacity(0.16)
            hero = accent
            onAccent = .white
            line = Color.black.opacity(0.09)
        }
        #endif
    }
}

private struct ExchangeBackdrop: View {
    var face: ExchangeFace

    var body: some View {
        #if os(macOS)
        ZStack {
            LinearGradient(colors: [face.bgTop, face.bgBottom], startPoint: .top, endPoint: .bottom)
            Canvas { context, size in
                var path = Path()
                var x: CGFloat = 0
                while x <= size.width {
                    path.move(to: CGPoint(x: x, y: 0))
                    path.addLine(to: CGPoint(x: x, y: size.height))
                    x += 28
                }
                var y: CGFloat = 0
                while y <= size.height {
                    path.move(to: CGPoint(x: 0, y: y))
                    path.addLine(to: CGPoint(x: size.width, y: y))
                    y += 28
                }
                context.stroke(path, with: .color(face.grid), lineWidth: 0.5)
            }
        }
        .ignoresSafeArea()
        #else
        Color.clear
        #endif
    }
}

private enum SecurityStep: String, Identifiable {
    case report, revoke, signOut, deletion
    #if os(iOS)
    case disable, uninstall
    #endif
    var id: String { rawValue }
}

private enum ExchangePluginPage: String, CaseIterable, Identifiable {
    case overview, pool, resources, ledger, devices, security
    var id: String { rawValue }
    var title: String {
        switch self {
        case .overview: return "概览"
        case .pool: return "资源池"
        case .resources: return "我的资源"
        case .ledger: return "交换权益"
        case .devices: return "贡献设备"
        case .security: return "安全"
        }
    }

    static var available: [ExchangePluginPage] { allCases }
}
