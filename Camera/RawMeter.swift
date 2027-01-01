import AVFoundation
import ImageIO

/// A still-output meter. The camera's video data is already white balanced.
/// Retain just a byte per 8x8 cell, counters and the measured exposure.
struct RawMeter: Sendable {
    var mask = [UInt8](repeating: 0,count: 504*378)
    var bins = [UInt32](repeating: 0,count: 1024)
    var wave = [UInt32](repeating: 0,count: 128*64)
    let seconds: Double
    let iso: Double
    private(set) var correction = 0.0
    private(set) var clipped = false

    init(_ still: CapturedStill, rotation: UInt32) throws {
        guard let b = still.photo.pixelBuffer, let data = still.photo.fileDataRepresentation(),
              let exif = still.photo.metadata[kCGImagePropertyExifDictionary as String] as? [String:Any],
              let time = (exif[kCGImagePropertyExifExposureTime as String] as? NSNumber)?.doubleValue,
              let gain = (exif[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.doubleValue,
              time > 0, gain > 0, CVPixelBufferGetPlaneCount(b) <= 1,
              CVPixelBufferLockBaseAddress(b,.readOnly) == kCVReturnSuccess else {
            throw CameraFailure("No RAW meter reading.")
        }
        defer { CVPixelBufferUnlockBaseAddress(b,.readOnly) }
        iso = gain
        seconds = time
        let one = CVPixelBufferGetPlaneCount(b) == 1
        let base = one ? CVPixelBufferGetBaseAddressOfPlane(b,0) : CVPixelBufferGetBaseAddress(b)
        let pitch = one ? CVPixelBufferGetBytesPerRowOfPlane(b,0) : CVPixelBufferGetBytesPerRow(b)
        let size = PixelSize(width: one ? CVPixelBufferGetWidthOfPlane(b,0) : CVPixelBufferGetWidth(b),
                             height: one ? CVPixelBufferGetHeightOfPlane(b,0) : CVPixelBufferGetHeight(b))
        let dng = try NativeDNG(data)
        let lens = still.shot.plan.lens
        guard let base, CVPixelBufferGetPixelFormatType(b) == lens.bayer.rawValue,
              let w = try dng.tag(256).first.flatMap(Int.init(exactly:)),
              let h = try dng.tag(257).first.flatMap(Int.init(exactly:)) else {
            throw CameraFailure("Invalid meter gate.")
        }
        let layout = try SensorLayout(buffer: size,bytesPerRow: pitch,image: PixelSize(width: w,height: h),
                                      area: dng.tag(50829))
        let profile = try BayerCalibration(dng: dng,bayer: lens.bayer,kelvin: still.shot.reading.kelvin,layout: layout)
        let ptr = base.assumingMemoryBound(to: UInt16.self).advanced(by: layout.offset)
        let samples = SensorSamples(words: ptr,width: 4032,height: 3024,stride: layout.stride)
        let codes = try dng.referenceCodes(layout: layout,samples: samples)
        let scale = try samples.scale(reference: codes,bits: profile.bits,white: profile.white,bayer: lens.bayer).factor
        let crop = still.shot.plan.ratio.crop(.gate)
        var levels = [Int](repeating: 0,count: 4096)
        var count = 0
        let red = profile.redSite
        for y in 0..<378 {
            for x in 0..<504 {
                let px = 8*x+4, py = 8*y+4
                let origin = py*layout.stride+px
                func value(_ i: Int) -> Float {
                    profile.normalized(ptr[origin+(i>>1)*layout.stride+(i&1)],site: i,scale: scale)
                }
                let g1 = value(red^1), g2 = value(red^2)
                let r = value(red), g = (g1+g2)*0.5, blue = value(red^3)
                let peak = max(r,g1,g2,blue)
                mask[y*504+x] = peak >= profile.clip ? 2 : (peak >= profile.safeClip ? 1 : 0)
                let u = Float(px-crop.x)/Float(crop.size.width)
                let v = Float(py-crop.y)/Float(crop.size.height)
                guard u >= 0, v >= 0, u < 1, v < 1 else { continue }
                let horizontal = rotation == 1 ? 1-v : (rotation == 2 ? 1-u : (rotation == 3 ? v : u))
                let col = min(127,Int(horizontal*128))
                let rgb = SIMD3(r,g,blue)
                for c in 0..<3 {
                    let bin = min(255,max(0,Int(rgb[c]*255/profile.clip)))
                    bins[c*256+bin] += 1
                    wave[(63-bin/4)*128+col] += 1
                }
                levels[min(4095,max(0,Int(peak*4095)))] += 1
                count += 1
            }
        }
        var tail = 0
        let index = levels.indices.reversed().first { tail += levels[$0]; return tail > count/1000 } ?? 0
        let measured = Double(index+1)/4096
        clipped = measured >= Double(profile.clip)
        correction = clipped ? -1 : (log2(Double(profile.clip)/measured)-0.25).bounded(-3...3)
    }
}

extension CameraEngine {
    func measureRAW(_ plan: CapturePlan, controls: Controls, rotation: UInt32) async throws -> RawMeter {
        guard CapturePressure.current.rawValue < CapturePressure.serious.rawValue else {
            throw CameraFailure("RAW metering paused under pressure.")
        }
        var meter = plan
        meter.high = false
        meter.format = .raw
        let still = try await take(meter,controls: controls,orientation: 1,location: nil,silentMeter: true)
        return try autoreleasepool { try RawMeter(still,rotation: rotation) }
    }
}
