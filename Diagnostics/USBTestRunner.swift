import AVFoundation
import Foundation
import UIKit
import os

enum USBMode: String, Sendable {
    case probes, smoke, suite, remote

    static func launch(_ args: [String]) -> USBMode? {
        if USBRemote.session(args) != nil { return .remote }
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
    var postExportMB: Double?
    var renderedFrames: UInt64?
    var liveLumaSamples: UInt64?
    var drawableRejectReason: [String:Int]?
    var idlePreviewFrames: UInt64?
    var idlePreviewWidth: Int?
    var idlePreviewHeight: Int?
    var idleSettleMS: Double?
    var peakFootprintMiB = 0.0
    var minAvailableMiB = 0.0
    var worstThermalLevel = 0
    var warnings = [String]()
    var displayScale: Float?
    var recoveryDeltaEV: Double?
    var thermal = SystemSnapshot.thermalStateName
    var frames = 0
    var settleMS: Double?
    var integratedSeconds = 0.0
    var capture: CaptureMetrics?
    var dng: [String: [Double]]?
    var linearP3: LinearP3Stats?
    var ramp: [String: Float]?
    var linearBlendMean: Float?
    var linearTrailPeak: Float?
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
    private struct Resources: Sendable {
        var peak = LRProcessFootprint()
        var free = os_proc_available_memory()
        var thermal = ProcessInfo.processInfo.thermalState.rawValue
        mutating func sample() {
            peak = max(peak,LRProcessFootprint())
            free = min(free,os_proc_available_memory())
            thermal = max(thermal,ProcessInfo.processInfo.thermalState.rawValue)
        }
    }
    private var source: CapturedStill?
    private var referenceExposure: Double?
    private var previewFailed = false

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
            if mode != .smoke {
                try await step("live_preview") {
                    surface.requestLuma(true)
                    defer { surface.requestLuma(false) }
                    try await switchTo(.wide)
                    let initial = surface.histogramNumber
                    for _ in 0..<40 {
                        try await Task.sleep(for: .milliseconds(50))
                        if let bins = surface.freshHistogram(after: initial), PreviewSurface.litLuma(bins) {
                            current.liveLumaSamples = bins.dropFirst(769).reduce(UInt64(0)) { $0 + UInt64($1) }
                            break
                        }
                    }
                    guard current.liveLumaSamples != nil, surface.drawableFailures == 0 else {
                        throw CameraFailure("Missing fresh Luma on the lit preview target.")
                    }
                }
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
        let complete = !report.steps.isEmpty && report.steps.allSatisfy { $0.status == "pass" }
        report.status = report.errors.isEmpty && complete ? "pass" : "fail"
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
        let resources = OSAllocatedUnfairLock(initialState: Resources())
        let monitor = Task.detached(priority: .utility) {
            while !Task.isCancelled {
                resources.withLock { $0.sample() }
                do { try await Task.sleep(for: .milliseconds(15)) } catch { return }
            }
        }
        defer { monitor.cancel() }
        do { try await action() }
        catch { current.errors.append(error.localizedDescription) }
        if ["wide_chrome","ultra_natural","trails","smooth","bulb_auto","bulb_iso35","bulb_5s","pro_recovery"].contains(name) {
            current.postExportMB = Double(LRProcessFootprint()) / 1_000_000
            let idleStart = ProcessInfo.processInfo.systemUptime
            await engine.flushPreview()
            surface.invalidate()
            let initial = surface.frameNumber
            let baseline = surface.renderedFrames
            // Let completed command handlers and ImageIO release their last references.
            for attempt in 0..<20 {
                try await Task.sleep(for: .milliseconds(50))
                if surface.frameNumber > initial, surface.renderedFrames > baseline,
                   LRProcessFootprint() < 275_000_000 { break }
                if attempt == 1 || attempt == 8 { LRReleaseExportMemory() }
            }
            let idle = Double(LRProcessFootprint()) / 1_000_000
            let preview = surface.delivery
            current.idleSettleMS = (ProcessInfo.processInfo.systemUptime - idleStart)*1000
            current.idlePreviewFrames = preview.count &- initial
            current.idlePreviewWidth = preview.width
            current.idlePreviewHeight = preview.height
            current.renderedFrames = surface.renderedFrames &- baseline
            current.drawableRejectReason = surface.drawableRejectReason
            if surface.renderedFrames <= baseline || surface.drawableFailures != 0 {
                previewFailed = true
                current.errors.append("Live preview stalled or drawable unavailable.")
            }
            if preview.count == initial || preview.width == 0 || preview.height == 0 {
                current.errors.append("No fresh viewfinder buffer at the idle checkpoint.")
            } else if preview.width >= 4032 && preview.height >= 3024 {
                current.warnings.append("Viewfinder still receiving full-size buffers at idle.")
            }
            current.idleFootprintMB = idle
            LogStore.shared.notice("USB \(name) idle footprint=\(idle) MB")
            if idle <= 0 { current.errors.append("Missing process footprint.") }
            if idle >= 300 { current.errors.append("Idle footprint remains at or above 300 MB.") }
        }
        monitor.cancel()
        await monitor.value
        let sample = resources.withLock { state in
            state.sample()
            return state
        }
        let maximum = sample.peak
        current.peakFootprintMiB = Double(maximum)/1_048_576
        current.minAvailableMiB = Double(sample.free)/1_048_576
        current.worstThermalLevel = sample.thermal
        if sample.thermal >= ProcessInfo.ThermalState.serious.rawValue || sample.free < 450_000_000 {
            current.errors.append("Thermal or available memory guard reached.")
        }
        for warning in current.warnings { LogStore.shared.warning("USB \(name) | \(warning)") }
        current.peakFootprintMB = Double(maximum) / 1_000_000
        LogStore.shared.notice("USB \(name) peak \(maximum) bytes (\(current.peakFootprintMiB) MiB)")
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
        if previewFailed || (name == "live_preview" && current.status != "pass") {
            throw CameraFailure("USB preview gate failed at " + name)
        }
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
                    if index == 2 {
                        line("ACTION", "Pan across a plumb edge in landscape, left and right for BOTH seven-second sweeps.")
                    }
                    let rows = try await lab.run(index, automated: true,surface: surface)
                    records += rows
                    if index == 2 {
                        let lenses = Set(rows.compactMap { $0["lens"] })
                        if rows.contains(where: { $0["continuousPreview"] != "true" }) {
                            previewFailed = true
                            current.errors.append("Calibration display or measurement interrupted.")
                        }
                        if lenses != Set(RearLens.allCases.map(\.title)) || !rows.allSatisfy(ReadoutTrace.accepted) {
                            current.errors.append("Rolling shutter needs a valid bidirectional fit on each lens.")
                        }
                    }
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

    @MainActor static func displayProbe() async throws -> Bool {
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
            if let seconds = current.image?.exposureSeconds, let iso = current.image?.iso {
                referenceExposure = seconds * iso
            }
            current.ramp = try autoreleasepool { try USBInspection.highlightRamp() }
        }
        try await step("wide_soft") {
            guard let source else { throw CameraFailure("Wide source unavailable.") }
            try await render(source, .heic, .soft)
        }
        try await step("wide_chrome") {
            defer { self.source = nil }
            guard let source else { throw CameraFailure("Wide source unavailable.") }
            try await render(source, .heic, .chrome)
            // Compare rendered pixels. Linear P3 samples intentionally precede the look.
            if let natural = report.steps.first(where: { $0.name == "wide_natural" })?.image,
               let soft = report.steps.first(where: { $0.name == "wide_soft" })?.image,
               let chrome = current.image, natural.modeFraction < 0.95,
               natural.rgbHistogram == soft.rgbHistogram || natural.rgbHistogram == chrome.rgbHistogram ||
               soft.rgbHistogram == chrome.rgbHistogram {
                current.errors.append("Two different HEIC looks produced identical rendered histograms.")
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
        try await step("trails") {
            try await long(.lightTrails)
            current.linearTrailPeak = try autoreleasepool { try USBInspection.verifyTrail() }
        }
        try await step("smooth") {
            try await long(.motionSmooth)
            current.linearBlendMean = try autoreleasepool { try USBInspection.verifyBlend() }
        }
        try await step("bulb_auto") { try await long(.lowLightBulb) }
        try await step("bulb_iso35") { try await long(.lowLightBulb, iso: 35) }
        try await step("bulb_5s") { try await long(.lowLightBulb,seconds: 5) }
        // No start(), session reset, retry or stabilization delay here.
        try await step("pro_recovery") {
            let still = try await engine.take(CapturePlan(format: .heic), controls: Controls(), orientation: 1, location: nil)
            try await render(still, .heic, .natural)
            guard still.shot.reading.seconds < 0.2, let measured = current.image?.exposureSeconds,
                  measured > 0, measured < 0.2, let iso = current.image?.iso,
                  let referenceExposure, referenceExposure > 0 else {
                throw CameraFailure("PRO retained the Bulb exposure or lost EXIF.")
            }
            let delta = log2(measured*iso/referenceExposure)
            current.recoveryDeltaEV = delta
            if abs(delta) > 1 { current.errors.append("Recovery exposure shifted by over one stop. Check scene stability.") }
        }
    }

    private func switchTo(_ lens: RearLens) async throws {
        try await engine.start(lens, controls: Controls(), surface: surface)
        surface.invalidate()
        let initial = surface.renderedFrames
        for _ in 0..<50 {
            try await Task.sleep(for: .milliseconds(50))
            if surface.renderedFrames > initial || surface.drawableFailures != 0 { break }
        }
        current.renderedFrames = surface.renderedFrames &- initial
        current.drawableRejectReason = surface.drawableRejectReason
        guard surface.renderedFrames > initial, surface.drawableFailures == 0 else {
            previewFailed = true
            throw CameraFailure("No completed live frame after camera start.")
        }
    }

    private func render(_ original: CapturedStill, _ format: OutputKind, _ look: ZeroProcessLook) async throws {
        let shot = original.shot
        let plan = CapturePlan(lens: shot.plan.lens, format: format, look: look, edr: look == .soft)
        let still = CapturedStill(photo: original.photo, shot: Shot(plan: plan, orientation: shot.orientation,
            reading: shot.reading, location: nil, date: shot.date))
        current.frames = 1
        let latency = await engine.lastStillSettleMS
        current.settleMS = latency
        // All four Wide exports share one immutable shutter release. Reuse
        // its tag values without serializing another DNG for each sidecar.
        if let source, source.photo === original.photo, let tags = report.steps.first(where: { $0.name == "wide_raw" })?.dng {
            current.dng = tags
        } else {
            current.dng = try autoreleasepool { try USBInspection.dng(still) }
        }
        let url = images.appending(path: "\(current.name).\(format.rawValue.lowercased())")
        _ = try await exporter.writeStill(still, to: url)
        let stats = await exporter.linearP3
        try inspect(url, stats)
    }

    private func inspect(_ url: URL, _ stats: LinearP3Stats?) throws {
        current.linearP3 = stats
        line("ARTIFACT", "path=images/\(url.lastPathComponent)")
        let image = try autoreleasepool { try USBInspection.inspect(url, stats: stats) }
        current.image = image
        let expectedDepth = url.pathExtension == "heic" ? 10 : 16
        if image.depth != expectedDepth || image.width != 4032 || image.height != 3024 ||
            image.orientation != 1 || (image.iso ?? 0) <= 0 || (image.exposureSeconds ?? 0) <= 0 {
            current.errors.append("Unexpected depth, orientation, gate or EXIF in \(image.file).")
        }
        if image.whiteFraction > 0.05 { current.warnings.append("More than 5% near-white pixels in \(image.file).") }
        if image.brightFraction > 0.05 && image.whiteFraction <= 0.05 {
            current.warnings.append("Over 5% at RGB 245 or brighter. Check for lost highlight texture below the white cutoff.")
        }
        if image.modeFraction > 0.20 {
            current.warnings.append("Over 20% of the preview at code \(image.modeCode). Check saturation or a uniform scene.")
        }
        line("ARTIFACT", "path=images/preview_\(current.name).png")
        line("ARTIFACT", "path=images/\(current.name).json")
    }

    private func long(_ style: LongExpStyle, iso: Double? = nil, seconds: Int = 3) async throws {
        var options = LongSettings()
        options.style = style
        options.seconds = seconds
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
        let image: LongImage
        do {
            guard let result = try await engine.exposeLong(plan: CapturePlan(format: .heic), controls: controls,
                orientation: 1, location: nil, options: options, control: control, fixed: nil) else {
                throw CameraFailure("No integrated exposure delivered.")
            }
            image = result
        } catch {
            guard options.raw, control.metrics.daylightBlocked, control.progress.count == 0 else { throw error }
            current.status = "blocked"
            current.warnings.append("Daylight guard blocked Bulb. RAW bracket still needs a dark-scene run.")
            return
        }
        current.integratedSeconds = image.effective
        let metrics = control.metrics
        if metrics.outOfBuffers != 0 { current.errors.append("Camera buffer starvation.") }
        if options.raw {
            if metrics.observedFormat != "bgg4" || image.frames != seconds ||
                metrics.wordToDNG != 0.25 || metrics.measuredFrames != seconds ||
                !metrics.frameSeconds.allSatisfy({ abs($0-1) <= 0.02 }) || abs(metrics.measuredSeconds - Double(seconds)) > 0.06 {
                current.errors.append("Expected \(seconds) one-second 14-bit Wide Bayer frames.")
            }
            if metrics.bracketErrors != 0 || metrics.brackets.reduce(0,+) != seconds ||
                (seconds == 5 && metrics.brackets.count < 2) {
                current.errors.append("Incomplete or rejected consecutive RAW brackets.")
            }
            let times = metrics.rawTimestamps
            if !LongMath.validBracket(times,expected: image.frames,groups: metrics.brackets) {
                current.errors.append("Missing or irregular one-second RAW bracket timestamps.")
            }
            let target = iso ?? metrics.requestedISO ?? 0
            if metrics.frameISO.count != seconds || !metrics.frameISO.allSatisfy({ LongSettings.matchesISO($0,target: target) }) {
                current.errors.append("RAW EXIF does not confirm the requested ISO.")
            }
        } else {
            if metrics.fps < options.targetFPS {
                if metrics.startThermal >= ProcessInfo.ThermalState.fair.rawValue {
                    current.status = "thermal-degraded"
                } else {
                    current.status = metrics.startPressure >= CapturePressure.fair.rawValue ? "pressure-degraded" : "exposure-limited"
                }
                current.warnings.append("Started at \(metrics.fps) fps, pressure=\(metrics.startPressure) thermal=\(metrics.startThermal). \(options.targetFPS) fps gate untested.")
            }
            let expected = metrics.fps*options.seconds
            let period = 1.0/Double(max(metrics.fps,1))
            let size = metrics.batchSize
            if metrics.gpuBatches != (expected+size-1)/size || metrics.queuedFrames != 0 || metrics.gpuSeconds <= 0 {
                current.errors.append("Unexpected GPU batch count or undrained video queue.")
            }
            if metrics.batchMS.count != metrics.gpuBatches || metrics.batchMS.contains(where: { !$0.isFinite || $0 <= 0 }) {
                current.errors.append("Incomplete GPU timing trace.")
            } else if metrics.fullBatchMS.count != expected/size || metrics.fullBatchMS.isEmpty {
                current.errors.append("Missing complete GPU batches.")
            } else {
                let sorted = metrics.fullBatchMS.sorted()
                let p95 = sorted[Int(ceil(Double(sorted.count)*0.95))-1]
                let budget = 900 * Double(size) * period
                if p95 >= budget {
                    current.errors.append("\(style.title) full batch p95 \(p95) ms exceeds \(budget) ms at \(metrics.fps) fps.")
                }
            }
            if metrics.spilledFrames > 0 {
                current.errors.append("Temporary video staging used for \(metrics.spilledFrames) frames. Check sustained throughput.")
            }
            if metrics.fps <= 0 || metrics.currentFPS != metrics.fps || image.frames != expected ||
                metrics.deliveredFrames != expected || metrics.dropped != 0 || metrics.maxFrameGapMS > 1500*period ||
                (metrics.minFrameGapMS ?? 0) < 500*period ||
                abs(metrics.ptsSpanSeconds-Double(expected-1)*period) > 0.75*period {
                current.errors.append("Expected \(expected) consecutive frames at \(metrics.fps) fps with no drops.")
            }
            if metrics.measuredFrames != image.frames || abs(metrics.measuredSeconds-image.effective) > 0.00001 {
                current.errors.append("Accepted frame count and integrated time disagree.")
            }
            let requestedGain = metrics.requestedISO ?? 0
            let requested = metrics.requestedShutter ?? 0
            if requested <= 0 || metrics.lockSamples < 30 || metrics.maxShutterDriftMS > 1000*LongPace.tolerance(requested) || metrics.maxISODrift > 1 ||
                requestedGain <= 0 || abs((metrics.measuredISO ?? 0) - requestedGain) > max(1,0.01*requestedGain) ||
                !LongPace.matches(metrics.lockedShutter ?? 0,target: requested,fps: metrics.fps) {
                current.errors.append("Video exposure differs from the metered lock.")
            }
        }
        if options.raw && abs(image.effective - Double(seconds)) > 0.1*Double(seconds) {
            current.errors.append("Integrated shutter time outside 10% tolerance.")
        }
        let stats = try autoreleasepool { try USBInspection.linear(image) }
        if style == .motionSmooth, stats.peak > 16 || stats.minimum.contains(where: { $0 < -4 }) {
            current.errors.append("Unexpected linear blend range.")
        }
        let url = images.appending(path: "\(current.name).heic")
        current.displayScale = image.displayScale(image.shot.plan.ratio.crop(.gate))
        try await exporter.writeLong(image, to: url)
        try inspect(url, stats)
        guard let exported = current.image else { throw CameraFailure("Missing long exposure metrics.") }
        if let excess = metrics.meterExcessEV, excess >= 1 {
            current.warnings.append("Capture exceeded the meter by \(String(format: "%.2f",excess)) EV. Use a darker scene or physical ND.")
        }
        if !image.validExposure(exported.exposureSeconds ?? 0) ||
            abs((exported.iso ?? 0) - image.shot.reading.iso) > 1 {
            current.errors.append("Long exposure metadata differs from the captured frames.")
        }
        if !exported.missingLongTags.isEmpty {
            current.errors.append("Missing LONG EXP tags \(exported.missingLongTags)")
        }
        if options.raw && (stats.median.min() ?? 0) > Float(image.frames)*0.85 {
            current.warnings.append("Bulb input dominated by saturation. Use a darker scene to assess low light.")
        }
    }
}
