import Metal

/// Immutable after initialization. The first caller is a background prewarm
/// or the session executor. Swift's static initializer serializes both paths.
final class PipelineCache: @unchecked Sendable {
    private static let instance = Result { try PipelineCache() }
    static func shared() throws -> PipelineCache { try instance.get() }

    let exportQueue: MTLCommandQueue
    let device: MTLDevice
    let compute: [String: MTLComputePipelineState]
    let finder: MTLRenderPipelineState
    let developing: MTLRenderPipelineState

    func pipeline(_ name: String) throws -> MTLComputePipelineState {
        guard let state = compute[name] else { throw CameraFailure("A camera shader is unavailable.") }
        return state
    }

    private init() throws {
        guard let gpu = MTLCreateSystemDefaultDevice(), let library = gpu.makeDefaultLibrary() else {
            throw CameraFailure("Metal is unavailable.")
        }
        guard let queue = gpu.makeCommandQueue() else { throw CameraFailure("Metal is busy.") }
        exportQueue = queue
        device = gpu
        var states = [String: MTLComputePipelineState]()
        for name in ["liveHistogram", "prepareBayer", "demosaicBayer", "resolveBayer", "developBayer", "highlightRamp", "long_master",
                     "linearize_raw_bayer", "gyro_luma",
                     "video_trails_batch", "video_smooth_batch", "gyro_down", "iclk_terms", "iclk", "iclk_quality",
                     "longexp_bulb_accumulate_ds", "resolve_snapshot", "dark_copy", "dark_median", "dark_cells"] {
            guard let function = library.makeFunction(name: name) else {
                LogStore.shared.error("Missing Metal function \(name)")
                throw CameraFailure("A camera shader is unavailable.")
            }
            let state = try gpu.makeComputePipelineState(function: function)
            let requiredThreads = name.hasPrefix("video_") ? 64 : 256
            guard state.maxTotalThreadsPerThreadgroup >= requiredThreads, state.staticThreadgroupMemoryLength <= 32768,
                  !(name.hasPrefix("iclk") || name.hasPrefix("video_")) || state.threadExecutionWidth == 32 else {
                throw CameraFailure("Unsupported Metal thread group size.")
            }
            states[name] = state
        }
        compute = states
        func render(_ name: String) throws -> MTLRenderPipelineState {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "viewVertex")
            descriptor.fragmentFunction = library.makeFunction(name: name)
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            return try gpu.makeRenderPipelineState(descriptor: descriptor)
        }
        finder = try render("viewPixel")
        developing = try render("developing")
    }
}
