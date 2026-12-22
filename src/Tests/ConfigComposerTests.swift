import XCTest
@testable import CLIProxyMenuBar

final class ConfigComposerTests: XCTestCase {
    func testOwnAccessKeysAreAddedOnceNextToTheUsersKeys() {
        let result = ConfigComposer.settingAccessKeys(in: ["api-keys": ["user-key", "local-key"]], own: ["local-key", "viberouter"])
        XCTAssertEqual(Set(ConfigComposer.stringArray(result["api-keys"])), ["user-key", "local-key", "viberouter"])
        XCTAssertEqual(ConfigComposer.stringArray(result["api-keys"]).count, 3)
    }

    func testTheOldSharedKeyIsDroppedOnceItIsTurnedOff() {
        let result = ConfigComposer.settingAccessKeys(in: ["api-keys": ["viberouter", "user-key"]], own: ["local-key"])
        XCTAssertEqual(result["api-keys"] as? [String], ["local-key", "user-key"])
    }

    func testKiroBridgeIsFoundByAddressAndUsesTheLocalKey() throws {
        let user: [String: Any] = ["api-key": "sk-user", "base-url": "https://api.example.com"]
        let old: [String: Any] = ["api-key": "earlier-key", "base-url": "http://127.0.0.1:8317", "models": [["name": "kiro/auto", "alias": "kiro/auto"]]]
        let result = ConfigComposer.settingKiroBridge(in: ["claude-api-key": [user, old]], modelIDs: ["kiro/auto"], proxyPort: 9317, apiKey: "local-key")
        let entries = ConfigComposer.stringKeyedDictionaryArray(result["claude-api-key"])
        XCTAssertEqual(entries.map { $0["api-key"] as? String }, ["sk-user", "local-key"])
        XCTAssertEqual(entries.last?["base-url"] as? String, "http://127.0.0.1:9317")
    }

    func testClientPortFallsBackWhenItCannotBeUsed() {
        for (stored, used) in [(0, 8317), (9000, 9000), (8318, 8317), (80, 8317), (70_000, 8317)] {
            XCTAssertEqual(ProxyPorts.usable(stored), used)
        }
    }

    func testWhoeverCreatesTheKeyKeepsAnUpgradedInstallWorking() throws {
        for (isUpgrade, accepts) in [(true, true), (false, false)] {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try PrivateFile.makeFolder(folder)
            defer { try? FileManager.default.removeItem(at: folder) }
            if isUpgrade { try PrivateFile.write(Data("port: 8318\n".utf8), to: folder.appendingPathComponent("merged-config.yaml")) }
            let key = LocalAPIKey.load(in: folder), marker = folder.appendingPathComponent(".accept-shared-key")
            XCTAssertEqual(FileManager.default.fileExists(atPath: marker.path), accepts)
            // The user turned it off: reading the key again must not turn it back on.
            try? FileManager.default.removeItem(at: marker)
            XCTAssertEqual(LocalAPIKey.load(in: folder), key)
            XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        }
    }

    func testTheSharedKeyDecisionDoesNotDependOnTheKeyFile() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try PrivateFile.makeFolder(folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        let keyFile = folder.appendingPathComponent("local-api-key.txt"), marker = folder.appendingPathComponent(".accept-shared-key")
        try PrivateFile.write(Data("port: 8318\n".utf8), to: folder.appendingPathComponent("merged-config.yaml"))
        // A key file that was already there must not make an upgraded install look new.
        let key = "vr-" + String(repeating: "a", count: 64)
        try PrivateFile.write(Data(key.utf8), to: keyFile)
        XCTAssertEqual(LocalAPIKey.load(in: folder), key)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        // Replacing the key after turning the shared one off must not turn it back on.
        try FileManager.default.removeItem(at: marker)
        try FileManager.default.removeItem(at: keyFile)
        XCTAssertNotEqual(LocalAPIKey.load(in: folder), key)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testTurningOffTheSharedKeyRegeneratesTheConfig() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try PrivateFile.makeFolder(folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        try PrivateFile.write(Data(), to: folder.appendingPathComponent(".accept-shared-key"))
        let before = ConfigInputFingerprint.compute(in: folder)
        try FileManager.default.removeItem(at: folder.appendingPathComponent(".accept-shared-key"))
        XCTAssertNotEqual(ConfigInputFingerprint.compute(in: folder), before)
    }

    func testPrivateFilesAreClosedToOthersFromTheStart() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("secret.yaml")
        try PrivateFile.makeFolder(folder)
        try PrivateFile.write(Data("one".utf8), to: file)
        try PrivateFile.write(Data("two".utf8), to: file)
        let mode = { (url: URL) in try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int }
        XCTAssertEqual(try mode(file), 0o600)
        XCTAssertEqual(try mode(folder), 0o700)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "two")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["secret.yaml"])
    }
}
