#!/usr/bin/python3
"""Opt-in macOS smoke test. Two clients, one listener, two existing HTTP exits.

Run with the system Python after build-for-testing. No administrator, DNS or
TUN changes. The XCTest fixture generates the real rules and Xray configs.
"""
import argparse
import concurrent.futures
import contextlib
import ipaddress
import json
import os
from pathlib import Path
import re
import socket
import subprocess
import tempfile
import time


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


@contextlib.contextmanager
def child(command, port, log):
    process = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT)
    try:
        for _ in range(80):
            require(process.poll() is None, f"{command[0].name} exited during startup")
            try:
                with socket.create_connection(("127.0.0.1", port), timeout=0.2):
                    break
            except OSError:
                time.sleep(0.1)
        else:
            raise RuntimeError(f"{command[0].name} did not start")
        yield process
    finally:
        if process.poll() is None:
            process.terminate()
        try:
            process.wait(timeout=4)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()


def read_exit(client, port):
    if client == "curl":
        command = ["/usr/bin/curl", "-q", "-fsS", "--max-time", "8", "--noproxy", "",
                   "--proxy", f"http://127.0.0.1:{port}", "https://www.cloudflare.com/cdn-cgi/trace"]
    else:
        command = ["/usr/bin/python3", "-I", "-c", """
import http.client, sys
c = http.client.HTTPSConnection("127.0.0.1", int(sys.argv[1]), timeout=8)
c.set_tunnel("www.cloudflare.com", 443)
c.request("GET", "/cdn-cgi/trace", headers={"Host": "www.cloudflare.com"})
r = c.getresponse()
if r.status != 200:
    sys.exit(1)
sys.stdout.buffer.write(r.read())
""", str(port)]
    result = subprocess.run(command, timeout=10, capture_output=True)
    require(result.returncode == 0, f"{client} did not reach the test page")
    ips = [line[3:] for line in result.stdout.decode().splitlines() if line.startswith("ip=")]
    require(len(ips) == 1, f"{client} did not receive one exit address")
    return ipaddress.ip_address(ips[0])


def pair(ports):
    with concurrent.futures.ThreadPoolExecutor(2) as pool:
        return list(pool.map(read_exit, ["curl", "python"], ports))


def verify(args, directory, log):
    env = dict(os.environ, HOPWORLD_TEST_PROCESS_FIXTURE=str(directory),
               HOPWORLD_TEST_APPLICATION_HTTP_PORTS=",".join(map(str, args.ports)))
    subprocess.run(["/usr/bin/xcrun", "xctest", "-XCTest",
                    "HopWorldTests.ApplicationProxyTests/testSharedProcessFixture", args.bundle],
                   env=env, timeout=30, check=True)
    config = directory / "shared.json"
    shared = json.loads(config.read_text())
    entry = shared["inbounds"][0]["listen_port"]
    require(shared["inbounds"] == [dict(listen="127.0.0.1", listen_port=entry, tag="shared", type="http")],
            "Only the single loopback listener is allowed")
    rules = shared["route"]["rules"]
    require(len(rules) == 3 and rules[-1] == {"action": "reject"} and
            all(r.get("process_path_regex") for r in rules[:-1]), "Expected two process rules and a rejection")

    def node(slot, upstream):
        path = directory / f"app{slot}-node{upstream}.json"
        inbounds = json.loads(path.read_text())["inbounds"]
        require(all(item["listen"] == "127.0.0.1" for item in inbounds), "Nonlocal test listener")
        port = next(item["port"] for item in inbounds if item["tag"] == "application-in")
        return child([args.xray, "run", "-config", path], port, log)

    expected = pair(args.ports)
    require(expected[0] != expected[1], "The two test proxies must have distinct public exits")
    with node(1, 1) as pinned, child([args.sing_box, "run", "-c", config], entry, log) as forwarder:
        for index in [0, 1, 0]:
            with node(0, index):
                actual = pair([entry, entry])
                require(actual == [expected[index], expected[1]], "Wrong exit for a selected application")
                require(pinned.poll() is None and forwarder.poll() is None, "Fixed route was interrupted")
                print(f"PASS  curl → {'AB'[index]}   Python → B")
                if index == 1:
                    request = b"GET http://203.0.113.7/fixture HTTP/1.1\r\nHost: 203.0.113.7\r\nConnection: close\r\n\r\n"
                    other = subprocess.run(["/usr/bin/nc", "-w", "2", "127.0.0.1", str(entry)],
                                           input=request, capture_output=True, timeout=4)
                    require(b"200 OK" not in other.stdout, "Unselected client received a response")
    log.seek(0)
    output = log.read()
    paths = [line.split("found process path: ", 1)[1].split(", user", 1)[0]
             for line in output.decode(errors="replace").splitlines() if "found process path: " in line]
    for name, rule in zip(("curl", "Python"), rules):
        patterns = rule["process_path_regex"]
        hits = sum(any(re.fullmatch(pattern, path) for pattern in patterns) for path in paths)
        require(hits >= 3, f"Missing process path evidence for {name}")
    require("/usr/bin/nc" in paths and b"rejected" in output, "Missing unselected client rejection")
    print("PASS  single listener, two independent routes, unselected client rejected")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bundle", type=Path, required=True, help="built HopWorldTests.xctest")
    parser.add_argument("--xray", type=Path, required=True, help="Xray with geoip.dat and geosite.dat")
    parser.add_argument("--sing-box", type=Path, required=True)
    parser.add_argument("--ports", nargs=2, required=True, type=int, help="local HTTP ports with distinct exits")
    args = parser.parse_args()
    require(len(set(args.ports)) == 2 and all(1 <= port <= 65535 for port in args.ports), "Invalid ports")
    with tempfile.TemporaryDirectory() as root, tempfile.TemporaryFile() as log:
        try:
            verify(args, Path(root) / "routes", log)
        except Exception:
            log.seek(0)
            if b"failed to search process" in log.read():
                print("sing-box could not identify client processes in this execution environment.")
            raise


if __name__ == "__main__":
    main()
