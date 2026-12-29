import AVFoundation
import CoreImage
import Darwin
import ImageIO
import Metal
import UniformTypeIdentifiers

protocol PhotoExporting: Sendable {
    func save(_ still: CapturedStill, into album: PhotoAlbum) async throws -> PixelSize
}

actor PhotoExporter: PhotoExporting {
    private var context: CIContext?
    private var developer: RawDeveloper?

    func save(_ still: CapturedStill, into album: PhotoAlbum) async throws -> PixelSize {
        let shot = still.shot
        let start = ContinuousClock.now
        LogStore.shared.notice("Export \(shot.plan.lens.title) \(shot.plan.format.label) \(shot.plan.dimensions.label)")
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
        LogStore.shared.notice("Encoded \(shot.plan.format.label) \(bytes) bytes in \(start.duration(to: .now))")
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
                throw CameraFailure("Cannot convert to \(plan.format.label).")
            }
            bitmap = converted
        }
        guard let writer = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else {
            throw CameraFailure("Could not prepare the \(plan.format.label) encoder.")
        }
        CGImageDestinationAddImage(writer, bitmap, options as CFDictionary)
        guard CGImageDestinationFinalize(writer) else { throw CameraFailure("Image encoding failed. Check available storage.") }
        let malformed = CameraFailure("The encoder did not preserve the requested \(plan.format.label) properties.")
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
}
