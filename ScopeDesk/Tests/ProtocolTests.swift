import Foundation
import Darwin

/// Exercise the actual stdio transport, including a client that keeps stdin open
/// while waiting for a reply. Each child hosts one small deterministic tool.
@main
enum ProtocolTests {
    typealias Object = MCPServer.Object

    static func serve(mirror: Bool) throws {
        let tool: Object = [
            "name": "test", "title": "Echo", "description": "Protocol test",
            "annotations": ["readOnlyHint": true],
            "inputSchema": ["type": "object"], "outputSchema": ["type": "object"]
        ]
        var calls = 0
        try MCPServer(tools: [tool], mirrorText: mirror) { _, arguments in
            calls += 1
            switch arguments["mode"] as? String {
            case "bad": throw ScopeError("Bad input")
            case "unexpected": throw POSIXError(.EIO)
            case "invalid": return ["v": Double.nan]
            case "excessive": return ["v": String(repeating: "x", count: 1_048_576)]
            case "samples":
                return ["frameId": "f1", "first": 0, "count": 1024, "channels": ["A0", "B1"],
                        "samples": Array(0..<1024)]
            default: return ["args": arguments, "calls": calls]
            }
        }.run()
    }

    final class Client {
        private let process = Process()
        private let input = Pipe()
        private let output = Pipe()
        private var buffer = Data()
        private var id = 0

        init(mirror: Bool = false) throws {
            process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            process.arguments = [mirror ? "--mirror" : "--serve"]
            process.standardInput = input
            process.standardOutput = output
            try process.run()
        }
        deinit { if process.isRunning { process.terminate() } }

        func send(_ line: String, suffix: String = "\n") throws {
            try input.fileHandleForWriting.write(contentsOf: Data((line + suffix).utf8))
        }

        func read() throws -> Any {
            let source = output.fileHandleForReading
            while buffer.firstIndex(of: 10) == nil {
                var descriptor = pollfd(fd: source.fileDescriptor, events: Int16(POLLIN), revents: 0)
                precondition(poll(&descriptor, 1, 5000) > 0, "No reply while stdin is open")
                let next = source.availableData
                precondition(!next.isEmpty, "Unexpected EOF")
                buffer.append(next)
            }
            let end = buffer.firstIndex(of: 10)!
            defer { buffer.removeSubrange(...end) }
            return try JSONSerialization.jsonObject(with: buffer[..<end])
        }

        func request(_ method: String, _ params: Any = Object()) throws -> Object {
            id += 1
            let request: Object = ["jsonrpc": "2.0", "method": method, "id": id, "params": params]
            var line = try JSONSerialization.data(withJSONObject: request)
            line.append(10)
            try input.fileHandleForWriting.write(contentsOf: line)
            let response = try read() as! Object
            precondition(response["jsonrpc"] as? String == "2.0" && response["id"] as? Int == id)
            return response
        }

        func start(_ version: String, expected: String? = nil) throws {
            let response = try request("initialize", ["protocolVersion": version, "capabilities": Object(),
                                                      "clientInfo": ["name": "test", "version": "1"]])
            let result = response["result"] as! Object
            precondition(result["protocolVersion"] as? String == (expected ?? version))
            precondition((result["capabilities"] as! Object)["tools"] != nil)
            precondition(result["serverInfo"] is Object)
            try checkError(request("tools/list"), -32002)
            try send(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#, suffix: "\r\n")
        }

        func call(_ args: Object = [:]) throws -> Object {
            try request("tools/call", ["name": "test", "arguments": args])["result"] as! Object
        }

        func list() throws -> Object {
            let result = try request("tools/list")["result"] as! Object
            return (result["tools"] as! [Object])[0]
        }

        func finish() throws {
            try input.fileHandleForWriting.close()
            let extra = try output.fileHandleForReading.readToEnd()
            process.waitUntilExit()
            precondition(process.terminationStatus == 0 && buffer.isEmpty && extra?.isEmpty != false)
        }

        func disconnect() throws {
            try output.fileHandleForReading.close()
            try send(#"{"jsonrpc":"2.0","id":9,"method":"ping"}"#)
            try input.fileHandleForWriting.close()
            process.waitUntilExit()
            precondition(process.terminationStatus == 0)
        }
    }

    static func checkError(_ message: Any, _ code: Int, line: UInt = #line) {
        let response = message as! Object
        precondition(response["result"] == nil && (response["error"] as? Object)?["code"] as? Int == code,
                     "Expected \(code) at line \(line), got \(response)")
    }

    static func text(_ result: Object) -> String {
        let content = result["content"] as! [[String: String]]
        precondition(content.count == 1 && content[0]["type"] == "text")
        return content[0]["text"]!
    }
    static func textObject(_ result: Object) throws -> Object {
        try JSONSerialization.jsonObject(with: Data(text(result).utf8)) as! Object
    }

    static func lifecycle() throws {
        let client = try Client()
        try client.send(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        try client.send(#"{"jsonrpc":"2.0","id":"hi","method":"ping"}"#)
        let ping = try client.read() as! Object
        precondition(ping["id"] as? String == "hi" && (ping["result"] as! Object).isEmpty)
        try checkError(client.request("tools/list"), -32002)
        try checkError(client.request("initialize"), -32602)
        try client.start("unknown", expected: "2025-11-25")
        try checkError(client.request("initialize"), -32600)
        try checkError(client.request("missing"), -32601)
        try checkError(client.request("tools/list", ["cursor": "unknown"]), -32602)
        try checkError(client.request("tools/list", [1]), -32602)
        let tool = try client.list()
        precondition(tool["name"] as? String == "test" && tool["outputSchema"] != nil)
        try checkError(client.request("tools/call", ["name": "unknown"]), -32602)
        try checkError(client.request("tools/call", ["name": "test", "arguments": 3]), -32602)
        try checkError(client.request("tools/call", ["name": "test", "task": Object()]), -32602)
        try client.send(#"{"jsonrpc":"2.0","method":"tools/call","params":{"name":"test"}}"#)
        try client.send(#"{"jsonrpc":"2.0","id":2,"result":{}}"#)
        try client.send(#"{"jsonrpc":"2.0","method":"notifications/cancelled"}"#)
        let unicode = "Measurement\n" + ScopeLanguage.simplifiedChinese.nativeName
        let small = try client.call(["input": unicode])
        let echoed = try textObject(small)
        precondition(echoed["calls"] as? Int == 1 && (echoed["args"] as! Object)["input"] as? String == unicode)
        precondition((small["structuredContent"] as! NSDictionary) == (echoed as NSDictionary))
        let bad = try client.call(["mode": "bad"])
        precondition(bad["isError"] as? Bool == true && text(bad) == "Bad input")
        for mode in ["unexpected", "invalid"] {
            try checkError(client.request("tools/call", ["name": "test", "arguments": ["mode": mode]]), -32603)
        }
        let excess = try client.call(["mode": "excessive"])
        precondition(excess["isError"] as? Bool == true && text(excess).contains("1 MiB"))
        try client.finish()
    }

    static func framing() throws {
        let client = try Client()
        try client.start("2025-11-25")
        for invalid in ["null", "true", "0.2", "[]", "{}"] {
            try client.send(#"{"jsonrpc":"2.0","id":\#(invalid),"method":"ping"}"#)
            try checkError(client.read(), -32600)
        }
        try client.send("[{}]\n42\n{}")
        for _ in 0..<3 { try checkError(client.read(), -32600) }
        try client.send("xyz\n\u{0000}\n")
        for _ in 0..<2 { try checkError(client.read(), -32700) }
        try client.send(#"{"jsonrpc":"2.0","method":"ping","id":1, }"#)
        try checkError(client.read(), -32700)
        try client.send(#"{"jsonrpc":"2.0","method":"ping","id":"\",}"}"#)
        let quoted = try client.read() as! Object
        precondition(quoted["id"] as? String == "\",}")
        let ping = #"{"jsonrpc":"2.0","method":"ping","id":99}"#
        try client.send(String(repeating: " ", count: 65536 - ping.utf8.count) + ping)
        let exact = try client.read() as! Object
        precondition(exact["id"] as? Int == 99)
        try client.send(String(repeating: " ", count: 131072) + ping + "\n" + ping)
        try checkError(client.read(), -32600)
        let following = try client.read() as! Object
        precondition(following["id"] as? Int == 99)
        try client.send(" ", suffix: "")
        try client.finish()
        try Client().disconnect()
    }

    static func versions() throws {
        for version in ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"] {
            let modern = version == "2025-11-25" || version == "2025-06-18"
            let mirror = version == "2025-06-18"
            let client = try Client(mirror: mirror)
            try client.start(version)
            let tool = try client.list()
            precondition((tool["outputSchema"] != nil) == modern)
            precondition((tool["annotations"] != nil) == (version != "2024-11-05"))
            let samples = try client.call(["mode": "samples"])
            precondition((samples["structuredContent"] != nil) == modern)
            let brief = try textObject(samples)
            let full = (samples["structuredContent"] as? Object) ?? brief
            precondition((full["samples"] as? [Int]) == Array(0..<1024))
            precondition(brief["frameId"] as? String == "f1")
            if modern && !mirror {
                precondition(brief["samples"] == nil && text(samples).utf8.count < 256)
            } else {
                precondition((brief["samples"] as? [Int]) == Array(0..<1024))
            }
            if version == "2025-03-26" {
                try client.send(#"[{"jsonrpc":"2.0","method":"note"}]"#)
                try client.send(#"[{"jsonrpc":"2.0","method":"ping","id":1},{"jsonrpc":"2.0","method":"note"}]"#)
                let batch = try client.read() as! [Object]
                precondition(batch.count == 1 && batch[0]["id"] as? Int == 1)
            }
            try client.finish()
        }
    }

    static func main() throws {
        if let flag = CommandLine.arguments.dropFirst().first {
            try serve(mirror: flag == "--mirror")
            return
        }
        try lifecycle()
        try framing()
        try versions()
        print("ScopeDesk MCP stdio tests passed")
    }
}
