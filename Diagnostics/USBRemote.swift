import CryptoKit
import Foundation
import ImageIO
import os

private struct USBResult: Encodable {
    let id: String
    let sequence: Int
    var op = ""
    var status = "pass"
    var errors = [String]()
    var state = USBCommand.Fields()
    var capabilities = USBCommand.Fields()
    var captures = [CaptureMetrics]()
    var probes = [ProbeRow]()
    var histogram = [UInt32]()
    var drawableRejectReason = [String:Int]()
    var images = [USBCommand.Fields]()
    var peakBytes = LRProcessFootprint()
    var elapsed = 0.0
    var idleBytes: UInt64?
    var boundaryMS = [Double]()
    var stressMeansMS = [Double]()
    var worstThermal = ProcessInfo.processInfo.thermalState.rawValue
    var assetsBefore: Int?
    var assetsAfter: Int?
    var captureDuty: Double?
    var cooldownSeconds: Double?
    var captureSeconds: Double?
    var integrationSeconds: Double?
    var exportSeconds: Double?
    var idleSeconds: Double?
    var cadenceChange: String?
}

private struct USBFile: Encodable {
    let name: String
    let bytes: Int
    let sha256: String

    static func digest(_ url: URL) throws -> USBFile {
        let reader = try FileHandle(forReadingFrom: url)
        defer { try? reader.close() }
        var hash = SHA256(), length = 0
        while let part = try reader.read(upToCount: 262144), !part.isEmpty {
            hash.update(data: part)
            length += part.count
        }
        guard length > 0 else { throw CameraFailure("Empty USB result.") }
        return USBFile(name: url.lastPathComponent, bytes: length,
                       sha256: hash.finalize().map { String(format: "%02x",$0) }.joined())
    }
}

@MainActor
final class USBRemote {
    nonisolated static func session(_ args: [String]) -> String? {
        guard let i = args.firstIndex(of: "--usb-remote"), i+1 < args.count,
              let id = UUID(uuidString: args[i+1]) else { return nil }
        return id.uuidString
    }

    private let m: CameraModel
    private let engine: CameraEngine
    private let exporter: PhotoExporter
    private let lab = CalibrationLab()
    private var asTIFF = false
    private var pinned: Reading?
    private var lastError = ""
    private var lastCode = ""
    private var lastFits = [String:(readout: Double,offset: Double)]()
    private var result = USBResult(id: "",sequence: 0)
    private var media = [URL]()
    private let files = FileManager.default
    private var root = URL.documentsDirectory
    private var ext: String { asTIFF ? "tiff" : m.plan.format.rawValue.lowercased() }
    private var bad: CameraFailure { USBCommand.invalid }

    init(_ model: CameraModel, _ camera: CameraEngine, _ writer: PhotoExporter) {
        m = model
        engine = camera
        exporter = writer
    }

    private var foreground = true
    private var restart = true
    private var stopTask: Task<Void,Never>?
    private var operation: Task<Void,Error>?
    private var generation = 0

    func scene(active: Bool, background: Bool) {
        foreground = active
        if background {
            interrupted()
            if stopTask == nil { stopTask = Task { await engine.stop() } }
        }
    }

    func interrupted() {
        generation &+= 1
        restart = true
        m.active = false
        operation?.cancel()
    }

    // Inactivity pauses the consumer. A camera interruption cancels only
    // the in-flight command. Never replay a command whose input was removed.
    private func ready() async throws {
        var retries = 0
        while true {
            try Task.checkCancellation()
            if let stop = stopTask {
                await stop.value
                stopTask = nil
            }
            let epoch = generation
            guard foreground else {
                try await Task.sleep(for: .milliseconds(100))
                continue
            }
            // A stopped session may still report the old interruption until
            // it is started again. Wait only while the camera is held.
            if await engine.interrupted, !(await engine.released) {
                restart = true
                try await Task.sleep(for: .milliseconds(100))
                continue
            }
            guard epoch == generation, foreground else { continue }
            if restart {
                do { try await start() }
                catch {
                    try Task.checkCancellation()
                    guard epoch == generation, foreground else { continue }
                    guard retries < 2 else { throw error }
                    retries += 1
                    try await Task.sleep(for: .milliseconds(250))
                    continue
                }
                guard epoch == generation, foreground else { continue }
                restart = false
            }
            return
        }
    }

    private func start() async throws {
        try Task.checkCancellation()
        guard foreground else { throw CancellationError() }
        try await engine.start(m.plan.lens,controls: m.controls,surface: m.surface)
        m.active = true
        try await Task.sleep(for: .milliseconds(650))
    }

    private func state() async {
        let p = m.plan, c = m.controls, l = m.long
        let sample = await engine.read()
        let thermal = ProcessInfo.processInfo.thermalState.rawValue
        let iso = l.pacing(pinned ?? sample ?? Reading(),controls: c,lens: p.lens,minimumFPS: 1).iso
        let key = DarkMaster.key(p.lens,iso: iso,bucket: thermal)
        func value(_ x: Double?) -> String { x.map { String($0) } ?? "auto" }
        result.capabilities = await engine.calibrationFormat()
        result.capabilities["silentRAW"] = String(await engine.silentMeterAvailable)
        result.capabilities["controls"] = USBCommand.controls.sorted().joined(separator: ",")
        result.capabilities["operations"] = USBCommand.allowed.keys.sorted().joined(separator: ",")
        result.state = [
            "mode":m.longMode ? "long" : "pro", "lens":p.lens == .wide ? "wide" : "uw",
            "resolution":p.high ? "48" : "12", "ratio":p.ratio.rawValue, "format":ext.uppercased(),
            "raw":String(ext == "dng"), "heic":String(ext == "heic"), "tiff":String(asTIFF),
            "edr":String(p.edr), "look":p.look.rawValue, "kelvin":value(c.kelvin), "tint":String(c.tint),
            "iso":value(c.iso), "shutter":value(c.shutter), "ev":String(c.ev), "focus":value(c.focus),
            "timer":String(m.timer), "style":["trails","smooth","bulb"][l.style.rawValue],
            "tripod":String(l.tripod), "seconds":String(l.seconds), "targetFPS":String(l.targetFPS),
            "persistence":l.comet ? "Decay" : "Permanent", "smooth":l.water ? "Preserve Water" : (l.tukey ? "Remove Crowds" : "Default"),
            "meteors":String(l.meteors), "physicalND":String(l.physicalND), "dark":String(l.useDark),
            "darkKey":key, "calibrated":String(l.raw && DarkMaster.load(key) != nil),
            "zebras":String(m.zebras), "scope":m.scope.rawValue, "thermal":SystemSnapshot.thermalStateName,
            "bytes":String(LRProcessFootprint()), "lastError":lastError, "rotation":String(m.rotation),
            "liveISO":value(sample?.iso), "liveShutter":value(sample?.seconds), "liveFocus":value(sample?.focus),
            "liveKelvin":value(sample?.kelvin), "liveTint":value(sample?.tint), "running":String(sample != nil)
        ]
        result.state["errorCode"] = lastCode
        result.state["renderedFrames"] = String(m.surface.renderedFrames)
        result.state["drawableFailures"] = String(m.surface.drawableFailures)
        result.state["previewFrames"] = String(m.surface.frameNumber)
        result.state["developingFrames"] = String(m.surface.developingFrames)
        result.state["calibrationFrames"] = String(m.surface.calibrationFrames)
        result.state["histogramNumber"] = String(m.surface.histogramNumber)
        result.drawableRejectReason = m.surface.drawableRejectReason
        for (key,count) in result.drawableRejectReason {
            result.state["drawableRejectReason." + key] = String(count)
        }
        result.state["checkpoint"] = String(await CheckpointStore.usb.available())
        result.state["checkpointBytes"] = String(await CheckpointStore.usb.storedBytes)
        if result.state["checkpoint"] == "true" {
            result.state["savedFrames"] = String(await CheckpointStore.usb.savedFrames)
        }
    }

    private func configure(_ cmd: USBCommand) async throws {
        var p = m.plan, c = m.controls, l = m.long, long = m.longMode
        var outputTIFF = asTIFF, timer = m.timer, scope = m.scope, z = m.zebras
        try cmd.configure(&p,&c,&l,&long,&outputTIFF,&timer,&scope,&z)
        if p.lens != m.plan.lens || c != m.controls || !long || !l.raw { pinned = nil }
        try await engine.start(p.lens,controls: c,surface: m.surface)
        m.plan = p
        m.controls = c
        m.longMode = long
        m.long = l
        m.long.physicalND = l.physicalND
        asTIFF = outputTIFF
        m.timer = timer
        m.scope = scope
        m.zebras = z
        m.surface.invalidate()
        try await Task.sleep(for: .milliseconds(700))
    }

    private func inspect(_ url: URL, _ shot: Shot, _ cmd: USBCommand, long: LongImage? = nil) async throws {
        var preImport: String?
        if cmd.flag("saveToPhotos") {
            let original = try USBFile.digest(url)
            preImport = original.sha256
            guard let item = try await m.album.importFile(url,shot: shot,identify: true) else { throw CameraFailure("Missing Photos asset ID.") }
            let pulled = try await m.album.original(item)
            defer { try? files.removeItem(at: pulled) }
            guard try USBFile.digest(pulled).sha256 == original.sha256 else { throw CameraFailure("Photos round trip SHA-256 mismatch.") }
            if files.fileExists(atPath: url.path) { try files.removeItem(at: url) }
            try files.moveItem(at: pulled,to: url)
        }
        let sourceOptions = [kCGImageSourceShouldCache:false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL,sourceOptions),
              let tags = CGImageSourceCopyPropertiesAtIndex(source,0,sourceOptions) as? [String:Any],
              let width = tags[kCGImagePropertyPixelWidth as String] as? Int,
              let height = tags[kCGImagePropertyPixelHeight as String] as? Int,
              tags[kCGImagePropertyGPSDictionary as String] == nil else { throw CameraFailure("Unreadable output or unexpected GPS.") }
        let plan = shot.plan
        let expected = plan.format == .raw ? PixelSize.gate : plan.ratio.crop(plan.dimensions).size
        let depth = tags[kCGImagePropertyDepth as String] as? Int ?? 0
        var row = ["file":url.lastPathComponent,"width":String(width),"height":String(height),"depth":String(depth),
                   "saveToPhotos":String(cmd.flag("saveToPhotos")),"iso":String(shot.reading.iso),"shutter":String(shot.reading.seconds)]
        if let preImport { row["preImportSHA256"] = preImport }
        if plan.format == .raw {
            let exif = tags[kCGImagePropertyExifDictionary as String] as? [String:Any]
            if let iso = (exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first {
                row["dngISO"] = iso.stringValue
            }
            let dng = try NativeDNG(Data(contentsOf: url,options: .alwaysMapped))
            if try !dng.hasUnknownNoiseReduction() { result.errors.append("DNG 50935 must be 0/0") }
        }
        if url.pathExtension == "tiff" && depth != 16 { result.errors.append("TIFF bit depth") }
        if let long {
            if long.elapsed > 0 { result.captureDuty = long.effective/long.elapsed }
            row["frames"] = String(long.frames)
            row["dark"] = String(long.dark)
            row["elapsed"] = String(long.elapsed)
            row["integrated"] = String(long.effective)
        }
        let heic = url.pathExtension == "heic"
        let map = heic ? GainMap.read(source) : nil
        row["gain"] = map?.label ?? "none"
        result.images.append(row)
        media.append(url)
        if plan.format != .raw && (width != expected.width || height != expected.height) { result.errors.append("Resolution mismatch") }
        if heic {
            let exif = tags[kCGImagePropertyExifDictionary as String] as? [String:Any]
            let sub = [kCGImagePropertyExifSubsecTime,kCGImagePropertyExifSubsecTimeOriginal,kCGImagePropertyExifSubsecTimeDigitized]
            if depth != 10 || (tags[kCGImagePropertyProfileName as String] as? String)?.contains("P3") != true ||
                sub.contains(where: { exif?[$0 as String] == nil }) { result.errors.append("Main10/P3/EXIF") }
            if let long, !long.validExposure(exif?[kCGImagePropertyExifExposureTime as String] as? Double ?? 0) {
                result.errors.append("Long EXIF exposure")
            }
            if let map {
                let ev = HEIFInspector.isoHeadroom(try Data(contentsOf: url,options: .alwaysMapped))
                if map.size != PixelSize(width: width/2,height: height/2) || (ev ?? 0) < GainPlanes.threshold {
                    result.errors.append("Invalid tmap")
                }
            } else if cmd.flag("requireHDR") { result.errors.append("Missing required tmap") }
        }
    }

    private func capture(_ cmd: USBCommand) async throws {
        let f = cmd.fields
        let calibration = cmd.op == "calibrate"
        let stopping = f["stopAfter"].flatMap(Int.init)
        let kill = cmd.flag("kill")
        let expectedFPS = f["expectedFPS"].flatMap(Int.init)
        let delay = m.timer
        var l = m.long
        l.usbTrace = true
        l.calibration = calibration
        l.stress30 = cmd.flag("stress30")
        l.bracketCap = f["bracketCap"].flatMap(Int.init)
        guard expectedFPS == nil || (m.longMode && !l.raw && !l.stress30 && !kill && stopping == nil),
              !calibration || (pinned != nil && l.raw && m.longMode),
              !m.longMode || (cmd.count == 1 && (l.seconds != 0 || stopping != nil || kill)),
              !l.stress30 || (m.longMode && !l.raw && l.seconds == 60 && stopping == nil && !kill),
              !kill || (m.longMode && !l.raw && l.seconds >= 60 && stopping == nil),
              !cmd.flag("requireHDR") || ext == "heic",
              !cmd.flag("expectBlocked") || (m.longMode && l.raw && !l.physicalND),
              l.bracketCap == nil || (l.raw && m.longMode),
              stopping == nil || (m.longMode && (l.seconds == 0 || (stopping ?? 0) < l.seconds)) else { throw bad }
        if m.longMode && !l.raw {
            // Let pressure subside between trials. Never change the target
            // to award a pass to a thermally downgraded exposure.
            let cooling = ProcessInfo.processInfo.systemUptime
            for _ in 0..<120 {
                if CapturePressure.current == .nominal { break }
                try await Task.sleep(for: .seconds(1))
            }
            result.cooldownSeconds = ProcessInfo.processInfo.systemUptime-cooling
        }
        try await ready()
        if await engine.read(meter: false) == nil { try await start() }
        if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
        try await ready()
        let angle = FinderGeometry.exif(m.rotation)
        if !m.longMode {
            for i in 0..<cmd.count {
                try await ready()
                let url = root.appending(path: "\(result.sequence)-\(i)").appendingPathExtension(ext)
                let still = try await engine.take(m.plan,controls: m.controls,orientation: angle,location: nil)
                _ = try await exporter.writeStill(still,to: url)
                try await inspect(url,still.shot,cmd)
            }
            return
        }
        let developing = m.surface.developingFrames
        let control = ExposureControl()
        defer {
            result.captures.append(control.metrics)
            if !calibration {
                pinned = nil
                m.long.physicalND = false
            }
        }
        if !calibration { await CheckpointStore.usb.clear() }
        let watch = Task {
            while control.exit == .running && !Task.isCancelled {
                if let stopping, control.progress.elapsed >= Double(stopping) {
                    control.end(cmd.flag("interrupt") ? .interrupted : .stop)
                    return
                }
                if kill, await CheckpointStore.usb.available() {
                    result.status = "checkpoint"
                    result.elapsed = control.progress.elapsed
                    result.captures = [control.metrics]
                    await state()
                    result.state["savedFrames"] = String(await CheckpointStore.usb.savedFrames)
                    let report = root.appending(path: "\(result.sequence).json")
                    try USBInspection.write(result,to: report)
                    try USBInspection.write([USBFile.digest(report)],to: root.appending(path: "\(result.sequence).done"))
                    // Leave enough time for transport and relaunch, even if
                    // the phone finishes the exposure before the host kills it.
                    return
                }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        defer { watch.cancel() }
        let image: LongImage?
        let captureStart = ProcessInfo.processInfo.systemUptime
        do {
            defer {
                result.captureSeconds = ProcessInfo.processInfo.systemUptime-captureStart
                result.integrationSeconds = control.progress.elapsed
            }
            image = try await engine.exposeLong(plan: m.plan,controls: m.controls,orientation: angle,
                location: nil,options: l,control: control,fixed: pinned)
        } catch {
            if control.metrics.daylightBlocked {
                lastCode = "bulb_daylight"
                lastError = error.localizedDescription
                if cmd.flag("expectBlocked") { result.status = "blocked"; return }
            }
            throw error
        }
        if kill && result.status == "checkpoint" { return }
        guard !cmd.flag("expectBlocked") && !kill else { throw CameraFailure("Expected block or kill did not occur.") }
        if calibration {
            guard control.progress.count == 5 else { throw CameraFailure("Dark calibration incomplete.") }
            m.long.useDark = true
            return
        }
        if cmd.flag("interrupt") {
            guard image == nil, await CheckpointStore.usb.available() else { throw CameraFailure("Checkpoint missing.") }
            return
        }
        guard let image else { throw CameraFailure("Missing long exposure.") }
        if !l.raw && m.surface.developingFrames <= developing {
            result.errors.append("No completed developing preview")
        }
        let metrics = control.metrics
        if metrics.dropped != 0 || metrics.outOfBuffers != 0 || metrics.spilledFrames != 0 ||
           metrics.bracketErrors > 0 || (metrics.registration?.missingShutterCoverage ?? 0) > 0 ||
           (l.useDark && !image.dark) { result.errors.append("Capture integrity") }
        let requiredFPS = expectedFPS ?? l.targetFPS
        if stopping == nil && (metrics.fps != requiredFPS || image.frames != l.seconds*requiredFPS) {
            if metrics.fps != requiredFPS {
                result.cadenceChange = metrics.startPressure == 0 ? "exposure-selected" : "start pressure or exposure"
            }
            result.errors.append("Degraded cadence or incomplete exposure")
        }
        if metrics.currentFPS != metrics.fps {
            result.cadenceChange = metrics.spilledFrames >= 3 && metrics.maxQueueFrames >= LongSettings.batchSize+2
                ? "in-run slowdown with backlog" : "in-run pressure slowdown"
        }
        if l.raw && stopping == nil {
            if metrics.bracketRetries > 0 { result.errors.append("Recovered -11800 during Bulb") }
            if image.frames >= 30 && image.effective < 0.8*image.elapsed { result.errors.append("Bulb duty below 80%") }
            var offset = 0
            for group in metrics.brackets.dropLast() {
                offset += group
                if offset > 0 && offset < metrics.rawTimestamps.count {
                    result.boundaryMS.append((metrics.rawTimestamps[offset]-metrics.rawTimestamps[offset-1])*1000)
                }
            }
            if !LongMath.validBracket(metrics.rawTimestamps,expected: image.frames,groups: metrics.brackets) ||
               result.boundaryMS.contains(where: { $0 > 1750 }) { result.errors.append("Bulb boundary budget") }
        } else if !l.raw {
            if metrics.currentFPS != metrics.fps || metrics.gpuBatches == 0 || metrics.lockSamples == 0 ||
                metrics.maxShutterDriftMS > LongPace.tolerance(image.shutter)*1000 ||
                metrics.maxISODrift > max(1,0.01*image.shot.reading.iso) { result.errors.append("Exposure or cadence drift") }
        }
        if !l.raw, stopping == nil {
            let fps = Double(max(1,metrics.fps))
            let expected = l.seconds*metrics.fps
            if metrics.batchMS.count != metrics.gpuBatches || metrics.fullBatchMS.count != expected/metrics.batchSize ||
                metrics.deliveredFrames != expected || abs(metrics.ptsSpanSeconds*fps-Double(expected-1)) > 0.75 ||
                metrics.maxFrameGapMS*fps > 1500 || (metrics.minFrameGapMS ?? 0)*fps < 500 {
                result.errors.append("Incomplete timing trace or PTS gap")
            }
        }
        if metrics.fps == 30 && metrics.format == "420f" && metrics.maxBatchMS >= 180 { result.errors.append("GPU batch >= 180 ms") }
        if l.stress30 && (metrics.format != "420f" || metrics.fullBatchMS.count != 300 || image.frames != 1800) {
            result.errors.append("Incomplete 60 s stress")
        }
        if l.stress30 && metrics.fullBatchMS.count == 300 {
            if metrics.startThermal != 0 { result.errors.append("Stress run needs nominal start") }
            if metrics.checkpointFrames != [150,1050] || metrics.checkpointBytes.count != 2 ||
               !metrics.checkpointBytes.allSatisfy({ $0 > 128 && $0 < PixelSize.gate.pixels*16 }) {
                result.errors.append("Missing or uncompressed stress checkpoint")
            }
            let times = metrics.fullBatchMS
            if metrics.batchThermal.count != 300 || !times.allSatisfy({ $0 > 0 && $0 < 180 }) {
                result.errors.append("Incomplete thermal trace or invalid stress timing")
            }
            for i in stride(from: 0,to: 300,by: 50) {
                result.stressMeansMS.append(times[i..<(i+50)].reduce(0,+)/50)
            }
            let means = result.stressMeansMS
            if let first = means.first,
               zip(means.dropFirst(),means.dropFirst(2)).contains(where: { $0.0 > first+5 && $0.1 > first+5 }) {
                result.errors.append("Sustained GPU drift over 5 ms")
            }
            if zip(means,means.dropFirst()).allSatisfy({ $0.1 > $0.0 }) {
                result.errors.append("Monotonic GPU creep")
            }
        }
        try await save(image,cmd)
    }

    private func save(_ image: LongImage, _ cmd: USBCommand) async throws {
        let url = root.appending(path: "\(result.sequence)-0.heic")
        let exportStart = ProcessInfo.processInfo.systemUptime
        try await exporter.writeLong(image,to: url)
        result.exportSeconds = ProcessInfo.processInfo.systemUptime-exportStart
        try await inspect(url,image.shot,cmd,long: image)
        await CheckpointStore.usb.clear()
    }

    private func perform(_ cmd: USBCommand) async throws {
        switch cmd.op {
        case "state","status","finish": break
        case "set": try await configure(cmd)
        case "meterDark":
            guard m.longMode, m.long.raw, let sample = await engine.read() else { throw bad }
            pinned = sample
        case "capture","calibrate": try await capture(cmd)
        case "recover":
            let image = try await CheckpointStore.usb.recover()
            try await save(image,cmd)
        case "ettr":
            guard !m.longMode && !m.plan.high else { throw bad }
            try await m.runETTR()
        case "scope":
            guard m.zebras || m.scope != .off else { throw bad }
            for _ in 0..<cmd.count {
                if m.zebras || m.scope.sensor {
                    let sensor = try await engine.measureRAW(m.plan,controls: m.controls,rotation: m.rotation)
                    m.surface.publishMask(m.zebras ? sensor.mask : nil)
                    result.histogram = m.scope == .wave ? sensor.wave : sensor.bins
                    result.probes.append(["ETTR":String(sensor.correction),"clipped":String(sensor.clipped),
                                          "zebraCells":String(sensor.mask.filter { $0 != 0 }.count)])
                } else {
                    let initial = m.surface.histogramNumber
                    for _ in 0..<40 {
                        try await Task.sleep(for: .milliseconds(50))
                        if m.surface.histogramNumber > initial { break }
                    }
                    guard let fresh = m.surface.freshHistogram(after: initial),
                          m.surface.snapshot().flags.scope == m.scope else {
                        throw CameraFailure("No fresh live histogram")
                    }
                    result.histogram = fresh
                    if m.scope == .luma && !PreviewSurface.litLuma(fresh) {
                        result.errors.append("Empty Luma plane")
                    }
                }
                m.live.histogram = result.histogram
                try await Task.sleep(for: .milliseconds(850))
            }
            if !result.histogram.contains(where: { $0 > 0 }) { result.errors.append("No histogram data") }
        case "probe":
            guard let step = cmd.fields["step"].flatMap(Int.init) else { throw bad }
            if step == 5 {
                let restored = try await USBTestRunner.displayProbe()
                result.probes.append(["probe":"7","brightnessRestored":String(restored)])
                if !restored { result.errors.append("Display restoration") }
                return
            }
            await engine.stop()
            do { result.probes = try await lab.run(step,surface: m.surface,deferFits: true) }
            catch { try await start(); throw error }
            try await start()
            if step == 2 {
                // Stage the first sweep in this mailbox. Replace neither lens's
                // calibration until both independent repeats meet the fit gates.
                var fits = [String:(readout: Double,offset: Double)]()
                var candidates = [(Int,RearLens,Double,Double)]()
                for (i,row) in result.probes.enumerated() where ReadoutTrace.accepted(row) {
                    guard let name = row["lens"], let lens = RearLens.allCases.first(where: { $0.title == name }),
                          let seconds = row["T_ro_s"].flatMap(Double.init),
                          let offset = row["ptsOffset_s"].flatMap(Double.init) else { continue }
                    if let old = lastFits[name], abs(seconds-old.readout) > 0.002 || abs(offset-old.offset) > 0.002 {
                        result.errors.append("Probe 3 repeat differs by over 2 ms on "+name)
                    }
                    fits[name] = (seconds,offset)
                    candidates.append((i,lens,seconds,offset))
                }
                if fits.count != 2 { result.errors.append("Probe 3 did not measure both fits") }
                if result.errors.isEmpty && lastFits.count == 2 {
                    for (i,lens,seconds,offset) in candidates {
                        ReadoutTrace.persist(lens,readout: seconds,offset: offset)
                        result.probes[i]["status"] = "Saved empirical fit"
                    }
                }
                lastFits = result.errors.isEmpty && lastFits.isEmpty ? fits : [:]
            }
            if result.probes.isEmpty || result.probes.contains(where: {
                $0["status"]?.hasPrefix("Inconclusive") == true || ($0["outOfBuffers"] ?? "0") != "0"
            }) { result.errors.append("Probe incomplete") }
        default: throw bad
        }
    }

    private func receive(_ name: String) async throws -> USBCommand.Fields {
        let url = root.appending(path: name)
        // Count active polling intervals only. A suspended process can wake
        // long after a wall-clock deadline without ever having polled.
        var polls = 0
        repeat {
            try Task.checkCancellation()
            if name != "ack.in", !foreground || restart || stopTask != nil {
                try await ready()
            }
            if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                guard size <= 8192 else { throw bad }
                if let data = try? Data(contentsOf: url), data.last == 125 {
                    try files.removeItem(at: url)
                    return (try? JSONDecoder().decode(USBCommand.Fields.self,from: data)) ?? [:]
                }
            }
            if foreground { polls += 1 }
            try await Task.sleep(for: .milliseconds(200))
        } while polls < 9000
        throw CameraFailure("USB session expired.")
    }

    func run(_ id: String) async -> Bool {
        var acknowledged = false
        let (p,c,l,long,timer,scope,z) = (m.plan,m.controls,m.long,m.longMode,m.timer,m.scope,m.zebras)
        root = root.appending(path: "LRUSB-"+id,directoryHint: .isDirectory)
        do {
            try files.createDirectory(at: root,withIntermediateDirectories: false)
            // Retain unacknowledged evidence if the app is interrupted.
            try await ready()
            let handshake = ["id":id,"build":Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""]
            try USBInspection.write(handshake,to: root.appending(path: "ready.json"))
            var previous = [URL]()
            for seq in 1...10000 {
                var fields = try await receive("\(seq).in")
                guard fields.removeValue(forKey: "id") == id, fields.removeValue(forKey: "sequence") == String(seq) else { throw bad }
                // The next sequenced request acknowledges the previous transfer.
                for file in previous { try files.removeItem(at: file) }
                media.removeAll()
                result = USBResult(id: id,sequence: seq,op: fields["op"] ?? "")
                let began = ProcessInfo.processInfo.systemUptime
                let peak = OSAllocatedUnfairLock(initialState: (LRProcessFootprint(),ProcessInfo.processInfo.thermalState.rawValue))
                let sampler = Task.detached(priority: .utility) {
                    while !Task.isCancelled {
                        peak.withLock { pair in
                            pair.0 = max(pair.0,LRProcessFootprint())
                            pair.1 = max(pair.1,ProcessInfo.processInfo.thermalState.rawValue)
                        }
                        do { try await Task.sleep(for: .milliseconds(15)) } catch { return }
                    }
                }
                defer { sampler.cancel() }
                let checkAlbum = result.op == "scope" || result.op == "ettr"
                if checkAlbum { result.assetsBefore = await m.album.diagnosticAssetCount() }
                do {
                    try await ready()
                    let command = try USBCommand(fields)
                    let work = Task { @MainActor in
                        try Task.checkCancellation()
                        try await self.perform(command)
                        try Task.checkCancellation()
                    }
                    operation = work
                    defer { operation = nil }
                    try await work.value
                } catch is CancellationError {
                    try Task.checkCancellation()
                    result.errors.append("Command interrupted. Inspect its result before issuing another capture.")
                } catch { result.errors.append(error.localizedDescription) }
                try await ready()
                if checkAlbum {
                    result.assetsAfter = await m.album.diagnosticAssetCount()
                    if result.assetsBefore == nil || result.assetsAfter != result.assetsBefore {
                        result.errors.append("Unable to verify zero new LumenRaw assets")
                    }
                }
                if ["capture","recover","scope","calibrate","status","set","state","probe"].contains(result.op) && result.status != "checkpoint" {
                    let idleStart = ProcessInfo.processInfo.systemUptime
                    await engine.flushPreview()
                    m.surface.invalidate()
                    let initial = m.surface.frameNumber
                    let first = m.surface.renderedFrames
                    let fps = result.captures.last?.currentFPS ?? 0
                    let seconds = fps > 0 ? max(1.2,2.0/Double(fps)+0.5) : 1.2
                    for i in 0..<Int(ceil(seconds*20)) {
                        try await Task.sleep(for: .milliseconds(50))
                        if !foreground || restart { try await ready() }
                        if m.surface.frameNumber > initial, m.surface.renderedFrames > first,
                           LRProcessFootprint() < 275_000_000 { break }
                        if i == 1 || i == 8 { LRReleaseExportMemory() }
                    }
                    result.idleSeconds = ProcessInfo.processInfo.systemUptime-idleStart
                    result.idleBytes = LRProcessFootprint()
                    if await engine.read(meter: false) == nil {
                        result.errors.append("Camera stopped during preview recovery")
                        restart = true
                    }
                    if m.surface.frameNumber <= initial || m.surface.renderedFrames <= first || m.surface.drawableFailures > 0 {
                        result.errors.append("Preview stalled or drawable unavailable")
                    }
                    if !(1..<300_000_000).contains(Int(result.idleBytes ?? 0)) { result.errors.append("Idle RAM") }
                }
                sampler.cancel()
                await sampler.value
                let sampled = peak.withLock { $0 }
                result.peakBytes = max(result.peakBytes,sampled.0)
                result.worstThermal = sampled.1
                if result.status == "checkpoint" {
                    try await Task.sleep(for: .seconds(180))
                    throw CameraFailure("USB kill/relaunch timed out.")
                }
                result.elapsed = ProcessInfo.processInfo.systemUptime-began
                if result.peakBytes >= UInt64(LongSettings.peakLimit) { result.errors.append("Peak memory exceeded") }
                if result.op == "calibrate", result.errors.isEmpty {
                    await state()
                    if result.state["calibrated"] != "true" { result.errors.append("Dark key mismatch") }
                }
                if !result.errors.isEmpty {
                    result.status = "fail"
                    lastError = result.errors.joined(separator: ", ")
                    lastCode = result.captures.last?.daylightBlocked == true ? "bulb_daylight" : result.op+"_failed"
                }
                await state()
                let report = root.appending(path: "\(seq).json")
                try USBInspection.write(result,to: report)
                media.append(report)
                let done = root.appending(path: "\(seq).done")
                try USBInspection.write(media.map(USBFile.digest),to: done)
                previous = media + [done]
                if result.op == "finish" {
                    let ack = try await receive("ack.in")
                    guard ack["id"] == id else { throw bad }
                    acknowledged = true
                    try files.removeItem(at: root)
                    break
                }
            }
        } catch { LogStore.shared.error("USB command session | \(error.localizedDescription)") }
        await engine.stop()
        m.active = false
        m.plan = p
        m.controls = c
        m.longMode = long
        m.long = l
        m.timer = timer
        m.scope = scope
        m.zebras = z
        return acknowledged
    }
}
