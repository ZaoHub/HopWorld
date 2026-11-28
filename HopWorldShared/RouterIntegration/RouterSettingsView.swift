import SwiftUI

@MainActor
struct RouterSettingsView: View {
    @ObservedObject private var router = RouterIntegration.shared
    @State private var address = ""
    @State private var deviceName = ProcessInfo.processInfo.hostName
    @State private var pairingCode = ""
    @State private var selectedCountry = ""
    @State private var selectedPool = ""
    @State private var removal: Removal?

    private enum Removal: String, Identifiable {
        case revoke, forget
        var id: String { rawValue }
    }

    var body: some View {
        Form {
            Section(header: Text("设备配对")) {
                if let origin = router.serverOrigin {
                    row("Router", origin.absoluteString)
                } else {
                    field("Router HTTPS 地址") { addressField }
                    field("设备名称") { TextField("设备名称", text: $deviceName) }
                    field("一次性配对码") { SecureField("一次性配对码", text: $pairingCode) }
                    Button("检测 HTTPS 与设备 API") { Task { await router.probe(address: address) } }
                        .disabled(router.isBusy || address.isEmpty)
                    Button("配对设备") {
                        let code = pairingCode
                        pairingCode = ""
                        Task { await router.enroll(address: address, name: deviceName, code: code) }
                    }
                    .disabled(router.isBusy || router.canForget || address.isEmpty ||
                              pairingCode.isEmpty || deviceName.isEmpty)
                }
                if let confirmed = router.tlsVerifiedOrigin,
                   confirmed == router.serverOrigin || confirmed == (try? RouterAPIClient.origin(from: address)) {
                    row("证书", "上次连接已通过系统信任校验")
                }
                row("状态", router.statusText)
                if router.isBusy {
                    Text("正在与 Router 通信…").foregroundColor(.secondary)
                }
                if let error = router.errorText {
                    Text(error).foregroundColor(.red)
                }
                if !router.isEnrolled {
                    Text("自签名证书需要先由系统显式信任指定证书或 CA。仅信任由 Router 管理员提供并核对过的证书。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let deviceID = router.deviceID {
                Section(header: Text("网络身份")) {
                    row("设备 ID", deviceID)
                    if let expiresAt = router.credentialExpiresAt { row("授权到期", date(expiresAt)) }
                    if let policy = router.policy {
                        row("远端策略", "修订 \(policy.revision) · \(date(policy.expiresAt)) 到期")
                        row("策略模式", policy.routeMode == .routerGateway ? "Router 网关" : "客户端直连")
                        row("地址类型", policy.assignment.kind == .logicalIdentity ? "逻辑身份" : "L3 隧道尚未建立")
                    }
                    Button("刷新设备与策略") { Task { await router.refresh() } }
                        .disabled(router.isBusy)
                }
                egressSection
                Section(header: Text("保护范围")) {
                    Text("Router 数据隧道尚未启用。Router 的 DNS、IPv4、IPv6 与断线保护当前未生效。")
                    #if os(iOS)
                    Text("任意第三方应用的 per-app VPN 需要相应的设备管理授权。")
                        .foregroundColor(.secondary)
                    #endif
                }
            }

            if router.canForget {
                Section(header: Text("配对管理")) {
                    if router.isEnrolled {
                        Button("注销 Router 设备") { removal = .revoke }
                            .disabled(router.isBusy)
                    }
                    Button("移除本机配对") { removal = .forget }
                        .disabled(router.isBusy)
                }
            }
        }
        .alert(item: $removal) { action in
            let remote = action == .revoke
            return Alert(
                title: Text(remote ? "注销 Router 设备？" : "移除本机配对？"),
                message: Text(remote ? "Router 将撤销此设备的授权，本机也会清除配对。" :
                                "本机将清除配对凭据，服务端的设备授权需要在 Router 上撤销。"),
                primaryButton: .cancel(Text("取消")),
                secondaryButton: .destructive(Text(remote ? "注销" : "移除")) {
                    Task {
                        if remote { await router.revoke() }
                        else { await router.forget() }
                    }
                }
            )
        }
    }

    private var addressField: some View {
        let field = TextField("Router HTTPS 地址", text: $address)
        #if os(iOS)
        return field.keyboardType(.URL).autocapitalization(.none).disableAutocorrection(true)
        #else
        return field
        #endif
    }

    private var egressSection: some View {
        Section(header: Text("出口地区")) {
            if let selection = router.policy?.selection {
                row("策略地区", selection.countryCode ?? "待分配")
                if let pool = selection.egressPoolID {
                    row("策略出口池", router.pools.first(where: { $0.id == pool })?.name ?? pool)
                }
            }
            if router.regions.isEmpty {
                Text("Router 尚未提供可选地区。").foregroundColor(.secondary)
            } else {
                Picker("选择地区", selection: countryBinding) {
                    Text("请选择").tag("")
                    ForEach(router.regions, id: \.countryCode) { region in
                        Text(region.name.map { "\($0)（\(region.countryCode)）" } ?? region.countryCode)
                            .tag(region.countryCode)
                    }
                }
                let pools = router.pools.filter { $0.countryCode == selectedCountry }
                if !pools.isEmpty {
                    Picker("出口池", selection: $selectedPool) {
                        Text("由 Router 选择").tag("")
                        ForEach(pools, id: \.id) { Text($0.name).tag($0.id) }
                    }
                }
                Button("提交地区选择") {
                    Task { await router.select(country: selectedCountry, pool: selectedPool.isEmpty ? nil : selectedPool) }
                }
                .disabled(router.isBusy || selectedCountry.isEmpty)
            }
            Button("请求 Router 探测出口") { Task { await router.verifyEgress() } }
                .disabled(router.isBusy)
            row("服务端探测地区", router.diagnostic?.verifiedExitCountry ?? "待验证")
            if let ipv4 = router.diagnostic?.verifiedExitIPv4 { row("服务端探测 IPv4", ipv4) }
            if let ipv6 = router.diagnostic?.verifiedExitIPv6 { row("服务端探测 IPv6", ipv6) }
            if let verifiedAt = router.diagnostic?.verifiedAt { row("服务端探测时间", date(verifiedAt)) }
            if let expected = router.policy?.selection.countryCode, let verified = router.diagnostic?.verifiedExitCountry,
               expected != verified {
                Text("Router 实测地区与策略地区不一致。").foregroundColor(.red)
            }
            row("客户端实测出口", "待验证")
        }
    }

    private var countryBinding: Binding<String> {
        Binding(get: { selectedCountry }, set: { country in
            selectedCountry = country
            selectedPool = ""
        })
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title)
            Spacer(minLength: 8)
            Text(value).foregroundColor(.secondary).multilineTextAlignment(.trailing)
        }
        .accessibilityElement(children: .combine)
    }

    private func field<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        #if os(macOS)
        LabeledContent(title) {
            content()
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 290)
        }
        #else
        VStack(alignment: .leading, spacing: 5) {
            let label = Text(title).font(.footnote).foregroundColor(.secondary)
            if #available(iOS 14.0, *) {
                label.accessibilityHidden(true)
            } else {
                label.accessibility(hidden: true)
            }
            content()
        }
        #endif
    }

    private func date(_ value: Date) -> String {
        DateFormatter.localizedString(from: value, dateStyle: .short, timeStyle: .short)
    }
}
