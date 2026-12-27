#!/usr/bin/env python3
"""Scheduled tests stay due while the current proxy connection is up."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
app = (root / "HopWorld/App/AppState.swift").read_text()


def declaration(source, signature, indent="    "):
    start = source.index(indent + signature)
    end = source.index("\n" + indent + "}", start) + len("\n" + indent + "}")
    return source[start:end]


fixture = r'''
import Foundation

enum ConnectionStatus { case disconnected, connecting, connected, disconnecting, error }
struct Connection {
    struct State { var status = ConnectionStatus.disconnected }
    var state = State()
}
struct AppSettings {
    var scheduledTestEnabled = true
    var scheduledTestIntervalMinutes = 30
    var lastScheduledTestAt: Date?
}
enum Category { case network }
@MainActor final class Logger {
    var messages: [String] = []
    func info(_ message: String, category: Category) { messages.append(message) }
}
@MainActor final class TestManager { var isTesting = false }
@MainActor final class AppState {
    var settings = AppSettings()
    var connection = Connection()
    var isTerminating = false
    var scheduledTestRunning = false
    var scheduledTestHeldForConnection = false
    var lastFullNodeTestAt: Date?
    let testManager = TestManager()
    let logger = Logger()
    func due(now: Date = Date()) -> Bool { scheduledTestIsDue(now: now) }
__METHOD__
}
@main struct Check {
    @MainActor static var count = 0
    @MainActor static func check(_ condition: Bool, _ message: String) {
        count += 1
        precondition(condition, message)
    }
    @MainActor static func main() {
        let now = Date()
        let overdue = now.addingTimeInterval(-31 * 60)

        let idle = AppState()
        idle.settings.lastScheduledTestAt = overdue
        check(idle.due(now: now), "an overdue scheduled test runs while disconnected")

        let connected = AppState()
        connected.settings.lastScheduledTestAt = overdue
        connected.connection.state.status = .connected
        check(!connected.due(now: now), "an overdue scheduled test waits while the current connection is up")
        check(connected.settings.lastScheduledTestAt == overdue, "holding the test does not rewrite the last scheduled timestamp")
        check(connected.logger.messages.contains { $0.contains("延后") }, "the first hold is logged")
        check(!connected.due(now: now), "repeated checks keep waiting while still connected")
        check(connected.logger.messages.filter { $0.contains("延后") }.count == 1, "the hold is logged once")

        connected.connection.state.status = .disconnected
        check(connected.due(now: now), "the held test becomes due again after disconnect")

        let connecting = AppState()
        connecting.settings.lastScheduledTestAt = overdue
        connecting.connection.state.status = .connecting
        check(connecting.due(now: now), "connecting is not treated as a normal established connection")

        let failed = AppState()
        failed.settings.lastScheduledTestAt = overdue
        failed.connection.state.status = .error
        check(failed.due(now: now), "a failed connection still allows the due scheduled test")

        let fresh = AppState()
        fresh.settings.lastScheduledTestAt = now
        fresh.connection.state.status = .connected
        check(!fresh.due(now: now), "a recent scheduled test stays idle even without the connection hold")
        print("Scheduled test connection delay: \(count) checks, 0 failures")
    }
}
'''
fixture = fixture.replace("__METHOD__", declaration(app, "private func scheduledTestIsDue("))

with tempfile.TemporaryDirectory(prefix="hopworld-scheduled-delay-") as temporary:
    source = Path(temporary) / "Check.swift"
    source.write_text(fixture)
    binary = Path(temporary) / "check"
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", str(source), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
