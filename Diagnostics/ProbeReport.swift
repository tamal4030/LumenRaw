import CoreTransferable
import Foundation
import UniformTypeIdentifiers

struct ProbeReport: Encodable, Sendable {
    let schemaVersion = 1
    let application = "LumenRaw"
    let appVersion: String
    let startedAt: Date
    let completedAt: Date
    let system: SystemSnapshot
    let cameraAuthorization: String
    let cameras: [CameraReport]
    let metal: MetalReport?
    let motion: MotionReport
    let encoders: EncoderReport

    var needsReview: Bool {
        metal?.canCreateComputeEncoder != true || cameras.contains { $0.photoOutput == nil }
            || motion.status != "complete"
            || encoders.heicTests.contains { $0.imageIO.status != "verified" }
    }
}

struct JSONReport: Transferable {
    let data: Data

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .json) { (report: JSONReport) in report.data }
            .suggestedFileName("LumenRaw-Report.json")
    }
}

struct ProbeResult: Sendable {
    let report: ProbeReport
    let json: JSONReport
}

/// Serializes camera configuration, GPU resource queries and high-memory encodes.
/// Only immutable results cross the boundary to SwiftUI.
actor ProbeWorker {
    func graphics() -> MetalReport? {
        autoreleasepool { MetalReport.read() }
    }

    func encode(_ report: ProbeReport) throws -> ProbeResult {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(report)
        return ProbeResult(report: report, json: JSONReport(data: data))
    }
}
