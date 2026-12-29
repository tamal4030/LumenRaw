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
    var preferRAW = true
    var comet = false
    var water = false
    var tukey = false
    var meteors = false
    var calibration = false
    var useDark = true
    var raw: Bool { style == .lowLightBulb && tripod && preferRAW }
    var longRun: Bool { seconds == 0 || seconds >= 60 }
    var hudHz: Double { seconds == 0 || seconds >= 300 ? 5 : (seconds >= 60 ? 10 : 30) }
    var targetFPS: Int {
        if raw { return 1 }
        if style == .lowLightBulb { return 2 }
        switch seconds {
        case 0, 600: return 2
        case 300: return 5
        case 120: return 10
        case 30, 60: return 15
        default: return 30
        }
    }
    func pacing(_ reading: Reading, controls: Controls, lens: RearLens, minimumFPS: Int,
                thermalLimit: Int = 30) -> LongPace {
        let target = max(min(targetFPS,thermalLimit),minimumFPS)
        let metered = reading.iso * reading.seconds
        let iso = metered / LongPace.exposure(target)
        let fps = !raw && style != .lowLightBulb && iso < lens.iso.lowerBound ? 30 : target
        let duration = LongPace.exposure(fps)
        let gain = (controls.iso ?? metered / duration).bounded(lens.iso)
        // A short daylight shutter is necessary if base ISO still saturates at 30 Hz.
        // Trails retain the long duty cycle. Bulb is deliberately additive.
        let shutter = style == .motionSmooth ? min(duration, max(0.000015, metered/gain)) : duration
        return LongPace(fps: fps, seconds: shutter, iso: gain)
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
              h.pixelFormat == 0, h.payloadPlanes == 1, h.iso.isFinite, h.iso > 0,
              h.elapsedSec.isFinite, h.frameShutterSec.isFinite, h.frameShutterSec > 0 else { throw invalid }
        return h
    }
}
