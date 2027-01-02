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
        checkReadout(shift: 0)
        checkReadout(shift: 24)
        checkDarkMask()
        checkContainers()
        try CameraChecks.run()
        try Phase2VectorTests.run()
        try StabilizationChecks.run()
        print("PASS  FourCC, dimensions, JSON, motion timing and HEIF primary item parsing")
    }

    private static func checkDarkMask() {
        var a = [Double](repeating: 0,count: 128*128)
        var b = a
        for i in 0..<4096 {
            let site = i/64*256 + 2*(i%64)
            let value = i < 2593 ? 0.0 : (i % 2 == 0 ? -0.001 : 0.001)
            let noise = i % 2 == 0 ? -0.0002 : 0.0002
            a[site] = value+noise
            b[site] = value-noise
        }
        let bad = PhotonTransfer(a,b,phase: 0,dark: true)
        precondition(bad.n == 2593 && bad.darkFailures == ["n"])
        precondition(bad.minimum < 0 && bad.maximum > 0 && bad.mad == 0 && bad.median == 0)
        precondition(bad.cutoff == 2.0/3567.0 && bad.rejectedLow+bad.rejectedHigh == 1503)
        for i in 2593..<4096 {
            let site = i/64*256 + 2*(i%64)
            let mean = (i % 2 == 0 ? -1.0 : 1.0)/3567.0
            a[site] = mean+0.0002
            b[site] = mean-0.0002
        }
        let dark = PhotonTransfer(a,b,phase: 0,dark: true)
        precondition(dark.mad == 0 && dark.n == 4096 && dark.darkFailures.isEmpty)
        precondition(dark.variance > 0 && dark.variance.isFinite)
        a[0] = .nan
        let invalid = PhotonTransfer(a,b,phase: 0,dark: true)
        precondition(invalid.invalid == 1 && invalid.darkFailures.contains("nonfinite"))
    }

    private static func checkReadout(shift: Double) {
        // A plumb chart under yaw. Rotate the phone through 180 degrees
        // and reverse the sensor motion without changing the sensor axes.
        for lens in RearLens.allCases {
            let focal = lens == .wide ? 2980.0 : 1485.0
            for sign in [-1.0,1.0] {
                let delay = sign*0.072
                func principal(_ time: Double) -> Double {
                    2016 + shift*sin(8*time)
                }
                func x(_ time: Double) -> Double {
                    principal(time) + focal*tan(sign*0.12*sin(5*time))
                }
                var points = [ReadoutTrace.Point]()
                for i in 0..<210 {
                    let t = Double(i)/30
                    let speed = (x(t+1.0/30)-x(t-1.0/30))*15
                    points.append(.init(t: t,x: x(t),skew: 2+speed*0.012,fx: focal,fy: focal,
                                        cx: principal(t),cy: 1512,height: 3024,track: 0,sign: 1,liveK: true))
                }
                func sweep(_ offset: Double, flip: Bool = false, gap: Bool = false) -> [String:String] {
                    var samples = [LrawGyroSample]()
                    for i in -30...730 {
                        if gap && (310...330).contains(i) { continue }
                        var s = LrawGyroSample()
                        s.timestampHostSec = Double(i)/100
                        s.gx = Float(sign)
                        let rate = 0.6*cos(5*(s.timestampHostSec-offset-0.002))
                        s.rx = (flip ? -sign : sign)*rate
                        samples.append(s)
                    }
                    let trace = ReadoutTrace(ultra: lens == .ultraWide,edges: points,rates: samples)
                    var row = trace.fit(lens,shutter: 0.004,save: false)
                    row["continuousPreview"] = "true"
                    row["dropped"] = "0"
                    row["outOfBuffers"] = "0"
                    return row
                }
                var row = sweep(delay)
                precondition(ReadoutTrace.accepted(row))
                let bytes = Data(base64Encoded: row["sweepF64LE"] ?? "")
                precondition(bytes?.count == 8*(5+210*11+761*7+201*2))
                precondition(abs(Double(row["ptsOffset_s"]!)! - delay) < 0.0011)
                precondition(abs(Double(row["T_ro_s"]!)! - 0.012) < 1e-7)
                precondition(Double(row["gyroResidualPxPer30HzFrame"]!)! < 0.1)
                row["continuousPreview"] = "false"
                precondition(!ReadoutTrace.accepted(row))
                precondition(!ReadoutTrace.accepted(sweep(delay,flip: true)))
                precondition(!ReadoutTrace.accepted(sweep(delay,gap: true)))
                precondition(sweep(sign*0.120)["offsetAtLimit"] == "true")
            }
        }
        precondition(!ReadoutTrace.accepted(["continuousPreview":"true"]))
        for iso in [32.0,100,125,400,1600,2000,8000] {
            let crossover: Float = iso < 800 ? 0 : 1
            precondition(BayerCalibration.stillMatch(iso: iso,crossover: crossover) == 0)
        }
        precondition(BayerCalibration.stillMatch(iso: 640,crossover: 0.76) == 1)
        precondition(BayerCalibration.stillMatch(iso: 800,crossover: 1) == 1)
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
            let size = bytes.count + 8
            let header: [UInt8] = [0, 0, UInt8(size >> 8), UInt8(truncatingIfNeeded: size)]
            return header + Array(name.utf8) + bytes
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
        let tone = box("infe",[2,0,0,0,0,3,0,0] + Array("tmap".utf8))
        let gain = box("infe",[2,0,0,0,0,4,0,0] + Array("grid".utf8))
        let info = box("iinf",flags + [0,3] + grid + tone + gain)
        let payload: [UInt8] = [0,0,0,0,0,64, 0,0,0,0, 0,0,0,1, 0,0,0,15, 0,0,0,100]
        let data = box("idat",payload + [UInt8](repeating: 0,count: 40))
        let extent = box("iloc",[1,0,0,0,68,0,0,1, 0,3,0,1,0,0,0,1, 0,0,0,0,0,0,0,62])
        var profile = [UInt8](repeating: 0,count: 128)
        profile.replaceSubrange(36..<40,with: "acsp".utf8)
        let base = box("colr",Array("prof".utf8) + profile)
        let aux = box("colr",Array("nclx".utf8) + [0,2,0,2,0,2,128])
        func sample(_ transfer: UInt8, _ essential: UInt8, _ first: UInt8, _ icc: [UInt8]? = nil) -> Data {
            let alt = box("colr",icc ?? (Array("nclx".utf8) + [0,12,0,transfer,0,6,128]))
            let ipco = box("ipco",base + alt + aux)
            let ipma = box("ipma",flags + [0,0,0,3, 0,2,1,129, 0,3,1,essential, 0,4,1,131])
            let refs = box("iref",flags + box("dimg",[0,3,0,2,0,first,0,4]))
            let prefix = flags + primary + info + refs
            let suffix = box("iprp",ipco + ipma) + extent + data
            return Data(box("meta",prefix + suffix))
        }
        var pq = [UInt8](repeating: 0,count: 268)
        pq[2] = 1
        pq[3] = 12
        pq[8] = 4
        pq.replaceSubrange(12..<24,with: "mntrRGB XYZ ".utf8)
        pq.replaceSubrange(36..<40,with: "acsp".utf8)
        pq[131] = 3
        for (i,tag) in ["cicp","wtpt","A2B0"].enumerated() {
            let offset = 132+12*i
            pq.replaceSubrange(offset..<(offset+4),with: tag.utf8)
            pq[offset+7] = UInt8([168,180,200][i])
            pq[offset+11] = UInt8([12,20,68][i])
        }
        pq.replaceSubrange(168..<172,with: "cicp".utf8)
        pq.replaceSubrange(176..<180,with: [12,16,0,1])
        pq.replaceSubrange(180..<184,with: "XYZ ".utf8)
        pq[190] = 0xf6
        pq[191] = 0xd5
        pq[193] = 1
        pq[198] = 0xd3
        pq[199] = 0x2c
        pq.replaceSubrange(200..<204,with: "mAB ".utf8)
        pq[208] = 3
        pq[209] = 3
        pq[215] = 32
        for i in [232,244,256] { pq.replaceSubrange(i..<(i+4),with: "curv".utf8) }
        precondition(HEIFInspector.isoHeadroom(sample(0,130,2,Array("prof".utf8)+pq)) == 0.15)
        pq[177] = 13
        precondition(HEIFInspector.isoHeadroom(sample(0,130,2,Array("prof".utf8)+pq)) == nil)
        let valid = sample(16,130,2)
        precondition(HEIFInspector.isoHeadroom(valid) == 0.15)
        precondition(HEIFInspector.isoHeadroom(sample(13,130,2)) == nil)
        precondition(HEIFInspector.isoHeadroom(sample(16,2,2)) == nil)
        precondition(HEIFInspector.isoHeadroom(sample(16,130,4)) == nil)
        for count in 0..<valid.count {
            precondition(HEIFInspector.isoHeadroom(Data(valid.prefix(count))) == nil)
        }
    }
}
