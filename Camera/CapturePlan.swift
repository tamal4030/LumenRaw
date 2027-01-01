import CoreGraphics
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
    case raw = "DNG", heic = "HEIC"
    var label: String {
        switch self {
        case .raw: "RAW (DNG)"
        case .heic: "10-bit HEIC"
        }
    }
}

enum ZeroProcessLook: String, CaseIterable, Sendable {
    case natural = "Natural", soft = "Natural-Soft", chrome = "Classic Chrome"

    var index: UInt32 {
        switch self {
        case .natural: 1
        case .soft: 2
        case .chrome: 3
        }
    }
}

struct CapturePlan: Equatable, Sendable {
    var lens = RearLens.wide
    var ratio = FrameRatio.gate
    var high = false
    var format = OutputKind.raw
    var look = ZeroProcessLook.natural
    var edr = false
    func label(for kind: OutputKind) -> String { high && kind == .heic ? "HEIC · Camera" : kind.label }
    var formatLabel: String { label(for: format) }
    var rendersBayer: Bool { !high && format != .raw }
    var usesISPGainMap: Bool { edr && high && format == .heic }
    var dimensions: PixelSize { high ? .high : .gate }
    var formats: [OutputKind] { OutputKind.allCases.filter { !high || $0 != .raw } }
    func deliveryNotice(_ delivered: PixelSize) -> String? {
        guard high, delivered.pixels < dimensions.pixels else { return nil }
        if delivered.photoClass == "12MP" { return "Saved 12 MP · 48 MP requested" }
        return "Saved \(delivered.label) · Reduced resolution"
    }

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
    var hold = false
    var autoExposure: Bool { shutter == nil && iso == nil }

    mutating func constrain(_ lens: RearLens) {
        ev = ev.bounded(-3...3)
        shutter = shutter.flatMap { $0.isFinite ? $0.bounded(Self.seconds) : nil }
        iso = iso.flatMap { $0.isFinite ? $0.bounded(lens.iso) : nil }
        kelvin = kelvin?.bounded(2500...10000)
        tint = kelvin == nil ? 0 : tint.bounded(-150...150)
        focus = lens == .wide ? focus?.bounded(0...1) : nil
        if lens != .wide || focus != nil || !autoExposure { hold = false }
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
    var offset = 0.0
    var exposureBias = 0.0
    var manualWB = false
    var aperture: Double?
}

struct Shot: Sendable {
    let plan: CapturePlan
    let orientation: Int
    let reading: Reading
    let location: Position?
    let date: Date
}

enum ScopeMode: String, CaseIterable, Sendable {
    case off = "Off", rgb = "RGB", luma = "Luma", raw = "RAW RGB", wave = "RAW Wave"
    var sensor: Bool { self == .raw || self == .wave }
}

enum Peaking: String, CaseIterable, Sendable {
    case off = "Off", auto = "Auto", on = "On"

    func visible(_ lens: RearLens, adjusting: Bool) -> Bool {
        lens == .wide && (self == .on || (self == .auto && adjusting))
    }
}

enum FocusScale {
    // The slope falls smoothly toward the far end. Use the inverse to anchor
    // a drag at the measured lens position without snapping to a tick.
    static func position(_ t: Double) -> Double {
        let u = t.bounded(0...1)
        return u * (1.82 - 0.82 * u)
    }

    static func coordinate(_ position: Double) -> Double {
        let p = position.bounded(0...1)
        return 2 * p / (1.82 + sqrt(1.82 * 1.82 - 3.28 * p))
    }
}

enum FinderGeometry {
    // Inverse of the Metal presentation transform on a full, uncropped gate.
    static func sensor(_ point: CGPoint, rotation: UInt32) -> CGPoint {
        switch rotation {
        case 1: CGPoint(x: point.y, y: 1 - point.x)
        case 2: CGPoint(x: 1 - point.x, y: 1 - point.y)
        case 3: CGPoint(x: 1 - point.y, y: point.x)
        default: point
        }
    }

    static func screen(_ point: CGPoint, rotation: UInt32) -> CGPoint {
        sensor(point, rotation: (4 - rotation) % 4)
    }

    static func loupeRegion(point: CGPoint, rotation: UInt32, window: CGSize, finder: CGSize) -> SIMD4<Float> {
        let dx = window.width / max(1, finder.width) / 2.5
        let dy = window.height / max(1, finder.height) / 2.5
        let p = screen(point, rotation: rotation)
        let x = max(dx / 2, min(1 - dx / 2, p.x))
        let y = max(dy / 2, min(1 - dy / 2, p.y))
        return SIMD4(Float(x), Float(y), Float(dx), Float(dy))
    }

    static func guide(_ ratio: FrameRatio, size: CGSize) -> CGRect {
        let crop = ratio.crop(.gate)
        let w = CGFloat(crop.size.width) / CGFloat(PixelSize.gate.width)
        let h = CGFloat(crop.size.height) / CGFloat(PixelSize.gate.height)
        let portrait = size.height > size.width
        return CGRect(origin: .zero, size: size).insetBy(dx: size.width * (1 - (portrait ? h : w)) / 2,
                                                        dy: size.height * (1 - (portrait ? w : h)) / 2)
    }

    static func exif(_ rotation: UInt32) -> Int {
        [1, 6, 3, 8][Int(rotation % 4)]
    }
}
