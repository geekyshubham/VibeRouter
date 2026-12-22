import Foundation

enum ModelAliasMapper {
    private static let aliases: [String: String] = [
        "ghcp-op-46": "claude-opus-4.6",
        "ghcp-son-46": "claude-sonnet-4.6",
        "ghcp-haik-45": "claude-haiku-4.5"
    ]

    static func canonicalModel(for model: String) -> String? { aliases[model] }
}
