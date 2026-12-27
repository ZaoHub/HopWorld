import Foundation
import SafariServices

final class SafariLocationHandler: NSObject, NSExtensionRequestHandling {
    func beginRequest(with context: NSExtensionContext) {
        let request = (context.inputItems.first as? NSExtensionItem)?.userInfo?[SFExtensionMessageKey] as? [String: Any]
        let response = NSExtensionItem()
        response.userInfo = [SFExtensionMessageKey: reply(to: request)]
        context.completeRequest(returningItems: [response])
    }

    private func reply(to request: [String: Any]?) -> [String: Any] {
        // Only builds intentionally lacking an App Group use Safari's containing-app message port.
        guard SafariLocationExchange.hasConfiguredGroup() else { return ["state": "direct"] }
        guard let exchange = SafariLocationExchange() else { return ["state": "pending"] }
        let lease: SafariLocationExchange.Lease?
        do { lease = try exchange.lease() }
        catch { return ["state": "pending"] }
        guard let lease else { return ["state": "inactive"] }
        guard let fix = lease.fix, fix.isValid else { return ["state": "pending"] }
        if request?["type"] as? String == "applied",
           let revision = request?["revision"] as? String, UUID(uuidString: revision) == fix.revision {
            exchange.acknowledge(fix.revision)
            return ["state": "ready"]
        }
        guard request?["type"] as? String == "position" else { return ["state": "pending"] }
        return fix.message
    }
}
