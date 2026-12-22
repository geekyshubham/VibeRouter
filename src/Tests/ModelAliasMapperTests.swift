import XCTest
@testable import CLIProxyMenuBar

final class ModelAliasMapperTests: XCTestCase {
    func testKnownCopilotAliases() {
        XCTAssertEqual(ModelAliasMapper.canonicalModel(for: "ghcp-op-46"), "claude-opus-4.6")
        XCTAssertEqual(ModelAliasMapper.canonicalModel(for: "ghcp-son-46"), "claude-sonnet-4.6")
        XCTAssertEqual(ModelAliasMapper.canonicalModel(for: "ghcp-haik-45"), "claude-haiku-4.5")
        XCTAssertNil(ModelAliasMapper.canonicalModel(for: "gpt-5.3-codex"))
    }
}
