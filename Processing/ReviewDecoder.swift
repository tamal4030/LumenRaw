import CoreImage
import Darwin
import Foundation
import ImageIO

struct ReviewImage: Sendable {
    let image: CGImage
    let bins: [UInt32]
    let lens: String
    let format: String
    let resolution: String
    let fileSize: String
    let exposure: String
    let whiteBalance: String
    let ratio: String
    let gps: Bool
}

actor ReviewDecoder {
    /// Decode only the selected original. Count every pixel in the same P3
    /// rendering used by the zoom view, independently of screen scale and pan.
    func load(_ url: URL, cameraReleased: Bool) throws -> ReviewImage {
        guard cameraReleased else { throw CameraFailure("Wait for the camera to close.") }
        try Task.checkCancellation()
        defer { LRReleaseExportMemory() }
        return try autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let tags = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
                  let space = CGColorSpace(name: CGColorSpace.displayP3) else {
                throw CameraFailure("Could not open the original.")
            }
            let w = tags[kCGImagePropertyPixelWidth as String] as? Int ?? 0
            let h = tags[kCGImagePropertyPixelHeight as String] as? Int ?? 0
            guard (1...16384).contains(w), (1...16384).contains(h),
                  w*h <= PixelSize.high.pixels else {
                throw CameraFailure("Insufficient memory for full-resolution review.")
            }
            try WorkBudget.check(PixelSize(width: w,height: h))
            let options: [CIImageOption: Any] = [.applyOrientationProperty: true]
            guard let original = CIImage(contentsOf: url, options: options) else {
                throw CameraFailure("Photos could not decode this original.")
            }
            let context = CIContext(options: [.cacheIntermediates: false])
            defer { context.clearCaches() }
            let size = original.extent.integral
            let width = Int(size.width), height = Int(size.height)
            guard width > 0, width <= 16384, height > 0, height <= 16384,
                  width * height <= PixelSize.high.pixels else { throw CameraFailure("Invalid review size.") }
            try Task.checkCancellation()
            try WorkBudget.check(PixelSize(width: width,height: height))
            let stride = width * 4
            var pixels = Data(count: stride * height)
            var bins = [UInt32](repeating: 0, count: 768)
            try pixels.withUnsafeMutableBytes { bytes in
                guard let address = bytes.baseAddress else { throw CameraFailure("Review allocation failed.") }
                context.render(original, toBitmap: address, rowBytes: stride, bounds: size, format: .RGBA8, colorSpace: space)
                let rgb = address.assumingMemoryBound(to: UInt8.self)
                for y in 0..<height {
                    if y.isMultiple(of: 256) { try Task.checkCancellation() }
                    for x in 0..<width {
                        let offset = y * stride + x * 4
                        bins[Int(rgb[offset])] += 1
                        bins[256 + Int(rgb[offset + 1])] += 1
                        bins[512 + Int(rgb[offset + 2])] += 1
                    }
                }
            }
            guard let provider = CGDataProvider(data: pixels as CFData),
                  let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                      bytesPerRow: stride, space: space,
                                      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                      provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else {
                throw CameraFailure("Cannot display the original.")
            }
            let tiff = tags[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
            let exif = tags[kCGImagePropertyExifDictionary as String] as? [String: Any]
            let description = tiff?[kCGImagePropertyTIFFImageDescription as String] as? String
            let fields = description?.components(separatedBy: " | ") ?? []
            let known = fields.count == 4 && fields.first == "LumenRaw"
            let lens = (exif?[kCGImagePropertyExifLensModel as String] as? String) ?? "—"
            let iso = (exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.stringValue ?? "—"
            let seconds = (exif?[kCGImagePropertyExifExposureTime as String] as? NSNumber)?.doubleValue
            let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            let name = url.pathExtension.uppercased()
            let kind = OutputKind(rawValue: name)?.label ?? name
            return ReviewImage(image: image, bins: bins, lens: known ? fields[1] : lens,
                               format: kind, resolution: "\(w) × \(h)",
                               fileSize: ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file),
                               exposure: "ISO \(iso)  ·  \(seconds.map { $0 > 1 ? String(format: "%.2fs",$0) : Controls.duration($0) } ?? "—")",
                               whiteBalance: known ? fields[3] : "—", ratio: known ? fields[2] : "—",
                               gps: tags[kCGImagePropertyGPSDictionary as String] != nil)
        }
    }
}
