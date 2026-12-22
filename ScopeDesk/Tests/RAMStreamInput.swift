import Foundation

/// Reconstruct a sealed recording in memory without changing the input
/// files or asking the host to acquire more data.
enum RAMStreamInput {
    static let invalid=SD200Recording.invalid

    static func load(_ file:RingFile,into memory:StreamMemory) throws {
        let name=file.report.card
        if file.report.front != nil {
            try memory.put(StreamLevels.data(file),name+"-front.json")
        }
        let source=try FileHandle(forReadingFrom:file.url)
        defer {try? source.close()}
        let bytes=try source.seekToEnd()
        try source.seek(toOffset:0)
        try RingFile.readImage(card:name,into:memory,bytes:Int(bytes)) { count in
            guard let block=try source.read(upToCount:count),block.count==count else {throw invalid}
            return block
        }
        guard try source.offset()==bytes,memory.wave(name)?.report==file.report else {throw invalid}
    }

    static func snapshot(_ item:SD200Recording) throws -> SD200Recording {
        let memory=StreamMemory()
        switch item {
        case .stream(let file,_,_,_):
            try load(file,into:memory)
            try memory.seal()
            return try .streamRecording(memory.wave(file.report.card)!,direct:true)
        case .duo(let pair,_,_,_,_):
            try memory.put(DuoRecording.bytes(pair.index),DuoRecording.filename)
            try load(pair.a,into:memory)
            try load(pair.b,into:memory)
            try memory.seal()
            let restored=try SD200Recording.pairedRecording(DuoRecording.fromMemory(memory),direct:true)
            return try restored.selecting("B")
        default:throw invalid
        }
    }
}
