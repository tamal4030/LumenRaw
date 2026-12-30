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

    static let tags = [
        256: "width", 257: "height", 258: "BitsPerSample", 259: "compression",
        33421: "CFARepeatPatternDim", 33422: "CFAPattern", 50710: "CFAPlaneColor",
        50713: "BlackLevelRepeatDim", 50714: "BlackLevel", 50717: "WhiteLevel",
        50721: "ColorMatrix1", 50722: "ColorMatrix2", 50723: "CameraCalibration1",
        50724: "CameraCalibration2", 50727: "AnalogBalance", 50728: "AsShotNeutral",
        50730: "BaselineExposure", 50778: "Illuminant1", 50779: "Illuminant2",
        50829: "ActiveArea", 50964: "ForwardMatrix1", 50965: "ForwardMatrix2"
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
            case 17: 2856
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
        transform = mapping * Float(exp2(baseline))
        metadata = Self.describe(tags) + " path=\(path) mix=\(mix) WB=\(gains) redSite=\(red)"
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

/// CPU reference for a flat Bayer patch. Keep the transfer-independent shoulder
/// in sync with Demosaic.metal. Input is black-subtracted sensor RGB, before WB.
extension BayerCalibration {
    func constants(crop: Crop, scale: Float, look: ZeroProcessLook, iso: Double = 100) -> Calibration {
        Calibration(black: black, reciprocalRange: SIMD4<Float>(repeating: 1) / (SIMD4(repeating: white) - black),
                    gains: SIMD4(gains, scale), transform: transform,
                    geometry: SIMD4(UInt32(crop.x), UInt32(crop.y), UInt32(redSite), look == .natural ? 1 : 0),
                    limits: SIMD4(safeClip, clip, 2.5 * Self.readNoise(iso), white == 4095 ? clip : 1))
    }

    // Conservative fallback until a measured read-noise intercept is available.
    static func readNoise(_ iso: Double) -> Float {
        Float(min(0.012, 0.00075 * sqrt(max(1, iso / 100))))
    }

    static func smooth(_ a: Float, _ b: Float, _ x: Float) -> Float {
        let t = min(1, max(0, (x-a)/(b-a)))
        return t*t*(3-2*t)
    }

    static func shoulder(_ y: Float, knee: Float) -> Float {
        guard y > knee else { return y }
        let room: Float = 1 - knee
        let x = min(y, 2.20) - knee
        return knee + room*x/(room + (1-room/(2.20-knee))*x)
    }

    static func naturalY(_ y: Float, toe: Float) -> Float {
        let gain: Float = 0.64 + 0.36*smooth(0, min(0.015,max(0.010,4*toe)), y)
            + 0.32*smooth(0.015,0.06,y)*(1-smooth(0.28,0.65,y))
        if y <= 0.65 { return y*gain }
        return shoulder(y, knee: 0.65)
    }

    func renderPatch(_ raw: SIMD3<Float>, look: ZeroProcessLook = .flat) -> SIMD3<Float> {
        let rgb = transform * (raw * gains)
        let light = simd_dot(rgb, SIMD3(0.2289746,0.6917385,0.0792869))
        let sensor = Self.smooth(0.76*safeClip,0.99*safeClip,raw.max())
        var keep = (1-0.99*sensor)*(1-Self.smooth(safeClip,clip,raw.max()))
        keep *= 1-Self.smooth(0.54,0.91,light)
        keep *= 1-Self.smooth(0.82,1.32,rgb.max())
        let neutral = SIMD3(repeating: light)
        let linear = (neutral+(rgb-neutral)*keep) / (white == 4095 ? clip : 1)
        let y = simd_dot(linear, SIMD3(0.2289746,0.6917385,0.0792869))
        guard y > 0 else { return .zero }
        let natural = look == .natural
        let mapped = natural ? Self.naturalY(y, toe: 2.5*Self.readNoise(100)) : Self.shoulder(y, knee: 0.78)
        if mapped >= 1 { return SIMD3(repeating: 1) }
        let saturation = (linear.max()-linear.min()) / max(linear.max(),1e-7)
        let vibrance: Float = natural ? 1 + 0.22*max(0,1-saturation) : 1
        let fade = Self.smooth(0,0.015,y)*(1-Self.smooth(0.56,0.93,y))
        let chroma = (linear-SIMD3(repeating: y)) * (fade*vibrance*mapped/y)
        let extent = max(chroma.max()/(1-mapped),-chroma.min()/mapped)
        let scale: Float = extent > 0.8 ? (1-0.04/(extent-0.6))/extent : 1
        return SIMD3(repeating: mapped) + chroma*scale
    }
}

/// Keep field order and 16-byte alignment in sync with Demosaic.metal.
struct Calibration {
    let black: SIMD4<Float>
    let reciprocalRange: SIMD4<Float>
    let gains: SIMD4<Float>
    let transform: simd_float3x3
    let geometry: SIMD4<UInt32>
    let limits: SIMD4<Float>
}
