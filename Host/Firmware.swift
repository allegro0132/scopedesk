import Foundation
import CryptoKit

struct FirmwareReport: Encodable, Equatable {
    static let expectedSHA256 = "e9fabe7927df70d8e16fb13f7592c16a4cebbb4d6b7a232227e05a1f5bf87eff"
    static let expectedPayloadSHA256 = "4036dac43f09ddb00cf57e23d8ac3c83b5249456ac6332a037e637060c4b87e3"
    let model = "PXIe-5160 (2CH)"
    let deviceKey = "0x76D0C4C4"
    let driver = "ni-scope-daqmx 26.8.0.49388-0+f236"
    let mainFPGAPath = "ni5162/5162.cfg"
    let headerBytes = Int(PXIeTopazHeaderBytes)
    let payloadBytes = Int(PXIeTopazPayloadBytes)
    let payloadWords = Int(PXIeTopazPayloadBytes) / 4
    let signature = String(format: "0x%08X", PXIeTopazSignature)
    let buildWord = String(format: "0x%08X", PXIeTopazBuild)
    let sha256: String
    let payloadSHA256: String
    let loadedToDevice = false

    init(_ data: Data) throws {
        let valid = data.withUnsafeBytes {
            pxieIsTopazHeader($0.bindMemory(to: UInt8.self).baseAddress, $0.count) != 0
        }
        guard valid else {
            throw ScopeError("The file header or length does not match the NI-SCOPE MX 26.8.0f236 main image for the dual-channel 5160")
        }
        sha256 = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        payloadSHA256 = SHA256.hash(data: data.dropFirst(headerBytes))
            .map { String(format: "%02x", $0) }.joined()
        guard sha256 == Self.expectedSHA256, payloadSHA256 == Self.expectedPayloadSHA256 else {
            throw ScopeError("Main image SHA-256 verification failed. Check the original NI file and software version")
        }
    }

    static func inspect(_ url: URL) throws -> FirmwareReport {
        try FirmwareReport(boundedFile(url, maxMiB: 6))
    }
}
