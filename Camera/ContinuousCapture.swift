import AVFoundation
import Darwin
import Metal
import Synchronization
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
        var finish: (@Sendable () -> Void)?
        var count = 0
        var rms = 0.0
        var start = 0.0
        var lastProgress = 0.0
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    var exit: CaptureExit { state.withLock { $0.exit } }
    func end(_ reason: CaptureExit) {
        let finish = state.withLock { s -> (@Sendable () -> Void)? in
            if s.exit == .running { s.exit = reason }
            defer { s.finish = nil }
            return s.finish
        }
        finish?()
    }
    func begin(finish: @escaping @Sendable () -> Void) {
        let stopped = state.withLock { s in
            s.start = ProcessInfo.processInfo.systemUptime
            s.lastProgress = s.start
            guard s.exit == .running else { return true }
            s.finish = finish
            return false
        }
        if stopped { finish() }
    }
    func frame(_ count: Int, _ rms: Double) {
        state.withLock {
            $0.count = count
            $0.rms = rms
            $0.lastProgress = ProcessInfo.processInfo.systemUptime
        }
    }
    var stalled: Bool {
        state.withLock { $0.lastProgress > 0 && ProcessInfo.processInfo.systemUptime-$0.lastProgress > 10 }
    }
    var progress: (elapsed: Double, count: Int, rms: Double) {
        state.withLock { ($0.start == 0 ? 0 : ProcessInfo.processInfo.systemUptime-$0.start, $0.count, $0.rms) }
    }
}

final class FrameBudget: Sendable {
    let count = Atomic<Int>(0)
}

/// A delivery owns a pool reservation through command completion, including
/// on early exit. The delegate and consumer never mutate the CVPixelBuffer.
final class StreamFrame: @unchecked Sendable {
    let pixels: CVPixelBuffer
    let pts: Double
    let k: simd_float3x3?
    private let budget: FrameBudget
    init(_ pixels: CVPixelBuffer, pts: Double, k: simd_float3x3?, budget: FrameBudget) {
        self.pixels = pixels
        self.pts = pts
        self.k = k
        self.budget = budget
    }
    deinit { _ = budget.count.wrappingSubtract(1,ordering: .releasing) }
}

final class StreamReceiver: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let stream: AsyncStream<StreamFrame>
    let continuation: AsyncStream<StreamFrame>.Continuation
    private let budget = FrameBudget()
    private let period: Double
    private let clock: CMClock?
    private var last = 0.0
    private var dropped = 0
    init(fps: Int, clock: CMClock?) {
        self.clock = clock
        (stream,continuation) = AsyncStream.makeStream(of: StreamFrame.self, bufferingPolicy: .bufferingOldest(3))
        period = 1/Double(fps)
    }

    nonisolated func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let image = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let stamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let pts = clock.map { CMSyncConvertTime(stamp,from: $0,to: CMClockGetHostTimeClock()).seconds } ?? stamp.seconds
        guard pts.isFinite else { logDrop("Invalid PTS"); return }
        if last>0 && pts-last > 1.5*period { logDrop("PTS gap \(pts-last)s") }
        last = pts
        guard budget.count.load(ordering: .acquiring) < 3 else { logDrop("OutOfBuffers"); return }
        var k: simd_float3x3?
        if let data = CMGetAttachment(sampleBuffer,key: kCMSampleBufferAttachmentKey_CameraIntrinsicMatrix,
                                      attachmentModeOut: nil) as? Data, data.count >= MemoryLayout<simd_float3x3>.size {
            k = data.withUnsafeBytes { $0.loadUnaligned(as: simd_float3x3.self) }
        }
        _ = budget.count.wrappingAdd(1,ordering: .relaxed)
        continuation.yield(StreamFrame(image,pts: pts,k: k,budget: budget))
    }
    nonisolated func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let reason = CMGetAttachment(sampleBuffer,key: kCMSampleBufferAttachmentKey_DroppedFrameReason,
                                     attachmentModeOut: nil)
        logDrop(String(describing: reason))
    }
    private func logDrop(_ reason: String) {
        dropped += 1
        if dropped < 5 || dropped.isMultiple(of: 100) {
            LogStore.shared.warning("LONG EXP dropped \(dropped) | \(reason)")
        }
    }
}

enum CapturePressure: Int {
    case nominal, fair, serious, critical
    static var current: Self {
        let free = os_proc_available_memory()
        let state = ProcessInfo.processInfo.thermalState
        let footprint = LRProcessFootprint()
        if footprint > 1_440_000_000 { return .critical }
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
        let reading = shot.reading
        return "\(shot.plan.lens.rawValue)-\(Int(reading.iso.rounded()))-\(Int((reading.seconds*1e6).rounded()))-\(bucket)-\(code)"
    }
    var darkURL: URL {
        get throws { try LongFiles.folder("Dark").appending(path: key + ".dark") }
    }
}

struct DarkNeeded: Error, Sendable {
    let key: String
    let reading: Reading
}
