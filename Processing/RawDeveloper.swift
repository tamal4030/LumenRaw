import AVFoundation
import CoreImage
import Metal
import simd

protocol StillDeveloping {
    func develop(_ still: CapturedStill) throws -> CIImage
}

private struct Calibration {
    var black: SIMD4<Float>
    var gains: SIMD4<Float>
    var transform: simd_float3x3
    var geometry: SIMD4<UInt32>

    init(_ dng: NativeDNG, shot: Shot, bayer: Bayer, crop: Crop) throws {
        let levels = try dng.tag(50714).map { Float($0) }
        let neutral = try dng.tag(50728).map { Float($0) }
        guard let white = try dng.tag(50717).first, white > 0,
              levels.count == 1 || levels.count == 4, levels.allSatisfy({ $0 >= 0 && $0 < Float(white) }),
              neutral.count == 3, neutral.allSatisfy({ $0 > 0 }) else {
            throw CameraFailure("This RAW has no usable black, white or neutral calibration.")
        }
        black = SIMD4(levels[0], levels[1 % levels.count], levels[2 % levels.count], levels[3 % levels.count])
        let n = SIMD3(neutral[0], neutral[1], neutral[2]) / neutral[1]
        gains = SIMD4(1 / n.x, 1, 1 / n.z, Float(white))

        // DNG matrices are row-major XYZ → camera. Interpolate dual illuminants
        // in reciprocal kelvin using the actual CalibrationIlluminant tags.
        func matrix(_ tag: Int) throws -> simd_float3x3? {
            let m = try dng.tag(tag).map { Float($0) }
            guard m.count == 9 else { return nil }
            return simd_float3x3(rows: [SIMD3(m[0], m[1], m[2]), SIMD3(m[3], m[4], m[5]), SIMD3(m[6], m[7], m[8])])
        }
        func kelvin(_ code: Double?) -> Double? {
            switch code {
            case 17: 2856
            case 18: 4874
            case 19: 6774
            case 20: 5503
            case 21: 6504
            case 22: 7504
            case 23: 5003
            default: nil
            }
        }
        let first = try matrix(50721)
        let second = try matrix(50722)
        guard var xyzToCamera = first ?? second else { throw CameraFailure("Missing DNG camera color matrix.") }
        if let a = first, let b = second, let ta = kelvin(try dng.tag(50778).first),
           let tb = kelvin(try dng.tag(50779).first), ta != tb {
            let mix = Float(((1 / shot.reading.kelvin - 1 / ta) / (1 / tb - 1 / ta)).bounded(0...1))
            xyzToCamera = a * (1 - mix) + b * mix
        }
        let bad = CameraFailure("Invalid camera color calibration.")
        guard abs(xyzToCamera.determinant) > 1e-7 else { throw bad }
        let toXYZ = xyzToCamera.inverse * simd_float3x3(diagonal: n)
        let whiteXYZ = toXYZ * SIMD3<Float>(repeating: 1)
        let bradford = simd_float3x3(rows: [
            SIMD3(0.8951, 0.2664, -0.1614), SIMD3(-0.7502, 1.7135, 0.0367), SIMD3(0.0389, -0.0685, 1.0296)
        ])
        let cone = bradford * whiteXYZ
        guard cone.min() > 0 else { throw bad }
        let ratio = (bradford * SIMD3<Float>(0.950456, 1, 1.089058)) / cone
        let adapt = bradford.inverse * simd_float3x3(diagonal: ratio) * bradford
        let p3 = simd_float3x3(rows: [
            SIMD3(2.493497, -0.931384, -0.402711), SIMD3(-0.829489, 1.762664, 0.023625),
            SIMD3(0.035846, -0.076172, 0.956885)
        ])
        let baseline = try dng.tag(50730).first ?? 0
        transform = p3 * adapt * toXYZ * Float(exp2(baseline.bounded(-4...4)))
        geometry = SIMD4(UInt32(crop.x), UInt32(crop.y), UInt32(bayer.redSite), 0)
    }
}

struct RawDeveloper: StillDeveloping {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let green: MTLComputePipelineState
    private let color: MTLComputePipelineState

    init(_ device: MTLDevice) throws {
        guard let queue = device.makeCommandQueue(), let library = device.makeDefaultLibrary(),
              let first = library.makeFunction(name: "directionalGreen"),
              let second = library.makeFunction(name: "developBayer") else {
            throw CameraFailure("RAW development shaders are unavailable.")
        }
        self.device = device
        self.queue = queue
        green = try device.makeComputePipelineState(function: first)
        color = try device.makeComputePipelineState(function: second)
    }

    func develop(_ still: CapturedStill) throws -> CIImage {
        let size = PixelSize.gate
        let crop = still.shot.plan.ratio.crop(size)
        guard let buffer = still.photo.pixelBuffer,
              let bayer = Bayer(rawValue: CVPixelBufferGetPixelFormatType(buffer)),
              bayer == still.shot.plan.lens.bayer,
              CVPixelBufferGetWidth(buffer) == size.width, CVPixelBufferGetHeight(buffer) == size.height,
              CVPixelBufferGetBytesPerRow(buffer) >= size.width * 2 else {
            throw CameraFailure("Unexpected RAW size, stride or Bayer layout.")
        }
        var constants = try autoreleasepool {
            guard let bytes = still.photo.fileDataRepresentation() else { throw CameraFailure("No DNG calibration.") }
            return try Calibration(NativeDNG(bytes), shot: still.shot, bayer: bayer, crop: crop)
        }
        func texture(_ format: MTLPixelFormat, _ dimensions: PixelSize) throws -> MTLTexture {
            guard max(dimensions.width, dimensions.height) <= 16384 else { throw CameraFailure("Texture too large.") }
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: dimensions.width,
                                                               height: dimensions.height, mipmapped: false)
            desc.storageMode = format == .r16Uint ? .shared : .private
            desc.usage = format == .r16Uint ? .shaderRead : [.shaderRead, .shaderWrite]
            guard let result = device.makeTexture(descriptor: desc) else { throw CameraFailure("RAW allocation failed.") }
            return result
        }
        let raw = try texture(.r16Uint, size)
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
            throw CameraFailure("RAW buffer unavailable.")
        }
        do {
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(buffer) else { throw CameraFailure("Missing RAW pixels.") }
            raw.replace(region: MTLRegionMake2D(0, 0, size.width, size.height), mipmapLevel: 0,
                        withBytes: base, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer))
        }

        let greens = try texture(.r32Float, size)
        let result = try texture(.rgba16Float, crop.size)
        guard let command = queue.makeCommandBuffer() else { throw CameraFailure("Metal is busy.") }
        for (pipeline, target) in [(green, greens), (color, result)] {
            guard let encoder = command.makeComputeCommandEncoder() else { throw CameraFailure("Metal encoder unavailable.") }
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(raw, index: 0)
            encoder.setTexture(greens, index: 1)
            if target === result { encoder.setTexture(result, index: 2) }
            encoder.setBytes(&constants, length: MemoryLayout<Calibration>.stride, index: 0)
            encoder.dispatchThreads(MTLSize(width: target.width, height: target.height, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
            encoder.endEncoding()
        }
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed, let space = CGColorSpace(name: CGColorSpace.linearDisplayP3),
              let image = CIImage(mtlTexture: result, options: [.colorSpace: space]) else {
            throw CameraFailure(command.error?.localizedDescription ?? "Metal RAW rendering failed.")
        }
        return image
    }
}
