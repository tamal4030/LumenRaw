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
        func makeState(_ name: String, video: Bool? = nil) throws -> MTLComputePipelineState {
            let function: MTLFunction
            if var fast = video {
                let constants = MTLFunctionConstantValues()
                constants.setConstantValue(&fast,type: .bool,index: 0)
                function = try library.makeFunction(name: name,constantValues: constants)
            } else if let plain = library.makeFunction(name: name) {
                function = plain
            } else {
                LogStore.shared.error("Missing Metal function \(name)")
                throw CameraFailure("A camera shader is unavailable.")
            }
            return try gpu.makeComputePipelineState(function: function)
        }
        for name in ["liveHistogram", "prepareBayer", "demosaicBayer", "resolveBayer", "developBayer", "highlightRamp", "long_master",
                     "linearize_raw_bayer", "gyro_luma",
                     "video_trails_batch", "video_smooth_batch", "gyro_down", "iclk_terms", "iclk", "iclk_quality",
                     "longexp_bulb_accumulate_ds", "resolve_snapshot", "dark_copy", "dark_median", "dark_cells"] {
            let video = name == "video_trails_batch" || name == "video_smooth_batch"
            let state = try makeState(name,video: video ? false : nil)
            guard state.maxTotalThreadsPerThreadgroup >= 256, state.staticThreadgroupMemoryLength <= 32768,
                  !name.hasPrefix("iclk") || state.threadExecutionWidth == 32 else {
                throw CameraFailure("Unsupported Metal thread group size.")
            }
            states[name] = state
            // The generic path remains valid for every input. Never compile
            // on a camera callback or select a variant with a smaller TG limit.
            if video, gpu.supportsFamily(.apple8), let fast = try? makeState(name,video: true),
               fast.threadExecutionWidth == 32, fast.threadExecutionWidth == state.threadExecutionWidth,
               fast.maxTotalThreadsPerThreadgroup >= state.maxTotalThreadsPerThreadgroup,
               fast.staticThreadgroupMemoryLength <= state.staticThreadgroupMemoryLength {
                states[name+"_420f"] = fast
            }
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
