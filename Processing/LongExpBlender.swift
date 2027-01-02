import AVFoundation
import Darwin
import MetalKit
import ImageIO
import os
import simd

struct ResolveParams {
    var flags: SIMD4<UInt32>
    var gains = SIMD4<Float>(repeating: 1)
    var matrix = matrix_identity_float3x3
    var limits = SIMD4<Float>.zero
}

private final class OwnedMTLTexture: @unchecked Sendable {
    private let views: [CVMetalTexture]
    let luma: MTLTexture
    let chroma: MTLTexture

    init(luma: MTLTexture, chroma: MTLTexture) {
        self.luma = luma
        self.chroma = chroma
        views = []
    }

    func fill(_ y: UnsafeRawPointer, _ yStride: Int, _ uv: UnsafeRawPointer, _ uvStride: Int) {
        luma.replace(region: MTLRegionMake2D(0,0,4032,3024),mipmapLevel: 0,withBytes: y,bytesPerRow: yStride)
        chroma.replace(region: MTLRegionMake2D(0,0,2016,1512),mipmapLevel: 0,withBytes: uv,bytesPerRow: uvStride)
    }

    init(_ input: StreamFrame, cache: CVMetalTextureCache, ten: Bool) throws {
        let buffer = input.pixels
        guard CVPixelBufferGetWidth(buffer) == 4032, CVPixelBufferGetHeight(buffer) == 3024,
              CVPixelBufferGetPlaneCount(buffer) == 2,
              CVPixelBufferGetWidthOfPlane(buffer,0) == 4032, CVPixelBufferGetHeightOfPlane(buffer,0) == 3024,
              CVPixelBufferGetWidthOfPlane(buffer,1) == 2016, CVPixelBufferGetHeightOfPlane(buffer,1) == 1512,
              CVPixelBufferGetBytesPerRowOfPlane(buffer,0) >= (ten ? 8064 : 4032),
              CVPixelBufferGetBytesPerRowOfPlane(buffer,1) >= (ten ? 8064 : 4032) else {
            throw CameraFailure("Long exposure requires the full 4:3 gate.")
        }
        var retained = [CVMetalTexture]()
        func plane(_ i: Int, _ format: MTLPixelFormat) throws -> MTLTexture {
            var value: CVMetalTexture?
            let status = CVMetalTextureCacheCreateTextureFromImage(nil,cache,buffer,nil,format,
                CVPixelBufferGetWidthOfPlane(buffer,i),CVPixelBufferGetHeightOfPlane(buffer,i),i,&value)
            if status == kCVReturnSuccess, let value, let texture = CVMetalTextureGetTexture(value) {
                retained.append(value)
                return texture
            }
            throw CameraFailure("Cannot map the video planes to Metal.")
        }
        // Native P010 normalized views avoid a CPU lock, full-frame
        // copy and texture allocation on pools that reject integer views.
        luma = try plane(0,ten ? .r16Unorm : .r8Unorm)
        chroma = try plane(1,ten ? .rg16Unorm : .rg8Unorm)
        views = retained
    }
}

// The producer copies native 420f bytes before returning to AVFoundation.
// Only the serial consumer waits for Metal. Two scratch frames are disjoint
// for concurrent pwrite/pread. Disk slots cannot be reused until consumed.
private final class VideoBacklog: @unchecked Sendable {
    static let bytes = PixelSize.gate.pixels * 3 / 2
    private let storage: MTLBuffer
    private let extra: MTLBuffer?
    private let readSlot: Int
    private let free: OSAllocatedUnfairLock<[Int]>
    private static let diskLimit = 60
    private let disk: OSAllocatedUnfairLock<[Int]>
    private let diskSlots: Int
    private let writer = DispatchQueue(label: "com.lumenraw.video.spill",qos: .userInitiated)
    private let writeFailed = OSAllocatedUnfairLock(initialState: false)
    private let fd: Int32
    // Older packed tickets have first claim on recycled texture pairs.
    // This keeps the producer from starving the serial consumer.
    private struct Pool: Sendable {
        var planes: [OwnedMTLTexture]
        var pending = 0
    }
    private let pool: OSAllocatedUnfairLock<Pool>
    enum Ticket: Sendable { case direct(OwnedMTLTexture), memory(Int), file(Int, DispatchGroup) }

    func recycle(_ planes: OwnedMTLTexture) {
        pool.withLock { $0.planes.append(planes) }
    }

    func fence() { writer.sync {} }

    init(_ storage: MTLBuffer, extra: MTLBuffer?, direct: [OwnedMTLTexture]) throws {
        pool = OSAllocatedUnfairLock(initialState: Pool(planes: direct))
        self.extra = extra
        self.storage = storage
        let n = storage.length / Self.bytes + (extra?.length ?? 0) / Self.bytes - 1
        guard n >= 2, direct.count >= LongSettings.batchSize else { throw CameraFailure("Video staging memory unavailable.") }
        readSlot = n
        free = OSAllocatedUnfairLock(initialState: Array(0..<n))
        let root = try LongFiles.folder("InFlight")
        // Reserve two generations and an atomic replacement plus export
        // headroom. No capacity information means RAM-only capture.
        let values = try? root.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        let reserve = 3*(PixelSize.gate.pixels*16+128) + 128*1024*1024
        let available = max(0,(values?.volumeAvailableCapacity ?? 0)-reserve)
        let slots = min(Self.diskLimit,available/Self.bytes)
        diskSlots = slots
        disk = OSAllocatedUnfairLock(initialState: Array((0..<slots).reversed()))
        if slots < Self.diskLimit { LogStore.shared.warning("Video spill limited to \(slots) frames by free storage.") }
        let url = root.appending(path: UUID().uuidString + ".video")
        let descriptor = open(url.path,O_RDWR | O_CREAT | O_EXCL,0o600)
        guard descriptor >= 0 else { throw CameraFailure("Cannot open video staging storage.") }
        // Anonymous after open, including across crashes and interruptions.
        guard unlink(url.path) == 0, fcntl(descriptor,F_NOCACHE,1) != -1 else {
            close(descriptor)
            throw CameraFailure("Cannot prepare video staging storage.")
        }
        fd = descriptor
    }

    deinit { close(fd) }

    private func address(_ index: Int) -> UnsafeMutableRawPointer {
        let split = storage.length / Self.bytes
        if index >= split, let extra { return extra.contents().advanced(by: (index-split)*Self.bytes) }
        return storage.contents().advanced(by: index * Self.bytes)
    }

    func copy(_ buffer: CVPixelBuffer, control: ExposureControl) throws -> Ticket {
        guard CVPixelBufferGetPixelFormatType(buffer) == StreamCode.full,
              CVPixelBufferGetWidth(buffer) == 4032, CVPixelBufferGetHeight(buffer) == 3024,
              CVPixelBufferGetPlaneCount(buffer) == 2,
              CVPixelBufferGetWidthOfPlane(buffer,0) == 4032, CVPixelBufferGetHeightOfPlane(buffer,0) == 3024,
              CVPixelBufferGetWidthOfPlane(buffer,1) == 2016, CVPixelBufferGetHeightOfPlane(buffer,1) == 1512,
              CVPixelBufferLockBaseAddress(buffer,.readOnly) == kCVReturnSuccess else {
            throw CameraFailure("Expected a full 420f frame.")
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer,.readOnly) }
        // Common path: one strided upload into a free pair. Never wait for
        // GPU work or retain the borrowed CVPixelBuffer past this callback.
        if let pair = pool.withLock({ state -> OwnedMTLTexture? in
            if state.pending == 0, let item = state.planes.popLast() { return item }
            state.pending += 1
            return nil
        }) {
            let ys = CVPixelBufferGetBytesPerRowOfPlane(buffer,0)
            let us = CVPixelBufferGetBytesPerRowOfPlane(buffer,1)
            guard ys >= 4032, us >= 4032, let y = CVPixelBufferGetBaseAddressOfPlane(buffer,0),
                  let uv = CVPixelBufferGetBaseAddressOfPlane(buffer,1) else {
                recycle(pair)
                throw CameraFailure("Invalid 420f plane.")
            }
            pair.fill(y,ys,uv,us)
            control.queued(spilled: false)
            return .direct(pair)
        }
        // Two pool entries are reserved for writes. Never wait on disk
        // or retain a camera buffer when the bounded queue is exhausted.
        let (candidate, spill) = free.withLock { pool in
            let spill = pool.count <= 2
            return (pool.popLast(),spill)
        }
        guard let index = candidate else {
            control.drop("Video staging busy")
            throw CameraFailure("Video staging stalled. Keeping the completed exposure.")
        }
        var transferred = false
        defer { if !transferred { free.withLock { $0.append(index) } } }
        let packed = address(index)
        for i in 0..<2 {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer,i)
            guard let src = CVPixelBufferGetBaseAddressOfPlane(buffer,i), stride >= 4032 else {
                throw CameraFailure("Invalid 420f plane.")
            }
            let dst = packed.advanced(by: i * PixelSize.gate.pixels)
            let rows = CVPixelBufferGetHeightOfPlane(buffer,i)
            if stride == 4032 { dst.copyMemory(from: src,byteCount: rows*4032) }
            else {
                for y in 0..<rows {
                    dst.advanced(by: y*4032).copyMemory(from: src.advanced(by: y*stride),byteCount: 4032)
                }
            }
        }
        let ticket: Ticket
        if !spill {
            ticket = .memory(index)
        } else {
            guard let slot = disk.withLock({ $0.popLast() }) else {
                control.drop("Video backlog full")
                throw CameraFailure("Video processing fell behind. Keeping the completed exposure.")
            }
            let ready = DispatchGroup()
            writer.async(group: ready) { [self] in
                defer { free.withLock { $0.append(index) } }
                do { try CheckpointStore.transfer(fd,address(index),Self.bytes,slot*Self.bytes,write: true) }
                catch {
                    writeFailed.withLock { $0 = true }
                    control.end(.interrupted)
                }
            }
            ticket = .file(slot,ready)
        }
        transferred = true
        control.queued(spilled: spill)
        return ticket
    }

    var congested: Bool { disk.withLock { $0.count < diskSlots } }

    func load(_ ticket: Ticket) throws -> OwnedMTLTexture {
        if case .direct(let pair) = ticket { return pair }
        // At least one batch of pairs per permit. Direct reservations are
        // earlier in FIFO order, or blocked until pending reaches zero.
        guard let pair = pool.withLock({ state -> OwnedMTLTexture? in
            state.pending -= 1
            return state.planes.popLast()
        }) else { throw CameraFailure("Video staging ownership error.") }
        func upload(_ ptr: UnsafeRawPointer) -> OwnedMTLTexture {
            pair.fill(ptr,4032,ptr.advanced(by: PixelSize.gate.pixels),4032)
            return pair
        }
        switch ticket {
        case .direct: throw CameraFailure("Unexpected direct frame.")
        case .memory(let index):
            defer { free.withLock { $0.append(index) } }
            return upload(address(index))
        case .file(let slot,let ready):
            defer { disk.withLock { $0.append(slot) } }
            ready.wait()
            guard !writeFailed.withLock({ $0 }) else { throw CameraFailure("Video staging failed. Check free storage.") }
            let ptr = address(readSlot)
            try CheckpointStore.transfer(fd,ptr,Self.bytes,slot*Self.bytes,write: false)
            return upload(ptr)
        }
    }
}

private struct VideoMetadata: @unchecked Sendable {
    let pts: Double
    let intrinsics: simd_float3x3?
    var samples: [LrawGyroSample]
    let color: LRLinearizeParams
}

private struct Submission: @unchecked Sendable {
    let cmd: MTLCommandBuffer
    func complete() async throws {
        try await withCheckedThrowingContinuation { (result: CheckedContinuation<Void, Error>) in
            cmd.addCompletedHandler { @Sendable command in
                if command.status == .completed { result.resume() }
                else { result.resume(throwing: CameraFailure(command.error?.localizedDescription ?? "GPU capture failed.")) }
            }
            cmd.commit()
        }
    }
}

#if LR_GPU_DIAGNOSTICS
// Opt-in profiling build only. One six-timestamp buffer per in-flight
// video slot, reused only after the completion handler returns the slot.
private struct VideoStageTimes: @unchecked Sendable {
    let buffer: MTLCounterSampleBuffer
    private var recorded: UInt8 = 0

    init?(_ device: MTLDevice) {
        guard device.supportsCounterSampling(.atStageBoundary),
              let set = device.counterSets?.first(where: { $0.name == MTLCommonCounterSet.timestamp.rawValue })
        else { return nil }
        let descriptor = MTLCounterSampleBufferDescriptor()
        descriptor.counterSet = set
        descriptor.storageMode = .shared
        descriptor.sampleCount = 6
        guard let samples = try? device.makeCounterSampleBuffer(descriptor: descriptor) else { return nil }
        buffer = samples
    }

    mutating func encoder(_ command: MTLCommandBuffer, _ start: Int) -> MTLComputeCommandEncoder? {
        let pass = MTLComputePassDescriptor()
        pass.sampleBufferAttachments[0].sampleBuffer = buffer
        pass.sampleBufferAttachments[0].startOfEncoderSampleIndex = start
        pass.sampleBufferAttachments[0].endOfEncoderSampleIndex = start+1
        guard let encoder = command.makeComputeCommandEncoder(descriptor: pass) else { return nil }
        recorded |= 1 << (start / 2)
        return encoder
    }

    func report(_ command: MTLCommandBuffer, checkpoint: Bool, first: Int, accepted: Int, total: Int) {
        // An ordinary fallback encoder leaves this slot's previous samples intact.
        guard recorded == (checkpoint ? 0b111 : 0b011) else { return }
        let n = checkpoint ? 6 : 4
        guard let data = try? buffer.resolveCounterRange(0..<n), data.count == n*8 else { return }
        let ticks = data.withUnsafeBytes { bytes in
            (0..<n).map { bytes.loadUnaligned(fromByteOffset: $0*8,as: UInt64.self) }
        }
        var intervals = [UInt64]()
        for i in stride(from: 0,to: n,by: 2) {
            guard ticks[i+1] >= ticks[i], ticks[i+1] != UInt64.max else { return }
            intervals.append(ticks[i+1]-ticks[i])
        }
        let ms = (command.gpuEndTime-command.gpuStartTime)*1000
        LogStore.shared.notice("GPU first=\(first) accepted=\(accepted)/\(total) totalMS=\(ms) registration/blend/snapshot ticks=\(intervals)")
    }
}
#endif

// Each in-flight command owns distinct CPU-written registration data. The
// full-resolution state and pyramids are GPU-only, tracked on one Metal queue.
struct RegistrationSlot: @unchecked Sendable {
    let rows: MTLBuffer
    let warp: MTLBuffer
    let terms: MTLBuffer?
#if LR_GPU_DIAGNOSTICS
    fileprivate var timings: VideoStageTimes?
#endif
    static let warpBytes = 112
    static let rowBytes = 3024*9*4
}

private struct Observation: @unchecked Sendable {
    let planes: OwnedMTLTexture
    var input: VideoMetadata
    var color: LRLinearizeParams { input.color }
    var aligned = false
    var rms = 0.0
    var smear: Double?
    var visualOnly = false
    var liveK = false
    var calibrated = false
}

private func setUniform<T>(_ value: T, _ encoder: MTLComputeCommandEncoder, _ index: Int) {
    withUnsafeBytes(of: value) { encoder.setBytes($0.baseAddress!, length: $0.count, index: index) }
}

/// Single blend writer: serial video worker for 420f, delegate for P010,
/// or the session actor for RAW. Ownership
/// transfers back to the actor only after delegate removal and the queue fence.
/// Completion handlers use only immutable resources and synchronized counters.
final class MetalComputeEngine: @unchecked Sendable {
    private let worker = DispatchQueue(label: "com.lumenraw.blend",qos: .userInitiated)
    private let backlog: VideoBacklog?
    private let workerError = OSAllocatedUnfairLock<String?>(initialState: nil)
    private let slots: DispatchSemaphore
    private let inFlight = DispatchGroup()
    private let snapshotFree = DispatchSemaphore(value: 1)
    private let failed = OSAllocatedUnfairLock(initialState: false)
    private let available: OSAllocatedUnfairLock<[RegistrationSlot]>
    private let run: LongRun
    private var checkpoints: CheckpointStore { run.options.usbTrace ? .usb : .shared }
    private let queue: MTLCommandQueue
    private let cache: CVMetalTextureCache
    private let psos: [String: MTLComputePipelineState]
    private let preview: MTLRenderPipelineState
    private var building: RegistrationSlot?
#if LR_GPU_DIAGNOSTICS
    private var activeTimes: VideoStageTimes?
#endif
    private var batch = [Observation]()
    private var firstPTS: Double?
    private var warnedColor = false
    private let frame: MTLTexture
    private let sensor: MTLTexture?
    private let cameraRGB: MTLTexture?
    private var calibration: Calibration?
    private let states: [MTLTexture]
    private let pyr: [[MTLTexture]]
    private let dark: MTLTexture
    private let sparse: MTLBuffer
    private let training: MTLBuffer?
    private let hasDark: Bool
    private let snapshot: MTLBuffer?
    private var gyro = GyroAligner()
    private var resolve: ResolveParams
    private var count = 0
    private var rawISO: Double?
    private var recordedShot: Shot {
        let shot = run.shot
        guard let rawISO else { return shot }
        var reading = shot.reading
        reading.iso = rawISO
        return Shot(plan: shot.plan,orientation: shot.orientation,reading: reading,location: shot.location,date: shot.date)
    }
    private let previewWorker = DispatchQueue(label: "com.lumenraw.developing",qos: .userInitiated)
    private let previewFree = DispatchSemaphore(value: 1)
    private var lastPreview = 0.0
    private var lastCheck = 0
    private var start = 0.0
    private var referenceReady = false

    init(_ run: LongRun) throws {
        let failure = CameraFailure("Insufficient resources for LONG EXP.")
        var textureCache: CVMetalTextureCache?
        let pipelines = try PipelineCache.shared()
        let device = pipelines.device
        guard device.supportsFamily(.apple8),
              device.readWriteTextureSupport == .tier2,
              let queue = device.makeCommandQueue(maxCommandBufferCount: 3),
              CVMetalTextureCacheCreate(nil,nil,device,nil,&textureCache) == kCVReturnSuccess,
              let textureCache else { throw failure }
        guard MemoryLayout<ResolveParams>.stride == 96,
              MemoryLayout<ResolveParams>.offset(of: \.limits) == 80,
              MemoryLayout<ResolveParams>.offset(of: \.matrix) == 32,
              MemoryLayout<simd_float3x3>.stride == 48,
              MemoryLayout<OpticalParams>.stride == 144,
              MemoryLayout<Calibration>.offset(of: \.optics) == 128,
              MemoryLayout<Calibration>.stride == 272,
              MemoryLayout<Calibration>.offset(of: \.geometry) == 96 else { throw failure }
        self.queue = queue
        self.run = run
        cache = textureCache
        let opt = run.options
        self.slots = DispatchSemaphore(value: opt.gpuSlots)
        psos = pipelines.compute
        preview = pipelines.developing
        func texture(_ format: MTLPixelFormat,_ w: Int = 4032,_ h: Int = 3024, shared: Bool = false) throws -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format,width: w,height: h,mipmapped: false)
            d.usage = [.shaderRead,.shaderWrite]
            d.storageMode = shared ? .shared : .private
            guard let texture = device.makeTexture(descriptor: d) else { throw failure }
            return texture
        }
        func buffer(_ size: Int) throws -> MTLBuffer {
            guard let b = device.makeBuffer(length: size,options: .storageModeShared) else { throw failure }
            return b
        }
        let bulb = opt.style == .lowLightBulb
        let darkData = bulb && !opt.calibration && opt.useDark ? DarkMaster.load(run.key) : nil
        hasDark = darkData != nil
        if bulb && opt.useDark && !opt.calibration && darkData == nil {
            LogStore.shared.notice("No matching dark frame. Continuing without subtraction.")
        }
        let size = 64*48*4
        let master = darkData ?? Data(count: size+8)
        let smooth = try texture(.r32Float,64,48,shared: true)
        let entries = try buffer(master.count-size)
        master.withUnsafeBytes { data in
            smooth.replace(region: MTLRegionMake2D(0,0,64,48),mipmapLevel: 0,withBytes: data.baseAddress!,bytesPerRow: 256)
            entries.contents().copyMemory(from: data.baseAddress!.advanced(by: size),byteCount: master.count-size)
        }
        dark = smooth
        sparse = entries
        let pixels = PixelSize.gate.pixels
        // Only Bayer needs a linear input plane. The tiny placeholder for
        // video is never bound by a fused video kernel.
        frame = try texture(.r32Float,opt.raw ? 4032 : 1,opt.raw ? 3024 : 1)
        sensor = try opt.raw ? texture(.r16Uint,shared: true) : nil
        cameraRGB = try opt.raw && !opt.calibration ? texture(.rgba32Float) : nil
        var formats: [MTLPixelFormat] = []
        if !opt.calibration {
            switch opt.style {
            case .lightTrails: formats = [.rgba32Float,.rg32Float,.rgba32Float,.rg32Float]
            case .motionSmooth: formats = [.rgba32Float,.rgba32Float]
            case .lowLightBulb: formats = [.r32Float,.r32Float,.r32Float,.r32Float]
            }
        }
        // Store each logical RG32 pair as adjacent R32 texels. This preserves
        // both channels and the byte budget without requiring RG32 read_write.
        states = try formats.map { format in
            if format == .rg32Float { return try texture(.r32Float,8064,3024) }
            return try texture(format)
        }
        training = try opt.calibration ? buffer(pixels*20) : nil
        let reserved = try opt.calibration ? nil : buffer(pixels*16)
        snapshot = reserved
        // Touch the reserved resolve buffer before shooting. A critical flush
        // then needs no full-frame allocation under pressure.
        if let reserved { _ = reserved.contents().initializeMemory(as: UInt8.self,repeating: 0,count: reserved.length) }
        if run.code == StreamCode.full {
            guard let reserved else { throw failure }
            // For long runs repurpose six existing queue frames as GPU-ready
            // planes. Keep two write slots and one disjoint spill read slot.
            let moved = opt.reusesSnapshot ? 0 : LongSettings.batchSize
            let bytes = (LongSettings.backlogFrames-moved)*VideoBacklog.bytes
            let storage = try opt.reusesSnapshot ? reserved : buffer(bytes)
            let extra = try opt.reusesSnapshot ? buffer(LongSettings.shortReserve * VideoBacklog.bytes) : nil
            let pairs = try (0..<(opt.gpuSlots*LongSettings.batchSize+moved)).map { _ in
                try OwnedMTLTexture(luma: texture(.r8Unorm,shared: true),chroma: texture(.rg8Unorm,2016,1512,shared: true))
            }
            backlog = try VideoBacklog(storage,extra: extra,direct: pairs)
        } else { backlog = nil }
        let slots = try (0..<(opt.raw ? 0 : opt.gpuSlots)).map { _ in
            return try RegistrationSlot(rows: buffer(RegistrationSlot.rowBytes*LongSettings.batchSize),
                warp: buffer(RegistrationSlot.warpBytes*LongSettings.batchSize),
                terms: opt.tripod ? nil : buffer(LongSettings.registrationTermsBytes))
        }
#if LR_GPU_DIAGNOSTICS
        available = OSAllocatedUnfairLock(initialState: slots.map { original in
            var slot = original
            if opt.trace && !opt.stress30 && !opt.tripod && !opt.calibration {
                slot.timings = VideoStageTimes(device)
            }
            return slot
        })
#else
        available = OSAllocatedUnfairLock(initialState: slots)
#endif
        var levels = [[MTLTexture]]()
        if !opt.raw && !opt.tripod && !opt.calibration {
            for _ in 0..<2 {
                levels.append(try (1...5).map { i in
                    let div = 1<<i
                    return try texture(.r16Float,4032/div,(3024+div-1)/div)
                })
            }
        }
        pyr = levels
        resolve = ResolveParams(flags: SIMD4(UInt32(opt.style.rawValue),run.shot.plan.look.index,0,opt.comet ? 0 : 1))
    }

    private func encode(_ command: MTLCommandBuffer, _ name: String, _ textures: [MTLTexture],
                        _ width: Int = 4032, _ height: Int = 3024, using shared: MTLComputeCommandEncoder? = nil,
                        _ bind: (MTLComputeCommandEncoder) -> Void) throws {
#if LR_GPU_DIAGNOSTICS
        let timed = shared == nil ? activeTimes?.encoder(command,name == "resolve_snapshot" ? 4 : 2) : nil
        let pass = shared ?? timed ?? command.makeComputeCommandEncoder()
#else
        let pass = shared ?? command.makeComputeCommandEncoder()
#endif
        guard let pso = psos[name], let encoder = pass else {
            throw CameraFailure("Cannot encode the exposure.")
        }
        encoder.setComputePipelineState(pso)
        for (i,t) in textures.enumerated() { encoder.setTexture(t,index: i) }
        bind(encoder)
        let tg: MTLSize
        if name.hasPrefix("iclk") { tg = MTLSize(width: 256,height: 1,depth: 1) }
        else { tg = MTLSize(width: 16,height: 16,depth: 1) }
        encoder.dispatchThreads(MTLSize(width: width,height: height,depth: 1),threadsPerThreadgroup: tg)
        if shared == nil { encoder.endEncoding() }
    }

    private func registration(_ cmd: MTLCommandBuffer, _ sample: Observation,
                              _ slot: RegistrationSlot, index: Int, using encoder: MTLComputeCommandEncoder) throws {
        guard !pyr.isEmpty, sample.aligned || !referenceReady else { return }
        guard let terms = slot.terms else { throw CameraFailure("Missing registration scratch.") }
        let rows = slot.rows, warp = slot.warp
        let base = index*RegistrationSlot.warpBytes
        let ptr = warp.contents().advanced(by: base)
        ptr.storeBytes(of: Float(-1),toByteOffset: 56,as: Float.self)
        ptr.storeBytes(of: Float(-1),toByteOffset: 60,as: Float.self)
        if (sample.smear ?? 0) > LongMath.blurLimit {
            ptr.storeBytes(of: UInt32(1),toByteOffset: 52,as: UInt32.self)
            return
        }
        let y = sample.planes.luma, ten = sample.color.is10Bit
        let levels = pyr[referenceReady ? 1 : 0]
        for (i,level) in levels.enumerated() {
            try encode(cmd,i == 0 ? "gyro_luma" : "gyro_down",[i == 0 ? y : levels[i-1],level],
                       level.width,level.height,using: encoder) { e in
                if i == 0 { setUniform(ten,e,0) }
            }
        }
        guard referenceReady else { referenceReady = true; return }
        ptr.storeBytes(of: matrix_identity_float3x3,as: simd_float3x3.self)
        ptr.storeBytes(of: Float(1e10),toByteOffset: 48,as: Float.self)
        ptr.storeBytes(of: UInt32(0),toByteOffset: 52,as: UInt32.self)
        for i in levels.indices.reversed() {
            for j in 0..<4 {
                let parameters = SIMD4<UInt32>(4032,3024,UInt32(j),UInt32(1 << (i+1)))
                try encode(cmd,"iclk_terms",[pyr[0][i],levels[i]],4096,1,using: encoder) { e in
                    e.setBuffer(rows,offset: index*RegistrationSlot.rowBytes,index: 0)
                    e.setBuffer(warp,offset: base,index: 1)
                    setUniform(parameters,e,2)
                    e.setBuffer(terms,offset: 0,index: 3)
                }
                try encode(cmd,"iclk",[],256,1,using: encoder) { e in
                    e.setBuffer(terms,offset: 0,index: 0)
                    e.setBuffer(warp,offset: base,index: 1)
                    setUniform(parameters,e,2)
                }
            }
        }
        try encode(cmd,"iclk_quality",[pyr[0][0],levels[0]],256,1,using: encoder) { e in
            e.setBuffer(rows,offset: index*RegistrationSlot.rowBytes,index: 0)
            e.setBuffer(warp,offset: base,index: 1)
            setUniform(Float(sample.smear ?? -1),e,2)
        }
    }

    private func metadata(_ input: StreamFrame, previous: Double) throws -> VideoMetadata {
        let code = CVPixelBufferGetPixelFormatType(input.pixels)
        guard code == run.code else { throw CameraFailure("Stream format changed during exposure.") }
        func attachment(_ key: CFString) -> String? { CVBufferCopyAttachment(input.pixels,key,nil) as? String }
        let transfer = attachment(kCVImageBufferTransferFunctionKey)
        let matrix = attachment(kCVImageBufferYCbCrMatrixKey)
        let primaries = attachment(kCVImageBufferColorPrimariesKey)
        if !warnedColor && (transfer == nil || matrix == nil || primaries == nil) {
            warnedColor = true
            LogStore.shared.warning("Missing video color tags. Using BT.709 defaults for absent tags. transfer=\(transfer ?? "-") matrix=\(matrix ?? "-") primaries=\(primaries ?? "-")")
        }
        let hlg = transfer == kCVImageBufferTransferFunction_ITU_R_2100_HLG as String
        let rec2020 = primaries == kCVImageBufferColorPrimaries_ITU_R_2020 as String || hlg
        var p = LRLinearizeParams()
        p.is10Bit = code == StreamCode.full ? 0 : 1
        p.isFullRange = code == StreamCode.x420 ? 0 : 1
        p.hlgWhiteScale = 3.774
        p.exposureScale = 1
        p.chromaOffsetX = attachment(kCVImageBufferChromaLocationTopFieldKey) == kCVImageBufferChromaLocation_Left as String ? 0 : -0.25
        p.transferID = hlg ? 3 : (transfer == nil || transfer == kCVImageBufferTransferFunction_ITU_R_709_2 as String ? 2 : 1)
        p.gamutID = rec2020 ? 1 : (primaries == kCVImageBufferColorPrimaries_P3_D65 as String ? 0 : 2)
        p.ycbcrMatrixID = rec2020 ? 2 : (matrix == kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String ? 0 : 1)
        if run.options.comet && previous > 0 {
            p.cometDecay = Float(exp2(-(input.pts-previous)/4))
        }
        return VideoMetadata(pts: input.pts, intrinsics: input.k, samples: [], color: p)
    }

    private func raw(_ cmd: MTLCommandBuffer, _ still: CapturedStill) throws {
        guard let sensor, let buffer = still.photo.pixelBuffer, let bytes = still.photo.fileDataRepresentation() else {
            throw CameraFailure("Missing RAW Bulb frame.")
        }
        let c = try inspect(buffer,dng: NativeDNG(bytes),shot: still.shot,raw: sensor)
        let exif = still.photo.metadata[kCGImagePropertyExifDictionary as String] as? [String: Any]
        let iso = (exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.doubleValue
        let seconds = (exif?[kCGImagePropertyExifExposureTime as String] as? NSNumber)?.doubleValue
        if run.options.trace {
            run.control.observedRAW(code: CVPixelBufferGetPixelFormatType(buffer),
                                    iso: iso, seconds: seconds, scale: c.gains.w,
                                    timestamp: still.photo.timestamp.seconds)
        }
        guard let iso, let seconds, abs(seconds-1) <= 0.02,
              LongSettings.matchesISO(iso,target: run.shot.reading.iso) else {
            throw CameraFailure("Bulb frame \(count+1) EXIF mismatch. Expected 1 s ISO \(run.shot.reading.iso), got \(seconds ?? 0) s ISO \(iso ?? 0).")
        }
        if let rawISO, rawISO != iso {
            throw CameraFailure("RAW sensitivity changed during the bracket.")
        }
        rawISO = iso
        LogStore.shared.notice("Bulb frame \(count+1) EXIF S=\(seconds)s ISO=\(iso)")
        resolve.limits = c.limits
        resolve.gains = c.gains
        resolve.matrix = c.transform
        resolve.flags.w = c.geometry.z
        if training == nil {
            calibration = c
            try encode(cmd,"prepareBayer",[sensor,frame]) { setUniform(c,$0,0) }
            return
        }
        var p = LRLinearizeParams()
        p.blackLevel0 = c.black.x; p.blackLevel1 = c.black.y
        p.blackLevel2 = c.black.z; p.blackLevel3 = c.black.w
        p.invWhiteSpan = c.reciprocalRange.x
        p.exposureScale = 1
        p.physClipPostBL = c.limits.y
        p.rawShift = c.gains.w == 0.0625 ? 2 : 0
        // SensorSamples already verified the alignment against the DNG.
        // Preserve every non-padding bit when building a dark master.
        p.rawMask = UInt32(UInt16.max) >> p.rawShift
        p.dngScaleFactor = c.gains.w * Float(1 << p.rawShift)
        try encode(cmd,"linearize_raw_bayer",[sensor,frame]) { setUniform(p,$0,0) }
    }

    private func blend(_ cmd: MTLCommandBuffer, slot: RegistrationSlot? = nil, batch: [Observation] = []) throws {
        let opt = run.options
        let i = UInt32(clamping: count)
        if let training {
            guard count < 5 else { throw CameraFailure("Unexpected sixth calibration frame.") }
            try encode(cmd,"dark_copy",[frame]) { e in
                e.setBuffer(training,offset: 0,index: 0)
                setUniform(i,e,1)
                setUniform(UInt32(opt.raw ? 1 : 0),e,2)
            }
            return
        }
        // Decide once per batch, including tails. Do not specialize mixed
        // formats, variable exposure, Comet decay or Tukey rejection.
        func videoPipeline(_ name: String, eligible: Bool) -> String {
            guard eligible, run.code == StreamCode.full, !batch.isEmpty,
                  batch.allSatisfy({ $0.color.is10Bit == 0 && $0.color.isFullRange == 1 &&
                      $0.color.exposureScale == 1 && $0.color.cometDecay == 0 }) else { return name }
            let fast = name+"_420f"
            return psos[fast] == nil ? name : fast
        }
        func bindVideo(_ e: MTLComputeCommandEncoder, _ slot: RegistrationSlot) {
            var mask: UInt32 = 0
            for index in 0..<LongSettings.batchSize {
                let sample = batch[min(index,batch.count-1)]
                e.setTexture(sample.planes.luma,index: 4+index)
                e.setTexture(sample.planes.chroma,index: 4+LongSettings.batchSize+index)
                if sample.aligned { mask |= 1 << index }
            }
            batch.map(\.color).withUnsafeBytes { e.setBytes($0.baseAddress!,length: $0.count,index: 1) }
            e.setBuffer(slot.rows,offset: 0,index: 2)
            e.setBuffer(slot.warp,offset: 0,index: 3)
            setUniform(SIMD2(UInt32(batch.count),mask),e,4)
        }
        switch opt.style {
        case .lightTrails:
            guard let slot else { throw CameraFailure("Missing Trails input.") }
            var p = LRLightTrailParams()
            p.lumaW0 = 0.2289746; p.lumaW1 = 0.6917385; p.lumaW2 = 0.0792869
            p.beta = 12; p.tauBgAbs = 0.025; p.kBg = 3.5; p.kDark = 4.5
            p.tauTrailAbs = run.shot.plan.lens == .wide ? 0.04 : 0.035
            p.kTrail = 5; p.sigmaFloor = 0.004; p.cGuard = 0.92
            p.decayGamma = opt.comet ? exp2(-1 / (Float(run.fps)*4)) : 1
            p.hdrCap = 8; p.frameIndex = i; p.warmupFrames = 0; p.nBgCap = 1800
            let kernel = videoPipeline("video_trails_batch",eligible: !opt.comet && p.decayGamma == 1)
            try encode(cmd,kernel,states) { e in
                setUniform(p,e,0)
                bindVideo(e,slot)
            }
        case .motionSmooth:
            var p = LRMotionSmoothParams()
            p.lumaW0 = 0.2289746; p.lumaW1 = 0.6917385; p.lumaW2 = 0.0792869
            p.motionScale = opt.water ? 2 : 1; p.huberK = opt.water ? 2 : 1.345
            p.readNoiseB = 0.004*0.004; p.tukeyC = 4.685; p.estimator = opt.tukey ? 1 : 0
            p.frameIndex = i; p.warmupFrames = UInt32(max(1,run.fps*2/5)); p.rejectRunLimit = 60
            guard let slot else { throw CameraFailure("Missing Smooth input.") }
            let kernel = videoPipeline("video_smooth_batch",eligible: p.estimator == 0)
            try encode(cmd,kernel,states) { e in
                setUniform(p,e,0)
                bindVideo(e,slot)
            }
        case .lowLightBulb:
            var p = LRBulbParams()
            guard let calibration else { throw CameraFailure("Missing Bulb calibration.") }
            p.sigmaReadLin = sqrt(calibration.optics.noise.y)
            p.shotNoiseA = calibration.optics.noise.x
            p.kNegGuard = 6; p.kTempReject = opt.meteors ? 0 : 5.5
            p.frameShutterSec = Float(run.shot.reading.seconds)
            p.kappaDark = hasDark ? 1 : 0
            p.exposureScale = 1; p.frameIndex = i; p.width = 4032; p.height = 3024
            try encode(cmd,"longexp_bulb_accumulate_ds",[frame,dark]+states) { e in
                e.setBuffer(sparse,offset: 0,index: 0)
                setUniform(p,e,1)
            }
        }
    }

    private var inputs: [MTLTexture] {
        states + Array(repeating: states[0],count: 4-states.count)
    }

    // Acquire drawables off the blend worker. One outstanding preview
    // at most, on the same ordered GPU queue as the tracked state textures.
    private func schedulePreview(_ pressure: CapturePressure) {
        let now = ProcessInfo.processInfo.systemUptime
        guard training == nil, pressure.rawValue < CapturePressure.serious.rawValue,
              run.control.exit == .running, backlog?.congested != true,
              now-lastPreview >= 0.95/min(run.options.hudHz,pressure.hz),
              previewFree.wait(timeout: .now()) == .success else { return }
        lastPreview = now
        let params = resolve
        let previewFrame = count+1
        inFlight.enter()
        previewWorker.async { [self] in
            autoreleasepool {
                var submitted = false
                defer {
                    if !submitted { previewFree.signal(); inFlight.leave() }
                }
                let view = run.surface.snapshot()
                guard run.control.exit == .running, let target = run.surface.drawable(view),
                      run.control.exit == .running else { return }
                guard let cmd = queue.makeCommandBuffer() else { run.surface.reject(.command); return }
                var uniforms = params
                uniforms.flags.z = view.flags.rotation
                guard renderPreview(target,cmd,&uniforms) else { run.surface.reject(.encoder); return }
                cmd.addCompletedHandler { @Sendable [self] command in
                    run.surface.complete(command,generation: view.generation,path: .developing)
                    if command.status == .completed && params.flags.x == 2 {
                        LogStore.shared.notice("Bulb preview completed frame=\(previewFrame)")
                    }
                    previewFree.signal()
                    inFlight.leave()
                }
                submitted = true
                cmd.commit()
            }
        }
    }

    private func renderPreview(_ target: CAMetalDrawable, _ cmd: MTLCommandBuffer,
                               _ uniforms: inout ResolveParams) -> Bool {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target.texture
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let e = cmd.makeRenderCommandEncoder(descriptor: pass) else { return false }
        e.setViewport(MTLViewport(originX: 0,originY: 0,width: Double(target.texture.width),
                                  height: Double(target.texture.height),znear: 0,zfar: 1))
        e.setRenderPipelineState(preview)
        for (i,t) in inputs.enumerated() { e.setFragmentTexture(t,index: i) }
        e.setFragmentBytes(&uniforms,length: MemoryLayout<ResolveParams>.stride,index: 0)
        e.drawPrimitives(type: .triangle,vertexStart: 0,vertexCount: 3)
        e.endEncoding()
        cmd.present(target)
        return true
    }

    func submit(_ video: StreamFrame, previous: Double) throws {
        let pressure = CapturePressure.current
        let control = run.control
        guard pressure != .critical else { control.end(.interrupted); return }
        if firstPTS == nil {
            firstPTS = video.pts
            start = ProcessInfo.processInfo.systemUptime
        }
        let duration = Double(run.options.seconds)
        let interval = 1.0/Double(control.cadence)
        let elapsed = video.pts - (firstPTS ?? video.pts)
        // Stay on the sensor timeline across deliberate thermal step-downs.
        if duration > 0 && elapsed >= duration-interval*0.5 {
            if let firstPTS { control.observedVideo(pts: firstPTS+duration,previous: previous,terminal: true) }
            control.end(.stop)
            return
        }
        control.observedVideo(pts: video.pts,previous: previous)
        let info = try metadata(video,previous: previous)
        let last = duration > 0 && elapsed+interval >= duration-interval*0.5
        if let backlog {
            let ticket = try backlog.copy(video.pixels,control: control)
            worker.async { [self] in
                defer { control.dequeued() }
                guard control.exit != .discard, workerError.withLock({ $0 == nil }) else { return }
                if CapturePressure.current == .critical {
                    workerError.withLock { $0 = "Exposure interrupted by memory or thermal pressure." }
                    control.end(.interrupted)
                    return
                }
                do {
                    try autoreleasepool {
                        if building == nil {
                            guard slots.wait(timeout: .now() + .seconds(5)) == .success else {
                                throw CameraFailure("Metal stopped responding.")
                            }
                            building = available.withLock { $0.popLast() }
                        }
                        guard let slot = building else { throw CameraFailure("Missing video staging slot.") }
                        let planes = try backlog.load(ticket)
                        batch.append(Observation(planes: planes,input: info))
                        if batch.count >= LongSettings.batchLimit(control.cadence) || last {
                            try commitBatch(slot,pressure: CapturePressure.current)
                        }
                    }
                } catch {
                    workerError.withLock { $0 = error.localizedDescription }
                    control.end(.interrupted)
                }
            }
        } else {
            // A direct P010 texture may never wait behind queued work.
            guard slots.wait(timeout: .now()) == .success else {
                control.drop("GPU busy")
                if last { control.end(.stop) }
                return
            }
            guard let slot = available.withLock({ $0.popLast() }) else { throw CameraFailure("Missing P010 slot.") }
            let planes = try OwnedMTLTexture(video,cache: cache,ten: true)
            batch.append(Observation(planes: planes,input: info))
            try commitBatch(slot,pressure: pressure)
        }
        if last { control.end(.stop) }
    }

    private func commitBatch(_ slot: RegistrationSlot, pressure: CapturePressure) throws {
        let control = run.control
        building = nil
        var committed = false
        defer {
            if !committed {
                batch.removeAll(keepingCapacity: true)
                available.withLock { $0.append(slot) }
                slots.signal()
            }
        }
        guard let cmd = queue.makeCommandBuffer() else { throw CameraFailure("Cannot schedule capture.") }
#if LR_GPU_DIAGNOSTICS
        activeTimes = slot.timings
        defer { activeTimes = nil }
        let first = count
#endif
        if !pyr.isEmpty {
            // Sole consumer on the serial worker. Cover the last shutter
            // without sleeping the camera delegate or extrapolating rotation.
            let tail = batch.count-1
            let close = GyroAligner.coverageEnd(pts: batch[tail].input.pts,
                shutter: run.shot.reading.seconds,lens: run.shot.plan.lens)
            // Keep the short-exposure budget. A 250 ms shutter can still be
            // open at the old 150 ms ceiling. Only the serial 420f worker waits.
            let shutter = run.shot.reading.seconds
            let span = max(shutter,close-batch[tail].input.pts)
            let ceiling = max(0.150,span+0.012)
            let remaining = close-ProcessInfo.processInfo.systemUptime
            let wait = backlog == nil ? 0 : min(ceiling,max(0.045,max(shutter,remaining)+0.012))
            let samples = run.ring.drain(through: close,budget: wait)
            batch[tail].input.samples = samples
            gyro.append(samples)
            // Serial dispatches preserve dependencies on the scratch, warp
            // and pyramid buffers without ending 46 encoders per frame.
#if LR_GPU_DIAGNOSTICS
            let registrationPass = activeTimes?.encoder(cmd,0) ?? cmd.makeComputeCommandEncoder()
#else
            let registrationPass = cmd.makeComputeCommandEncoder()
#endif
            guard let encoder = registrationPass else { throw CameraFailure("Registration unavailable.") }
            defer { encoder.endEncoding() }
            for index in batch.indices {
                let input = batch[index].input
                let warp = gyro.table(pts: input.pts,shutter: run.shot.reading.seconds,
                    lens: run.shot.plan.lens,intrinsics: input.intrinsics,destination: slot.rows,
                    first: !referenceReady,offsetBytes: index*RegistrationSlot.rowBytes)
                batch[index].smear = gyro.smear
                batch[index].aligned = warp
                batch[index].rms = gyro.rms
                batch[index].visualOnly = gyro.visualOnly
                batch[index].liveK = gyro.liveK
                batch[index].calibrated = gyro.measuredReadout
                try registration(cmd,batch[index],slot,index: index,using: encoder)
            }
        }
        let observations = batch
        batch.removeAll(keepingCapacity: true)
        try blend(cmd, slot: slot, batch: observations)
        // Reserve the snapshot until the disk writer has consumed it. Skip a
        // checkpoint under I/O pressure instead of stalling the camera queue.
        // Preserve the 150-frame recovery point. Space subsequent packed writes by at least 30 s.
        // Never encode the terminal prefix twice. Interruption still saves
        // the latest accepted prefix independently.
        let next = count + observations.count
        let terminal = run.options.seconds > 0 && next >= run.options.seconds*run.fps
        let checkpoint = !run.options.reusesSnapshot && !terminal &&
            next - lastCheck >= (lastCheck == 0 ? 150 : max(150,30*run.fps)) && snapshotFree.wait(timeout: .now()) == .success
        if checkpoint {
            do { try encodeSnapshot(cmd) }
            catch { snapshotFree.signal(); throw error }
            lastCheck = count + observations.count
        }
        count += observations.count
        let elapsed = control.progress.elapsed
#if LR_GPU_DIAGNOSTICS
        // Capture the command's mask by value. The reusable slot keeps its zero mask.
        let recordedTimes = activeTimes
#endif
        inFlight.enter()
        cmd.addCompletedHandler { @Sendable [self, observations] command in
            // Core Video requires both texture views to live through GPU use.
            // No CMSampleBuffer, CVPixelBuffer or StreamFrame is captured.
            defer {
                if let backlog { for item in observations { backlog.recycle(item.planes) } }
                withExtendedLifetime(observations) {}
                available.withLock { $0.append(slot) }
                slots.signal()
                inFlight.leave()
            }
            guard command.status == .completed else {
                failed.withLock { $0 = true }
                control.end(.interrupted)
                if checkpoint { snapshotFree.signal() }
                return
            }
            control.gpuBatch(start: command.gpuStartTime,end: command.gpuEndTime,frames: observations.count,trace: run.options.trace)
            var accepted = 0
            var lastRMS = 0.0
            for (index,sample) in observations.enumerated() {
                let ptr = slot.warp.contents().advanced(by: index*RegistrationSlot.warpBytes)
                let drop = sample.aligned ? ptr.load(fromByteOffset: 52,as: UInt32.self) : 0
                if !run.options.tripod {
                    let before = sample.aligned ? ptr.load(fromByteOffset: 56,as: Float.self) : -1
                    let after = sample.aligned ? ptr.load(fromByteOffset: 60,as: Float.self) : -1
                    control.registration(samples: sample.input.samples,smear: sample.smear,pre: before,post: after,
                                         visualOnly: sample.visualOnly,liveK: sample.liveK,calibrated: sample.calibrated)
                }
                if drop != 0 {
                    control.drop(drop == 1 ? "Intra-frame blur" : (drop == 3 ? "OOB/crop" : "Alignment residual"))
                } else {
                    accepted += 1
                    lastRMS = sample.rms
                }
            }
#if LR_GPU_DIAGNOSTICS
            recordedTimes?.report(command,checkpoint: checkpoint,first: first,accepted: accepted,total: observations.count)
#endif
            // Checkpointed captures have a single GPU slot, released
            // only after this prefix (including rejection bits) is consumed.
            let prefix = control.acceptBatch(accepted,rms: lastRMS)
            if checkpoint, let snapshot {
                let image = LongImage(buffer: snapshot, shot: run.shot, style: run.options.style,
                    frames: prefix, elapsed: elapsed, start: start,
                    shutter: run.shot.reading.seconds, dark: hasDark)
                writeCheckpoint(image)
            }
        }
        committed = true
        cmd.commit()
        schedulePreview(pressure)
    }

    private func writeCheckpoint(_ image: LongImage) {
        inFlight.enter()
        let telemetry = run.options.usbTrace ? run.control : nil
        Task { [inFlight,snapshotFree,checkpoints,telemetry] in
            defer { snapshotFree.signal(); inFlight.leave() }
            do {
                let start = ProcessInfo.processInfo.systemUptime
                try await checkpoints.save(image)
                if let telemetry {
                    let bytes = await checkpoints.storedBytes
                    telemetry.checkpointSaved(frames: image.frames,bytes: bytes,
                                              seconds: ProcessInfo.processInfo.systemUptime-start)
                }
                LogStore.shared.notice("Checkpoint saved frames=\(image.frames)")
            }
            catch { LogStore.shared.error("Checkpoint | \(error.localizedDescription)") }
        }
    }

    // Only the resolved snapshot is shared with the disk writer. Never
    // wait for a previous fsync while the sensor is accumulating light.
    private func reserveBulbCheckpoint() -> Bool {
        training == nil && !run.options.diagnostic && (run.options.seconds == 0 || count+1 < run.options.seconds) &&
            count+1-lastCheck >= 20 &&
            snapshotFree.wait(timeout: .now()) == .success
    }

    func consume(still: CapturedStill) async throws {
        let pressure = CapturePressure.current
        if pressure == .critical { run.control.end(.interrupted); return }
        if count == 0 { start = ProcessInfo.processInfo.systemUptime }
        var reserved = reserveBulbCheckpoint()
        defer { if reserved { snapshotFree.signal() } }
        let submission = try autoreleasepool { () throws -> Submission in
            guard let cmd = queue.makeCommandBuffer() else { throw CameraFailure("Cannot schedule capture.") }
            try raw(cmd,still)
            try blend(cmd)
            if reserved { try encodeSnapshot(cmd,frames: count+1) }
            return Submission(cmd: cmd)
        }
        LogStore.shared.notice("Bulb submit frame=\(count+1) checkpoint=\(reserved)")
        do { try await submission.complete() }
        catch {
            // A failed command may have partially written the accumulator.
            // Leave the last durable checkpoint intact.
            failed.withLock { $0 = true }
            throw error
        }
        schedulePreview(pressure)
        let gpuMS = (submission.cmd.gpuEndTime-submission.cmd.gpuStartTime)*1000
        LogStore.shared.notice("Bulb stacked frame=\(count+1) GPUms=\(gpuMS)")
        count += 1
        let rates = run.ring.drain()
        let energy = rates.reduce(0.0) { sum, sample in
            sum + sample.rx*sample.rx + sample.ry*sample.ry + sample.rz*sample.rz
        }
        run.control.frame(count, sqrt(energy / Double(max(1, rates.count))))
        if training != nil {
            if count == 5 { run.control.end(.stop) }
            return
        }
        if reserved, let snapshot {
            reserved = false // the writer now owns the reservation
            let image = LongImage(buffer: snapshot,shot: recordedShot,style: run.options.style,frames: count,
                elapsed: run.control.progress.elapsed,start: start,shutter: run.shot.reading.seconds,dark: hasDark)
            writeCheckpoint(image)
            lastCheck = count
        }
    }

    private func encodeSnapshot(_ cmd: MTLCommandBuffer, frames: Int? = nil) throws {
        guard let snapshot else { throw CameraFailure("Cannot resolve exposure.") }
        if run.options.raw {
            guard let calibration, let cameraRGB else { throw CameraFailure("Missing RAW stack.") }
            try encode(cmd,"demosaicBayer",[states[0],states[1],cameraRGB]) { e in
                setUniform(calibration,e,0)
                setUniform(Float(frames ?? count),e,1)
            }
            try encode(cmd,"resolveBayer",[cameraRGB]) { e in
                e.setBuffer(snapshot,offset: 0,index: 0)
                setUniform(calibration,e,1)
            }
            return
        }
        try encode(cmd,"resolve_snapshot",inputs) { e in
            e.setBuffer(snapshot,offset: 0,index: 0)
            setUniform(resolve,e,1)
        }
    }

    private func resolved() async throws -> LongImage {
        guard let cmd = queue.makeCommandBuffer(), let snapshot else { throw CameraFailure("Cannot resolve exposure.") }
        try encodeSnapshot(cmd)
        try await Submission(cmd: cmd).complete()
        return LongImage(buffer: snapshot,shot: recordedShot,style: run.options.style,frames: count,
                         elapsed: run.control.progress.elapsed,start: start,shutter: run.shot.reading.seconds,dark: hasDark,
                         noise: stackNoise)
    }

    private var stackNoise: SIMD2<Float> {
        guard let c = calibration else { return .zero }
        let y = SIMD3<Float>(0.2289746,0.6917385,0.0792869)
        let scale = simd_dot(c.transform * SIMD3<Float>(repeating: 1),y)
        return SIMD2(c.optics.noise.x*scale,c.optics.noise.y*scale*scale*Float(count))
    }

    private func buildMaster(_ training: MTLBuffer) async throws {
        guard count == 5, let cmd = queue.makeCommandBuffer(),
              let hot = queue.device.makeBuffer(length: PixelSize.gate.pixels*4,options: .storageModeShared),
              let cells = queue.device.makeBuffer(length: 64*48*4,options: .storageModeShared) else {
            throw CameraFailure("Dark calibration needs five complete frames.")
        }
        try encode(cmd,"dark_median",[frame]) { $0.setBuffer(training,offset: 0,index: 0) }
        let noise = BayerCalibration.readNoise(rawISO ?? run.shot.reading.iso)
        try encode(cmd,"dark_cells",[frame],64,48) { e in
            e.setBuffer(cells,offset: 0,index: 0)
            e.setBuffer(hot,offset: 0,index: 1)
            setUniform(noise,e,2)
        }
        try await Submission(cmd: cmd).complete()
        let smooth = cells.contents().assumingMemoryBound(to: Float.self)
        let offset = (0..<(64*48)).reduce(Float(0)) { $0+abs(smooth[$1]) } / Float(64*48)
        guard offset.isFinite, offset < 0.025 else { throw CameraFailure("Cover the lens completely and recalibrate.") }
        var entries = [LRSparseDarkEntry()]
        let raw = hot.contents().assumingMemoryBound(to: Float.self)
        for i in 0..<PixelSize.gate.pixels where raw[i] != 0 {
            guard entries.count <= 200_000 else { throw CameraFailure("Too many hot pixels. Cover the lens and retry.") }
            entries.append(LRSparseDarkEntry(linearIdx: UInt32(i), darkRate: raw[i]/Float(run.shot.reading.seconds)))
        }
        entries[0].linearIdx = UInt32(entries.count-1)
        var data = Data(bytes: cells.contents(),count: 64*48*4)
        entries.withUnsafeBytes { data.append(contentsOf: $0) }
        try LongCodec.validateDark(data)
        try data.write(to: run.darkURL,options: [.atomic,.completeFileProtectionUntilFirstUserAuthentication])
        LogStore.shared.notice("Dark \(run.key) cells=3072 hot=\(entries.count-1) mean=\(offset)")
    }

    private func drainWriter() async {
        // The delegate has been detached and fenced. Release all queued
        // byte ranges before a resolve can overwrite the borrowed snapshot.
        await withCheckedContinuation { done in
            worker.async { [self] in
                backlog?.fence()
                done.resume()
            }
        }
        await withCheckedContinuation { done in
            inFlight.notify(queue: .global(qos: .userInitiated)) { done.resume() }
        }
        // Manual stop, PTS gap or interruption can leave up to five staged
        // observations. Flush in order only after the delegate is fenced.
        if let slot = building, !batch.isEmpty, run.control.exit != .discard {
            do { try autoreleasepool { try commitBatch(slot,pressure: .critical) } }
            catch { failed.withLock { $0 = true } }
            await withCheckedContinuation { done in
                inFlight.notify(queue: .global(qos: .userInitiated)) { done.resume() }
            }
        }
        if !run.options.raw {
            count = run.control.progress.count
            run.control.summarizeVideo(handheld: !run.options.tripod)
        }
    }

    func abort() async {
        defer { CVMetalTextureCacheFlush(cache,0) }
        await drainWriter()
        guard !run.options.diagnostic else { return }
        if run.control.exit == .discard {
            if training == nil { await checkpoints.clear() }
        } else if training == nil && count > 0 {
            do {
                let image = try await resolved()
                try await checkpoints.save(image)
            } catch { LogStore.shared.error("Partial save | \(error.localizedDescription)") }
        }
    }

    func finish() async throws -> LongImage? {
        defer { CVMetalTextureCacheFlush(cache,0) }
        await drainWriter()
        guard !failed.withLock({ $0 }) else { throw CameraFailure("GPU capture failed.") }
        if let error = workerError.withLock({ $0 }) {
            if !run.options.diagnostic && run.control.exit != .discard && count > 0 {
                do {
                    let partial = try await resolved()
                    try await checkpoints.save(partial)
                } catch { LogStore.shared.error("Partial checkpoint | \(error.localizedDescription)") }
            }
            throw CameraFailure(error)
        }
        if run.options.diagnostic && run.control.exit != .stop { return nil }
        let output: LongImage?
        if run.control.exit == .discard {
            if training == nil { await checkpoints.clear() }
            output = nil
        } else if let training {
            guard run.control.exit == .stop, count == 5 else {
                throw CameraFailure("Dark calibration interrupted.")
            }
            try await buildMaster(training)
            output = nil
        } else {
            guard count > 0 else { throw CameraFailure("Stopped before the first complete frame.") }
            let result = try await resolved()
            if run.control.exit == .interrupted {
                try await checkpoints.save(result)
                output = nil
            } else {
                output = result
            }
        }
        return output
    }
}
