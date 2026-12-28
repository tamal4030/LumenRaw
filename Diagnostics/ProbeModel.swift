import AVFoundation
import Foundation
import Observation
import UIKit
import os

@MainActor
@Observable
final class ProbeModel {
    private let worker = ProbeWorker()
    private let motion = MotionProbe()
    private var task: Task<Void, Never>?

    private(set) var system = SystemSnapshot.read()
    private(set) var result: ProbeResult?
    private(set) var step = "Ready"
    private(set) var progress = 0.0
    private(set) var message: String?
    private(set) var copied = false

    var running: Bool { task != nil }

    func start() {
        guard task == nil else { return }
        message = nil
        copied = false
        task = Task {
            defer { task = nil }
            do {
                result = try await collect()
                update("Report ready", 1)
                ProbeLog.logger.notice("LUMENRAW | REPORT READY")
            } catch is CancellationError {
                message = result == nil ? "Probe stopped." : "Probe stopped. Showing the previous report."
                ProbeLog.logger.notice("LUMENRAW | PROBE STOPPED")
            } catch {
                message = "Could not create the report. \(error.localizedDescription)"
                ProbeLog.logger.error("LUMENRAW | REPORT ERROR | \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func cancel() {
        guard let task else { return }
        task.cancel()
        step = "Stopping after the current check"
    }

    func copy() {
        guard let result, !running else { return }
        UIPasteboard.general.string = String(decoding: result.json.data, as: UTF8.self)
        copied = true
    }

    private func update(_ text: String, _ fraction: Double) {
        step = text
        progress = fraction
        ProbeLog.logger.notice("LUMENRAW | \(text, privacy: .public)")
    }

    private func authorization() async -> String {
        if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .video)
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return "authorized"
        case .denied: return "Camera access denied"
        case .restricted: return "Camera access restricted"
        case .notDetermined: return "Camera permission pending"
        @unknown default: return "Unknown camera authorization"
        }
    }

    private func collect() async throws -> ProbeResult {
        let start = Date()
        update("Checking camera access", 0.04)
        let permission = await authorization()
        try Task.checkCancellation()
        system = SystemSnapshot.read()
        update("Set the phone down", 0.10)
        try await Task.sleep(for: .seconds(2))
        update("Measuring motion for 3 seconds", 0.21)
        let sample = try await motion.measure()
        try Task.checkCancellation()

        var cameras: [CameraReport] = []
        for lens in RearLens.allCases {
            update("Inspecting \(lens.title)", lens == .wide ? 0.43 : 0.53)
            cameras.append(await worker.inspect(lens, authorization: permission))
            try Task.checkCancellation()
        }

        update("Checking Metal and ImageIO", 0.63)
        let metal = await worker.graphics()
        let types = await worker.destinations()
        let canWriteHEIC = types.contains { $0.format == "HEIC" && $0.destinationCreated }
        let sizes = [
            PixelSize(width: 4_032, height: 3_024),
            PixelSize(width: 11_520, height: 8_640),
            PixelSize(width: 12_000, height: 9_000),
            PixelSize(width: 16_384, height: 12_288)
        ]
        var tests: [HEICCheck] = []
        for (index, size) in sizes.enumerated() {
            try Task.checkCancellation()
            update("Testing HEIC at \(size.label)", 0.68 + Double(index) * 0.08)
            let test = await worker.inspectHEIC(size, imageIOAvailable: canWriteHEIC)
            tests.append(test)
            ProbeLog.logger.notice("HEIC \(size.width) | \(test.imageIO.status, privacy: .public)")
        }
        try Task.checkCancellation()
        update("Preparing JSON", 0.97)
        let report = ProbeReport(
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
            startedAt: start, completedAt: Date(), system: system,
            cameraAuthorization: permission, cameras: cameras, metal: metal, motion: sample,
            encoders: EncoderReport(destinations: types, heicTests: tests)
        )
        let encoded = try await worker.encode(report)
        try Task.checkCancellation()
        return encoded
    }
}
