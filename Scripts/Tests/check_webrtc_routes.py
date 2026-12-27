#!/usr/bin/python3
"""macOS loopback-only STUN test with a separately identified process. No TUN or real node."""
import argparse
import contextlib
import ctypes
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import time


def bind(kind=socket.SOCK_DGRAM):
    sock = socket.socket(socket.AF_INET, kind)
    sock.bind(('127.0.0.1', 0))
    return sock


def check(core, file, global_mode, mode, owner):
    subprocess.run([core, 'check', '-c', file], check=True, timeout=10)
    config = json.loads(file.read_text())
    config['log']['level'] = 'debug'
    targets = [('203.0.113.7', 36211), ('2001:db8::7', 36211), ('192.168.88.14', 36211), ('203.0.113.7', 53)]
    with bind(socket.SOCK_STREAM) as node, bind() as sink, bind() as client:
        port, dest = node.getsockname()[1], sink.getsockname()[1]
        with contextlib.ExitStack() as stack:
            entries = [dict(type='direct', tag=f'udp{i}', network='udp', listen='127.0.0.1',
                            listen_port=stack.enter_context(bind()).getsockname()[1],
                            override_address=host, override_port=target)
                       for i, (host, target) in enumerate(targets)]
        outbounds = config['outbounds']
        users = []
        for out in outbounds[1:]:
            if out['type'] != 'socks' or out['server'] != '127.0.0.1':
                raise ValueError('unexpected nonlocal outbound')
            out['server_port'] = port
            users.append(dict(username=out['username'], password=out['password']))
        tag = outbounds[-1]['tag']
        config['inbounds'] = entries + [dict(type='socks', tag='mock', listen='127.0.0.1',
                                              listen_port=port, users=users)]
        # Route even the direct fallback to a local trap. No test datagram can
        # reach the documentation or private IPs carried as inbound metadata.
        outbounds[0:1] = [dict(type='direct', tag='sink'), dict(outbounds[1], tag='direct')]
        config['route']['rules'].insert(0, dict(inbound=['mock'], action='route', outbound='sink',
                                                override_address='127.0.0.1', override_port=dest))
        config['dns'] = dict(servers=[dict(type='udp', server='127.0.0.1', server_port=dest, tag='remote-dns')])
        file.write_text(json.dumps(config))
        node.close()
        with subprocess.Popen([core, 'run', '-c', file], stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as proc:
            try:
                for _ in range(50):
                    if proc.poll() is not None:
                        raise RuntimeError('fixture stopped early')
                    try:
                        with socket.create_connection(('127.0.0.1', port), 0.2):
                            break
                    except OSError:
                        time.sleep(.05)
                else:
                    raise RuntimeError('fixture did not start')
                packets = [b'\x00\x01\x00\x00\x21\x12\xa4\x42' + bytes([i])*12 for i in range(len(entries))]
                for packet, entry in zip(packets, entries):
                    client.sendto(packet, ('127.0.0.1', entry['listen_port']))
                sink.settimeout(.6)
                hits = []
                while True:
                    try:
                        hits.append(sink.recv(2048))
                    except socket.timeout:
                        break
            finally:
                proc.terminate()
                output = proc.communicate(timeout=4)[0].decode()
        expected = {'smart': packets[:2], 'strict': [], 'off': packets[:3] if global_mode else packets}[mode]
        if not global_mode and 'found process path: ' + owner not in output:
            raise RuntimeError('missing process path, cannot validate application forwarding')
        if sorted(hits) != sorted(expected) or (mode == 'smart' and 'outbound/socks[' + tag + ']' not in output):
            raise RuntimeError(f'{global_mode=} {mode=} unexpected forwarding: {output}')
        if mode != 'off' and ('hijack-dns' not in output or 'outbound/socks[direct]' in output):
            raise RuntimeError('unexpected DNS or direct fallback')
        print('PASS', 'global' if global_mode else 'application', mode, 'received', sorted(p[-1] for p in hits))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--bundle', required=True)
    parser.add_argument('--sing-box', required=True)
    args = parser.parse_args()
    path = ctypes.create_string_buffer(4096)
    if ctypes.CDLL(None).proc_pidpath(os.getpid(), path, len(path)) <= 0:
        raise RuntimeError('cannot identify test process')
    with tempfile.TemporaryDirectory() as root:
        folder = Path(root) / 'routes'
        env = dict(os.environ, HOPWORLD_TEST_WEBRTC_FIXTURE=str(folder), HOPWORLD_TEST_WEBRTC_CLIENT=path.value.decode(),
                   HOPWORLD_TEST_SING_BOX=args.sing_box)
        subprocess.run(['/usr/bin/xcrun', 'xctest', '-XCTest', 'HopWorldTests.WebRTCProxyTests/testRealCoreSTUNThroughLoopbackOnly',
                        args.bundle], check=True, timeout=45, env=env)
        for name in ('off', 'smart', 'strict'):
            for full in (False, True):
                check(args.sing_box, folder / f'{name}-{str(full).lower()}.json', full, name, path.value.decode())
