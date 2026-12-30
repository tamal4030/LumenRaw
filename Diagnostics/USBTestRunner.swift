import AVFoundation
import Foundation
import UIKit
import os

enum USBMode: String, Sendable {
    case probes, smoke, suite

    static func launch(_ args: [String]) -> USBMode? {
        if args.contains("--usb-suite") { return .suite }
        if args.contains("--usb-smoke") { return .smoke }
        if args.contains("--usb-probes") { return .probes }
        return nil
    }
}

private struct USBStep: Encodable {
    let name: String
    var status = "pass"
    var seconds = 0.0
    var peakFootprintMB = 0.0
    var idleFootprintMB: Double?
    var thermal = SystemSnapshot.thermalStateName
    var frames = 0
    var settleMS: Double?
    var integratedSeconds = 0.0
    var capture: CaptureMetrics?
    var dng: [String: [Double]]?
    var linearP3: LinearP3Stats?
    var ramp: [String: Float]?
    var linearBlendMean: Float?
    var image: USBImageMetrics?
    var errors = [String]()
}

private struct USBReport: Encodable {
    let runID: String
    let mode: String
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    let device = SystemSnapshot.read()
    var status = "running"
    var steps = [USBStep]()
    var errors = [String]()
}

private struct USBManifest: Encodable {
    let runID: String
    let status: String
    let files: [String: Int]
}

actor USBTestRunner {
    private let executor = DispatchSerialQueue(label: "com.lumenraw.usb", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }
    private let engine: CameraEngine
    private let surface: PreviewSurface
    private let exporter = PhotoExporter()
    private let lab = CalibrationLab()
    private let id = UUID().uuidString
    private let root = URL.documentsDirectory.appending(path: "USBDiagnostics", directoryHint: .isDirectory)
    private var folder: URL { root.appending(path: id, directoryHint: .isDirectory) }
    private var images: URL { folder.appending(path: "images", directoryHint: .isDirectory) }
    private var records = [ProbeRow]()
    private var current = USBStep(name: "startup")
    private lazy var report = USBReport(runID: id, mode: mode.rawValue)
    private let mode: USBMode
    private let peak = OSAllocatedUnfairLock(initialState: UInt64(0))
    private var source: CapturedStill?
    private var naturalPeak: Float?
    private var naturalWhite: Double?

    init(engine: CameraEngine, surface: PreviewSurface, mode: USBMode) {
        self.engine = engine
        self.surface = surface
        self.mode = mode
    }

    private func line(_ type: String, _ fields: String) {
        let line = "[USB_TEST_\(type)] run_id=\(id) \(fields)"
        LRUSBLine(line)
        LogStore.shared.notice(line)
    }

    private func prepare() throws {
        let manager = FileManager.default
        try manager.createDirectory(at: images, withIntermediateDirectories: true)
        let keys: Set<URLResourceKey> = [.creationDateKey, .isDirectoryKey, .isSymbolicLinkKey]
        let old = try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys))
            .compactMap { file -> (URL, Date)? in
                guard file.lastPathComponent != id, UUID(uuidString: file.lastPathComponent) != nil,
                      let values = try? file.resourceValues(forKeys: keys),
                      values.isDirectory == true, values.isSymbolicLink != true else { return nil }
                return (file, values.creationDate ?? .distantPast)
            }.sorted { $0.1 > $1.1 }
        for (directory, _) in old.dropFirst() { try manager.removeItem(at: directory) }
        try LogStore.shared.beginDiagnosticLog(folder.appending(path: "session.log"))
    }

    private func publish() throws {
        try USBInspection.write(report, to: folder.appending(path: "report.json"))
        try USBInspection.write(records, to: folder.appending(path: "probes.json"))
        var files = [String: Int]()
        for dir in [folder, images] {
            for file in try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey]) {
                let values = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
                let name = (dir == images ? "images/" : "") + file.lastPathComponent
                files[name] = values.fileSize
            }
        }
        let manifest = USBManifest(runID: id, status: report.status, files: files)
        try USBInspection.write(manifest, to: root.appending(path: "latest.json"))
    }

    func run() async {
        do {
            try prepare()
            line("START", "mode=\(mode.rawValue)")
            try publish()
            guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
                throw CameraFailure("Camera access denied.")
            }
            try await engine.start(.wide, controls: Controls(), surface: surface)
            if mode != .smoke {
                await engine.stop()
                try await probes()
            }
            if mode != .probes {
                try await smoke()
            }
        } catch {
            report.errors.append(error.localizedDescription)
            LogStore.shared.error("USB test | \(error.localizedDescription)")
        }
        source = nil
        await engine.stop()
        report.status = report.errors.isEmpty && !report.steps.isEmpty ? "pass" : "fail"
        do {
            line("ARTIFACT", "path=report.json")
            line("ARTIFACT", "path=probes.json")
            line("ARTIFACT", "path=session.log")
            try LogStore.shared.endDiagnosticLog()
            try publish()
        } catch {
            report.status = "fail"
            LogStore.shared.error("USB output | \(error.localizedDescription)")
        }
        line("DONE", "status=\(report.status)")
    }

    private func step(_ name: String, _ action: () async throws -> Void) async throws {
        try Task.checkCancellation()
        current = USBStep(name: name)
        line("STEP", "name=\(name) status=running")
        let start = ProcessInfo.processInfo.systemUptime
        peak.withLock { $0 = LRProcessFootprint() }
        let monitor = Task.detached(priority: .utility) { [peak] in
            while !Task.isCancelled {
                let value = LRProcessFootprint()
                peak.withLock { $0 = max($0, value) }
                do { try await Task.sleep(for: .milliseconds(15)) } catch { return }
            }
        }
        defer { monitor.cancel() }
        do { try await action() }
        catch { current.errors.append(error.localizedDescription) }
        if ["wide_flat","ultra_natural","trails","smooth","bulb_auto","bulb_iso35","pro_recovery"].contains(name) {
            await engine.flushPreview()
            // Let completed command handlers and ImageIO release their last references.
            for attempt in 0..<20 {
                try await Task.sleep(for: .milliseconds(50))
                if LRProcessFootprint() < 300_000_000 { break }
                if attempt == 4 || attempt == 12 { LRReleaseExportMemory() }
            }
            let idle = Double(LRProcessFootprint()) / 1_000_000
            current.idleFootprintMB = idle
            LogStore.shared.notice("USB \(name) idle footprint=\(idle) MB")
            if idle >= 300 { current.errors.append("Idle footprint remains at or above 300 MB.") }
        }
        monitor.cancel()
        await monitor.value
        let maximum = peak.withLock { max($0, LRProcessFootprint()) }
        current.peakFootprintMB = Double(maximum) / 1_000_000
        if maximum >= UInt64(LongSettings.peakLimit) {
            current.errors.append("Peak footprint reached the 1450 MiB limit.")
        }
        current.seconds = ProcessInfo.processInfo.systemUptime - start
        current.thermal = SystemSnapshot.thermalStateName
        if !current.errors.isEmpty {
            current.status = "fail"
            for message in current.errors {
                report.errors.append("\(name) | \(message)")
                LogStore.shared.error("USB \(name) | \(message)")
            }
        }
        report.steps.append(current)
        line("STEP", "name=\(name) status=\(current.status) seconds=\(current.seconds)")
        try publish()
    }

    private func probes() async throws {
        let battery = await MainActor.run {
            let old = UIDevice.current.isBatteryMonitoringEnabled
            UIDevice.current.isBatteryMonitoringEnabled = true
            return old
        }
        do {
            let names = ["packing_format_overscan_opcodes", "iso_noise", "rolling_shutter", "stream_30fps", "stream_15fps"]
            for (index, name) in names.enumerated() {
                try await step(name) {
                    let rows = try await lab.run(index, automated: true)
                    records += rows
                    current.frames = rows.compactMap { $0["received"].flatMap(Int.init) }.reduce(0, +)
                    if rows.contains(where: { ($0["outOfBuffers"].flatMap(Int.init) ?? 0) > 0 }) {
                        current.errors.append("Camera buffer starvation.")
                    }
                }
            }
            try await step("display_restore") {
                let ok = try await Self.displayProbe()
                records.append(["probe":"7", "brightnessRestored":String(ok)])
                if !ok { current.errors.append("Brightness did not return to the starting value.") }
            }
            for n in 1...7 where !records.contains(where: { $0["probe"] == String(n) }) {
                report.errors.append("Missing Day 1 probe \(n).")
            }
        } catch {
            await MainActor.run { UIDevice.current.isBatteryMonitoringEnabled = battery }
            throw error
        }
        await MainActor.run { UIDevice.current.isBatteryMonitoringEnabled = battery }
    }

    @MainActor private static func displayProbe() async throws -> Bool {
        let power = ExposurePower()
        power.start()
        defer {
            power.restore()
            UIApplication.shared.isIdleTimerDisabled = true
        }
        power.dim()
        try await Task.sleep(for: .seconds(3))
        return await power.restoreAndVerify()
    }

    private func smoke() async throws {
        try await step("highlight_neutrality") {
            current.ramp = try autoreleasepool { try USBInspection.neutrality() }
        }
        try await step("wide_raw") {
            try await switchTo(.wide)
            let still = try await engine.take(CapturePlan(), controls: Controls(), orientation: 1, location: nil)
            source = still
            try await render(still, .raw, .natural)
        }
        try await step("wide_natural") {
            guard let source else { throw CameraFailure("Wide source unavailable.") }
            try await render(source, .heic, .natural)
            naturalPeak = current.linearP3?.peak
            naturalWhite = current.image?.whiteFraction
            current.ramp = try autoreleasepool { try USBInspection.highlightRamp() }
        }
        try await step("wide_tiff") {
            guard let source else { throw CameraFailure("Wide source unavailable.") }
            try await render(source, .tiff, .natural)
        }
        try await step("wide_flat") {
            defer { self.source = nil }
            guard let source else { throw CameraFailure("Wide source unavailable.") }
            try await render(source, .heic, .flat)
            guard let naturalPeak, let flat = current.linearP3?.peak,
                  naturalPeak <= flat * 1.001 + 0.00001 else {
                throw CameraFailure("Natural linear peak exceeds the same-frame Flat ceiling.")
            }
            if let naturalWhite, let flatWhite = current.image?.whiteFraction, naturalWhite > flatWhite + 0.002 {
                current.errors.append("Natural produced excess near-white pixels compared with Flat.")
            }
        }
        try await step("ultra_natural") {
            try await switchTo(.ultraWide)
            let still = try await engine.take(CapturePlan(lens: .ultraWide, format: .heic), controls: Controls(),
                                              orientation: 1, location: nil)
            try await render(still, .heic, .natural)
            guard current.image?.width == 4032, current.image?.height == 3024 else {
                throw CameraFailure("Ultra Wide active gate mismatch.")
            }
        }
        try await switchTo(.wide)
        try await step("trails") { try await long(.lightTrails) }
        try await step("smooth") {
            try await long(.motionSmooth)
            current.linearBlendMean = try autoreleasepool { try USBInspection.verifyBlend() }
        }
        try await step("bulb_auto") { try await long(.lowLightBulb) }
        try await step("bulb_iso35") { try await long(.lowLightBulb, iso: 35) }
        // No start(), session reset, retry or stabilization delay here.
        try await step("pro_recovery") {
            let still = try await engine.take(CapturePlan(format: .heic), controls: Controls(), orientation: 1, location: nil)
            try await render(still, .heic, .natural)
            guard still.shot.reading.seconds < 0.2, let measured = current.image?.exposureSeconds,
                  measured > 0, measured < 0.2 else {
                throw CameraFailure("PRO retained the Bulb exposure.")
            }
        }
    }

    private func switchTo(_ lens: RearLens) async throws {
        try await engine.start(lens, controls: Controls(), surface: surface)
        try await Task.sleep(for: .milliseconds(500))
    }

    private func render(_ original: CapturedStill, _ format: OutputKind, _ look: ZeroProcessLook) async throws {
        let shot = original.shot
        let plan = CapturePlan(lens: shot.plan.lens, format: format, look: look)
        let still = CapturedStill(photo: original.photo, shot: Shot(plan: plan, orientation: shot.orientation,
            reading: shot.reading, location: nil, date: shot.date))
        current.frames = 1
        let latency = await engine.lastStillSettleMS
        current.settleMS = latency
        current.dng = try autoreleasepool { try USBInspection.dng(still) }
        let url = images.appending(path: "\(current.name).\(format.rawValue.lowercased())")
        _ = try await exporter.writeStill(still, to: url)
        let stats = await exporter.linearP3
        try inspect(url, stats)
    }

    private func inspect(_ url: URL, _ stats: LinearP3Stats?) throws {
        current.linearP3 = stats
        line("ARTIFACT", "path=images/\(url.lastPathComponent)")
        current.image = try USBInspection.inspect(url, stats: stats)
        line("ARTIFACT", "path=images/preview_\(current.name).jpg")
        line("ARTIFACT", "path=images/\(current.name).json")
    }

    private func long(_ style: LongExpStyle, iso: Double? = nil) async throws {
        var options = LongSettings()
        options.style = style
        options.seconds = 3
        options.tripod = style == .lowLightBulb
        options.diagnostic = true
        let control = ExposureControl()
        defer {
            current.capture = control.metrics
            current.settleMS = control.metrics.settleMS
            current.frames = control.progress.count
        }
        let controls = Controls(iso: iso)
        // Pass ISO directly to the bracket. Applying ISO-only controls here
        // would start PRO companion metering just before the capture.
        if !options.raw { try await engine.apply(controls) }
        guard let image = try await engine.exposeLong(plan: CapturePlan(format: .heic), controls: controls,
            orientation: 1, location: nil, options: options, control: control, fixed: nil) else {
            throw CameraFailure("No integrated exposure delivered.")
        }
        current.integratedSeconds = image.effective
        let metrics = control.metrics
        if metrics.outOfBuffers != 0 { current.errors.append("Camera buffer starvation.") }
        if options.raw {
            if metrics.observedFormat != "bgg4" || image.frames != 3 ||
                metrics.wordToDNG != 0.25 || metrics.measuredFrames != 3 ||
                !metrics.frameSeconds.allSatisfy({ abs($0-1) <= 0.02 }) || abs(metrics.measuredSeconds - 3) > 0.06 {
                current.errors.append("Expected three one-second 14-bit Wide Bayer frames.")
            }
            let target = iso ?? image.shot.reading.iso
            if metrics.frameISO.count != 3 || !metrics.frameISO.allSatisfy({ LongSettings.matchesISO($0,target: target) }) {
                current.errors.append("RAW EXIF does not confirm the requested ISO.")
            }
        } else {
            if metrics.fps != 30 || image.frames != 90 || metrics.deliveredFrames != 90 ||
                metrics.dropped != 0 || metrics.maxFrameGapMS > 50 ||
                abs(metrics.ptsSpanSeconds-89.0/30) > 0.025 {
                current.errors.append("Expected 90 consecutive frames at 30 fps with no drops.")
            }
            if metrics.measuredFrames != 90 || abs(metrics.measuredSeconds-image.effective) > 0.00001 ||
                abs((metrics.lockedShutter ?? 0)-LongPace.exposure(30)) > 0.0005 {
                current.errors.append("Video exposure differs from the 30 fps shutter contract.")
            }
        }
        if abs(image.effective - 3) > 0.30 {
            current.errors.append("Integrated shutter time outside 10% tolerance.")
        }
        let stats = try autoreleasepool { try USBInspection.linear(image) }
        if style == .motionSmooth, stats.peak > 16 || stats.minimum.contains(where: { $0 < -4 }) {
            current.errors.append("Unexpected linear blend range.")
        }
        let url = images.appending(path: "\(current.name).heic")
        try await exporter.writeLong(image, to: url)
        try inspect(url, stats)
    }
}
