import Foundation
import Darwin
import HopWorldPluginSDK

struct Fixture: PluginService {
    let id: String
    let version: PluginVersion
    var hasSettings = false
    var capabilities: [String] { hasSettings ? ["fixture.config", PluginPanelDescriptor.capability, "connection.events.v1"] : ["fixture.config"] }
    var requiredHostCapabilities: Set<String> { hasSettings ? ["ui.settings.v1", "config.revision.v1"] : [] }

    mutating func start() throws {
        guard hasSettings else { return }
        let fields = [
            PluginPanelDescriptor(id: "sync", kind: "toggle", title: "自动刷新"),
            PluginPanelDescriptor(id: "unit", kind: "choice", title: "单位", options: ["MB","GB"]),
            PluginPanelDescriptor(id: "label", kind: "text", title: "名称"),
            PluginPanelDescriptor(id: "running", kind: "status", title: "运行状态")
        ]
        values = [PluginPanelDescriptor.capability: String(decoding: try JSONEncoder().encode(fields), as: UTF8.self),
                  "settings.sync":"false", "settings.unit":"MB", "settings.label":"test", "settings.running":"ok"]
    }

    var values: [String: String] = [:]

    mutating func receive(_ event: PluginConnectionEvent) throws {
        values["network"] = event.payload.connectionState
        values["exits"] = String(event.payload.observations.count)
        values["regions"] = event.regionContext == nil ? "none" : "unexpected"
    }

    mutating func apply(_ patch: [String: String]) throws {
        if patch["exitProcess"] == "yes" { Darwin._exit(13) }
        values.merge(patch) { _, new in new }
    }

    mutating func restore() throws {
        if values["failRestore"] == "yes" { throw PluginFailure(.recoveryRequired) }
    }
}

let args = CommandLine.arguments
if args.last == "--cold-start" { usleep(3_250_000) }
if (3...4).contains(args.count), let version = PluginVersion(args[2]) {
    PluginServiceHost.run(Fixture(id: args[1], version: version, hasSettings: args.last == "--settings"))
}
