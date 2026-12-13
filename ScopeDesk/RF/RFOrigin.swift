import Foundation

/// The local index of a point in a DDC child maps both to its immediate
/// parent and, after arbitrary cascades, to an original capture sample.
struct RFOrigin: Sendable {
    let sourceFirst, sourceStride, sourceDelaySamples: Int
    let inputFirst, inputStride: Int?
    let parentFrameId: String?

    init(_ frame: ScopeFrame, parentFrameId: String? = nil) throws {
        let mapping = try frame.ddcMapping()
        self.parentFrameId = parentFrameId
        sourceFirst = mapping?.sourceFirst ?? frame.first
        sourceStride = mapping?.sourceStride ?? 1
        sourceDelaySamples = mapping?.sourceDelaySamples ?? 0
        // A loaded snapshot has no parent in this process. Its stored
        // inputFirst may refer to the unsliced frame in a different session.
        inputFirst = parentFrameId == nil ? nil : mapping?.inputFirst
        inputStride = parentFrameId == nil ? nil : mapping?.inputStride
    }

    func sourceSample(_ sample: Double) -> Double {
        Double(sourceFirst) + sample * Double(sourceStride)
    }
}
