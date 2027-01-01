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

    // Native camera maps can raise the entire black floor. Work in the
    // existing single-channel ISO code domain. Never change the SDR base.
    // The 2x2 minimum protects mixed blocks and leaves margin for HEVC.
    func protected(_ image: CGImage, unity: Double) throws -> GainMap {
        let bad = CameraFailure("Unsupported ISP gain encoding.")
        let key = kCGImageAuxiliaryDataInfoData as String
        guard let size, image.width == size.width*2, image.height == size.height*2,
              let layout, let step = layout[kCGImagePropertyBytesPerRow as String] as? Int,
              let pixel = layout[kCGImagePropertyPixelFormat as String] as? NSNumber,
              var data = info[key] as? Data, let space = CGColorSpace(name: CGColorSpace.displayP3),
              (0...1).contains(unity) else { throw bad }
        let half = pixel.uint32Value == kCVPixelFormatType_OneComponent16Half
        guard half || pixel.uint32Value == kCVPixelFormatType_OneComponent8,
              step >= size.width*(half ? 2 : 1), step <= data.count/size.height,
              let strip = CGContext(data: nil,width: image.width,height: 16,bitsPerComponent: 8,
                  bytesPerRow: image.width*4,space: space,
                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let pixels = strip.data?.assumingMemoryBound(to: UInt8.self) else { throw bad }
        let white = Float(unity)
        try data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            for y in stride(from: 0,to: image.height,by: 16) {
                let h = min(16,image.height-y)
                guard let part = image.cropping(to: CGRect(x: 0,y: y,width: image.width,height: h)) else { throw bad }
                strip.draw(part,in: CGRect(x: 0,y: 16-h,width: image.width,height: h))
                func luma(_ i: Int) -> Int {
                    (77*Int(pixels[i])+150*Int(pixels[i+1])+29*Int(pixels[i+2])) >> 8
                }
                for row in 0..<(h/2) {
                    for x in 0..<size.width {
                        let i = 8*(row*image.width+x), j = i+image.width*4
                        let floorY = min(luma(i),luma(i+4),luma(j),luma(j+4))
                        if floorY >= 195 { continue }
                        let t = Float(max(0,floorY-145))/50
                        let weight = t*t*(3-2*t)
                        let k = (y/2+row)*step+x*(half ? 2 : 1)
                        let value = half ? Float(bytes.loadUnaligned(fromByteOffset: k,as: Float16.self)) : Float(bytes[k])/255
                        guard value.isFinite else { throw bad }
                        if value <= white { continue }
                        let code = white+(value-white)*weight
                        if half { bytes.storeBytes(of: Float16(code),toByteOffset: k,as: Float16.self) }
                        else { bytes[k] = UInt8(clamping: Int(code*255)) }
                    }
                }
            }
        }
        var guarded = info
        guarded[key] = data
        return GainMap(type: type,info: guarded)
    }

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
