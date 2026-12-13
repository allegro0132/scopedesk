import Foundation

@main
struct SnapshotTests {
    static func main() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        let url = dir.appendingPathComponent("frame.scope")
        let tools = try ScopeTools(sharedURL: url)
        func open(_ previous: String? = nil) throws -> JSONObject {
            var args: JSONObject = ["source": "shared"]
            args["ifChanged"] = previous
            return try tools.call("scope_open", args)
        }
        do { _ = try open(); fatalError("unpublished snapshot") } catch is ScopeError {}
        let frame = try ScopeFrame.simulate(first: 73)
        try ScopeSnapshot.write(frame, to: url)
        let permissions = try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        precondition(permissions == 0o600)
        let copy = try ScopeSnapshot.read(url)
        let handle = try open()
        let revision = handle["revision"] as! String
        let same = try open(revision)
        precondition(same["unchanged"] as? Bool == true && same["frameId"] == nil)
        let inventory = try tools.call("scope_list", [:])
        precondition(inventory["revision"] as? String == revision && (inventory["frames"] as? [JSONObject])?.count == 1)
        precondition(copy.values == frame.values && copy.channels == frame.channels && copy.first == 73)
        precondition(copy.intervalS == frame.intervalS && copy.startS == frame.startS)
        precondition(copy.metadata.details["snapshotSHA256"]?.count == 64)
        let section = try ScopeFrame.open(url, first: 25, limit: 13)
        precondition(section.first == 98 && section.count == 13 && section.time(0) == frame.time(25))
        let derivative = try section.math(.derivative, on: "A0", range: 1..<13)
        try ScopeSnapshot.write(derivative, to: url)
        let again = try ScopeSnapshot.read(url)
        let updated = try open(revision)
        precondition(updated["revision"] as? String != revision && updated["unit"] as? String == "V/s")
        let old = try tools.call("scope_measure", ["frameId": handle["frameId"]!, "fields": ["rms"]])
        precondition(old["unit"] as? String == "V" && old["count"] as? Int == frame.count)
        precondition(again.unit == "V/s" && again.values == derivative.values && again.first == 99)
        let raw = try ScopeFrame(channels: ["DMA"], values: ["DMA": [0, 1, 65535]], unit: "word",
                                 startS: nil, intervalS: nil, source: "test", metadata:
                                    .init(format: "dma", origin: "test", totalSamples: 3))
        try ScopeSnapshot.write(raw, to: url)
        let imported = try ScopeSnapshot.read(url)
        precondition(imported.values == raw.values && imported.intervalS == nil)
        do { _ = try raw.math(.integral, on: "DMA", range: 0..<3); fatalError() } catch is ScopeError {}
        let original = try Data(contentsOf: url)
        var changed = original
        changed[original.count - 33] ^= 1
        for data in [changed, Data(original.dropLast()), original + Data([0]), Data(repeating: 255, count: 16)] {
            try data.write(to: url)
            do { _ = try ScopeSnapshot.read(url); fatalError("corrupted snapshot") } catch {}
        }
        if CommandLine.arguments.count == 2 {
            try ScopeSnapshot.write(frame, to: URL(fileURLWithPath: CommandLine.arguments[1]))
        }
        print("Atomic snapshots, SHA-256, math units, paging and index-only records passed")
    }
}
