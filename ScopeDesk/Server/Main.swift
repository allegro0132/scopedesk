import Foundation

@main
enum ScopeServerMain {
    static var usage: String {
        """
        scopedesk-mcp [--root PATH] [--shared] [--cache] [--mirror-text]
          \(L("Standard I/O MCP server. Defaults to synthetic signals only."))
          --root PATH    \(L("Read waveforms directly inside this directory."))
          --shared       \(L("Read the last snapshot published from ScopeDesk."))
          --cache        \(L("Read verified PXIeHost FIFO/DMA caches. Never trigger hardware."))
          --mirror-text  \(L("Also send large results in full to text-only clients."))
        """
    }

    static func main() {
        ScopeStrings.shared.language = .english
        do {
            var root: URL?
            var flags = Set<String>()
            var args = CommandLine.arguments.dropFirst().makeIterator()
            while let flag = args.next() {
                guard flags.insert(flag).inserted else { throw ScopeError(usage) }
                switch flag {
                case "--help", "-h": break
                case "--language":
                    // Older desktop exports included a language flag. Keep those configs usable.
                    guard let value = args.next(), ScopeLanguage(rawValue: value) != nil else {
                        throw ScopeError(usage)
                    }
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
            FileHandle.standardError.write(Data(("scopedesk-mcp: " + error.scopeDescription + "\n").utf8))
            exit(1)
        }
    }
}
