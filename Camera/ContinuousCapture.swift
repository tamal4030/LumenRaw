import AVFoundation
import Darwin
import Metal
import os
import simd

enum StreamCode {
    static let xf20: OSType = 0x78663230
    static let x420: OSType = 0x78343230
    static let full: OSType = 0x34323066
    static let priority = [xf20,x420,full]
}

enum CaptureExit: Sendable { case running, stop, discard, interrupted }

// Fixed storage even for an open shutter. Quantiles resolve 0.001 rad/s
// and 0.01 px. Keep the unquantized mean and maximum separately.
private struct CaptureDistribution {
    let scale: Double
    private var bins: [Int]
    private var sum = 0.0
    private(set) var count = 0
    private(set) var peak = 0.0
    init(scale: Double, capacity: Int = 1025) {
        self.scale = scale
        bins = [Int](repeating: 0,count: capacity)
    }
    mutating func add(_ value: Double) {
        guard value.isFinite, value >= 0 else { return }
        let index = Int(min(Double(bins.count-1),(value*scale).rounded()))
        bins[index] += 1
        count += 1
        sum += value
        peak = max(peak,value)
    }
    var mean: Double? { count == 0 ? nil : sum/Double(count) }
    var p95: Double? {
        guard count > 0 else { return nil }
        var rank = Int(ceil(0.95*Double(count)))
        for (index,n) in bins.enumerated() {
            rank -= n
            if rank <= 0 { return Double(index)/scale }
        }
        return nil
    }
}

struct RegistrationMetrics: Sendable, Codable {
    var gyroHz: Double?
    var meanRadSec: Double?
    var p95RadSec: Double?
    var maxSmearPx: Double?
    var p95SmearPx: Double?
    var preMaxPx: Double?
    var preP95Px: Double?
    var postMaxPx: Double?
    var postP95Px: Double?
    var residualFrames = 0
    var visualOnlyFrames = 0
    var estimatedIntrinsics = 0
    var estimatedReadout = 0
    var missingShutterCoverage = 0
}

final class ExposureControl: Sendable {
    private struct State {
        var exit = CaptureExit.running
        var count = 0
        var rms = 0.0
        var start = 0.0
        var lastProgress = 0.0
        var stopped = 0.0
        var reportedGaps = 0
        var lastRAW: Double?
        var boundary: Double?
        var driftWarned = false
        var target: LongPace?
        var metrics = CaptureMetrics()
        var firstGPUStart: Double?
        var lastGPUEnd = 0.0
        // Round up to 0.25 ms in manual logs. Tests keep the exact trace.
        var batchTime = CaptureDistribution(scale: 4,capacity: 4097)
        var speed = CaptureDistribution(scale: 1000)
        var blur = CaptureDistribution(scale: 100)
        var before = CaptureDistribution(scale: 100)
        var after = CaptureDistribution(scale: 100)
        var firstGyro = Double.infinity
        var lastGyro = -Double.infinity
        var registration = RegistrationMetrics()
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    var exit: CaptureExit { state.withLock { $0.exit } }
    func end(_ reason: CaptureExit) {
        state.withLock { s in
            if s.exit == .running {
                s.exit = reason
                s.stopped = ProcessInfo.processInfo.systemUptime
            }
        }
    }
    func begin() {
        state.withLock { s in
            s.start = ProcessInfo.processInfo.systemUptime
            s.lastProgress = s.start
        }
    }
    var metrics: CaptureMetrics { state.withLock { $0.metrics } }
    func configure(code: UInt32, latency: Double, fps: Int) {
        state.withLock {
            $0.metrics.format = FourCC(code).fourCC
            $0.metrics.settleMS = latency
            $0.metrics.fps = fps
            $0.metrics.currentFPS = fps
        }
    }
    func observedRAW(code: OSType, iso: Double?, seconds: Double?, scale: Float, timestamp: Double) {
        state.withLock { s in
            s.metrics.observedFormat = FourCC(code).fourCC
            s.metrics.wordToDNG = scale
            if timestamp.isFinite { s.metrics.rawTimestamps.append(timestamp) }
            if let iso, iso.isFinite {
                s.metrics.measuredISO = iso
                s.metrics.frameISO.append(iso)
            }
            if let seconds, seconds.isFinite {
                s.metrics.frameSeconds.append(seconds)
                s.metrics.measuredFrames += 1
                s.metrics.measuredSeconds += seconds
            }
        }
    }
    var cadence: Int { state.withLock { $0.metrics.currentFPS } }
    func slowed(to fps: Int) {
        state.withLock { s in
            s.metrics.currentFPS = fps
            s.metrics.ndStops = s.target?.ndStops(at: fps)
            if let shutter = s.metrics.lockedShutter { s.metrics.duty = shutter*Double(fps) }
        }
    }
    func observedVideo(pts: Double, previous: Double, terminal: Bool = false) {
        state.withLock { s in
            if previous > 0 {
                let gap = (pts-previous)*1000
                if !terminal {
                    s.metrics.minFrameGapMS = min(s.metrics.minFrameGapMS ?? gap, gap)
                    s.metrics.maxFrameGapMS = max(s.metrics.maxFrameGapMS,gap)
                    s.metrics.ptsSpanSeconds += pts-previous
                }
                let missing = LongMath.missingFrames(gap: pts-previous,fps: s.metrics.currentFPS,
                                                     reported: s.reportedGaps)
                if missing > 0 {
                    s.metrics.dropped += missing
                    s.metrics.dropReasons["Silent PTS gap",default: 0] += missing
                }
            }
            s.reportedGaps = 0
            if terminal { return }
            s.metrics.deliveredFrames += 1
            s.lastProgress = ProcessInfo.processInfo.systemUptime
        }
    }
    func dequeued() { state.withLock { $0.metrics.queuedFrames -= 1 } }
    func queued(spilled: Bool) {
        state.withLock {
            $0.metrics.queuedFrames += 1
            $0.metrics.maxQueueFrames = max($0.metrics.queuedFrames, $0.metrics.maxQueueFrames)
            if spilled {
                $0.metrics.spilledFrames += 1
                $0.metrics.spillBytes += PixelSize.gate.pixels * 3 / 2
            }
        }
    }
    func checkpointSaved(frames: Int, bytes: Int, seconds: Double) {
        state.withLock {
            $0.metrics.checkpointFrames.append(frames)
            $0.metrics.checkpointBytes.append(bytes)
            $0.metrics.checkpointWriteMS.append(seconds*1000)
        }
    }
    func gpuBatch(start: Double, end: Double, frames: Int, trace: Bool) {
        guard start.isFinite, end.isFinite, start > 0, end >= start else { return }
        let seconds = end - start
        state.withLock {
            // Overlapping command buffers double-count time in the sum.
            let first = min($0.firstGPUStart ?? start,start)
            $0.firstGPUStart = first
            $0.lastGPUEnd = max($0.lastGPUEnd,end)
            $0.metrics.gpuSpanSeconds = $0.lastGPUEnd - first
            if frames == $0.metrics.batchSize {
                $0.batchTime.add(ceil(seconds*4000)/4)
                if trace {
                    $0.metrics.fullBatchMS.append(seconds*1000)
                    $0.metrics.batchThermal.append(ProcessInfo.processInfo.thermalState.rawValue)
                }
            }
            if trace { $0.metrics.batchMS.append(seconds*1000) }
            $0.metrics.gpuBatches += 1
            $0.metrics.gpuSeconds += seconds
            $0.metrics.maxBatchMS = max($0.metrics.maxBatchMS, 1000*seconds)
        }
    }
    func sampleExposure(seconds: Double, iso: Double) {
        let warn = state.withLock { s -> Bool in
            guard let locked = s.metrics.lockedShutter, let gain = s.metrics.measuredISO,
                  seconds.isFinite, iso.isFinite else { return false }
            s.metrics.lockSamples += 1
            let drift = abs(seconds-locked)
            s.metrics.maxShutterDriftMS = max(s.metrics.maxShutterDriftMS,1000*drift)
            s.metrics.maxISODrift = max(s.metrics.maxISODrift,abs(iso-gain))
            guard !s.driftWarned, drift > LongPace.tolerance(locked) || abs(iso-gain)>1 else { return false }
            s.driftWarned = true
            return true
        }
        if warn { LogStore.shared.warning("LONG EXP exposure lock drifted to \(seconds)s ISO \(iso)") }
    }
    func setTarget(_ pace: LongPace, physicalND: Bool, pressure: CapturePressure, original: LongPace? = nil) {
        state.withLock {
            $0.target = pace
            $0.metrics.originalShutter = original?.seconds
            $0.metrics.originalISO = original?.iso
            $0.metrics.startPressure = pressure.rawValue
            $0.metrics.startThermal = ProcessInfo.processInfo.thermalState.rawValue
            $0.metrics.requestedISO = pace.iso
            $0.metrics.requestedShutter = pace.seconds
            $0.metrics.meterExcessEV = pace.excessStops
            $0.metrics.duty = pace.duty
            $0.metrics.ndStops = pace.ndStops
            $0.metrics.protectionEV = pace.protection
            $0.metrics.physicalND = physicalND
        }
    }
    func blockDaylight() { state.withLock { $0.metrics.daylightBlocked = true } }
    func lockVideo(seconds: Double, iso: Double) {
        state.withLock {
            $0.metrics.lockedShutter = seconds
            $0.metrics.duty = seconds*Double($0.metrics.fps)
            $0.metrics.measuredISO = iso
        }
    }
    func drop(_ reason: String, reported: Bool = false) {
        state.withLock { s in
            if reported { s.reportedGaps += 1 }
            s.metrics.dropped += 1
            s.metrics.dropReasons[reason,default: 0] += 1
            if reason.contains("OutOfBuffers") { s.metrics.outOfBuffers += 1 }
        }
    }
    func registration(samples: [LrawGyroSample], smear: Double?, pre: Float, post: Float,
                      visualOnly: Bool, liveK: Bool, calibrated: Bool) {
        state.withLock { s in
            for v in samples where v.timestampHostSec.isFinite {
                s.speed.add(simd_length(SIMD3(v.rx,v.ry,v.rz)))
                s.firstGyro = min(s.firstGyro,v.timestampHostSec)
                s.lastGyro = max(s.lastGyro,v.timestampHostSec)
            }
            if let smear { s.blur.add(smear) } else { s.registration.missingShutterCoverage += 1 }
            s.before.add(Double(pre))
            s.after.add(Double(post))
            if visualOnly { s.registration.visualOnlyFrames += 1 }
            if !liveK { s.registration.estimatedIntrinsics += 1 }
            if !calibrated { s.registration.estimatedReadout += 1 }
        }
    }
    // Called after the last completion handler, including stop and abort.
    func summarizeVideo(handheld: Bool) {
        let metrics = state.withLock { s -> CaptureMetrics in
            s.metrics.fullBatchP95MS = s.batchTime.p95
            if handheld {
                var r = s.registration
                if s.lastGyro > s.firstGyro && s.speed.count > 1 {
                    r.gyroHz = Double(s.speed.count-1)/(s.lastGyro-s.firstGyro)
                }
                r.meanRadSec = s.speed.mean
                r.p95RadSec = s.speed.p95
                r.maxSmearPx = s.blur.count > 0 ? s.blur.peak : nil
                r.p95SmearPx = s.blur.p95
                r.residualFrames = s.after.count
                r.preMaxPx = s.before.count > 0 ? s.before.peak : nil
                r.postMaxPx = s.after.count > 0 ? s.after.peak : nil
                r.preP95Px = s.before.p95
                r.postP95Px = s.after.p95
                s.metrics.registration = r
            }
            return s.metrics
        }
        let timing = metrics.fullBatchP95MS.map { $0 >= 1024 ? ">=1024" : String($0) } ?? "n/a"
        let summary = "LONG EXP delivered=\(metrics.deliveredFrames) accepted=\(metrics.measuredFrames) dropped=\(metrics.dropped) " +
            "reasons=\(metrics.dropReasons) fps=\(metrics.fps)->\(metrics.currentFPS) spills=\(metrics.spilledFrames) " +
            "fullBatchP95MS=\(timing) maxBatchMS=\(metrics.maxBatchMS)"
        if metrics.dropped > 0 { LogStore.shared.warning(summary) }
        else { LogStore.shared.notice(summary) }
        if let r = metrics.registration, let bytes = try? JSONEncoder().encode(r) {
            LogStore.shared.notice("Handheld \(String(decoding: bytes,as: UTF8.self))")
        }
    }
    // Return the same prefix that was published, inside one critical section.
    func acceptBatch(_ count: Int, rms: Double) -> Int {
        state.withLock {
            $0.count += count
            if let shutter = $0.metrics.lockedShutter {
                $0.metrics.measuredFrames += count
                $0.metrics.measuredSeconds = Double($0.metrics.measuredFrames)*shutter
            }
            $0.rms = rms
            $0.lastProgress = ProcessInfo.processInfo.systemUptime
            return $0.count
        }
    }
    func frame(_ count: Int, _ rms: Double) {
        state.withLock {
            $0.count = count
            $0.rms = rms
            $0.lastProgress = ProcessInfo.processInfo.systemUptime
        }
    }
    func requestedBracket(waitMS: Double, maximum: Int, cap: Int, ae: Double) {
        state.withLock {
            $0.metrics.readinessMS.append(waitMS)
            $0.metrics.maxBracketCount = maximum
            $0.metrics.bracketCap = cap
            $0.metrics.previewAECeiling = ae.isFinite ? ae : nil
        }
    }
    var bracketBoundary: Double? { state.withLock { $0.boundary } }

    func processedRAW(_ pts: Double, first: Bool) {
        state.withLock { s in
            if first { s.boundary = s.lastRAW.map { pts-$0 } }
            s.lastRAW = pts
        }
    }

    func firstProcessed(after delay: Double) {
        state.withLock { if $0.metrics.firstProcessedMS.count < 600 { $0.metrics.firstProcessedMS.append(delay*1000) } }
    }
    func bracketCompleted(_ count: Int) { state.withLock { $0.metrics.brackets.append(count) } }
    func rearmed() { state.withLock { $0.metrics.bracketRetries += 1 } }
    func bracketFailed() { state.withLock { $0.metrics.bracketErrors += 1 } }
    func receivedPhoto() {
        state.withLock { $0.lastProgress = ProcessInfo.processInfo.systemUptime }
    }
    func stalled(after timeout: Double) -> Bool {
        state.withLock { $0.lastProgress > 0 && ProcessInfo.processInfo.systemUptime-$0.lastProgress > timeout }
    }
    var progress: (elapsed: Double, count: Int, rms: Double) {
        state.withLock { ($0.start == 0 ? 0 : max(0, ($0.stopped > 0 ? $0.stopped : ProcessInfo.processInfo.systemUptime) - $0.start), $0.count, $0.rms) }
    }
}

struct CaptureMetrics: Sendable, Codable {
    var format = ""
    var registration: RegistrationMetrics?
    var startPressure = 0
    var startThermal = 0
    var fullBatchP95MS: Double?
    // P010 passes a single owned CVMetalTexture pair straight through.
    var batchSize: Int { format == "420f" ? LongSettings.batchLimit(fps) : 1 }
    var fullBatchMS = [Double]()
    var batchThermal = [Int]()
    var batchMS = [Double]()
    var readinessMS = [Double]()
    var maxBracketCount: Int?
    var bracketCap: Int?
    var previewAECeiling: Double?
    var firstProcessedMS = [Double]()
    var brackets = [Int]()
    var bracketErrors = 0
    var bracketRetries = 0
    var originalShutter: Double?
    var originalISO: Double?
    var fps = 0
    var currentFPS = 0
    var requestedShutter: Double?
    var duty: Double?
    var ndStops: Double?
    var protectionEV: Double?
    var physicalND = false
    var daylightBlocked = false
    var settleMS = 0.0
    var deliveredFrames = 0
    var minFrameGapMS: Double?
    var maxFrameGapMS = 0.0
    var ptsSpanSeconds = 0.0
    var lockedShutter: Double?
    var observedFormat: String?
    var wordToDNG: Float?
    var measuredISO: Double?
    var requestedISO: Double?
    var meterExcessEV: Double?
    var rawTimestamps = [Double]()
    var lockSamples = 0
    var maxShutterDriftMS = 0.0
    var maxISODrift = 0.0
    var frameISO = [Double]()
    var frameSeconds = [Double]()
    var measuredSeconds = 0.0
    var measuredFrames = 0
    var dropReasons = [String:Int]()
    var maxQueueFrames = 0
    var queuedFrames = 0
    var spilledFrames = 0
    var spillBytes = 0
    var checkpointFrames = [Int]()
    var checkpointBytes = [Int]()
    var checkpointWriteMS = [Double]()
    var gpuBatches = 0
    var gpuSeconds = 0.0
    var gpuSpanSeconds = 0.0
    var maxBatchMS = 0.0
    var dropped = 0
    var outOfBuffers = 0
}

// Borrowed exclusively during didOutput. No async stream or task owns a sample.
struct StreamFrame {
    let pixels: CVPixelBuffer
    let pts: Double
    let k: simd_float3x3?
}

// One immutable pixel buffer at most, never a CMSampleBuffer or an unbounded
// stream. Only this serial queue uses the dedicated calibration renderer.
final class SweepDisplay: @unchecked Sendable {
    private struct Image: @unchecked Sendable { let pixels: CVPixelBuffer }
    private let queue = DispatchQueue(label: "com.lumenraw.sweep.display",qos: .userInitiated)
    private let free = DispatchSemaphore(value: 1)
    private let renderer: PreviewRenderer
    init(surface: PreviewSurface) throws { renderer = try PreviewRenderer(surface: surface) }

    func offer(_ pixels: CVPixelBuffer) {
        guard free.wait(timeout: .now()) == .success else {
            renderer.surface.reject(.displayBusy)
            return
        }
        let image = Image(pixels: pixels)
        let generation = renderer.surface.snapshot().generation
        queue.async { [self] in
            guard renderer.surface.snapshot().generation == generation else {
                renderer.surface.reject(.stale)
                free.signal()
                return
            }
            renderer.render(image.pixels,path: .calibration) { [free] in free.signal() }
        }
    }
}

/// All mutable submission and trace state lives on the serial video queue.
/// The camera actor detaches the delegate and fences that queue before reading it.
final class StreamReceiver: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let clock: CMClock?
    private let control: ExposureControl
    private let gpu: MetalComputeEngine?
    private let ring: MotionRing?
    private let display: SweepDisplay?
    private(set) var trace: ReadoutTrace
    private(set) var received = 0
    private(set) var failure: Error?
    private var last = 0.0

    init(clock: CMClock?, control: ExposureControl, gpu: MetalComputeEngine? = nil, ring: MotionRing? = nil,
         display: SweepDisplay? = nil, ultra: Bool = false) {
        self.display = display
        trace = ReadoutTrace(ultra: ultra)
        self.clock = clock
        self.control = control
        self.gpu = gpu
        self.ring = clock == nil ? nil : ring
    }

    nonisolated func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                                   from connection: AVCaptureConnection) {
        guard control.exit == .running, let image = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let stamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let pts = clock.map { CMSyncConvertTime(stamp,from: $0,to: CMClockGetHostTimeClock()).seconds } ?? stamp.seconds
        guard pts.isFinite, pts > last else { control.drop("Invalid timestamp"); return }
        let previous = last
        last = pts
        var k: simd_float3x3?
        if let data = CMGetAttachment(sampleBuffer,key: kCMSampleBufferAttachmentKey_CameraIntrinsicMatrix,
                                      attachmentModeOut: nil) as? Data, data.count >= MemoryLayout<simd_float3x3>.size {
            k = data.withUnsafeBytes { $0.loadUnaligned(as: simd_float3x3.self) }
        }
        let frame = StreamFrame(pixels: image, pts: pts, k: k)
        do {
            if let gpu { try autoreleasepool { try gpu.submit(frame, previous: previous) } }
            if let ring { trace.add(frame,gyro: ring.drain()) }
            display?.offer(image)
            received += 1
        } catch {
            failure = error
            control.end(.interrupted)
        }
    }
    nonisolated func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer,
                                   from connection: AVCaptureConnection) {
        guard control.exit == .running else { return }
        let reason = CMGetAttachment(sampleBuffer,key: kCMSampleBufferAttachmentKey_DroppedFrameReason,
                                     attachmentModeOut: nil)
        control.drop(String(describing: reason),reported: true)
    }
}

enum CapturePressure: Int {
    case nominal, fair, serious, critical
    static var current: Self {
        let free = os_proc_available_memory()
        let state = ProcessInfo.processInfo.thermalState
        let footprint = LRProcessFootprint()
        if footprint >= UInt64(LongSettings.peakLimit) { return .critical }
        if footprint > UInt64(LongSettings.peakLimit - 100*1024*1024) && free >= 450_000_000 && state != .critical { return .serious }
        if free < 450_000_000 || state == .critical { return .critical }
        if free < 800_000_000 || state == .serious { return .serious }
        if free < 1_200_000_000 || state == .fair { return .fair }
        return .nominal
    }
    var hz: Double { [60,30,15,10][rawValue] }
}

struct LongRun: Sendable {
    let shot: Shot
    let options: LongSettings
    let fps: Int
    let code: UInt32
    let bucket: Int
    let surface: PreviewSurface
    let control: ExposureControl
    let ring: MotionRing
    var key: String {
        DarkMaster.key(shot.plan.lens, iso: shot.reading.iso, bucket: bucket)
    }
    var darkURL: URL {
        get throws { try DarkMaster.url(key) }
    }
}

enum DarkMaster {
    // RAW Bulb always uses a one-second frame. Quantize ISO to 1/6 stop
    // so tiny metering changes don't invalidate a matching calibration.
    static func key(_ lens: RearLens, iso: Double, bucket: Int) -> String {
        "\(lens.rawValue)-raw1s-\(Int((log2(iso.bounded(lens.iso))*6).rounded()))-\(bucket)"
    }
    static func url(_ key: String) throws -> URL {
        try LongFiles.folder("Dark").appending(path: key + ".dark")
    }
    static func load(_ key: String) -> Data? {
        do {
            let file = try url(key)
            guard let bytes = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  (12296...1612296).contains(bytes) else { return nil }
            let data = try Data(contentsOf: file)
            try LongCodec.validateDark(data)
            return data
        } catch { return nil }
    }
}
