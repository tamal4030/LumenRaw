import Foundation

struct Position: Equatable, Sendable, Codable {
    let latitude: Double
    let longitude: Double
    let altitude: Double?
    let accuracy: Double
    let date: Date

    init?(latitude: Double, longitude: Double, altitude: Double?, accuracy: Double, date: Date, now: Date) {
        guard (-90...90).contains(latitude), (-180...180).contains(longitude),
              (0...100).contains(accuracy), abs(date.timeIntervalSince(now)) <= 15 else { return nil }
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude.flatMap { (-12000...100000).contains($0) ? $0 : nil }
        self.accuracy = accuracy
        self.date = date
    }

    var northSouth: String { latitude < 0 ? "S" : "N" }
    var eastWest: String { longitude < 0 ? "W" : "E" }
    var utc: DateComponents {
        Calendar(identifier: .gregorian).dateComponents(in: TimeZone.gmt, from: date)
    }
    var day: String {
        let c = utc
        return String(format: "%04d:%02d:%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }
    var time: String {
        let c = utc
        return String(format: "%02d:%02d:%02d", c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }
    var gps: [String: Any] {
        var values: [String: Any] = [
            "Latitude": abs(latitude), "LatitudeRef": northSouth,
            "Longitude": abs(longitude), "LongitudeRef": eastWest,
            "DateStamp": day, "TimeStamp": time, "HPositioningError": accuracy
        ]
        if let altitude {
            values["AltitudeRef"] = altitude < 0 ? 1 : 0
            values["Altitude"] = abs(altitude)
        }
        return values
    }
}

extension Crop {
    /// Primary and auxiliary planes are in unrotated sensor coordinates.
    /// Round both endpoints to the nearest map pixel, including odd insets.
    func projected(from full: PixelSize, onto map: PixelSize) throws -> Crop {
        let bad = CameraFailure("Invalid auxiliary crop.")
        guard full.width > 0, full.height > 0, x >= 0, y >= 0, size.width > 0, size.height > 0,
              x + size.width <= full.width, y + size.height <= full.height else { throw bad }
        func horizontal(_ i: Int) -> Int { (i * map.width + full.width / 2) / full.width }
        func vertical(_ i: Int) -> Int { (i * map.height + full.height / 2) / full.height }
        let left = horizontal(x), top = vertical(y)
        let width = horizontal(x + size.width) - left, height = vertical(y + size.height) - top
        guard width > 0, height > 0 else { throw bad }
        return Crop(x: left, y: top, size: PixelSize(width: width, height: height))
    }
}

extension Shot {
    var description: String {
        "LumenRaw | \(plan.lens.title) | \(plan.ratio.rawValue) | \(Int(reading.kelvin.rounded())) K"
    }
}

/// Classic TIFF directory editor for AVFoundation's native Bayer DNG.
/// Relocate only directories, never the strips, tiles, MakerNote or previews.
/// All original value offsets are absolute from the start of the TIFF header.
struct NativeDNG {
    private(set) var data: Data
    private let little: Bool
    private let root: Int
    private let raw: Int

    private struct Directory {
        var entries: [Int: Data]
        let next: Int
    }

    private static let invalid = CameraFailure("Unrecognized native Bayer DNG structure.")

    init(_ bytes: Data) throws {
        guard bytes.count >= 8, bytes.startIndex == 0, bytes[0] == bytes[1],
              bytes[0] == 73 || bytes[0] == 77 else { throw Self.invalid }
        little = bytes[0] == 73
        data = bytes
        let endian = little
        guard try Self.number(bytes, 2, 2, endian) == 42 else { throw Self.invalid }
        let start = try Self.number(bytes, 4, 4, endian)
        root = start
        let main = try Self.directory(bytes, start, endian)
        var offsets = [start]
        if let entry = main.entries[330] {
            offsets += try Self.values(bytes, entry, endian).map { Int($0) }
        }
        var found: Int?
        for offset in offsets {
            let dir = try Self.directory(bytes, offset, endian)
            if let type = dir.entries[262], try Self.values(bytes, type, endian).first == 32803 {
                found = offset
                break
            }
        }
        guard let found else { throw Self.invalid }
        raw = found
    }

    private static func number(_ bytes: Data, _ start: Int, _ count: Int, _ little: Bool) throws -> Int {
        guard start >= 0, start <= bytes.count - count else { throw invalid }
        var result = 0
        for index in 0..<count {
            result |= Int(bytes[start + index]) << (8 * (little ? index : count - 1 - index))
        }
        return result
    }

    private static func directory(_ bytes: Data, _ start: Int, _ little: Bool) throws -> Directory {
        let count = try number(bytes, start, 2, little)
        let end = start + 2 + count * 12
        guard count < 4096, end + 4 <= bytes.count else { throw invalid }
        var entries = [Int: Data]()
        for i in stride(from: start + 2, to: end, by: 12) {
            let tag = try number(bytes, i, 2, little)
            entries[tag] = bytes.subdata(in: i..<(i + 12))
        }
        return Directory(entries: entries, next: try number(bytes, end, 4, little))
    }

    private static func values(_ bytes: Data, _ entry: Data, _ little: Bool, prefix: Int? = nil) throws -> [Double] {
        let type = try number(entry, 2, 2, little)
        let count = try number(entry, 4, 4, little)
        guard count <= 256 || prefix != nil, let width = [1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 10: 8, 12: 8, 13: 4][type] else {
            throw invalid
        }
        let inline = count * width <= 4
        let storage = inline ? entry : bytes
        let start = inline ? 8 : try number(entry, 8, 4, little)
        return try (0..<min(count, prefix ?? count)).map { index in
            let at = start + index * width
            let n = try number(storage, at, min(width, 4), little)
            guard width == 8 else { return Double(n) }
            if type == 12 {
                guard at <= storage.count-8 else { throw invalid }
                let word = storage.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: at, as: UInt64.self) }
                return Double(bitPattern: little ? word.littleEndian : word.bigEndian)
            }
            let d = try number(storage, at + 4, 4, little)
            guard d != 0 else { throw invalid }
            if type == 10 {
                return Double(Int32(truncatingIfNeeded: n)) / Double(Int32(truncatingIfNeeded: d))
            }
            return Double(n) / Double(d)
        }
    }

    func hasUnknownNoiseReduction() throws -> Bool {
        let sensor = try Self.directory(data, raw, little)
        let main = try Self.directory(data, root, little)
        guard let entry = sensor.entries[50935] ?? main.entries[50935],
              try Self.number(entry,2,2,little) == 5, try Self.number(entry,4,4,little) == 1 else { return false }
        let offset = try Self.number(entry,8,4,little)
        return try Self.number(data,offset,8,little) == 0
    }

    func tag(_ key: Int) throws -> [Double] {
        let sensor = try Self.directory(data, raw, little)
        let main = try Self.directory(data, root, little)
        guard let entry = sensor.entries[key] ?? main.entries[key] else { return [] }
        // DNG NoiseReductionApplied = 0/0 means unknown. Leave the
        // native byte stream intact and reject malformed rationals elsewhere.
        if key == 50935, try Self.number(entry,2,2,little) == 5,
           try Self.number(entry,4,4,little) == 1 {
            let offset = try Self.number(entry,8,4,little)
            if try Self.number(data,offset,8,little) == 0 { return [] }
        }
        return try Self.values(data, entry, little)
    }

    func opcodeBytes(_ key: Int) throws -> Data {
        let sensor = try Self.directory(data,raw,little)
        let main = try Self.directory(data,root,little)
        guard let entry = sensor.entries[key] ?? main.entries[key] else { return Data() }
        let kind = try Self.number(entry,2,2,little)
        let n = try Self.number(entry,4,4,little)
        guard [1,7].contains(kind), n <= 16*1024*1024 else { throw Self.invalid }
        if n <= 4 { return entry.subdata(in: 8..<(8+n)) }
        let pos = try Self.number(entry,8,4,little)
        guard pos+n <= data.count else { throw Self.invalid }
        return data.subdata(in: pos..<(pos+n))
    }

    func storageLayout() throws -> String {
        let entries = try Self.directory(data, raw, little).entries
        let tile = entries[324] != nil
        let count = try entries[tile ? 324 : 273].map { try Self.number($0, 4, 4, little) } ?? 0
        let shape = tile ? "tiles=\(count) \(try tag(322))×\(try tag(323))" :
            "strips=\(count) rows=\(try tag(278))"
        return "compression=\(try tag(259)) \(shape)"
    }

    /// Read only the strip or tile containing the active buffer comparison.
    func referenceCodes(layout: SensorLayout, samples: SensorSamples) throws -> [UInt16] {
        let gate = layout.dngGate
        let x = gate.x + samples.prefixX, y = gate.y + samples.prefixY
        guard !samples.prefix.isEmpty, samples.prefixY < gate.size.height,
              let width = try tag(256).first.flatMap(Int.init(exactly:)),
              (1...16384).contains(width) else { return [] }
        let sensor = try Self.directory(data, raw, little)
        let tiled = sensor.entries[324] != nil
        let columns = tiled ? try tag(322).first.flatMap(Int.init(exactly:)) ?? 0 : width
        let rows = try tag(tiled ? 323 : 278).first.flatMap(Int.init(exactly:)) ?? (tiled ? 0 : 16384)
        guard (1...16384).contains(columns), rows > 0 else { return [] }
        let index = (y / rows) * ((width + columns - 1) / columns) + x / columns
        func field(_ key: Int) throws -> Int? {
            guard let entry = sensor.entries[key] else { return nil }
            let type = try Self.number(entry, 2, 2, little)
            let n = try Self.number(entry, 4, 4, little)
            guard (type == 3 || type == 4), index < n else { return nil }
            let size = type == 3 ? 2 : 4
            if n * size <= 4 { return try Self.number(entry, 8 + index * size, size, little) }
            let base = try Self.number(entry, 8, 4, little)
            return try Self.number(data, base + index * size, size, little)
        }
        guard let start = try field(tiled ? 324 : 273), let length = try field(tiled ? 325 : 279),
              start >= 8, length > 0, start + length <= data.count else { return [] }
        let col = x % columns, row = y % rows
        let count = min(samples.prefix.count, columns - col)
        switch try tag(259).first ?? 1 {
        case 1:
            guard let depth = try tag(258).first.flatMap(Int.init(exactly:)) else { return [] }
            if depth == 16 {
                let skip = 2 * (row * columns + col)
                guard skip + 2 * count <= length else { return [] }
                return try (0..<count).map { UInt16(try Self.number(data, start + skip + 2 * $0, 2, little)) }
            }
            // TIFF packed samples restart at a byte boundary on each row.
            guard depth == 12 || depth == 14, (try tag(266).first ?? 1) == 1 else { return [] }
            let rowBytes = (columns * depth + 7) / 8
            let offset = row * rowBytes * 8 + col * depth
            guard offset + count * depth <= length * 8 else { return [] }
            return (0..<count).map { n in
                var value: UInt16 = 0
                for i in 0..<depth {
                    let bit = offset + n * depth + i
                    let byte = data[start + bit / 8]
                    value = (value << 1) | UInt16((byte >> (7 - bit % 8)) & 1)
                }
                return value
            }
        case 7:
            let limit = min(length, 8192 + min(1_048_576, row * columns + col) * 4)
            let bytes = Array(data[start..<(start + limit)])
            return (try? LosslessPrefix.read(bytes, x: col, y: row, count: count)) ?? []
        default: return []
        }
    }

    func gpsTag(_ key: Int) throws -> [Double] {
        guard let offset = try tag(34853).first,
              let entry = try Self.directory(data, Int(offset), little).entries[key] else { return [] }
        return try Self.values(data, entry, little)
    }

    private func pack(_ n: Int, _ width: Int = 4) -> Data {
        Data((0..<width).map { UInt8(truncatingIfNeeded: n >> (8 * (little ? $0 : width - 1 - $0))) })
    }

    private mutating func align() -> Int {
        if !data.count.isMultiple(of: 2) { data.append(0) }
        return data.count
    }

    private mutating func entry(_ key: Int, _ type: Int, _ count: Int, _ value: Data) -> Data {
        var field = pack(key, 2) + pack(type, 2) + pack(count)
        if value.count <= 4 {
            field += value + Data(repeating: 0, count: 4 - value.count)
        } else {
            let offset = align()
            field += pack(offset)
            data += value
        }
        return field
    }

    private mutating func ascii(_ key: Int, _ value: String) -> Data {
        let bytes = Data(value.utf8) + Data([0])
        return entry(key, 2, bytes.count, bytes)
    }

    private mutating func longs(_ key: Int, _ values: [Int]) -> Data {
        let payload = values.reduce(into: Data()) { $0 += pack($1) }
        return entry(key, 4, values.count, payload)
    }

    private mutating func append(_ dir: Directory) -> Int {
        let offset = align()
        data += pack(dir.entries.count, 2)
        for key in dir.entries.keys.sorted() {
            if let value = dir.entries[key] { data += value }
        }
        data += pack(dir.next)
        return offset
    }

    private func rational(_ n: Double, scale: Int = 1) -> Data {
        pack(Int((n * Double(scale)).rounded())) + pack(scale)
    }

    private func dms(_ value: Double) -> Data {
        let units = Int((abs(value) * 3600 * 1_000_000).rounded())
        return rational(Double(units / 3_600_000_000))
            + rational(Double(units / 60_000_000 % 60))
            + pack(units % 60_000_000) + pack(1_000_000)
    }

    private mutating func appendGPS(_ location: Position) -> Int {
        let c = location.utc
        let clock = rational(Double(c.hour ?? 0)) + rational(Double(c.minute ?? 0)) + rational(Double(c.second ?? 0))
        var tags: [Int: Data] = [:]
        tags[0] = entry(0, 1, 4, Data([2, 3, 0, 0]))
        tags[1] = ascii(1, location.northSouth)
        tags[2] = entry(2, 5, 3, dms(location.latitude))
        tags[3] = ascii(3, location.eastWest)
        tags[4] = entry(4, 5, 3, dms(location.longitude))
        if let height = location.altitude {
            tags[5] = entry(5, 1, 1, Data([height < 0 ? 1 : 0]))
            tags[6] = entry(6, 5, 1, rational(abs(height), scale: 100))
        }
        tags[7] = entry(7, 5, 3, clock)
        tags[29] = ascii(29, location.day)
        tags[31] = entry(31, 5, 1, rational(location.accuracy, scale: 100))
        return append(Directory(entries: tags, next: 0))
    }

    mutating func annotate(_ shot: Shot) throws {
        guard let w = try tag(256).first, let h = try tag(257).first else { throw Self.invalid }
        let area = try tag(50829)
        let width = area.count == 4 ? area[3] - area[1] : w
        let height = area.count == 4 ? area[2] - area[0] : h
        let gate = PixelSize.gate
        guard width >= Double(gate.width), height >= Double(gate.height), width <= w, height <= h else { throw Self.invalid }
        let crop = shot.plan.ratio.crop(.gate)
        let x = (Int(width) - gate.width) / 2 + crop.x
        let y = (Int(height) - gate.height) / 2 + crop.y
        var sensor = try Self.directory(data, raw, little)
        sensor.entries[50719] = longs(50719, [x, y])
        sensor.entries[50720] = longs(50720, [crop.size.width, crop.size.height])
        var main = sensor
        if root != raw {
            let newRaw = append(sensor)
            main = try Self.directory(data, root, little)
            guard let original = main.entries[330] else { throw Self.invalid }
            let offsets = try Self.values(data, original, little).map { Int($0) == raw ? newRaw : Int($0) }
            main.entries[330] = longs(330, offsets)
        }
        main.entries[274] = entry(274, 3, 1, pack(shot.orientation, 2))
        main.entries[270] = ascii(270, shot.description.replacingOccurrences(of: "×", with: "x"))
        main.entries[34853] = nil
        if let position = shot.location {
            let offset = appendGPS(position)
            main.entries[34853] = longs(34853, [offset])
        }
        let updated = append(main)
        data.replaceSubrange(4..<8, with: pack(updated))
    }
}
