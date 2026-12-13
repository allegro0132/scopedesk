import Foundation

extension ScopeFrame {
    /// Detect the schema without duplicating a large voltage file in memory.
    /// The selected parser checks the actual header again with the payload.
    static func csvHeader(_ url: URL) throws -> String {
        let info = try url.resourceValues(forKeys: [.isRegularFileKey])
        guard info.isRegularFile == true else { throw ScopeError("请选择普通 CSV 文件") }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: 516) ?? Data()
        var header = String(decoding: data.prefix { $0 != 10 && $0 != 13 }, as: UTF8.self)
        if header.first == "\u{feff}" { header.removeFirst() }
        return header
    }

    /// The host's archive-raw command and the workbench both use explicit
    /// suffixes for unscaled data. Untimed CSV rows can start at any original
    /// sample number. 'first' is a *row* offset into this export.
    static func exportedCSV(_ url: URL, header: String, first: Int, limit: Int, raw: Bool) throws -> ScopeFrame {
        let fields = header.split(separator: ",", omittingEmptySubsequences: false)
        let timed = fields.first == "time_s"
        let labels = fields.dropFirst().map { $0.split(separator: "_", maxSplits: 1, omittingEmptySubsequences: false) }
        let names = labels.map { String($0[0]) }
        let units = Set(labels.map { $0.count == 1 ? "V" : String($0[1]) })
        let math = names == ["M"]
        guard timed || fields.first == "sample", (1...8).contains(names.count), Set(names).count == names.count,
              first < Waveform.maxSamples, units.count == 1, let suffix = units.first else {
            throw ScopeError("CSV 表头、单位或选区无效")
        }
        let averaged = ["mean-code", "mean-word", "mean-signed10"].contains(suffix)
        let signedDMA = suffix == "signed10" || suffix == "mean-signed10"
        let unit = signedDMA ? "code" : averaged ? String(suffix.dropFirst(5)) : suffix
        guard !averaged || !raw else { throw ScopeError("平均值无法还原单帧原始码") }
        let valid: ClosedRange<Int>?
        if signedDMA {
            guard !timed, names == ["DMA"] || Set(names).isSubset(of: laneNames) else {
                throw ScopeError("signed10 CSV 需要 DMA 序列或拆分后的支路")
            }
            valid = -512...511
        } else if timed, Set(names).isSubset(of: ["I", "Q"]), ["V", "code", "word"].contains(unit), !raw {
            valid = nil
        } else if math && !raw {
            valid = nil
        } else if unit == "FS" && !raw {
            valid = nil
        } else if Set(names).isSubset(of: ScopeSettings.names), unit == "code" {
            valid = Int(Int16.min)...Int(Int16.max)
        } else if !timed, names == ["FIFO"] || Set(names).isSubset(of: laneNames), ["word", "code"].contains(unit) {
            valid = 0...(unit == "code" ? 1023 : Int(UInt32.max) - 1)
        } else if !timed, names == ["DMA"], unit == "word" {
            valid = 0...Int(UInt16.max)
        } else {
            throw ScopeError("不支持的原始码或数学通道 CSV 表头")
        }
        guard let text = String(data: try boundedFile(url, maxMiB: 128), encoding: .utf8) else {
            throw ScopeError("CSV 须为 UTF-8")
        }
        var columns = [[Double]](repeating: [], count: names.count)
        var times = [Double]()
        var base = 0, rows = 0, line = 0
        var error: ScopeError?
        text.enumerateLines { row, stop in
            line += 1
            if line == 1 && (row == header || row == "\u{feff}" + header) { return }
            func fail() {
                error = ScopeError("CSV 第 \(line) 行序号、时间、单位或读数无效")
                stop = true
            }
            guard line > 1, row.utf8.count <= 512, rows < Waveform.maxSamples else { return fail() }
            let fields = row.split(separator: ",", maxSplits: names.count + 1, omittingEmptySubsequences: false)
            guard fields.count == names.count + 1 else { return fail() }
            if timed {
                guard let x = Double(fields[0]), x.isFinite, times.last.map({ x > $0 }) ?? true else { return fail() }
                times.append(x)
            } else {
                guard let index = Int(fields[0]), index >= 0, index <= Int.max - Waveform.maxSamples else { return fail() }
                if rows == 0 { base = index }
                guard index == base + rows else { return fail() }
            }
            for i in names.indices {
                guard let x = Double(fields[i + 1]), x.isFinite else { return fail() }
                if let valid {
                    guard x >= Double(valid.lowerBound), x <= Double(valid.upperBound),
                          averaged || Int(exactly: x) != nil else { return fail() }
                }
                if rows >= first && rows < first + limit { columns[i].append(x) }
            }
            rows += 1
        }
        if let error { throw error }
        guard rows > first else { throw ScopeError("选区起点超出 CSV 行数") }
        var start: Double?, dt: Double?
        if timed {
            guard times.count >= 2, let t0 = times.first, let t1 = times.last else {
                throw ScopeError("时间 CSV 至少需要两个样点才能确定时基")
            }
            let step = (t1 - t0) / Double(rows - 1)
            let tolerance = max(step * 1e-5, 4 * max(t0.ulp, t1.ulp))
            guard times.indices.allSatisfy({ abs(times[$0] - (t0 + Double($0) * step)) <= tolerance }) else {
                throw ScopeError("CSV 时间间隔不均匀或有丢点")
            }
            start = t0 + Double(first) * step
            dt = step
        }
        var details = ["firstSample": String(base), "availableSamples": String(rows)]
        if signedDMA { details["encoding"] = "signed10" }
        if averaged { details["acquisition"] = "average"; details["averages"] = "unknown" }
        if Set(names).isSubset(of: laneNames) {
            details["layout"] = "stride4"
            details["indexRule"] = "word = 4 * sample + lane"
        }
        let metadata = Metadata(format: math ? "math" : "csv", origin: "file",
                                totalSamples: base + rows, details: details)
        return try ScopeFrame(channels: names, values: Dictionary(uniqueKeysWithValues: zip(names, columns)),
                              unit: unit, startS: start, intervalS: dt, source: url.lastPathComponent,
                              first: base + first, metadata: metadata)
    }
}
