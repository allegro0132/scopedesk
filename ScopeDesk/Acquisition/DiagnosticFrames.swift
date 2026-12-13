import Foundation

enum ScopeCacheKind: String, CaseIterable, Codable, Sendable {
    case normal, pattern, dma

    func arguments(card: String) throws -> [String] {
        guard card == "A" || card == "B" else { throw ScopeError("缓存板卡只能为 A 或 B") }
        return self == .dma ? ["dma-wave", card] : ["fifo", card, rawValue]
    }
}

/// FIFO order is *not* a timebase. In particular the four interleaved
/// branches are unrelated to the four named analog inputs of the chassis.
private struct FIFORecord {
    let card: String
    let source: String
    let sequence: Int
    let rawWords: [UInt32]
    let codes: [Int]

    func validate() throws {
        let pattern = source == "internalFlash11"
        guard ["A", "B"].contains(card),
              (pattern && sequence == 0) ||
              (source == "normal" && (1...64).contains(sequence)) ||
              (source == "offsetResponse" && (1...7).contains(sequence)),
              rawWords.count == 96, codes.count == 96,
              rawWords.indices.allSatisfy({ rawWords[$0] != .max &&
                  (Int(rawWords[$0] & 1023) ^ 512) == codes[$0] }) else {
            throw ScopeError("FIFO 板卡、来源、序号或码字无效")
        }
        guard pattern == matchesFlash(codes, high: 1023, low: 341) else {
            throw ScopeError("FIFO 图样与记录来源不一致")
        }
    }

    func frame(_ name: String, origin: String, raw: Bool, extra: [String: String]) throws -> ScopeFrame {
        var details = extra
        details["card"] = card
        details["source"] = source
        details["sequence"] = String(sequence)
        details["encoding"] = raw ? "uint32" : "offset10"
        let response = source == "offsetResponse"
        let metadata = ScopeFrame.Metadata(format: "fifo", origin: origin, record: response ? sequence : 1,
                                           records: response ? 7 : 1, totalSamples: 96, details: details)
        let column = raw ? rawWords.map(Double.init) : codes.map(Double.init)
        return try ScopeFrame(channels: ["FIFO"], values: ["FIFO": column], unit: raw ? "word" : "code",
                              startS: nil, intervalS: nil, source: name, metadata: metadata)
    }
}

/// One excursion per 11-word cycle on each of four branches. Check the
/// partial tail too. A short periodic match alone is insufficient.
private func matchesFlash<T: Equatable>(_ values: [T], high: T, low: T) -> Bool {
    guard values.count >= 44 else { return false }
    for lane in 0..<4 {
        var hits = 0
        for i in stride(from: lane, to: values.count, by: 4) {
            if i >= 44 {
                if values[i] != values[i - 44] { return false }
            } else if values[i] == low { hits += 1 }
            else if values[i] != high { return false }
        }
        guard hits == 1 else { return false }
    }
    return true
}

extension ScopeFrame {
    /// Preserve the entire transfer, including any groups around the event.
    /// A standalone wave report lacks the timestamps needed for a trigger crop.
    static let dmaByteCounts: Set<Int> = [1_024, 4_096, 16_640]

    var canSplitLanes: Bool {
        intervalS == nil && (channels == ["FIFO"] || channels == ["DMA"]) && ["code", "word"].contains(unit)
    }

    /// The same four residue classes used to check the test pattern. This
    /// transformation neither assigns a physical channel nor infers a clock.
    func splittingLanes(_ enabled: Bool = true) throws -> ScopeFrame {
        guard enabled else { return self }
        guard canSplitLanes, let input = values[channels[0]] else {
            throw ScopeError("只有单路 FIFO 或 DMA 原始序列可按步长 4 拆分")
        }
        guard first.isMultiple(of: 4), count.isMultiple(of: 4), metadata.totalSamples.isMultiple(of: 4) else {
            throw ScopeError("请对齐到完整的四字组，起点、页长和记录总字数都应为 4 的倍数")
        }
        var fields = metadata
        fields.totalSamples /= 4
        fields.details["layout"] = "stride4"
        fields.details["inputChannel"] = channels[0]
        fields.details["indexRule"] = "word = 4 * sample + lane"
        // Keep original cursor and trigger references explicitly in word coordinates.
        for key in ["cursorASample", "cursorBSample", "triggerSample", "firstSample", "availableSamples", "snapshotCount"] {
            if let previous = fields.details.removeValue(forKey: key) { fields.details["word." + key] = previous }
        }
        var columns = [String: [Double]]()
        for (lane, name) in Self.laneNames.enumerated() {
            columns[name] = stride(from: lane, to: count, by: 4).map { input[$0] }
        }
        return try ScopeFrame(channels: Self.laneNames, values: columns, unit: unit,
                              startS: nil, intervalS: nil, source: source, first: first / 4, metadata: fields)
    }

    static func fifoCSV(_ data: Data, name: String, record: Int, raw: Bool) throws -> ScopeFrame {
        guard var text = String(data: data, encoding: .utf8) else { throw ScopeError("FIFO CSV 须为 UTF-8") }
        if text.first == "\u{feff}" { text.removeFirst() }
        var lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        if lines.last?.isEmpty == true { lines.removeLast() }
        let old = lines.first == "card,source,index,word,code10"
        let response = lines.first == "card,sequence,offsetChannel,offsetCode,index,lane,word,code10"
        let records = response ? 7 : 1
        guard old || response || lines.first == "card,source,sequence,index,word,code10",
              lines.count == 1 + records * 96, (1...records).contains(record) else {
            throw ScopeError("FIFO CSV 须有完整的 96 字记录或 7 帧偏置响应，请检查表头、行数和段号")
        }
        let offsets = ["32768", "33280", "32256", "32768", "33280", "32256", "32768"]
        let targets = ["", "0", "0", "", "1", "1", ""]
        let card = String(lines[1].prefix(1))
        var selected: ScopeFrame?
        for r in 0..<records {
            let first = r * 96 + 1
            let header = lines[first].split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            guard header.count == (response ? 8 : (old ? 5 : 6)) else { throw ScopeError("FIFO 字段数无效") }
            let source = response ? "offsetResponse" : header[1]
            let sequence = response ? r + 1 : (old ? 0 : Int(header[2]) ?? -1)
            var extra = [String: String]()
            var prefix = [card]
            if response {
                prefix += [String(sequence), targets[r], offsets[r]]
                extra = ["offsetChannel": targets[r], "offsetCode": offsets[r]]
            } else {
                guard source == "internalFlash11" || source == "normal" else {
                    throw ScopeError("未知 FIFO 来源")
                }
                prefix.append(source)
                if !old { prefix.append(String(sequence)) }
            }
            var words = [UInt32]()
            var codes = [Int]()
            for i in 0..<96 {
                let fields = lines[first + i].split(separator: ",", omittingEmptySubsequences: false).map(String.init)
                guard fields.count == header.count, fields.starts(with: prefix),
                      fields[prefix.count] == String(i), !response || fields[5] == String(i % 4),
                      let word = UInt32(fields[fields.count - 2]), let code = Int(fields[fields.count - 1]) else {
                    throw ScopeError("FIFO CSV 第 \(first + i + 1) 行的来源、索引或读数无效")
                }
                words.append(word)
                codes.append(code)
            }
            let frame = FIFORecord(card: card, source: source, sequence: sequence, rawWords: words, codes: codes)
            try frame.validate()
            if r + 1 == record { selected = try frame.frame(name, origin: "file", raw: raw, extra: extra) }
        }
        guard let selected else { throw ScopeError("缺少所选 FIFO 记录") }
        return selected
    }

    static func dmaFrame(_ words: [UInt16], source: String, origin: String,
                         details: [String: String], signedCodes: Bool = false) throws -> ScopeFrame {
        guard dmaByteCounts.contains(words.count * 2) else { throw ScopeError("DMA 数据须为 512、2048 或 8320 个 16 位字") }
        var fields = details
        fields["encoding"] = signedCodes ? "signed10" : "uint16LE"
        fields["bytes"] = String(words.count * 2)
        let samples = signedCodes ? words.map { Double(Int16(bitPattern: $0) >> 6) } : words.map(Double.init)
        return try ScopeFrame(channels: ["DMA"], values: ["DMA": samples], unit: signedCodes ? "code" : "word",
                              startS: nil, intervalS: nil, source: source,
                              metadata: Metadata(format: "dma", origin: origin, totalSamples: words.count,
                                                 details: fields))
    }

    static func cached(card: String, kind: ScopeCacheKind, raw: Bool = false) throws -> ScopeFrame {
        let report = try ScopeHost.run(kind.arguments(card: card))
        return try decodeCache(report, card: card, kind: kind, raw: raw)
    }

    /// Recognize a saved report without treating missing status as a raw import.
    static func savedReport(_ data: Data, name: String, raw: Bool) throws -> ScopeFrame? {
        struct Header: Decodable {
            let card: String
            let source: String?
            let observedBytes: Int?
        }
        guard data.count <= 1_048_576, let header = try? JSONDecoder().decode(Header.self, from: data) else {
            return nil
        }
        let kind: ScopeCacheKind = header.observedBytes != nil ? .dma :
            (header.source == "internalFlash11" ? .pattern : .normal)
        return try decodeCache(data, card: header.card, kind: kind, raw: raw, filename: name)
    }

    /// The host validates the driver transaction. Check its identity, format,
    /// status and payload again before making a frame available to the agent.
    static func decodeCache(_ data: Data, card: String, kind: ScopeCacheKind, raw: Bool = false,
                            filename: String? = nil) throws -> ScopeFrame {
        _ = try kind.arguments(card: card)
        guard !data.isEmpty, data.count <= 1_048_576 else { throw ScopeError("缓存报告大小无效") }
        func validID(_ id: String) -> Bool {
            id.hasPrefix("0x") && id.utf8.count <= 18 && (UInt64(id.dropFirst(2), radix: 16) ?? 0) > 0
        }
        let decoder = JSONDecoder()
        let origin = filename == nil ? "cache" : "file"
        switch kind {
        case .normal, .pattern:
            let r = try decoder.decode(FIFOReport.self, from: data)
            guard r.card == card, validID(r.registryID), r.verified, r.wordsRead == 96, r.error == nil,
                  r.released, r.comparatorRestored, r.pciRestored,
                  r.source == (kind == .normal ? "normal" : "internalFlash11"),
                  kind == .normal || r.patternMatched == true else {
                throw ScopeError("FIFO 缓存不完整、身份不符或未通过宿主验证")
            }
            let fifo = FIFORecord(card: card, source: r.source, sequence: r.sequence, rawWords: r.rawWords, codes: r.codes)
            try fifo.validate()
            return try fifo.frame(filename ?? "\(card) · FIFO #\(r.sequence)", origin: origin, raw: raw,
                                  extra: ["registryID": r.registryID])
        case .dma:
            let r = try decoder.decode(DMAReport.self, from: data)
            let encodings: [String: (UInt16, UInt16)] = [
                "offset10": (1023, 341), "offset10Left": (1023 << 6, 341 << 6),
                "signed10": (511, 853), "signed10Left": (511 << 6, 853 << 6)
            ]
            guard r.card == card, validID(r.registryID), r.verified, r.error == nil,
                  dmaByteCounts.contains(r.observedBytes), r.observedBytes == r.rawWords16.count * 2,
                  r.transferVerified else {
                throw ScopeError("DMA 缓存不完整、身份不符或传输未通过验证")
            }
            var details = try r.windowDetails()
            let distinct = Set(r.rawWords16).count
            let aligned = r.rawWords16.allSatisfy { $0 & 63 == 0 }
            guard (r.distinctWords ?? distinct) == distinct, (r.signed10Aligned ?? aligned) == aligned else {
                throw ScopeError("DMA 码字种类或对齐状态与报告不符")
            }
            details["distinctWords"] = String(distinct)
            let normal = r.normalADC == true
            if normal {
                // Only a verified host report can identify a normal ADC
                // record. Never infer encoding from low zero bits alone.
                guard r.signed10Aligned == true, distinct >= 2, r.distinctWords == distinct,
                      !r.internalPatternVerified, r.testEncoding == nil,
                      !encodings.values.contains(where: { matchesFlash(r.rawWords16, high: $0.0, low: $0.1) }) else {
                    throw ScopeError("DMA 正常 ADC 记录未通过码字、左对齐或图样排除检查")
                }
                details["source"] = "normalADC"
                details["wireEncoding"] = "signed10Left"
            } else {
                guard r.internalPatternVerified, let encoding = r.testEncoding, let symbols = encodings[encoding],
                      matchesFlash(r.rawWords16, high: symbols.0, low: symbols.1) else {
                    throw ScopeError("DMA 内部图样未通过验证")
                }
                details["source"] = "internalFlash11"
                details["testEncoding"] = encoding
            }
            return try dmaFrame(r.rawWords16, source: filename ?? "\(card) · DMA " + (normal ? "ADC" : "图样"),
                                origin: origin, details: details, signedCodes: normal && !raw)
        }
    }
}

private struct FIFOReport: Decodable {
    let card, registryID, source: String
    let sequence, wordsRead: Int
    let verified, released, comparatorRestored, pciRestored: Bool
    let patternMatched: Bool?
    let error: String?
    let rawWords: [UInt32]
    let codes: [Int]
}

private struct DMAReport: Decodable {
    let card, registryID: String
    let testEncoding: String?
    let normalADC, signed10Aligned: Bool?
    let distinctWords: Int?
    let verified, transferVerified, internalPatternVerified: Bool
    let observedBytes: Int
    let transferLimit, record, slotStartBytes: Int?
    let slotOffsetBytes, changedWords64, descriptorBytes, inputBufferBytes: Int?
    let error: String?
    let rawWords16: [UInt16]

    func windowDetails() throws -> [String: String] {
        var details = ["card": card, "registryID": registryID]
        let extended = observedBytes == 16_640
        guard (transferLimit ?? observedBytes) == observedBytes,
              (changedWords64 ?? observedBytes / 8) == observedBytes / 8,
              (descriptorBytes ?? observedBytes) >= observedBytes,
              (inputBufferBytes ?? observedBytes) >= observedBytes,
              !extended || (transferLimit != nil && changedWords64 != nil && slotOffsetBytes != nil &&
                            descriptorBytes == 65_536 && inputBufferBytes == 65_536)
        else { throw ScopeError("DMA 传输长度、缓冲区或回传字数不符") }
        // Keep the hardware record number separate from the file page selector.
        guard record != nil || slotStartBytes != nil || slotOffsetBytes != nil else { return details }
        guard let record, let start = slotStartBytes,
              (record == 1 && start == 0) || (record == 2 && (start == 262_144 || (!extended && start == 16_384)))
        else { throw ScopeError("DMA 段号和槽位起点不一致") }
        details["dmaRecord"] = String(record)
        details["slotStartBytes"] = String(start)
        if let offset = slotOffsetBytes {
            let stride = extended || start == 262_144 ? 262_144 : 16_384
            guard offset >= 0, offset.isMultiple(of: 128), offset <= stride - observedBytes
            else { throw ScopeError("DMA 槽内偏移未对齐或窗口越界") }
            details["slotOffsetBytes"] = String(offset)
            details["windowStartBytes"] = String(start + offset)
        }
        return details
    }
}
