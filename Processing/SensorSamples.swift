import Foundation
import simd

struct SensorSamples {
    let minimum: Int
    let median: Int
    let maximum: Int
    let usedBits: UInt16
    let prefix: [UInt16]
    let prefixX: Int
    let prefixY: Int
    private let histogram: [Int]
    private let count: Int

    // The histogram excludes the optical margin and row padding. Use the
    // highest site threshold for a conservative bound with unequal blacks.
    func fractionAbove(_ level: Float, scale: Float) -> Double {
        guard count > 0, level.isFinite, scale.isFinite, scale > 0 else { return 0 }
        let first = Int(min(Float(histogram.count),max(0,level/scale)).rounded(.up))
        return Double(histogram[first...].reduce(0,+)) / Double(count)
    }

    /// Input pointers stay inside the pixel buffer lock. Never include the
    /// stride padding in the distribution or use a normalized texture read.
    init(words: UnsafePointer<UInt16>, width: Int, height: Int, stride: Int) {
        var histogram = [Int](repeating: 0, count: 65536)
        var mask: UInt16 = 0
        for y in 0..<height {
            let row = words.advanced(by: y * stride)
            for x in 0..<width {
                let code = UInt16(littleEndian: row[x])
                histogram[Int(code)] += 1
                mask |= code
            }
        }
        usedBits = mask
        self.histogram = histogram
        self.count = width * height
        // Start at the first real gate code, even if a masked run crosses a row.
        var x = 0, y = 0
        while y < height && words[y * stride + x] == 0 {
            x += 1
            if x == width { x = 0; y += 1 }
        }
        prefixX = x
        prefixY = y
        prefix = y == height ? [] : (0..<min(width - x, 16)).map {
            UInt16(littleEndian: words[y * stride + x + $0])
        }
        minimum = histogram.firstIndex { $0 != 0 } ?? 0
        maximum = histogram.lastIndex { $0 != 0 } ?? 0
        var count = 0
        median = histogram.firstIndex { n in
            count += n
            return count > width * height / 2
        } ?? 0
    }

    func scale(reference: [UInt16], bits: Int, white: Float, bayer: Bayer? = nil) throws -> (factor: Float, source: String) {
        let bad = CameraFailure("The Bayer codes do not match the DNG sample alignment.")
        let ceiling = (1 << bits) - 1
        let paired = zip(prefix, reference).filter { $0.0 != 0 && $0.1 != 0 }
        let measured14 = bayer != nil && white <= 4095 && (4096...16383).contains(maximum)
        if !paired.isEmpty {
            // Match truncated DNG codes. The low two bits can contain real
            // sensor precision, even when the file stores only 12 bits.
            for shift in -8...8 {
                let factor = Float(exp2(Double(shift)))
                if paired.allSatisfy({ (Float($0.0) * factor).rounded(.down) == Float($0.1) }) {
                    // A covered 14-bit frame shifted left by two can occupy
                    // fewer than 15 bits. Honor a matching DNG prefix plus
                    // actual word padding before applying the range fallback.
                    let shifted14 = factor == 0.0625 && (usedBits & 3) == 0
                    if measured14 && factor != 0.25 && !shifted14 { break }
                    guard Float(maximum) * factor < Float(ceiling + 1) else { throw bad }
                    return (factor, "active DNG samples")
                }
            }
            if !measured14 { throw bad }
        }
        if measured14 {
            guard maximum >> 2 <= min(ceiling, Int(white)) else { throw bad }
            return (0.25, "14-bit Bayer / 12-bit DNG range")
        }
        // Other compression or masked prefix. Only discard padding when
        // both the occupied high bits and the zero low bits support a shift.
        let codeWidth = max(1, Int.bitWidth - Int(white).leadingZeroBitCount)
        let occupied = 16 - usedBits.leadingZeroBitCount
        if occupied > codeWidth, usedBits.trailingZeroBitCount >= occupied - codeWidth {
            let shift = min(16 - codeWidth, usedBits.trailingZeroBitCount)
            return (1 / Float(1 << shift), "word padding")
        }
        guard maximum <= ceiling else { throw bad }
        return (1, "native UInt16")
    }

    static func linearStats(_ data: [SIMD4<Float>]) throws -> String {
        try LinearP3Stats(data).description
    }
}

struct LinearP3Stats: Codable, Sendable, CustomStringConvertible {
    let minimum: [Float]
    let median: [Float]
    let maximum: [Float]
    let samples: Int
    var peak: Float { maximum.max() ?? 0 }

    init(_ data: [SIMD4<Float>]) throws {
        guard !data.isEmpty else { throw CameraFailure("No linear RGB samples.") }
        var low = [Float](), mid = [Float](), high = [Float]()
        for index in 0..<3 {
            let values = data.map { $0[index] }.sorted()
            guard values.allSatisfy(\.isFinite) else { throw CameraFailure("Invalid linear RGB sample.") }
            low.append(values[0])
            mid.append(values[values.count / 2])
            high.append(values[values.count - 1])
        }
        minimum = low
        median = mid
        maximum = high
        samples = data.count
    }

    var description: String {
        ["R", "G", "B"].enumerated().map { i, name in
            "\(name)=\(minimum[i])/\(median[i])/\(maximum[i])"
        }.joined(separator: " ")
    }
}

/// Locate the same open gate in full-sensor, ActiveArea and pre-trimmed buffers.
/// DNG's CFA and black repeat both start at the top-left *active* pixel.
struct SensorLayout {
    let origin: Crop
    let stride: Int
    let phase: Int
    let bufferPhase: Int
    let dngGate: Crop
    let sameOrigin: Bool
    var offset: Int { origin.y * stride + origin.x }

    init(buffer: PixelSize, bytesPerRow: Int, image: PixelSize, area: [Double],
         gate: PixelSize = .gate) throws {
        let bad = CameraFailure("Invalid RAW buffer dimensions or row stride.")
        guard (1...16384).contains(buffer.width), (1...16384).contains(buffer.height),
              (1...16384).contains(image.width), (1...16384).contains(image.height),
              bytesPerRow >= buffer.width * 2, bytesPerRow.isMultiple(of: 2),
              bytesPerRow <= Int.max / buffer.height else { throw bad }
        stride = bytesPerRow / 2
        let edges = area.isEmpty ? [0, 0, image.height, image.width] : area.compactMap(Int.init(exactly:))
        guard edges.count == 4, area.isEmpty || area.count == 4,
              edges[0] >= 0, edges[1] >= 0, edges[2] <= image.height, edges[3] <= image.width,
              edges[2] > edges[0], edges[3] > edges[1] else {
            throw CameraFailure("Invalid DNG ActiveArea.")
        }
        let active = PixelSize(width: edges[3] - edges[1], height: edges[2] - edges[0])
        guard gate.width > 0, gate.height > 0, active.width >= gate.width, active.height >= gate.height,
              buffer.width >= gate.width, buffer.height >= gate.height else {
            throw CameraFailure("RAW does not contain the requested open gate.")
        }
        let dx = (active.width - gate.width) / 2, dy = (active.height - gate.height) / 2
        func start(_ length: Int, _ full: Int, _ border: Int, _ inset: Int, _ size: Int) -> Int {
            // Some devices remove masked rows or columns on just one axis.
            length == full ? border + inset : (length - size) / 2
        }
        let x = start(buffer.width, image.width, edges[1], dx, gate.width)
        let y = start(buffer.height, image.height, edges[0], dy, gate.height)
        origin = Crop(x: x, y: y, size: gate)
        phase = (dx & 1) | ((dy & 1) << 1)
        bufferPhase = (x & 1) | ((y & 1) << 1)
        dngGate = Crop(x: edges[1] + dx, y: edges[0] + dy, size: gate)
        sameOrigin = origin == dngGate
    }
}
