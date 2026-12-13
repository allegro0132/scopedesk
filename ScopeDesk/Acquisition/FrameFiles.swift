import Foundation

extension ScopeFrame {
    /// One-based records, zero-based offset within the selected record. For
    /// archives the underlying reader checks every block and the final digest,
    /// retaining only the requested page. CSV and JSON have a whole-file cap.
    static func load(_ url: URL, record: Int = 1, first: Int = 0,
                     limit: Int = Waveform.maxSamples, raw: Bool = false) throws -> ScopeFrame {
        guard url.isFileURL, record > 0, first >= 0, (1...Waveform.maxSamples).contains(limit) else {
            throw ScopeError("请选择本地文件，段号从 1 开始，起点从 0 开始，窗口须为 1 至 200 万点")
        }
        let name = url.lastPathComponent
        switch url.pathExtension.lowercased() {
        case "sigmf-meta":
            guard !raw else { throw ScopeError("SigMF 按元数据的格式读取，不支持 DMA 原始码选项") }
            return try SigMF.read(url, record: record, first: first, limit: limit)
        case "pxcap":
            return try archive(url, record: record, first: first, limit: limit, raw: raw)
        case "wav":
            guard record == 1, !raw else { throw ScopeError("WAV 只有一段，按满量程 FS 读取，不支持原始码选项") }
            return try WaveAudio.read(url, first: first, count: limit)
        case "csv":
            let header = try csvHeader(url)
            if header.hasPrefix("card,") {
                return try fifoCSV(boundedFile(url, maxMiB: 1), name: name, record: record, raw: raw).page(first, limit)
            }
            guard record == 1 else { throw ScopeError("波形 CSV 只有一段") }
            if header.hasPrefix("sample,") || header.hasPrefix("time_s,I,") || header.hasPrefix("time_s,Q,") ||
               header.hasPrefix("time_s,I_") || header.hasPrefix("time_s,Q_") || header == "time_s,I" || header == "time_s,Q" ||
               header.contains("_code") || header.contains("_mean-") ||
               header.hasPrefix("time_s,M") || header.contains("_FS") {
                return try exportedCSV(url, header: header, first: first, limit: limit, raw: raw)
            }
            guard !raw else { throw ScopeError("电压 CSV 无法还原 ADC 原始码") }
            let wave = try Waveform.csv(url)
            return try voltage(wave, source: name, format: "csv").page(first, limit)
        case "json":
            guard record == 1 else { throw ScopeError("波形 JSON 只有一段") }
            let data = try boundedFile(url, maxMiB: 32)
            if let report = try savedReport(data, name: name, raw: raw) { return try report.page(first, limit) }
            let input = try JSONDecoder().decode(Waveform.Binary16.self, from: data)
            if !raw {
                return try voltage(input.scaled(), source: name, format: "binary16").page(first, limit)
            }
            guard let n = input.channels.values.first?.codes.count, n > first, n <= Waveform.maxSamples,
                  Set(input.channels.keys).isSubset(of: ScopeSettings.names),
                  input.channels.values.allSatisfy({ $0.codes.count == n && $0.gain.isFinite &&
                      $0.gain != 0 && $0.offset.isFinite }) else {
                throw ScopeError("Binary16 通道、参数或点数无效")
            }
            let range = first..<min(first + limit, n)
            let codes = input.channels.mapValues { $0.codes[range].map(Double.init) }
            return try ScopeFrame(channels: codes.keys.sorted(), values: codes, unit: "code",
                                  startS: input.startS + Double(first) * input.intervalS,
                                  intervalS: input.intervalS, source: name, first: first,
                                  metadata: Metadata(format: "binary16", origin: "file", totalSamples: n))
        case "raw":
            guard record == 1 else { throw ScopeError("DMA 原始文件只有一段") }
            let data = try boundedFile(url, maxMiB: 1)
            guard dmaByteCounts.contains(data.count) else { throw ScopeError("DMA 原始文件须为 1024、4096 或 16640 字节") }
            let words = data.withUnsafeBytes { bytes in
                stride(from: 0, to: data.count, by: 2).map {
                    UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: $0, as: UInt16.self))
                }
            }
            return try dmaFrame(words, source: name, origin: "file", details: [:]).page(first, limit)
        default:
            throw ScopeError("支持 CSV、WAV、SigMF、波形 JSON、PXCAP 或 DMA RAW")
        }
    }

    private static func voltage(_ wave: Waveform, source: String, format: String) throws -> ScopeFrame {
        try ScopeFrame(channels: wave.volts.keys.sorted(), values: wave.volts, unit: "V",
                       startS: wave.startS, intervalS: wave.intervalS, source: source,
                       metadata: Metadata(format: format, origin: "file", totalSamples: wave.count))
    }

    private func page(_ offset: Int, _ limit: Int) throws -> ScopeFrame {
        guard offset < count else { throw ScopeError("请求的起点超出记录") }
        return try slice(offset..<min(count, offset + limit))
    }

    private static func archive(_ url: URL, record: Int, first: Int, limit: Int, raw: Bool) throws -> ScopeFrame {
        let selected = try CaptureArchive.raw(url, record: record, first: UInt64(first), limit: limit)
        return try archivePage(url, record: record, selected: selected, ticks: selected.summary.selectedTrigger?.ticks ?? [:], raw: raw)
    }

    /// Single reads and indexed playback share calibration, axis and metadata.
    /// A replay index reuses the verified summary but supplies this segment's
    /// own board ticks instead of the trigger from the initial validation.
    static func archivePage(_ url: URL, record: Int, selected: CaptureCodes,
                            ticks: [String: UInt64], raw: Bool) throws -> ScopeFrame {
        guard let first = Int(exactly: selected.first) else { throw ScopeError("段内点号超出可寻址范围") }
        let summary = selected.summary
        let header = summary.header
        let settings = header.settings
        let total = settings.mode == .finite ? settings.samples : Int(exactly: summary.samplesPerChannel)
        guard let total else { throw ScopeError("连续记录点数超出可寻址范围") }
        var details = ["sha256": summary.sha256, "epoch": String(header.epoch.id),
                       "mode": settings.mode.rawValue, "hasScale": String(header.scales != nil),
                       "ticksPerSecond": String(header.epoch.ticksPerSecond)]
        for (card, tick) in ticks { details["triggerTick" + card] = String(tick) }
        if let a = ticks["A"], let b = ticks["B"],
           let x = header.epoch.correctedTick(a, board: "A"), let y = header.epoch.correctedTick(b, board: "B") {
            details["correctedSkewTicks"] = String(max(x, y) - min(x, y))
        }
        let metadata = Metadata(format: "pxcap", origin: header.origin.rawValue, record: record,
                                records: summary.records, totalSamples: total, details: details)
        let scaled = !raw && header.scales != nil
        let columns = scaled ? try selected.calibrated().volts : selected.samples.mapValues { $0.map(Double.init) }
        let start = try settings.plan().startS + Double(first) / header.rateHz
        return try ScopeFrame(channels: settings.enabled, values: columns, unit: scaled ? "V" : "code",
                              startS: start, intervalS: 1 / header.rateHz, source: url.lastPathComponent,
                              first: first, metadata: metadata)
    }
}
