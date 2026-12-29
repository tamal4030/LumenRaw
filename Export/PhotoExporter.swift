import AVFoundation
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

    func replacementMetadata(for photo: AVCapturePhoto) -> [String: Any]? {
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
    private var context: CIContext?
    private var developer: RawDeveloper?

    func save(_ still: CapturedStill, into album: PhotoAlbum) async throws -> PixelSize {
        let shot = still.shot
        let start = ContinuousClock.now
        LogStore.shared.notice("Export \(shot.plan.lens.title) \(shot.plan.formatLabel) \(shot.plan.dimensions.label)")
        let name = "LumenRaw-\(UUID().uuidString).\(shot.plan.format.rawValue.lowercased())"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        defer { try? FileManager.default.removeItem(at: url) }
        let delivered = try autoreleasepool { () throws -> PixelSize in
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
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        LogStore.shared.notice("Encoded \(shot.plan.formatLabel) \(bytes) bytes in \(start.duration(to: .now))")
        try await album.importFile(url, shot: shot)
        LogStore.shared.notice("Photo saved in \(start.duration(to: .now))")
        return delivered
    }

    private func render(_ still: CapturedStill, to url: URL) throws -> PixelSize {
        let shot = still.shot
        let plan = shot.plan
        let delivered: PixelSize
        let crop: Crop
        guard let device = MTLCreateSystemDefaultDevice(), let space = CGColorSpace(name: CGColorSpace.displayP3) else {
            throw CameraFailure("Display P3 unavailable.")
        }
        if context == nil {
            // For already-encoded P3 masters this is a depth conversion only.
            context = CIContext(mtlDevice: device, options: [.cacheIntermediates: false,
                .workingColorSpace: space, .workingFormat: CIFormat.RGBAh])
        }
        guard let context else { throw CameraFailure("Rendering unavailable.") }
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
            if developer == nil { developer = try RawDeveloper(device) }
            guard let developer else { throw CameraFailure("RAW developer unavailable.") }
            master = try developer.develop(still)
        }
        let type: UTType
        let format: CIFormat
        var options: [String: Any] = [
            kCGImagePropertyOrientation as String: shot.orientation,
            kCGImageDestinationLossyCompressionQuality as String: 1.0
        ]
        var tiff = (still.photo.metadata[kCGImagePropertyTIFFDictionary as String] as? [String: Any]) ?? [:]
        tiff[kCGImagePropertyTIFFImageDescription as String] = shot.description.replacingOccurrences(of: "×", with: "x")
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
        var exif = (still.photo.metadata[kCGImagePropertyExifDictionary as String] as? [String: Any]) ?? [:]
        exif[kCGImagePropertyExifPixelXDimension as String] = crop.size.width
        exif[kCGImagePropertyExifPixelYDimension as String] = crop.size.height
        exif[kCGImagePropertyExifColorSpace as String] = 65535
        options[kCGImagePropertyExifDictionary as String] = exif
        options[kCGImagePropertyGPSDictionary as String] = shot.location?.gps
        let bitmap: CGImage
        if !plan.high && plan.format == .tiff {
            bitmap = master
        } else {
            let image = CIImage(cgImage: master)
            guard let converted = context.createCGImage(image, from: image.extent, format: format, colorSpace: space) else {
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
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              info[kCGImagePropertyPixelWidth as String] as? Int == crop.size.width,
              info[kCGImagePropertyPixelHeight as String] as? Int == crop.size.height else { throw malformed }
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
