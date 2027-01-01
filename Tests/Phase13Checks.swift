import CoreVideo
import Foundation
import ImageIO
import Metal
import simd

enum Phase13Checks {
    static func run() throws {
        try ultraWide()
        try highlights()
        try opticsAndNoise()
        try gainMaps()
        print("PASS  Phase 1.3 active SOF3 samples, measured clipping, tone curves and HDR map crops")
    }

    private static func profile(_ bayer: Bayer) throws -> BayerCalibration {
        let wide = bayer == .bggr
        let tags: [Int: [Double]] = [
            258: [14], 33421: [2, 2], 33422: wide ? [2, 1, 1, 0] : [0, 1, 1, 2],
            50714: [528], 50717: [4095], 50730: [wide ? 0 : 3.585],
            50728: wide ? [1.0 / 2.28, 1, 1.0 / 1.88] : [1, 1, 1],
            50964: [0.50, 0.30, 0.1642, 0.20, 0.70, 0.10, 0.02, 0.10, 0.7051]
        ]
        return try BayerCalibration(tags, bayer: bayer, kelvin: 5500)
    }

    /// A 12-bit SOF3 strip prefix. The Huffman codes 00, 01, 10 encode
    /// categories 0, 12 and 10. Predict 2048 -> 0, skip the border, then 542.
    private static func strip(border: Int) throws -> NativeDNG {
        var jpeg: [UInt8] = [255,216, 255,195,0,11,12,11,208,16,128,1,1,17,0,
                             255,196,0,22,0,0,3]
        jpeg += [UInt8](repeating: 0, count: 14)
        jpeg += [0,12,10, 255,218,0,8,1,1,0,1,0,0]
        var bits = "010" + String(2047, radix: 2)
        bits += String(repeating: "00", count: border - 1) + "10" + String(542, radix: 2)
        bits += String(repeating: "00", count: 15)
        while bits.count % 8 != 0 { bits.append("1") }
        while !bits.isEmpty {
            let byte = UInt8(bits.prefix(8), radix: 2)!
            jpeg.append(byte)
            if byte == 255 { jpeg.append(0) }
            bits.removeFirst(8)
        }
        var data = Data([73,73,42,0,8,0,0,0,9,0])
        func put(_ n: Int, _ count: Int = 4) {
            for i in 0..<count { data.append(UInt8(truncatingIfNeeded: n >> (8 * i))) }
        }
        let entries = [(256,4224), (257,3024), (258,12), (259,7), (262,32803),
                       (273,130), (278,3024), (279,jpeg.count)]
        for (tag, value) in entries { put(tag, 2); put(4, 2); put(1); put(value) }
        // Apple leaves NoiseReductionApplied unknown as an unsigned 0/0.
        put(50935,2); put(5,2); put(1); put(122)
        put(0)
        put(0); put(0)
        data.append(contentsOf: jpeg)
        return try NativeDNG(data)
    }

    /// The first tile is fully masked. The second contains pairs of
    /// 12-bit codes 0x21E (542), packed in three bytes each.
    private static func tiledReference() throws -> NativeDNG {
        var data = Data([73,73,42,0,8,0,0,0,9,0])
        func put(_ n: Int, _ count: Int = 4) {
            for i in 0..<count { data.append(UInt8(truncatingIfNeeded: n >> (8 * i))) }
        }
        let entries = [(256, 192), (257, 1), (258, 12), (259, 1), (262, 32803),
                       (322, 96), (323, 1), (324, 122), (325, 130)]
        for (tag, value) in entries {
            put(tag, 2); put(4, 2); put(tag >= 324 ? 2 : 1); put(value)
        }
        put(0)
        put(138); put(282); put(144); put(144)
        data.append(Data(repeating: 0, count: 144))
        for _ in 0..<48 { data.append(contentsOf: [0x21, 0xe2, 0x1e]) }
        return try NativeDNG(data)
    }

    private static func ultraWide() throws {
        let image = PixelSize(width: 4224, height: 3024)
        let layout = try SensorLayout(buffer: image, bytesPerRow: 8448, image: image, area: [0, 96, 3024, 4128])
        precondition(layout.offset == 96 && layout.dngGate.x == 96)
        var words = [UInt16](repeating: 2168, count: image.pixels)
        for y in 0..<3024 {
            for x in 0..<96 {
                words[y * 4224 + x] = 0
                words[y * 4224 + 4128 + x] = 0
            }
        }
        words[160] = 1905
        words[161] = 10214
        words[162] = 8191
        let stats = words.withUnsafeBufferPointer {
            SensorSamples(words: $0.baseAddress! + layout.offset, width: 4032, height: 3024, stride: layout.stride)
        }
        precondition(stats.minimum == 1905 && stats.median == 2168 && stats.maximum == 10214 && stats.usedBits == 0x3fff)
        let dng = try strip(border: 96)
        let noiseReduction = try dng.tag(50935)
        let unknown = try dng.hasUnknownNoiseReduction()
        precondition(noiseReduction.isEmpty && unknown)
        let codes = try dng.referenceCodes(layout: layout, samples: stats)
        precondition(codes == [UInt16](repeating: 542, count: 16))
        let c = try profile(.rggb)
        let scale = try stats.scale(reference: codes, bits: c.bits, white: c.white, bayer: .rggb)
        precondition(scale.factor == 0.25 && scale.source == "active DNG samples")
        for bayer in [Bayer.rggb, .bggr] {
            let fallback = try stats.scale(reference: [], bits: 14, white: 4095, bayer: bayer)
            precondition(fallback.factor == 0.25)
        }
        let v = c.normalized(UInt16(stats.median), site: 0, scale: scale.factor)
        let rgb = c.transform * (SIMD3(repeating: v) * c.gains)
        precondition(rgb.min() > 0.03 && rgb.max() < 0.08 && abs(rgb.y - 0.0471) < 0.001)
        precondition(c.clip == 0.87716 && c.safeClip == 0.82453)
        // Test a dark, already-trimmed buffer with extra masked samples.
        let small = PixelSize(width: 32, height: 1)
        let trimmed = try SensorLayout(buffer: small, bytesPerRow: 64, image: image, area: [0,96,1,128], gate: small)
        let dark = [UInt16](repeating: 0, count: 4) + [UInt16](repeating: 2169, count: 28)
        let sample = dark.withUnsafeBufferPointer {
            SensorSamples(words: $0.baseAddress!, width: 32, height: 1, stride: 32)
        }
        let reference = try strip(border: 100).referenceCodes(layout: trimmed, samples: sample)
        let tileLayout = try SensorLayout(buffer: small, bytesPerRow: 64, image: PixelSize(width: 192, height: 1),
                                          area: [0,96,1,128], gate: small)
        let tiled = try tiledReference().referenceCodes(layout: tileLayout, samples: sample)
        precondition(tiled == codes)
        let inferred = try sample.scale(reference: reference, bits: 12, white: 4095, bayer: .rggb)
        precondition(!trimmed.sameOrigin && sample.prefixX == 4 && inferred.factor == 0.25)
    }

    private static func opticsAndNoise() throws {
        let bytes = Data(base64Encoded: "AAAAAgAAAA4BAwAAAAAAAAAAALAAAAABP/BZROAAAAAAAAAAAAAAAL/S8NEIH5LjAAAAAAAAAAA/71Z4xCOBZQAAAAAAAAAAv/LaSiIZmeYAAAAAAAAAAD/pYYnmAciLAAAAAAAAAAC/qhgIE/sv+QAAAAAAAAAAv8+Z+CdtNBsAAAAAAAAAAD+4FRINjQTTAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAP/AAAAAAAAA/4AAAAAAAAD/gAAAAAAAAAAAAAQAAAAMBAwAAAAAAAAAAADhAC3+tYAAAAL//KDdgAAAAQCKXjSAAAADAM49i4AAAAEArP7mAAAAAP9/rz+uCcvY/4BMl17VGDg==")!
        var optics = OpticalParams()
        try optics.parse(bytes)
        precondition(optics.k3.w == 1 && optics.warp == SIMD4(0.5,0.5,0,1))
        precondition(abs(optics.radial.x-3.4373424) < 0.00001 && optics.vignette.w == 1)
        for length in [1,4,175,194,267] {
            var broken = OpticalParams()
            precondition((try? broken.parse(Data(bytes.prefix(length)))) == nil)
        }
        // Independent seeded pairs with known S and O on every CFA phase.
        var state: UInt64 = 13
        func uniform() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double(state >> 32)/4294967296.0
        }
        let slope = 0.00012, floor = 0.000001
        var points = [PhotonTransfer]()
        for signal in [0.025,0.045,0.08,0.13,0.20,0.30,0.42,0.54] {
            let amplitude = sqrt(3*(slope*signal+floor))
            let a = (0..<16384).map { _ in signal + amplitude*(2*uniform()-1) }
            let b = (0..<16384).map { _ in signal + amplitude*(2*uniform()-1) }
            let sample = PhotonTransfer(a,b,phase: 1,dark: false)
            points.append(sample)
            let repeated = a.indices.map { a[$0/8*8] }
            let correlated = PhotonTransfer(repeated,b,phase: 1,dark: false)
            precondition(abs(correlated.rhoX) > 0.05 && !correlated.valid(clip: 0.83354))
        }
        let fit = PhotonTransfer.fit(points,floor: floor)!
        precondition(abs(fit/slope-1) < 0.04)
    }

    private static func highlights() throws {
        let c = try profile(.bggr)
        precondition(c.clip == 0.83354 && c.safeClip == 0.78353 && simd_length(c.gains - SIMD3(2.28, 1, 1.88)) < 0.0001)
        precondition(CapturePlan().look == .natural && !CapturePlan().rendersBayer)
        let d65 = BayerCalibration.mired(SIMD3(0.950456,1,1.089058))!
        precondition(abs(1e6/d65-6504) < 10)
        let neutral = c.transform * (c.neutral*c.gains)
        precondition(simd_length(neutral-SIMD3(repeating: 1)) < 0.002)
        for look in ZeroProcessLook.allCases {
            guard let device = MTLCreateSystemDefaultDevice() else { continue }
            let size = PixelSize(width: 256, height: 8)
            let layout = try SensorLayout(buffer: size, bytesPerRow: 512, image: size, area: [], gate: size)
            var storage = [UInt16](repeating: 3578 * 4, count: size.pixels)
            try Phase12Checks.shaders(device, c, layout, storage, scale: 0.25, look: look)
            // Only green clips. Preserve distinct red and blue measurements.
            for i in storage.indices {
                let green = (i % 2) != ((i / size.width) % 2)
                storage[i] = green ? 3578 * 4 : 1900 * 4
            }
            try Phase12Checks.shaders(device, c, layout, storage, scale: 0.25, look: look)
            for i in storage.indices { storage[i] = i % size.width < size.width / 2 ? 528 * 4 : 3578 * 4 }
            try Phase12Checks.shaders(device, c, layout, storage, edge: true, scale: 0.25, look: look)
            for i in storage.indices { storage[i] = UInt16(4 * (3268 + (i % 256 / 8) * 10)) }
            try Phase12Checks.shaders(device, c, layout, storage, scale: 0.25, look: look, ramp: true)
        }
    }

    private static func gainMaps() throws {
        for format in OutputKind.allCases {
            let isp = CapturePlan(high: true, format: format, edr: true)
            precondition(!isp.rendersBayer && isp.usesISPGainMap == (format == .heic))
            let standard = CapturePlan(format: format)
            precondition(standard.rendersBayer == (format != .raw) && !standard.usesISPGainMap)
        }
        precondition(!CapturePlan(high: true,format: .heic).usesISPGainMap)
        let padded = Data((0..<568).map { UInt8(truncatingIfNeeded: $0) })
        let layout: [String: Any] = [kCGImagePropertyWidth as String: 24, kCGImagePropertyHeight as String: 18,
            kCGImagePropertyBytesPerRow as String: 32, kCGImagePropertyPixelFormat as String: kCVPixelFormatType_OneComponent8]
        let dataKey = kCGImageAuxiliaryDataInfoData as String
        for type in [kCGImageAuxiliaryDataTypeHDRGainMap, kCGImageAuxiliaryDataTypeISOGainMap] {
            let map = GainMap(type: type, info: [dataKey: padded, kCGImageAuxiliaryDataInfoDataDescription as String: layout])
            for ratio in FrameRatio.allCases {
                let crop = ratio.crop(.high)
                let half = try crop.projected(from: .high, onto: .gate)
                precondition(half == ratio.crop(.gate))
                let result = try map.cropped(crop, from: .high, orientation: 6)
                guard let bytes = result.info[dataKey] as? Data else { preconditionFailure() }
                switch ratio {
                case .gate: precondition(bytes == padded)
                case .classic: precondition(bytes.count == 24 * 16 && bytes[0] == 32 && bytes[24] == 64)
                case .cinema: precondition(bytes.count == 24 * 14 && bytes[0] == 64 && bytes[24] == 96)
                case .square: precondition(bytes.count == 18 * 18 && bytes[0] == 3 && bytes[18] == 35)
                }
            }
        }
    }
}
