import Foundation

enum CameraChecks {
    static func run() throws {
        let wide = Bayer(rawValue: 1_650_943_796)
        let ultra = Bayer(rawValue: 1_919_379_252)
        precondition(wide == .bggr && wide?.redSite == 3)
        precondition(ultra == .rggb && ultra?.redSite == 0)
        precondition(FourCC(RearLens.wide.bayer.rawValue).fourCC == "bgg4")
        precondition(FourCC(RearLens.ultraWide.bayer.rawValue).fourCC == "rgg4")
        precondition(Bayer(rawValue: 0x34323066) == nil)
        precondition(PixelSize.gate.headroom == 951_619_584)
        precondition(OutputKind.allCases == [.raw,.heic])
        precondition(ZeroProcessLook.allCases == [.natural,.soft,.chrome])
        var plan = CapturePlan()
        precondition(!plan.high && plan.format == .raw && plan.dimensions == .gate)
        plan.high = true
        plan.constrain()
        precondition(plan.format == .heic && !plan.formats.contains(.raw) && plan.dimensions == .high)
        plan.lens = .ultraWide
        plan.constrain()
        precondition(!plan.high && plan.formats.contains(.raw))
        checkControls()
        checkCrops()
        try checkMetadata()
        print("PASS  Bayer order, capture plans, exposure, focus, WB, crop, native DNG IFDs and GPS")
    }

    private static func checkControls() {
        var c = Controls(ev: 10, shutter: 0, iso: 10_000, kelvin: 10001, tint: -180, focus: 3)
        c.constrain(.wide)
        precondition(c.ev == 3 && c.shutter == 0.000015 && c.iso == 7840 && !c.autoExposure)
        precondition(c.kelvin == 10000 && c.tint == -150 && c.focus == 1)
        c.constrain(.ultraWide)
        precondition(c.iso == 1728 && c.focus == nil)
        c = Controls(ev: -10, shutter: 2, iso: -1, kelvin: 1, tint: 200, focus: -8)
        c.constrain(.wide)
        precondition(c.iso == 35 && c.shutter == 1 && c.ev == -3 && c.focus == 0)
        precondition(c.kelvin == 2500 && c.tint == 150)
        c.iso = 0
        c.kelvin = nil
        c.constrain(.ultraWide)
        precondition(c.iso == 18 && c.tint == 0)
        precondition(Controls.gain(.nan, maximum: 4) == 1 && Controls.gain(-0.5, maximum: 4) == 1)
        precondition(Controls.gain(5, maximum: 4) == 4 && Controls.gain(4, maximum: 3.5) == 3.5)
        precondition(Controls.duration(0.000015) == "1/66667")
        precondition(Controls.duration(1.0 / 4000) == "1/4000" && Controls.duration(0.5) == "1/2")
        precondition(Controls.duration(1) == "1″" && Controls.bias(3.5) == "+3.0")
        precondition(Controls.shutters == Controls.shutters.sorted())
        for lens in RearLens.allCases {
            let stops = Controls.isoStops(lens)
            precondition(stops.first == lens.iso.lowerBound && stops.last == lens.iso.upperBound)
            precondition(stops.allSatisfy { lens.iso.contains($0) } && Set(stops).count == stops.count)
        }
    }

    private static func checkCrops() {
        let expected = [
            Crop(x: 0, y: 0, size: .gate),
            Crop(x: 0, y: 168, size: PixelSize(width: 4032, height: 2688)),
            Crop(x: 0, y: 378, size: PixelSize(width: 4032, height: 2268)),
            Crop(x: 504, y: 0, size: PixelSize(width: 3024, height: 3024))
        ]
        for (ratio, target) in zip(FrameRatio.allCases, expected) {
            precondition(ratio.crop(.gate) == target)
            let large = ratio.crop(.high)
            precondition(large.x == target.x * 2 && large.y == target.y * 2)
            precondition(large.size.width == target.size.width * 2 && large.size.height == target.size.height * 2)
            let portrait = ratio.crop(PixelSize(width: 3024, height: 4032))
            precondition(portrait.x == target.y && portrait.y == target.x)
            precondition(portrait.size.width == target.size.height && portrait.size.height == target.size.width)
        }
    }

    private static func checkMetadata() throws {
        let now = Date(timeIntervalSince1970: 3723)
        guard let location = Position(latitude: -33.875, longitude: -70.5, altitude: -4.25,
                                      accuracy: 6, date: now, now: now) else { preconditionFailure() }
        precondition(location.gps["LatitudeRef"] as? String == "S" && location.gps["LongitudeRef"] as? String == "W")
        precondition(location.gps["AltitudeRef"] as? Int == 1 && location.gps["Altitude"] as? Double == 4.25)
        precondition(location.time == "01:02:03" && location.day == "1970:01:01")
        precondition(Position(latitude: 91, longitude: 0, altitude: nil, accuracy: 3, date: now, now: now) == nil)
        precondition(Position(latitude: 0, longitude: 0, altitude: nil, accuracy: 1, date: now - 16, now: now) == nil)
        for little in [true, false] {
            for nested in [true, false] {
                let original = fixture(little: little, nested: nested)
                for ratio in FrameRatio.allCases {
                    var native = try NativeDNG(original)
                    let shot = Shot(plan: CapturePlan(ratio: ratio), orientation: 6, reading: Reading(),
                                    location: location, date: now)
                    try native.annotate(shot)
                    let result = try NativeDNG(native.data)
                    let crop = ratio.crop(.gate)
                    let origin = try result.tag(50719)
                    let size = try result.tag(50720)
                    let orientation = try result.tag(274)
                    let latitude = try result.gpsTag(2)
                    let longitude = try result.gpsTag(4)
                    let alt = try result.gpsTag(6)
                    precondition(origin == [Double(crop.x), Double(crop.y)])
                    precondition(size == [Double(crop.size.width), Double(crop.size.height)] && orientation == [6])
                    precondition(latitude == [33, 52, 30] && longitude == [70, 30, 0] && alt == [4.25])
                    precondition(native.data[8..<original.count] == original[8...])
                    var clean = result
                    try clean.annotate(Shot(plan: CapturePlan(), orientation: 1, reading: Reading(), location: nil, date: now))
                    let noGPS = try NativeDNG(clean.data).tag(34853)
                    precondition(noGPS.isEmpty)
                }
                for length in 0..<min(original.count, 32) {
                    precondition((try? NativeDNG(Data(original.prefix(length)))) == nil)
                }
            }
        }
    }

    /// A miniature TIFF header with a CFA photometric tag and sentinel strip.
    private static func fixture(little: Bool, nested: Bool) -> Data {
        var bytes = Data(repeating: little ? 73 : 77, count: 2)
        func put(_ n: Int, _ width: Int = 4) {
            for i in 0..<width {
                bytes.append(UInt8(truncatingIfNeeded: n >> (8 * (little ? i : width - 1 - i))))
            }
        }
        func entry(_ key: Int, _ value: Int) {
            put(key, 2); put(4, 2); put(1); put(value)
        }
        put(42, 2); put(8)
        if nested { put(1, 2); entry(330, 26); put(0) }
        put(4, 2)
        entry(256, 4032); entry(257, 3024); entry(262, 32803)
        entry(273, (nested ? 26 : 8) + 54)
        put(0)
        bytes.append(contentsOf: [0x42, 0x11, 0xFF, 0x19])
        return bytes
    }
}
