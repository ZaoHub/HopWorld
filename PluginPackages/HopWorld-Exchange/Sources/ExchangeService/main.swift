import Foundation
import HopWorldPluginSDK

/// Only bounded, non-identifying policy inputs cross the pipe. No URL, token, or node secret.
struct ExchangeService: PluginService {
    let id = "org.hopworld.exchange"
    let version = PluginVersion("0.2.0")!
    let capabilities = ["exchange.policy.v1"]
    let values: [String: String] = [:]

    func evaluate(_ inputs: [String: String]) throws -> String {
        func number(_ name: String) throws -> String {
            guard let value = inputs[name], !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }) else {
                throw PluginFailure(.invalidArgument)
            }
            let digits = value.drop(while: { $0 == "0" })
            return digits.isEmpty ? "0" : String(digits)
        }
        func less(_ a: String, _ b: String) -> Bool {
            a.count == b.count ? a < b : a.count < b.count
        }
        func timestamp(_ name: String) throws -> Double {
            guard let raw = inputs[name], let t = Double(raw), t.isFinite, t > 0 else {
                throw PluginFailure(.invalidArgument)
            }
            return t
        }
        let now = Date().timeIntervalSince1970
        let quota = try number("quota")
        guard quota != "0" else { return "quota" }
        switch inputs["action"] {
        case "connect":
            guard inputs["state"] == "ACTIVE", try timestamp("expires") > now else { return "inactive" }
            return try less(number("used"), quota) ? "allow" : "quota"
        case "quote", "redeem":
            guard let term = Int(inputs["term"] ?? ""), term > 0 else { return "term" }
            guard let stock = Int(inputs["stock"] ?? ""), stock > 0 else { return "stock" }
            let age = try now - timestamp("balanceTime")
            guard (0...120).contains(age) else { return "refresh" }
            if inputs["action"] == "redeem" {
                guard inputs["samePrice"] == "true", try timestamp("expires") > now else { return "reprice" }
                if try less(number("available"), number("debit")) { return "balance" }
            }
            return "allow"
        default:
            throw PluginFailure(.invalidArgument)
        }
    }
}

PluginServiceHost.run(ExchangeService())
