import AppKit
import SwiftUI

struct WebRTCHealthView: View {
    @EnvironmentObject private var connection: ConnectionManager
    @StateObject private var probe = WebRTCHealthProbe()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("WebRTC 泄露检测", systemImage: "shield.lefthalf.filled")
                    .font(.headline)
                Spacer()
                if probe.waiting {
                    ProgressView().controlSize(.small)
                    Button("取消") { probe.stop() }
                } else {
                    Button("在默认浏览器检测") { openTest() }
                        .disabled(connection.isBusy)
                }
            }
            Text("浏览器会访问 ipify 和 Cloudflare STUN，比对公网 IPv4、IPv6 并检查本地地址暴露。检测服务可能看到真实 IP，结果仅在浏览器显示。")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let message = probe.message {
                Text(message).font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color(nsColor: .separatorColor).opacity(0.5)))
        .onDisappear { probe.stop() }
    }

    private func openTest() {
        let browser = NSWorkspace.shared.urlForApplication(toOpen: URL(string: "http://127.0.0.1/")!)
        let reference = browser.map(referenceIPs) ?? []
        probe.start(reference: reference) { url in
            NSWorkspace.shared.open(url)
        }
    }

    /// Only compare against a recent observation of the selected browser's
    /// running route. Never substitute the main exit for an independent node.
    private func referenceIPs(for browser: URL) -> [String] {
        guard let mode = connection.effectiveCaptureMode, let settings = connection.applicationHealthSettings,
              settings.routingMode != .direct else { return [] }
        var samples = connection.locationEgress
        if mode == .applications {
            let path = browser.resolvingSymlinksInPath().path
            guard let app = settings.proxyApplications.first(where: {
                URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path == path
            }) else { return [] }
            if let independent = connection.applicationRoutes.statuses[app.path] {
                guard independent.isRunning, independent.phase == .waiting else { return [] }
                samples = independent.egress
            } else if settings.applicationPolicy(app.path).selection != .main {
                return []
            }
        }
        let now = Date()
        return samples.filter { (0..<900).contains(now.timeIntervalSince($0.observedAt)) }.map(\.ip)
    }
}
