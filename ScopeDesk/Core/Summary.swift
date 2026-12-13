import Foundation

extension PhasePortrait {
    func summary(x: String, y: String) -> [String: Any] {
        var result: [String: Any] = ["x": x, "y": y, "count": count, "side": side,
                                     "occupiedBins": occupiedBins, "maxDensity": maxDensity]
        result["correlation"] = correlation
        result["phaseDegrees"] = phaseDegrees
        result["periodSamples"] = periodSamples
        result["phaseFitR2"] = phaseFitR2
        return result
    }
}

func encodedObject<T: Encodable>(_ value: T) throws -> [String: Any] {
    guard let result = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any] else {
        throw ScopeError(L("Could not serialize the result."))
    }
    return result
}

/// The same flat list of gates is exposed in saved workbench reports and MCP.
func meterSummary<T: Encodable>(_ report: T) throws -> [String: Any] {
    var object = try encodedObject(report)
    guard let series = object.removeValue(forKey: "series") as? [String: Any],
          let plan = series["plan"] as? [String: Any], let count = plan["total"] as? Int else {
        throw ScopeError(L("The meter report is missing its measurement window."))
    }
    object.merge(series) { existing, _ in existing }
    object["total"] = count
    return object
}

extension TraceMetrics {
    func summary(timed: Bool) throws -> [String: Any] {
        var result = try encodedObject(self)
        if !timed {
            for field in ["frequencyHz", "periodS", "positiveWidthS", "negativeWidthS", "area",
                          "riseTimeS", "fallTimeS", "jitterRmsS", "dutyCycle"] {
                result[field] = nil
            }
        }
        return result
    }
}

extension TraceComparison {
    func summary(timed: Bool) throws -> [String: Any] {
        var result = try encodedObject(self)
        if !timed { result["lagS"] = nil }
        return result
    }
}

extension TraceSpectrum {
    func summary() throws -> [String: Any] {
        ["window": window.rawValue, "removeDC": removeDC, "sampleCount": sampleCount,
         "fftSize": fftSize, "binHz": binHz, "totalBins": amplitudes.count,
         "noiseBandwidthHz": noiseBandwidthBins * binHz, "peaks": try peaks.map(encodedObject)]
    }
}
