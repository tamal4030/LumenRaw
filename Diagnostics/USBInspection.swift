import AVFoundation
import ImageIO
import Metal
import simd
import UniformTypeIdentifiers

struct USBImageMetrics: Encodable, Sendable {
    let file: String
    let width: Int
    let height: Int
    let depth: Int
    let iso: Double?
    let exposureSeconds: Double?
    let orientation: Int?
    let previewWidth: Int
    let previewHeight: Int
    let rgbHistogram: [[Int]]
    let clippedChannels: [Int]
    let modeCode: Int
    let modeFraction: Double
    let gainMap: String?
    let altHeadroomEV: Double?
    let missingLongTags: [String]
    let whitePixels: Int
    let whiteFraction: Double
    let brightFraction: Double
    let linearP3: LinearP3Stats?
}

enum USBInspection {
    static func write<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(value).write(to: url, options: .atomic)
    }

    static func dng(_ still: CapturedStill) throws -> [String: [Double]] {
        guard let buffer = still.photo.pixelBuffer, let bytes = still.photo.fileDataRepresentation(),
              CVPixelBufferGetPixelFormatType(buffer) == still.shot.plan.lens.bayer.rawValue else {
            throw CameraFailure("Missing native Bayer frame.")
        }
        let tags = try NativeDNG(bytes)
        var result = [String: [Double]]()
        for id in [256,257,258,33422,50714,50717,50728,50730,50829] {
            if let name = BayerCalibration.tags[id] { result[name] = try tags.tag(id) }
        }
        return result
    }

    static func inspect(_ url: URL, stats: LinearP3Stats?) throws -> USBImageMetrics {
        try autoreleasepool {
            let error = CameraFailure("Unable to inspect \(url.lastPathComponent).")
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1600,
                kCGImageSourceShouldCache: false
            ]
            let uncached = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithURL(url as CFURL, uncached) else { throw error }
            defer { CGImageSourceRemoveCacheAtIndex(source,0) }
            guard let tags = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
                  let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
                  max(thumb.width, thumb.height) <= 1600, let space = CGColorSpace(name: CGColorSpace.displayP3),
                  let bitmap = CGContext(data: nil, width: thumb.width, height: thumb.height, bitsPerComponent: 8,
                      bytesPerRow: thumb.width * 4, space: space,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
                  let pixels = bitmap.data?.assumingMemoryBound(to: UInt8.self) else { throw error }
            let folder = url.deletingLastPathComponent()
            let name = url.deletingPathExtension().lastPathComponent
            let preview = folder.appending(path: "preview_\(name).png")
            guard let writer = CGImageDestinationCreateWithURL(preview as CFURL, UTType.png.identifier as CFString, 1, nil) else {
                throw error
            }
            CGImageDestinationAddImage(writer, thumb, nil)
            guard CGImageDestinationFinalize(writer) else { throw error }
            bitmap.draw(thumb, in: CGRect(x: 0, y: 0, width: thumb.width, height: thumb.height))
            let n = thumb.width * thumb.height
            var bins = [Int](repeating: 0, count: 768)
            var gray = [Int](repeating: 0,count: 256)
            var white = 0
            var bright = 0
            for i in 0..<n {
                let offset = i * 4
                let r = Int(pixels[offset]), g = Int(pixels[offset+1]), b = Int(pixels[offset+2])
                gray[(r+g+b+1)/3] += 1
                bins[r] += 1
                bins[256+g] += 1
                bins[512+b] += 1
                if min(r,g,b) >= 254 { white += 1 }
                if min(r,g,b) >= 245 { bright += 1 }
            }
            let exif = tags[kCGImagePropertyExifDictionary as String] as? [String: Any]
            let tiff = tags[kCGImagePropertyTIFFDictionary as String] as? [String:Any]
            let requiredTIFF = [kCGImagePropertyTIFFMake,kCGImagePropertyTIFFModel,kCGImagePropertyTIFFSoftware,
                                kCGImagePropertyTIFFDateTime,kCGImagePropertyTIFFImageDescription]
            let requiredEXIF = [kCGImagePropertyExifDateTimeOriginal,kCGImagePropertyExifDateTimeDigitized,
                kCGImagePropertyExifSubsecTime,kCGImagePropertyExifSubsecTimeOriginal,kCGImagePropertyExifSubsecTimeDigitized,
                kCGImagePropertyExifOffsetTime,kCGImagePropertyExifOffsetTimeOriginal,kCGImagePropertyExifOffsetTimeDigitized,
                kCGImagePropertyExifLensMake,kCGImagePropertyExifLensModel,kCGImagePropertyExifLensSpecification,
                kCGImagePropertyExifFNumber,kCGImagePropertyExifFocalLength,kCGImagePropertyExifFocalLenIn35mmFilm,
                kCGImagePropertyExifExposureBiasValue,kCGImagePropertyExifWhiteBalance,kCGImagePropertyExifColorSpace]
            if url.pathExtension == "heic" {
                for key in [kCGImagePropertyExifSubsecTime,kCGImagePropertyExifSubsecTimeOriginal,
                            kCGImagePropertyExifSubsecTimeDigitized] where exif?[key as String] == nil {
                    throw CameraFailure("Missing HEIC subsecond tag \(key).")
                }
            }
            var missing = requiredTIFF.map { $0 as String }.filter { tiff?[$0] == nil }
            missing += requiredEXIF.map { $0 as String }.filter { exif?[$0] == nil }
            let gain = url.pathExtension == "heic" ? GainMap.read(source) : nil
            var ev: Double?
            if let gain {
                ev = HEIFInspector.isoHeadroom(try Data(contentsOf: url,options: .alwaysMapped))
                guard gain.size == PixelSize(width: 2016,height: 1512), (ev ?? 0) >= GainPlanes.threshold else {
                    throw CameraFailure("Invalid ISO map shape, associations or headroom.")
                }
            }
            let modal = gray.max() ?? 0
            let metrics = USBImageMetrics(file: url.lastPathComponent,
                width: tags[kCGImagePropertyPixelWidth as String] as? Int ?? 0,
                height: tags[kCGImagePropertyPixelHeight as String] as? Int ?? 0,
                depth: tags[kCGImagePropertyDepth as String] as? Int ?? 0,
                iso: (exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.doubleValue,
                exposureSeconds: (exif?[kCGImagePropertyExifExposureTime as String] as? NSNumber)?.doubleValue,
                orientation: tags[kCGImagePropertyOrientation as String] as? Int,
                previewWidth: thumb.width, previewHeight: thumb.height,
                rgbHistogram: (0..<3).map { Array(bins[($0*256)..<(($0+1)*256)]) },
                clippedChannels: [bins[255], bins[511], bins[767]],
                modeCode: gray.firstIndex(of: modal) ?? 0, modeFraction: Double(modal)/Double(n),
                gainMap: gain?.label,altHeadroomEV: ev,missingLongTags: stats == nil ? [] : missing,whitePixels: white,
                whiteFraction: Double(white) / Double(n), brightFraction: Double(bright) / Double(n), linearP3: stats)
            try write(metrics, to: folder.appending(path: "\(name).json"))
            return metrics
        }
    }

    static func linear(_ image: LongImage) throws -> LinearP3Stats {
        guard image.buffer.length == PixelSize.gate.pixels * 16 else { throw CameraFailure("Invalid resolve size.") }
        let pixels = image.buffer.contents().assumingMemoryBound(to: SIMD4<Float>.self)
        let values = stride(from: 0, to: PixelSize.gate.pixels, by: 223).map { pixels[$0] }
        return try LinearP3Stats(values)
    }

    // A scene can legitimately be nearly black. Check a known two-frame
    // linear-light mean with the production kernel independently of scene data.
    static func verifyBlend() throws -> Float {
        let cache = try PipelineCache.shared()
        let state = try cache.pipeline("video_smooth_batch")
        let failure = CameraFailure("Motion Smooth linear blend check failed.")
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float,
            width: 1, height: 1, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = [.shaderRead, .shaderWrite]
        guard let cmd = cache.exportQueue.makeCommandBuffer(),
              let mean = cache.device.makeTexture(descriptor: descriptor),
              let variance = cache.device.makeTexture(descriptor: descriptor) else { throw failure }
        let region = MTLRegionMake2D(0, 0, 1, 1)
        let one = MTLSize(width: 1, height: 1, depth: 1)
        var params = LRMotionSmoothParams()
        params.lumaW0 = 0.2289746
        params.lumaW1 = 0.6917385
        params.lumaW2 = 0.0792869
        params.readNoiseB = 0.000016
        params.warmupFrames = 12
        params.motionScale = 1
        // Two neutral 420f codes with an exactly complementary linear
        // mean, plus a third bound texture outside the partial batch.
        let plane = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm,
            width: 1,height: 1,mipmapped: false)
        plane.storageMode = .shared
        plane.usage = .shaderRead
        guard let low = cache.device.makeTexture(descriptor: plane),
              let high = cache.device.makeTexture(descriptor: plane) else { throw failure }
        plane.pixelFormat = .rg8Unorm
        guard let uv = cache.device.makeTexture(descriptor: plane),
              let rows = cache.device.makeBuffer(length: RegistrationSlot.rowBytes*LongSettings.batchSize,options: .storageModeShared),
              let warp = cache.device.makeBuffer(length: RegistrationSlot.warpBytes*LongSettings.batchSize,options: .storageModeShared),
              let encoder = cmd.makeComputeCommandEncoder() else { throw failure }
        var dark: UInt8 = 25
        var light: UInt8 = 230
        var neutral: UInt16 = 0x8080
        low.replace(region: region,mipmapLevel: 0,withBytes: &dark,bytesPerRow: 1)
        high.replace(region: region,mipmapLevel: 0,withBytes: &light,bytesPerRow: 1)
        uv.replace(region: region,mipmapLevel: 0,withBytes: &neutral,bytesPerRow: 2)
        var color = LRLinearizeParams()
        color.exposureScale = 1
        color.isFullRange = 1
        var batch = SIMD2<UInt32>(2,0)
        encoder.setComputePipelineState(state)
        encoder.setTexture(mean,index: 0)
        encoder.setTexture(variance,index: 1)
        for i in 0..<LongSettings.batchSize {
            encoder.setTexture(i == 0 ? low : high,index: 4+i)
            encoder.setTexture(uv,index: 4+LongSettings.batchSize+i)
        }
        encoder.setBytes(&params,length: MemoryLayout<LRMotionSmoothParams>.stride,index: 0)
        Array(repeating: color,count: LongSettings.batchSize).withUnsafeBytes { encoder.setBytes($0.baseAddress!,length: $0.count,index: 1) }
        encoder.setBuffer(rows,offset: 0,index: 2)
        encoder.setBuffer(warp,offset: 0,index: 3)
        encoder.setBytes(&batch,length: 8,index: 4)
        encoder.dispatchThreads(one,threadsPerThreadgroup: one)
        encoder.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        guard cmd.status == .completed else { throw failure }
        var result = SIMD4<Float>.zero
        mean.getBytes(&result, bytesPerRow: 16, from: region, mipmapLevel: 0)
        guard result.w == 2, (0..<3).allSatisfy({ abs(result[$0] - 0.5) < 0.00001 }) else { throw failure }
        return result.x
    }

    // A moving point crosses one of two stationary sites after warmup.
    // Exercise the production batch, packed statistics and final resolve.
    static func verifyTrail() throws -> Float {
        let cache = try PipelineCache.shared()
        let error = CameraFailure("Light Trails flash or stationary background check failed.")
        let device = cache.device
        func texture(_ format: MTLPixelFormat, _ width: Int) throws -> MTLTexture {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width,
                                                                height: 1, mipmapped: false)
            desc.storageMode = .shared
            desc.usage = [.shaderRead,.shaderWrite]
            guard let t = device.makeTexture(descriptor: desc) else { throw error }
            return t
        }
        let state = try [texture(.rgba32Float,2),texture(.r32Float,4),texture(.rgba32Float,2),texture(.r32Float,4)]
        let base = try texture(.r8Unorm,2)
        let flash = try texture(.r8Unorm,2)
        let uv = try texture(.rg8Unorm,1)
        var dark: UInt16 = 0x1919
        var hit: UInt16 = 0x19C8
        var neutral: UInt16 = 0x8080
        let pair = MTLRegionMake2D(0,0,2,1)
        base.replace(region: pair,mipmapLevel: 0,withBytes: &dark,bytesPerRow: 2)
        flash.replace(region: pair,mipmapLevel: 0,withBytes: &hit,bytesPerRow: 2)
        uv.replace(region: MTLRegionMake2D(0,0,1,1),mipmapLevel: 0,withBytes: &neutral,bytesPerRow: 2)
        guard let cmd = cache.exportQueue.makeCommandBuffer(),
              let rows = device.makeBuffer(length: RegistrationSlot.rowBytes*LongSettings.batchSize,options: .storageModeShared),
              let warp = device.makeBuffer(length: RegistrationSlot.warpBytes*LongSettings.batchSize,options: .storageModeShared),
              let out = device.makeBuffer(length: 32,options: .storageModeShared) else { throw error }
        var color = LRLinearizeParams()
        color.exposureScale = 1
        color.isFullRange = 1
        var batch = SIMD2<UInt32>(UInt32(LongSettings.batchSize),0)
        var p = LRLightTrailParams()
        p.nBgCap = 1800
        p.warmupFrames = 15
        p.sigmaFloor = 0.004
        p.tauTrailAbs = 0.04
        p.tauBgAbs = 0.025
        p.kBg = 3.5
        p.kDark = 4.5
        p.kTrail = 5
        p.beta = 12
        p.cGuard = 0.92
        p.decayGamma = 1
        let blend = try cache.pipeline("video_trails_batch")
        let resolve = try cache.pipeline("resolve_snapshot")
        for i in 0...3 {
            guard let e = cmd.makeComputeCommandEncoder() else { throw error }
            e.setComputePipelineState(i == 3 ? resolve : blend)
            for (index,t) in state.enumerated() { e.setTexture(t,index: index) }
            if i == 3 {
                var params = ResolveParams(flags: .zero)
                e.setBuffer(out,offset: 0,index: 0)
                e.setBytes(&params,length: MemoryLayout<ResolveParams>.stride,index: 1)
            } else {
                for j in 0..<LongSettings.batchSize {
                    e.setTexture(i == 2 && j == 3 ? flash : base,index: 4+j)
                    e.setTexture(uv,index: 4+LongSettings.batchSize+j)
                }
                p.frameIndex = UInt32(LongSettings.batchSize*i)
                e.setBytes(&p,length: MemoryLayout<LRLightTrailParams>.stride,index: 0)
                Array(repeating: color,count: LongSettings.batchSize).withUnsafeBytes { e.setBytes($0.baseAddress!,length: $0.count,index: 1) }
                e.setBuffer(rows,offset: 0,index: 2)
                e.setBuffer(warp,offset: 0,index: 3)
                e.setBytes(&batch,length: 8,index: 4)
            }
            e.dispatchThreads(pair.size,threadsPerThreadgroup: pair.size)
            e.endEncoding()
        }
        cmd.commit()
        cmd.waitUntilCompleted()
        guard cmd.status == .completed else { throw error }
        let pixels = out.contents().assumingMemoryBound(to: SIMD4<Float>.self)
        for c in 0..<3 {
            guard abs(pixels[0][c]-200.0/255) < 0.00001, abs(pixels[1][c]-25.0/255) < 0.00001 else { throw error }
        }
        return pixels[0].x
    }

    // Synchronous on the USB session executor. Includes actual compiled Metal
    // AgX toe, neutral axis, shoulder and opposed mean.
    static func highlightRamp() throws -> [String: Float] {
        let cache = try PipelineCache.shared()
        let pipeline = try cache.pipeline("highlightRamp")
        let count = 8192
        guard let buffer = cache.device.makeBuffer(length: count*16, options: .storageModeShared),
              let cmd = cache.exportQueue.makeCommandBuffer(),
              let encoder = cmd.makeComputeCommandEncoder() else { throw CameraFailure("Cannot run the highlight ramp.") }
        encoder.setComputePipelineState(pipeline)
        encoder.setBuffer(buffer, offset: 0, index: 0)
        encoder.dispatchThreads(MTLSize(width: count, height: 1, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
        encoder.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        guard cmd.status == .completed else { throw CameraFailure("Metal highlight ramp failed.") }
        let output = buffer.contents().assumingMemoryBound(to: SIMD4<Float>.self)
        var maxDelta: Float = 0
        var maxError: Float = 0
        for i in 1..<count {
            let sample = output[i]
            let delta = sample.x - output[i-1].x
            let reference = Float(i)/Float(count-1)
            guard delta > -0.00001, delta < 0.0006, sample.x <= 1,
                  abs(sample.y - sample.z) < 0.00001, abs(sample.w-reference) < 0.00001 else {
                throw CameraFailure("Discontinuous highlight ramp at sample \(i).")
            }
            maxDelta = max(maxDelta, delta)
            maxError = max(maxError, abs(sample.y - sample.z))
        }
        guard output[0].x == 0, output[count-1].x > 0.99998 else { throw CameraFailure("Incorrect ramp endpoints.") }
        return ["maxStep": maxDelta, "maxNeutralError": maxError]
    }
}

// Small, deterministic patches on the serial USB executor. Exercise the
// production texture bindings, both CFA orders, compensated sum and encoders.
extension USBInspection {
    static func neutrality() throws -> [String: Float] {
        var result = [String: Float]()
        for wide in [true,false] {
            let ratios = try autoreleasepool { try highlightPatches(wide: wide) }
            let lens = wide ? "Wide" : "UltraWide"
            result["pro"+lens] = ratios.x
            result["bulb"+lens] = ratios.y
        }
        return result
    }

    private static func highlightPatches(wide: Bool) throws -> SIMD2<Float> {
        let cache = try PipelineCache.shared()
        let device = cache.device
        let error = CameraFailure("Cannot run the Metal highlight patches.")
        // Centers are multiples of the production 15 px sampling stride.
        // Half a patch covers the five-site CFA halo plus ray and neighbor (5+16+1).
        let spacing = 45, h = 8
        let w = spacing*5 + 23
        let region = MTLRegionMake2D(0,0,w,h)
        guard let cmd = cache.exportQueue.makeCommandBuffer() else { throw error }
        func texture(_ format: MTLPixelFormat, height: Int = 8) throws -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format,width: w,height: height,mipmapped: false)
            d.storageMode = .shared
            d.usage = [.shaderRead,.shaderWrite]
            guard let t = device.makeTexture(descriptor: d) else { throw error }
            return t
        }
        func buffer(_ bytes: Int) throws -> MTLBuffer {
            guard let b = device.makeBuffer(length: bytes,options: .storageModeShared) else { throw error }
            return b
        }
        func dispatch(_ name: String, _ textures: [MTLTexture], bind: (MTLComputeCommandEncoder) -> Void) throws {
            let pipeline = try cache.pipeline(name)
            guard let e = cmd.makeComputeCommandEncoder() else { throw error }
            e.setComputePipelineState(pipeline)
            for (i,t) in textures.enumerated() { e.setTexture(t,index: i) }
            bind(e)
            e.dispatchThreads(region.size,threadsPerThreadgroup: MTLSize(width: 8,height: 8,depth: 1))
            e.endEncoding()
        }
        let safe: Float = wide ? 0.78353 : 0.82453
        let clip: Float = wide ? 0.83354 : 0.87716
        let red: UInt32 = wide ? 3 : 0
        let patches: [SIMD3<Float>] = [SIMD3(0.62,clip,0.72), SIMD3(0.36,0.64,safe-0.002),
            SIMD3(safe,0.53,0.35), SIMD3(repeating: clip+0.01), SIMD3(0.34,safe,0.47),
            SIMD3(clip+0.01,clip+0.01,0.52)]
        var words = [UInt16]()
        for y in 0..<h {
            for x in 0..<w {
                let site = ((y%2)*2+x%2) ^ Int(red)
                let code = patches[(x+spacing/2)/spacing][site == 3 ? 2 : min(site,1)]
                words.append(UInt16(((528+code*3567)*4).rounded()))
            }
        }
        let raw = try texture(.r16Uint), pro = try texture(.rgba16Unorm)
        words.withUnsafeBytes { raw.replace(region: region,mipmapLevel: 0,withBytes: $0.baseAddress!,bytesPerRow: w*2) }
        let gains = SIMD4<Float>(2.04,1,1.95,0.25)
        let matrix = simd_float3x3(columns: (SIMD3(1.3,-0.1,0),SIMD3(-0.25,1.15,-0.2),SIMD3(-0.05,-0.05,1.2)))
        let limits = SIMD4<Float>(safe,clip,0.001875,clip)
        var calibration = Calibration(black: SIMD4(repeating: 528),reciprocalRange: SIMD4(repeating: 1.0/3567),
            gains: gains,transform: matrix,geometry: SIMD4(0,0,red,1),limits: limits)
        let samples = try buffer(((w+14)/15)*16)
        let frame = try texture(.r32Float), dark = try texture(.r32Float,height: 48)
        let rgb = try texture(.rgba32Float)
        func prepare(_ input: MTLTexture) throws {
            try dispatch("prepareBayer",[input,frame]) {
                $0.setBytes(&calibration,length: MemoryLayout<Calibration>.stride,index: 0)
            }
        }
        func develop(_ a: MTLTexture,_ b: MTLTexture,_ n: Float) throws {
            var frames = n
            try dispatch("demosaicBayer",[a,b,rgb]) {
                $0.setBytes(&calibration,length: MemoryLayout<Calibration>.stride,index: 0)
                $0.setBytes(&frames,length: 4,index: 1)
            }
        }
        try prepare(raw)
        try develop(frame,frame,0)
        try dispatch("developBayer",[rgb,pro]) { e in
            e.setBytes(&calibration,length: MemoryLayout<Calibration>.stride,index: 0)
            e.setBuffer(samples,offset: 0,index: 1)
        }
        let states = try (0..<4).map { _ in try texture(.r32Float) }
        var bp = LRBulbParams()
        bp.width = UInt32(w)
        bp.height = UInt32(h)
        bp.frameShutterSec = 1
        bp.exposureScale = 1
        bp.sigmaReadLin = 0.00075
        bp.kNegGuard = 6
        var empty = LRSparseDarkEntry()
        let zeros = [Float](repeating: 0,count: w*48)
        zeros.withUnsafeBytes { dark.replace(region: MTLRegionMake2D(0,0,w,48),mipmapLevel: 0,
                                             withBytes: $0.baseAddress!,bytesPerRow: w*4) }
        // Patch four only reaches the safety knee in frame one. Clear it for
        // exposures two and three so dividing by N loses the evidence.
        let dimRaw = try texture(.r16Uint)
        for i in words.indices where abs(i%w-4*spacing) <= spacing/2 { words[i] = 528*4 }
        words.withUnsafeBytes { dimRaw.replace(region: region,mipmapLevel: 0,withBytes: $0.baseAddress!,bytesPerRow: w*2) }
        for i in 0..<3 {
            if i == 1 {
                try prepare(dimRaw)
            }
            bp.frameIndex = UInt32(i)
            try dispatch("longexp_bulb_accumulate_ds",[frame,dark]+states) { e in
                e.setBytes(&empty,length: MemoryLayout<LRSparseDarkEntry>.stride,index: 0)
                e.setBytes(&bp,length: MemoryLayout<LRBulbParams>.stride,index: 1)
            }
        }
        let scene = try buffer(w*h*16), master = try buffer(w*h*8)
        try develop(states[0],states[1],3)
        try dispatch("resolveBayer",[rgb]) { e in
            e.setBuffer(scene,offset: 0,index: 0)
            e.setBytes(&calibration,length: MemoryLayout<Calibration>.stride,index: 1)
        }
        var crop = SIMD4<UInt32>(0,0,UInt32(w),UInt32(w))
        var style = SIMD4<Float>(1,1,0,0)
        try dispatch("long_master",[]) { e in
            e.setBuffer(scene,offset: 0,index: 0)
            e.setBuffer(master,offset: 0,index: 1)
            e.setBytes(&crop,length: 16,index: 2)
            e.setBytes(&style,length: 16,index: 3)
        }
        cmd.commit()
        cmd.waitUntilCompleted()
        guard cmd.status == .completed else { throw error }
        var pixels = [SIMD4<UInt16>](repeating: .zero,count: w*h)
        pixels.withUnsafeMutableBytes { pro.getBytes($0.baseAddress!,bytesPerRow: w*8,from: region,mipmapLevel: 0) }
        func ratio(_ rgb: SIMD4<Float>) throws -> Float {
            let minimum = min(rgb.x,rgb.y,rgb.z)
            let value = max(rgb.x,rgb.y,rgb.z)/max(minimum,1e-4)
            guard minimum > 0.4, value.isFinite, value <= 1.05 else {
                throw CameraFailure("Highlight neutrality failed on \(wide ? "Wide" : "Ultra Wide") RGB \(rgb).")
            }
            return value
        }
        let linear = samples.contents().assumingMemoryBound(to: SIMD4<Float>.self)
        let additive = scene.contents().assumingMemoryBound(to: SIMD4<Float>.self)
        let encoded = master.contents().assumingMemoryBound(to: SIMD4<UInt16>.self)
        var peak: Float = 0
        states[3].getBytes(&peak,bytesPerRow: 4,from: MTLRegionMake2D(4*spacing,0,1,1),mipmapLevel: 0)
        guard abs(peak-safe) < 0.0001 else { throw CameraFailure("Transient Bulb highlight was lost.") }
        var worst = SIMD2<Float>(repeating: 1)
        for i in patches.indices {
            let x = i*spacing
            let sample = linear[x/15]
            let multiplier: Float = i == 4 ? 1 : 3
            guard abs(additive[x].y-multiplier*sample.y) < 0.001 else { throw CameraFailure("Incorrect Bulb photon sum.") }
            let light = SIMD3(sample.x,sample.y,sample.z)
            if i == 3 {
                worst.x = try max(worst.x,ratio(sample),ratio(SIMD4<Float>(pixels[x])/65535))
                worst.y = try max(worst.y,ratio(additive[x]),ratio(SIMD4<Float>(encoded[x])/65535))
            } else {
                guard light.max()-light.min() > 0.05,
                      max(pixels[x].x,pixels[x].y,pixels[x].z)-min(pixels[x].x,pixels[x].y,pixels[x].z) > 300 else {
                    throw CameraFailure("Bright sensor color was lost.")
                }
            }
        }
        return worst
    }
}
