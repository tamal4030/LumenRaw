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

final class ExposureControl: Sendable {
    private struct State {
        var exit = CaptureExit.running
        var count = 0
        var rms = 0.0
        var start = 0.0
        var lastProgress = 0.0
        var stopped = 0.0
        var metrics = CaptureMetrics()
        var firstGPUStart: Double?
        var lastGPUEnd = 0.0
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
    func observedVideo(pts: Double, previous: Double) {
        state.withLock { s in
            if previous > 0 {
                let gap = (pts-previous)*1000
                s.metrics.minFrameGapMS = min(s.metrics.minFrameGapMS ?? gap, gap)
                s.metrics.maxFrameGapMS = max(s.metrics.maxFrameGapMS, (pts-previous)*1000)
                s.metrics.ptsSpanSeconds += pts-previous
            }
            s.metrics.deliveredFrames += 1
            s.lastProgress = ProcessInfo.processInfo.systemUptime
        }
    }
    func dequeued() { state.withLock { $0.metrics.queuedFrames -= 1 } }
    func queued(spilled: Bool) {
        state.withLock {
            $0.metrics.queuedFrames += 1
            $0.metrics.maxQueueFrames = max($0.metrics.queuedFrames, $0.metrics.maxQueueFrames)
            if spilled { $0.metrics.spilledFrames += 1 }
        }
    }
    func gpuBatch(start: Double, end: Double) {
        guard start.isFinite, end.isFinite, start > 0, end >= start else { return }
        let seconds = end - start
        state.withLock {
            // Overlapping command buffers double-count time in the sum.
            let first = min($0.firstGPUStart ?? start,start)
            $0.firstGPUStart = first
            $0.lastGPUEnd = max($0.lastGPUEnd,end)
            $0.metrics.gpuSpanSeconds = $0.lastGPUEnd - first
            $0.metrics.gpuBatches += 1
            $0.metrics.gpuSeconds += seconds
            $0.metrics.maxBatchMS = max($0.metrics.maxBatchMS, 1000*seconds)
        }
    }
    func sampleExposure(seconds: Double, iso: Double) {
        state.withLock { state in
            guard let locked = state.metrics.lockedShutter, let gain = state.metrics.measuredISO,
                  seconds.isFinite, iso.isFinite else { return }
            state.metrics.lockSamples += 1
            state.metrics.maxShutterDriftMS = max(state.metrics.maxShutterDriftMS,1000*abs(seconds-locked))
            state.metrics.maxISODrift = max(state.metrics.maxISODrift,abs(iso-gain))
        }
    }
    func setTarget(iso: Double, excess: Double) {
        state.withLock {
            $0.metrics.requestedISO = iso
            $0.metrics.meterExcessEV = excess
        }
    }
    func lockVideo(seconds: Double, iso: Double) {
        state.withLock {
            $0.metrics.lockedShutter = seconds
            $0.metrics.measuredISO = iso
        }
    }
    func drop(_ reason: String) {
        let count = state.withLock { s in
            s.metrics.dropped += 1
            s.metrics.dropReasons[reason, default: 0] += 1
            if reason.contains("OutOfBuffers") { s.metrics.outOfBuffers += 1 }
            return s.metrics.dropped
        }
        if count <= 4 || count.isMultiple(of: 100) {
            LogStore.shared.warning("LONG EXP dropped \(count) | \(reason)")
        }
    }
    func accepted(_ rms: Double) {
        state.withLock {
            $0.count += 1
            if let shutter = $0.metrics.lockedShutter {
                $0.metrics.measuredFrames += 1
                $0.metrics.measuredSeconds += shutter
            }
            $0.rms = rms
            $0.lastProgress = ProcessInfo.processInfo.systemUptime
        }
    }
    func frame(_ count: Int, _ rms: Double) {
        state.withLock {
            $0.count = count
            $0.rms = rms
            $0.lastProgress = ProcessInfo.processInfo.systemUptime
        }
    }
    func receivedPhoto() {
        state.withLock { $0.lastProgress = ProcessInfo.processInfo.systemUptime }
    }
    var stalled: Bool {
        state.withLock { $0.lastProgress > 0 && ProcessInfo.processInfo.systemUptime-$0.lastProgress > 10 }
    }
    var progress: (elapsed: Double, count: Int, rms: Double) {
        state.withLock { ($0.start == 0 ? 0 : max(0, ($0.stopped > 0 ? $0.stopped : ProcessInfo.processInfo.systemUptime) - $0.start), $0.count, $0.rms) }
    }
}

struct CaptureMetrics: Sendable, Codable {
    var format = ""
    var fps = 0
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

/// All mutable submission and trace state lives on the serial video queue.
/// The camera actor detaches the delegate and fences that queue before reading it.
final class StreamReceiver: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let clock: CMClock?
    private let control: ExposureControl
    private let gpu: MetalComputeEngine?
    private let ring: MotionRing?
    private(set) var trace = ReadoutTrace()
    private(set) var received = 0
    private(set) var failure: Error?
    private var last = 0.0

    init(clock: CMClock?, control: ExposureControl, gpu: MetalComputeEngine? = nil, ring: MotionRing? = nil) {
        self.clock = clock
        self.control = control
        self.gpu = gpu
        self.ring = ring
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
        control.drop(String(describing: reason))
    }
}

enum CapturePressure: Int {
    case nominal, fair, serious, critical
    static var current: Self {
        let free = os_proc_available_memory()
        let state = ProcessInfo.processInfo.thermalState
        let footprint = LRProcessFootprint()
        if footprint >= UInt64(LongSettings.peakLimit) { return .critical }
        if footprint > 1_350_000_000 && free >= 450_000_000 && state != .critical { return .serious }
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
