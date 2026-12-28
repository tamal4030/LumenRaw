import CoreMotion
import Foundation

struct MotionReport: Encodable, Sendable {
    let status: String
    let gyroAvailable: Bool
    let accelerometerAvailable: Bool
    let deviceMotionAvailable: Bool
    let source = "CMDeviceMotion, xArbitraryZVertical, vector magnitudes, gravity removed"
    let warmupSeconds = MotionWindow.warmup
    let requestedDurationSeconds = MotionWindow.duration
    let requestedHz = MotionWindow.requestedHz
    let sampleCount: Int
    let elapsedSeconds: Double
    let effectiveHz: Double
    let maxGapSeconds: Double
    let rotationRateRadPerSec: NoiseStatistics?
    let userAccelerationG: NoiseStatistics?
}

/// Core Motion owns its callbacks. Only scalar, Sendable values cross into the consumer.
@MainActor
final class MotionProbe {
    private let manager = CMMotionManager()

    private enum Event: Sendable {
        case reading(MotionReading)
        case failure(String)
        case timeout
    }

    func measure() async throws -> MotionReport {
        var window = MotionWindow()
        guard manager.isDeviceMotionAvailable else {
            return report("Device motion unavailable", window)
        }
        let queue = OperationQueue()
        queue.name = "com.lumenraw.app.motion"
        queue.maxConcurrentOperationCount = 1
        let (stream, sink) = AsyncStream<Event>.makeStream(bufferingPolicy: .bufferingNewest(512))
        let deadline = Task {
            try await Task.sleep(for: .seconds(8))
            sink.yield(.timeout)
            sink.finish()
        }
        defer {
            deadline.cancel()
            manager.stopDeviceMotionUpdates()
            sink.finish()
        }

        manager.deviceMotionUpdateInterval = 1 / MotionWindow.requestedHz
        manager.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: queue) { @Sendable motion, error in
            if let error {
                sink.yield(.failure(error.localizedDescription))
                sink.finish()
                return
            }
            guard let motion else { return }
            let r = motion.rotationRate
            let a = motion.userAcceleration
            sink.yield(.reading(MotionReading(
                time: motion.timestamp,
                rotation: MotionReading.magnitude(r.x, r.y, r.z),
                acceleration: MotionReading.magnitude(a.x, a.y, a.z)
            )))
        }
        for await event in stream {
            try Task.checkCancellation()
            switch event {
            case .reading(let value):
                window.append(value)
                if window.complete {
                    return report(window.isSparse ? "Sparse sample" : "complete", window)
                }
            case .failure(let message):
                return report(message, window)
            case .timeout:
                return report("Motion timed out", window)
            }
        }
        try Task.checkCancellation()
        return report("Motion stream ended", window)
    }

    private func report(_ status: String, _ window: MotionWindow) -> MotionReport {
        MotionReport(
            status: status,
            gyroAvailable: manager.isGyroAvailable,
            accelerometerAvailable: manager.isAccelerometerAvailable,
            deviceMotionAvailable: manager.isDeviceMotionAvailable,
            sampleCount: window.count,
            elapsedSeconds: window.elapsed,
            effectiveHz: window.effectiveHz,
            maxGapSeconds: window.maxGap,
            rotationRateRadPerSec: window.rotation,
            userAccelerationG: window.acceleration
        )
    }
}
