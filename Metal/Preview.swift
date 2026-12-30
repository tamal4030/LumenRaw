import AVFoundation
import MetalKit
import os

enum ScopeMode: String, CaseIterable, Sendable {
    case off = "Off", rgb = "RGB", luma = "Luma", raw = "RAW RGB", wave = "RAW Wave"
    var sensor: Bool { self == .raw || self == .wave }
}

struct OverlaySettings: Sendable {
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
        let layer: CAMetalLayer?
        let flags: OverlaySettings
        let magnifier: CAMetalLayer?
        let region: SIMD4<Float>
    }

    private let state = OSAllocatedUnfairLock(initialState: State(layer: nil, flags: OverlaySettings(),
                                                         magnifier: nil, region: .zero))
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
    private let bins = OSAllocatedUnfairLock(initialState: [UInt32]())
    // The main actor is the only writer. Assemble the immutable snapshot
    // there, so the lock's Sendable closure never captures a UIKit layer.
    @MainActor func attach(_ layer: CAMetalLayer?, flags: OverlaySettings) {
        let old = snapshot()
        let next = State(layer: layer, flags: flags, magnifier: old.magnifier, region: old.region)
        state.withLock { $0 = next }
    }
    @MainActor func magnify(_ layer: CAMetalLayer?, region: SIMD4<Float>) {
        let old = snapshot()
        let next = State(layer: old.layer, flags: old.flags, magnifier: layer, region: region)
        state.withLock { $0 = next }
    }
    func snapshot() -> State { state.withLock { $0 } }
    func publish(_ data: [UInt32]) { bins.withLock { $0 = data } }
    func histogram() -> [UInt32] { bins.withLock { $0 } }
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
    private let slots = DispatchSemaphore(value: 3)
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
        autoreleasepool {
            guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer),
                  CVPixelBufferGetPixelFormatType(buffer) == StreamCode.full,
                  CVPixelBufferGetPlaneCount(buffer) == 2, slots.wait(timeout: .now()) == .success else { return }
            surface.receivedFrame(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
            let state = surface.snapshot()
            guard let layer = state.layer, let y = texture(buffer, 0, .r8Unorm), let uv = texture(buffer, 1, .rg8Unorm),
                  let luma = CVMetalTextureGetTexture(y), let chroma = CVMetalTextureGetTexture(uv),
                  let cmd = queue.makeCommandBuffer(), let drawable = layer.nextDrawable() else {
                slots.signal()
                return
            }
            let flags = state.flags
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
            if lastPeaking != flags.peak {
                lastPeaking = flags.peak
                LogStore.shared.notice("Viewfinder focus peaking \(flags.peak ? "on" : "off")")
            }
            frame = (frame + 1) % 9
            var bins: MTLBuffer?
            if flags.scope != .off, !flags.scope.sensor, frame.isMultiple(of: 3),
               let compute = cmd.makeComputeCommandEncoder() {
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
                guard let render = cmd.makeRenderCommandEncoder(descriptor: pass) else { return false }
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
            guard draw(drawable, region: SIMD4(0.5, 0.5, 1, 1), loupe: false) else { slots.signal(); return }
            if let lens = state.magnifier?.nextDrawable(), draw(lens, region: state.region, loupe: true) {
                cmd.present(lens)
            }
            let resources = FrameResources(y, uv, bins)
            cmd.addCompletedHandler { @Sendable [surface, slots, resources] completed in
                defer { slots.signal() }
                if completed.status == .completed, let bins = resources.bins {
                    let start = bins.contents().assumingMemoryBound(to: UInt32.self)
                    surface.publish(Array(UnsafeBufferPointer(start: start, count: 1024)))
                }
            }
            cmd.present(drawable)
            cmd.commit()
        }
    }
}
