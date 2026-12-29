import AVFoundation
import MetalKit
import os

enum ScopeMode: String, CaseIterable, Sendable {
    case off = "Off", rgb = "RGB", luma = "Luma"
}

struct OverlaySettings: Sendable {
    var rotation: UInt32 = 1
    var zebra = false
    var peak = false
    var scope = ScopeMode.off
    var ratio = FrameRatio.gate
}

/// UI publishes the drawable provider and flags atomically. Only the camera
/// video queue acquires drawables. No UIKit view is touched on that queue.
final class PreviewSurface: Sendable {
    struct State: @unchecked Sendable {
        let layer: CAMetalLayer?
        let flags: OverlaySettings
    }

    private let state = OSAllocatedUnfairLock(initialState: State(layer: nil, flags: OverlaySettings()))
    private let bins = OSAllocatedUnfairLock(initialState: [UInt32]())
    func attach(_ layer: CAMetalLayer?, flags: OverlaySettings) {
        let next = State(layer: layer, flags: flags)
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
    let pixelBuffer: CVPixelBuffer
    let y: CVMetalTexture
    let uv: CVMetalTexture
    let bins: MTLBuffer?

    init(_ buffer: CVPixelBuffer, _ y: CVMetalTexture, _ uv: CVMetalTexture, _ bins: MTLBuffer?) {
        self.pixelBuffer = buffer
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
    private var frame = 0
    private var lastPeaking = false

    init(surface: PreviewSurface) throws {
        var textureCache: CVMetalTextureCache?
        guard let device = MTLCreateSystemDefaultDevice(), device.supportsFamily(.apple8),
              let queue = device.makeCommandQueue(), let library = device.makeDefaultLibrary(),
              let histogram = library.makeFunction(name: "liveHistogram"),
              CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache) == kCVReturnSuccess,
              let textureCache else { throw CameraFailure("Apple8 Metal preview unavailable.") }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "viewVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "viewPixel")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        self.surface = surface
        self.queue = queue
        pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        scope = try device.makeComputePipelineState(function: histogram)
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

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        autoreleasepool {
            guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer),
                  CVPixelBufferGetPlaneCount(buffer) == 2, slots.wait(timeout: .now()) == .success else { return }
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
            var params = SIMD4<UInt32>(flags.rotation, flags.zebra ? 1 : 0, flags.peak ? 1 : 0, is601 ? 1 : 0)
            if lastPeaking != flags.peak {
                lastPeaking = flags.peak
                LogStore.shared.notice("Viewfinder focus peaking \(flags.peak ? "on" : "off")")
            }
            frame = (frame + 1) % 3
            var bins: MTLBuffer?
            if flags.scope != .off, frame == 0,
               let counts = queue.device.makeBuffer(length: 4096, options: .storageModeShared),
               let compute = cmd.makeComputeCommandEncoder() {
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
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = drawable.texture
            pass.colorAttachments[0].loadAction = .dontCare
            pass.colorAttachments[0].storeAction = .store
            guard let render = cmd.makeRenderCommandEncoder(descriptor: pass) else { slots.signal(); return }
            render.setRenderPipelineState(pipeline)
            render.setFragmentTexture(luma, index: 0)
            render.setFragmentTexture(chroma, index: 1)
            render.setFragmentBytes(&params, length: 16, index: 0)
            render.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            render.endEncoding()
            let resources = FrameResources(buffer, y, uv, bins)
            cmd.addCompletedHandler { [surface, slots, resources] completed in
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
