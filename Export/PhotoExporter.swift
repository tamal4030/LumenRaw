import AVFoundation
import CoreGraphics
import CoreImage
import Darwin
import ImageIO
import Metal
import UniformTypeIdentifiers

/// Change only the shot tags when AVFoundation packages the camera HEIC.
/// Keep the camera's maker notes (including Apple HDR headroom) and attachments.
private final class CameraTags: NSObject, AVCapturePhotoFileDataRepresentationCustomizer {
    let shot: Shot
    init(_ shot: Shot) { self.shot = shot }

    nonisolated func replacementMetadata(for photo: AVCapturePhoto) -> [String: Any]? {
        var tags = photo.metadata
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
                guard still.photo.isRawPhoto, let buffer = still.photo.pixelBuffer,
                      let bytes = still.photo.fileDataRepresentation() else {
                    throw CameraFailure("Native Bayer DNG unavailable.")
                }
                var native = try NativeDNG(bytes)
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

    private func render(_ still: CapturedStill, to url: URL) throws -> PixelSize {
        let shot = still.shot
        let plan = shot.plan
        let delivered: PixelSize
        let crop: Crop
        guard let device = MTLCreateSystemDefaultDevice(), let space = CGColorSpace(name: CGColorSpace.displayP3) else {
            throw CameraFailure("Display P3 unavailable.")
        }
        var gainMap: GainMap?
        var makerNotes: Any?
        let master: CGImage
        if plan.high {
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
            if delivered.pixels >= plan.dimensions.pixels { try WorkBudget.check(delivered) }
            if plan.usesISPGainMap {
                let data = still.photo.fileDataRepresentation(with: CameraTags(shot)) ?? still.photo.fileDataRepresentation()
                let source = data.flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }
                let captured = source.flatMap(GainMap.read)
                LogStore.shared.notice("ISP HDR captured=\(captured?.label ?? (source == nil ? "unreadable" : "none"))")
                if let captured, let source, let data {
                    guard let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
                          info[kCGImagePropertyPixelWidth as String] as? Int == delivered.width,
                          info[kCGImagePropertyPixelHeight as String] as? Int == delivered.height else {
                        throw CameraFailure("HDR source dimensions differ from the camera image.")
                    }
                    if plan.format == .heic, crop.size == delivered,
                       CGImageSourceGetType(source) as String? == UTType.heic.identifier,
                       (info[kCGImagePropertyOrientation as String] as? Int ?? 1) == shot.orientation,
                       (info[kCGImagePropertyGPSDictionary as String] != nil) == (shot.location != nil) {
                        try data.write(to: url)
                        try verifyHDR(url, expected: captured)
                        LogStore.shared.notice("ISP native HEIC depth=\(info[kCGImagePropertyDepth as String] as? Int ?? 0)")
                        return delivered
                    }
                    let maker = kCGImagePropertyMakerAppleDictionary as String
                    makerNotes = info[maker] ?? still.photo.metadata[maker]
                    gainMap = try captured.cropped(crop, from: delivered, orientation: shot.orientation)
                }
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
                try RawDeveloper(device).develop(still) { linearP3 = $0 }
            }
        }
        // The Bayer TIFF master goes directly to ImageIO. Other formats
        // only need Core Image after the developer's scratch pool drains.
        let context: CIContext? = !plan.high && plan.format == .tiff ? nil :
            CIContext(mtlDevice: device, options: [.cacheIntermediates: false,
                .workingColorSpace: space, .workingFormat: CIFormat.RGBAh])
        defer { context?.clearCaches() }
        return try encode(shot,master: master,delivered: delivered,crop: crop,context: context,
                          metadata: still.photo.metadata,gainMap: gainMap,makerNotes: makerNotes,to: url)
    }

    private func encode(_ shot: Shot, master: CGImage, delivered: PixelSize, crop: Crop, context: CIContext?,
                        metadata: [String:Any], gainMap: GainMap? = nil, makerNotes: Any? = nil,
                        long: LongImage? = nil, displayScale: Float = 1, to url: URL) throws -> PixelSize {
        let plan = shot.plan
        guard let space = CGColorSpace(name: CGColorSpace.displayP3) else { throw CameraFailure("No P3 space.") }
        let type: UTType
        let format: CIFormat
        var options: [String: Any] = [
            kCGImagePropertyOrientation as String: shot.orientation,
            kCGImageDestinationLossyCompressionQuality as String: 1.0
        ]
        var tiff = (metadata[kCGImagePropertyTIFFDictionary as String] as? [String: Any]) ?? [:]
        tiff[kCGImagePropertyTIFFImageDescription as String] = (long?.description ?? shot.description).replacingOccurrences(of: "×", with: "x")
        tiff[kCGImagePropertyTIFFOrientation as String] = shot.orientation
        tiff[kCGImagePropertyTIFFCompression as String] = nil
        switch plan.format {
        case .tiff:
            type = .tiff
            format = .RGBA16
            tiff[kCGImagePropertyTIFFCompression as String] = 5 // LZW
            options.removeValue(forKey: kCGImageDestinationLossyCompressionQuality as String)
        case .heic:
            type = .heic
            format = .RGB10
            options[kCGImageDestinationLossyCompressionQuality as String] = 0.95
        case .jpeg:
            type = .jpeg
            format = .RGBA8
        case .raw: throw CameraFailure("DNG requires a native Bayer capture.")
        }
        options[kCGImagePropertyTIFFDictionary as String] = tiff
        var exif = (metadata[kCGImagePropertyExifDictionary as String] as? [String: Any]) ?? [:]
        exif[kCGImagePropertyExifPixelXDimension as String] = crop.size.width
        exif[kCGImagePropertyExifPixelYDimension as String] = crop.size.height
        exif[kCGImagePropertyExifColorSpace as String] = 65535
        if let long {
            exif[kCGImagePropertyExifExposureTime as String] = long.effective
            exif[kCGImagePropertyExifISOSpeedRatings as String] = [Int(shot.reading.iso.rounded())]
            exif[kCGImagePropertyExifUserComment as String] = long.description
            exif[kCGImagePropertyExifExposureMode as String] = 1
        }
        options[kCGImagePropertyExifDictionary as String] = exif
        options[kCGImagePropertyGPSDictionary as String] = shot.location?.gps
        if let long, plan.format == .heic, long.style != .motionSmooth {
            let encoded = try autoreleasepool {
                try hdrHEIC(long,master: master,tags: options,crop: crop,displayScale: displayScale,url: url)
            }
            if encoded { return delivered }
        }
        // Encode the 16-bit P3 master directly. Avoid materializing an
        // intermediate RGB10 CGImage and a second ImageIO conversion pool.
        if !plan.high && plan.format == .heic, let context {
            let accepted = autoreleasepool {
                let image = CIImage(cgImage: master).settingProperties(options)
                do {
                    try context.writeHEIF10Representation(of: image,to: url,colorSpace: space,
                        options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.95])
                    let uncached = [kCGImageSourceShouldCache: false] as CFDictionary
                    guard let source = CGImageSourceCreateWithURL(url as CFURL,uncached),
                          let info = CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [String:Any],
                          info[kCGImagePropertyPixelWidth as String] as? Int == crop.size.width,
                          info[kCGImagePropertyPixelHeight as String] as? Int == crop.size.height,
                          info[kCGImagePropertyDepth as String] as? Int == 10,
                          (info[kCGImagePropertyOrientation as String] as? Int ?? 1) == shot.orientation,
                          shot.location == nil || info[kCGImagePropertyGPSDictionary as String] != nil,
                          let tags = info[kCGImagePropertyExifDictionary as String] as? [String:Any],
                          let seconds = tags[kCGImagePropertyExifExposureTime as String] as? Double,
                          tags[kCGImagePropertyExifISOSpeedRatings as String] != nil else { return false }
                    if let long {
                        return long.validExposure(seconds) &&
                            tags[kCGImagePropertyExifUserComment as String] as? String == long.description
                    }
                    return seconds > 0
                } catch { return false }
            }
            if accepted { return delivered }
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            context.clearCaches()
            LogStore.shared.notice("Main10 metadata requires ImageIO fallback.")
        }
        let bitmap: CGImage
        if !plan.high && plan.format == .tiff {
            bitmap = master
        } else {
            let image = CIImage(cgImage: master)
            guard let converted = context?.createCGImage(image, from: image.extent, format: format, colorSpace: space) else {
                throw CameraFailure("Cannot convert to \(plan.formatLabel).")
            }
            bitmap = converted
        }
        guard let writer = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else {
            throw CameraFailure("Could not prepare the \(plan.formatLabel) encoder.")
        }
        if let makerNotes { options[kCGImagePropertyMakerAppleDictionary as String] = makerNotes }
        CGImageDestinationAddImage(writer, bitmap, options as CFDictionary)
        if let gainMap {
            CGImageDestinationAddAuxiliaryDataInfo(writer, gainMap.type, gainMap.info as CFDictionary)
        }
        guard CGImageDestinationFinalize(writer) else { throw CameraFailure("Image encoding failed. Check available storage.") }
        if plan.usesISPGainMap { try verifyHDR(url, expected: gainMap) }
        let malformed = CameraFailure("The encoder did not preserve the requested \(plan.formatLabel) properties.")
        let uncached = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, uncached),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              info[kCGImagePropertyPixelWidth as String] as? Int == crop.size.width,
              info[kCGImagePropertyPixelHeight as String] as? Int == crop.size.height else { throw malformed }
        if let long {
            guard let exif = info[kCGImagePropertyExifDictionary as String] as? [String:Any],
                  let seconds = exif[kCGImagePropertyExifExposureTime as String] as? Double,
                  long.validExposure(seconds) else {
                throw CameraFailure("The encoder did not preserve the integrated exposure time.")
            }
        }
        let depth = info[kCGImagePropertyDepth as String] as? Int
        if plan.format == .heic && depth != 10 { throw malformed }
        if plan.format == .tiff {
            let tags = info[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
            let compression = tags?[kCGImagePropertyTIFFCompression as String] as? Int ?? 0
            guard depth == 16, [5, 8, 32946].contains(compression) else { throw malformed }
        }
        if shot.location != nil && info[kCGImagePropertyGPSDictionary as String] == nil { throw malformed }
        return delivered
    }

    private func verifyHDR(_ url: URL, expected: GainMap?) throws {
        let source = CGImageSourceCreateWithURL(url as CFURL, nil)
        let actual = source.flatMap(GainMap.read)
        let preserved = expected != nil && actual != nil && expected?.size == actual?.size
        LogStore.shared.notice("ISP HDR exported=\(actual?.label ?? "none") preserved=\(preserved)")
        if expected != nil && !preserved {
            throw CameraFailure("The encoder did not retain the camera HDR gain map.")
        }
    }
}

extension PhotoExporter {
    /// Let Core Image encode the P3 pair as a Main10 base plus an ISO gain map.
    /// Some devices drop EXIF or switch bit depth. Validate before accepting.
    private func hdrHEIC(_ image: LongImage, master: CGImage, tags: [String:Any], crop: Crop,
                         displayScale: Float, url: URL) throws -> Bool {
        guard let linear = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3),
              let p3 = CGColorSpace(name: CGColorSpace.displayP3),
              let device = MTLCreateSystemDefaultDevice(), os_proc_available_memory() > 1_200_000_000,
              LRProcessFootprint() < 650_000_000, CapturePressure.current == .nominal else { return false }
        // A compressed SDR-only scene has no gain map to encode. Check
        // the actual scaled crop before allocating a second encoder.
        if displayScale < 1 {
            let data = image.buffer.contents().assumingMemoryBound(to: SIMD4<Float>.self)
            var extended = false
            outer: for y in crop.y..<(crop.y+crop.size.height) {
                for x in crop.x..<(crop.x+crop.size.width) {
                    let p = data[4032*y+x]
                    if max(p.x,p.y,p.z)*displayScale > 1 {
                        extended = true
                        break outer
                    }
                }
            }
            if !extended {
                LogStore.shared.notice("Scaled exposure fits SDR. Encoding Main10 directly.")
                return false
            }
        }
        let ctx = CIContext(mtlDevice: device,options: [.workingColorSpace: linear,.cacheIntermediates: false])
        defer { ctx.clearCaches() }
        let pixels = Data(bytesNoCopy: image.buffer.contents(),count: image.buffer.length,deallocator: .none)
        let scene = CIImage(bitmapData: pixels,bytesPerRow: 4032*16,size: CGSize(width: 4032,height: 3024),
                            format: .RGBAf,colorSpace: linear)
        let rect = CGRect(x: crop.x,y: 3024-crop.y-crop.size.height,width: crop.size.width,height: crop.size.height)
        let cropped = scene.cropped(to: rect).transformed(by: CGAffineTransform(translationX: -rect.minX,y: -rect.minY))
        let hdr = displayScale == 1 ? cropped : cropped.applyingFilter("CIExposureAdjust",
            parameters: [kCIInputEVKey: log2(displayScale)])
        let base = CIImage(cgImage: master).settingProperties(tags)
        do {
            try ctx.writeHEIF10Representation(of: base,to: url,colorSpace: p3,options: [.hdrImage: hdr])
            if let src = CGImageSourceCreateWithURL(url as CFURL,nil),
               let info = CGImageSourceCopyPropertiesAtIndex(src,0,nil) as? [String:Any],
               let exif = info[kCGImagePropertyExifDictionary as String] as? [String:Any],
               exif[kCGImagePropertyExifUserComment as String] as? String == image.description,
               let seconds = exif[kCGImagePropertyExifExposureTime as String] as? Double,
               image.validExposure(seconds),
               info[kCGImagePropertyPixelWidth as String] as? Int == crop.size.width,
               info[kCGImagePropertyPixelHeight as String] as? Int == crop.size.height,
               info[kCGImagePropertyDepth as String] as? Int == 10,
               (info[kCGImagePropertyOrientation as String] as? Int ?? 1) == image.shot.orientation,
               image.shot.location == nil || info[kCGImagePropertyGPSDictionary as String] != nil,
               GainMap.read(src) != nil { return true }
        } catch { LogStore.shared.warning("Long HEIC HDR | \(error.localizedDescription)") }
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        LogStore.shared.warning("Using verified SDR Main10 output because HDR metadata did not round-trip.")
        return false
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
        var displayScale = image.displayScale(crop)
        LogStore.shared.notice("LONG EXP display scale=\(displayScale) frames=\(image.frames)")
        let device = image.buffer.device
        let pipeline = try PipelineCache.shared().pipeline("long_master")
        guard let queue = device.makeCommandQueue(), let cmd = queue.makeCommandBuffer(),
              let out = device.makeBuffer(length: crop.size.pixels*8,options: .storageModeShared),
              let e = cmd.makeComputeCommandEncoder() else { throw failure }
        e.setComputePipelineState(pipeline)
        e.setBuffer(image.buffer,offset: 0,index: 0)
        e.setBuffer(out,offset: 0,index: 1)
        var region = SIMD4(UInt32(crop.x),UInt32(crop.y),UInt32(crop.size.width),UInt32(4032))
        e.setBytes(&region,length: 16,index: 2)
        e.setBytes(&displayScale,length: 4,index: 3)
        e.dispatchThreads(MTLSize(width: crop.size.width,height: crop.size.height,depth: 1),
                          threadsPerThreadgroup: MTLSize(width: 16,height: 16,depth: 1))
        e.endEncoding()
        let complete: Bool = await withCheckedContinuation { result in
            cmd.addCompletedHandler { @Sendable completed in result.resume(returning: completed.status == .completed) }
            cmd.commit()
        }
        guard complete else { throw failure }
        try autoreleasepool {
            let data = Data(bytesNoCopy: out.contents(),count: out.length,deallocator: .none)
            let alpha = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
            guard let provider = CGDataProvider(data: data as CFData),
                  let master = CGImage(width: crop.size.width,height: crop.size.height,bitsPerComponent: 16,
                                       bitsPerPixel: 64,bytesPerRow: crop.size.width*8,space: space,
                                       bitmapInfo: [.byteOrder16Little,alpha],provider: provider,decode: nil,
                                       shouldInterpolate: false,intent: .defaultIntent) else { throw failure }
            let ctx = CIContext(mtlDevice: device,options: [.workingColorSpace: space,.cacheIntermediates: false])
            defer { ctx.clearCaches() }
            _ = try withExtendedLifetime(out) {
                try encode(shot,master: master,delivered: .gate,crop: crop,context: ctx,metadata: [:],long: image,
                           displayScale: displayScale,to: url)
            }
        }
    }
}
