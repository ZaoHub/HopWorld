import Combine
import Foundation
import Network

/// The installed browser must gather its own ICE candidates. A WKWebView or a
/// SOCKS probe would test a different process, configuration and possibly node.
/// Serve one document on loopback. No endpoint ever accepts results or commands.
@MainActor
final class WebRTCHealthProbe: ObservableObject {
    @Published private(set) var waiting = false
    @Published private(set) var message: String?
    private var listener: NWListener?
    private var clients: [ObjectIdentifier: NWConnection] = [:]
    private var deadline: Task<Void, Never>?

    func start(reference: [String], open: @escaping @MainActor (URL) -> Bool) {
        stop()
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        guard let server = try? NWListener(using: parameters) else {
            message = "无法启动本机检测页。"
            return
        }
        waiting = true
        listener = server
        let token = UUID().uuidString
        server.stateUpdateHandler = { [weak self, weak server] state in
            MainActor.assumeIsolated {
                guard let self, let server, self.listener === server else { return }
                switch state {
                case .ready:
                    guard let port = server.port,
                          let url = URL(string: "http://127.0.0.1:\(port.rawValue)/\(token)"),
                          open(url) else {
                        self.stop("无法打开默认浏览器。")
                        return
                    }
                case .failed: self.stop("无法启动本机检测页。")
                default: break
                }
            }
        }
        server.newConnectionHandler = { [weak self, weak server] client in
            MainActor.assumeIsolated {
                guard let self, let server, self.listener === server, self.clients.count < 8,
                      let port = server.port else { client.cancel(); return }
                self.clients[ObjectIdentifier(client)] = client
                client.start(queue: .main)
                self.read(client, token: token, port: port.rawValue, reference: reference)
            }
        }
        server.start(queue: .main)
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(20)) } catch { return }
            self?.stop("浏览器未能加载检测页，请检查本机回环访问权限后重试。")
        }
    }

    func stop(_ result: String? = nil) {
        deadline?.cancel()
        deadline = nil
        listener?.cancel()
        listener = nil
        clients.values.forEach { $0.cancel() }
        clients.removeAll()
        waiting = false
        message = result
    }

    private func read(_ client: NWConnection, token: String, port: UInt16, reference: [String], previous: Data = Data()) {
        client.receive(minimumIncompleteLength: 1, maximumLength: 8192 - previous.count) {
            [weak self, weak client] chunk, _, done, error in
            MainActor.assumeIsolated {
                guard let self, let client, let server = self.listener,
                      self.clients[ObjectIdentifier(client)] != nil else { return }
                let bytes = previous + (chunk ?? Data())
                if bytes.range(of: Data("\r\n\r\n".utf8)) == nil, bytes.count < 8192, !done, error == nil {
                    self.read(client, token: token, port: port, reference: reference, previous: bytes)
                    return
                }
                guard WebRTCHealthPage.accepts(bytes, token: token, port: port) else {
                    self.clients.removeValue(forKey: ObjectIdentifier(client))?.cancel()
                    return
                }
                // Claim the request before sending. A preconnected socket cannot replay the URL.
                self.listener = nil
                server.cancel()
                let response = WebRTCHealthPage.response(reference: reference)
                client.send(content: response, completion: .contentProcessed { [weak self, weak client] error in
                    MainActor.assumeIsolated {
                        guard let self, let client, self.clients[ObjectIdentifier(client)] != nil else { return }
                        self.stop(error == nil ? "请在浏览器中查看本次结果。" : "浏览器连接已关闭，请重试。")
                    }
                })
            }
        }
    }
}

enum WebRTCHealthPage {
    static func accepts(_ data: Data, token: String, port: UInt16) -> Bool {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)), end.upperBound == data.endIndex,
              let header = String(data: data[..<end.lowerBound], encoding: .utf8) else { return false }
        let lines = header.components(separatedBy: "\r\n")
        let hosts = lines.dropFirst().map { $0.lowercased() }.filter { $0.hasPrefix("host:") }
        return lines.first == "GET /\(token) HTTP/1.1" && hosts == ["host: 127.0.0.1:\(port)"]
    }

    static func response(reference: [String]) -> Data {
        // Accept only literal addresses. Do not expose node names, paths or subscription data.
        let ips = reference.filter { $0.utf8.count <= 45 && !$0.contains("\0") && LocationRouteEvidence.family(of: $0) != nil }
        let nonce = Data(UUID().uuidString.utf8).base64EncodedString()
        let page = #"""
        <!doctype html>
        <html lang="zh-Hans">
        <meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
        <title>跃界 · WebRTC 检测</title>
        <style nonce="\#(nonce)">
        :root {color-scheme:light dark;font:16px/1.6 -apple-system,BlinkMacSystemFont,sans-serif}
        body {margin:8vh auto;padding:0 24px;max-width:42rem}
        h1 {font-size:1.5rem} h2 {font-size:1.2rem;margin:1.6em 0 .2em}
        p {opacity:.8;margin:.4em 0} dl {display:grid;grid-template-columns:auto 1fr;gap:14px 24px;
        border-block:1px solid #8886;padding-block:20px;margin-block:24px}
        dd {margin:0;overflow-wrap:anywhere;font-family:ui-monospace,monospace}
        small {opacity:.75} [data-state=risk]{color:light-dark(#ac4300,#ffb470)}
        [data-state=match]{color:light-dark(#176646,#6bd7a0)}
        </style>
        <main>
        <h1>跃界 · WebRTC 检测</h1>
        <h2 id="result" role="status">正在比对浏览器与节点出口…</h2>
        <p id="detail">检测最多约需 10 秒，请保持当前连接。</p>
        <dl>
          <dt>节点出口参考</dt><dd id="reference">—</dd>
          <dt>HTTPS IPv4</dt><dd id="http4">—</dd>
          <dt>WebRTC 公网 IPv4</dt><dd id="ice4">—</dd>
          <dt>HTTPS IPv6</dt><dd id="http6">—</dd>
          <dt>WebRTC 公网 IPv6</dt><dd id="ice6">—</dd>
          <dt>本地地址</dt><dd id="local">—</dd>
        </dl>
        <small>只检测当前浏览器本次公开的地址。节点参考取自打开页面时的近期观测。切换节点后，请从跃界重新检测。
        本页通过 ipify 查询 HTTPS 出口，使用 Cloudflare STUN 收集 WebRTC 地址。比对结果仅在此页显示。</small>
        <noscript>无法验证，请启用 JavaScript 后从跃界重新检测。</noscript>
        </main>
        <script nonce="\#(nonce)">
        "use strict";
        const reference = \#(String(decoding: (try? JSONEncoder().encode(ips)) ?? Data("[]".utf8), as: UTF8.self));
        \#(assessment)
        \#(measurement)
        </script>
        </html>
        """#
        let headers = [
            "HTTP/1.1 200 OK", "Content-Type: text/html; charset=utf-8", "Content-Length: \(page.utf8.count)",
            "Connection: close", "Cache-Control: no-store", "Referrer-Policy: no-referrer",
            "X-Content-Type-Options: nosniff", "Permissions-Policy: microphone=(), camera=(), geolocation=()",
            "Content-Security-Policy: default-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'; script-src 'nonce-\(nonce)'; style-src 'nonce-\(nonce)'; connect-src https://api.ipify.org https://api6.ipify.org"
        ]
        return Data((headers.joined(separator: "\r\n") + "\r\n\r\n" + page).utf8)
    }

    // Pure functions shared by the browser and the offline JavaScriptCore fixtures.
    static let assessment = #"""
    function address(raw) {
      if (typeof raw !== 'string') return null;
      const text = raw.trim().toLowerCase();
      if (/^\d{1,3}(\.\d{1,3}){3}$/.test(text)) {
        const octets = text.split('.').map(Number);
        const [a,b] = octets;
        if (octets.some(n => n > 255) || a === 0 || a === 127 || a >= 224) return null;
        const local = a === 10 || (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168)
          || (a === 169 && b === 254) || (a === 100 && b >= 64 && b <= 127);
        return {text, key: octets.join('.'), family:4, local};
      }
      if (text.startsWith('::ffff:') && text.includes('.')) return address(text.slice(7));
      if (!text.includes(':') || !/^[a-f\d:]+$/.test(text)) return null;
      const parts = text.split('::');
      const groups = s => s ? s.split(':') : [];
      const left = groups(parts[0]), right = groups(parts[1]);
      const gap = 8 - left.length - right.length;
      if (parts.length > 2 || (parts.length === 2 ? gap <= 0 : gap !== 0)) return null;
      const words = left.concat(Array(gap).fill('0'), right);
      if (!words.every(w => /^[a-f\d]{1,4}$/.test(w))) return null;
      const n = words.map(w => parseInt(w, 16));
      if (n.slice(0,5).every(v => v === 0) && n[5] === 65535)
        return address([n[6] >> 8,n[6] & 255,n[7] >> 8,n[7] & 255].join('.'));
      const local = (n[0] & 0xfe00) === 0xfc00 || (n[0] & 0xffc0) === 0xfe80;
      if (!local && (n[0] & 0xe000) !== 0x2000) return null;
      return {text, key:n.join(':'), family:6, local};
    }
    function candidateAddresses(line) {
      const fields = line.trim().split(/\s+/);
      if (!/^(a=)?candidate:/.test(fields[0]) || fields[6] !== 'typ') return [];
      const related = fields.indexOf('raddr');
      return related < 0 ? [fields[4]] : [fields[4],fields[related+1]];
    }
    function assess(reference, web, candidates, complete) {
      const ips = values => values.map(address).filter(Boolean);
      const expected = ips(reference), http = ips(web);
      const ice = [...new Map(ips(candidates).map(ip => [ip.key, ip])).values()];
      const local = ice.filter(ip => ip.local), external = ice.filter(ip => !ip.local);
      const different = (ip, values) => values.some(other => ip.family === other.family)
        && !values.some(other => ip.key === other.key);
      const mismatch = external.some(ip => different(ip,http) || different(ip,expected))
        || http.some(ip => different(ip,expected));
      const verified = complete && external.length && external.every(ip =>
        http.some(v => ip.key === v.key) && expected.some(v => ip.key === v.key));
      if (local.length) return {ice, state:'risk', title:'发现风险 · 网页获得本地地址',
        detail:'本地地址可揭示网络信息，单凭它无法确定真实公网 IP 是否泄露。' + (mismatch ? ' 本次还发现同一地址族的出口不一致。' : '')};
      if (mismatch) return {ice, state:'risk', title:'发现风险 · 同一地址族的出口不一致',
        detail:'可能存在直连，也可能是节点使用多个出口。请对照下方地址复核。'};
      if (verified) return {ice, state:'match', title:'未发现泄露 · 仅限已比对的地址',
        detail:'本次 WebRTC 公网地址与同类型的 HTTPS 和节点出口一致。未测得的地址族仍无法验证。'};
      return {ice, state:'unknown', title:'无法验证', detail:!external.length ?
        '未取得 WebRTC 公网地址。浏览器限制、UDP 拦截或 STUN 无响应都可能导致此结果。' :
        '缺少同类型的 HTTPS 或节点出口，或 WebRTC 收集未完成。请确认浏览器已由跃界接管后重试。'};
    }
    """#

    static let measurement = #"""
    const show = (id, text) => document.getElementById(id).textContent = text;
    async function lookup(family) {
      const control = new AbortController();
      const timer = setTimeout(() => control.abort(), 8000);
      try {
        const url = family === 4 ? 'https://api.ipify.org?format=json' : 'https://api6.ipify.org?format=json';
        const response = await fetch(url, {cache:'no-store', credentials:'omit', redirect:'error', signal:control.signal});
        const value = response.ok && address((await response.json()).ip);
        if (value && !value.local && value.family === family) return value.text;
      } catch {} finally { clearTimeout(timer); }
    }
    function gather() {
      return new Promise(resolve => {
        let peer, ended = false;
        const candidates = [];
        function finish(complete) {
          if (ended) return;
          ended = true;
          clearTimeout(timer);
          if (peer) {
            for (const line of (peer.localDescription?.sdp || '').split(/\r?\n/))
              candidates.push(...candidateAddresses(line));
            peer.close();
          }
          resolve({candidates,complete});
        }
        const timer = setTimeout(() => finish(false), 9500);
        try {
          peer = new RTCPeerConnection({iceServers:[{urls:'stun:stun.cloudflare.com:3478'}]});
          peer.onicecandidate = ({candidate}) => {
            if (!candidate) return finish(true);
            candidates.push(candidate.address, candidate.relatedAddress, ...candidateAddresses(candidate.candidate || ''));
          };
          peer.onicegatheringstatechange = () => { if (peer.iceGatheringState === 'complete') finish(true); };
          peer.createDataChannel('check');
          peer.createOffer().then(offer => peer.setLocalDescription(offer)).catch(() => finish(false));
        } catch { finish(false); }
      });
    }
    show('reference', reference.join(' · ') || '无近期观测');
    Promise.all([lookup(4),lookup(6),gather()]).then(([v4,v6,{candidates,complete}]) => {
      const {ice,state,title,detail} = assess(reference,[v4,v6],candidates,complete);
      show('http4',v4 || '未测得');
      show('http6',v6 || '未测得');
      const list = ips => ips.map(ip => ip.text).join(' · ');
      for (const family of [4,6]) show('ice'+family,list(ice.filter(ip => !ip.local && ip.family === family)) || '未测得');
      show('local', list(ice.filter(ip => ip.local)) ||
        (candidates.some(v => typeof v === 'string' && /\.local\.?$/i.test(v)) ? '仅见 mDNS 名称' : '未测得'));
      document.getElementById('result').dataset.state = state;
      show('result',title);
      show('detail',detail);
    }).catch(() => { show('result','无法验证'); show('detail','浏览器未能完成检测，请从跃界重新打开。'); });
    """#
}
