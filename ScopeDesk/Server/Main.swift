import Foundation

@main
enum ScopeServerMain {
    static let usage = """
    scopedesk-mcp [--root PATH] [--shared] [--cache] [--mirror-text]
      stdio MCP server. Defaults to synthetic signals only.
      --root PATH    Read waveforms directly inside this directory.
      --shared       Read the last snapshot published from ScopeDesk.
      --cache        Read verified PXIeHost FIFO/DMA caches. Never trigger hardware.
      --mirror-text  Also send large results in full to text-only clients.
    """

    static func main() {
        do {
            var root: URL?
            var flags = Set<String>()
            var args = CommandLine.arguments.dropFirst().makeIterator()
            while let flag = args.next() {
                guard flags.insert(flag).inserted else { throw ScopeError(usage) }
                switch flag {
                case "--help", "-h": print(usage); return
                case "--cache", "--shared", "--mirror-text": break
                case "--root":
                    guard let path = args.next(), !path.isEmpty, !path.hasPrefix("--") else { throw ScopeError(usage) }
                    root = URL(fileURLWithPath: path, isDirectory: true)
                default: throw ScopeError(usage)
                }
            }
            let tools = try ScopeTools(root: root, sharedURL: flags.contains("--shared") ? ScopeSnapshot.sharedURL : nil,
                                       cache: flags.contains("--cache"))
            try MCPServer(tools: tools.descriptors, mirrorText: flags.contains("--mirror-text"), call: tools.call).run()
        } catch {
            FileHandle.standardError.write(Data(("scopedesk-mcp: " + error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }
}
