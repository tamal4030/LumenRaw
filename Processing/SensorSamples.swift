import Foundation
import simd

struct SensorSamples {
    let minimum: Int
    let median: Int
    let maximum: Int
    let usedBits: UInt16
    let prefix: [UInt16]

    /// Input pointers stay inside the pixel buffer lock. Never include the
    /// stride padding in the distribution or use a normalized texture read.
    init(words: UnsafePointer<UInt16>, width: Int, height: Int, stride: Int,
         referenceOrigin: UnsafePointer<UInt16>? = nil) {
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
        prefix = (0..<min(width, 16)).map { UInt16(littleEndian: (referenceOrigin ?? words)[$0]) }
        minimum = histogram.firstIndex { $0 != 0 } ?? 0
        maximum = histogram.lastIndex { $0 != 0 } ?? 0
        var count = 0
        median = histogram.firstIndex { n in
            count += n
            return count > width * height / 2
        } ?? 0
    }

    func scale(reference: [UInt16], bits: Int, white: Float) throws -> (factor: Float, source: String) {
        let bad = CameraFailure("The Bayer codes do not match the DNG sample alignment.")
        let ceiling = (1 << bits) - 1
        if reference.count == prefix.count, reference.contains(where: { $0 > 0 }) {
            // Use exact DNG sample correspondence, including in dark scenes
            // where the maximum alone cannot distinguish left and right alignment.
            for shift in -8...8 {
                let factor = Float(exp2(Double(shift)))
                if zip(prefix, reference).allSatisfy({ (Float($0.0) * factor).rounded(.down) == Float($0.1) }) {
                    guard Float(maximum) * factor < Float(ceiling + 1) else { throw bad }
                    return (factor, "DNG prefix")
                }
            }
            throw bad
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
        guard !data.isEmpty else { throw CameraFailure("No linear RGB samples.") }
        return try ["R", "G", "B"].enumerated().map { index, name in
            let values = data.map { $0[index] }.sorted()
            guard values.allSatisfy(\.isFinite) else { throw CameraFailure("Invalid linear RGB sample.") }
            return "\(name)=\(values[0])/\(values[values.count / 2])/\(values[values.count - 1])"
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
        sameOrigin = x == edges[1] + dx && y == edges[0] + dy
    }
}
