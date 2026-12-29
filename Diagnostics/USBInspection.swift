import AVFoundation
import ImageIO
import Metal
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
    let whitePixels: Int
    let whiteFraction: Double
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
                kCGImageSourceShouldCacheImmediately: true
            ]
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let tags = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
                  let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
                  max(thumb.width, thumb.height) <= 1600, let space = CGColorSpace(name: CGColorSpace.displayP3),
                  let bitmap = CGContext(data: nil, width: thumb.width, height: thumb.height, bitsPerComponent: 8,
                      bytesPerRow: thumb.width * 4, space: space,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
                  let pixels = bitmap.data?.assumingMemoryBound(to: UInt8.self) else { throw error }
            let folder = url.deletingLastPathComponent()
            let name = url.deletingPathExtension().lastPathComponent
            let preview = folder.appending(path: "preview_\(name).jpg")
            guard let writer = CGImageDestinationCreateWithURL(preview as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
                throw error
            }
            CGImageDestinationAddImage(writer, thumb, [kCGImageDestinationLossyCompressionQuality: 0.86] as CFDictionary)
            guard CGImageDestinationFinalize(writer) else { throw error }
            bitmap.draw(thumb, in: CGRect(x: 0, y: 0, width: thumb.width, height: thumb.height))
            let n = thumb.width * thumb.height
            var bins = [Int](repeating: 0, count: 768)
            var white = 0
            for i in 0..<n {
                let offset = i * 4
                let r = Int(pixels[offset]), g = Int(pixels[offset+1]), b = Int(pixels[offset+2])
                bins[r] += 1
                bins[256+g] += 1
                bins[512+b] += 1
                if min(r,g,b) >= 254 { white += 1 }
            }
            let exif = tags[kCGImagePropertyExifDictionary as String] as? [String: Any]
            let metrics = USBImageMetrics(file: url.lastPathComponent,
                width: tags[kCGImagePropertyPixelWidth as String] as? Int ?? 0,
                height: tags[kCGImagePropertyPixelHeight as String] as? Int ?? 0,
                depth: tags[kCGImagePropertyDepth as String] as? Int ?? 0,
                iso: (exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.doubleValue,
                exposureSeconds: (exif?[kCGImagePropertyExifExposureTime as String] as? NSNumber)?.doubleValue,
                orientation: tags[kCGImagePropertyOrientation as String] as? Int,
                previewWidth: thumb.width, previewHeight: thumb.height,
                rgbHistogram: (0..<3).map { Array(bins[($0*256)..<(($0+1)*256)]) },
                clippedChannels: [bins[255], bins[511], bins[767]], whitePixels: white,
                whiteFraction: Double(white) / Double(n), linearP3: stats)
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
        let state = try cache.pipeline("longexp_motion_smooth_step")
        let failure = CameraFailure("Motion Smooth linear blend check failed.")
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float,
            width: 1, height: 1, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = [.shaderRead, .shaderWrite]
        guard let queue = cache.device.makeCommandQueue(), let cmd = queue.makeCommandBuffer(),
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
        var reserved = LRP2State()
        for i in 0...1 {
            guard let input = cache.device.makeTexture(descriptor: descriptor) else { throw failure }
            var rgb = SIMD4<Float>(repeating: i == 0 ? 0.1 : 0.9)
            rgb.w = 1
            input.replace(region: region, mipmapLevel: 0, withBytes: &rgb, bytesPerRow: 16)
            params.frameIndex = UInt32(i)
            guard let encoder = cmd.makeComputeCommandEncoder() else { throw failure }
            encoder.setComputePipelineState(state)
            encoder.setTexture(input, index: 0)
            encoder.setTexture(mean, index: 1)
            encoder.setTexture(variance, index: 2)
            encoder.setBytes(&reserved, length: MemoryLayout<LRP2State>.stride, index: 0)
            encoder.setBytes(&params, length: MemoryLayout<LRMotionSmoothParams>.stride, index: 1)
            encoder.dispatchThreads(one, threadsPerThreadgroup: one)
            encoder.endEncoding()
        }
        cmd.commit()
        cmd.waitUntilCompleted()
        guard cmd.status == .completed else { throw failure }
        var result = SIMD4<Float>.zero
        mean.getBytes(&result, bytesPerRow: 16, from: region, mipmapLevel: 0)
        guard result.w == 2, (0..<3).allSatisfy({ abs(result[$0] - 0.5) < 0.00001 }) else { throw failure }
        return result.x
    }

    // Synchronous on the USB session executor. Includes actual compiled Metal
    // recovery and shoulder code, including transitions between both knees.
    static func highlightRamp() throws -> [String: Float] {
        let cache = try PipelineCache.shared()
        let pipeline = try cache.pipeline("highlightRamp")
        let count = 4096
        guard let buffer = cache.device.makeBuffer(length: count*16, options: .storageModeShared),
              let queue = cache.device.makeCommandQueue(), let cmd = queue.makeCommandBuffer(),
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
            let flatPeak = (0.70 + Float(i)*0.00005)*2.28
            guard delta > 0, delta < 0.00005, sample.x < 1,
                  abs(sample.y - sample.z) < 0.00001, sample.w <= flatPeak + 0.00001 else {
                throw CameraFailure("Discontinuous highlight ramp at sample \(i).")
            }
            maxDelta = max(maxDelta, delta)
            maxError = max(maxError, abs(sample.y - sample.z))
        }
        return ["maxStep": maxDelta, "maxLuminanceError": maxError]
    }
}
