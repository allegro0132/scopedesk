import Foundation

/// Store verified metadata only. Retaining the samples here would keep up
/// to eight additional full-rate files in memory during a long session.
struct SD200FastHistory {
    struct Entry: Identifiable {
        let file: URL
        let digest: Data
        let source: FullAnalogSource
        let lastReference: UInt64

        var round: Int { source.round?.number ?? 1 }
        var id: Int { 2*(round-1) + (source.card=="A" ? 0:1) }

        init(_ record: FullAnalogFile) {
            file=record.url
            digest=record.sourceDigest
            source=record.source
            lastReference=record.records[1].reference
        }

        func open(slot: Int) throws -> SD200Recording {
            guard (0...1).contains(slot) else { throw SD200Recording.invalid }
            let checked=try FullAnalogFile.open(file)
            guard checked.sourceDigest==digest else { throw SD200Recording.invalid }
            return .fast(checked,slot)
        }

        func follows(_ previous: Entry) -> Bool {
            guard round==previous.round+1, let cycle=source.round,
                  source.table==previous.source.table,
                  source.front==previous.source.front, source.trim==previous.source.trim,
                  cycle.previousReference==previous.lastReference else { return false }
            // The final receiver and mux are packed into the third of
            // five trailing words. Carry is allowed only after this exact
            // idle state on the same card, as in TomicEdge.hpp.
            let tail=previous.source.edge.trace.suffix(5)
            guard tail.count==5 else { return false }
            let idle=tail[tail.startIndex+2]==0x3c076
            let carried: UInt32?=source.table.version>=102 && idle ? 0x3c076:nil
            return cycle.previousReceiver==carried
        }
    }

    private(set) var entries=[Entry]()
    static var mismatch: ScopeError {
        ScopeError(L("Select consecutive A and B full-rate files from one driver session."))
    }

    /// Slots displayed together share a driver binding. Their triggers
    /// are independent and their references are never compared across cards.
    private init(_ list:[Entry]) throws {
        guard (1...2*PXIeFullPasses).contains(list.count), let first=list.first else { throw Self.mismatch }
        let sorted=list.sorted { $0.id < $1.id }
        for (index,row) in sorted.enumerated() {
            guard row.id==sorted[0].id+index,
                  row.source.source==first.source.source, row.source.source=="directDMA",
                  row.source.bindings==first.source.bindings, row.source.bindings != nil,
                  row.source.table.version==first.source.table.version,
                  (row.source.trim != nil)==(first.source.trim != nil)
            else { throw Self.mismatch }
            if index>0 {
                guard row.source.table.registryID != sorted[index-1].source.table.registryID
                else { throw Self.mismatch }
            }
            if index>1, !row.follows(sorted[index-2]) { throw Self.mismatch }
        }
        entries=sorted
    }

    init() {}

    /// A single capture or a single file opened by the user remains
    /// usable even when it starts a different session. Never infer a
    /// pairing from a file name or visit siblings in an unselected folder.
    func including(_ file:FullAnalogFile) -> Self {
        let row=Entry(file)
        if entries.contains(where: { $0.digest==row.digest && $0.file==row.file }) { return self }
        guard let single=try? Self([row]) else { return Self() }
        return (try? Self(entries+[row])) ?? single
    }

    static func open(_ urls:[URL]) throws -> Self {
        guard (2...2*PXIeFullPasses).contains(urls.count),urls.count.isMultiple(of:2),
              urls.allSatisfy({ $0.isFileURL && $0.pathExtension.lowercased()=="pxfast" })
        else { throw mismatch }
        let series=try Self(try urls.map { Entry(try FullAnalogFile.open($0)) })
        guard series.entries.first?.source.card=="A", series.entries.last?.source.card=="B"
        else { throw mismatch }
        return series
    }

    func selecting(_ id:Int, slot:Int) throws -> SD200Recording {
        guard let row=entries.first(where: { $0.id==id }) else { throw Self.mismatch }
        return try row.open(slot:slot)
    }
}

/// Browsing another recording must not redirect the next write. Pin the
/// destination only while both cards still have the exact post-action state.
/// After an app restart the host also accepts an explicitly reopened session
/// and verifies its origin, contents and binding before touching a card.
struct SD200Continuation {
    let cards:[InstrumentStatus.Card]
    let folder:URL
    // Only set for a directory explicitly saved by this app. Never read
    // an alternate search root from a recording or a driver receipt.
    var exportRoot:URL?=nil

    func destination(for target:SD200Target, fallback:URL?) -> URL? {
        target.cards==cards ? folder:fallback
    }
}
