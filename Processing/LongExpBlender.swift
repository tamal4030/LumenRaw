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

    init(_ packed: UnsafeRawPointer, staging: [MTLTexture]) {
        luma = staging[0]
        chroma = staging[1]
        views = []
        luma.replace(region: MTLRegionMake2D(0,0,4032,3024),mipmapLevel: 0,withBytes: packed,bytesPerRow: 4032)
        chroma.replace(region: MTLRegionMake2D(0,0,2016,1512),mipmapLevel: 0,
                       withBytes: packed.advanced(by: PixelSize.gate.pixels),bytesPerRow: 4032)
    }

    init(_ input: StreamFrame, cache: CVMetalTextureCache, ten: Bool) throws {
        let buffer = input.pixels
        guard CVPixelBufferGetWidth(buffer) == 4032, CVPixelBufferGetHeight(buffer) == 3024,
              CVPixelBufferGetPlaneCount(buffer) == 2,
              CVPixelBufferGetWidthOfPlane(buffer,0) == 4032, CVPixelBufferGetHeightOfPlane(buffer,0) == 3024,
              CVPixelBufferGetWidthOfPlane(buffer,1) == 2016, CVPixelBufferGetHeightOfPlane(buffer,1) == 1512,
              CVPixelBufferGetBytesPerRowOfPlane(buffer,0) >= (ten ? 8064 : 4032),
              CVPixelBufferGetBytesPerRowOfPlane(buffer,1) >= (ten ? 8064 : 4032) else {
            throw CameraFailure("Long exposure requires the full Format 54 gate.")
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
    private let capacity: Int
    private let free: OSAllocatedUnfairLock<[Int]>
    private static let diskLimit = 60
    private let disk = OSAllocatedUnfairLock(initialState: Array((0..<VideoBacklog.diskLimit).reversed()))
    private let writer = DispatchQueue(label: "com.lumenraw.video.spill",qos: .userInitiated)
    private let writeFailed = OSAllocatedUnfairLock(initialState: false)
    private let fd: Int32
    enum Ticket: Sendable { case memory(Int), file(Int, DispatchGroup) }

    func fence() { writer.sync {} }

    init(_ storage: MTLBuffer) throws {
        self.storage = storage
        let n = storage.length / Self.bytes - 2
        guard n >= 2 else { throw CameraFailure("Video staging memory unavailable.") }
        capacity = n
        free = OSAllocatedUnfairLock(initialState: Array(0..<n))
        let url = try LongFiles.folder("InFlight").appending(path: UUID().uuidString + ".video")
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
        storage.contents().advanced(by: index * Self.bytes)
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
        // Keep two write buffers in circulation so isolated storage
        // stalls do not block the camera callback. Only a sustained I/O
        // stall needs the final dedicated synchronous scratch region.
        let (index, spill) = free.withLock { pool in
            let spill = pool.count <= min(2,capacity-1)
            return (pool.popLast(),spill)
        }
        let packed = address(index ?? capacity)
        do {
            defer { CVPixelBufferUnlockBaseAddress(buffer,.readOnly) }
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
        }
        let ticket: Ticket
        if let index, !spill {
            ticket = .memory(index)
        } else {
            guard let slot = disk.withLock({ $0.popLast() }) else {
                control.drop("Video backlog full")
                throw CameraFailure("Video processing fell behind. Keeping the completed exposure.")
            }
            let ready = DispatchGroup()
            if let index {
                writer.async(group: ready) { [self] in
                    defer { free.withLock { $0.append(index) } }
                    do { try CheckpointStore.transfer(fd,address(index),Self.bytes,slot*Self.bytes,write: true) }
                    catch {
                        writeFailed.withLock { $0 = true }
                        control.end(.interrupted)
                    }
                }
            } else {
                try CheckpointStore.transfer(fd,packed,Self.bytes,slot*Self.bytes,write: true)
            }
            ticket = .file(slot,ready)
        }
        control.queued(spilled: spill)
        return ticket
    }

    var congested: Bool { disk.withLock { $0.count < Self.diskLimit } }

    func load(_ ticket: Ticket, into textures: [MTLTexture]) throws -> OwnedMTLTexture {
        switch ticket {
        case .memory(let index):
            defer { free.withLock { $0.append(index) } }
            return OwnedMTLTexture(address(index),staging: textures)
        case .file(let slot,let ready):
            defer { disk.withLock { $0.append(slot) } }
            ready.wait()
            guard !writeFailed.withLock({ $0 }) else { throw CameraFailure("Video staging failed. Check free storage.") }
            let ptr = address(capacity+1)
            try CheckpointStore.transfer(fd,ptr,Self.bytes,slot*Self.bytes,write: false)
            return OwnedMTLTexture(ptr,staging: textures)
        }
    }
}

private struct VideoMetadata: @unchecked Sendable {
    let pts: Double
    let intrinsics: simd_float3x3?
    let samples: [LrawGyroSample]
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

// Each in-flight command owns distinct CPU-written registration data. The
// full-resolution state and pyramids are GPU-only, tracked on one Metal queue.
struct RegistrationSlot: @unchecked Sendable {
    let rows: MTLBuffer
    let warp: MTLBuffer
    let staging: [[MTLTexture]]
    static let rowBytes = 3024*9*4
}

private struct Observation: @unchecked Sendable {
    let planes: OwnedMTLTexture
    let color: LRLinearizeParams
    let aligned: Bool
    let rms: Double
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
    private var received = 0
    private let slots = DispatchSemaphore(value: 2)
    private let inFlight = DispatchGroup()
    private let snapshotFree = DispatchSemaphore(value: 1)
    private let failed = OSAllocatedUnfairLock(initialState: false)
    private let available: OSAllocatedUnfairLock<[RegistrationSlot]>
    private let run: LongRun
    private let queue: MTLCommandQueue
    private let cache: CVMetalTextureCache
    private let psos: [String: MTLComputePipelineState]
    private let preview: MTLRenderPipelineState
    private var building: RegistrationSlot?
    private var batch = [Observation]()
    private var firstPTS: Double?
    private let frame: MTLTexture
    private let sensor: MTLTexture?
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
              let queue = device.makeCommandQueue(maxCommandBufferCount: 2),
              CVMetalTextureCacheCreate(nil,nil,device,nil,&textureCache) == kCVReturnSuccess,
              let textureCache else { throw failure }
        guard MemoryLayout<ResolveParams>.stride == 96,
              MemoryLayout<ResolveParams>.offset(of: \.limits) == 80,
              MemoryLayout<ResolveParams>.offset(of: \.matrix) == 32,
              MemoryLayout<simd_float3x3>.stride == 48,
              MemoryLayout<Calibration>.stride == 128,
              MemoryLayout<Calibration>.offset(of: \.geometry) == 96 else { throw failure }
        self.queue = queue
        self.run = run
        cache = textureCache
        let opt = run.options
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
        var formats: [MTLPixelFormat] = []
        if !opt.calibration {
            switch opt.style {
            case .lightTrails: formats = [.rgba32Float,.rg32Float,.rgba32Float,.rg32Float]
            case .motionSmooth: formats = [.rgba32Float,.rgba32Float]
            case .lowLightBulb: formats = opt.raw ? [.r32Float,.r32Float,.r32Float,.r32Float] : [.rgba32Float,.rgba32Float]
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
        // The worker takes a GPU permit before filling either slot.
        // Checkpoints only run on captures with separate queue storage.
        if run.code == StreamCode.full {
            guard let reserved else { throw failure }
            let storage = try (opt.reusesSnapshot ? reserved : buffer(4 * VideoBacklog.bytes))
            backlog = try VideoBacklog(storage)
        } else { backlog = nil }
        // P010 goes directly to the same kernel as a single observation.
        let staged = run.code == StreamCode.full ? LongSettings.batchSize : 0
        let slots = try (0..<(opt.raw ? 0 : 2)).map { _ in
            let planes = try (0..<staged).map { _ in
                try [texture(.r8Unorm,shared: true),texture(.rg8Unorm,2016,1512,shared: true)]
            }
            return try RegistrationSlot(rows: buffer(RegistrationSlot.rowBytes*LongSettings.batchSize),
                warp: buffer(64*LongSettings.batchSize), staging: planes)
        }
        available = OSAllocatedUnfairLock(initialState: slots)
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
        resolve = ResolveParams(flags: SIMD4(UInt32(opt.style.rawValue),opt.raw ? 1 : 0,0,0))
    }

    private func encode(_ command: MTLCommandBuffer, _ name: String, _ textures: [MTLTexture],
                        _ width: Int = 4032, _ height: Int = 3024,
                        _ bind: (MTLComputeCommandEncoder) -> Void) throws {
        guard let pso = psos[name], let encoder = command.makeComputeCommandEncoder() else {
            throw CameraFailure("Cannot encode the exposure.")
        }
        encoder.setComputePipelineState(pso)
        for (i,t) in textures.enumerated() { encoder.setTexture(t,index: i) }
        bind(encoder)
        let tg = name == "iclk" ? MTLSize(width: 256,height: 1,depth: 1) : MTLSize(width: 16,height: 16,depth: 1)
        encoder.dispatchThreads(MTLSize(width: width,height: height,depth: 1),threadsPerThreadgroup: tg)
        encoder.endEncoding()
    }

    private func registration(_ cmd: MTLCommandBuffer, _ sample: Observation,
                              _ slot: RegistrationSlot, index: Int) throws {
        guard !pyr.isEmpty, sample.aligned || !referenceReady else { return }
        let rows = slot.rows, warp = slot.warp
        let y = sample.planes.luma, ten = sample.color.is10Bit
        let levels = pyr[referenceReady ? 1 : 0]
        for (i,level) in levels.enumerated() {
            try encode(cmd,i == 0 ? "gyro_luma" : "gyro_down",[i == 0 ? y : levels[i-1],level],
                       level.width,level.height) { e in
                if i == 0 { setUniform(ten,e,0) }
            }
        }
        guard referenceReady else { referenceReady = true; return }
        warp.contents().advanced(by: index*64).storeBytes(of: matrix_identity_float3x3,as: simd_float3x3.self)
        warp.contents().advanced(by: index*64).storeBytes(of: Float(1e10),toByteOffset: 48,as: Float.self)
        warp.contents().advanced(by: index*64).storeBytes(of: UInt32(0),toByteOffset: 52,as: UInt32.self)
        for i in levels.indices.reversed() {
            for j in 0..<4 {
                try encode(cmd,"iclk",[pyr[0][i],levels[i]],256,1) { e in
                    e.setBuffer(rows,offset: index*RegistrationSlot.rowBytes,index: 0)
                    e.setBuffer(warp,offset: index*64,index: 1)
                    setUniform(SIMD4<UInt32>(4032,3024,UInt32(j),0),e,2)
                }
            }
        }
    }

    private func metadata(_ input: StreamFrame) throws -> VideoMetadata {
        let code = CVPixelBufferGetPixelFormatType(input.pixels)
        guard code == run.code else { throw CameraFailure("Stream format changed during exposure.") }
        func attachment(_ key: CFString) -> String? { CVBufferCopyAttachment(input.pixels,key,nil) as? String }
        let transfer = attachment(kCVImageBufferTransferFunctionKey)
        let matrix = attachment(kCVImageBufferYCbCrMatrixKey)
        let primaries = attachment(kCVImageBufferColorPrimariesKey)
        let hlg = transfer == kCVImageBufferTransferFunction_ITU_R_2100_HLG as String
        let rec2020 = primaries == kCVImageBufferColorPrimaries_ITU_R_2020 as String || hlg
        var p = LRLinearizeParams()
        p.is10Bit = code == StreamCode.full ? 0 : 1
        p.isFullRange = code == StreamCode.x420 ? 0 : 1
        p.hlgWhiteScale = 3.774
        p.exposureScale = 1
        p.chromaOffsetX = attachment(kCVImageBufferChromaLocationTopFieldKey) == kCVImageBufferChromaLocation_Left as String ? 0 : -0.25
        p.transferID = hlg ? 3 : (transfer == kCVImageBufferTransferFunction_ITU_R_709_2 as String ? 2 : 1)
        p.gamutID = rec2020 ? 1 : (primaries == kCVImageBufferColorPrimaries_P3_D65 as String ? 0 : 2)
        p.ycbcrMatrixID = rec2020 ? 2 : (matrix == kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String ? 0 : 1)
        return VideoMetadata(pts: input.pts, intrinsics: input.k, samples: run.ring.drain(), color: p)
    }

    private func observation(_ input: VideoMetadata, _ slot: RegistrationSlot, _ owned: OwnedMTLTexture) -> Observation {
        let index = batch.count
        let aligned = !pyr.isEmpty && gyro.table(input.samples,pts: input.pts,shutter: run.shot.reading.seconds,
            lens: run.shot.plan.lens,intrinsics: input.intrinsics,destination: slot.rows,first: count+index == 0,
            offsetBytes: index*RegistrationSlot.rowBytes)
        return Observation(planes: owned,color: input.color,aligned: aligned,rms: gyro.rms)
    }

    private func raw(_ cmd: MTLCommandBuffer, _ still: CapturedStill) throws {
        guard let sensor, let buffer = still.photo.pixelBuffer, let bytes = still.photo.fileDataRepresentation() else {
            throw CameraFailure("Missing RAW Bulb frame.")
        }
        let c = try inspect(buffer,dng: NativeDNG(bytes),shot: still.shot,raw: sensor)
        let exif = still.photo.metadata[kCGImagePropertyExifDictionary as String] as? [String: Any]
        let iso = (exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.doubleValue
        let seconds = (exif?[kCGImagePropertyExifExposureTime as String] as? NSNumber)?.doubleValue
        if run.options.diagnostic {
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
        var p = LRLinearizeParams()
        p.blackLevel0 = c.black.x; p.blackLevel1 = c.black.y
        p.blackLevel2 = c.black.z; p.blackLevel3 = c.black.w
        p.invWhiteSpan = c.reciprocalRange.x
        p.exposureScale = 1
        p.physClipPostBL = c.limits.y
        p.rawShift = c.gains.w == 0.0625 ? 2 : 0
        p.rawMask = c.gains.w == 1 ? 0xfff : 0x3fff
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
        func bindVideo(_ e: MTLComputeCommandEncoder, _ slot: RegistrationSlot) {
            var mask: UInt32 = 0
            for index in 0..<LongSettings.batchSize {
                let sample = batch[min(index,batch.count-1)]
                e.setTexture(sample.planes.luma,index: 4+index)
                e.setTexture(sample.planes.chroma,index: 7+index)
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
            p.hdrCap = 8; p.frameIndex = i; p.warmupFrames = 15; p.nBgCap = 1800
            try encode(cmd,"video_trails_batch",states) { e in
                setUniform(p,e,0)
                bindVideo(e,slot)
            }
        case .motionSmooth:
            var p = LRMotionSmoothParams()
            p.lumaW0 = 0.2289746; p.lumaW1 = 0.6917385; p.lumaW2 = 0.0792869
            p.motionScale = opt.water ? 2 : 1; p.huberK = opt.water ? 2 : 1.345
            p.readNoiseB = 0.004*0.004; p.tukeyC = 4.685; p.estimator = opt.tukey ? 1 : 0
            p.frameIndex = i; p.warmupFrames = 12; p.rejectRunLimit = 60
            guard let slot else { throw CameraFailure("Missing Smooth input.") }
            try encode(cmd,"video_smooth_batch",states) { e in
                setUniform(p,e,0)
                bindVideo(e,slot)
            }
        case .lowLightBulb:
            var p = LRBulbParams()
            p.sigmaReadLin = BayerCalibration.readNoise(run.shot.reading.iso)
            p.shotNoiseA = Float(run.shot.reading.iso/100/3567)
            p.kNegGuard = 6; p.kTempReject = opt.meteors ? 0 : 5.5
            p.frameShutterSec = Float(run.shot.reading.seconds)
            p.kappaDark = hasDark ? 1 : 0
            p.exposureScale = 1; p.frameIndex = i; p.width = 4032; p.height = 3024
            if opt.raw {
                try encode(cmd,"longexp_bulb_accumulate_ds",[frame,dark]+states) { e in
                    e.setBuffer(sparse,offset: 0,index: 0)
                    setUniform(p,e,1)
                }
            } else {
                try encode(cmd,"bulb_video",[frame]+states+[dark]) { e in
                    setUniform(p,e,0)
                    e.setBuffer(sparse,offset: 0,index: 1)
                }
            }
        }
    }

    private var inputs: [MTLTexture] {
        states + Array(repeating: states[0],count: 4-states.count)
    }

    private func present(_ cmd: MTLCommandBuffer, _ pressure: CapturePressure) {
        let now = ProcessInfo.processInfo.systemUptime
        guard training == nil, pressure != .critical,
              now-lastPreview >= 0.95/min(run.options.hudHz,pressure.hz) else { return }
        let view = run.surface.snapshot()
        guard let target = view.layer?.nextDrawable() else { return }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target.texture
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let e = cmd.makeRenderCommandEncoder(descriptor: pass) else { return }
        resolve.flags.z = view.flags.rotation
        e.setRenderPipelineState(preview)
        for (i,t) in inputs.enumerated() { e.setFragmentTexture(t,index: i) }
        e.setFragmentBytes(&resolve,length: MemoryLayout<ResolveParams>.stride,index: 0)
        e.drawPrimitives(type: .triangle,vertexStart: 0,vertexCount: 3)
        e.endEncoding()
        cmd.present(target)
        lastPreview = now
    }

    func submit(_ video: StreamFrame, previous: Double) throws {
        let pressure = CapturePressure.current
        let control = run.control
        guard pressure != .critical else { control.end(.interrupted); return }
        if firstPTS == nil {
            firstPTS = video.pts
            start = ProcessInfo.processInfo.systemUptime
        }
        let target = run.options.seconds*run.fps
        // End on the sensor timeline, independent of GPU completion latency.
        if target > 0, let firstPTS, (video.pts-firstPTS)*Double(run.fps) >= Double(target)-0.5 {
            control.end(.stop)
            return
        }
        control.observedVideo(pts: video.pts,previous: previous)
        let info = try metadata(video)
        received += 1
        let last = target > 0 && received == target
        if let backlog {
            let ticket = try backlog.copy(video.pixels,control: control)
            worker.async { [self] in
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
                        let planes = try backlog.load(ticket,into: slot.staging[batch.count])
                        control.dequeued()
                        batch.append(observation(info,slot,planes))
                        if batch.count == LongSettings.batchSize || last {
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
            batch.append(observation(info,slot,planes))
            try commitBatch(slot,pressure: pressure)
        }
        if last { control.end(.stop) }
    }

    private func commitBatch(_ slot: RegistrationSlot, pressure: CapturePressure) throws {
        let control = run.control
        let observations = batch
        building = nil
        batch.removeAll(keepingCapacity: true)
        var committed = false
        defer {
            if !committed {
                available.withLock { $0.append(slot) }
                slots.signal()
            }
        }
        guard let cmd = queue.makeCommandBuffer() else { throw CameraFailure("Cannot schedule capture.") }
        for (index,sample) in observations.enumerated() {
            try registration(cmd,sample,slot,index: index)
        }
        try blend(cmd, slot: slot, batch: observations)
        if control.exit == .running && pressure != .serious && backlog?.congested != true {
            present(cmd, pressure)
        }
        // Reserve the snapshot until the disk writer has consumed it. Skip a
        // checkpoint under I/O pressure instead of stalling the camera queue.
        let checkpoint = !run.options.reusesSnapshot &&
            count + observations.count - lastCheck >= 150 && snapshotFree.wait(timeout: .now()) == .success
        if checkpoint {
            do { try encodeSnapshot(cmd) }
            catch { snapshotFree.signal(); throw error }
            lastCheck = count + observations.count
        }
        count += observations.count
        let elapsed = control.progress.elapsed
        inFlight.enter()
        cmd.addCompletedHandler { @Sendable [self, observations] command in
            // Core Video requires both texture views to live through GPU use.
            // No CMSampleBuffer, CVPixelBuffer or StreamFrame is captured.
            defer {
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
            control.gpuBatch(start: command.gpuStartTime,end: command.gpuEndTime)
            for (index,sample) in observations.enumerated() {
                if sample.aligned && slot.warp.contents().load(fromByteOffset: index*64+52, as: UInt32.self) != 0 {
                    control.drop("Registration rejected")
                } else {
                    control.accepted(sample.rms)
                }
            }
            if checkpoint, let snapshot {
                let image = LongImage(buffer: snapshot, shot: run.shot, style: run.options.style,
                    frames: control.progress.count, elapsed: elapsed, start: start,
                    shutter: run.shot.reading.seconds, dark: hasDark)
                writeCheckpoint(image)
            }
        }
        committed = true
        cmd.commit()
    }

    private func writeCheckpoint(_ image: LongImage) {
        inFlight.enter()
        Task { [inFlight,snapshotFree] in
            defer { snapshotFree.signal(); inFlight.leave() }
            do { try await CheckpointStore.shared.save(image) }
            catch { LogStore.shared.error("Checkpoint | \(error.localizedDescription)") }
        }
    }

    // Only the resolved snapshot is shared with the disk writer. Never
    // wait for a previous fsync while the sensor is accumulating light.
    private func reserveBulbCheckpoint() -> Bool {
        training == nil && !run.options.diagnostic && count+1-lastCheck >= 20 &&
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
            present(cmd,pressure)
            if reserved { try encodeSnapshot(cmd) }
            return Submission(cmd: cmd)
        }
        try await submission.complete()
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

    private func encodeSnapshot(_ cmd: MTLCommandBuffer) throws {
        guard let snapshot else { throw CameraFailure("Cannot resolve exposure.") }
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
                         elapsed: run.control.progress.elapsed,start: start,shutter: run.shot.reading.seconds,dark: hasDark)
    }

    private func buildMaster(_ training: MTLBuffer) async throws {
        guard count == 5, let cmd = queue.makeCommandBuffer(),
              let hot = queue.device.makeBuffer(length: PixelSize.gate.pixels*4,options: .storageModeShared),
              let cells = queue.device.makeBuffer(length: 64*48*4,options: .storageModeShared) else {
            throw CameraFailure("Dark calibration needs five complete frames.")
        }
        try encode(cmd,"dark_median",[frame]) { $0.setBuffer(training,offset: 0,index: 0) }
        let noise = BayerCalibration.readNoise(run.shot.reading.iso)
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
        // Manual stop, PTS gap or interruption can leave one or two staged
        // observations. Flush in order only after the delegate is fenced.
        if let slot = building, !batch.isEmpty, run.control.exit != .discard {
            do { try autoreleasepool { try commitBatch(slot,pressure: .critical) } }
            catch { failed.withLock { $0 = true } }
            await withCheckedContinuation { done in
                inFlight.notify(queue: .global(qos: .userInitiated)) { done.resume() }
            }
        }
        count = run.control.progress.count
    }

    func abort() async {
        defer { CVMetalTextureCacheFlush(cache,0) }
        await drainWriter()
        guard !run.options.diagnostic else { return }
        if run.control.exit == .discard {
            if training == nil { await CheckpointStore.shared.clear() }
        } else if training == nil && count > 0 {
            do {
                let image = try await resolved()
                try await CheckpointStore.shared.save(image)
            } catch { LogStore.shared.error("Partial save | \(error.localizedDescription)") }
        }
    }

    func finish() async throws -> LongImage? {
        defer { CVMetalTextureCacheFlush(cache,0) }
        await drainWriter()
        guard !failed.withLock({ $0 }) else { throw CameraFailure("GPU capture failed.") }
        if let error = workerError.withLock({ $0 }) {
            if !run.options.diagnostic && run.control.exit != .discard && count > 0 {
                let partial = try await resolved()
                try await CheckpointStore.shared.save(partial)
            }
            throw CameraFailure(error)
        }
        if run.options.diagnostic && run.control.exit != .stop { return nil }
        let output: LongImage?
        if run.control.exit == .discard {
            if training == nil { await CheckpointStore.shared.clear() }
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
                try await CheckpointStore.shared.save(result)
                output = nil
            } else {
                output = result
            }
        }
        return output
    }
}
