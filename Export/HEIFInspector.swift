import Foundation

/// Inspect item associations without copying the HEVC payload. A thumbnail
/// or an auxiliary grid must not be confused with the main image. Unknown box
/// versions and truncated input produce nil instead of a guessed layout.
enum HEIFInspector {
    private typealias Bytes = Slice<UnsafeRawBufferPointer>
    private static func integer(_ bytes: Bytes, count: Int) -> Int? {
        guard bytes.count >= count else { return nil }
        return Int(exactly: bytes.prefix(count).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) })
    }

    private static func firstBox(
        _ type: String, in bytes: Bytes, matching: (Bytes) -> Bool = { _ in true }
    ) -> Bytes? {
        var rest = bytes
        while rest.count >= 8 {
            guard let size = integer(rest, count: 4) else { return nil }
            let header = size == 1 ? 16 : 8
            let length: Int
            switch size {
            case 0: length = rest.count
            case 1:
                guard let extended = integer(rest.dropFirst(8), count: 8) else { return nil }
                length = extended
            default: length = size
            }
            guard length >= header, length <= rest.count else { return nil }
            let name = String(decoding: rest.dropFirst(4).prefix(4), as: UTF8.self)
            let body = rest.prefix(length).dropFirst(header)
            if name == type && matching(body) { return body }
            rest = rest.dropFirst(length)
        }
        return nil
    }

    static func primaryItemType(_ data: Data) -> String? {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in primary(raw[...]) }
    }

    private static func primary(_ bytes: Bytes) -> String? {
        guard let meta = firstBox("meta", in: bytes), meta.first == 0 else { return nil }
        let entries = meta.dropFirst(4)
        guard let primary = firstBox("pitm", in: entries),
              let version = primary.first, version <= 1,
              let id = integer(primary.dropFirst(4), count: version == 0 ? 2 : 4),
              let info = firstBox("iinf", in: entries),
              let infoVersion = info.first, infoVersion <= 1 else { return nil }
        let items = info.dropFirst(infoVersion == 0 ? 6 : 8)
        let match = firstBox("infe", in: items) { item in
            guard let version = item.first, version == 2 || version == 3 else { return false }
            return integer(item.dropFirst(4), count: version == 2 ? 2 : 4) == id
        }
        guard let body = match else { return nil }
        let code = body.dropFirst(body.first == 2 ? 8 : 10).prefix(4)
        guard code.count == 4 else { return nil }
        return String(decoding: code, as: UTF8.self)
    }

    // This is the measured Apple ISO HEIF profile, not a general HEIF
    // decoder. All byte views are scoped to withUnsafeBytes.
    private struct Cursor {
        var bytes: Bytes
        mutating func take(_ n: Int) -> Int? {
            guard n > 0, n <= 8, bytes.count >= n else { return nil }
            defer { bytes = bytes.dropFirst(n) }
            return HEIFInspector.integer(bytes,count: n)
        }
    }

    private static func properties(_ item: Int, _ ipma: Bytes) -> [Int:Bool]? {
        var c = Cursor(bytes: ipma)
        guard let version = c.take(1), version <= 1, let flags = c.take(3), flags <= 1,
              let count = c.take(4), count <= c.bytes.count/3 else { return nil }
        let mask = flags == 0 ? 128 : 32768
        for _ in 0..<count {
            guard let id = c.take(version == 0 ? 2 : 4), let n = c.take(1) else { return nil }
            var result = [Int:Bool]()
            for _ in 0..<n {
                guard let entry = c.take(flags+1) else { return nil }
                if id == item { result[entry & (mask-1)] = entry & mask != 0 }
            }
            if id == item { return result }
        }
        return nil
    }

    private static func color(_ item: Int, code: [UInt8], ipco: Bytes, ipma: Bytes) -> Bool {
        guard let links = properties(item,ipma) else { return false }
        var rest = ipco
        var index = 1
        while rest.count >= 8 {
            guard let n = integer(rest,count: 4), n >= 8, n <= rest.count else { return false }
            if links[index] == true && rest.dropFirst(4).prefix(4).elementsEqual("colr".utf8) {
                let payload = rest.prefix(n).dropFirst(8)
                if code.isEmpty {
                    return payload.count >= 132 && payload.prefix(4).elementsEqual("prof".utf8) &&
                        payload.dropFirst(40).prefix(4).elementsEqual("acsp".utf8)
                }
                return payload.prefix(4).elementsEqual("nclx".utf8) && payload.dropFirst(4).elementsEqual(code)
            }
            index += 1
            rest = rest.dropFirst(n)
        }
        return false
    }

    // Resolve the tone map's own iloc extent. idat also contains both
    // grid descriptors, so scanning the payload for a version byte is unsafe.
    private static func headroom(_ item: Int, iloc: Bytes, idat: Bytes) -> Double? {
        var c = Cursor(bytes: iloc)
        guard c.take(4) == 0x01000000, c.take(2) == 0x4400, let count = c.take(2) else { return nil }
        for _ in 0..<count {
            guard let id = c.take(2), let method = c.take(2), c.take(2) == 0,
                  let n = c.take(2), n <= c.bytes.count/8 else { return nil }
            if id != item { c.bytes = c.bytes.dropFirst(n*8); continue }
            guard method == 1, n == 1, let offset = c.take(4), let length = c.take(4),
                  offset <= idat.count-length else { return nil }
            var t = Cursor(bytes: idat.dropFirst(offset).prefix(length))
            guard t.take(5) == 0, let flags = t.take(1),
                  (flags == 0x40 && length == 62) || (flags == 0xc0 && length == 142),
                  t.take(4) == 0, let baseDen = t.take(4), baseDen > 0,
                  let num = t.take(4), let den = t.take(4), den > 0 else { return nil }
            return Double(num)/Double(den)
        }
        return nil
    }

    static func isoHeadroom(_ data: Data) -> Double? {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Double? in
            guard let meta = firstBox("meta",in: raw[...]), meta.first == 0 else { return nil }
            let entries = meta.dropFirst(4)
            guard let pitm = firstBox("pitm",in: entries), pitm.first == 0,
                  let base = integer(pitm.dropFirst(4),count: 2),
                  let info = firstBox("iinf",in: entries), info.first == 0,
                  let tone = firstBox("infe",in: info.dropFirst(6),matching: {
                      $0.first == 2 && $0.dropFirst(8).prefix(4).elementsEqual("tmap".utf8)
                  }), let id = integer(tone.dropFirst(4),count: 2), id != base,
                  let refs = firstBox("iref",in: entries), refs.first == 0,
                  let dimg = firstBox("dimg",in: refs.dropFirst(4),matching: { integer($0,count: 2) == id }),
                  dimg.count == 8, integer(dimg.dropFirst(2),count: 2) == 2,
                  integer(dimg.dropFirst(4),count: 2) == base,
                  let gain = integer(dimg.dropFirst(6),count: 2), gain != base, gain != id,
                  firstBox("infe",in: info.dropFirst(6),matching: {
                      $0.first == 2 && integer($0.dropFirst(4),count: 2) == gain &&
                          $0.dropFirst(8).prefix(4).elementsEqual("grid".utf8)
                  }) != nil,
                  let iprp = firstBox("iprp",in: entries), let ipco = firstBox("ipco",in: iprp),
                  let ipma = firstBox("ipma",in: iprp),
                  color(base,code: [],ipco: ipco,ipma: ipma),
                  color(id,code: [0,12,0,16,0,6,128],ipco: ipco,ipma: ipma),
                  color(gain,code: [0,2,0,2,0,2,128],ipco: ipco,ipma: ipma),
                  let iloc = firstBox("iloc",in: entries), let idat = firstBox("idat",in: entries) else { return nil }
            return headroom(id,iloc: iloc,idat: idat)
        }
    }
}
