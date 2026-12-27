import Foundation

struct TrafficBytes: Codable, Equatable, Sendable {
    var upload: Int64 = 0
    var download: Int64 = 0

    var total: Int64 { upload + download }
    var isEmpty: Bool { upload == 0 && download == 0 }

    mutating func add(_ other: Self) {
        upload += other.upload
        download += other.download
    }

    func delta(since previous: Self) -> Self {
        Self(upload: max(0, upload - previous.upload), download: max(0, download - previous.download))
    }
}

#if os(macOS)
struct XrayTrafficSnapshot: Sendable {
    var uploadBytes: Int64 = 0
    var downloadBytes: Int64 = 0
    var proxy = TrafficBytes()
    var applications: [String: TrafficBytes] = [:]
}

enum XrayStatsClient {
    static let subscriptionUser = "hopworld-subscription-total"

    /// Query user traffic across system/TUN and application proxy inbounds.
    /// Exclude API polling and connection probes; totals are since xray start.
    static func queryInboundTraffic(apiPort: Int = XrayConfigBuilder.apiPort, binaryURL: URL? = nil) async -> XrayTrafficSnapshot? {
        guard let binary = binaryURL ?? XrayProcessManager.resolveBinaryURL(), !Task.isCancelled else { return nil }
        guard let result = try? await ProcessRunner.run(
            executable: binary, arguments: [
                    "api", "statsquery",
                    "--server=127.0.0.1:\(apiPort)",
                    "-timeout", "2"
                ], timeout: 3, outputLimit: 256 * 1024
        ), result.status == 0, !result.timedOut, !result.cancelled else { return nil }
        return parse(result.output)
    }

    static func parse(_ data: Data) -> XrayTrafficSnapshot? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let stats = json["stat"] as? [[String: Any]] else { return nil }

        var snapshot = XrayTrafficSnapshot()
        for item in stats {
            guard let name = item["name"] as? String else { continue }
            let parts = name.components(separatedBy: ">>>")
            guard parts.count == 4, parts[2] == "traffic" else { continue }
            let value = (item["value"] as? String).flatMap(Int64.init) ?? (item["value"] as? Int64) ?? 0
            guard value >= 0 else { continue }
            let bytes: TrafficBytes
            switch parts[3] {
            case "uplink": bytes = TrafficBytes(upload: value)
            case "downlink": bytes = TrafficBytes(download: value)
            default: continue
            }
            switch (parts[0], parts[1]) {
            case ("inbound", "socks-in"), ("inbound", "http-in"), ("inbound", "application-in"):
                snapshot.uploadBytes += bytes.upload
                snapshot.downloadBytes += bytes.download
            case ("user", subscriptionUser):
                snapshot.proxy.add(bytes)
            case ("user", let user) where user.hasPrefix("hopworld-traffic-"):
                snapshot.applications[user, default: TrafficBytes()].add(bytes)
            default: break
            }
        }
        return snapshot
    }
}
#endif
