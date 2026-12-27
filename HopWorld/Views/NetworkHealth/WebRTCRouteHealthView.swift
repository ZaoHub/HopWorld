import SwiftUI

struct WebRTCRouteHealthView: View {
    @EnvironmentObject private var connection: ConnectionManager
    @State private var check: WebRTCRouteCheck?
    @State private var refresh = UUID()
    private var active: Bool { connection.effectiveCaptureMode?.usesTun == true }
    private var token: String { "\(connection.locationSessionMarker)-\(active)-\(refresh)" }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("网络路径", systemImage: "point.3.connected.trianglepath.dotted").font(.headline)
                Spacer()
                Button("重新检查") { refresh = UUID() }.disabled(!active || check == nil)
            }
            if active, let routes = connection.locationProcessRoutes {
                LabeledContent("IPv4 路由", value: check?.ipv4.title ?? "检查中…")
                LabeledContent("IPv6 路由", value: check?.ipv6.title ?? "检查中…")
                LabeledContent("默认 DNS 服务器", value: check?.dns.title ?? "检查中…")
                LabeledContent("DNS 规则", value: routes.isolatesDNS ? "按应用解析" : routes.capturesDNS ? "经主节点解析" : "系统解析")
                Text("仅检查本机路由表和默认 DNS 服务器路径。分流、节点引导解析、浏览器加密 DNS 和实际出口需另行核实。")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("当前没有生效的跃界 TUN，无法核对双栈和 DNS 路由。").foregroundStyle(.secondary)
            }
            Divider()
            let sample = connection.transitionTraffic
            LabeledContent("最近一次连接或切换期间") {
                if !sample.direct.isEmpty {
                    Text("发现疑似直连 · " + sample.direct.map { URL(fileURLWithPath: $0).lastPathComponent }
                        .sorted().joined(separator: "、")).foregroundStyle(.orange)
                } else {
                    Text(sample.inspected.isEmpty ? "没有可验证的样本" : "采样未见直连（\(sample.inspected.count) 个应用）")
                }
            }
            Text("仅采样启用保护的名单应用，全局模式另含常用浏览器。只检查能读取对端的 TCP 和 UDP，可能遗漏短连接和无固定对端的 UDP。TUN 断开时，隧道规则暂停。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color(nsColor: .separatorColor).opacity(0.5)))
        .task(id: token) {
            check = nil
            guard active else { return }
            let result = await WebRTCRouteCheck.inspect()
            if !Task.isCancelled { check = result }
        }
    }
}
