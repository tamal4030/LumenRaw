import Foundation
import simd

enum StabilizationChecks {
    static func run() throws {
        try usb()
        gyro()
        try exposure()
        try raw()
        try Phase12Checks.run()
        try logs()
        print("PASS  Phase 1.1 exposure transitions, sample alignment, DNG color and persistent log recovery")
    }

    private static func usb() throws {
        var p = CapturePlan(), c = Controls(), l = LongSettings(), long = false, tiff = false
        var timer = 0, scope = ScopeMode.off, z = false
        for trial in [1.6,3.2] {
            var cadence = BulbCadence()
            cadence.observe(count: 3,boundary: 4.0002)
            precondition(cadence.cap == 2)
            cadence.observe(count: 2,boundary: trial)
            precondition(cadence.cap == (trial < 3 ? 2 : 3))
        }
        let set = try USBCommand(["op":"set","mode":"long","format":"HEIC","seconds":"60","iso":"35","tripod":"true"])
        try set.configure(&p,&c,&l,&long,&tiff,&timer,&scope,&z)
        precondition(long && p.format == .heic && c.iso == 35 && l.targetFPS == 10 && l.tripod)
        l.stress30 = true
        precondition(l.targetFPS == 30)
        for invalid in [["op":"set","unknown":"yes"],["op":"calibrate"],["op":"capture","count":"61"],
                        ["op":"set","edr":"1"],["op":"status","iso":"35"]] {
            precondition((try? USBCommand(invalid)) == nil)
        }
        let bad = try USBCommand(["op":"set","iso":"nan"])
        do {
            try bad.configure(&p,&c,&l,&long,&tiff,&timer,&scope,&z)
            preconditionFailure("Accepted NaN ISO")
        } catch is CameraFailure {}
    }

    private static func gyro() {
        let d = LongMath.cameraFromDevice
        for axis in 0..<3 {
            var path = GyroPath()
            var samples = [LrawGyroSample]()
            for index in 0...100 {
                var s = LrawGyroSample()
                s.timestampHostSec = Double(index)/100
                if axis == 0 { s.rx = 0.025 }
                if axis == 1 { s.ry = 0.025 }
                if axis == 2 { s.rz = 0.025 }
                samples.append(s)
            }
            path.append(samples)
            precondition(path.pose(at: -0.001) == nil && path.pose(at: 1.001) == nil)
            let relative = path.pose(at: 0.503)!.inverse * path.pose(at: 0.103)!
            for f in [2980.0,1485.0] {
                let k = simd_double3x3(columns: (SIMD3(f,0,0),SIMD3(0,f,0),SIMD3(2016,1512,1)))
                let h = LongMath.projectRotation(relative,destination: k*d,sourceInverse: d.transpose*k.inverse)
                let v = h * SIMD3<Double>(axis == 2 ? 2116 : 2016,1512,1)
                let x = v.x/v.z-2016, y = v.y/v.z-1512
                if axis == 0 { precondition(abs(x-f*tan(0.01)) < 1e-7 && abs(y) < 1e-7) }
                if axis == 1 { precondition(abs(y+f*tan(0.01)) < 1e-7 && abs(x) < 1e-7) }
                if axis == 2 { precondition(abs(y-100*sin(0.01)) < 1e-7) }
            }
            if axis == 0 {
                // A 30 px offset at a 2 ms shutter is still sharp. Changing
                // just the shutter to 125 ms gives 9.31 px of actual smear.
                let drift = path.smear(start: 0.103,duration: 0.002,focal: 2980)!
                precondition(abs(drift-0.149)<1e-9 && drift < LongMath.blurLimit)
                precondition(path.smear(start: 0.103,duration: 0.125,focal: 2980)! > LongMath.blurLimit)
            }
        }
        // Trimming the history must not discard the integrated prefix.
        var pan = GyroPath()
        for index in 0...600 {
            var s = LrawGyroSample()
            s.timestampHostSec = Double(index)/100
            s.rx = 0.002
            pan.append([s])
        }
        precondition(abs(pan.pose(at: 6)!.vector.x-sin(0.006))<1e-9)
        var tremor = GyroPath()
        var trace = [LrawGyroSample]()
        for i in 0...100 {
            var s = LrawGyroSample()
            s.timestampHostSec = Double(i)/100
            s.rx = 0.12*sin(16*Double.pi*s.timestampHostSec)
            trace.append(s)
        }
        tremor.append(trace)
        precondition(abs(tremor.pose(at: 1)!.vector.x)<1e-9)
        precondition(tremor.smear(start: 0,duration: 1,focal: 2980)! > 200)
        var gap = LrawGyroSample()
        gap.timestampHostSec = 1.1
        tremor.append([gap])
        precondition(tremor.pose(at: 1.05) == nil && tremor.generation == 1)
        for k in 11...33 {
            let request = LongPace(fps: 10,seconds: 1/(Double(k)+0.45),iso: 35)
            let target = request.videoTarget(minimum: 0.000015,maximum: 1,gains: 35...7840,pinned: true)
            precondition(LongPace.matches(1/Double(k),target: target.seconds,fps: 10))
            precondition(!LongPace.matches(1/Double(k+1),target: target.seconds,fps: 10))
        }
        precondition(tremor.smear(start: 1.08,duration: 0.03,focal: 2980) == nil)
        for fps in [10,15,30] {
            let budget = LongMath.lockBudget(period: 1/Double(fps),previous: 1/30,shutter: LongPace.exposure(fps))
            precondition(budget >= 1 && budget <= 6)
        }
    }

    private static func exposure() throws {
        for lens in RearLens.allCases {
            let low = Float(lens.iso.lowerBound), high = Float(lens.iso.upperBound)
            func resolve(_ c: Controls, time: Double = 0.01, iso: Double = 200,
                         ceiling: Double = 1) throws -> ExposurePlan {
                try ExposurePlan(c, liveSeconds: time, liveISO: iso,
                                 minSeconds: 0.000015, maxSeconds: 1, minISO: low, maxISO: high,
                                 maxFrameSeconds: ceiling)
            }
            let shutter = try resolve(Controls(shutter: 0.5))
            precondition(shutter.seconds == 0.5 && shutter.iso == 200 && shutter.frameSeconds == 0.5)
            let gain = try resolve(Controls(iso: 400))
            precondition(gain.seconds == 0.01 && gain.iso == 400 && gain.frameSeconds == ExposurePlan.preview)
            let short = try resolve(Controls(shutter: 0.000001, iso: 1))
            precondition(short.seconds == 0.000015 && short.iso == low)
            let long = try resolve(Controls(shutter: 2, iso: 20000))
            precondition(long.seconds == 1 && long.iso == high && long.frameSeconds == 1)
            let restricted = try resolve(Controls(shutter: 1), ceiling: 0.25)
            precondition(restricted.seconds == 0.25 && restricted.frameSeconds == 0.25)
            let back = try resolve(Controls(), time: 1)
            precondition(back.seconds == ExposurePlan.preview && back.frameSeconds == ExposurePlan.preview)
            for invalid in [Double.nan, .infinity, -.infinity, 0, -1] {
                let a = try resolve(Controls(iso: 100), time: invalid)
                let b = try resolve(Controls(shutter: 1), iso: invalid)
                precondition(a.seconds == ExposurePlan.preview && b.iso == low)
                precondition((try? resolve(Controls(iso: 100), ceiling: invalid)) == nil)
            }
            for stop in Controls.shutters {
                let next = try resolve(Controls(shutter: stop), iso: 99999)
                precondition(next.iso == high && next.seconds == stop && next.frameSeconds >= stop)
            }
            for stop in Controls.isoStops(lens) {
                let next = try resolve(Controls(iso: stop), time: 0.000001)
                precondition(next.iso == Float(stop) && next.seconds == Controls.seconds.lowerBound)
            }
        }
        precondition(ExposurePlan.correction(offset: 0.05) == nil)
        precondition(ExposurePlan.correction(offset: 3) == 0.5 && ExposurePlan.correction(offset: -3) == 2)
    }

    private static func raw() throws {
        // A SOF3 row with two interleaved components, 12 bits, category 0.
        let header: [UInt8] = [255,216, 255,195,0,14,12,0,1,0,8,2,1,17,0,2,17,0,
                               255,196,0,20,0,1]
        let scan: [UInt8] = [255,218,0,10,2,1,0,2,0,1,0,0,0,0,255,217]
        let jpeg = header + [UInt8](repeating: 0, count: 16) + scan
        let decoded = try LosslessPrefix.read(jpeg)
        precondition(decoded == [UInt16](repeating: 2048, count: 16))
        for n in 0..<(jpeg.count - 2) {
            precondition((try? LosslessPrefix.read(Array(jpeg.prefix(n)))) == nil)
        }
        // The last word on each row is stride padding, brighter than every real pixel.
        let words: [UInt16] = [256, 512, 768, 1024, 65535, 1280, 1536, 1792, 2048, 65535]
        let stats = words.withUnsafeBufferPointer {
            SensorSamples(words: $0.baseAddress!, width: 4, height: 2, stride: 5)
        }
        precondition(stats.minimum == 256 && stats.median == 1280 && stats.maximum == 2048)
        let scaled = try stats.scale(reference: [64, 128, 192, 256], bits: 14, white: 16383)
        let native = try stats.scale(reference: stats.prefix, bits: 14, white: 16383)
        precondition(scaled.factor == 0.25 && native.factor == 1)
        precondition((try? stats.scale(reference: [12, 13, 14, 15], bits: 14, white: 16383)) == nil)
        let p3: [Double] = [2.493497, -0.931384, -0.402711, -0.829489, 1.762664, 0.023625,
                            0.035846, -0.076172, 0.956885]
        let n = [0.5, 1.0, 0.25]
        let color = p3.indices.map { p3[$0] * n[$0 / 3] }
        for bayer in [Bayer.bggr, .rggb] {
            var tags: [Int: [Double]] = [
                258: [14], 33421: [2, 2], 33422: bayer == .bggr ? [2, 1, 1, 0] : [0, 1, 1, 2],
                50713: [2, 2], 50714: [64, 72, 80, 88], 50717: [1088],
                50728: [0.25, 0.5, 0.125], 50721: color, 50722: color,
                50778: [17], 50779: [21], 50730: [0]
            ]
            let c = try BayerCalibration(tags, bayer: bayer, kelvin: 5000)
            precondition(c.gains == SIMD3(2, 1, 4) && c.redSite == bayer.redSite)
            for site in 0..<4 {
                let black = UInt16(c.black[site])
                precondition(c.normalized(black - 1, site: site, scale: 1) < 0)
                precondition(c.normalized(black * 4, site: site, scale: scaled.factor) == 0)
                precondition(c.normalized(1088, site: site, scale: 1) == 1)
                let middle = (black + 1088) / 2
                precondition(abs(c.normalized(middle * 4, site: site, scale: scaled.factor) - 0.5) < 0.00001)
            }
            let gray = SIMD3<Float>(repeating: 0.18)
            let balanced = c.neutral * gray * c.gains
            precondition(simd_length(c.transform * balanced - gray) < 0.0001)
            // Gray alone cannot detect transposition. This profile should also
            // reproduce independent P3 primaries and an asymmetric color patch.
            let patch = SIMD3<Float>(0.61, 0.17, 0.08)
            precondition(simd_length(c.transform * patch - patch) < 0.0001)
            tags[50964] = [0.50, 0.30, 0.1642, 0.20, 0.70, 0.10, 0.02, 0.10, 0.7051]
            tags[50965] = tags[50964]
            tags[50730] = [1]
            tags[50721] = [Double](repeating: 0, count: 9)
            let forward = try BayerCalibration(tags, bayer: bayer, kelvin: 4000)
            precondition(simd_length(forward.transform * balanced - gray * 2) < 0.0001)
            tags[33422] = [1, 0, 2, 1]
            precondition((try? BayerCalibration(tags, bayer: bayer, kelvin: 5000)) == nil)
        }
    }

    private static func logs() throws {
        let entry = LogEntry(.warning, "1×\nISO", date: Date(timeIntervalSince1970: 0))
        precondition(entry.text == "1970-01-01T00:00:00.000Z [WARN] 1× ISO")
        precondition(LogEntry(line: entry.text) == entry)
        var ring = LogRing(capacity: 3)
        for n in 0..<8 { ring.append(LogEntry(.notice, "line \(n)")) }
        precondition(ring.ordered.map { String($0.text.suffix(1)) } == ["5", "6", "7"])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LogStore(directory: root, capacity: 3, limit: 64)
        store.notice("one")
        store.warning("two")
        store.error("three")
        precondition(store.snapshot()?.entries.count == 3)
        try Data("Uncaught test\nstack\nFatal signal SIGABRT\n".utf8).write(to: store.pendingCrash)
        let recovered = LogStore(directory: root)
        let entries = recovered.snapshot()?.entries ?? []
        precondition(entries.map(\.level) == [.crash, .error, .warning])
        precondition(entries.first?.text.contains("stack\nFatal signal SIGABRT") == true)
        precondition(recovered.hasUnreadCrash)
        recovered.acknowledge()
        precondition(!recovered.hasUnreadCrash)
        let clean = LogStore(directory: root)
        precondition(!clean.hasUnreadCrash && clean.snapshot()?.entries.first?.level == .crash)
        try clean.clear()
        precondition(clean.snapshot()?.entries.isEmpty == true)
        precondition(LogStore(directory: root).snapshot()?.entries.isEmpty == true)
    }
}
