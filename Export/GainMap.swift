import CoreVideo
import Foundation
import ImageIO

/// Keep the original gain parameters, color space and auxiliary metadata.
/// Copy encoded samples directly so no RGB or transfer conversion touches them.
struct GainMap {
    let type: CFString
    let info: [String: Any]

    static func read(_ source: CGImageSource) -> GainMap? {
        for type in [kCGImageAuxiliaryDataTypeISOGainMap, kCGImageAuxiliaryDataTypeHDRGainMap] {
            if let info = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, type) as? [String: Any] {
                return GainMap(type: type, info: info)
            }
        }
        return nil
    }

    private var layout: [String: Any]? {
        info[kCGImageAuxiliaryDataInfoDataDescription as String] as? [String: Any]
    }

    var size: PixelSize? {
        guard let layout, let w = layout[kCGImagePropertyWidth as String] as? Int,
              let h = layout[kCGImagePropertyHeight as String] as? Int,
              (1...16384).contains(w), (1...16384).contains(h) else { return nil }
        return PixelSize(width: w, height: h)
    }

    var label: String { "\(type) \(size?.label ?? "unknown size")" }

    func cropped(_ crop: Crop, from full: PixelSize, orientation: Int) throws -> GainMap {
        let bad = CameraFailure("Unsupported camera HDR gain map layout.")
        guard var description = layout, let size else { throw bad }
        var result = info
        description[kCGImagePropertyOrientation as String] = orientation
        if crop.size != full {
            guard let bytes = info[kCGImageAuxiliaryDataInfoData as String] as? Data,
                  let stride = description[kCGImagePropertyBytesPerRow as String] as? Int,
                  let pixel = description[kCGImagePropertyPixelFormat as String] as? NSNumber else { throw bad }
            let unit: Int
            switch pixel.uint32Value {
            case kCVPixelFormatType_OneComponent8: unit = 1
            case kCVPixelFormatType_OneComponent16Half: unit = 2
            case kCVPixelFormatType_24RGB, kCVPixelFormatType_24BGR: unit = 3
            case kCVPixelFormatType_32BGRA, kCVPixelFormatType_32RGBA, kCVPixelFormatType_32ARGB,
                 kCVPixelFormatType_OneComponent32Float: unit = 4
            case kCVPixelFormatType_64RGBAHalf: unit = 8
            default: throw bad
            }
            let rect = try crop.projected(from: full, onto: size)
            guard stride >= size.width * unit, bytes.count >= size.width * unit,
                  size.height == 1 || stride <= (bytes.count-size.width*unit)/(size.height-1) else { throw bad }
            let rowBytes = rect.size.width * unit
            var data = Data(count: rowBytes * rect.size.height)
            data.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
                bytes.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                    for row in 0..<rect.size.height {
                        let offset = (rect.y + row) * stride + rect.x * unit
                        dst.baseAddress!.advanced(by: row * rowBytes)
                            .copyMemory(from: src.baseAddress!.advanced(by: offset), byteCount: rowBytes)
                    }
                }
            }
            result[kCGImageAuxiliaryDataInfoData as String] = data
            description[kCGImagePropertyWidth as String] = rect.size.width
            description[kCGImagePropertyHeight as String] = rect.size.height
            description[kCGImagePropertyBytesPerRow as String] = rowBytes
        }
        result[kCGImageAuxiliaryDataInfoDataDescription as String] = description
        return GainMap(type: type, info: result)
    }
}
