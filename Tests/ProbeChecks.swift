import Foundation

/// Runs with the macOS Swift compiler on the CI host. No iOS simulator or signing.
@main
enum ProbeChecks {
    static func main() throws {
        precondition(FourCC(0x34323066).fourCC == "420f")
        precondition(FourCC(0x72676762).fourCC == "rggb")
        precondition(FourCC(0x012041FF).fourCC == "\\x01 A\\xFF")
        precondition(PixelSize(width: 4_032, height: 3_024).photoClass == "12MP")
        precondition(PixelSize(width: 5_712, height: 4_284).photoClass == "24MP")
        precondition(PixelSize(width: 8_064, height: 6_048).photoClass == "48MP")
        precondition(PixelSize(width: 3_840, height: 2_160).photoClass == "other")
        precondition(PixelSize(width: 16_384, height: 12_288).pixels == 201_326_592)
        let value = try JSONEncoder().encode(FourCC(0x72676762))
        let dict = try JSONSerialization.jsonObject(with: value) as? [String: Any]
        precondition(dict?["fourCC"] as? String == "rggb")
        checkMotion()
        checkContainers()
        try CameraChecks.run()
        try Phase2VectorTests.run()
        try StabilizationChecks.run()
        print("PASS  FourCC, dimensions, JSON, motion timing and HEIF primary item parsing")
    }

    private static func checkMotion() {
        precondition(MotionReading.magnitude(-3, 4, 0) == 5)
        let stats = NoiseStatistics([1, 2, 3, 4])
        precondition(stats.mean == 2.5 && stats.peak == 4 && stats.p95 == 4)
        precondition(abs(stats.rms - 7.5.squareRoot()) < 1e-10)
        precondition(NoiseStatistics((1...100).map { Double($0) }).p95 == 95)

        var window = MotionWindow()
        precondition(window.rotation == nil)
        window.append(MotionReading(time: 0, rotation: 99, acceleration: 99))
        window.append(MotionReading(time: 0.74, rotation: 99, acceleration: 99))
        window.append(MotionReading(time: 0.75, rotation: .nan, acceleration: 0))
        precondition(window.count == 0)
        for index in 0...300 {
            let time = 0.75 + Double(index) / 100
            window.append(MotionReading(time: time, rotation: 1, acceleration: 2))
            window.append(MotionReading(time: time, rotation: 99, acceleration: 99))
        }
        window.append(MotionReading(time: 4, rotation: 99, acceleration: 99))
        precondition(window.complete && !window.isSparse && window.count == 301)
        precondition(window.elapsed == 3 && window.effectiveHz == 100)
        precondition(window.rotation?.peak == 1 && window.acceleration?.mean == 2)

        var sparse = MotionWindow()
        for time in [0.0, 1.0, 4.0] {
            sparse.append(MotionReading(time: time, rotation: 0, acceleration: 0))
        }
        precondition(sparse.complete && sparse.isSparse && sparse.maxGap == 3)
    }

    private static func checkContainers() {
        func box(_ name: String, _ bytes: [UInt8]) -> [UInt8] {
            [0, 0, 0, UInt8(bytes.count + 8)] + Array(name.utf8) + bytes
        }
        let flags: [UInt8] = [0, 0, 0, 0]
        let tile = box("infe", [2, 0, 0, 0, 0, 1, 0, 0] + Array("hvc1".utf8))
        let grid = box("infe", [2, 0, 0, 0, 0, 2, 0, 0] + Array("grid".utf8))
        let items = box("iinf", flags + [0, 2] + tile + grid)
        let primary = box("pitm", flags + [0, 2])
        let tiled = Data(box("meta", flags + primary + items))
        precondition(HEIFInspector.primaryItemType(tiled) == "grid")
        let single = box("pitm", flags + [0, 1])
        precondition(HEIFInspector.primaryItemType(Data(box("meta", flags + items + single))) == "hvc1")
        for count in 0..<tiled.count {
            precondition(HEIFInspector.primaryItemType(Data(tiled.prefix(count))) == nil)
        }
        let garbage = Data([0, 0, 0, 1] + Array("meta".utf8) + Array(repeating: UInt8.max, count: 8))
        precondition(HEIFInspector.primaryItemType(garbage) == nil)
    }
}
