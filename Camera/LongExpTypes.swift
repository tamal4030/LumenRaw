import Foundation
import simd

enum LongExpStyle: Int, CaseIterable, Sendable {
    case lightTrails, motionSmooth, lowLightBulb
    var title: String {
        switch self {
        case .lightTrails: "Light Trails"
        case .motionSmooth: "Motion Smooth"
        case .lowLightBulb: "Low-Light Bulb"
        }
    }
}

struct LongSettings: Sendable {
    static let durations = [3,5,9,15,30,60,120,300,600,0]
    static func label(_ seconds: Int) -> String {
        seconds == 0 ? "BULB" : (seconds < 60 ? "\(seconds)s" : "\(seconds/60)m")
    }
    var style = LongExpStyle.lightTrails
    var seconds = 5
    var tripod = false
    var comet = false
    var water = false
    var tukey = false
    var meteors = false
    var calibration = false
    var useDark = false
    var diagnostic = false
    var raw: Bool { style == .lowLightBulb }
    var longRun: Bool { seconds == 0 || seconds >= 60 }
    var hudHz: Double { seconds == 0 || seconds >= 300 ? 5 : (seconds >= 60 ? 10 : 12) }
    var targetFPS: Int {
        if raw { return 1 }
        return longRun || seconds >= 30 ? 15 : 30
    }

    // Incremental allocations only. The live footprint includes the session,
    // preview and driver. Export starts after the blend state has been released.
    var captureBytes: Int {
        let pixels = PixelSize.gate.pixels
        // Two three-frame GPU slots. Short captures borrow the inactive
        // snapshot as queue storage until the video worker has drained.
        let frame = raw ? pixels*6 : pixels*3/2*(6 + (reusesSnapshot ? 0 : 4))
        let states: Int
        switch style {
        case .lightTrails: states = 16+8+16+8
        case .motionSmooth: states = 16+16
        case .lowLightBulb: states = 4+4+4+4 // hi, lo, weights, peak sensor code
        }
        let blend = pixels * (calibration ? 5*4+4 : states+16) // train + hot or state + snapshot
        var registration = 0
        if !raw && !tripod && !calibration {
            for i in 1...5 {
                let div = 1 << i
                registration += (4032/div) * ((3024+div-1)/div) * 2 * 2
            }
        }
        // Reserve the largest RAW bracket plus per-photo DNG inspection.
        let photos = raw ? pixels * (2*bracketLimit + 2) : 0
        return frame + blend + registration + photos + (raw ? 16 : 96)*1024*1024
    }

    // AVFoundation delivers a bracket as a group. Use the open-Bulb
    // cadence for minute-plus stacks so every one-second exposure reaches
    // the developing preview before the next request, even on a tripod.
    var bracketLimit: Int { calibration ? 5 : (longRun ? 1 : min(8,seconds)) }

    func fitsMemory(footprint: UInt64, available: Int) -> Bool {
        let delta = captureBytes
        let limit = Self.peakLimit
        return delta <= limit && available >= delta + 450_000_000 &&
            footprint < UInt64(limit-delta)
    }

    static let peakLimit = 1450*1024*1024
    static let batchSize = 3
    var reusesSnapshot: Bool { !raw && (diagnostic || seconds == 3 || seconds == 5) }

    func excessStops(_ reading: Reading, controls: Controls, lens: RearLens) -> Double {
        let pace = pacing(reading, controls: controls, lens: lens, minimumFPS: 1)
        let metered = reading.seconds * reading.iso * exp2(-reading.offset)
        guard metered.isFinite, metered > 0 else { return 0 }
        return max(0, log2(pace.seconds * pace.iso / metered))
    }

    static func matchesISO(_ measured: Double, target: Double) -> Bool {
        if target == 35 { return (32...40).contains(measured) }
        // EXIF sensitivity is rounded to a nominal one-third stop.
        return target > 0 && abs(log2(measured/target)) <= 1.0/6.0 + 0.01
    }

    func suggestsDark(_ reading: Reading, controls: Controls, elevated: Bool) -> Bool {
        guard raw && (seconds == 0 || seconds >= 15) else { return false }
        let iso = controls.iso ?? reading.iso
        let dark = reading.offset < -1.5 || reading.iso * reading.seconds >= 12
        return dark && (tripod || (elevated && iso >= 800))
    }

    func pacing(_ reading: Reading, controls: Controls, lens: RearLens, minimumFPS: Int,
                thermalLimit: Int = 30) -> LongPace {
        let target = max(min(targetFPS,thermalLimit),minimumFPS)
        // A dark 30 fps preview can run out of shutter and gain before
        // reaching the meter target. Carry that deficit into Auto Bulb.
        // Leave settled AE, manually selected gain and video cadence alone.
        let deficit = raw && controls.iso == nil && reading.seconds >= 0.03 && reading.offset < -0.5
            ? min(-reading.offset,12) : 0
        let metered = reading.iso * reading.seconds * exp2(deficit)
        let iso = metered / LongPace.exposure(target)
        let fps = !raw && style != .lowLightBulb && iso < lens.iso.lowerBound ? 30 : target
        let duration = LongPace.exposure(fps)
        let gain = (controls.iso ?? metered / duration).bounded(lens.iso)
        // Both video styles need the same continuous duty cycle. A shorter
        // shutter at the ISO floor creates gaps even in the averaged image.
        return LongPace(fps: fps, seconds: duration, iso: gain)
    }
}

struct LongPace: Sendable {
    let fps: Int
    let seconds: Double
    let iso: Double
    static func exposure(_ fps: Int) -> Double {
        if fps == 1 { return 1 }
        let guardMS: Double = fps >= 30 ? 0.3 : (fps >= 10 ? 0.4 : (fps >= 5 ? 0.5 : 1))
        return 1 / Double(fps) - guardMS / 1000
    }
}

enum LongMath {
    // Timestamps are sensor times. Callback arrival can be batched.
    static func validBracket(_ times: [Double], expected: Int) -> Bool {
        guard expected > 1, times.count == expected, times.allSatisfy(\.isFinite) else { return false }
        return zip(times,times.dropFirst()).allSatisfy { (0.98...1.5).contains($0.1 - $0.0) }
    }

    static func displayScale(median: Float, frames: Int) -> Float {
        // Limit display exposure only when a single one-second frame
        // is already bright. For steady illumination the multiplier stays
        // constant as the stack grows, including past every checkpoint.
        guard frames > 0, median.isFinite else { return 1 }
        let single = median / Float(frames)
        guard single > 0.06 else { return 1 }
        let excess = single - 0.06
        let headroom: Float = 0.04 / 3
        let scale = (0.06 + headroom * excess / (headroom + excess)) / single
        // A mostly saturated sensor is not a middle-gray reference.
        // Withdraw metering smoothly as the one-frame median approaches
        // physical white. The additive snapshot and dark stacks are unchanged.
        let white = BayerCalibration.smooth(0.25, 0.85, single)
        return white == 1 ? 1 : scale + white * (1 - scale)
    }

    static func homography(_ rotation: simd_quatd, from source: simd_double3x3,
                           to destination: simd_double3x3) -> simd_double3x3 {
        projectRotation(rotation,destination: destination,sourceInverse: source.inverse)
    }

    static func projectRotation(_ rotation: simd_quatd, destination: simd_double3x3,
                                sourceInverse: simd_double3x3) -> simd_double3x3 {
        destination * simd_double3x3(rotation.normalized) * sourceInverse
    }

    static func midRow(ptsHost: Double, offset: Double, exposure: Double, readout: Double,
                       y: Int, height: Int) -> Double {
        ptsHost + offset + 0.5 * exposure + (Double(y) / Double(height) - 0.5) * readout
    }
}

enum LongCodec {
    // The GPU binary search trusts entry zero and all following indices.
    // Validate once before uploading, including files from older installations.
    static func validateDark(_ data: Data) throws {
        let invalid = CameraFailure("Invalid dark master. Recalibrate with the lens covered.")
        let surface = 64*48*4
        guard data.count >= surface+8, data.count <= surface+8*200_001 else { throw invalid }
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            let count = Int(bytes.loadUnaligned(fromByteOffset: surface,as: UInt32.self))
            guard data.count == surface+8*(count+1) else { throw invalid }
            for i in 0..<(64*48) {
                let level = bytes.loadUnaligned(fromByteOffset: i*4,as: Float.self)
                guard level.isFinite, abs(level) <= 1 else { throw invalid }
            }
            var previous = -1
            for i in 0..<count {
                let at = surface+8*(i+1)
                let index = Int(bytes.loadUnaligned(fromByteOffset: at,as: UInt32.self))
                let rate = bytes.loadUnaligned(fromByteOffset: at+4,as: Float.self)
                guard index > previous, index < PixelSize.gate.pixels,
                      rate.isFinite, abs(rate) < 100 else { throw invalid }
                previous = index
            }
        }
    }

    static func header(_ source: LrawCheckpointHeader, crc: UInt32) -> Data {
        var h = source
        h.magicLo = LR_CKPT_MAGIC_LO
        h.magicHi = LR_CKPT_MAGIC_HI
        h.version = 1
        h.payloadCRC32C = crc
        let checksum = withUnsafeBytes(of: h) { LRCRC32C(0, $0.baseAddress!.advanced(by: 16), 112) }
        h.headerCRC32C = checksum
        return withUnsafeBytes(of: h) { Data($0) }
    }

    static func decode(_ bytes: Data) throws -> LrawCheckpointHeader {
        let invalid = CameraFailure("Damaged long exposure checkpoint.")
        guard bytes.count == 128 else { throw invalid }
        let h = bytes.withUnsafeBytes { $0.loadUnaligned(as: LrawCheckpointHeader.self) }
        guard h.version == 1, h.magicLo == LR_CKPT_MAGIC_LO, h.magicHi == LR_CKPT_MAGIC_HI,
              Self.header(h, crc: h.payloadCRC32C) == bytes, h.totalFrames > 0, h.modeID <= 2,
              h.width > 0, h.width <= 4032, h.height > 0, h.height <= 3024,
              h.payloadByteCount == UInt64(h.width) * UInt64(h.height) * 16,
              h.pixelFormat == 0, h.payloadPlanes == 1, h.cfaPattern <= 1,
              h.iso.isFinite, (1...7840).contains(h.iso), h.totalFrames <= UInt64(UInt32.max),
              h.startHostSec.isFinite, h.elapsedSec.isFinite, h.elapsedSec >= 0,
              h.kappaDark.isFinite, h.frameShutterSec.isFinite, h.frameShutterSec > 0,
              h.frameShutterSec <= 1 else { throw invalid }
        return h
    }
}
