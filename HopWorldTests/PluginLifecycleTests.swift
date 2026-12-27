import CryptoKit
import XCTest

@MainActor
final class PluginLifecycleTests: XCTestCase {
    private let ids = ["com.hopworld.fixture.first", "com.hopworld.fixture.second"]
    private let key = Curve25519.Signing.PrivateKey()
    private let team = "fixture"
    private let version = PluginVersion("3.0.0")!

    func testBundledCatalogKeepsPluginTrustAndPermissionsIndependent() throws {
        let firstKey = Data(repeating: 1, count: 32)
        let secondKey = Data(repeating: 2, count: 32)
        func entry(id: String, repository: String, prefix: String, permission: String) -> [String: Any] {
            ["id": id, "name": id, "repository": repository, "publisher": "HopWorld",
             "teamSetting": "\(prefix)Team", "signingKeysSetting": "\(prefix)Keys",
             "uiRoutes": [prefix], "permissions": [permission]]
        }
        let duplicate = entry(id: "com.hopworld.duplicate", repository: "Fixture/duplicate",
                              prefix: "First", permission: "connection.events.read")
        let values: [String: Any] = [
            "HopWorldPluginCatalog": [
                entry(id: ids[0], repository: "Fixture/first", prefix: "First", permission: "connection.events.read"),
                entry(id: ids[1], repository: "Fixture/second", prefix: "Second", permission: "network.egress.read"),
                duplicate, duplicate,
                entry(id: "com.hopworld.invalid", repository: "Fixture/..", prefix: "First", permission: "network.egress.read")
            ],
            "FirstTeam": "AA12345678", "FirstKeys": "shared:\(firstKey.base64EncodedString())",
            "SecondTeam": "BB12345678", "SecondKeys": "shared:\(secondKey.base64EncodedString())"
        ]
        let entries = PluginCatalogEntry.bundled(in: values)
        XCTAssertEqual(entries.map(\.id), ids)
        let first = try XCTUnwrap(entries.first)
        let second = try XCTUnwrap(entries.last)
        XCTAssertEqual(first.keys["shared"], firstKey)
        XCTAssertEqual(second.keys["shared"], secondKey)
        XCTAssertEqual(first.team, "AA12345678")
        XCTAssertEqual(second.team, "BB12345678")
        XCTAssertEqual(first.allowedPermissions, [.connectionEvents])
        XCTAssertEqual(second.allowedPermissions, [.egress])
        XCTAssertEqual(second.allowedUIRoutes, ["Second"])
    }

    func testSlowFailedReleaseCheckDoesNotBlockOtherPlugin() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let slow = ids[0], fast = ids[1]
        let gate = ReleaseCheckGate()
        var configured = source()
        configured.fetch = { entry in
            if entry.id == slow {
                await gate.wait()
                throw URLError(.notConnectedToInternet)
            }
            return []
        }
        let manager = PluginManager(root: root, catalog: catalog, source: configured)
        let check = Task { await manager.refresh() }
        for _ in 0..<100 {
            if manager.cache[fast] != nil { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNotNil(manager.cache[fast]?.checkedAt)
        XCTAssertEqual(manager.checkingIDs, [slow])
        XCTAssertNil(manager.cache[slow])
        await gate.release()
        await check.value
        XCTAssertEqual(manager.checkFailures, [slow])
        XCTAssertTrue(manager.checkingIDs.isEmpty)
    }

    func testReleaseCheckAndInstallUseAssetAPIWithBrowserFallback() async throws {
        let (root, binary) = try prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        let entry = try XCTUnwrap(catalog.first)
        let fixture = try fixture(id: entry.id, version: "1.0.0", root: root, binary: binary)
        let names = fixture.assets.keys.sorted()
        let idsByName = Dictionary(uniqueKeysWithValues: names.enumerated().map { ($0.element, Int64($0.offset + 1)) })
        let routes = Dictionary(uniqueKeysWithValues: fixture.assets.map { name, url in
            (String(idsByName[name]!), url)
        })
        let signature = try XCTUnwrap(fixture.assets[PluginReleaseSource.signatureName])
        let fallbackID = String(try XCTUnwrap(idsByName[PluginReleaseSource.signatureName]))
        let assets = fixture.assets.map { name, url in
            PluginReleaseSource.Candidate.Asset(name: name, browser_download_url: url, id: idsByName[name])
        }
        var releaseSource = source()
        releaseSource.fetch = { _ in [.init(tag_name: fixture.tag, draft: false, prerelease: false, assets: assets)] }
        releaseSource.download = { url, destination, _, progress in
            let browserURL: URL
            if url.host == "api.github.com" {
                let id = url.lastPathComponent
                XCTAssertEqual(url.path, "/repos/\(entry.repository)/releases/assets/\(id)")
                if id == fallbackID {
                    try Data("partial".utf8).write(to: destination)
                    throw GitHubFileDownloader.Failure.http(403)
                }
                browserURL = try XCTUnwrap(routes[id])
            } else {
                XCTAssertEqual(url, signature)
                browserURL = url
            }
            try FileManager.default.copyItem(at: Self.local(browserURL, under: root), to: destination)
            progress(1)
        }
        let host = root.appendingPathComponent("host")
        let manager = PluginManager(root: host, catalog: [entry], source: releaseSource,
                                    arguments: { [$0.id, $0.version.rawValue] })
        await manager.refresh()
        let release = try XCTUnwrap(manager.cache[entry.id]?.release)
        XCTAssertEqual(release.assetIDs, idsByName)
        let cachedRelease = try JSONDecoder().decode(PluginRelease.self, from: JSONEncoder().encode(release))
        await manager.install(cachedRelease, id: entry.id, grants: [])
        XCTAssertTrue(manager.isInstalled(entry.id), "\(manager.failures)")
    }

    func testThirdPluginOffersNativeSettingsWithRevisionAndPermissionGuards() async throws {
        let (root, binary) = try prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = "com.hopworld.fixture.storage"
        let entry = PluginCatalogEntry(id: id, name: "Storage", repository: "Fixture/storage",
            publisher: "fixture", team: team, keys: ["fixture": key.publicKey.rawRepresentation],
            allowedUIRoutes: ["plugin.settings"], allowedPermissions: [.registerUI, .connectionEvents, .egress],
            requiredCapabilities: [PluginPanelDescriptor.capability])
        let package = try fixture(id: id, version: "1.0.0", root: root, binary: binary, entry: entry,
            capabilities: ["fixture.config", PluginPanelDescriptor.capability, "connection.events.v1"], uiRoutes: ["plugin.settings"],
            requiredHost: ["ui.settings.v1","config.revision.v1","connection.events.v1"], permissions: [.registerUI, .connectionEvents, .egress])
        let manager = PluginManager(root: root.appendingPathComponent("host"), catalog: [entry], source: source(),
            arguments: { [$0.id, $0.version.rawValue,"--settings"] })
        await manager.install(package, id: id, grants: [])
        await manager.start(id)
        XCTAssertNotNil(manager.activeToken(id))
        XCTAssertNil(manager.settingsToken(id))
        await manager.changePermission(.registerUI, granted: true, id: id)
        let token = try XCTUnwrap(manager.settingsToken(id))
        let exit = PluginEgress(ip: "192.0.2.1", family: "IPv4", country: "JP", city: "Tokyo", observedAt: Date())
        manager.publishNetwork(.init(marker: "first", state: "connected", scope: .defaultTunnel, node: UUID(), observations: [exit]))
        let denied = try await manager.snapshot(id)
        XCTAssertNil(denied.values["network"])
        func checkDelivery(_ expected: String) async throws {
            for _ in 0..<40 {
                let result = try await manager.snapshot(id)
                if result.values["exits"] == expected {
                    XCTAssertEqual(result.values["regions"], "none")
                    return
                }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTFail("Expected exit count \(expected)")
        }
        await manager.changePermission(.connectionEvents, granted: true, id: id)
        try await checkDelivery("0")
        await manager.changePermission(.egress, granted: true, id: id)
        try await checkDelivery("1")
        await manager.changePermission(.egress, granted: false, id: id)
        try await checkDelivery("0")
        let initial = try await manager.snapshot(id)
        XCTAssertEqual(initial.settingControls?.map(\.kind), ["toggle","choice","text","status"])
        for patch in [["unit":"TB"],["sync":"yes"],["running":"no"],["other":"v"],["label":String(repeating:"x", count:1025)]] {
            XCTAssertThrowsError(try initial.settingsPatch(patch))
        }
        let next = try await manager.saveSettings(id, token: token,
            changes: ["sync":"true","unit":"GB","label":"new"], snapshot: initial)
        XCTAssertEqual(next.values["settings.unit"], "GB")
        XCTAssertEqual(next.values["settings.sync"], "true")
        XCTAssertEqual(next.revision, initial.revision + 1)
        do {
            _ = try await manager.saveSettings(id, token: token, changes: ["label":"stale"], snapshot: initial)
            XCTFail("Stale control data accepted")
        } catch let error as PluginFailure { XCTAssertEqual(error.code, .revisionConflict) }
        await manager.changePermission(.registerUI, granted: false, id: id)
        XCTAssertNil(manager.settingsToken(id))
        do {
            _ = try await manager.saveSettings(id, token: token, changes: ["sync":"false"], snapshot: next)
            XCTFail("Revoked settings capability accepted")
        } catch let error as PluginFailure { XCTAssertEqual(error.code, .permissionDenied) }
        await manager.uninstall(id)
    }

    func testColdServiceLaunchCanExceedAnOrdinaryRequestDeadline() async throws {
        let (root, binary) = try prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = PluginManager(root: root.appendingPathComponent("host"), catalog: catalog, source: source(),
                                    arguments: { [$0.id, $0.version.rawValue, "--cold-start"] })
        let id = ids[0]
        let release = try fixture(id: id, version: "1.0.0", root: root, binary: binary)
        await manager.install(release, id: id, grants: [])
        XCTAssertTrue(manager.isInstalled(id), "\(manager.failures)")
        await manager.uninstall(id)
    }

    func testReleaseChecksKeepSignedRevocationsAndReportMissingHostCapabilities() async throws {
        let (root, binary) = try prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        let entry = catalog[0]
        let earlier = try fixture(id: entry.id, version: "1.1.0", root: root, binary: binary, revoked: ["1.0.0"])
        let later = try fixture(id: entry.id, version: "1.2.0", root: root, binary: binary)
        let incompatible = try fixture(id: entry.id, version: "2.0.0", root: root, binary: binary, requiredHost: ["unsupported.v1"])
        func configured(_ releases: [PluginRelease]) -> PluginReleaseSource {
            var result = source()
            result.fetch = { _ in
                releases.map { release in
                    .init(tag_name:release.tag, draft:false, prerelease:false,
                          assets:release.assets.map { .init(name:$0.key, browser_download_url:$0.value) })
                }
            }
            return result
        }
        do {
            let manager = PluginManager(root:root.appendingPathComponent("host"), catalog:[entry],
                                        source:configured([incompatible,later,earlier]))
            await manager.refresh()
            XCTAssertEqual(manager.cache[entry.id]?.release?.manifest.version, later.manifest.version)
            XCTAssertEqual(manager.cache[entry.id]?.revokedVersions?.first?.rawValue, "1.0.0")
        }
        let unavailable = PluginManager(root:root.appendingPathComponent("host"), catalog:[entry],
                                        source:configured([incompatible]))
        await unavailable.refresh()
        guard case .incompatible(.missingCapability) = unavailable.releaseCheckFailures[entry.id] else {
            return XCTFail("The compatibility reason was lost")
        }
    }

    func testInvalidPanelsAreRejectedAsAUnit() throws {
        let toggle = PluginPanelDescriptor(id: "test", kind: "toggle", title: "测试")
        let invalid = PluginPanelDescriptor(id: "../name", kind: "text", title: "测试")
        func controls(_ input: [PluginPanelDescriptor], _ value: String = "true") throws -> [PluginPanelDescriptor]? {
            let json = String(decoding: try JSONEncoder().encode(input), as: UTF8.self)
            return PluginSnapshot(revision: 0, generatedAt: .now, values: ["ui.panels.v1": json, "settings.test": value]).settingControls
        }
        XCTAssertNil(try controls([toggle, toggle]))
        XCTAssertNil(try controls([invalid]))
        XCTAssertNil(try controls([toggle], "not-a-bool"))
        XCTAssertNil(try controls([.init(id:"test",kind:"choice",title:"测试",options:["true","true"])]))
        XCTAssertEqual(try controls([toggle]), [toggle])
    }

    func testIndependentServicesInstallEnableUpdateRollbackAndOfflineUninstall() async throws {
        let (root, binary) = try prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        let offline = root.appendingPathComponent("offline")
        let manager = PluginManager(root: root.appendingPathComponent("host"), catalog: catalog,
                                    source: source(offline: offline),
                                    arguments: { [$0.id, $0.version.rawValue] })
        let first = ids[0]
        let second = ids[1]
        let v1 = try fixture(id: first, version: "1.0.0", root: root, binary: binary)
        let other = try fixture(id: second, version: "1.0.0", root: root, binary: binary)
        await manager.install(v1, id: first, grants: [.connectionEvents])
        await manager.install(other, id: second, grants: [])
        XCTAssertEqual(manager.records.count, 2, "\(manager.failures)")
        XCTAssertTrue(manager.runningIDs.isEmpty)
        XCTAssertEqual(manager.records[first]?.grants, [.connectionEvents])
        XCTAssertEqual(manager.records[second]?.grants, [])
        XCTAssertEqual(manager.centerPermissions(v1.manifest), v1.manifest.permissions)
        XCTAssertTrue(manager.catalog.allSatisfy { $0.defaultPermissions.isEmpty })
        await manager.start(first)
        await manager.start(second)
        XCTAssertEqual(manager.runningIDs, Set(ids), "\(manager.failures)")

        let before = try await manager.snapshot(second)
        _ = try await manager.configure(second, patch: ["marker": "second"], revision: before.revision)
        let newer = try fixture(id: first, version: "1.1.0", root: root, binary: binary)
        await manager.install(newer, id: first, grants: [])
        XCTAssertEqual(manager.records[first]?.current.manifest.version.rawValue, "1.1.0", "\(manager.failures)")
        XCTAssertEqual(manager.runningIDs, Set(ids))
        let otherSnapshot = try await manager.snapshot(second)
        XCTAssertEqual(otherSnapshot.values["marker"], "second")
        await manager.rollback(first)
        XCTAssertEqual(manager.records[first]?.current.manifest.version.rawValue, "1.0.0")
        XCTAssertEqual(manager.runningIDs, Set(ids))

        await manager.refresh()
        let timestamp = try XCTUnwrap(manager.cache[first]?.checkedAt)
        try Data([0]).write(to: offline)
        await manager.refresh()
        XCTAssertEqual(manager.cache[first]?.checkedAt, timestamp)
        XCTAssertTrue(manager.checkFailures.contains(first))

        await manager.stop(first)
        XCTAssertFalse(manager.runningIDs.contains(first))
        await manager.uninstall(first)
        XCTAssertNil(manager.records[first])
        XCTAssertEqual(manager.runningIDs, [second])
        let stillRunning = try await manager.snapshot(second)
        XCTAssertEqual(stillRunning.values["marker"], "second")
        await manager.uninstall(second)
        XCTAssertTrue(manager.records.isEmpty)
        XCTAssertTrue(manager.runningIDs.isEmpty)
    }

    func testTamperingAndFailedUpdateDoNotReplaceWorkingVersion() async throws {
        let (root, binary) = try prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = ids[0]
        let manager = PluginManager(root: root.appendingPathComponent("host"), catalog: catalog,
                                    source: source(), arguments: {
            [$0.id, $0.version.rawValue == "1.2.0" ? "9.9.9" : $0.version.rawValue]
        })
        let v1 = try fixture(id: id, version: "1.0.0", root: root, binary: binary)
        await manager.install(v1, id: id, grants: [])
        await manager.start(id)
        XCTAssertTrue(manager.runningIDs.contains(id), "\(manager.failures)")

        let tampered = try fixture(id: id, version: "1.1.0", root: root, binary: binary)
        let tamperedAsset = try XCTUnwrap(tampered.assets[PluginReleaseSource.serviceName])
        try Data([0, 1, 2]).write(to: local(tamperedAsset, under: root))
        await manager.install(tampered, id: id, grants: [])
        XCTAssertEqual(manager.failures[id]?.code, .signatureInvalid)
        XCTAssertTrue(manager.runningIDs.contains(id))

        let badSignature = try fixture(id: id, version: "1.1.1", root: root, binary: binary)
        let signature = try XCTUnwrap(badSignature.assets[PluginReleaseSource.signatureName])
        try Data(repeating: 0, count: 64).write(to: local(signature, under: root))
        await manager.install(badSignature, id: id, grants: [])
        XCTAssertEqual(manager.failures[id]?.code, .signatureInvalid)
        XCTAssertTrue(manager.runningIDs.contains(id))

        let badHandshake = try fixture(id: id, version: "1.2.0", root: root, binary: binary)
        await manager.install(badHandshake, id: id, grants: [])
        XCTAssertEqual(manager.failures[id]?.code, .unsupportedAPI)
        XCTAssertEqual(manager.records[id]?.current.manifest.version.rawValue, "1.0.0")
        XCTAssertTrue(manager.runningIDs.contains(id))
        await manager.uninstall(id)
    }

    func testServiceCrashKeepsOtherPluginRunningAndCanRecoverLocally() async throws {
        let (root, binary) = try prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = PluginManager(root: root.appendingPathComponent("host"), catalog: catalog,
                                    source: source(), arguments: { [$0.id, $0.version.rawValue] })
        for id in ids {
            let release = try fixture(id: id, version: "1.0.0", root: root, binary: binary)
            await manager.install(release, id: id, grants: [])
            await manager.start(id)
        }
        let first = ids[0], second = ids[1]
        do {
            _ = try await manager.configure(first, patch: ["exitProcess": "yes"], revision: 0)
            XCTFail("The fixture should close its IPC channel on exit")
        } catch {}
        for _ in 0..<100 where manager.runningIDs.contains(first) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(manager.runningIDs, [second])
        XCTAssertEqual(manager.records[first]?.recoveryOwed, true)
        XCTAssertEqual(manager.failures[first]?.code, .recoveryRequired)
        await manager.stop(first)
        XCTAssertEqual(manager.records[first]?.recoveryOwed, false)
        XCTAssertEqual(manager.runningIDs, [second])
        await manager.uninstall(first)
        await manager.uninstall(second)
    }

    func testRestoreFailureRetainsInstalledRecoveryState() async throws {
        let (root, binary) = try prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = ids[0]
        let release = try fixture(id: id, version: "1.0.0", root: root, binary: binary)
        let managedRoot = root.appendingPathComponent("host")
        var manager: PluginManager? = PluginManager(root: managedRoot, catalog: catalog, source: source(),
                                                   arguments: { [$0.id, $0.version.rawValue] })
        await manager?.install(release, id: id, grants: [])
        await manager?.start(id)
        _ = try await manager?.configure(id, patch: ["failRestore": "yes"], revision: 0)
        await manager?.uninstall(id)
        XCTAssertEqual(manager?.failures[id]?.code, .recoveryRequired)
        XCTAssertEqual(manager?.records[id]?.recoveryOwed, true)
        XCTAssertTrue(manager?.runningIDs.isEmpty == true)
        XCTAssertNil(manager?.activationRequest(id))
        manager = nil
        let restarted = PluginManager(root: managedRoot, catalog: catalog, source: source(),
                                      arguments: { [$0.id, $0.version.rawValue] })
        XCTAssertEqual(restarted.records[id]?.recoveryOwed, true)
        await restarted.recoverInterruptedOperations()
        XCTAssertEqual(restarted.records[id]?.recoveryOwed, false, "\(restarted.failures)")
        await restarted.uninstall(id)
        XCTAssertNil(restarted.records[id])
    }

    func testInterruptedPluginCanFinishCleanupAfterHostAddsRequiredFeatures() async throws {
        let (root, binary) = try prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = ids[0]
        let entry = PluginCatalogEntry(id: id, name: id, repository: "Fixture/" + id, publisher: "fixture",
            team: team, keys: ["fixture": key.publicKey.rawRepresentation], allowedUIRoutes: ["plugin.settings"],
            allowedPermissions: [.connectionEvents, .egress, .registerUI],
            requiredCapabilities: [PluginPanelDescriptor.capability], requiredManifestPermissions: [.egress])
        let old = try fixture(id: id, version: "1.1.1", root: root, binary: binary)
        let host = root.appendingPathComponent("host")
        let directory = UUID()
        let folder = host.appendingPathComponent(id)
        let installed = folder.appendingPathComponent("versions/" + directory.uuidString)
        try PluginReleaseSource.makeDirectory(installed.deletingLastPathComponent())
        let package = local(try XCTUnwrap(old.assets["manifest.json"]), under: root).deletingLastPathComponent()
        try FileManager.default.copyItem(at: package, to: installed)
        let record = PluginManager.Record(current: .init(directory: directory, manifest: old.manifest),
                                          grants: [.connectionEvents], recoveryOwed: true, enabled: true)
        try JSONEncoder().encode(record).write(to: folder.appendingPathComponent("installed.json"))

        var launches: [String] = []
        let manager = PluginManager(root: host, catalog: [entry], source: source(), arguments: {
            launches.append($0.version.rawValue)
            return [$0.id, $0.version.rawValue] + ($0.version == old.manifest.version ? [] : ["--settings"])
        })
        await manager.recoverInterruptedOperations()
        XCTAssertNil(manager.failures[id])
        XCTAssertEqual(launches, ["1.1.1"])
        XCTAssertEqual(manager.records[id]?.recoveryOwed, false)
        XCTAssertNil(manager.runningToken(id))
        XCTAssertTrue(manager.requiresUpdate(id))
        XCTAssertNil(manager.activationRequest(id))
        XCTAssertThrowsError(try manager.inspectLocalPackage(package, id: id)) {
            XCTAssertEqual(($0 as? PluginFailure)?.code, .missingCapability)
        }
        await manager.start(id)
        XCTAssertEqual(manager.failures[id]?.code, .missingCapability)
        XCTAssertEqual(launches, ["1.1.1"])
        let next = try fixture(id: id, version: "2.0.0", root: root, binary: binary,
                               capabilities: ["fixture.config", PluginPanelDescriptor.capability, "connection.events.v1"],
                               uiRoutes: ["plugin.settings"], requiredHost: ["ui.settings.v1", "config.revision.v1"],
                               permissions: [.connectionEvents, .egress, .registerUI])
        await manager.install(next, id: id, grants: [.connectionEvents])
        XCTAssertNil(manager.failures[id])
        XCTAssertFalse(manager.requiresUpdate(id))
        XCTAssertEqual(manager.records[id]?.current.manifest.version, next.manifest.version)
        let token = try XCTUnwrap(manager.activeToken(id))
        await manager.rollback(id)
        XCTAssertEqual(manager.failures[id]?.code, .missingCapability)
        XCTAssertEqual(manager.activeToken(id), token)
        await manager.uninstall(id)
        XCTAssertNil(manager.records[id])
    }

    func testRecoveryRechecksSignedAssetsAndRequiresExplicitHostRestorationBeforeReplacement() async throws {
        let (root, binary) = try prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = ids[0], host = root.appendingPathComponent("host")
        let old = try fixture(id: id, version: "1.1.1", root: root, binary: binary)
        let folder = host.appendingPathComponent(id)
        let directory = UUID()
        let installed = folder.appendingPathComponent("versions/" + directory.uuidString)
        try PluginReleaseSource.makeDirectory(installed.deletingLastPathComponent())
        let package = local(try XCTUnwrap(old.assets["manifest.json"]), under: root).deletingLastPathComponent()
        try FileManager.default.copyItem(at: package, to: installed)
        let record = PluginManager.Record(current: .init(directory: directory, manifest: old.manifest),
                                          grants: [.connectionEvents], recoveryOwed: true, enabled: false)
        try JSONEncoder().encode(record).write(to: folder.appendingPathComponent("installed.json"))
        var entry = catalog[0]
        entry.requiredManifestPermissions = [.egress]
        var launches = 0, hostRestored = false
        let manager = PluginManager(root: host, catalog: [entry], source: source(), arguments: {
            launches += 1
            return [$0.id, $0.version.rawValue]
        })
        manager.adapters[id] = .init(interrupt: { _ in }, synchronize: {}, removed: {},
                                     restorationConfirmed: { hostRestored })
        for name in ["manifest.ed25519", "licenses.txt"] {
            let file = installed.appendingPathComponent(name)
            let valid = try Data(contentsOf: file)
            try Data(repeating: 0, count: valid.count).write(to: file)
            await manager.stop(id)
            XCTAssertEqual(manager.failures[id]?.code, .recoveryRequired)
            XCTAssertEqual(manager.records[id]?.recoveryOwed, true)
            XCTAssertEqual(launches, 0)
            try valid.write(to: file)
        }
        await manager.stop(id)
        XCTAssertEqual(manager.records[id]?.recoveryOwed, false)
        XCTAssertEqual(launches, 1)
        let next = try fixture(id: id, version: "2.0.0", root: root, binary: binary,
                               permissions: [.connectionEvents, .egress])
        await manager.install(next, id: id, grants: [])
        XCTAssertEqual(manager.failures[id]?.code, .recoveryRequired)
        XCTAssertEqual(manager.records[id]?.current.directory, directory)
        XCTAssertTrue(FileManager.default.fileExists(atPath: installed.path))
        hostRestored = true
        await manager.install(next, id: id, grants: [])
        XCTAssertNil(manager.failures[id])
        XCTAssertEqual(manager.records[id]?.current.manifest.version, next.manifest.version)
        XCTAssertEqual(manager.records[id]?.enabled, false)
        XCTAssertNil(manager.activeToken(id))
        await manager.uninstall(id)
    }

    func testLocationMigratesOnlyDeclaredDefaultsAndKeepsBrowserChoice() async throws {
        let (root, binary) = try prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = PluginCatalogEntry.locationID
        let entry = PluginCatalogEntry(id: id, name: "Location", repository: "Fixture/location",
                                       publisher: "fixture", team: team, keys: ["fixture": key.publicKey.rawRepresentation],
                                       allowedUIRoutes: [], allowedPermissions: [.connectionEvents, .egress, .browserTest],
                                       defaultPermissions: [.connectionEvents, .egress], managedPermissions: [.browserTest],
                                       hostCapabilities: ["routes.regions.v2", "location.execution.v2"])
        let release = try fixture(id: id, version: "1.0.0", root: root, binary: binary, entry: entry,
                                  permissions: [.connectionEvents, .egress, .browserTest])
        let host = root.appendingPathComponent("host")
        let folder = host.appendingPathComponent(id)
        try PluginReleaseSource.makeDirectory(folder)
        let file = folder.appendingPathComponent("installed.json")
        let base: Set<PluginPermission> = [.connectionEvents, .egress]
        for browser in [false, true] {
            let old = PluginManager.Record(current: .init(directory: UUID(), manifest: release.manifest),
                                           grants: browser ? [.browserTest] : [])
            try JSONEncoder().encode(old).write(to: file)
            let manager = PluginManager(root: host, catalog: [entry], source: source())
            let expected = browser ? base.union([.browserTest]) : base
            XCTAssertEqual(manager.records[id]?.grants, expected)
            await manager.recoverInterruptedOperations()
            XCTAssertEqual(manager.records[id]?.grants, expected)
            await manager.changePermission(.browserTest, granted: !browser, id: id)
            let stored = try JSONDecoder().decode(PluginManager.Record.self, from: Data(contentsOf: file))
            XCTAssertEqual(stored.grants, browser ? base : base.union([.browserTest]))
            await manager.changePermission(.egress, granted: false, id: id)
            XCTAssertEqual(manager.failures[id]?.code, .permissionDenied)
            XCTAssertTrue(manager.records[id]?.grants.isSuperset(of: base) == true)
        }
    }

    private func locationFixture(in root: URL, permissions: [PluginPermission] = [.connectionEvents, .egress, .browserTest])
        throws -> (PluginManager, PluginRelease) {
        guard let path = ProcessInfo.processInfo.environment["HOPWORLD_LOCATION_FIXTURE"] else {
            throw XCTSkip("Run Scripts/Tests/test_plugins.sh to build the location service.")
        }
        let id = "com.hopworld.location"
        let entry = PluginCatalogEntry(id: id, name: "HopWorld-Location", repository: "Fixture/location",
                                       publisher: "fixture", team: team, keys: ["fixture": key.publicKey.rawRepresentation],
                                       allowedUIRoutes: [], allowedPermissions: [.connectionEvents, .egress, .browserTest],
                                       defaultPermissions: [.connectionEvents, .egress], managedPermissions: [.browserTest],
                                       hostCapabilities: ["routes.regions.v2", "location.execution.v2"])
        let capabilities = ["location.routes.v2","location.browser.v2","location.fixed.v2","location.mac.v2","location.check.v2","ui.panels.v1"]
        let release = try fixture(id: id, version: "2.0.0", root: root,
                                  binary: URL(fileURLWithPath: path), entry: entry,
                                  capabilities: capabilities, permissions: permissions)
        let state = root.appendingPathComponent("location-state")
        let manager = PluginManager(root: root.appendingPathComponent("host"), catalog: [entry], source: source(),
                                    arguments: { _ in ["--fixture-state-directory", state.path] })
        return (manager, release)
    }

    func testLocationActivationNeedsCurrentInstallationAndPermissionConfirmation() async throws {
        let (root, _) = try prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        let (manager, release) = try locationFixture(in: root)
        let id = release.manifest.id
        XCTAssertNil(manager.activationRequest(id))
        await manager.install(release, id: id, grants: [])
        let original = try XCTUnwrap(manager.activationRequest(id))
        XCTAssertEqual(original.grants, [.connectionEvents, .egress])
        XCTAssertNil(manager.runningToken(id))
        XCTAssertFalse(manager.records[id]?.enabled == true)

        await manager.changePermission(.browserTest, granted: true, id: id)
        let stalePermission = await manager.confirmActivation(original)
        XCTAssertFalse(stalePermission)
        XCTAssertNil(manager.runningToken(id))
        let previous = try XCTUnwrap(manager.activationRequest(id))
        await manager.uninstall(id)
        await manager.install(release, id: id, grants: [])
        await manager.changePermission(.browserTest, granted: true, id: id)
        let current = try XCTUnwrap(manager.activationRequest(id))
        XCTAssertEqual(previous.grants, current.grants)
        XCTAssertNotEqual(previous.directory, current.directory)
        let staleInstallation = await manager.confirmActivation(previous)
        XCTAssertFalse(staleInstallation)
        XCTAssertNil(manager.runningToken(id))

        let enabled = await manager.confirmActivation(current)
        XCTAssertTrue(enabled, "\(manager.failures)")
        XCTAssertNotNil(manager.activeToken(id))
        XCTAssertNil(manager.activationRequest(id))
        let repeated = await manager.confirmActivation(current)
        XCTAssertFalse(repeated)
        await manager.stop(id)
        XCTAssertNotNil(manager.activationRequest(id))
        await manager.uninstall(id)
    }

    func testUninstallRetainsLocationPluginUntilHostRestorationIsConfirmed() async throws {
        let (root, _) = try prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        let (manager, release) = try locationFixture(in: root)
        let id = release.manifest.id
        await manager.install(release, id: id, grants: [.connectionEvents])
        await manager.start(id)
        XCTAssertTrue(manager.runningIDs.contains(id))
        let directory = try XCTUnwrap(manager.records[id]?.current.directory)
        let install = root.appendingPathComponent("host/\(id)/versions/\(directory.uuidString)")
        let name = "test-location-uninstall-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var backup = false
        var authorizations = 0
        let controller = MacLocationController(defaults: defaults, hasBackup: { backup }) {
            authorizations += 1
            return { request in
                switch request {
                case .follow: backup = true; return .applied
                case .heartbeat: return .alive
                case .finish: return .recoveryRequired
                case .recover: backup = false; return .restored
                case .pause: XCTFail("Unexpected pause"); return .failed
                }
            }
        }
        var removed = false
        controller.onRecovery = { [weak manager] in manager?.hostDidRecover(id) }
        manager.adapters[id] = .init(interrupt: { _ in await controller.shutdown() },
                                     synchronize: {}, removed: { removed = true },
                                     restorationConfirmed: { controller.restorationConfirmed })
        let fix = MacLocationFix(latitude: 33, longitude: 121, expiresAt: Date().addingTimeInterval(300))
        controller.update(target: .init(fix: fix, area: "Fixture", zone: nil, observationId: nil), conflicts: [])
        controller.enable()
        for _ in 0..<100 where controller.phase != .active { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(controller.phase, .active)
        for _ in 0..<2 {
            await manager.uninstall(id)
            XCTAssertEqual(controller.phase, .recovery)
            XCTAssertTrue(backup)
            XCTAssertEqual(authorizations, 1)
            XCTAssertFalse(removed)
            XCTAssertFalse(manager.runningIDs.contains(id))
            XCTAssertEqual(manager.failures[id]?.code, .recoveryRequired)
            XCTAssertEqual(manager.records[id]?.current.directory, directory)
            XCTAssertTrue(FileManager.default.fileExists(atPath: install.path))
        }
        controller.recover()
        let restored = await controller.waitForRestoration()
        XCTAssertTrue(restored)
        XCTAssertTrue(controller.restorationConfirmed)
        XCTAssertNil(manager.failures[id])
        XCTAssertFalse(removed)
        XCTAssertEqual(manager.records[id]?.current.directory, directory)
        await manager.uninstall(id)
        XCTAssertTrue(removed)
        XCTAssertNil(manager.failures[id])
        XCTAssertNil(manager.records[id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: install.path))
    }

    func testLocationServiceFollowsOnlyCurrentMatchedApplicationEvidence() async throws {
        let (root, _) = try prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        let (manager, release) = try locationFixture(in: root)
        let id = release.manifest.id
        await manager.install(release, id: id, grants: [.connectionEvents])
        XCTAssertEqual(manager.records[id]?.grants, [.connectionEvents, .egress])
        XCTAssertTrue(manager.centerPermissions(release.manifest).isEmpty)
        await manager.start(id)
        XCTAssertTrue(manager.runningIDs.contains(id), "\(manager.failures)")
        let initial = try await manager.snapshot(id)
        XCTAssertEqual(initial.location?.followsApplication, false)
        XCTAssertTrue(initial.browserPlan?.bundleIdentifiers.contains("com.google.Chrome") == true)
        XCTAssertNil(initial.browserPlan?.command)
        XCTAssertEqual(initial.safariPlan?.bundleIdentifier, "com.apple.Safari")
        XCTAssertNil(initial.safariPlan?.fix)
        let reference = String(repeating: "a", count: 64)
        let selected = try await manager.configure(id, patch: ["applicationRefs": reference, "followsApplication": "true"],
                                                   revision: initial.revision)
        XCTAssertEqual(selected.location?.applicationRefs, [reference])
        XCTAssertNil(selected.location?.target)
        let ipv4 = PluginEgress(ip: "198.51.100.2", family: "IPv4", country: "JP", city: "Tokyo",
                                observedAt: Date().addingTimeInterval(-10), latitude: 35.6762,
                                longitude: 139.6503, countryCode: "JP")
        let ipv6 = PluginEgress(ip: "2001:db8::2", family: "IPv6", country: "NL", city: "Amsterdam",
                                observedAt: Date().addingTimeInterval(-5), countryCode: "NL")
        let nodeA = UUID(), nodeB = UUID(), nodeC = UUID()
        func event(_ type: PluginConnectionEventType, _ session: UUID, _ generation: UInt64, _ sequence: UInt64,
                   _ judgment: PluginApplicationRoute.Judgment, _ observations: [PluginEgress],
                   observationIds: [UUID]? = nil) -> PluginConnectionEvent {
            let disconnected = type == .connectionDisconnected
            let connection = PluginConnectionSnapshot(sessionId: session, generation: generation, sequence: sequence,
                connectionState: disconnected ? "disconnected" : "connected",
                routeScope: disconnected ? .unknown : .explicitProxyRoute, opaqueNodeId: nil,
                routePolicyRevision: generation, observedAt: .now, supportedFamilies: ["IPv4", "IPv6"],
                observations: observations)
            let route = PluginApplicationRoute(applicationRef: reference, captureMode: "applications", judgment: judgment,
                observationIds: observationIds ?? observations.map(\.id), sessionId: session, generation: generation,
                routePolicyRevision: generation)
            return PluginConnectionEvent(type: type, payload: connection, applicationRoute: route)
        }
        let first = event(.egressObserved, nodeA, 1, 1, .matched, [ipv4])
        // A manifest that doesn't declare egress cannot receive it through the new defaults.
        let limitedRoot = root.appendingPathComponent("limited")
        let (limited, limitedRelease) = try locationFixture(in: limitedRoot, permissions: [.connectionEvents])
        await limited.install(limitedRelease, id: id, grants: [])
        await limited.start(id)
        XCTAssertEqual(limited.records[id]?.grants, [.connectionEvents])
        do {
            _ = try await limited.deliver(first, id: id)
            XCTFail("Egress was delivered without permission")
        } catch let error as PluginFailure {
            XCTAssertEqual(error.code, .permissionDenied)
        }
        let sample = PluginRegionContext.Sample(id: UUID(), applicationRef: reference, countryCode: "KR",
                                                timeZone: "Asia/Seoul", latitude: 37.5, longitude: 127, observedAt: Date())
        let regions = PluginRegionContext(mainTimeZones: [ipv4.id: "Asia/Tokyo"], independent: [sample])
        let restricted = PluginConnectionEvent(type: .egressObserved,
            payload: event(.egressObserved, nodeA, 1, 1, .matched, []).payload, regionContext: regions)
        do {
            _ = try await limited.deliver(restricted, id: id)
            XCTFail("Independent region data was sent without egress permission")
        } catch let error as PluginFailure { XCTAssertEqual(error.code, .permissionDenied) }
        await limited.uninstall(id)
        let targetA = try await manager.deliver(first, id: id)
        XCTAssertEqual(targetA?.location?.target?.id, ipv4.id)
        XCTAssertEqual(targetA?.browserPlan?.command?.params["latitude"], 35.6762)
        XCTAssertEqual(targetA?.browserPlan?.command?.params["longitude"], 139.6503)
        XCTAssertEqual(targetA?.browserPlan?.command?.params["accuracy"], 10)
        XCTAssertEqual(targetA?.safariPlan?.fix?.accuracy, 10)
        XCTAssertTrue(targetA?.browserPlan?.command?.allowedToForward == true)
        XCTAssertEqual(targetA?.safariPlan?.fix?.latitude, targetA?.browserPlan?.command?.params["latitude"])
        XCTAssertEqual(targetA?.safariPlan?.fix?.longitude, targetA?.browserPlan?.command?.params["longitude"])
        XCTAssertEqual(targetA?.safariPlan?.fix?.expiresAt, targetA?.browserPlan?.expiresAt)
        let unmatched = try await manager.deliver(event(.routePolicyChanged, nodeB, 2, 2, .directByPolicy, [ipv4]), id: id)
        XCTAssertNil(unmatched?.location?.target)
        XCTAssertNil(unmatched?.browserPlan?.command)
        XCTAssertNil(unmatched?.safariPlan?.fix)
        let conflict = try await manager.deliver(event(.nodeSwitchCommitted, nodeC, 3, 3, .matched, [ipv4, ipv6]), id: id)
        XCTAssertEqual(conflict?.location?.targetStatus, .ambiguous)
        XCTAssertNil(conflict?.location?.target)
        XCTAssertNil(conflict?.browserPlan?.command)
        let targetC = try await manager.deliver(event(.egressObserved, nodeC, 3, 4, .matched, [ipv4, ipv6],
                                                     observationIds: [ipv6.id]), id: id)
        XCTAssertEqual(targetC?.location?.target?.id, ipv6.id)
        _ = try await manager.deliver(event(.connectionDisconnected, UUID(), 4, 5, .pendingCapture, []), id: id)
        do {
            _ = try await manager.deliver(event(.egressObserved, nodeC, 3, 6, .matched, [ipv6]), id: id)
            XCTFail("Late observation replaced the disconnected state")
        } catch let error as PluginFailure {
            XCTAssertEqual(error.code, .staleGeneration)
        }
        let disconnected = try await manager.snapshot(id)
        XCTAssertNil(disconnected.location?.target)
        XCTAssertNil(disconnected.browserPlan?.command)
        XCTAssertNil(disconnected.safariPlan?.fix)
        let main = PluginConnectionSnapshot(sessionId: UUID(), generation: 5, sequence: 7,
            connectionState: "connected", routeScope: .explicitProxyRoute, opaqueNodeId: UUID(), routePolicyRevision: 5,
            observedAt: Date(), supportedFamilies: ["IPv4"], observations: [ipv4])
        let route = PluginApplicationRoute(applicationRef: reference, captureMode: "applications", judgment: .matched,
            observationIds: [ipv4.id], sessionId: main.sessionId, generation: 5, routePolicyRevision: 5)
        let preview = try await manager.deliver(.init(type: .connectionEstablished, payload: main,
            applicationRoute: route, regionContext: regions), id: id)
        let plan = try XCTUnwrap(preview?.macPlan)
        XCTAssertEqual(plan.refreshNodeId, main.opaqueNodeId)
        XCTAssertEqual(plan.prompt, .confirm)
        XCTAssertEqual(plan.differences, [sample.id])
        XCTAssertFalse(plan.enabled)
        XCTAssertEqual(MacLocationTarget.validated(plan, connection: main, zones: [:])?.fix.latitude, ipv4.latitude)
        let expected = try XCTUnwrap(preview?.browserPlan?.fix)
        let on = try await manager.configure(id, patch: ["macLocation": "on", "macSession": main.sessionId.uuidString,
            "macSequence": "7"], revision: try XCTUnwrap(preview?.revision))
        XCTAssertEqual(on.macPlan?.enabled, true)
        XCTAssertNil(on.macPlan?.prompt)
        XCTAssertEqual(on.safariPlan?.fix, expected)
        XCTAssertEqual(on.browserPlan?.fix, expected)
        XCTAssertEqual(on.location?.validated(expected, connection: main), expected)
        let check = try await manager.evaluate(id, inputs: ["session":main.sessionId.uuidString,
            "kind":"location.check.v2","distance":"42","accuracy":"10"])
        XCTAssertEqual(check, "different")
        // Editing a browser while Mac location is active only stores the browser override.
        let running = try XCTUnwrap(manager.activeToken(id))
        await manager.changePermission(.browserTest, granted: true, id: id)
        XCTAssertTrue(manager.records[id]?.grants.contains(.browserTest) == true)
        let deferred = try await manager.configure(id,
            patch: ["fixedApps": "com.apple.Safari", "latitude": "35.68", "longitude": "139.69"], revision: on.revision)
        XCTAssertEqual(deferred.fixedBrowsers["com.apple.Safari"]?.latitude, 35.68)
        XCTAssertEqual(deferred.macPlan?.enabled, true)
        XCTAssertEqual(deferred.macPlan?.observationId, on.macPlan?.observationId)
        XCTAssertEqual(deferred.safariPlan?.fix, expected)
        XCTAssertEqual(deferred.browserPlan?.fixed["com.apple.Safari"]?.latitude, 35.68)
        await manager.changePermission(.browserTest, granted: false, id: id)
        XCTAssertEqual(manager.records[id]?.grants, [.connectionEvents, .egress])
        XCTAssertEqual(manager.activeToken(id), running)
        let afterToggle = try await manager.snapshot(id)
        XCTAssertEqual(afterToggle.macPlan?.enabled, true)
        XCTAssertEqual(afterToggle.macPlan?.observationId, on.macPlan?.observationId)
        XCTAssertEqual(afterToggle.fixedBrowsers, deferred.fixedBrowsers)
        XCTAssertEqual(afterToggle.revision, deferred.revision)
        await manager.changePermission(.browserTest, granted: true, id: id)
        do {
            _ = try await manager.configure(id,
                patch: ["fixedApps": "mac", "latitude": "35.68", "longitude": "139.69"], revision: deferred.revision)
            XCTFail("The plugin accepted a new source before Mac location was disabled")
        } catch let error as PluginFailure {
            XCTAssertEqual(error.code, .invalidArgument)
        }
        let off = try await manager.configure(id, patch: ["macLocation": "off"], revision: deferred.revision)
        XCTAssertEqual(off.macPlan?.enabled, false)
        XCTAssertEqual(off.fixedBrowsers["com.apple.Safari"]?.longitude, 139.69)
        XCTAssertEqual(off.location?.applicationRefs, [reference])
        XCTAssertEqual(off.safariPlan?.fix?.longitude, ipv4.longitude)
        XCTAssertEqual(off.browserPlan?.command?.params["latitude"], ipv4.latitude)
        let offline = PluginConnectionSnapshot(sessionId: UUID(), generation: 6, sequence: 8,
            connectionState: "disconnected", routeScope: .unknown, opaqueNodeId: nil, routePolicyRevision: 6,
            observedAt: .now, supportedFamilies: [], observations: [])
        _ = try await manager.deliver(.init(type: .connectionDisconnected, payload: offline,
            regionContext: .init(mainTimeZones: [:], independent: [])), id: id)
        let fixed = try await manager.configure(id, patch: ["fixedApps":"com.apple.Safari", "latitude":"0", "longitude":"12"],
                                                revision: off.revision)
        XCTAssertEqual(fixed.fixedBrowsers["com.apple.Safari"]?.longitude, 12)
        XCTAssertNil(fixed.location?.target)
        let manual = try await manager.configure(id, patch: ["fixedApps":"mac", "latitude":"0", "longitude":"12"],
                                                 revision: fixed.revision)
        let fixedPlan = try XCTUnwrap(manual.macPlan)
        XCTAssertNil(MacLocationTarget.validated(fixedPlan, connection: offline, zones: [:]))
        let approved = FixedLocationPosition(latitude: "0", longitude: "12")
        XCTAssertTrue(MacLocationTarget.validated(fixedPlan, connection: offline, zones: [:], approved: approved)?.isFixed == true)
        XCTAssertNil(MacLocationTarget.validated(fixedPlan, connection: offline, zones: [:],
            approved: FixedLocationPosition(latitude: "1", longitude: "12")))
        await manager.stop(id)
        await manager.start(id)
        let relaunched = try await manager.snapshot(id)
        XCTAssertEqual(relaunched.fixedBrowsers["com.apple.Safari"]?.longitude, 12)
        XCTAssertEqual(relaunched.location?.applicationRefs, [reference])
        XCTAssertNil(relaunched.location?.target)
        // Moving an application in the list and removing it each require a full-list acknowledgement.
        let second = String(repeating: "b", count: 64)
        let third = String(repeating: "c", count: 64)
        let list = LocationFollowSelection(references: [reference, second, third], enabled: true)
        XCTAssertFalse(list.matches(relaunched.location))
        let all = try await manager.configure(id, patch: list.patch, revision: relaunched.revision)
        XCTAssertTrue(list.matches(all.location))
        let remaining = LocationFollowSelection(references: [reference, third], enabled: true)
        let same = try await manager.configure(id, patch: remaining.patch, revision: all.revision)
        XCTAssertTrue(remaining.matches(same.location))
        let promoted = LocationFollowSelection(references: [third], enabled: true)
        XCTAssertFalse(promoted.matches(same.location))
        let changed = try await manager.configure(id, patch: promoted.patch, revision: same.revision)
        XCTAssertTrue(promoted.matches(changed.location))
        XCTAssertEqual(changed.location?.applicationRefs, [third])
        XCTAssertEqual(changed.location?.followsApplication, true)
        let empty = LocationFollowSelection(references: [], enabled: true)
        let cleared = try await manager.configure(id, patch: empty.patch, revision: changed.revision)
        XCTAssertTrue(empty.matches(cleared.location))
        XCTAssertEqual(cleared.location?.applicationRefs, [])
        XCTAssertEqual(cleared.location?.followsApplication, false)
        await manager.uninstall(id)
        XCTAssertNil(manager.records[id])
    }

    func testDiscoversAndInstallsStandaloneDevelopmentPackage() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["HOPWORLD_LOCATION_PACKAGE"],
              let encodedKey = environment["HOPWORLD_LOCATION_TEST_PUBLIC_KEY"],
              let key = Data(base64Encoded: encodedKey) else {
            throw XCTSkip("Provide a development package and its printed public key to test real release assets.")
        }
        let (root, _) = try prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        let package = URL(fileURLWithPath: path, isDirectory: true)
        let metadata = try Data(contentsOf: package.appendingPathComponent("manifest.json"))
        let manifest = try JSONDecoder().decode(PluginManifest.self, from: metadata)
        let entry = PluginCatalogEntry(id: "com.hopworld.location", name: "HopWorld-Location",
                                       repository: "Fixture/location", publisher: "HopWorld", team: "DEVELOPMNT",
                                       keys: [manifest.signingKeyID: key], allowedUIRoutes: ["location.overview"],
                                       allowedPermissions: [.connectionEvents, .egress, .browserTest],
                                       defaultPermissions: [.connectionEvents, .egress], managedPermissions: [.browserTest],
                                       hostCapabilities: ["routes.regions.v2", "location.execution.v2"])
        let tag = "v" + manifest.version.rawValue
        let assets = try FileManager.default.contentsOfDirectory(atPath: package.path).map { name in
            let url = URL(string: "https://github.com/\(entry.repository)/releases/download/\(tag)/\(name)")!
            return PluginReleaseSource.Candidate.Asset(name: name, browser_download_url: url)
        }
        var releaseSource = source()
        releaseSource.fetch = { _ in [.init(tag_name: tag, draft: false, prerelease: false, assets: assets)] }
        releaseSource.download = { url, destination, _, progress in
            try FileManager.default.copyItem(at: package.appendingPathComponent(url.lastPathComponent), to: destination)
            progress(1)
        }
        let manager = PluginManager(root: root.appendingPathComponent("host"), catalog: [entry], source: releaseSource)
        await manager.refresh()
        let release = try XCTUnwrap(manager.cache[entry.id]?.release)
        _ = try XCTUnwrap(manager.cache[entry.id]?.checkedAt)
        await manager.install(release, id: entry.id, grants: [])
        XCTAssertTrue(manager.isInstalled(entry.id), "\(manager.failures)")
        XCTAssertEqual(manager.records[entry.id]?.grants, [.connectionEvents, .egress])
        XCTAssertFalse(manager.runningIDs.contains(entry.id))
        await manager.uninstall(entry.id)
        XCTAssertFalse(manager.isInstalled(entry.id))

        let local = try manager.inspectLocalPackage(package, id: entry.id)
        XCTAssertTrue(local.manifest.capabilities.contains(PluginMacLocationPlan.capability))
        await manager.install(local, id: entry.id, grants: [], localPackage: package)
        XCTAssertEqual(manager.records[entry.id]?.grants, [.connectionEvents, .egress])
        XCTAssertEqual(manager.records[entry.id]?.current.manifest, manifest, "\(manager.failures)")
        XCTAssertFalse(manager.runningIDs.contains(entry.id))
        await manager.uninstall(entry.id)
        XCTAssertFalse(manager.isInstalled(entry.id))

        XCTAssertEqual(manifest.version.rawValue, "2.0.0")
        XCTAssertEqual(manifest.minimumHostVersion.rawValue, "3.0.0")
        var withoutRoutes = entry
        withoutRoutes.hostCapabilities = []
        XCTAssertThrowsError(try releaseSource.inspectLocalPackage(package, entry: withoutRoutes)) {
            XCTAssertEqual(($0 as? PluginFailure)?.code, .missingCapability)
        }
        XCTAssertThrowsError(try PluginReleaseSource(hostVersion: PluginVersion("2.1.1")!)
            .inspectLocalPackage(package, entry: entry)) {
            XCTAssertEqual(($0 as? PluginFailure)?.code, .hostTooOld)
        }

        // Changing an asset after the preview must abort before the service is launched.
        let altered = root.appendingPathComponent("altered", isDirectory: true)
        try FileManager.default.copyItem(at: package, to: altered)
        let inspected = try manager.inspectLocalPackage(altered, id: entry.id)
        try Data("altered".utf8).write(to: altered.appendingPathComponent("licenses.txt"), options: .atomic)
        await manager.install(inspected, id: entry.id, grants: [], localPackage: altered)
        XCTAssertEqual(manager.failures[entry.id]?.code, .signatureInvalid)
        XCTAssertFalse(manager.isInstalled(entry.id))
    }

    func testVerificationWithoutTeamAcceptsSignedAssets() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try PluginReleaseSource.makeDirectory(root)
        defer { try? FileManager.default.removeItem(at: root) }
        let names = [PluginReleaseSource.serviceName, "licenses.txt", "sbom.spdx.json"]
        let service = root.appendingPathComponent(names[0])
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/echo"), to: service)
        try Data("license".utf8).write(to: root.appendingPathComponent(names[1]))
        try Data("{}".utf8).write(to: root.appendingPathComponent(names[2]))
        let digests = try Dictionary(uniqueKeysWithValues: names.map { name in
            let data = try Data(contentsOf: root.appendingPathComponent(name))
            return (name, SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
        })
        let manifest = try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "id": ids[0], "name": ids[0], "version": "1.0.0", "apiMajor": 1, "apiMinor": 0,
            "platforms": [["os": "macos", "architectures": [PluginReleaseSource.architecture], "minOS": "13.0"]],
            "permissions": [String](), "capabilities": [String](), "uiRoutes": [String](),
            "entrypoint": "service", "publisher": "HopWorld", "releaseChannel": "stable",
            "minimumHostVersion": "2.1.0", "maximumTestedHostVersion": "2.1.0",
            "signingKeyID": "fixture", "appleTeamID": "DEVELOPMNT", "assetSHA256": digests
        ], options: [.sortedKeys])
        try manifest.write(to: root.appendingPathComponent("manifest.json"))
        try key.signature(for: manifest).write(to: root.appendingPathComponent("manifest.ed25519"))
        let entry = PluginCatalogEntry(id: ids[0], name: ids[0], repository: "Fixture/location", publisher: "HopWorld",
                                       team: "", keys: ["fixture": key.publicKey.rawRepresentation],
                                       allowedUIRoutes: [], allowedPermissions: [])
        let source = PluginReleaseSource(hostVersion: version)
        let verified = try await source.verifyFiles(in: root, entry: entry, checkNotary: true)
        XCTAssertEqual(verified.version.rawValue, "1.0.0")

        let strict = PluginCatalogEntry(id: ids[0], name: ids[0], repository: "Fixture/location", publisher: "HopWorld",
                                        team: "AA12345678", keys: entry.keys, allowedUIRoutes: [], allowedPermissions: [])
        do {
            _ = try await source.verifyFiles(in: root, entry: strict, checkNotary: true)
            XCTFail("配置了 Team ID 时，清单里的团队必须与主程序一致")
        } catch let error as PluginFailure {
            XCTAssertEqual(error.code, .signatureInvalid)
        }
    }

    private var catalog: [PluginCatalogEntry] {
        ids.map {
            PluginCatalogEntry(id: $0, name: $0, repository: "Fixture/\($0)", publisher: "fixture", team: team,
                               keys: ["fixture": key.publicKey.rawRepresentation], allowedUIRoutes: [],
                               allowedPermissions: [.connectionEvents, .egress])
        }
    }

    private func prepare() throws -> (URL, URL) {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["HOPWORLD_PLUGIN_FIXTURE"] ?? environment["TEST_RUNNER_HOPWORLD_PLUGIN_FIXTURE"],
              FileManager.default.isExecutableFile(atPath: path) else {
            throw XCTSkip("Run Scripts/Tests/test_plugins.sh to build and supply the independent test service.")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try PluginReleaseSource.makeDirectory(root)
        return (root, URL(fileURLWithPath: path))
    }

    private func source(offline: URL? = nil) -> PluginReleaseSource {
        var source = PluginReleaseSource(hostVersion: version)
        source.validateCode = { executable, _, _ in
            let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/codesign"),
                                                    arguments: ["--verify", "--strict", executable.path], timeout: 5)
            guard result.status == 0 else { throw PluginFailure(.signatureInvalid) }
        }
        source.fetch = { _ in
            if let offline, FileManager.default.fileExists(atPath: offline.path) {
                throw URLError(.notConnectedToInternet)
            }
            return []
        }
        source.download = { url, destination, _, progress in
            let root = Self.fixturesRoot(from: destination)
            try FileManager.default.copyItem(at: Self.local(url, under: root), to: destination)
            progress(1)
        }
        return source
    }

    private nonisolated static func fixturesRoot(from destination: URL) -> URL {
        var url = destination.deletingLastPathComponent()
        while url.pathComponents.count > 1 {
            if url.lastPathComponent == "host" { return url.deletingLastPathComponent() }
            url.deleteLastPathComponent()
        }
        return url
    }

    private func local(_ asset: URL, under root: URL) -> URL { Self.local(asset, under: root) }

    private nonisolated static func local(_ asset: URL, under root: URL) -> URL {
        root.appendingPathComponent("fixtures", isDirectory: true).appendingPathComponent(String(asset.path.dropFirst()))
    }

    private func fixture(id: String, version: String, root: URL, binary: URL, entry: PluginCatalogEntry? = nil,
                         capabilities: [String] = ["fixture.config"], uiRoutes: [String] = [],
                         requiredHost: [String] = [], revoked: [String] = [],
                         permissions: [PluginPermission] = [.connectionEvents]) throws -> PluginRelease {
        let tag = "v" + version
        let entries = try XCTUnwrap(entry ?? catalog.first { $0.id == id })
        let names = [PluginReleaseSource.serviceName, "licenses.txt", "sbom.spdx.json"]
        let assets = Dictionary(uniqueKeysWithValues: (names + ["manifest.json", "manifest.ed25519"]).map {
            ($0, URL(string: "https://github.com/\(entries.repository)/releases/download/\(tag)/\($0)")!)
        })
        let service = local(try XCTUnwrap(assets[names[0]]), under: root)
        try PluginReleaseSource.makeDirectory(service.deletingLastPathComponent())
        try FileManager.default.copyItem(at: binary, to: service)
        try Data("fixture license".utf8).write(to: local(assets[names[1]]!, under: root))
        try Data("{}".utf8).write(to: local(assets[names[2]]!, under: root))
        let digests = try Dictionary(uniqueKeysWithValues: names.map { name in
            let data = try Data(contentsOf: local(assets[name]!, under: root))
            return (name, SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
        })
        let manifest = try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "id": id, "name": id, "version": version, "apiMajor": 1, "apiMinor": 0,
            "platforms": [["os": "macos", "architectures": [PluginReleaseSource.architecture], "minOS": "13.0"]],
            "permissions": permissions.map(\.rawValue), "capabilities": capabilities,
            "requiredHostCapabilities": requiredHost, "revokedVersions": revoked, "uiRoutes": uiRoutes, "entrypoint": "service", "publisher": "fixture", "releaseChannel": "stable",
            "minimumHostVersion": "2.1.0", "maximumTestedHostVersion": "2.1.0",
            "signingKeyID": "fixture", "appleTeamID": team, "assetSHA256": digests
        ], options: [.sortedKeys])
        try manifest.write(to: local(assets["manifest.json"]!, under: root))
        try key.signature(for: manifest).write(to: local(assets["manifest.ed25519"]!, under: root))
        return PluginRelease(manifest: try JSONDecoder().decode(PluginManifest.self, from: manifest), tag: tag, assets: assets)
    }
}

private actor ReleaseCheckGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false

    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}
