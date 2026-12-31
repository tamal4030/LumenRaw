import AVFoundation
import CoreGraphics
import CoreImage
import Darwin
import ImageIO
import Metal
import UniformTypeIdentifiers

private func shotEXIF(_ tags: [String:Any], _ date: Date) -> [String:Any] {
    var exif = tags[kCGImagePropertyExifDictionary as String] as? [String:Any] ?? [:]
    let original = kCGImagePropertyExifSubsecTimeOriginal as String
    let digitized = kCGImagePropertyExifSubsecTimeDigitized as String
    let fraction = exif[original] ?? exif[digitized] ??
        String(format: "%03d",Calendar.current.component(.nanosecond,from: date)/1_000_000)
    exif[kCGImagePropertyExifSubsecTime as String] = fraction
    exif[original] = fraction
    exif[digitized] = exif[digitized] ?? fraction
    return exif
}

/// Change only the shot tags when AVFoundation packages the camera HEIC.
/// Keep the camera's maker notes (including Apple HDR headroom) and attachments.
private final class CameraTags: NSObject, AVCapturePhotoFileDataRepresentationCustomizer {
    let shot: Shot
    init(_ shot: Shot) { self.shot = shot }

    nonisolated func replacementMetadata(for photo: AVCapturePhoto) -> [String: Any]? {
        var tags = photo.metadata
        tags[kCGImagePropertyExifDictionary as String] = shotEXIF(tags,shot.date)
        tags[kCGImagePropertyOrientation as String] = shot.orientation
        tags[kCGImagePropertyGPSDictionary as String] = shot.location?.gps
        var tiff = tags[kCGImagePropertyTIFFDictionary as String] as? [String: Any] ?? [:]
        tiff[kCGImagePropertyTIFFOrientation as String] = shot.orientation
        tiff[kCGImagePropertyTIFFImageDescription as String] = shot.description.replacingOccurrences(of: "×", with: "x")
        tags[kCGImagePropertyTIFFDictionary as String] = tiff
        return tags
    }
}

protocol PhotoExporting: Sendable {
    func save(_ still: CapturedStill, into album: PhotoAlbum) async throws -> PixelSize
}

actor PhotoExporter: PhotoExporting {
    // ImageIO and the single-frame RAW renderer do synchronous work.
    private let executor = DispatchSerialQueue(label: "com.lumenraw.export", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }
    private(set) var linearP3: LinearP3Stats?

    func save(_ still: CapturedStill, into album: PhotoAlbum) async throws -> PixelSize {
        let shot = still.shot
        let start = ContinuousClock.now
        LogStore.shared.notice("Export \(shot.plan.lens.title) \(shot.plan.formatLabel) \(shot.plan.dimensions.label)")
        let name = "LumenRaw-\(UUID().uuidString).\(shot.plan.format.rawValue.lowercased())"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        defer { try? FileManager.default.removeItem(at: url) }
        let delivered = try writeStill(still, to: url)
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        LogStore.shared.notice("Encoded \(shot.plan.formatLabel) \(bytes) bytes in \(start.duration(to: .now))")
        try await album.importFile(url, shot: shot)
        LogStore.shared.notice("Photo saved in \(start.duration(to: .now))")
        return delivered
    }

    func writeStill(_ still: CapturedStill, to url: URL) throws -> PixelSize {
        let shot = still.shot
        defer { LRReleaseExportMemory() }
        linearP3 = nil
        return try autoreleasepool { () throws -> PixelSize in
            if shot.plan.format == .raw {
                guard still.photo.isRawPhoto, let buffer = still.photo.pixelBuffer else {
                    throw CameraFailure("Native Bayer DNG unavailable.")
                }
                var native = try Self.nativeDNG(still.photo)
                RawDeveloper.logNative(buffer, dng: native, shot: shot)
                guard CVPixelBufferGetPixelFormatType(buffer) == shot.plan.lens.bayer.rawValue else {
                    throw CameraFailure("Native Bayer FourCC differs from the requested lens.")
                }
                try native.annotate(shot)
                try native.data.write(to: url)
                return .gate
            } else {
                return try render(still, to: url)
            }
        }
    }

    private static func nativeDNG(_ photo: AVCapturePhoto) throws -> NativeDNG {
        guard let bytes = photo.fileDataRepresentation() else { throw CameraFailure("Native DNG unavailable.") }
        return try NativeDNG(bytes)
    }

    private func render(_ still: CapturedStill, to url: URL) throws -> PixelSize {
        let shot = still.shot
        let plan = shot.plan
        let delivered: PixelSize
        let crop: Crop
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw CameraFailure("Display P3 unavailable.")
        }
        var planes: GainPlanes?
        var gainMap: GainMap?
        var makerNotes: Any?
        let master: CGImage
        if plan.high {
            try WorkBudget.check(.high)
            guard let native = still.photo.cgImageRepresentation() else {
                throw CameraFailure("The camera returned no processed image.")
            }
            delivered = PixelSize(width: native.width, height: native.height)
            crop = plan.ratio.crop(delivered)
            let reason = plan.deliveryNotice(delivered) == nil ? "full resolution" :
                "ISP returned fewer pixels than requested (cause unavailable)"
            LogStore.shared.notice("Processed requested=\(plan.dimensions.label) delivered=\(delivered.label) " +
                                   "crop=\(crop.size.label) \(reason)")
            // Keep the processed route even for 12 MP. Admission for the larger
            // request has already succeeded before capture.
            if plan.usesISPGainMap {
                // Try the customized and untouched containers independently.
                // Do not require an 8-bit camera base to already be Main10 when
                // transplanting a validated auxiliary onto our encoded base.
                for original in [false,true] {
                    let data = original ? still.photo.fileDataRepresentation() :
                        still.photo.fileDataRepresentation(with: CameraTags(shot))
                    guard let data, let source = CGImageSourceCreateWithData(data as CFData,nil),
                          let info = CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [String:Any] else {
                        LogStore.shared.warning("ISP HDR original=\(original) unreadable source")
                        continue
                    }
                    guard info[kCGImagePropertyPixelWidth as String] as? Int == delivered.width,
                          info[kCGImagePropertyPixelHeight as String] as? Int == delivered.height else {
                        LogStore.shared.warning("ISP HDR original=\(original) source differs from \(delivered.label)")
                        continue
                    }
                    guard let captured = GainMap.read(source) else {
                        LogStore.shared.warning("ISP HDR original=\(original) no auxiliary")
                        continue
                    }
                    let expected = Self.half(delivered)
                    LogStore.shared.notice("ISP HDR original=\(original) captured=\(captured.label) expected=\(expected.label)")
                    guard captured.size == expected else {
                        LogStore.shared.warning("ISP HDR rejected auxiliary size")
                        continue
                    }
                    guard let headroom = HEIFInspector.isoHeadroom(data) else {
                        LogStore.shared.warning("ISP HDR missing/unsupported ISO item associations, color or headroom")
                        continue
                    }
                    guard headroom >= GainPlanes.threshold else {
                        LogStore.shared.warning("ISP HDR altH=\(headroom) EV below \(GainPlanes.threshold) EV")
                        continue
                    }
                    if !original, crop.size == delivered,
                       info[kCGImagePropertyDepth as String] as? Int == 10,
                       (info[kCGImagePropertyProfileName as String] as? String)?.contains("P3") == true,
                       let exif = info[kCGImagePropertyExifDictionary as String] as? [String:Any],
                       exif[kCGImagePropertyExifISOSpeedRatings as String] != nil,
                       exif[kCGImagePropertyExifSubsecTime as String] != nil,
                       exif[kCGImagePropertyExifSubsecTimeOriginal as String] != nil,
                       exif[kCGImagePropertyExifSubsecTimeDigitized as String] != nil,
                       CGImageSourceGetType(source) as String? == UTType.heic.identifier,
                       (info[kCGImagePropertyOrientation as String] as? Int ?? 1) == shot.orientation,
                       (info[kCGImagePropertyGPSDictionary as String] != nil) == (shot.location != nil) {
                        try data.write(to: url)
                        LogStore.shared.notice("ISP native Main10 altH=\(headroom) EV")
                        return delivered
                    }
                    do {
                        let map = try captured.cropped(crop,from: delivered,orientation: shot.orientation)
                        guard map.size == Self.half(crop.size) else {
                            LogStore.shared.warning("ISP HDR crop not half resolution")
                            continue
                        }
                        gainMap = map
                        let maker = kCGImagePropertyMakerAppleDictionary as String
                        makerNotes = info[maker] ?? still.photo.metadata[maker]
                        LogStore.shared.notice("ISP HDR attachment altH=\(headroom) EV")
                        break
                    } catch { LogStore.shared.warning("ISP HDR crop | \(error.localizedDescription)") }
                }
                if gainMap == nil { LogStore.shared.warning("ISP HDR omitted after source checks. Encoding SDR Main10.") }
            }
            guard let cropped = native.cropping(to: CGRect(x: crop.x, y: crop.y,
                                                           width: crop.size.width, height: crop.size.height)) else {
                throw CameraFailure("Could not crop the processed photo.")
            }
            master = cropped
        } else {
            delivered = .gate
            crop = plan.ratio.crop(delivered)
            try WorkBudget.check(delivered)
            master = try autoreleasepool {
                try RawDeveloper(device).develop(still) { stats, gain in
                    linearP3 = stats
                    planes = gain
                }
            }
        }
        try Self.encode(shot,master: master,crop: crop,metadata: still.photo.metadata,planes: planes,
                        cameraGain: gainMap,makerNotes: makerNotes,to: url)
        return delivered
    }

    private static func half(_ size: PixelSize) -> PixelSize {
        PixelSize(width: size.width/2,height: size.height/2)
    }

    // Fixed focal length specifications measured in the iPhone15,5 capture
    // metadata. The physical aperture is sampled at exposure lock.
    private static func longMetadata(_ image: LongImage) -> [String:Any] {
        let shot = image.shot
        let wide = shot.plan.lens == .wide
        let focal = wide ? 5.96 : 1.54
        let aperture = shot.reading.aperture ?? (wide ? 1.6 : 2.4)
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.timeZone = .current
        clock.dateFormat = "yyyy:MM:dd HH:mm:ss"
        let date = clock.string(from: shot.date)
        clock.dateFormat = "SSS"
        let fraction = clock.string(from: shot.date)
        clock.dateFormat = "xxx"
        let zone = clock.string(from: shot.date)
        let model = "iPhone 15 Plus"
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        let tiff: [String:Any] = [
            kCGImagePropertyTIFFMake as String: "Apple",
            kCGImagePropertyTIFFModel as String: model,
            kCGImagePropertyTIFFSoftware as String: "LumenRaw \(version) (\(build))",
            kCGImagePropertyTIFFDateTime as String: date
        ]
        let exif: [String:Any] = [
            kCGImagePropertyExifDateTimeOriginal as String: date,
            kCGImagePropertyExifDateTimeDigitized as String: date,
            kCGImagePropertyExifSubsecTime as String: fraction,
            kCGImagePropertyExifSubsecTimeOriginal as String: fraction,
            kCGImagePropertyExifSubsecTimeDigitized as String: fraction,
            kCGImagePropertyExifOffsetTime as String: zone,
            kCGImagePropertyExifOffsetTimeOriginal as String: zone,
            kCGImagePropertyExifOffsetTimeDigitized as String: zone,
            kCGImagePropertyExifLensMake as String: "Apple",
            kCGImagePropertyExifLensModel as String: String(format: "%@ back camera %.2fmm f/%.1f",model,focal,aperture),
            kCGImagePropertyExifLensSpecification as String: [focal,focal,aperture,aperture],
            kCGImagePropertyExifFNumber as String: aperture,
            kCGImagePropertyExifApertureValue as String: 2*log2(aperture),
            kCGImagePropertyExifFocalLength as String: focal,
            kCGImagePropertyExifFocalLenIn35mmFilm as String: wide ? 26 : 13,
            kCGImagePropertyExifExposureTime as String: image.effective,
            kCGImagePropertyExifISOSpeedRatings as String: [Int(shot.reading.iso.rounded())],
            kCGImagePropertyExifExposureBiasValue as String: shot.reading.exposureBias,
            kCGImagePropertyExifWhiteBalance as String: shot.reading.manualWB ? 1 : 0,
            kCGImagePropertyExifExposureMode as String: 1,
            kCGImagePropertyExifUserComment as String: image.description
        ]
        return [kCGImagePropertyTIFFDictionary as String:tiff,kCGImagePropertyExifDictionary as String:exif]
    }

    // One synchronous owner for the CIContext and all non-Sendable ImageIO
    // dictionaries. Neither crosses a continuation or actor boundary.
    private static func encode(_ shot: Shot, master: CGImage, crop: Crop, metadata: [String:Any],
                               planes: GainPlanes?, cameraGain: GainMap? = nil, makerNotes: Any? = nil,
                               long: LongImage? = nil, to url: URL) throws {
        guard let p3 = CGColorSpace(name: CGColorSpace.displayP3),
              let linear = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) else {
            throw CameraFailure("Display P3 unavailable.")
        }
        var tiff = metadata[kCGImagePropertyTIFFDictionary as String] as? [String:Any] ?? [:]
        tiff[kCGImagePropertyTIFFImageDescription as String] = (long?.description ?? shot.description)
            .replacingOccurrences(of: "×",with: "x")
        tiff[kCGImagePropertyTIFFOrientation as String] = shot.orientation
        tiff[kCGImagePropertyTIFFCompression as String] = nil
        tiff[kCGImagePropertyTIFFPhotometricInterpretation as String] = nil
        var exif = shotEXIF(metadata,shot.date)
        exif[kCGImagePropertyExifPixelXDimension as String] = crop.size.width
        exif[kCGImagePropertyExifPixelYDimension as String] = crop.size.height
        exif[kCGImagePropertyExifColorSpace as String] = 65535
        var tags: [String:Any] = [kCGImagePropertyOrientation as String:shot.orientation,
                                 kCGImagePropertyTIFFDictionary as String:tiff,
                                 kCGImagePropertyExifDictionary as String:exif]
        tags[kCGImagePropertyGPSDictionary as String] = shot.location?.gps
        let device = try PipelineCache.shared().device
        let ctx = CIContext(mtlDevice: device,options: [.cacheIntermediates:false,
            .workingColorSpace:linear,.workingFormat:CIFormat.RGBAh])
        defer { ctx.clearCaches() }
        let base = CIImage(cgImage: master).settingProperties(tags)
        let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        let map = planes?.auxiliary(ctx,p3: p3,linear: linear)
        if planes != nil && map == nil { LogStore.shared.warning("EDR omitted. Half-size auxiliary failed validation.") }
        if cameraGain == nil {
            var options: [CIImageRepresentationOption:Any] = [quality:0.95]
            if let map { options[.hdrGainMapImage] = map }
            do {
                try ctx.writeHEIF10Representation(of: base,to: url,colorSpace: p3,options: options)
                if verified(url,shot: shot,size: crop.size,long: long,hdr: map != nil) { return }
            } catch { LogStore.shared.warning("Main10 | \(error.localizedDescription)") }
        }
        // Only a failed write or validation needs a fallback. Never accept
        // an eight-bit base or a malformed map to satisfy an EDR request.
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        ctx.clearCaches()
        guard let bitmap = ctx.createCGImage(base,from: base.extent,format: .RGB10,colorSpace: p3) else {
            throw CameraFailure("Cannot convert to Main10.")
        }
        tags[kCGImageDestinationLossyCompressionQuality as String] = 0.95
        if let makerNotes { tags[kCGImagePropertyMakerAppleDictionary as String] = makerNotes }
        guard let writer = CGImageDestinationCreateWithURL(url as CFURL,UTType.heic.identifier as CFString,1,nil) else {
            throw CameraFailure("HEIC encoder unavailable.")
        }
        CGImageDestinationAddImage(writer,bitmap,tags as CFDictionary)
        if let cameraGain { CGImageDestinationAddAuxiliaryDataInfo(writer,cameraGain.type,cameraGain.info as CFDictionary) }
        if !CGImageDestinationFinalize(writer) ||
            !verified(url,shot: shot,size: crop.size,long: long,hdr: cameraGain != nil) {
            guard cameraGain != nil else {
                throw CameraFailure("The encoder did not preserve the HEIC image or metadata.")
            }
            // An ISP auxiliary may lose its ISO associations on crop.
            // Retain the photograph using the same context and verified SDR base.
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            try ctx.writeHEIF10Representation(of: base,to: url,colorSpace: p3,options: [quality:0.95])
            guard verified(url,shot: shot,size: crop.size,long: long,hdr: false) else {
                throw CameraFailure("The encoder did not preserve the processed HEIC.")
            }
            LogStore.shared.warning("ISP gain map could not be preserved. Saved verified SDR Main10.")
        }
        if map != nil { LogStore.shared.warning("EDR validation failed. Saved verified SDR Main10.") }
    }

    private static func verified(_ url: URL, shot: Shot, size: PixelSize, long: LongImage?, hdr: Bool) -> Bool {
        guard let src = CGImageSourceCreateWithURL(url as CFURL,[kCGImageSourceShouldCache:false] as CFDictionary),
              let info = CGImageSourceCopyPropertiesAtIndex(src,0,nil) as? [String:Any],
              info[kCGImagePropertyPixelWidth as String] as? Int == size.width,
              info[kCGImagePropertyPixelHeight as String] as? Int == size.height,
              info[kCGImagePropertyDepth as String] as? Int == 10,
              (info[kCGImagePropertyOrientation as String] as? Int ?? 1) == shot.orientation,
              shot.location == nil || info[kCGImagePropertyGPSDictionary as String] != nil,
              let exif = info[kCGImagePropertyExifDictionary as String] as? [String:Any],
              let seconds = exif[kCGImagePropertyExifExposureTime as String] as? Double, seconds > 0,
              let iso = (exif[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first,
              iso.doubleValue > 0 else { return false }
        if let long {
            guard long.validExposure(seconds), abs(iso.doubleValue-shot.reading.iso) <= 1,
                  exif[kCGImagePropertyExifUserComment as String] as? String == long.description,
                  let tiff = info[kCGImagePropertyTIFFDictionary as String] as? [String:Any],
                  tiff[kCGImagePropertyTIFFMake as String] != nil,
                  tiff[kCGImagePropertyTIFFModel as String] != nil,
                  exif[kCGImagePropertyExifDateTimeOriginal as String] != nil,
                  exif[kCGImagePropertyExifLensModel as String] != nil else { return false }
        }
        if hdr {
            guard let data = try? Data(contentsOf: url,options: .alwaysMapped),
                  let ev = HEIFInspector.isoHeadroom(data), ev >= GainPlanes.threshold,
                  GainMap.read(src)?.size == half(size) else { return false }
            LogStore.shared.notice("Verified ISO altH=\(ev) EV · \(half(size).label)")
        }
        return true
    }

    func saveLong(_ image: LongImage, into album: PhotoAlbum) async throws {
        let shot = image.shot
        let url = try LongFiles.folder("Exports").appending(path: "\(UUID()).\(shot.plan.format.rawValue.lowercased())")
        defer { try? FileManager.default.removeItem(at: url) }
        try await writeLong(image, to: url)
        try await album.importFile(url,shot: shot)
        LogStore.shared.notice("Saved \(image.description) \(shot.plan.formatLabel)")
    }

    func writeLong(_ image: LongImage, to url: URL) async throws {
        let shot = image.shot
        let crop = shot.plan.ratio.crop(.gate)
        let failure = CameraFailure("Cannot render the long exposure.")
        guard image.buffer.length == PixelSize.gate.pixels * MemoryLayout<SIMD4<Float>>.stride,
              image.effective.isFinite, image.effective > 0, !shot.plan.high, shot.plan.format != .raw,
              let space = CGColorSpace(name: CGColorSpace.displayP3) else { throw failure }
        try WorkBudget.check(.gate)
        defer { LRReleaseExportMemory() }
        let displayScale = image.displayScale(crop)
        LogStore.shared.notice("LONG EXP display scale=\(displayScale) frames=\(image.frames)")
        let device = image.buffer.device
        let pipeline = try PipelineCache.shared().pipeline("long_master")
        let queue = try PipelineCache.shared().exportQueue
        guard let cmd = queue.makeCommandBuffer(),
              let out = device.makeBuffer(length: crop.size.pixels*8,options: .storageModeShared),
              let e = cmd.makeComputeCommandEncoder() else { throw failure }
        e.setComputePipelineState(pipeline)
        e.setBuffer(image.buffer,offset: 0,index: 0)
        e.setBuffer(out,offset: 0,index: 1)
        var region = SIMD4(UInt32(crop.x),UInt32(crop.y),UInt32(crop.size.width),UInt32(4032))
        e.setBytes(&region,length: 16,index: 2)
        var style = SIMD4(displayScale,Float(shot.plan.look.index),image.noise.x*displayScale,
                          image.noise.y*displayScale*displayScale)
        e.setBytes(&style,length: 16,index: 3)
        e.dispatchThreads(MTLSize(width: crop.size.width,height: crop.size.height,depth: 1),
                          threadsPerThreadgroup: MTLSize(width: 16,height: 16,depth: 1))
        e.endEncoding()
        let complete: Bool = await withCheckedContinuation { result in
            cmd.addCompletedHandler { @Sendable completed in result.resume(returning: completed.status == .completed) }
            cmd.commit()
        }
        guard complete else { throw failure }
        // Borrow only after completion. Keep the Metal owner outside
        // the encoding closure and alive until its autorelease pool drains.
        defer { withExtendedLifetime(out) {} }
        let data = Data(bytesNoCopy: out.contents(),count: out.length,deallocator: .none)
        let planes = image.style == .motionSmooth ? nil :
            GainPlanes.make(out.contents(),rowBytes: crop.size.width*8,size: crop.size)
        try autoreleasepool {
            let alpha = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
            guard let provider = CGDataProvider(data: data as CFData),
                  let master = CGImage(width: crop.size.width,height: crop.size.height,bitsPerComponent: 16,
                                       bitsPerPixel: 64,bytesPerRow: crop.size.width*8,space: space,
                                       bitmapInfo: [.byteOrder16Little,alpha],provider: provider,decode: nil,
                                       shouldInterpolate: false,intent: .defaultIntent) else { throw failure }
            try Self.encode(shot,master: master,crop: crop,metadata: Self.longMetadata(image),
                            planes: planes,long: image,to: url)
        }
    }
}
