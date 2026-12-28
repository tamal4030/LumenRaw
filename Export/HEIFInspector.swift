import Foundation

/// Inspect only the primary HEIF item in our synthetic test output. A thumbnail
/// or an auxiliary grid must not be confused with the main image. Unknown box
/// versions and truncated input produce nil instead of a guessed layout.
enum HEIFInspector {
    private static func integer(_ bytes: ArraySlice<UInt8>, count: Int) -> Int? {
        guard bytes.count >= count else { return nil }
        return Int(exactly: bytes.prefix(count).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) })
    }

    private static func firstBox(
        _ type: String, in bytes: ArraySlice<UInt8>, matching: (ArraySlice<UInt8>) -> Bool = { _ in true }
    ) -> ArraySlice<UInt8>? {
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
        let bytes = Array(data)[...]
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
}
