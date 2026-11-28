import Foundation

struct RouterPolicyStore: Codable {
    private(set) var latest: RouterPolicy?
    private(set) var previous: RouterPolicy?
    private(set) var etag: String?

    func current(deviceID: String, now: Date) -> RouterPolicy? {
        guard let latest, latest.deviceID == deviceID,
              latest.issuedAt <= now, now < latest.expiresAt else { return nil }
        return latest
    }

    mutating func receive(
        _ response: RouterPolicyResponse,
        deviceID: String,
        allowedModes: [RouterRouteMode],
        now: Date,
        selection: RouterSelection? = nil
    ) throws -> RouterPolicy {
        switch response {
        case .notModified:
            guard selection == nil, etag != nil,
                  let policy = current(deviceID: deviceID, now: now) else { throw RouterError.policyStale }
            guard allowedModes.contains(policy.routeMode) else { throw RouterError.capabilityUnsupported }
            return policy
        case .updated(let policy, let etag):
            guard policy.deviceID == deviceID else { throw RouterError.invalidResponse }
            guard allowedModes.contains(policy.routeMode) else { throw RouterError.capabilityUnsupported }
            guard policy.issuedAt <= now, now < policy.expiresAt else { throw RouterError.policyStale }
            if let latest {
                guard policy.revision > latest.revision ||
                       (policy.revision == latest.revision && policy == latest && selection == nil)
                else { throw RouterError.policyStale }
            }
            if let selection {
                guard policy.selection.countryCode == selection.countryCode,
                      selection.egressPoolID == nil || policy.selection.egressPoolID == selection.egressPoolID
                else { throw RouterError.invalidResponse }
            }
            if latest?.revision != policy.revision {
                previous = latest
                latest = policy
            }
            self.etag = etag
            return policy
        }
    }
}
