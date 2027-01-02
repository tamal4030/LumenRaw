import AVFoundation
import CoreGraphics
import Metal
import simd

func inspect(_ buffer: CVPixelBuffer, dng: NativeDNG, shot: Shot, raw: MTLTexture?) throws -> Calibration {
    let size = PixelSize.gate
    let log = LogStore.shared
    let planes = CVPixelBufferGetPlaneCount(buffer)
    let single = planes == 1
    let bufferSize = PixelSize(width: single ? CVPixelBufferGetWidthOfPlane(buffer, 0) : CVPixelBufferGetWidth(buffer),
                               height: single ? CVPixelBufferGetHeightOfPlane(buffer, 0) : CVPixelBufferGetHeight(buffer))
    let rowBytes = single ? CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) : CVPixelBufferGetBytesPerRow(buffer)
    let code = CVPixelBufferGetPixelFormatType(buffer)
    func describe(_ key: Int) -> String {
        (try? dng.tag(key).description) ?? "unreadable"
    }
    log.notice("RAW buffer=\(bufferSize.label) bytesPerRow=\(rowBytes) planes=\(planes) FourCC=\(FourCC(code).fourCC) " +
        "DNG=\(describe(256))×\(describe(257)) ActiveArea=\(describe(50829)) CFAPattern=\(describe(33422)) " +
        ((try? dng.storageLayout()) ?? "storage unreadable"))
    guard let bayer = Bayer(rawValue: code), bayer == shot.plan.lens.bayer, planes <= 1 else {
        throw CameraFailure("Unexpected RAW FourCC or plane count.")
    }
    guard let width = try dng.tag(256).first.flatMap(Int.init(exactly:)),
          let height = try dng.tag(257).first.flatMap(Int.init(exactly:)) else {
        throw CameraFailure("Missing DNG sensor dimensions.")
    }
    let layout = try SensorLayout(buffer: bufferSize, bytesPerRow: rowBytes,
                                  image: PixelSize(width: width, height: height), area: dng.tag(50829))
    let profile = try BayerCalibration(dng: dng, bayer: bayer, kelvin: shot.reading.kelvin, layout: layout)
    log.notice("DNG \(profile.metadata) gateOrigin=\(layout.origin.x),\(layout.origin.y) phase=\(layout.phase)")
    guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
        throw CameraFailure("Could not lock the RAW pixel buffer.")
    }
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    let address = single ? CVPixelBufferGetBaseAddressOfPlane(buffer, 0) : CVPixelBufferGetBaseAddress(buffer)
    guard let base = address else { throw CameraFailure("Missing RAW pixels.") }
    let storage = UnsafeRawPointer(base).assumingMemoryBound(to: UInt16.self)
    let words = storage.advanced(by: layout.offset)
    let samples = SensorSamples(words: words, width: size.width, height: size.height, stride: layout.stride)
    log.notice("RAW UInt16 min/median/max=\(samples.minimum)/\(samples.median)/\(samples.maximum) " +
               "mask=\(String(samples.usedBits, radix: 16))")
    let reference = (try? dng.referenceCodes(layout: layout, samples: samples)) ?? []
    let x = layout.dngGate.x + samples.prefixX, y = layout.dngGate.y + samples.prefixY
    log.notice("RAW activeDNG=\(x),\(y) sameOrigin=\(layout.sameOrigin) buffer=\(samples.prefix) DNG=\(reference)")
    let scale = try samples.scale(reference: reference, bits: profile.bits, white: profile.white, bayer: bayer)
    let black = profile.black.max()
    let safe = samples.fractionAbove(black + profile.safeClip*(profile.white-black),scale: scale.factor)
    let clipped = samples.fractionAbove(black + profile.clip*(profile.white-black),scale: scale.factor)
    log.notice("RAW active site fractions at safety knee=\(safe) physical clip=\(clipped)")
    log.notice("RAW scale=\(scale.factor) from \(scale.source) clip=\(profile.clip) " +
               "look=\(raw == nil ? "native" : shot.plan.look.rawValue)")
    let crop = shot.plan.ratio.crop(size)
    if let raw {
        raw.replace(region: MTLRegionMake2D(0, 0, size.width, size.height), mipmapLevel: 0,
                    withBytes: words, bytesPerRow: rowBytes)
    } else {
        // Native DNG bypasses rendering. Report a 2x2 CFA-cell estimate
        // without allocating any full-size Metal intermediates.
        var values: [SIMD4<Float>] = []
        for y in stride(from: crop.y, to: crop.y + crop.size.height - 1, by: 32) {
            for x in stride(from: crop.x, to: crop.x + crop.size.width - 1, by: 32) {
                let index = y * (rowBytes / 2) + x
                func site(_ i: Int) -> Float {
                    let word = words[index + (i >> 1) * (rowBytes / 2) + (i & 1)]
                    return profile.normalized(UInt16(littleEndian: word), site: i, scale: scale.factor)
                }
                let red = profile.redSite
                let rgb = SIMD3(site(red), (site(red ^ 1) + site(red ^ 2)) * 0.5, site(red ^ 3))
                let linear = profile.transform * (rgb * profile.gains)
                values.append(SIMD4(linear, 1))
            }
        }
        log.notice("DNG cell estimate linear P3 min/median/max \(try SensorSamples.linearStats(values))")
    }
    return profile.constants(crop: crop, scale: scale.factor, look: shot.plan.look, iso: shot.reading.iso)
}

struct RawDeveloper {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let color: MTLComputePipelineState

    init(_ device: MTLDevice) throws {
        let cache = try PipelineCache.shared()
        self.device = device
        self.queue = cache.exportQueue
        color = try cache.pipeline("developBayer")
    }

    static func logNative(_ buffer: CVPixelBuffer, dng: NativeDNG, shot: Shot) {
        do { _ = try inspect(buffer, dng: dng, shot: shot, raw: nil) }
        catch { LogStore.shared.warning("DNG inspection skipped | \(error.localizedDescription)") }
    }

    func develop(_ still: CapturedStill, report: (LinearP3Stats, GainPlanes?) -> Void) throws -> CGImage {
        try autoreleasepool { try render(still, report: report) }
    }

    private func render(_ still: CapturedStill, report: (LinearP3Stats, GainPlanes?) -> Void) throws -> CGImage {
        let size = PixelSize.gate
        let crop = still.shot.plan.ratio.crop(size)
        func texture(_ format: MTLPixelFormat, _ dimensions: PixelSize) throws -> MTLTexture {
            guard max(dimensions.width, dimensions.height) <= 16384 else { throw CameraFailure("Texture too large.") }
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: dimensions.width,
                                                               height: dimensions.height, mipmapped: false)
            desc.storageMode = format == .r16Uint ? .shared : .private
            desc.usage = format == .r16Uint ? .shaderRead : [.shaderRead, .shaderWrite]
            guard let result = device.makeTexture(descriptor: desc) else { throw CameraFailure("RAW allocation failed.") }
            return result
        }
        // Include the uncompressed signed mosaic and camera RGB, output
        // master, DNG inspection and driver headroom in this pass budget.
        let reserve = size.pixels*22 + crop.size.pixels*8 + 128*1024*1024
        guard LRProcessFootprint() < UInt64(LongSettings.peakLimit-reserve) else {
            throw CameraFailure("Free memory before developing RAW.")
        }
        let raw = try texture(.r16Uint, size)
        var constants = try autoreleasepool {
            guard let buffer = still.photo.pixelBuffer, let bytes = still.photo.fileDataRepresentation() else {
                throw CameraFailure("No DNG calibration.")
            }
            return try inspect(buffer, dng: NativeDNG(bytes), shot: still.shot, raw: raw)
        }
        // Only the 12 MP Wide still path opts in. Bulb shares inspect()
        // and the demosaic kernel, but retains its own variance calibration.
        if still.shot.plan.lens == .wide, constants.geometry.z == 3 {
            let match = BayerCalibration.stillMatch(iso: still.shot.reading.iso,crossover: constants.optics.noise.z)
            constants.optics.noise.w = max(constants.optics.noise.w,match)
        }
        // Share one aligned 16-bit master between Metal and Core Graphics.
        // A texture readback plus Data/CFData bridging used to leave multiple
        // full 93 MiB allocations live through the encoder.
        let alignment = max(1,device.minimumLinearTextureAlignment(for: .rgba16Unorm))
        let rowBytes = (crop.size.width*8+alignment-1)/alignment*alignment
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Unorm,
            width: crop.size.width,height: crop.size.height,mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .shaderWrite
        guard let pixels = device.makeBuffer(length: rowBytes*crop.size.height,options: .storageModeShared),
              let result = pixels.makeTexture(descriptor: descriptor,offset: 0,bytesPerRow: rowBytes) else {
            throw CameraFailure("Cannot allocate the 16-bit Display P3 master.")
        }
        let count = ((crop.size.width + 14) / 15) * ((crop.size.height + 14) / 15)
        guard let samples = device.makeBuffer(length: count * MemoryLayout<SIMD4<Float>>.stride,
                                              options: .storageModeShared) else {
            throw CameraFailure("Cannot allocate linear RGB samples.")
        }
        guard let command = queue.makeCommandBuffer() else { throw CameraFailure("Metal is busy.") }
        let cache = try PipelineCache.shared()
        let mosaic = try texture(.r32Float,size)
        let camera = try texture(.rgba32Float,size)
        for name in ["prepareBayer","demosaicBayer"] {
            let pipeline = try cache.pipeline(name)
            guard let pass = command.makeComputeCommandEncoder() else { throw CameraFailure("Cannot prepare RAW.") }
            pass.setComputePipelineState(pipeline)
            let planes = name == "prepareBayer" ? [raw,mosaic] : [mosaic,mosaic,camera]
            for (index,plane) in planes.enumerated() { pass.setTexture(plane,index: index) }
            if name == "demosaicBayer" {
                let plan = still.shot.plan
                var demosaic = constants.forDemosaic(wideStill: plan.lens == .wide && !plan.high)
                pass.setBytes(&demosaic,length: MemoryLayout<Calibration>.stride,index: 0)
                var frames: Float = 0
                pass.setBytes(&frames,length: 4,index: 1)
            } else {
                pass.setBytes(&constants,length: MemoryLayout<Calibration>.stride,index: 0)
            }
            pass.dispatchThreads(MTLSize(width: size.width,height: size.height,depth: 1),
                                 threadsPerThreadgroup: MTLSize(width: 16,height: 16,depth: 1))
            pass.endEncoding()
        }
        guard let encoder = command.makeComputeCommandEncoder() else { throw CameraFailure("Metal encoder unavailable.") }
        encoder.setComputePipelineState(color)
        encoder.setTexture(camera, index: 0)
        encoder.setTexture(result, index: 1)
        encoder.setBuffer(samples, offset: 0, index: 1)
        encoder.setBytes(&constants, length: MemoryLayout<Calibration>.stride, index: 0)
        encoder.dispatchThreads(MTLSize(width: result.width, height: result.height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        encoder.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed, let space = CGColorSpace(name: CGColorSpace.displayP3) else {
            throw CameraFailure(command.error?.localizedDescription ?? "Metal RAW rendering failed.")
        }
        let first = samples.contents().assumingMemoryBound(to: SIMD4<Float>.self)
        let stats = try LinearP3Stats(Array(UnsafeBufferPointer(start: first, count: count)))
        let gain = still.shot.plan.edr ? GainPlanes.make(pixels.contents(),rowBytes: rowBytes,size: crop.size) : nil
        report(stats,gain)
        LogStore.shared.notice("Metal linear P3 before shoulder n=\(count) min/median/max \(stats)")
        // Preserve the encoded 16-bit master. The first
        // sensor row is the top CGImage row. EXIF supplies camera orientation.
        let owner = Unmanaged.passRetained(pixels as AnyObject)
        guard let provider = CGDataProvider(dataInfo: owner.toOpaque(),data: pixels.contents(),size: pixels.length,
            releaseData: { info,_,_ in
                if let info { Unmanaged<AnyObject>.fromOpaque(info).release() }
            }) else {
            owner.release()
            throw CameraFailure("Cannot provide the Display P3 pixels.")
        }
        let alpha = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
        guard let image = CGImage(width: result.width, height: result.height, bitsPerComponent: 16,
                                  bitsPerPixel: 64, bytesPerRow: rowBytes, space: space,
                                  bitmapInfo: [.byteOrder16Little, alpha], provider: provider, decode: nil,
                                  shouldInterpolate: false, intent: .defaultIntent) else {
            throw CameraFailure("Cannot create the 16-bit Display P3 master.")
        }
        return image
    }
}
