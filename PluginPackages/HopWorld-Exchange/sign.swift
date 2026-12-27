import Foundation
import CryptoKit

let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let architectures = ["arm64", "x86_64"]
let env = ProcessInfo.processInfo.environment
let key: Curve25519.Signing.PrivateKey
let keyID: String
if let path = env["EXCHANGE_SIGNING_KEY_FILE"], !path.isEmpty {
    key = try .init(rawRepresentation: Data(contentsOf: URL(fileURLWithPath: path)))
    keyID = "exchange-1"
} else {
    key = .init()
    keyID = "exchange-0.2.0"
}
let version = "0.2.0"
let sbom: [String: Any] = [
    "spdxVersion": "SPDX-2.3", "SPDXID": "SPDXRef-DOCUMENT", "name": "HopWorld-Exchange",
    "dataLicense": "CC0-1.0", "documentNamespace": "https://hopworld.invalid/spdx/\(UUID())",
    "creationInfo": ["creators": ["Tool: HopWorld-Exchange-packager"], "created": ISO8601DateFormatter().string(from: Date())],
    "documentDescribes": ["SPDXRef-Exchange"],
    "packages": [("Exchange", "HopWorld-Exchange", version), ("SDK", "HopWorldPluginSDK", "1.0")].map { id, name, ver -> [String: Any] in
        ["SPDXID": "SPDXRef-\(id)", "name": name, "versionInfo": ver, "downloadLocation": "NOASSERTION",
         "licenseConcluded": "NOASSERTION", "licenseDeclared": "NOASSERTION", "copyrightText": "NOASSERTION", "filesAnalyzed": false]
    },
    "relationships": [["spdxElementId": "SPDXRef-Exchange", "relationshipType": "DEPENDS_ON", "relatedSpdxElement": "SPDXRef-SDK"]]
]
try JSONSerialization.data(withJSONObject: sbom, options: .sortedKeys).write(to: directory.appendingPathComponent("sbom.spdx.json"))
let names = architectures.map { "service-" + $0 } + ["sbom.spdx.json", "licenses.txt"]
let hashes = try Dictionary(uniqueKeysWithValues: names.map { name in
    let digest = SHA256.hash(data: try Data(contentsOf: directory.appendingPathComponent(name)))
    return (name, digest.map { String(format: "%02x", $0) }.joined())
})
let manifest: [String: Any] = [
    "schemaVersion": 1, "id": "org.hopworld.exchange", "publisher": "HopWorld",
    "name": "HopWorld-Exchange", "version": version, "apiMajor": 1, "apiMinor": 0,
    "platforms": [["os": "macos", "architectures": architectures, "minOS": "13.0"]],
    "entrypoint": "service", "capabilities": ["exchange.policy.v1"], "uiRoutes": ["exchange.overview"],
    "permissions": ["exchange.network", "exchange.secure_storage", "nodes.register", "connections.request", "ui.register"],
    "minimumHostVersion": "2.1.1", "maximumTestedHostVersion": "2.1.1",
    "releaseChannel": "stable", "signingKeyID": keyID, "appleTeamID": env["EXCHANGE_APPLE_TEAM"] ?? "",
    "assetSHA256": hashes, "releaseNotes": "在独立进程中检查报价、余额与租约。默认停用，启用后需手动登录和确认兑换。"
]
let data = try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys, .prettyPrinted])
try data.write(to: directory.appendingPathComponent("manifest.json"))
try key.signature(for: data).write(to: directory.appendingPathComponent("manifest.ed25519"))
print("\(keyID):\(key.publicKey.rawRepresentation.base64EncodedString())")
