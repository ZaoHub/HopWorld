import AppKit
import Foundation

/// Regional values derived by the host from the same observation used for location.
struct LocationEnvironment: Equatable, Sendable {
    let timeZoneID: String
    let languageTag: String
    var localeID: String { languageTag.replacingOccurrences(of: "-", with: "_") }
    var acceptLanguage: String { languageTag + "," + languageTag.prefix(while: { $0 != "-" }) }

    private static let zonesByRegion: [String: Set<String>] = {
        guard let table = try? String(contentsOfFile: "/usr/share/zoneinfo/zone.tab", encoding: .utf8) else { return [:] }
        var result: [String: Set<String>] = [:]
        for line in table.split(whereSeparator: \.isNewline) where !line.hasPrefix("#") {
            let fields = line.split(separator: "\t")
            guard fields.count >= 3 else { continue }
            result[String(fields[0]), default: []].insert(String(fields[2]))
        }
        return result
    }()

    init?(countryCode: String?, timeZoneID: String?) {
        guard let region = countryCode?.uppercased(), region.utf8.count == 2,
              region.utf8.allSatisfy({ (65...90).contains($0) }),
              Locale.Region.isoRegions.contains(Locale.Region(region)) else { return nil }
        let zones = Self.zonesByRegion[region]
        // Without an observed time zone only a single-zone region is unambiguous.
        guard let zone = timeZoneID ?? (zones?.count == 1 ? zones?.first : nil),
              zones?.contains(zone) ?? TimeZone.knownTimeZoneIdentifiers.contains(zone),
              TimeZone(identifier: zone) != nil else { return nil }
        let likely = Locale.Language(identifier: "und-" + region).maximalIdentifier
        guard let language = likely.split(separator: "-").first, language != "und",
              (2...3).contains(language.count), language.allSatisfy(\.isLetter) else { return nil }
        self.timeZoneID = zone
        languageTag = "\(language)-\(region)"
    }

    static func resolve(_ state: LocationHostReadout?, connection: PluginConnectionSnapshot,
                        timeZones: [UUID: String], now: Date = .now) -> Self? {
        guard let state, state.followsApplication, state.targetStatus == .observed,
              state.matches(connection),
              connection.connectionState == ConnectionStatus.connected.rawValue,
              connection.routeScope == .explicitProxyRoute,
              let expiry = state.targetExpiresAt, expiry > now, let target = state.target,
              let observed = connection.observations.first(where: { $0.id == target.id && $0.ip == target.ip }),
              (-30..<900).contains(now.timeIntervalSince(observed.observedAt)) else { return nil }
        let freshZones = Set(connection.observations.compactMap { observation -> String? in
            guard (-30..<900).contains(now.timeIntervalSince(observation.observedAt)) else { return nil }
            return timeZones[observation.id]
        })
        guard freshZones.count <= 1 else { return nil }
        return Self(countryCode: observed.countryCode, timeZoneID: timeZones[observed.id])
    }

    var variables: [String: String] {
        var result = ["TZ": timeZoneID, "LANGUAGE": localeID]
        let name = localeID + ".UTF-8"
        if FileManager.default.fileExists(atPath: "/usr/share/locale/" + name) {
            result["LANG"] = name
            result["LC_ALL"] = name
        }
        return result
    }

    func launchArguments(chromium: Bool) -> [String] {
        // Chromium can interpret the separate values of macOS defaults as URLs to open.
        if chromium { return ["--lang=\(languageTag)", "--accept-lang=\(acceptLanguage)"] }
        return ["-AppleLanguages", "(\"\(languageTag)\")", "-AppleLocale", localeID]
    }
}

/// Only the validated coordinates come from IPC. The host constructs the remaining CDP requests.
struct BrowserLocationOverride: Equatable {
    struct Operation {
        let method: String
        let params: [String: Any]
    }

    let position: PluginBrowserPlan.Command
    let environment: LocationEnvironment?

    init?(position: PluginBrowserPlan.Command?, environment: LocationEnvironment?) {
        guard let position, position.allowedToForward else { return nil }
        self.position = position
        self.environment = environment
    }

    var operations: [Operation] {
        [
            Operation(method: "Emulation.setTimezoneOverride", params: ["timezoneId": environment?.timeZoneID ?? ""]),
            Operation(method: "Emulation.setLocaleOverride", params: ["locale": environment?.localeID ?? ""]),
            // Empty UA preserves the installed browser's own identity and Client Hints.
            Operation(method: "Emulation.setUserAgentOverride",
                      params: ["userAgent": "", "acceptLanguage": environment?.acceptLanguage ?? ""]),
            Operation(method: position.method, params: position.params)
        ]
    }
}
