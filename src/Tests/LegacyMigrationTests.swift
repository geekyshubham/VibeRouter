import XCTest
@testable import CLIProxyMenuBar

final class LegacyMigrationTests: XCTestCase {
    private func withScratch(_ body: (UserDefaults, URL) throws -> Void) throws {
        let name = "viberouter-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("VibeProxy"), withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: folder)
        }
        try body(defaults, folder)
    }

    private func write(_ text: String, _ folder: URL, _ path: String) throws {
        let url = folder.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func read(_ folder: URL, _ path: String) -> String {
        (try? String(contentsOf: folder.appendingPathComponent(path), encoding: .utf8)) ?? ""
    }

    func testImportsOnceIntoEmptyPlaces() throws {
        try withScratch { defaults, folder in
            defaults.set(9, forKey: "ultra.usageRefreshMinutes")
            try write("old history", folder, "VibeProxy/usage-daily.json")
            let old: [String: Any] = [
                "ultra.usageRefreshMinutes": 4, "ultra.appearanceMode": "dark",
                "enabledProviders": ["codex": false], "NSWindow Frame": "ignored",
            ]
            LegacyMigration.run(defaults: defaults, legacyPreferences: old, supportFolder: folder)
            XCTAssertEqual(defaults.integer(forKey: "ultra.usageRefreshMinutes"), 9)
            XCTAssertEqual(defaults.string(forKey: "ultra.appearanceMode") ?? "", "dark")
            XCTAssertEqual((defaults.dictionary(forKey: "enabledProviders") as? [String: Bool] ?? [:])["codex"] ?? true, false)
            XCTAssertNil(defaults.object(forKey: "NSWindow Frame"))
            XCTAssertEqual(read(folder, "VibeRouter/usage-daily.json"), "old history")
            XCTAssertEqual(read(folder, "VibeProxy/usage-daily.json"), "old history")

            // A setting the user resets later must not come back.
            defaults.removeObject(forKey: "ultra.appearanceMode")
            LegacyMigration.run(defaults: defaults, legacyPreferences: old, supportFolder: folder)
            XCTAssertNil(defaults.object(forKey: "ultra.appearanceMode"))
        }
    }

    func testExistingHistoryIsNeverReplaced() throws {
        try withScratch { defaults, folder in
            try write("old history", folder, "VibeProxy/usage-daily.json")
            try write("new history", folder, "VibeRouter/usage-daily.json")
            LegacyMigration.run(defaults: defaults, legacyPreferences: nil, supportFolder: folder)
            XCTAssertEqual(read(folder, "VibeRouter/usage-daily.json"), "new history")
        }
    }

    func testFailedCopyIsRetried() throws {
        try withScratch { defaults, folder in
            try write("old history", folder, "VibeProxy/usage-daily.json")
            // A file where the folder should be makes the copy fail.
            try write("", folder, "VibeRouter")
            LegacyMigration.run(defaults: defaults, legacyPreferences: nil, supportFolder: folder)
            try FileManager.default.removeItem(at: folder.appendingPathComponent("VibeRouter"))
            LegacyMigration.run(defaults: defaults, legacyPreferences: nil, supportFolder: folder)
            XCTAssertEqual(read(folder, "VibeRouter/usage-daily.json"), "old history")
        }
    }
}
