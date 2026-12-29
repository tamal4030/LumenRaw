import Foundation

/// SOF3 predictive coding requires decoding preceding samples, including the
/// optical border. Only return the requested window in the active mosaic.
enum LosslessPrefix {
    private enum Failure: Error { case unsupported }

    static func read(_ bytes: [UInt8], x: Int = 0, y: Int = 0, count: Int = 16) throws -> [UInt16] {
        var cursor = 0
        func byte() throws -> Int {
            guard cursor < bytes.count else { throw Failure.unsupported }
            defer { cursor += 1 }
            return Int(bytes[cursor])
        }
        func word() throws -> Int { try byte() * 256 + byte() }
        guard try word() == 0xffd8 else { throw Failure.unsupported }
        var precision = 0, components = 0, rowWords = 0
        var order: [Int] = []
        var tables: [Int: [Int: Int]] = [:]
        while cursor < bytes.count {
            let marker = try word()
            let length = try word()
            let end = cursor + length - 2
            guard length >= 2, end <= bytes.count else { throw Failure.unsupported }
            switch marker {
            case 0xffc3:
                precision = try byte()
                let height = try word()
                let width = try word()
                components = try byte()
                rowWords = width * components
                guard (2...16).contains(precision), [1, 2, 4].contains(components),
                      x >= 0, y >= 0, y < height, (1...16).contains(count),
                      x <= rowWords - count, y * rowWords + x <= 1_048_576 else { throw Failure.unsupported }
                for _ in 0..<components {
                    order.append(try byte())
                    guard try byte() == 0x11 else { throw Failure.unsupported }
                    _ = try byte()
                }
            case 0xffc4:
                while cursor < end {
                    let id = try byte()
                    let counts = try (0..<16).map { _ in try byte() }
                    var code = 0, table: [Int: Int] = [:]
                    for (index, count) in counts.enumerated() {
                        code <<= 1
                        let base = 1 << (index + 1)
                        guard code + count <= base else { throw Failure.unsupported }
                        for _ in 0..<count {
                            table[base + code] = try byte()
                            code += 1
                        }
                    }
                    tables[id] = table
                }
            case 0xffda:
                guard components > 0, try byte() == components else { throw Failure.unsupported }
                var lookup: [[Int: Int]] = []
                // A reordered scan cannot be compared directly to CFA words.
                guard order.count == components else { throw Failure.unsupported }
                for component in order {
                    guard try byte() == component else { throw Failure.unsupported }
                    guard let table = tables[try byte() >> 4] else { throw Failure.unsupported }
                    lookup.append(table)
                }
                let predictor = try byte()
                guard (1...7).contains(predictor), try byte() == 0 else { throw Failure.unsupported }
                let shift = try byte() & 15
                guard shift < precision, cursor == end else { throw Failure.unsupported }
                var buffer = 0, left = 0
                func bit() throws -> Int {
                    if left == 0 {
                        buffer = try byte()
                        if buffer == 255 { guard try byte() == 0 else { throw Failure.unsupported } }
                        left = 8
                    }
                    left -= 1
                    return (buffer >> left) & 1
                }
                let first = y * rowWords + x
                let initial = 1 << (precision - shift - 1)
                var row = Array(repeating: initial, count: rowWords)
                var upperLeft = Array(repeating: initial, count: components)
                var codes: [UInt16] = []
                for i in 0..<(first + count) {
                    let plane = i % components
                    var code = 1
                    repeat {
                        guard code < 65536 else { throw Failure.unsupported }
                        code = try code * 2 + bit()
                    } while lookup[plane][code] == nil
                    guard let size = lookup[plane][code], size <= 16 else { throw Failure.unsupported }
                    var delta = 0
                    if size == 16 { delta = -32768 }
                    else if size > 0 {
                        for _ in 0..<size { delta = try delta * 2 + bit() }
                        if delta < 1 << (size - 1) { delta -= (1 << size) - 1 }
                    }
                    let col = i % rowWords
                    let above = row[col]
                    var prediction = above
                    if col >= components {
                        let leftCode = row[col - components], corner = upperLeft[plane]
                        switch i < rowWords ? 1 : predictor {
                        case 1: prediction = leftCode
                        case 2: prediction = above
                        case 3: prediction = corner
                        case 4: prediction = leftCode + above - corner
                        case 5: prediction = leftCode + ((above - corner) >> 1)
                        case 6: prediction = above + ((leftCode - corner) >> 1)
                        default: prediction = (leftCode + above) >> 1
                        }
                    }
                    upperLeft[plane] = above
                    row[col] = prediction + delta
                    guard let value = UInt16(exactly: row[col] << shift) else { throw Failure.unsupported }
                    if i >= first { codes.append(value) }
                }
                return codes
            default: break
            }
            guard cursor <= end else { throw Failure.unsupported }
            cursor = end
        }
        throw Failure.unsupported
    }
}
