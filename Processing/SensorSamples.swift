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
        prefix = (0..<min(width, 16)).map { UInt16(littleEndian: words[$0]) }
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
