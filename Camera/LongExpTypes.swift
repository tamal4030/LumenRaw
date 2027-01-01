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
    var physicalND = false
    var water = false
    var tukey = false
    var meteors = false
    var calibration = false
    var useDark = false
    var diagnostic = false
    var usbTrace = false
    var stress30 = false
    var bracketCap: Int?
    var trace: Bool { diagnostic || usbTrace }
    var raw: Bool { style == .lowLightBulb }
    var longRun: Bool { seconds == 0 || seconds >= 60 }
    var hudHz: Double { seconds == 0 || seconds >= 300 ? 5 : (seconds >= 60 ? 10 : 12) }
    var targetFPS: Int {
        if raw { return 1 }
        if stress30 && seconds == 60 { return 30 }
        switch seconds {
        case 1...5: return 30
        case 6...30: return 15
        case 31...60: return 10
        case 61...120: return 5
        default: return 2
        }
    }

    static let ladder = [30,15,10,5,2,1]
    func thermalLimit(elevated: Bool) -> Int {
        elevated ? (Self.ladder.first { $0 < targetFPS } ?? 1) : targetFPS
    }
    var stallTimeout: Double { raw ? max(10,Double(bracketLimit)*1.5+4) : 10 }
    static let batchSize = Int(LR_VIDEO_BATCH_SIZE)
    static let registrationTermsBytes = 128*46*MemoryLayout<Float>.stride
    // Longer runs own a separate snapshot. Trade the second GPU batch for
    // six queued frames plus two async write slots and a dedicated read slot.
    static let backlogFrames = batchSize + 3
    static func batchLimit(_ fps: Int) -> Int {
        // Bound developing-view latency to about one second at night.
        min(batchSize,max(1,fps))
    }
    var reusesSnapshot: Bool { !raw && (diagnostic || seconds == 3 || seconds == 5) }
    var gpuSlots: Int { reusesSnapshot ? 2 : 1 }

    // Incremental allocations only. The live footprint includes the session,
    // preview and driver. Export starts after the blend state has been released.
    var captureBytes: Int {
        let pixels = PixelSize.gate.pixels
        let copies = Self.batchSize*gpuSlots + (reusesSnapshot ? 0 : Self.backlogFrames)
        let frame = raw ? pixels*6 : pixels*3/2*copies
        let states: Int
        switch style {
        case .lightTrails: states = 16+8+16+8
        case .motionSmooth: states = 16+16
        case .lowLightBulb: states = 4+4+4+4 // hi, lo, weights, peak sensor code
        }
        let blend = pixels * (calibration ? 5*4+4 : states+16) // train + hot or state + snapshot
        var registration = 0
        if !raw && !tripod && !calibration {
            // SIMD partials, rolling reference poses and 512 integrated knots.
            registration += gpuSlots*Self.registrationTermsBytes + 3024*MemoryLayout<simd_quatd>.stride + 512*96
            for i in 1...5 {
                let div = 1 << i
                registration += (4032/div) * ((3024+div-1)/div) * 2 * 2
            }
        }
        // Only one request owns RAW buffers. Include one extra transfer surface.
        let retained = bracketLimit
        let photos = raw ? 4224*3024 * (2*retained + 2) : 0
        let optics = raw && !calibration ? pixels*16 : 0
        let burst = !raw && reusesSnapshot ? Self.shortReserve*pixels*3/2 : 0
        return frame + blend + registration + photos + optics + burst + (raw ? 288 : 112)*1024*1024
    }

    static let shortReserve = 3
    var bracketLimit: Int { calibration ? 5 : (seconds == 0 ? 4 : min(4,seconds)) }

    // Avoid a one-photo bracket tail. Keep a three-frame group for
    // odd totals even under reduced pressure when the hardware permits.
    func bracketSize(completed: Int, maximum: Int, elevated: Bool, fairHeadroom: Bool = false) -> Int {
        let left = calibration ? 5-completed : (seconds == 0 ? bracketLimit : seconds-completed)
        var limit = min(maximum,bracketLimit)
        if elevated && !calibration { limit = min(limit,!fairHeadroom && left.isMultiple(of: 2) ? 2 : 3) }
        // A two-frame diagnostic cap must still leave a legal tail.
        if !calibration, let bracketCap, limit >= 3 {
            limit = bracketCap == 2 && left == 3 ? 3 : min(limit,bracketCap)
        }
        let count = min(limit,left)
        return count > 2 && left-count == 1 ? count-1 : max(count,0)
    }

    func fitsMemory(footprint: UInt64, available: Int) -> Bool {
        let delta = captureBytes
        let limit = Self.peakLimit
        return footprint > 0 && delta <= limit && available >= delta + 450_000_000 &&
            footprint < UInt64(limit-delta)
    }

    static let peakLimit = Int(LR_APP_PEAK_RAM_CAP_BYTES)

    static func matchesISO(_ measured: Double, target: Double) -> Bool {
        if target == 35 { return (32...40).contains(measured) }
        // EXIF sensitivity is rounded to a nominal one-third stop.
        return target > 0 && abs(log2(measured/target)) <= 1.0/6.0 + 0.01
    }

    func suggestsDark(_ reading: Reading, controls: Controls, lens: RearLens, elevated: Bool) -> Bool {
        guard raw && (seconds == 0 || seconds >= 15) else { return false }
        let pace = pacing(reading,controls: controls,lens: lens,minimumFPS: 1)
        return pace.metered >= lens.iso.lowerBound && (tripod || (elevated && pace.iso >= 800))
    }

    // Solve in ISO·seconds. In custom exposure the hardware bias is zero,
    // so apply the companion's EV target once. Full AE already includes it.
    func pacing(_ reading: Reading, controls: Controls, lens: RearLens, minimumFPS: Int,
                thermalLimit: Int = 30) -> LongPace {
        let bias = controls.autoExposure ? 0 : controls.ev.bounded(-3...3)
        let metered = reading.iso.bounded(lens.iso) * reading.seconds.bounded(Controls.seconds) *
            exp2(bias - reading.offset.bounded(-12...12))
        let pinned = controls.iso?.bounded(lens.iso)
        let floorISO = pinned ?? lens.iso.lowerBound
        if raw {
            return LongPace(fps: 1,seconds: 1,iso: pinned ?? metered.bounded(lens.iso),metered: metered)
        }
        // Ramp from no protection at EV 10 to -1 EV at EV 2. No bias
        // discontinuity at dusk and no extra attenuation of a manual pair.
        let ev = log2((lens == .wide ? 256.0 : 576.0)/metered)
        let protect = style == .lightTrails && (pinned == nil || controls.shutter == nil)
            ? ((10-ev)/8).bounded(0...1) : 0
        let target = metered * exp2(-protect)
        let manual = controls.shutter?.bounded(Controls.seconds)
        let ceiling = max(min(targetFPS,thermalLimit),minimumFPS)
        // Slow only as far as needed for a pinned shutter or gain ceiling.
        // Never bump a long or thermally throttled run back to 30 fps.
        let required = manual ?? target/(pinned ?? lens.iso.upperBound)
        let fps = Self.ladder.first {
            $0 <= ceiling && $0 >= minimumFPS && LongPace.exposure($0) >= required
        } ?? minimumFPS
        let full = LongPace.exposure(fps)
        let requested = min(manual ?? full,full)
        let duration = (physicalND ? requested : min(requested,target/floorISO)).bounded(Controls.seconds)
        let gain = pinned ?? (target/duration).bounded(lens.iso)
        return LongPace(fps: fps,seconds: duration,iso: gain,metered: metered,
                        protection: protect,fullDutyMeter: target/floorISO)
    }
}

// Compare actual dead time per integrated frame, not just wall time
// per request. Fixed USB A/B passes bypass the adaptive selection.
struct BulbCadence {
    private var baseline: Double?
    private var selected: Int?
    private var trial = false

    var cap: Int? { trial ? 2 : selected }

    mutating func observe(count: Int, boundary: Double) {
        guard boundary.isFinite, boundary >= 0.98, selected == nil else { return }
        let cost = max(0,boundary-1)/Double(count)
        if trial, count == 2, let baseline {
            selected = cost < baseline ? 2 : 3
            trial = false
        } else if count == 3 && boundary > 1.75 {
            baseline = cost
            trial = true
        }
    }
}

struct LongPace: Sendable {
    let fps: Int
    let seconds: Double
    var iso: Double
    var metered = 1.0
    var protection = 0.0
    var fullDutyMeter: Double?
    func ndStops(at fps: Int) -> Double {
        guard let fullDutyMeter else { return excessStops }
        return max(0,log2(Self.exposure(fps)/fullDutyMeter))
    }
    var ndStops: Double { ndStops(at: fps) }
    var duty: Double { seconds*Double(fps) }
    var excessStops: Double { max(0,log2(seconds*iso/metered)) }

    func warning(_ options: LongSettings) -> String? {
        if options.physicalND {
            return excessStops > 1 ? "Physical ND override · Clipping likely" : "Physical ND override on"
        }
        if options.raw && excessStops > 1 {
            return "Bulb too bright · Fit \(Int(ceil(excessStops))) stops of ND or use Smooth"
        }
        if !options.raw && duty < 0.5 {
            let percent = String(format: duty < 0.001 ? "%.3f%% duty" : "%.1f%% duty",duty*100)
            if excessStops > 0.1 { return percent + " · Lower ISO or fit ND" }
            if ndStops > 0 { return percent + String(format: " · Full duty needs %.1f stops ND",ndStops) }
            return percent + " · Extend shutter for full duty"
        }
        if !options.raw && log2(metered/(iso*seconds))-protection > 1 { return "Low light · Try Bulb" }
        return nil
    }

    // Keep sub-millisecond daylight requests distinguishable.
    static func tolerance(_ t: Double) -> Double { min(0.0005,max(0.000015,t*0.05)) }

    // The active stream can round an intermediate duration to the nearest
    // reciprocal. Never relax the post-lock drift or frame-bound checks.
    func videoTarget(minimum: Double, maximum: Double, gains: ClosedRange<Double>, pinned: Bool) -> LongPace {
        let period = 1 / Double(fps)
        let requested = seconds.bounded(minimum...min(maximum,period))
        var time = requested
        if requested >= 0.015, requested < Self.exposure(fps) {
            let nearest = 1 / (1 / requested).rounded()
            time = min(Self.exposure(fps),nearest).bounded(minimum...min(maximum,period))
        }
        return LongPace(fps: fps,seconds: time,iso: (pinned ? iso : iso*seconds/time).bounded(gains),
                        metered: metered,protection: protection,fullDutyMeter: fullDutyMeter)
    }

    static func matches(_ actual: Double, target: Double, fps: Int) -> Bool {
        guard fps > 0, actual.isFinite, target.isFinite, target > 0, actual > 0,
              actual <= 1/Double(fps)+0.0001 else { return false }
        if abs(actual-target) <= tolerance(target) { return true }
        // At full duty the session can settle at the actual frame period.
        return target == exposure(fps) && abs(actual-1/Double(fps)) <= 0.0001
    }

    static func exposure(_ fps: Int) -> Double {
        if fps == 1 { return 1 }
        let guardMS: Double = fps >= 30 ? 0.3 : (fps >= 10 ? 0.4 : (fps >= 5 ? 0.5 : 1))
        return 1 / Double(fps) - guardMS / 1000
    }
}

struct TripodBypass {
    private var still = false
    private var consecutive = 0

    mutating func update(age: Double, angular: Double, drift: Double, acceleration: Double,
                         poseDot: Double, focal: Double) -> Bool {
        let quiet = age >= 0.25 && angular < 0.003 && drift < 0.005 && acceleration < 0.015
        consecutive = quiet ? consecutive+1 : 0
        if consecutive >= 4 { still = true }
        if !(angular <= 0.006 && drift <= 0.010 && acceleration <= 0.030) { still = false }
        // Quaternion dot encodes half the angular displacement. A stationary
        // camera can still be many pixels away from the original pose.
        return still && poseDot >= cos(0.125/focal)
    }
}

enum LongMath {
    // Eight sensor pixels span four samples even at the finest LK level.
    // Between 4 and 8 px require visual evidence before rejecting (Wide OIS).
    static let blurLimit = 8.0

    // Portrait device +x points right and +y up. FinderGeometry.sensor
    // maps those axes to -sensor Y and -sensor X. Rear optical Z points in.
    static let cameraFromDevice = simd_double3x3(rows: [
        SIMD3(0,-1,0), SIMD3(-1,0,0), SIMD3(0,0,-1)
    ])

    static func missingFrames(gap: Double, fps: Int, reported: Int) -> Int {
        let intervals = gap*Double(fps)
        guard intervals.isFinite, intervals > 1 else { return 0 }
        return max(0,Int(min(intervals.rounded(),Double(Int32.max)))-1-reported)
    }

    // Allow for the old preview period, the new cadence and pipeline depth.
    // This is a deadline only. A stable lock normally returns much earlier.
    static func lockBudget(period: Double, previous: Double, shutter: Double) -> Double {
        let old = previous.isFinite ? previous.bounded(0...1) : period
        return min(6, max(1, 2*old + 4*period + shutter + 0.25))
    }

    // Only a recorded request boundary can include serialized drain and rearm.
    static func validBracket(_ times: [Double], expected: Int, groups: [Int] = []) -> Bool {
        guard expected > 1, times.count == expected, times.allSatisfy(\.isFinite) else { return false }
        var start = 0
        for count in groups.isEmpty ? [expected] : groups {
            guard count >= 2, count <= Int(LR_MAX_BRACKET_PER_CALL), count <= expected-start else { return false }
            for index in start..<(start+count) where index > 0 {
                let gap = times[index]-times[index-1]
                let limit = index == start ? 1.75 : 1.05
                guard (0.98...limit).contains(gap) else { return false }
            }
            start += count
        }
        return start == expected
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
        // C1 at the knee. The display key has slope in (0,1] throughout,
        // including the high end. No re-expansion near sensor white.
        return (0.06 + headroom * excess / (headroom + excess)) / single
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
        // Version is outside the header CRC. Require a matching protected
        // codec identifier and stored length in the formerly reserved tail.
        h.version = source.version == 2 ? 2 : 1
        h.payloadCRC32C = crc
        let checksum = withUnsafeBytes(of: h) { LRCRC32C(0, $0.baseAddress!.advanced(by: 16), 112) }
        h.headerCRC32C = checksum
        return withUnsafeBytes(of: h) { Data($0) }
    }

    static func decode(_ bytes: Data) throws -> LrawCheckpointHeader {
        let invalid = CameraFailure("Damaged long exposure checkpoint.")
        guard bytes.count == 128 else { throw invalid }
        let h = bytes.withUnsafeBytes { $0.loadUnaligned(as: LrawCheckpointHeader.self) }
        guard h.width > 0, h.width <= 4032, h.height > 0, h.height <= 3024,
              h.payloadByteCount == UInt64(h.width) * UInt64(h.height) * 16 else { throw invalid }
        let legacy = h.version == 1 && h.reserved.0 == 0 && h.reserved.1 == 0 && h.reserved.2 == 0
        let chunks = (UInt64(h.width)*UInt64(h.height)+16383)/16384
        let packed = h.version == 2 && h.reserved.0 == 1 && h.reserved.2 == 0 &&
            h.reserved.1 >= chunks*5 && h.reserved.1 <= h.payloadByteCount + chunks*5
        guard legacy || packed, h.magicLo == LR_CKPT_MAGIC_LO, h.magicHi == LR_CKPT_MAGIC_HI,
              Self.header(h, crc: h.payloadCRC32C) == bytes, h.totalFrames > 0, h.modeID <= 2,
              h.pixelFormat == 0, h.payloadPlanes == 1, h.cfaPattern <= 1,
              h.iso.isFinite, (1...7840).contains(h.iso), h.totalFrames <= UInt64(UInt32.max),
              h.startHostSec.isFinite, h.elapsedSec.isFinite, h.elapsedSec >= 0,
              h.kappaDark.isFinite, h.frameShutterSec.isFinite, h.frameShutterSec > 0,
              h.frameShutterSec <= 1 else { throw invalid }
        return h
    }
}
