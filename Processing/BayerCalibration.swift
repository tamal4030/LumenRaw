import Foundation
import simd

/// All code values in this profile are in DNG units. Never infer the sensor
/// white level from the brightest pixel, or assume the container is full scale.
struct BayerCalibration {
    let black: SIMD4<Float>
    let white: Float
    let safeClip: Float
    let clip: Float
    let neutral: SIMD3<Float>
    let gains: SIMD3<Float>
    let transform: simd_float3x3
    let redSite: Int
    let bits: Int
    let metadata: String
    var optics = OpticalParams()

    static let tags = [
        256: "width", 257: "height", 258: "BitsPerSample", 259: "compression",
        33421: "CFARepeatPatternDim", 33422: "CFAPattern", 50710: "CFAPlaneColor",
        50713: "BlackLevelRepeatDim", 50714: "BlackLevel", 50717: "WhiteLevel",
        50721: "ColorMatrix1", 50722: "ColorMatrix2", 50723: "CameraCalibration1",
        50724: "CameraCalibration2", 50727: "AnalogBalance", 50728: "AsShotNeutral",
        50730: "BaselineExposure", 50778: "Illuminant1", 50779: "Illuminant2",
        50829: "ActiveArea", 50964: "ForwardMatrix1", 50965: "ForwardMatrix2", 51041: "NoiseProfile"
    ]

    init(dng: NativeDNG, bayer: Bayer, kelvin: Double, layout: SensorLayout) throws {
        var values: [Int: [Double]] = [:]
        for key in Self.tags.keys { values[key] = try dng.tag(key) }
        if try dng.tag(50931) != dng.tag(50932) {
            // Calibration signatures refer to different reference cameras.
            values[50723] = []
            values[50724] = []
        }
        try self.init(values, bayer: bayer, kelvin: kelvin, layout: layout)
        try optics.parse(dng.opcodeBytes(51022))
    }

    init(_ tags: [Int: [Double]], bayer: Bayer, kelvin: Double, layout: SensorLayout? = nil) throws {
        func tag(_ id: Int) -> [Double] { tags[id] ?? [] }
        let invalid = CameraFailure("Invalid per-frame DNG calibration.")
        guard let depth = tag(258).first.flatMap(Int.init(exactly:)), (1...16).contains(depth),
              let saturation = tag(50717).first, saturation > 0, saturation <= 65535,
              tag(50717).count == 1, tag(33421) == [2, 2],
              tag(50710).isEmpty || tag(50710) == [0, 1, 2] else { throw invalid }
        bits = depth
        white = Float(saturation)
        let phase = layout?.phase ?? 0
        let cfa = tag(33422)
        guard cfa.count == 4, let activeRed = cfa.firstIndex(of: 0),
              cfa[activeRed ^ 3] == 2, cfa[activeRed ^ 1] == 1, cfa[activeRed ^ 2] == 1 else {
            throw CameraFailure("Invalid Bayer CFAPattern.")
        }
        let red = activeRed ^ phase
        // FourCC may describe the storage origin or the already-active mosaic.
        guard red ^ (layout?.bufferPhase ?? 0) == bayer.redSite || activeRed == bayer.redSite else {
            throw CameraFailure("DNG CFAPattern disagrees with the Bayer buffer.")
        }
        redSite = red
        let levels = tag(50714).map { Float($0) }
        let repeatSize = tag(50713)
        guard levels.count == 1 || levels.count == 4,
              repeatSize.isEmpty || repeatSize == (levels.count == 1 ? [1, 1] : [2, 2]),
              levels.allSatisfy({ $0 >= 0 && $0 < Float(saturation) }) else { throw invalid }
        let site = (0..<4).map { levels[($0 ^ phase) % levels.count] }
        black = SIMD4(site[0], site[1], site[2], site[3])
        // Measured ceilings are already in black-subtracted linear units.
        clip = saturation == 4095 ? (bayer == .bggr ? 0.83354 : 0.87716) : 0.96
        safeClip = saturation == 4095 ? (bayer == .bggr ? 0.78353 : 0.82453) : 0.895
        let shot = tag(50728).map { Float($0) }
        guard shot.count == 3, shot.allSatisfy({ $0.isFinite && $0 > 0 }) else { throw invalid }
        let n = SIMD3(shot[0], shot[1], shot[2]) / shot[1]
        neutral = n
        let inverse = SIMD3<Float>(repeating: 1) / n
        gains = inverse / inverse.min()
        guard gains.min() > 0, gains.max() <= 64 else { throw invalid }

        func temperature(_ id: Int) -> Double? {
            switch tag(id).first {
            case 1, 4, 9: 5500
            case 2, 14: 4150
            case 3, 17: 2856
            case 10: 6500
            case 11: 7500
            case 12: 6400
            case 13: 5000
            case 15: 3450
            case 24: 3200
            case 18: 4874
            case 19: 6774
            case 20: 5503
            case 21: 6504
            case 22: 7504
            case 23: 5003
            default: nil
            }
        }
        var mix: Float = 0
        if let a = temperature(50778), let b = temperature(50779), a != b {
            mix = Float(((1 / kelvin - 1 / a) / (1 / b - 1 / a)).bounded(0...1))
        }
        func matrix(_ id: Int) throws -> simd_float3x3? {
            let v = tag(id).map { Float($0) }
            if v.isEmpty { return nil }
            guard v.count == 9, v.allSatisfy(\.isFinite) else { throw invalid }
            // DNG rows become SIMD columns exactly once, here.
            return simd_float3x3(rows: [SIMD3(v[0], v[1], v[2]), SIMD3(v[3], v[4], v[5]), SIMD3(v[6], v[7], v[8])])
        }
        func pair(_ id: Int) throws -> simd_float3x3? {
            let first = try matrix(id), second = try matrix(id + 1)
            if let first, let second { return first * (1 - mix) + second * mix }
            return first ?? second
        }
        let balance = tag(50727).map { Float($0) }
        guard balance.isEmpty || (balance.count == 3 && balance.allSatisfy { $0 > 0 }) else { throw invalid }
        let ab = balance.isEmpty ? SIMD3<Float>(repeating: 1) : SIMD3(balance[0], balance[1], balance[2])
        // DNG section 6. Interpolate CC and CM separately at each iterate.
        // Start at D50 and use the external temperature only on failure.
        if let a = temperature(50778), let b = temperature(50779), a != b,
           let first = try matrix(50721), let second = try matrix(50722) {
            let fallback = mix
            let left = try matrix(50723) ?? matrix_identity_float3x3
            let right = try matrix(50724) ?? matrix_identity_float3x3
            var m = 1_000_000.0/5003
            for pass in 0..<30 {
                mix = Float(((m-1e6/a)/(1e6/b-1e6/a)).bounded(0...1))
                let cc = left*(1-mix) + right*mix
                let cm = first*(1-mix) + second*mix
                let system = simd_float3x3(diagonal: ab) * cc * cm
                guard abs(system.determinant) > 1e-7,
                      let next = Self.mired(system.inverse * n) else { mix = fallback; break }
                if abs(next-m) < 0.001 { break }
                m = next
                if pass == 29 { mix = fallback }
            }
        }
        let calibration = try pair(50723) ?? matrix_identity_float3x3
        let individual = simd_float3x3(diagonal: ab) * calibration
        guard abs(individual.determinant) > 1e-7 else { throw invalid }
        let toXYZ: simd_float3x3
        let path: String
        if let forward = try pair(50964) {
            // ForwardMatrix expects white-balanced reference-camera data.
            let referenceNeutral = individual.inverse * n
            guard referenceNeutral.min() > 0, abs(forward.determinant) > 1e-7 else { throw invalid }
            let wb = simd_float3x3(diagonal: SIMD3<Float>(repeating: 1) / referenceNeutral)
            toXYZ = forward * wb * individual.inverse * simd_float3x3(diagonal: n)
            path = "ForwardMatrix"
        } else {
            guard let color = try pair(50721) else { throw invalid }
            let xyzToCamera = individual * color
            guard abs(xyzToCamera.determinant) > 1e-7 else { throw invalid }
            // The mosaic was balanced before interpolation. Undo only that
            // diagonal when applying the inverse XYZ-to-camera matrix.
            toXYZ = xyzToCamera.inverse * simd_float3x3(diagonal: n)
            path = "inverse ColorMatrix"
        }
        let bradford = simd_float3x3(rows: [
            SIMD3(0.8951, 0.2664, -0.1614), SIMD3(-0.7502, 1.7135, 0.0367), SIMD3(0.0389, -0.0685, 1.0296)
        ])
        let unit = SIMD3<Float>(repeating: 1)
        let cone = bradford * (toXYZ * unit)
        guard cone.min() > 0 else { throw invalid }
        let ratio = (bradford * SIMD3<Float>(0.950456, 1, 1.089058)) / cone
        let adapt = bradford.inverse * simd_float3x3(diagonal: ratio) * bradford
        let p3 = simd_float3x3(rows: [
            SIMD3(2.493497, -0.931384, -0.402711), SIMD3(-0.829489, 1.762664, 0.023625),
            SIMD3(0.035846, -0.076172, 0.956885)
        ])
        let baseline = tag(50730).first ?? 0
        guard (-8...8).contains(baseline) else { throw invalid }
        let mapping = p3 * adapt * toXYZ
        let check = mapping * unit
        guard simd_length(check - unit) < 0.002 else { throw invalid }
        transform = mapping * (Float(exp2(baseline)) / n.max())
        metadata = Self.describe(tags) + " path=\(path) mix=\(mix) WB=\(gains) redSite=\(red)"
        let noise = tag(51041)
        if noise.count == 2 || noise.count == 6 {
            let i = noise.count == 6 ? 2 : 0
            if (0...1).contains(noise[i]), (0...1).contains(noise[i+1]) {
                optics.noise.x = Float(noise[i])
                optics.noise.y = Float(noise[i+1])
            }
        }
    }

    static func describe(_ tags: [Int: [Double]]) -> String {
        Self.tags.keys.sorted().map { id in
            "\(Self.tags[id] ?? "")=\(tags[id] ?? [])"
        }.joined(separator: " ")
    }

    func normalized(_ word: UInt16, site: Int, scale: Float) -> Float {
        (Float(word) * scale - black[site]) / (white - black[site])
    }
}

// Robertson isotemperature lines in CIE 1960 UCS. Distances are signed
// perpendicular distances, interpolated in reciprocal megakelvin.
extension BayerCalibration {
    static func mired(_ xyz: SIMD3<Float>) -> Double? {
        let q = SIMD3<Double>(xyz)
        let d = q.x + 15*q.y + 3*q.z
        guard d.isFinite, d > 0 else { return nil }
        let u = 4*q.x/d, v = 6*q.y/d
        let locus: [(Double,Double,Double,Double)] = [
            (0,0.18006,0.26352,-0.24341),(10,0.18066,0.26589,-0.25479),
            (20,0.18133,0.26846,-0.26876),(30,0.18208,0.27119,-0.28539),
            (40,0.18293,0.27407,-0.30470),(50,0.18388,0.27709,-0.32675),
            (60,0.18494,0.28021,-0.35156),(70,0.18611,0.28342,-0.37915),
            (80,0.18740,0.28668,-0.40955),(90,0.18880,0.28997,-0.44278),
            (100,0.19032,0.29326,-0.47888),(125,0.19462,0.30141,-0.58204),
            (150,0.19962,0.30921,-0.70471),(175,0.20525,0.31647,-0.84901),
            (200,0.21142,0.32312,-1.0182),(225,0.21807,0.32909,-1.2168),
            (250,0.22511,0.33439,-1.4512),(275,0.23247,0.33904,-1.7298),
            (300,0.24010,0.34308,-2.0637),(325,0.24792,0.34655,-2.4681),
            (350,0.25591,0.34951,-2.9641),(375,0.26400,0.35200,-3.5814),
            (400,0.27218,0.35407,-4.3633),(425,0.28039,0.35577,-5.3762),
            (450,0.28863,0.35714,-6.7262),(475,0.29685,0.35823,-8.5955),
            (500,0.30505,0.35907,-11.324),(525,0.31320,0.35968,-15.628),
            (550,0.32129,0.36011,-23.325),(575,0.32931,0.36038,-40.770),
            (600,0.33724,0.36051,-116.45)
        ]
        var last = 0.0, previous = 0.0
        for (m,x,y,t) in locus {
            let dist = (v-y-t*(u-x))/hypot(1,t)
            if dist <= 0 { return m == 0 ? 0 : previous + (m-previous)*last/(last-dist) }
            previous = m
            last = dist
        }
        return 600
    }

    // Follow the same four-neighbor crossover as greenAt. Return to the
    // separately calibrated high-ISO branch before its existing ramp.
    static func stillMatch(iso: Double, crossover: Float) -> Float {
        min(1,1.5*crossover)*(1-smooth(800,1600,Float(iso)))
    }

    func constants(crop: Crop, scale: Float, look: ZeroProcessLook, iso: Double = 100) -> Calibration {
        var o = optics
        let rn = Self.readNoise(iso)
        if o.noise.x <= 0 { o.noise.x = rn*0.1 }
        if o.noise.y <= 0 { o.noise.y = rn*rn }
        o.noise.z = Self.smooth(0,1,Float(log2(max(1,iso)/400)))
        // Keep the measured 0.5x and lower-ISO paths unchanged. Bridge
        // to equal-variance sampling over the final third-stop before ISO 2000.
        o.noise.w = redSite == 3 ? Self.smooth(1600,2000,Float(iso)) : 0
        o.tangent.w = 1 - 0.5*Self.smooth(0,3,Float(log2(max(1,iso)/200)))
        return Calibration(black: black, reciprocalRange: SIMD4<Float>(repeating: 1) / (SIMD4(repeating: white) - black),
            gains: SIMD4(gains, scale), transform: transform,
            geometry: SIMD4(UInt32(crop.x),UInt32(crop.y),UInt32(redSite),look.index),
            limits: SIMD4(safeClip,clip,2.5*rn,white == 4095 ? clip : 1), optics: o)
    }

    static func readNoise(_ iso: Double) -> Float {
        Float(min(0.012, 0.00075 * sqrt(max(1, iso / 100))))
    }

    static func smooth(_ a: Float, _ b: Float, _ x: Float) -> Float {
        let t = min(1, max(0, (x-a)/(b-a)))
        return t*t*(3-2*t)
    }
}

// Nine float4 lanes, identical to Metal. Coordinates are relative to the
// already isolated active gate, never to the masked Ultra Wide margins.
struct OpticalParams {
    var k0 = SIMD4<Float>.zero, k1 = SIMD4<Float>.zero
    var k2 = SIMD4<Float>.zero, k3 = SIMD4<Float>.zero
    var warp = SIMD4<Float>.zero, tangent = SIMD4<Float>.zero
    var radial = SIMD4<Float>.zero, vignette = SIMD4<Float>.zero
    var noise = SIMD4<Float>.zero

    mutating func parse(_ data: Data) throws {
        guard !data.isEmpty else { return }
        let error = CameraFailure("Invalid or unsupported DNG lens correction.")
        var pos = 0
        func word() throws -> Int {
            guard pos <= data.count-4 else { throw error }
            defer { pos += 4 }
            return Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: pos,as: UInt32.self).bigEndian })
        }
        func real() throws -> Float {
            guard pos <= data.count-8 else { throw error }
            defer { pos += 8 }
            let bits = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: pos,as: UInt64.self).bigEndian }
            let v = Float(Double(bitPattern: bits))
            guard abs(v) <= 10000 else { throw error }
            return v
        }
        func four() throws -> SIMD4<Float> { try SIMD4(real(),real(),real(),real()) }
        let count = try word()
        guard count <= 1024 else { throw error }
        for _ in 0..<count {
            let id = try word()
            _ = try word() // Apple's id 14 carries version 1.3
            let flags = try word(), bytes = try word()
            guard bytes <= data.count-pos else { throw error }
            switch id {
            case 14:
                guard bytes == 176, tangent.z == 0, vignette.w == 0, try word() == 1 else { throw error }
                k0 = try four()
                k1 = try four()
                k2 = try four()
                k3 = try SIMD4(real(),real(),real(),0)
                tangent = try SIMD4(real(),real(),1,1)
                let limits = try four()
                warp = SIMD4(limits.z,limits.w,limits.x,limits.y)
                let reciprocal = try word()
                guard reciprocal <= 1, warp.z >= 0, warp.z <= warp.w, warp.w <= 1,
                      (0...1).contains(warp.x), (0...1).contains(warp.y) else { throw error }
                k3.w = Float(reciprocal)
            case 3:
                guard bytes == 56, vignette.w == 0 else { throw error }
                radial = try four()
                vignette = try SIMD4(real(),real(),real(),1)
                guard (0...1).contains(vignette.y), (0...1).contains(vignette.z) else { throw error }
            default:
                guard flags & 1 != 0 else { throw error }
                pos += bytes
            }
        }
        guard pos == data.count else { throw error }
    }
}

struct Calibration {
    let black: SIMD4<Float>
    let reciprocalRange: SIMD4<Float>
    let gains: SIMD4<Float>
    let transform: simd_float3x3
    let geometry: SIMD4<UInt32>
    let limits: SIMD4<Float>
    var optics = OpticalParams()

    // Only demosaicBayer reads this bit. Keep the look index supplied to
    // the tone pass and the shared 272-byte calibration layout unchanged.
    func forDemosaic(wideStill: Bool) -> Self {
        guard wideStill else { return self }
        var flags = geometry
        flags.w |= 1 << 31
        return Self(black: black, reciprocalRange: reciprocalRange, gains: gains,
                    transform: transform, geometry: flags, limits: limits, optics: optics)
    }
}
