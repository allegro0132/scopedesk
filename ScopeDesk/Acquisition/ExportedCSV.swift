import Foundation

extension ScopeFrame {
    /// Detect the schema without duplicating a large voltage file in memory.
    /// The selected parser checks the actual header again with the payload.
    static func csvHeader(_ url: URL) throws -> String {
        let info = try url.resourceValues(forKeys: [.isRegularFileKey])
        guard info.isRegularFile == true else { throw ScopeError(L("Select a regular CSV file.")) }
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
        let nominal = fields.first == "nominal_time_s"
        let timed = fields.first == "time_s" || nominal
        let labels = fields.dropFirst().map { $0.split(separator: "_", maxSplits: 1, omittingEmptySubsequences: false) }
        let names = labels.map { String($0[0]) }
        let units = Set(labels.map { $0.count == 1 ? "V" : String($0[1]) })
        let math = names == ["M"]
        guard timed || fields.first == "sample", (1...8).contains(names.count), Set(names).count == names.count,
              first < Waveform.maxSamples, units.count == 1, let field = units.first else {
            throw ScopeError(L("Invalid CSV header, unit, or selection."))
        }
        let packed=field.hasSuffix("-single")
        let encodedSuffix=packed ? String(field.dropLast("-single".count)):field
        let fir=FIRDisplay.parse(encodedSuffix)
        let simulatedCode = ["signed10-sim","mean-signed10-sim"].contains(encodedSuffix) ||
            (fir != nil && encodedSuffix.hasSuffix("-sim"))
        let suffix = simulatedCode ? String(encodedSuffix.dropLast(4)) : encodedSuffix
        let averaged = ["mean-code", "mean-word", "mean-signed10"].contains(suffix)
        let signedDMA = suffix == "signed10" || suffix == "mean-signed10"
        let independent = suffix == estimatedABMV || suffix == modelABMV
        let estimate = !math && (suffix == estimatedMV || suffix == modelMV || independent)
        let corrected = fir != nil
        let group=GroupView(rawValue:suffix)
        let buffer=BufferView(rawValue:suffix)
        let groupRate=buffer != nil ? 1:(group==nil ? nil:groupDivisor(names))
        let unit = fir?.unit ?? (estimate ? estimatedMV : signedDMA || group != nil || buffer != nil ? "code" : averaged ? String(suffix.dropFirst(5)) : suffix)
        guard !averaged || !raw else { throw ScopeError(L("Individual raw codes cannot be recovered from averaged samples.")) }
        let mean = streamMeanSpec(for: names)
        let streamMean = mean != nil
        let streamPair = streamPairDivisor(for:names)
        let jointStream=jointStreamDivisor(for:names) != nil
        // Older high-rate exports predate the marker. These divisors
        // were never valid in the two-input layout.
        var sampledInput:Int?
        if packed || (streamPair ?? 15)<15 {
            guard let divisor=streamPair,!jointStream,names.count==1,
                  let input=streamPairLabels(divisor).firstIndex(of:names[0]) else {
                throw ScopeError(L("Invalid CSV header, unit, or selection."))
            }
            sampledInput=input
        }
        if streamPair != nil {
            guard suffix=="signed10" || (estimate && independent==jointStream), !timed || nominal else {
                throw ScopeError(L("Invalid CSV header, unit, or selection."))
            }
        }
        if streamMean {
            guard (suffix == "mean-signed10" || (estimate && !independent)),
                  !raw, !timed || nominal else {
                throw ScopeError(L("Invalid CSV header, unit, or selection."))
            }
        }
        let valid: ClosedRange<Int>?
        let twoCards = jointStream || Set(names).isSubset(of: jointLanes) || Set(names).isSubset(of: jointPairs)
        let paired = Set(names).isSubset(of: pairNames) || Set(names).isSubset(of: jointPairs)
        let lanes = Set(names).isSubset(of: laneNames) || Set(names).isSubset(of: jointLanes)
        guard !nominal || corrected || groupRate != nil || ((signedDMA || estimate) && (lanes || paired || streamMean || streamPair != nil)) else {
            throw ScopeError(L("Invalid CSV header, unit, or selection."))
        }
        if let buffer {
            guard nominal,!raw,buffer.accepts(names) else {
                throw ScopeError(L("Invalid CSV header, unit, or selection."))
            }
            valid=nil
        } else if let group {
            guard nominal,let groupRate,group.accepts(divisor:groupRate,count:names.count),
                  group == .original || !raw else {
                throw ScopeError(L("Invalid CSV header, unit, or selection."))
            }
            valid=group == .original ? -512...511:nil
        } else if corrected {
            guard nominal,!raw,fir?.accepts(names,simulated:simulatedCode)==true else {
                throw ScopeError(L("Invalid CSV header, unit, or selection."))
            }
            valid = nil
        } else if estimate {
            guard !raw, !timed || nominal, independent == twoCards, lanes || paired || streamMean || streamPair != nil else {
                throw ScopeError(L("Invalid CSV header, unit, or selection."))
            }
            valid = nil
        } else if signedDMA {
            guard !timed || nominal, names == ["DMA"] || lanes || paired || streamMean || streamPair != nil else {
                throw ScopeError(L("A signed10 CSV file must contain a DMA stream or its split lanes."))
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
            throw ScopeError(L("Unsupported CSV header for raw codes or a math channel."))
        }
        guard let text = String(data: try boundedFile(url, maxMiB: 128), encoding: .utf8) else {
            throw ScopeError(L("The CSV file must use UTF-8."))
        }
        var columns = [[Double]](repeating: [], count: names.count)
        var times = [Double]()
        var base = 0, rows = 0, line = 0
        var error: ScopeError?
        text.enumerateLines { row, stop in
            line += 1
            if line == 1 && (row == header || row == "\u{feff}" + header) { return }
            func fail() {
                error = ScopeError(L("Invalid index, time, unit, or reading on line {0} of the CSV file.", line))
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
                // The code bound is independent of the input voltage range.
                // Preserve estimates on wide ranges and 10× probe views.
                if let fir,abs(x)>(fir == .codes ? 4096:1e6) {return fail()}
                if let group,group != .original,abs(x)>4096 {return fail()}
                if let buffer {
                    if buffer.applied(names[i]) {
                        if abs(x)>4096 {return fail()}
                    } else if x < -512 || x>511 || Int(exactly:x)==nil {return fail()}
                }
                if let valid {
                    guard x >= Double(valid.lowerBound), x <= Double(valid.upperBound),
                          averaged || Int(exactly: x) != nil else { return fail() }
                }
                if rows >= first && rows < first + limit { columns[i].append(x) }
            }
            rows += 1
        }
        if let error { throw error }
        guard rows > first else { throw ScopeError(L("The selection starts beyond the last CSV row.")) }
        var start: Double?, dt: Double?
        if timed {
            guard times.count >= 2, let t0 = times.first, let t1 = times.last else {
                throw ScopeError(L("A time-based CSV file needs at least two samples to establish the timebase."))
            }
            var step = (t1 - t0) / Double(rows - 1)
            let tolerance = max(step * 1e-5, 4 * max(t0.ulp, t1.ulp))
            if let d=groupRate {
                let period=Double(d)/2.5e9
                guard abs(step-period)<=period*1e-5,max(t0.ulp,t1.ulp)*8<period,
                      d==1 || t0>=0,abs(t0-(t0/period).rounded()*period)<=tolerance else {
                    throw ScopeError(L("The CSV file has uneven time intervals or missing samples."))
                }
                step=period
            }
            if corrected {
                guard abs(step-4e-10)<=4e-15 else {
                    throw ScopeError(L("The CSV file has uneven time intervals or missing samples."))
                }
                step=4e-10
            }
            if let divisor=streamPair {
                let period=Double(divisor)/2.5e9
                // Odd cuts start on L2/L3. Recover that phase from the absolute
                // nominal axis, even after a one-trace or repeated CSV export.
                guard t0>=0, abs(step-period)<=period*1e-5,
                      let origin=Int(exactly:(t0/period).rounded()),
                      origin<=Int.max-Waveform.maxSamples,
                      max(t0.ulp,t1.ulp)*8 < period,
                      abs(t0-Double(origin)*period)<=tolerance else {
                    throw ScopeError(L("The CSV file has uneven time intervals or missing samples."))
                }
                base=origin
                step=period
            }
            if let mean {
                let nominal = Double(mean.width) * (Double(mean.divisor)/1.25e9)
                guard abs(nominal - step) <= nominal * 1e-5 else {
                    throw ScopeError(L("The CSV file has uneven time intervals or missing samples."))
                }
            }
            guard times.indices.allSatisfy({ abs(times[$0] - (t0 + Double($0) * step)) <= tolerance }) else {
                throw ScopeError(L("The CSV file has uneven time intervals or missing samples."))
            }
            start = t0 + Double(first) * step
            dt = step
        }
        var details = ["firstSample": String(base), "availableSamples": String(rows)]
        if let group,let d=groupRate {group.describe(&details,divisor:d)}
        buffer?.describe(&details)
        if simulatedCode { details["simulated"]="true" }
        if signedDMA { details["encoding"] = streamMean ? "mean-signed10" : "signed10" }
        if let divisor=streamPair {
            describeStreamPairs(divisor,in:&details,sampledInput:sampledInput)
            if jointStream {details["relativeDelayVerified"]="false"}
            let width=sampledInput==nil ? 2:4
            details["streamFirstGroup"]=String((base+first)/width)
            details["streamLastGroup"]=String((base+first+columns[0].count-1)/width)
            if nominal { details["timeOrigin"]="firstRetainedGroup" }
        }
        if let mean { describeStreamMean(mean.width, divisor:mean.divisor, in:&details) }
        else if averaged { details["acquisition"] = "average"; details["averages"] = "unknown" }
        if estimate {
            details["levelEstimate"]="importedEstimate"
            details["unit"]=estimatedMV
            details["voltageVerified"]="false"
            if independent {
                details["perCardScale"]="true"
                details["relativeDelayVerified"]="false"
            }
            if suffix==modelMV || suffix==modelABMV { details["simulated"]="true" }
        }
        if nominal || paired || twoCards || estimate {
            details["physicalChannelsVerified"]="false"
            details["timebaseVerified"]="false"
            details["calibrated"]="false"
        }
        if let fir,let band=FIRBand.parse(suffix) {
            fir.describe(&details,band:band)
            details["hardwareClockAdjusted"]="false"
            if simulatedCode {details["simulated"]="true"}
        }
        if nominal { details["timingMode"]="nominal" }
        if paired {
            details["layout"]="candidate01_23"
            details["samplesPerGroup"]="2"
            details["orderVerified"]="false"
        }
        if lanes {
            details["layout"] = twoCards ? "perCardStride4":"stride4"
            details["indexRule"] = twoCards ? "per card, word = 4 * sample + lane":"word = 4 * sample + lane"
        }
        let metadata = Metadata(format: math ? "math" : "csv", origin: "file",
                                totalSamples: base + rows, details: details)
        return try ScopeFrame(channels: names, values: Dictionary(uniqueKeysWithValues: zip(names, columns)),
                              unit: unit, startS: start, intervalS: dt, source: url.lastPathComponent,
                              first: base + first, metadata: metadata)
    }
}
