import Foundation

/// Generate text only. The operator decides where to install it.
enum DeskLaunchConfig: CaseIterable {
    case codex, json

    func text(server: URL, language: ScopeLanguage = .system) throws -> String {
        guard server.isFileURL, !server.path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw ScopeError(L("Invalid MCP executable path."))
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let args = ["--shared"] + (language == .system ? [] : ["--language", language.rawValue])
        let result: String
        switch self {
        case .codex:
            // Basic TOML strings share JSON's escapes for quotes and backslashes.
            let quoted = String(decoding: try encoder.encode(server.path), as: UTF8.self)
            let arguments = try args.map { String(decoding: try encoder.encode($0), as: UTF8.self) }
            result = """
            [mcp_servers.scopedesk]
            command = \(quoted)
            args = [\(arguments.joined(separator: ", "))]
            """
        case .json:
            struct Entry: Encodable {
                let command: String
                let args: [String]
            }
            let config = ["mcpServers": ["scopedesk": Entry(command: server.path, args: args)]]
            result = String(decoding: try encoder.encode(config), as: UTF8.self)
        }
        return result + "\n"
    }
}
