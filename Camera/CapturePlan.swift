import Foundation

enum Bayer: UInt32, Sendable {
    case bggr = 0x62676734 // bgg4
    case rggb = 0x72676734 // rgg4

    /// Row-major parity of red. Blue has the opposite parity on both axes.
    var redSite: Int { self == .bggr ? 3 : 0 }
}

enum RearLens: String, CaseIterable, Encodable, Sendable {
    case wide = "builtInWideAngleCamera"
    case ultraWide = "builtInUltraWideCamera"

    var title: String { self == .wide ? "1× Wide" : "0.5× Ultra Wide" }
    var iso: ClosedRange<Double> { self == .wide ? 35...7840 : 18...1728 }
    var bayer: Bayer { self == .wide ? .bggr : .rggb }
}

extension PixelSize {
    static let gate = Self(width: 4032, height: 3024)
    static let high = Self(width: 8064, height: 6048)
    var headroom: Int { pixels * 12 + 768 * 1024 * 1024 }
}

struct Crop: Equatable, Sendable {
    let x: Int
    let y: Int
    let size: PixelSize
}

enum FrameRatio: String, CaseIterable, Sendable {
    case gate = "4:3", classic = "3:2", cinema = "16:9", square = "1:1"

    /// Sensor coordinates, before EXIF rotation. Demosaic uses absolute parity.
    func crop(_ size: PixelSize) -> Crop {
        let (a, b) = switch self {
        case .gate: (4, 3)
        case .classic: (3, 2)
        case .cinema: (16, 9)
        case .square: (1, 1)
        }
        let (w, h) = size.width >= size.height ? (a, b) : (b, a)
        let scale = min(size.width / w, size.height / h)
        let result = PixelSize(width: scale * w, height: scale * h)
        return Crop(x: (size.width - result.width) / 2, y: (size.height - result.height) / 2, size: result)
    }
}

enum OutputKind: String, CaseIterable, Sendable {
    case raw = "DNG", tiff = "TIFF", heic = "HEIC", jpeg = "JPEG"
    var label: String {
        switch self {
        case .raw: "RAW (DNG)"
        case .tiff: "16-bit TIFF"
        case .heic: "10-bit HEIC"
        case .jpeg: "JPEG"
        }
    }
}

struct CapturePlan: Equatable, Sendable {
    var lens = RearLens.wide
    var ratio = FrameRatio.gate
    var high = false
    var format = OutputKind.raw
    var dimensions: PixelSize { high ? .high : .gate }
    var formats: [OutputKind] { OutputKind.allCases.filter { !high || $0 != .raw } }
    mutating func constrain() {
        if lens != .wide { high = false }
        if !formats.contains(format) { format = .heic }
    }
}

extension Double {
    func bounded(_ range: ClosedRange<Double>) -> Double {
        isFinite ? min(max(self, range.lowerBound), range.upperBound) : range.lowerBound
    }
}

struct Controls: Equatable, Sendable {
    static let seconds = 0.000015...1.0
    static let shutters: [Double] = [seconds.lowerBound] + [
        64000, 50000, 40000, 32000, 25000, 20000, 16000, 12800, 10000, 8000, 6400,
        5000, 4000, 3200, 2500, 2000, 1600, 1250, 1000, 800, 640, 500, 400, 320,
        250, 200, 160, 125, 100, 80, 60, 50, 40, 30, 25, 20, 15, 13, 10, 8, 6, 5, 4, 3
    ].map { 1.0 / Double($0) } + [0.4, 0.5, 0.6, 0.8, 1]

    var ev = 0.0
    var shutter: Double?
    var iso: Double?
    var kelvin: Double?
    var tint = 0.0
    var focus: Double?
    var autoExposure: Bool { shutter == nil && iso == nil }

    mutating func constrain(_ lens: RearLens) {
        ev = ev.bounded(-3...3)
        shutter = shutter.flatMap { $0.isFinite ? $0.bounded(Self.seconds) : nil }
        iso = iso.flatMap { $0.isFinite ? $0.bounded(lens.iso) : nil }
        kelvin = kelvin?.bounded(2500...10000)
        tint = kelvin == nil ? 0 : tint.bounded(-150...150)
        focus = lens == .wide ? focus?.bounded(0...1) : nil
    }

    static func gain(_ value: Float, maximum: Float) -> Float {
        Float(Double(value).bounded(1...Double(max(1, min(4, maximum)))))
    }

    static func isoStops(_ lens: RearLens) -> [Double] {
        let range = lens.iso
        let stops = (0...30).map { (100 * pow(2.0, Double($0 - 9) / 3)).rounded() }
        return [range.lowerBound] + stops.filter { $0 > range.lowerBound && $0 < range.upperBound }
            + [range.upperBound]
    }

    static func duration(_ value: Double) -> String {
        let time = value.bounded(seconds)
        if time == 1 { return "1″" }
        let fraction = 1 / time
        if time > 1 / 3.0 && abs(fraction.rounded() - fraction) > 0.01 {
            return String(format: "%.1f″", time)
        }
        return "1/\(Int(fraction.rounded()))"
    }

    static func bias(_ value: Double) -> String {
        String(format: "%+.1f", value.bounded(-3...3))
    }
}

struct CameraFailure: LocalizedError, Sendable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct Reading: Sendable {
    var iso = 100.0
    var seconds = 1.0 / 60
    var kelvin = 5500.0
    var tint = 0.0
    var focus = 0.5
}

struct Shot: Sendable {
    let plan: CapturePlan
    let orientation: Int
    let reading: Reading
    let location: Position?
    let date: Date
}
