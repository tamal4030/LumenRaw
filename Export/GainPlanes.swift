import CoreImage
import Darwin
import Foundation
import ImageIO

/// Skip-last is writable scratch in both Metal masters. It is ignored
/// by CGImage. Only scenes with real headroom allocate the half-size pair.
struct GainPlanes: Sendable {
    static let threshold = 0.15
    let size: PixelSize
    let base: Data
    let alternate: Data

    private static let inverse = (0...65535).map { code -> Float in
        let x = Float(code)/65535
        return x <= 0.04045 ? x/12.92 : pow((x+0.055)/1.055,2.4)
    }

    static func make(_ address: UnsafeRawPointer, rowBytes: Int, size: PixelSize) -> Self? {
        let width = size.width/2, height = size.height/2
        guard width*2 == size.width, height*2 == size.height, rowBytes >= size.width*8 else {
            LogStore.shared.warning("EDR omitted. Invalid half-size geometry or row stride.")
            return nil
        }
        let pixels = address.assumingMemoryBound(to: SIMD4<UInt16>.self)
        let stride = rowBytes/8
        // A gain below 2^0.15 cannot give 0.15 EV of alternate
        // headroom for any base in [0,1]. This tests all display scales.
        let minimum = UInt16(ceil(1+(exp2(threshold)-1)*65534/7))
        var exceedsSDR = false
        search: for y in 0..<size.height {
            for x in 0..<size.width where pixels[y*stride+x].w >= minimum {
                exceedsSDR = true
                break search
            }
        }
        guard exceedsSDR else {
            LogStore.shared.notice("EDR omitted. No pixel reaches \(threshold) EV of gain.")
            return nil
        }
        let bytes = width*height*8
        let reserve = 2*bytes+384*1024*1024
        let footprint = LRProcessFootprint()
        let pressure = CapturePressure.current
        guard os_proc_available_memory() > reserve+450_000_000,
              footprint > 0, footprint < UInt64(LongSettings.peakLimit-reserve),
              pressure == .nominal || pressure == .fair else {
            LogStore.shared.warning("EDR skipped under resource pressure.")
            return nil
        }
        let lut = inverse
        func light(_ p: SIMD4<UInt16>) -> Float {
            let r = lut[Int(p.x)], g = lut[Int(p.y)], b = lut[Int(p.z)]
            return r*0.2289746 + g*0.6917385 + b*0.0792869
        }
        var base = Data(count: bytes), alternate = Data(count: bytes)
        var peak: Float = 0
        base.withUnsafeMutableBytes { (s: UnsafeMutableRawBufferPointer) in
            alternate.withUnsafeMutableBytes { (h: UnsafeMutableRawBufferPointer) in
                let sdr = s.bindMemory(to: SIMD4<Float16>.self)
                let hdr = h.bindMemory(to: SIMD4<Float16>.self)
                for y in 0..<height {
                    for x in 0..<width {
                        let i = 2*(y*stride+x)
                        let a = pixels[i], b = pixels[i+1], c = pixels[i+stride], d = pixels[i+stride+1]
                        let y0 = light(a), y1 = light(b), y2 = light(c), y3 = light(d)
                        let l = (y0+y1+y2+y3)*0.25
                        var alt = l
                        // Average radiance, not log gain. Protect a mixed
                        // block whenever a contributing sample is a shadow.
                        if min(a.w,b.w,c.w,d.w) > 0 {
                            let top = y0*Float(a.w-1)+y1*Float(b.w-1)
                            let bottom = y2*Float(c.w-1)+y3*Float(d.w-1)
                            alt += (top+bottom)*(1.75/65534)
                        }
                        peak = max(peak,alt)
                        let j = y*width+x
                        let u = Float16(l), v = Float16(alt)
                        sdr[j] = SIMD4(u,u,u,1)
                        hdr[j] = SIMD4(v,v,v,1)
                    }
                }
            }
        }
        guard Double(peak) >= exp2(threshold) else {
            LogStore.shared.notice("EDR omitted. Half-size peak \(peak) below \(threshold) EV headroom.")
            return nil
        }
        return GainPlanes(size: PixelSize(width: width,height: height),base: base,alternate: alternate)
    }

    // Let Core Image derive ISO metadata from a real half-size brightness
    // pair. Reuse those properties with the full-size base. No private
    // metadata keys or full-size HDR companion are required.
    func auxiliary(_ context: CIContext, p3: CGColorSpace, linear: CGColorSpace) -> CIImage? {
        func image(_ data: Data) -> CIImage {
            CIImage(bitmapData: data,bytesPerRow: size.width*8,
                    size: CGSize(width: size.width,height: size.height),format: .RGBAh,colorSpace: linear)
        }
        let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        guard let data = try? context.heif10Representation(of: image(base),colorSpace: p3,
                    options: [.hdrImage: image(alternate),quality: 0.95]),
              let ev = HEIFInspector.isoHeadroom(data), ev >= Self.threshold,
              let map = CIImage(data: data,options: [.auxiliaryHDRGainMap: true]),
              map.extent.width == CGFloat(size.width), map.extent.height == CGFloat(size.height) else {
            LogStore.shared.notice("Half-size ISO gain map below threshold or unavailable.")
            return nil
        }
        LogStore.shared.notice("ISO gain map \(size.label) altH=\(ev) EV")
        return map
    }
}
