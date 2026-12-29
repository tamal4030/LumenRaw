import Foundation

/// Resolve both controls numerically, even when only one dial has moved.
/// The caller rechecks the quantized CMTime against the original rational bounds.
struct ExposurePlan {
    let seconds: Double
    let iso: Float
    let frameSeconds: Double
    static let preview = 1.0 / 30

    init(_ controls: Controls, liveSeconds: Double, liveISO: Double,
         minSeconds: Double, maxSeconds: Double, minISO: Float, maxISO: Float,
         maxFrameSeconds: Double, correction: Double = 1) throws {
        guard minSeconds.isFinite, maxSeconds.isFinite, minSeconds > 0,
              maxFrameSeconds.isFinite, maxFrameSeconds >= Self.preview,
              minISO.isFinite, maxISO.isFinite, minISO > 0, minISO <= maxISO else {
            throw CameraFailure("Invalid exposure limits. Try restarting the camera.")
        }
        let longest = min(maxSeconds, maxFrameSeconds, Controls.seconds.upperBound)
        guard minSeconds <= longest else { throw CameraFailure("Incompatible shutter and frame limits.") }
        let time = liveSeconds.isFinite && liveSeconds > 0 ? liveSeconds : Self.preview
        let gain = liveISO.isFinite && liveISO > 0 ? liveISO : Double(minISO)
        let requestedSeconds = controls.shutter ?? time * correction
        let requestedISO = controls.iso ?? gain * correction
        // Only full AE is constrained to the preview cadence. A pinned ISO
        // may need several stops more light than 1/30 s can provide.
        let limit = controls.autoExposure ? min(longest, max(Self.preview, minSeconds)) : longest
        seconds = (requestedSeconds.isFinite && requestedSeconds > 0 ? requestedSeconds : time)
            .bounded(minSeconds...limit)
        let value = requestedISO.isFinite && requestedISO > 0 ? requestedISO : gain
        iso = min(maxISO, max(minISO, Float(value)))
        frameSeconds = controls.autoExposure ? Self.preview : max(Self.preview, seconds)
    }

    // On formats without hardware priority, let the meter adjust the unpinned
    // control. A dead band and a bounded step prevent oscillation at 10 Hz.
    static func correction(offset: Float, ev: Double = 0) -> Double? {
        // Hardware bias is zero in custom mode. Apply the user target once.
        let error = ev - Double(offset)
        guard error.isFinite, abs(error) > 0.10 else { return nil }
        return exp2((error * 0.6).bounded(-1...1))
    }
}
