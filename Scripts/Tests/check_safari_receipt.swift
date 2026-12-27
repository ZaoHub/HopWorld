import Foundation

private extension SafariLocationExchange {
    init(testDirectory: URL) { directory = testDirectory }
}

@main
enum SafariReceiptTest {
    static func main() throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let exchange = SafariLocationExchange(testDirectory: directory)
        var lease = SafariLocationExchange.LeaseRevision()
        let start = Date()
        lease.renew(until: start.addingTimeInterval(12), now: start)
        let revision = lease.id
        precondition(!exchange.hasAcknowledged(revision))
        exchange.acknowledge(revision)
        precondition(exchange.hasAcknowledged(revision))
        precondition(!exchange.hasAcknowledged(UUID()))
        precondition(!exchange.hasAcknowledged(revision, now: .now.addingTimeInterval(60)))
        precondition(!exchange.hasAcknowledged(revision, now: .now.addingTimeInterval(-10)))
        lease.renew(until: start.addingTimeInterval(15), now: start.addingTimeInterval(3))
        precondition(lease.id == revision && exchange.hasAcknowledged(lease.id))
        lease.renew(until: start.addingTimeInterval(27), now: start.addingTimeInterval(15))
        precondition(lease.id != revision && !exchange.hasAcknowledged(lease.id))
        exchange.clear()
        precondition(!exchange.hasAcknowledged(revision))
        print("Safari receipt checks passed")
    }
}
