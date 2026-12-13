import Foundation

extension ScopeTool {
    static func audioTools(_ bounds: [String: ToolField]) -> [ScopeTool] {
        let audio = bounds.merging([
            "channel": .string(), "fundamentalHz": .number, "lowHz": .number, "highHz": .number,
            "harmonics": .integer(2, 32), "maxFFT": .integer(8, 1_048_576), "fullScale": .number,
            "fields": .selection(["dc", "rms", "peak", "crestFactor", "fullScale", "clippedSamples", "bandRMS",
                                  "fundamentalHz", "fundamentalRMS", "dBFS", "dBV", "harmonics", "harmonicRMS",
                                  "residualRMS", "noiseRMS", "thdPercent", "thdDB", "thdnPercent", "thdnDB",
                                  "snrDB", "sinadDB"])
        ]) { _, b in b }
        let pcm = bounds.merging([
            "protocol": .string(["i2s", "lj", "rj", "tdm"]), "data": .string(), "clock": .string(), "select": .string(),
            "threshold": .number, "hysteresis": .number, "rateHz": .number, "inverted": .flag,
            "wordBits": .integer(8, 32), "slotBits": .integer(8, 64), "slots": .integer(2, 32),
            "bitDelay": .integer(0, 31), "fallingClock": .flag, "frameActiveLow": .flag,
            "slotIndices": .slotIndices, "nominalRateHz": .number
        ]) { _, b in b }
        return [
            ScopeTool("scope_pcm", """
                Extract continuous signed PCM from i2s, lj, rj or tdm. Reuse suggested scope_decode parameters \
                without offset/limit. data=SD, clock=BCLK, select=WS/FS. wordBits=8/16/20/24/32 or omit to use \
                the slot width. Confirm TDM slots and bitDelay. Select 1-8 zero-based slotIndices (default all). \
                Rate follows frame sync unless nominalRateHz is supplied within 5%. Incomplete boundary frames \
                may be excluded; discontinuities are rejected. Returns a new immutable frameId with PCM0, PCM1, \
                etc. in FS. Use scope_audio on the new frame. To inspect sample i, call scope_decode on the \
                same parent window with offset=eventMap.offsets[channel]+i*eventMap.stride and limit=1.
                """, pcm, ["frameId", "protocol"]),
            ScopeTool("scope_audio", """
                Stable single-tone analysis on one timed channel. Optional fundamentalHz refines a known nominal, \
                otherwise the strongest significant in-band tone is fitted. Defaults: 20 Hz to min(20 kHz, Nyquist), \
                through harmonic 10, first 65536 samples. fullScale is a peak reference (default 1 on FS). \
                audio contains RMS, THD relative to fundamental, THD+N relative to band total, SNR, SINAD and harmonic \
                dBc. Undefined levels are omitted. Inspect warnings. Use fields for a smaller reply. \
                For raw spectrum bins use scope_spectrum with window=blackman and matching maxFFT.
                """, audio, ["frameId", "channel"])
        ]
    }
}

/// Only the compact measurements are cached. The long spectrum is not kept
/// alongside scope_spectrum's separately paged transform.
struct AudioTools {
    private struct Key: Equatable {
        let channel: String
        let range: Range<Int>
        let settings: AudioSettings
    }

    private var cached: (Key, JSONObject)?

    mutating func analyze(_ args: JSONObject, x: ArraySlice<Double>, channel: String, frame: ScopeFrame) throws -> JSONObject {
        let settings = AudioSettings(fundamentalHz: args["fundamentalHz"] as? Double,
                                     lowHz: args["lowHz"] as? Double, highHz: args["highHz"] as? Double,
                                     harmonics: args["harmonics"] as? Int ?? 10, fullScale: args["fullScale"] as? Double,
                                     maxFFT: args["maxFFT"] as? Int ?? 65_536)
        let key = Key(channel: channel, range: x.indices, settings: settings)
        if cached?.0 != key {
            let report = try AudioReport(x, unit: frame.unit, intervalS: frame.clock(), settings: settings)
            cached = (key, try encodedObject(report))
        }
        guard let report = cached?.1 else { throw ScopeError(L("Audio analysis unavailable.")) }
        guard let fields = args["fields"] as? [String] else { return report }
        let keep = Set(fields + ["unit", "settings", "samplesUsed", "resolutionHz", "lowHz", "highHz", "warnings"])
        return report.filter { keep.contains($0.key) }
    }
}
