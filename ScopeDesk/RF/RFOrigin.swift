import Foundation

/// The local index of a point in a DDC child maps both to its immediate
/// parent and, after arbitrary cascades, to an original capture sample.
struct RFOrigin: Sendable {
    let sourceFirst, sourceStride, sourceDelaySamples: Int
    let inputFirst, inputStride: Int?
    let parentFrameId: String?

    init(_ frame: ScopeFrame, parentFrameId: String? = nil) throws {
        let details = frame.metadata.details
        self.parentFrameId = parentFrameId
        if frame.metadata.format == "ddc" {
            guard let stride = details["sourceStride"].flatMap(Int.init), stride > 0,
                  frame.first + frame.count - 1 <= Int.max / stride,
                  let delay = Int(details["sourceDelaySamples"] ?? "0"), delay >= 0 else {
                throw ScopeError("无效的下变频源点映射")
            }
            sourceFirst = frame.first * stride
            sourceStride = stride
            sourceDelaySamples = delay
        } else {
            sourceFirst = frame.first
            sourceStride = 1
            sourceDelaySamples = 0
        }
        // A loaded snapshot has no parent in this process. Its stored
        // inputFirst may refer to the unsliced frame in a different session.
        inputFirst = parentFrameId == nil ? nil : details["inputFirst"].flatMap(Int.init)
        inputStride = parentFrameId == nil ? nil : details["inputStride"].flatMap(Int.init)
    }

    func sourceSample(_ sample: Double) -> Double {
        Double(sourceFirst) + sample * Double(sourceStride)
    }
}
