import Foundation
import simd

/// All code values in this profile are in DNG units. Never infer the sensor
/// white level from the brightest pixel, or assume the container is full scale.
struct BayerCalibration {
    let black: SIMD4<Float>
    let white: Float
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

    init(dng: NativeDNG, bayer: Bayer, kelvin: Double) throws {
        var values: [Int: [Double]] = [:]
        for key in Self.tags.keys { values[key] = try dng.tag(key) }
        if try dng.tag(50931) != dng.tag(50932) {
            // Calibration signatures refer to different reference cameras.
            values[50723] = []
            values[50724] = []
        }
        try self.init(values, bayer: bayer, kelvin: kelvin)
    }

    init(_ tags: [Int: [Double]], bayer: Bayer, kelvin: Double) throws {
        func tag(_ id: Int) -> [Double] { tags[id] ?? [] }
        let invalid = CameraFailure("Invalid per-frame DNG calibration.")
        guard let depth = tag(258).first.flatMap(Int.init(exactly:)), (1...16).contains(depth),
              let saturation = tag(50717).first, saturation > 0, saturation <= 65535,
              tag(50717).count == 1, tag(33421) == [2, 2],
              tag(50710).isEmpty || tag(50710) == [0, 1, 2] else { throw invalid }
        bits = depth
        white = Float(saturation)
        let area = tag(50829)
        var phase = 0
        if !area.isEmpty {
            guard area.count == 4, let y = Int(exactly: area[0]), let x = Int(exactly: area[1]),
                  x >= 0, y >= 0 else { throw invalid }
            // DNG pattern and repeat blocks start at ActiveArea. A buffer
            // already trimmed to ActiveArea has that origin at (0,0).
            if tag(256).first == Double(PixelSize.gate.width) && tag(257).first == Double(PixelSize.gate.height) {
                phase = (x & 1) | ((y & 1) << 1)
            }
        }
        let cfa = tag(33422)
        let red = bayer.redSite
        guard cfa.count == 4, cfa[phase ^ red] == 0, cfa[phase ^ red ^ 3] == 2,
              cfa[phase ^ 1] == 1, cfa[phase ^ 2] == 1 else {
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
        let shot = tag(50728).map { Float($0) }
        guard shot.count == 3, shot.allSatisfy({ $0.isFinite && $0 > 0 }) else { throw invalid }
        let n = SIMD3(shot[0], shot[1], shot[2]) / shot[1]
        neutral = n
        gains = SIMD3<Float>(repeating: 1) / n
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
        max(0, (Float(word) * scale - black[site]) / (white - black[site]))
    }
}
