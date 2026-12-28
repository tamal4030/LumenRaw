import Foundation

/// A FourCC is a big-endian sequence of bytes, including any trailing spaces.
struct FourCC: Encodable, Sendable {
    let value: UInt32
    let fourCC: String

    init(_ code: UInt32) {
        value = code
        fourCC = [24, 16, 8, 0].map { shift in
            let byte = UInt8(truncatingIfNeeded: code >> shift)
            return (32...126).contains(byte)
                ? String(UnicodeScalar(byte))
                : String(format: "\\x%02X", byte)
        }.joined()
    }
}

struct PixelSize: Encodable, Sendable, Equatable {
    let width: Int
    let height: Int

    var pixels: Int { width * height }
    var label: String { "\(width) × \(height)" }

    // Nominal bins, not a claim about the sensor or which codecs work at this size.
    var photoClass: String {
        switch pixels {
        case 11_000_000..<13_000_000: "12MP"
        case 23_000_000..<26_000_000: "24MP"
        case 46_000_000..<51_000_000: "48MP"
        default: "other"
        }
    }

    struct PhotoDimension: Encodable, Sendable {
        let width: Int
        let height: Int
        let pixels: Int
        let photoClass: String
    }

    var photoDimension: PhotoDimension {
        PhotoDimension(width: width, height: height, pixels: pixels, photoClass: photoClass)
    }
}

struct MotionReading: Sendable {
    let time: Double
    let rotation: Double
    let acceleration: Double

    static func magnitude(_ x: Double, _ y: Double, _ z: Double) -> Double {
        (x * x + y * y + z * z).squareRoot()
    }
}

struct NoiseStatistics: Encodable, Sendable {
    let mean: Double
    let peak: Double
    let rms: Double
    let p95: Double

    init(_ values: [Double]) {
        precondition(!values.isEmpty)
        let sorted = values.sorted()
        let count = Double(values.count)
        mean = values.reduce(0, +) / count
        peak = sorted[sorted.count - 1]
        rms = (values.reduce(0) { $0 + $1 * $1 } / count).squareRoot()
        p95 = sorted[Int((count * 0.95).rounded(.up)) - 1]
    }
}

struct MotionWindow: Sendable {
    static let warmup = 0.75
    static let duration = 3.0
    static let requestedHz = 100.0

    private var firstUpdate: Double?
    private var firstSample: Double?
    private var lastSample: Double?
    private var rotations: [Double] = []
    private var accelerations: [Double] = []
    private(set) var maxGap = 0.0

    var count: Int { rotations.count }
    var elapsed: Double { (lastSample ?? 0) - (firstSample ?? 0) }
    var complete: Bool { elapsed >= Self.duration }
    var effectiveHz: Double { elapsed > 0 ? Double(count - 1) / elapsed : 0 }
    var isSparse: Bool { maxGap > 0.1 || effectiveHz < Self.requestedHz * 0.8 }
    var rotation: NoiseStatistics? { rotations.isEmpty ? nil : NoiseStatistics(rotations) }
    var acceleration: NoiseStatistics? { accelerations.isEmpty ? nil : NoiseStatistics(accelerations) }

    mutating func append(_ sample: MotionReading) {
        guard !complete, sample.time.isFinite, sample.rotation.isFinite,
              sample.acceleration.isFinite else { return }
        if firstUpdate == nil { firstUpdate = sample.time }
        guard let firstUpdate, sample.time - firstUpdate >= Self.warmup else { return }
        if let lastSample {
            guard sample.time > lastSample else { return }
            maxGap = max(maxGap, sample.time - lastSample)
        }
        if firstSample == nil { firstSample = sample.time }
        lastSample = sample.time
        rotations.append(sample.rotation)
        accelerations.append(sample.acceleration)
    }
}
