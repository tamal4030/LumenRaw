import AVFoundation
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
        // CV's native 420f / P010 normalized views avoid a CPU lock, full-frame
        // copy and texture allocation on pools that reject integer views.
        luma = try plane(0,ten ? .r16Unorm : .r8Unorm)
        chroma = try plane(1,ten ? .rg16Unorm : .rg8Unorm)
        views = retained
    }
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
private struct RegistrationSlot: @unchecked Sendable {
    let rows: MTLBuffer
    let warp: MTLBuffer
}

private func setUniform<T>(_ value: T, _ encoder: MTLComputeCommandEncoder, _ index: Int) {
    withUnsafeBytes(of: value) { encoder.setBytes($0.baseAddress!, length: $0.count, index: index) }
}

/// Single writer: the video delegate, or the session actor for RAW. Ownership
/// transfers back to the actor only after delegate removal and the queue fence.
/// Completion handlers use only immutable resources and synchronized counters.
final class MetalComputeEngine: @unchecked Sendable {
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
    private let frame: MTLTexture
    private let sensor: MTLTexture?
    private let states: [MTLTexture]
    private let pyr: [[MTLTexture]]
    private let dark: MTLTexture
    private let sparse: MTLBuffer
    private let training: MTLBuffer?
    private let hasDark: Bool
    private let snapshot: MTLBuffer?
    private var pending: Task<Void,Error>?
    private var gyro = GyroAligner()
    private var resolve: ResolveParams
    private var count = 0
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
        frame = try texture(opt.raw ? .r32Float : .rgba32Float)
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
        let slots = try (0..<2).map { _ in
            try RegistrationSlot(rows: buffer(3024*9*4), warp: buffer(64))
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

    private func registration(_ cmd: MTLCommandBuffer, _ y: MTLTexture, _ sample: StreamFrame, _ ten: UInt32,
                              _ slot: RegistrationSlot) throws -> Bool {
        let rows = slot.rows, warp = slot.warp
        guard !pyr.isEmpty else { return false }
        let align = gyro.table(run.ring.drain(),pts: sample.pts,shutter: run.shot.reading.seconds,
                              lens: run.shot.plan.lens,intrinsics: sample.k,destination: rows,first: !referenceReady)
        if !align && referenceReady { return false }
        let levels = pyr[referenceReady ? 1 : 0]
        for (i,level) in levels.enumerated() {
            try encode(cmd,i == 0 ? "gyro_luma" : "gyro_down",[i == 0 ? y : levels[i-1],level],
                       level.width,level.height) { e in
                if i == 0 { setUniform(ten,e,0) }
            }
        }
        guard referenceReady else { referenceReady = true; return false }
        warp.contents().storeBytes(of: matrix_identity_float3x3,as: simd_float3x3.self)
        warp.contents().storeBytes(of: Float(1e10),toByteOffset: 48,as: Float.self)
        warp.contents().storeBytes(of: UInt32(0),toByteOffset: 52,as: UInt32.self)
        for i in levels.indices.reversed() {
            for j in 0..<4 {
                try encode(cmd,"iclk",[pyr[0][i],levels[i]],256,1) { e in
                    e.setBuffer(rows,offset: 0,index: 0)
                    e.setBuffer(warp,offset: 0,index: 1)
                    setUniform(SIMD4<UInt32>(4032,3024,UInt32(j),0),e,2)
                }
            }
        }
        return true
    }

    private func video(_ cmd: MTLCommandBuffer, _ input: StreamFrame, _ slot: RegistrationSlot) throws -> (OwnedMTLTexture,Bool) {
        let code = CVPixelBufferGetPixelFormatType(input.pixels)
        guard code == run.code else { throw CameraFailure("Stream format changed during exposure.") }
        let owned = try OwnedMTLTexture(input,cache: cache,ten: code != StreamCode.full)
        let y = owned.luma, c = owned.chroma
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
        let aligned = try registration(cmd,y,input,p.is10Bit,slot)
        try encode(cmd,aligned ? "linearize_registered" : "linearize_video_yuv_to_p3",[y,c,frame]) { e in
            setUniform(p,e,0)
            if aligned {
                e.setBuffer(slot.rows,offset: 0,index: 1)
                e.setBuffer(slot.warp,offset: 0,index: 2)
            }
        }
        return (owned,aligned)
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
                                    iso: iso, seconds: seconds, scale: c.gains.w)
        }
        guard let iso, let seconds, abs(seconds-1) <= 0.02,
              LongSettings.matchesISO(iso,target: run.shot.reading.iso) else {
            throw CameraFailure("Bulb frame \(count+1) EXIF mismatch. Expected 1 s ISO \(run.shot.reading.iso), got \(seconds ?? 0) s ISO \(iso ?? 0).")
        }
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

    private func blend(_ cmd: MTLCommandBuffer, slot: RegistrationSlot? = nil) throws {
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
        switch opt.style {
        case .lightTrails:
            var p = LRLightTrailParams()
            p.lumaW0 = 0.2289746; p.lumaW1 = 0.6917385; p.lumaW2 = 0.0792869
            p.beta = 12; p.tauBgAbs = 0.025; p.kBg = 3.5; p.kDark = 4.5
            p.tauTrailAbs = run.shot.plan.lens == .wide ? 0.04 : 0.035
            p.kTrail = 5; p.sigmaFloor = 0.004; p.cGuard = 0.92
            p.decayGamma = opt.comet ? exp2(-1 / (Float(run.fps)*4)) : 1
            p.hdrCap = 8; p.frameIndex = i; p.warmupFrames = 15; p.nBgCap = 1800
            try encode(cmd,"longexp_light_trails_step",[frame]+states) { e in
                setUniform(p,e,0)
                e.setBuffer(slot?.rows,offset: 0,index: 1)
            }
        case .motionSmooth:
            var p = LRMotionSmoothParams()
            p.lumaW0 = 0.2289746; p.lumaW1 = 0.6917385; p.lumaW2 = 0.0792869
            p.motionScale = opt.water ? 2 : 1; p.huberK = opt.water ? 2 : 1.345
            p.readNoiseB = 0.004*0.004; p.tukeyC = 4.685; p.estimator = opt.tukey ? 1 : 0
            p.frameIndex = i; p.warmupFrames = 12; p.rejectRunLimit = 60
            try encode(cmd,"longexp_motion_smooth_step",[frame]+states) { e in
                // Reserved P² slot. Huber and Tukey have no per-pixel P² state.
                setUniform(LRP2State(),e,0)
                setUniform(p,e,1)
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

    func submit(_ video: StreamFrame) throws {
        let pressure = CapturePressure.current
        let control = run.control
        guard pressure != .critical else { control.end(.interrupted); return }
        guard slots.wait(timeout: .now()) == .success else { control.drop("GPU busy"); return }
        let slot = available.withLock { $0.removeLast() }
        var committed = false
        defer {
            if !committed {
                available.withLock { $0.append(slot) }
                slots.signal()
            }
        }
        if count == 0 { start = ProcessInfo.processInfo.systemUptime }
        guard let cmd = queue.makeCommandBuffer() else { throw CameraFailure("Cannot schedule capture.") }
        let (textures, registered) = try self.video(cmd, video, slot)
        try blend(cmd, slot: slot)
        present(cmd, pressure)
        // Reserve the snapshot until the disk writer has consumed it. Skip a
        // checkpoint under I/O pressure instead of stalling the camera queue.
        let checkpoint = !run.options.diagnostic && run.options.seconds != 3 && run.options.seconds != 5 &&
            count + 1 - lastCheck >= 150 && snapshotFree.wait(timeout: .now()) == .success
        if checkpoint {
            do { try encodeSnapshot(cmd) }
            catch { snapshotFree.signal(); throw error }
            lastCheck = count + 1
        }
        count += 1
        let rms = gyro.rms
        let elapsed = control.progress.elapsed
        inFlight.enter()
        cmd.addCompletedHandler { @Sendable [self, textures] command in
            // Core Video requires both texture views to live through GPU use.
            // No CMSampleBuffer, CVPixelBuffer or StreamFrame is captured.
            defer {
                withExtendedLifetime(textures) {}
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
            if registered && slot.warp.contents().load(fromByteOffset: 52, as: UInt32.self) != 0 {
                control.drop("Registration rejected")
            } else {
                control.accepted(rms)
            }
            if checkpoint, let snapshot {
                let image = LongImage(buffer: snapshot, shot: run.shot, style: run.options.style,
                    frames: control.progress.count, elapsed: elapsed, start: start,
                    shutter: run.shot.reading.seconds, dark: hasDark)
                inFlight.enter()
                Task { [inFlight, snapshotFree] in
                    defer { snapshotFree.signal(); inFlight.leave() }
                    do { try await CheckpointStore.shared.save(image) }
                    catch { LogStore.shared.error("Checkpoint | \(error.localizedDescription)") }
                }
            }
        }
        committed = true
        cmd.commit()
    }

    func consume(still: CapturedStill) async throws {
        let pressure = CapturePressure.current
        if pressure == .critical { run.control.end(.interrupted); return }
        if count == 0 { start = ProcessInfo.processInfo.systemUptime }
        let submission = try autoreleasepool { () throws -> Submission in
            guard let cmd = queue.makeCommandBuffer() else { throw CameraFailure("Cannot schedule capture.") }
            try raw(cmd,still)
            try blend(cmd)
            present(cmd,pressure)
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
        if !run.options.diagnostic && count-lastCheck >= 20 {
            if let pending {
                do { try await pending.value } catch { LogStore.shared.error("Checkpoint | \(error.localizedDescription)") }
                self.pending = nil
            }
            let image = try await resolved()
            pending = Task { try await CheckpointStore.shared.save(image) }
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
        return LongImage(buffer: snapshot,shot: run.shot,style: run.options.style,frames: count,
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
        await withCheckedContinuation { done in
            inFlight.notify(queue: .global(qos: .userInitiated)) { done.resume() }
        }
        count = run.control.progress.count
        if let pending {
            do { try await pending.value } catch { LogStore.shared.error(error.localizedDescription) }
            self.pending = nil
        }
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
