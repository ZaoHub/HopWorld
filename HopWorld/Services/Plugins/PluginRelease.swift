import CryptoKit
import Foundation
import Security
import Darwin

struct PluginCatalogEntry: Identifiable, Sendable {
    static let locationID = "com.hopworld.location"
    let id: String
    let name: String
    let repository: String
    let publisher: String
    let team: String
    let keys: [String: Data]
    let allowedUIRoutes: Set<String>
    let allowedPermissions: Set<PluginPermission>

    var requiresAllPermissions = false
    var requiredCapabilities: Set<String> = []
    var defaultPermissions: Set<PluginPermission> = []
    var managedPermissions: Set<PluginPermission> = []
    var requiredManifestPermissions: Set<PluginPermission> = []
    var hostCapabilities: Set<String> = []

    var offeredCapabilities: Set<String> {
        var capabilities: Set<String> = ["config.revision.v1", "policy.evaluate.v1", PluginPanelDescriptor.capability]
        if allowedPermissions.contains(.connectionEvents) { capabilities.insert("connection.events.v1") }
        if allowedUIRoutes.contains("plugin.settings"), allowedPermissions.contains(.registerUI) {
            capabilities.insert("ui.settings.v1")
        }
        return capabilities.union(hostCapabilities)
    }

    func centerPermissions(_ manifest: PluginManifest) -> Set<PluginPermission> {
        manifest.permissions.subtracting(defaultPermissions).subtracting(managedPermissions)
    }

    /// Features needed for normal use. An interrupted, signed installation may
    /// still implement the same lifecycle protocol after these requirements change.
    func meetsActivationRequirements(_ manifest: PluginManifest) -> Bool {
        requiredCapabilities.isSubset(of: manifest.capabilities)
            && requiredManifestPermissions.isSubset(of: manifest.permissions)
    }

    var repositoryURL: URL { URL(string: "https://github.com/\(repository)")! }
    var hasTrust: Bool { !keys.isEmpty }

    static var official: [Self] {
        bundled(in: Bundle.main.infoDictionary ?? [:])
    }

    private struct Descriptor: Decodable {
        let id: String
        let name: String
        let repository: String
        let publisher: String
        let teamSetting: String
        let signingKeysSetting: String
        let uiRoutes: Set<String>
        let permissions: Set<PluginPermission>
        let requiresAllPermissions: Bool?
        let requiredCapabilities: Set<String>?
        let defaultPermissions: Set<PluginPermission>?
        let managedPermissions: Set<PluginPermission>?
        let requiredManifestPermissions: Set<PluginPermission>?
        let hostCapabilities: Set<String>?
    }

    static func bundled(in info: [String: Any]) -> [Self] {
        let rows: [Descriptor] = (info["HopWorldPluginCatalog"] as? [[String: Any]] ?? []).compactMap { row in
            let data = try? PropertyListSerialization.data(fromPropertyList: row, format: .binary, options: 0)
            return data.flatMap { try? PropertyListDecoder().decode(Descriptor.self, from: $0) }
        }
        let counts = Dictionary(grouping: rows, by: \.id)
        return rows.compactMap { row in
            guard counts[row.id]?.count == 1, validID(row.id), !row.name.isEmpty, !row.publisher.isEmpty,
                  matches(row.repository, pattern: #"^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9._-]+$"#),
                  !row.repository.hasSuffix("/."), !row.repository.hasSuffix("/..") else { return nil }
            let defaults = row.defaultPermissions ?? []
            let managed = row.managedPermissions ?? []
            let required = row.requiredManifestPermissions ?? []
            guard defaults.isDisjoint(with: managed), defaults.union(managed).union(required).isSubset(of: row.permissions),
                  row.requiresAllPermissions != true || (defaults.isEmpty && managed.isEmpty) else { return nil }
            let rawKeys = info[row.signingKeysSetting] as? String ?? ""
            let keys = rawKeys.split(separator: ",").reduce(into: [String: Data]()) { result, pair in
                let parts = pair.split(separator: ":", maxSplits: 1)
                if parts.count == 2, let key = Data(base64Encoded: String(parts[1])), key.count == 32 {
                    result[String(parts[0])] = key
                }
            }
            let team = info[row.teamSetting] as? String ?? ""
            return Self(id: row.id, name: row.name, repository: row.repository, publisher: row.publisher,
                        team: matches(team, pattern: #"^[A-Z0-9]{10}$"#) ? team : "", keys: keys,
                        allowedUIRoutes: row.uiRoutes, allowedPermissions: row.permissions,
                        requiresAllPermissions: row.requiresAllPermissions ?? false,
                        requiredCapabilities: row.requiredCapabilities ?? [],
                        defaultPermissions: defaults, managedPermissions: managed,
                        requiredManifestPermissions: required, hostCapabilities: row.hostCapabilities ?? [])
        }
    }

    static func validID(_ id: String) -> Bool {
        matches(id, pattern: #"^[a-z0-9]+(\.[a-z0-9-]+)+$"#)
    }

    private static func matches(_ value: String, pattern: String) -> Bool {
        value.range(of: pattern, options: .regularExpression) == value.startIndex..<value.endIndex
    }
}

struct PluginRelease: Codable, Equatable, Sendable {
    let manifest: PluginManifest
    let tag: String
    let assets: [String: URL]
    var assetIDs: [String: Int64]?
}

enum PluginReleaseCheckFailure: Error {
    case http(Int)
    case network
    case verification
    case incompatible(PluginErrorCode)
    case unavailable
}

struct PluginReleaseSource: Sendable {
    enum Purpose { case activation, recovery }
    static let manifestName = "manifest.json"
    static let signatureName = "manifest.ed25519"
    static let metadataNames = ["licenses.txt", "sbom.spdx.json"]
    static var serviceName: String { "service-\(architecture)" }
    static var architecture: String {
        #if arch(arm64)
        "arm64"
        #else
        "x86_64"
        #endif
    }

    var hostVersion: PluginVersion
    var fetch: @Sendable (PluginCatalogEntry) async throws -> [Candidate] = { entry in
        let url = URL(string: "https://api.github.com/repos/\(entry.repository)/releases?per_page=10")!
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 25
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("HopWorld", forHTTPHeaderField: "User-Agent")
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse,
              response.url?.host == "api.github.com" else { throw PluginFailure(.internalError) }
        guard http.statusCode == 200 else { throw PluginReleaseCheckFailure.http(http.statusCode) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 2 * 1024 * 1024 else { throw PluginFailure(.invalidArgument) }
            data.append(byte)
        }
        return try JSONDecoder().decode([Candidate].self, from: data)
    }
    var download: @Sendable (URL, URL, Int64, @escaping @Sendable (Double) -> Void) async throws -> Void = {
        try await GitHubFileDownloader.download($0, to: $1, maximumBytes: $2, onProgress: $3)
    }
    var validateCode: @Sendable (URL, PluginCatalogEntry, Bool) async throws -> Void = { executable, entry, checkNotary in
        // 未配置 Team ID 时，完整性只靠已验过的清单签名和文件摘要。
        guard PluginCatalogEntry.validID(entry.id) else { throw PluginFailure(.signatureInvalid) }
        guard !entry.team.isEmpty else { return }
        let requirementText = "anchor apple generic and identifier \"\(entry.id)\" and certificate leaf[subject.OU] = \"\(entry.team)\" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
        var code: SecStaticCode?
        var requirement: SecRequirement?
        guard entry.team.range(of: #"^[A-Z0-9]{10}$"#, options: .regularExpression) != nil,
              SecStaticCodeCreateWithPath(executable as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(requirementText as CFString, [], &requirement) == errSecSuccess,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures),
                                         requirement) == errSecSuccess else { throw PluginFailure(.signatureInvalid) }

        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let signingInfo = info as? [String: Any],
              let flags = signingInfo[kSecCodeInfoFlags as String] as? NSNumber,
              flags.uint32Value & 0x10000 != 0,
              let entitlements = signingInfo[kSecCodeInfoEntitlementsDict as String] as? [String: Bool],
              entitlements == ["com.apple.security.app-sandbox": true] else {
            throw PluginFailure(.signatureInvalid)
        }
        if checkNotary {
            let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/codesign"),
                                                    arguments: ["--verify", "--check-notarization", executable.path],
                                                    timeout: 15, outputLimit: 1024)
            guard result.status == 0, !result.timedOut, !result.cancelled else {
                throw PluginFailure(.signatureInvalid, retryable: true)
            }
        }
    }

    struct Candidate: Codable, Sendable {
        struct Asset: Codable, Sendable {
            let name: String
            let browser_download_url: URL
            var id: Int64?
        }
        let tag_name: String
        let draft: Bool
        let prerelease: Bool
        let assets: [Asset]
    }

    func check(_ entry: PluginCatalogEntry, in directory: URL) async throws -> (release: PluginRelease?, revoked: [PluginVersion]) {
        let candidates = try await fetch(entry).filter { !$0.draft && !$0.prerelease }
        var releases: [PluginRelease] = []
        var incompatible: PluginFailure?
        for candidate in candidates.prefix(10) {
            let assets = candidate.assets.reduce(into: [String: URL]()) { $0[$1.name] = $1.browser_download_url }
            let assetIDs = candidate.assets.reduce(into: [String: Int64]()) { $0[$1.name] = $1.id }
            guard assets[Self.manifestName] != nil, assets[Self.signatureName] != nil else { continue }
            let scratch = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try Self.makeDirectory(scratch)
            defer { try? FileManager.default.removeItem(at: scratch) }
            try await retrieve(Self.manifestName, assets: assets, assetIDs: assetIDs, entry: entry, tag: candidate.tag_name,
                               directory: scratch, limit: 128 * 1024)
            try await retrieve(Self.signatureName, assets: assets, assetIDs: assetIDs, entry: entry, tag: candidate.tag_name,
                               directory: scratch, limit: 64)
            do {
                let manifest = try verifyManifest(in: scratch, entry: entry)
                let tagVersion = candidate.tag_name.hasPrefix("v") ? String(candidate.tag_name.dropFirst()) : candidate.tag_name
                guard tagVersion == manifest.version.rawValue,
                      ([Self.serviceName] + Self.metadataNames).allSatisfy({ assets[$0] != nil }) else {
                    throw PluginFailure(.signatureInvalid)
                }
                releases.append(PluginRelease(manifest: manifest, tag: candidate.tag_name, assets: assets, assetIDs: assetIDs))
            } catch let failure as PluginFailure where [.unsupportedPlatform, .unsupportedAPI, .hostTooOld, .missingCapability].contains(failure.code) {
                if incompatible == nil { incompatible = failure }
            }
        }
        let revoked = releases.flatMap { $0.manifest.revokedVersions ?? [] }
        let latest = releases.filter { !revoked.contains($0.manifest.version) }.max { $0.manifest.version < $1.manifest.version }
        if latest == nil, let incompatible { throw incompatible }
        return (latest, revoked)
    }

    /// An explicitly selected local package uses the same signed manifest, allowlist
    /// and post-staging verification as a download. Its URL never enters catalog.json.
    func inspectLocalPackage(_ directory: URL, entry: PluginCatalogEntry) throws -> PluginRelease {
        guard directory.isFileURL else { throw PluginFailure(.invalidArgument) }
        let manifest = try verifyManifest(in: directory, entry: entry)
        return PluginRelease(manifest: manifest, tag: "v" + manifest.version.rawValue, assets: [:])
    }

    func stageLocalPackage(_ directory: URL, release: PluginRelease, entry: PluginCatalogEntry,
                           in destination: URL) async throws -> PluginManifest {
        try await Task.detached(priority: .utility) {
            for name in [Self.manifestName, Self.signatureName, Self.serviceName] + Self.metadataNames {
                let limit: Int
                switch name {
                case Self.signatureName: limit = 64
                case Self.manifestName: limit = 128 * 1024
                case Self.serviceName: limit = 96 * 1024 * 1024
                default: limit = 4 * 1024 * 1024
                }
                let data = try Self.read(directory.appendingPathComponent(name), limit: limit)
                try data.write(to: destination.appendingPathComponent(name), options: .withoutOverwriting)
            }
        }.value
        let manifest = try verifyManifest(in: destination, entry: entry)
        guard manifest == release.manifest else { throw PluginFailure(.signatureInvalid) }
        return manifest
    }

    func stage(_ release: PluginRelease, entry: PluginCatalogEntry, in directory: URL,
               progress: @escaping @Sendable (Double) -> Void) async throws -> PluginManifest {
        try await retrieve(Self.manifestName, assets: release.assets, assetIDs: release.assetIDs, entry: entry, tag: release.tag,
                           directory: directory, limit: 128 * 1024)
        try await retrieve(Self.signatureName, assets: release.assets, assetIDs: release.assetIDs, entry: entry, tag: release.tag,
                           directory: directory, limit: 64)
        let manifest = try verifyManifest(in: directory, entry: entry)
        guard manifest == release.manifest, manifest.version.rawValue == release.manifest.version.rawValue else {
            throw PluginFailure(.signatureInvalid)
        }
        for name in Self.metadataNames {
            try await retrieve(name, assets: release.assets, assetIDs: release.assetIDs, entry: entry, tag: release.tag,
                               directory: directory, limit: 4 * 1024 * 1024)
        }
        try await retrieve(Self.serviceName, assets: release.assets, assetIDs: release.assetIDs, entry: entry, tag: release.tag,
                           directory: directory, limit: 96 * 1024 * 1024, progress: progress)
        return manifest
    }

    func verifyFiles(in directory: URL, entry: PluginCatalogEntry, checkNotary: Bool,
                     purpose: Purpose = .activation) async throws -> PluginManifest {
        let manifest = try verifyManifest(in: directory, entry: entry, purpose: purpose)
        try await Task.detached(priority: .utility) {
            for name in [Self.serviceName] + Self.metadataNames {
                let file = directory.appendingPathComponent(name)
                let limit = name == Self.serviceName ? 96 * 1024 * 1024 : 4 * 1024 * 1024
                let data = try Self.read(file, limit: limit, mapped: true)
                let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                guard digest == manifest.assetSHA256[name] else { throw PluginFailure(.signatureInvalid) }
                if name == Self.serviceName, !Self.matchesHostArchitecture(data) {
                    throw PluginFailure(.unsupportedPlatform)
                }
            }
        }.value
        let executable = directory.appendingPathComponent(Self.serviceName)
        if checkNotary {
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: executable.path)
        }
        try await validateCode(executable, entry, checkNotary)
        return manifest
    }

    private func verifyManifest(in directory: URL, entry: PluginCatalogEntry,
                                purpose: Purpose = .activation) throws -> PluginManifest {
        let bytes = try Self.read(directory.appendingPathComponent(Self.manifestName), limit: 128 * 1024)
        let signature = try Self.read(directory.appendingPathComponent(Self.signatureName), limit: 64)
        guard let manifest = try? JSONDecoder().decode(PluginManifest.self, from: bytes),
              let raw = entry.keys[manifest.signingKeyID],
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw),
              key.isValidSignature(signature, for: bytes),
              manifest.id == entry.id, manifest.publisher == entry.publisher,
              entry.team.isEmpty || manifest.appleTeamID == entry.team, manifest.entrypoint == "service",
              manifest.releaseChannel == "stable", manifest.version.isStable,
              Set(manifest.uiRoutes).isSubset(of: entry.allowedUIRoutes),
              !(manifest.revokedVersions ?? []).contains(manifest.version),
              ([Self.serviceName] + Self.metadataNames).allSatisfy({
                  manifest.assetSHA256[$0]?.range(of: #"^[0-9a-f]{64}$"#, options: .regularExpression) != nil
              }) else { throw PluginFailure(.signatureInvalid) }

        guard manifest.schemaVersion == PluginWire.schemaVersion, manifest.apiMajor == PluginWire.apiMajor,
              manifest.apiMinor >= 0 else { throw PluginFailure(.unsupportedAPI) }
        guard manifest.permissions.isSubset(of: entry.allowedPermissions),
              !entry.requiresAllPermissions || manifest.permissions == entry.allowedPermissions else {
            throw PluginFailure(.permissionDenied)
        }
        guard manifest.minimumHostVersion <= hostVersion else { throw PluginFailure(.hostTooOld) }
        // Recovery can omit only features the host added for normal operation.
        // The service's own prerequisites, trust and permission limits still apply.
        guard (manifest.requiredHostCapabilities ?? []).isSubset(of: entry.offeredCapabilities),
              purpose == .recovery || entry.meetsActivationRequirements(manifest) else {
            throw PluginFailure(.missingCapability)
        }
        guard manifest.minimumHostVersion <= manifest.maximumTestedHostVersion,
              manifest.platforms.contains(where: Self.supportsCurrentPlatform) else {
            throw PluginFailure(.unsupportedPlatform)
        }
        return manifest
    }

    static func makeDirectory(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    private func retrieve(_ name: String, assets: [String: URL], assetIDs: [String: Int64]?,
                          entry: PluginCatalogEntry, tag: String,
                          directory: URL, limit: Int64, progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws {
        guard let url = assets[name], url.scheme == "https", url.host == "github.com",
              url.user == nil, url.password == nil, url.port == nil, url.query == nil, url.fragment == nil,
              url.pathComponents == ["/"] + entry.repository.split(separator: "/").map(String.init) + ["releases", "download", tag, name]
        else { throw PluginFailure(.signatureInvalid) }
        let destination = directory.appendingPathComponent(name)
        if let id = assetIDs?[name], id > 0 {
            let apiURL = URL(string: "https://api.github.com/repos/\(entry.repository)/releases/assets/\(id)")!
            do {
                try await download(apiURL, destination, limit, progress)
                return
            } catch GitHubFileDownloader.Failure.http(_), GitHubFileDownloader.Failure.assetMetadata,
                    GitHubFileDownloader.Failure.empty {
                // Public asset URLs can still work when the API is unavailable or rate limited.
            } catch let error as URLError where error.code != .cancelled {
            }
            try Task.checkCancellation()
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
        }
        try await download(url, destination, limit, progress)
    }

    private static func read(_ file: URL, limit: Int, mapped: Bool = false) throws -> Data {
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, (1...limit).contains(size) else { throw PluginFailure(.signatureInvalid) }
        return try Data(contentsOf: file, options: mapped ? [.mappedIfSafe] : [])
    }

    private static func supportsCurrentPlatform(_ platform: PluginManifest.Platform) -> Bool {
        let parts = platform.minOS.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { Int($0) }
        guard platform.os == "macos", platform.architectures.contains(architecture),
              (1...3).contains(parts.count), numbers.count == parts.count, numbers.allSatisfy({ $0 >= 0 }) else { return false }
        let version = numbers + Array(repeating: 0, count: 3 - numbers.count)
        return ProcessInfo.processInfo.isOperatingSystemAtLeast(
            OperatingSystemVersion(majorVersion: version[0], minorVersion: version[1], patchVersion: version[2]))
    }

    private static func matchesHostArchitecture(_ data: Data) -> Bool {
        let expected: UInt32 = architecture == "arm64" ? 0x0100000c : 0x01000007
        func word(_ offset: Int, littleEndian: Bool = false) -> UInt32 {
            let bytes = data[offset..<offset + 4]
            return (littleEndian ? Array(bytes.reversed()) : Array(bytes)).reduce(0) { ($0 << 8) | UInt32($1) }
        }
        guard data.count >= 8 else { return false }
        switch word(0) {
        case 0xcffaedfe: return word(4, littleEndian: true) == expected
        case 0xcafebabe, 0xcafebabf:
            let size = word(0) == 0xcafebabe ? 20 : 32
            let count = Int(word(4))
            guard count > 0, count <= (data.count - 8) / size else { return false }
            return (0..<count).contains { word(8 + $0 * size) == expected }
        default: return false
        }
    }
}
