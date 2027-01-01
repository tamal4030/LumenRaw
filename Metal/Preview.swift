import AVFoundation
import MetalKit
import os

struct OverlaySettings: Equatable, Sendable {
    var rotation: UInt32 = 1
    var zebra = false
    var peak = false
    var loupePeak = false
    var scope = ScopeMode.off
    var ratio = FrameRatio.gate
}

/// UI publishes the drawable provider and flags atomically. Only the camera
/// video queue acquires drawables. No UIKit view is touched on that queue.
final class PreviewSurface: Sendable {
    struct State: @unchecked Sendable {
        var generation: UInt64 = 0
        let layer: CAMetalLayer?
        let flags: OverlaySettings
        let magnifier: CAMetalLayer?
        let region: SIMD4<Float>
    }

    private let state = OSAllocatedUnfairLock(initialState: State(layer: nil, flags: OverlaySettings(),
                                                         magnifier: nil, region: .zero))
    enum Reject: String, CaseIterable, Sendable {
        case detached, rotation, drawableSize, backoff, nextDrawableNil, textureMismatch, cmdError
        case format, slots, texture, encoder, command, stale, scopeEncoder, displayBusy
    }
    enum Path: Sendable { case live, developing, calibration }
    private struct Health: Sendable {
        var retry = 0.0
        var loupeRetry = 0.0
        var completed: UInt64 = 0
        var developing: UInt64 = 0
        var calibration: UInt64 = 0
        var histograms: UInt64 = 0
        var histogramGeneration: UInt64?
        var requireLuma = false
        var bins = [UInt32]()
        var rejected = [Reject:Int]()
    }
    private let health = OSAllocatedUnfairLock(initialState: Health())
    var renderedFrames: UInt64 { health.withLock { $0.completed } }
    var developingFrames: UInt64 { health.withLock { $0.developing } }
    var calibrationFrames: UInt64 { health.withLock { $0.calibration } }
    var histogramNumber: UInt64 { health.withLock { $0.histograms } }
    // A suite launch can collect a lit-target sample without changing the UI.
    var requiresLuma: Bool { health.withLock { $0.requireLuma } }
    func requestLuma(_ enabled: Bool) {
        health.withLock { $0.requireLuma = enabled }
        invalidate()
    }
    func freshHistogram(after initial: UInt64) -> [UInt32]? {
        state.withLock { current in
            let generation = current.generation
            return health.withLock { h in
                h.histograms > initial && h.histogramGeneration == generation ? h.bins : nil
            }
        }
    }
    static func litLuma(_ bins: [UInt32]) -> Bool {
        bins.count == 1024 && bins.dropFirst(769).contains { $0 > 0 }
    }
    var drawableFailures: Int { health.withLock { $0.rejected[.nextDrawableNil,default: 0] } }
    var drawableRejectReason: [String:Int] {
        health.withLock { h in
            Dictionary(uniqueKeysWithValues: Reject.allCases.map { ($0.rawValue,h.rejected[$0,default: 0]) })
        }
    }
    func reject(_ reason: Reject) {
        health.withLock { $0.rejected[reason,default: 0] += 1 }
    }
    func invalidate() {
        state.withLock { $0.generation &+= 1 }
    }
    func complete(_ command: MTLCommandBuffer, generation: UInt64, path: Path, bins: MTLBuffer? = nil) {
        guard command.status == .completed else {
            reject(.cmdError)
            LogStore.shared.error("Preview \(path) status=\(command.status.rawValue) error=\(String(describing: command.error))")
            return
        }
        let counts = bins.map { buffer in
            Array(UnsafeBufferPointer(start: buffer.contents().assumingMemoryBound(to: UInt32.self),count: 1024))
        }
        state.withLock { current in
            guard current.generation == generation else { reject(.stale); return }
            health.withLock { h in
                switch path {
                case .developing: h.developing &+= 1
                case .calibration: h.calibration &+= 1
                case .live:
                    h.completed &+= 1
                    if let counts {
                        h.bins = counts
                        h.histogramGeneration = generation
                        h.histograms &+= 1
                    }
                }
            }
        }
    }

    func drawable(_ expected: State, loupe: Bool = false) -> CAMetalDrawable? {
        if loupe && expected.magnifier == nil { return nil }
        let current = snapshot()
        guard let layer = loupe ? expected.magnifier : expected.layer,
              layer === (loupe ? current.magnifier : current.layer) else { reject(.detached); return nil }
        guard current.flags.rotation == expected.flags.rotation else { reject(.rotation); return nil }
        guard current.generation == expected.generation else { reject(.stale); return nil }
        let size = layer.drawableSize
        guard size.width >= 1, size.height >= 1, size.width.isFinite, size.height.isFinite else {
            reject(.drawableSize); return nil
        }
        let deadline = health.withLock { loupe ? $0.loupeRetry : $0.retry }
        guard deadline <= ProcessInfo.processInfo.systemUptime else { reject(.backoff); return nil }
        guard let target = layer.nextDrawable() else {
            health.withLock {
                $0.rejected[.nextDrawableNil,default: 0] += 1
                let retry = ProcessInfo.processInfo.systemUptime + 0.12
                if loupe { $0.loupeRetry = retry } else { $0.retry = retry }
            }
            return nil
        }
        let latest = snapshot()
        guard layer === (loupe ? latest.magnifier : latest.layer),
              latest.generation == expected.generation else { reject(.stale); return nil }
        // Fractional or changing layer sizes do not invalidate an acquired drawable.
        if CGFloat(target.texture.width) != size.width || CGFloat(target.texture.height) != size.height {
            reject(.textureMismatch)
        }
        return target
    }

    struct Delivery: Sendable {
        var count: UInt64 = 0
        var width = 0
        var height = 0
    }
    private let frames = OSAllocatedUnfairLock(initialState: Delivery())
    func receivedFrame(width: Int, height: Int) {
        frames.withLock {
            $0.count &+= 1
            $0.width = width
            $0.height = height
        }
    }
    var delivery: Delivery { frames.withLock { $0 } }
    var frameNumber: UInt64 { delivery.count }

    struct ClipMask: Sendable {
        let data: [UInt8]
        let expires: ContinuousClock.Instant
    }
    private let clips = OSAllocatedUnfairLock<ClipMask?>(initialState: nil)
    func publishMask(_ data: [UInt8]?) {
        clips.withLock { $0 = data.map { ClipMask(data: $0,expires: .now.advanced(by: .seconds(2))) } }
    }
    func mask() -> ClipMask? {
        clips.withLock { value in
            guard let value, value.expires > .now else { return nil }
            return value
        }
    }
    // The main actor is the only writer. Assemble the immutable snapshot
    // there, so the lock's Sendable closure never captures a UIKit layer.
    @MainActor func attach(_ layer: CAMetalLayer?, flags: OverlaySettings) {
        let old = snapshot()
        guard old.layer !== layer || old.flags != flags else { return }
        let next = State(layer: layer, flags: flags, magnifier: old.magnifier, region: old.region)
        state.withLock {
            let generation = $0.generation &+ 1
            $0 = next
            $0.generation = generation
        }
    }
    @MainActor func magnify(_ layer: CAMetalLayer?, region: SIMD4<Float>) {
        let old = snapshot()
        let next = State(layer: old.layer, flags: old.flags, magnifier: layer, region: region)
        state.withLock {
            let generation = $0.generation
            $0 = next
            $0.generation = generation
        }
    }
    func snapshot() -> State { state.withLock { $0 } }
    func histogram() -> [UInt32] { health.withLock { $0.bins } }
}

protocol PreviewInstrument {
    var surface: PreviewSurface { get }
}

private final class FrameResources: @unchecked Sendable {
    let y: CVMetalTexture
    let uv: CVMetalTexture
    let bins: MTLBuffer?

    init(_ y: CVMetalTexture, _ uv: CVMetalTexture, _ bins: MTLBuffer?) {
        self.y = y
        self.uv = uv
        self.bins = bins
    }
}

final class PreviewRenderer: NSObject, PreviewInstrument, AVCaptureVideoDataOutputSampleBufferDelegate {
    let surface: PreviewSurface
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let scope: MTLComputePipelineState
    private let cache: CVMetalTextureCache
    private let slots = DispatchSemaphore(value: 2)
    private let counters: [MTLBuffer]
    private var frame = 0
    private var lastPeaking = false
    // Accessed only from the serial video output queue. Committed
    // command buffers retain the old allocation until drawing finishes.
    private var clipExpires: ContinuousClock.Instant?
    private var clipBuffer: MTLBuffer?

    init(surface: PreviewSurface) throws {
        var textureCache: CVMetalTextureCache?
        let states = try PipelineCache.shared()
        let device = states.device
        guard device.supportsFamily(.apple8), let queue = device.makeCommandQueue(),
              CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache) == kCVReturnSuccess,
              let textureCache else { throw CameraFailure("Metal preview unavailable.") }
        self.surface = surface
        self.queue = queue
        pipeline = states.finder
        scope = try states.pipeline("liveHistogram")
        counters = try (0..<3).map { _ in
            guard let buffer = device.makeBuffer(length: 4096, options: .storageModeShared) else {
                throw CameraFailure("Cannot allocate the live histogram.")
            }
            return buffer
        }
        cache = textureCache
        super.init()
    }

    private func texture(_ buffer: CVPixelBuffer, _ index: Int, _ format: MTLPixelFormat) -> CVMetalTexture? {
        var result: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            nil, cache, buffer, nil, format, CVPixelBufferGetWidthOfPlane(buffer, index),
            CVPixelBufferGetHeightOfPlane(buffer, index), index, &result)
        return status == kCVReturnSuccess ? result : nil
    }

    func flush() { CVMetalTextureCacheFlush(cache,0) }

    nonisolated func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { surface.reject(.format); return }
        render(buffer,path: .live)
    }

    func render(_ buffer: CVPixelBuffer, path: PreviewSurface.Path, finished: (@Sendable () -> Void)? = nil) {
        var committed = false
        defer { if !committed { finished?() } }
        autoreleasepool {
            let format = CVPixelBufferGetPixelFormatType(buffer)
            let ten = path == .calibration && (format == StreamCode.x420 || format == StreamCode.xf20)
            guard format == StreamCode.full || ten,
                  CVPixelBufferGetPlaneCount(buffer) == 2 else { surface.reject(.format); return }
            guard slots.wait(timeout: .now()) == .success else { surface.reject(.slots); return }
            defer { if !committed { slots.signal() } }
            if path == .live {
                surface.receivedFrame(width: CVPixelBufferGetWidth(buffer),height: CVPixelBufferGetHeight(buffer))
            }
            let state = surface.snapshot()
            guard state.layer != nil else { surface.reject(.detached); return }
            guard let y = texture(buffer,0,ten ? .r16Unorm : .r8Unorm),
                  let uv = texture(buffer,1,ten ? .rg16Unorm : .rg8Unorm),
                  let luma = CVMetalTextureGetTexture(y), let chroma = CVMetalTextureGetTexture(uv) else {
                surface.reject(.texture); return
            }
            guard let cmd = queue.makeCommandBuffer() else { surface.reject(.command); return }
            guard let drawable = surface.drawable(state) else { return }
            var flags = state.flags
            if path == .calibration { flags = OverlaySettings(rotation: flags.rotation) }
            let matrix = CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, nil) as? String
            let is601 = matrix == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String)
            let mask = flags.zebra ? surface.mask() : nil
            if mask?.expires != clipExpires {
                clipExpires = mask?.expires
                clipBuffer = mask?.data.withUnsafeBytes { bytes in
                    queue.device.makeBuffer(bytes: bytes.baseAddress!,length: bytes.count,options: .storageModeShared)
                }
            }
            var params = SIMD4<UInt32>(flags.rotation, clipBuffer == nil ? 0 : 1, flags.peak ? 1 : 0, is601 ? 1 : 0)
            if ten { params.w |= format == StreamCode.x420 ? 4 : 2 }
            if lastPeaking != flags.peak {
                lastPeaking = flags.peak
                LogStore.shared.notice("Viewfinder focus peaking \(flags.peak ? "on" : "off")")
            }
            frame = (frame + 1) % 9
            var bins: MTLBuffer?
            if path == .live, frame.isMultiple(of: 3),
               (flags.scope != .off && !flags.scope.sensor) || surface.requiresLuma {
                guard let compute = cmd.makeComputeCommandEncoder() else { surface.reject(.scopeEncoder); return }
                let counts = counters[frame / 3]
                memset(counts.contents(), 0, counts.length)
                let crop = flags.ratio.crop(PixelSize(width: luma.width, height: luma.height))
                var region = SIMD4<UInt32>(UInt32(crop.x), UInt32(crop.y), UInt32(crop.size.width), UInt32(crop.size.height))
                compute.setComputePipelineState(scope)
                compute.setTexture(luma, index: 0)
                compute.setTexture(chroma, index: 1)
                compute.setBuffer(counts, offset: 0, index: 0)
                compute.setBytes(&params, length: 16, index: 1)
                compute.setBytes(&region, length: 16, index: 2)
                compute.dispatchThreads(MTLSize(width: crop.size.width / 8, height: crop.size.height / 8, depth: 1),
                                        threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
                compute.endEncoding()
                bins = counts
            }
            func draw(_ target: CAMetalDrawable, region: SIMD4<Float>, loupe: Bool) -> Bool {
                let pass = MTLRenderPassDescriptor()
                pass.colorAttachments[0].texture = target.texture
                pass.colorAttachments[0].loadAction = .dontCare
                pass.colorAttachments[0].storeAction = .store
                guard let render = cmd.makeRenderCommandEncoder(descriptor: pass) else { surface.reject(.encoder); return false }
                render.setViewport(MTLViewport(originX: 0,originY: 0,width: Double(target.texture.width),
                                               height: Double(target.texture.height),znear: 0,zfar: 1))
                var viewport = region
                var options = params
                if loupe {
                    options.y = 0
                    options.z = flags.loupePeak ? 1 : 0
                }
                render.setRenderPipelineState(pipeline)
                render.setFragmentTexture(luma, index: 0)
                render.setFragmentTexture(chroma, index: 1)
                render.setFragmentBytes(&options, length: 16, index: 0)
                render.setFragmentBuffer(clipBuffer ?? counters[0],offset: 0,index: 2)
                render.setFragmentBytes(&viewport, length: 16, index: 1)
                render.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                render.endEncoding()
                return true
            }
            guard draw(drawable, region: SIMD4(0.5, 0.5, 1, 1), loupe: false) else { return }
            if path == .live, let lens = surface.drawable(state,loupe: true), draw(lens, region: state.region, loupe: true) {
                cmd.present(lens)
            }
            let resources = FrameResources(y, uv, bins)
            cmd.addCompletedHandler { @Sendable [surface, slots, resources] completed in
                defer { slots.signal(); finished?() }
                surface.complete(completed,generation: state.generation,path: path,bins: resources.bins)
            }
            cmd.present(drawable)
            committed = true
            cmd.commit()
        }
    }
}
