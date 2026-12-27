import Foundation

extension AppState: ExchangeHost {
    func supportedProtocols() -> Set<String> {
        Set(ProxyProtocolType.allCases.map(\.rawValue))
    }

    func leakProtectionNote() -> String {
        switch settings.connectionCaptureMode {
        case .systemProxy:
            return "当前是系统代理。应用可以绕过代理，不能承诺防泄漏。IPv6、DNS 和 WebRTC 都没有额外保证。"
        case .systemVPN, .globalTun:
            return "当前由宿主隧道接管。Exchange 不开第二条 VPN。切换完成前不会主动改回直连。仍不能保证目标网站不限制账号。"
        case .applications:
            return "当前只接管指定应用。其他应用保持原策略。不能承诺整机防泄漏。"
        }
    }

    func connectExchange(_ node: ProxyNode) async throws {
        guard node.isExchangeLease, let token = plugins.activeToken(ExchangeManifest.id),
              ExchangeController.shared.node(id: node.id) != nil else { throw ExchangeCallError.pluginInactive }
        try await connection.connect(
            node: node, settings: settings, allNodes: [],
            countryCode: node.countryCode, countryName: node.countryName,
            reason: "连接 Exchange 短期授权"
        )
        guard token == plugins.activeToken(ExchangeManifest.id) else {
            if connection.state.currentNodeID == node.id {
                await disconnect(manual: false, reason: "Exchange 授权已结束")
            }
            throw ExchangeCallError.pluginInactive
        }
    }

    func disconnectExchange(reason: String) async {
        guard ExchangeController.shared.owns(connection.state.currentNodeID) else { return }
        await disconnect(manual: false, reason: reason)
    }

    func sessionTraffic() -> (upload: Int64, download: Int64)? {
        guard ExchangeController.shared.owns(connection.state.currentNodeID) else { return nil }
        return (connection.state.sessionUploadBytes, connection.state.sessionDownloadBytes)
    }
}
