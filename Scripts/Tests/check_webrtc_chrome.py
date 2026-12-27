#!/usr/bin/env python3
"""Compare WebRTC UDP in fresh headless Chrome profiles. macOS, loopback only."""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from socketserver import BaseRequestHandler, UDPServer
import os
import re
import struct
import subprocess
import tempfile
import threading

CHROME = Path('/Applications/Google Chrome.app/Contents/MacOS/Google Chrome')
POLICY = 'webrtc-ip-handling-policy=disable_non_proxied_udp'
PAGE = b"""<!doctype html><body><output>pending</output>
<script>
(async () => {
    const pc = new RTCPeerConnection({iceServers: [{urls: 'stun:127.0.0.1:STUN_PORT'}]});
    pc.createDataChannel('local');
    let udp = 0;
    const done = new Promise(resolve => {
        pc.onicecandidate = event => {
            if (!event.candidate) resolve('complete');
            else if (event.candidate.protocol === 'udp') udp++;
        };
        setTimeout(() => resolve('timeout'), 4500);
    });
    await pc.setLocalDescription(await pc.createOffer());
    document.querySelector('output').textContent = (await done) + ' ' + udp;
    pc.close();
})().catch(error => {
    document.querySelector('output').textContent = error.name;
}).finally(() => fetch('/done'));
</script><img src="/hold"></body>"""


class STUN(BaseRequestHandler):
    def handle(self):
        packet, sock = self.request
        if len(packet) < 20 or packet[:2] != b'\x00\x01' or packet[4:8] != b'\x21\x12\xa4\x42':
            return
        self.server.requests += 1
        # RFC 8489 Binding Success, XOR-MAPPED-ADDRESS (documentation range).
        mapped = struct.pack('!HHHHI', 0x20, 8, 1, 45000 ^ 0x2112, 0xC0000201 ^ 0x2112A442)
        sock.sendto(b'\x01\x01\x00\x0c' + packet[4:20] + mapped, self.client_address)


class Page(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        data = b''
        if self.path == '/':
            data = PAGE.replace(b'STUN_PORT', str(self.server.stun_port).encode())
        elif self.path == '/hold':
            self.server.done.wait(6)  # Keep --dump-dom alive during ICE gathering.
        elif self.path == '/done':
            self.server.done.set()
        self.send_response(200)
        self.send_header('Content-Type', 'text/html')
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def check(name, switches):
    with UDPServer(('127.0.0.1', 0), STUN) as stun, ThreadingHTTPServer(('127.0.0.1', 0), Page) as http:
        stun.requests = 0
        http.stun_port = stun.server_address[1]
        http.done = threading.Event()
        for server in (stun, http):
            threading.Thread(target=server.serve_forever, daemon=True).start()
        # The browser keeps its native sandbox. Only the fixture uses a direct
        # HTTP path. Other requests go to this same server, which never forwards.
        try:
            with tempfile.TemporaryDirectory(prefix='HW-WebRTC-', dir='/private/tmp') as tmp:
                args = [
                    str(CHROME), '--disable-gpu', '--user-data-dir=' + tmp,
                    '--headless', '--no-first-run', '--no-default-browser-check',
                    '--disable-background-networking', '--disable-component-update', '--disable-sync',
                    '--use-mock-keychain', '--disable-breakpad', '--disable-crash-reporter',
                    f'--proxy-server=http://127.0.0.1:{http.server_port}',
                    '--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1',
                    '--disable-quic', '--allow-loopback-in-peer-connection', *switches,
                    '--dump-dom', f'http://127.0.0.1:{http.server_port}/',
                ]
                result = subprocess.run(args, timeout=25, capture_output=True, text=True,
                                        env=dict(os.environ, HOME=tmp, TMPDIR=tmp))
        finally:
            http.shutdown()
            stun.shutdown()
        match = re.search(r'<output>(complete|timeout) (\d+)</output>', result.stdout)
        if result.returncode or not match:
            raise RuntimeError(f'{name} incomplete: exit {result.returncode}\n{result.stdout[:250]}\n{result.stderr[-620:]}')
        count = int(match.group(2))
        print(f'{name}: {match.group(1)}, {count} UDP candidates, {stun.requests} STUN requests')
        return count, stun.requests, match.group(1)


if __name__ == '__main__':
    baseline = check('default', [])
    old = check('legacy', ['--force-' + POLICY])
    current = check('current', ['--' + POLICY])
    if baseline[1] == 0:
        raise SystemExit('INCONCLUSIVE: no baseline STUN traffic')
    if current != (0, 0, 'complete'):
        raise SystemExit('FAIL: current policy did not suppress UDP or ICE did not finish')
    print('PASS: current policy suppressed loopback STUN, no public endpoints tested')
