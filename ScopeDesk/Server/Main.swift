import Foundation

@main
enum ScopeServerMain {
    static var usage: String {
        """
        scopedesk-mcp [--root PATH] [--shared] [--cache] [--mirror-text] [--language system|en|zh-Hans]
          \(L("Standard I/O MCP server. Defaults to synthetic signals only."))
          --root PATH    \(L("Read waveforms directly inside this directory."))
          --shared       \(L("Read the last snapshot published from ScopeDesk."))
          --cache        \(L("Read verified PXIeHost FIFO/DMA caches. Never trigger hardware."))
          --mirror-text  \(L("Also send large results in full to text-only clients."))
          --language     \(L("Language for tool descriptions and messages. Default is system."))
        """
    }

    static func main() {
        do {
            var root: URL?
            var flags = Set<String>()
            var args = CommandLine.arguments.dropFirst().makeIterator()
            while let flag = args.next() {
                guard flags.insert(flag).inserted else { throw ScopeError(usage) }
                switch flag {
                case "--help", "-h": break
                case "--language":
                    guard let value = args.next(), let language = ScopeLanguage(rawValue: value) else {
                        throw ScopeError(usage)
                    }
                    ScopeStrings.shared.language = language
                case "--cache", "--shared", "--mirror-text": break
                case "--root":
                    guard let path = args.next(), !path.isEmpty, !path.hasPrefix("--") else { throw ScopeError(usage) }
                    root = URL(fileURLWithPath: path, isDirectory: true)
                default: throw ScopeError(usage)
                }
            }
            if !flags.isDisjoint(with: ["--help", "-h"]) { print(usage); return }
            let tools = try ScopeTools(root: root, sharedURL: flags.contains("--shared") ? ScopeSnapshot.sharedURL : nil,
                                       cache: flags.contains("--cache"))
            try MCPServer(tools: tools.descriptors, mirrorText: flags.contains("--mirror-text"), call: tools.call).run()
        } catch {
            FileHandle.standardError.write(Data(("scopedesk-mcp: " + error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }
}
