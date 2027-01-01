import Foundation
import simd

enum Phase2VectorTests {
    private typealias Object = [String:Any]
    private static func number(_ field: Any?) -> Double { (field as! NSNumber).doubleValue }
    private static func check(_ actual: Double, _ expected: Any?) {
        let reference = number(expected)
        precondition(abs(actual-reference) <= max(1e-5,abs(reference)*1e-4), "\(actual) vs \(reference)")
    }

    static func run() throws {
        precondition(MemoryLayout<Calibration>.stride == 272)
        precondition(MemoryLayout<Calibration>.offset(of: \.geometry) == 96)
        precondition(MemoryLayout<simd_float3x3>.stride == 48)
        precondition(MemoryLayout<LrawGyroSample>.stride == 96)
        precondition(MemoryLayout<LrawCheckpointHeader>.stride == 128)
        precondition(MemoryLayout<LRP2State>.stride == 32)
        precondition(MemoryLayout<LRSparseDarkEntry>.stride == 8)
        for seconds in LongSettings.durations {
            let plan = LongSettings(style: .lowLightBulb,seconds: seconds)
            for (elevated,headroom) in [(false,false),(true,false),(true,true)] {
                var frames = 0
                while frames < (seconds == 0 ? 60 : seconds) {
                    let n = plan.bracketSize(completed: frames,maximum: 5,elevated: elevated,fairHeadroom: headroom)
                    precondition((2...4).contains(n))
                    frames += n
                }
                if seconds > 0 {
                    precondition(frames == seconds && plan.bracketSize(completed: frames,maximum: 5,elevated: elevated) == 0)
                }
            }
        }
        let path = "Docs/Codex/Verification/TestVectors.json"
        let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
        let root = try JSONSerialization.jsonObject(with: bytes) as! Object
        let data = root["phase2"] as! Object
        let video = data["video_10bit_unpack"] as! Object
        for item in video["luma"] as! [Object] {
            let d = (Int(number(item["u16_p010_msb"])) >> 6) & 1023
            precondition(d == Int(number(item["d10"])))
            check(Double(d)/1023,item["xf20_full"])
            check(Double(d-64)/876,item["x420_video_unclamped"])
        }
        for item in video["chroma_x420"] as! [Object] {
            let c = (Int(number(item["u16_p010_msb"])) >> 6) & 1023
            precondition(c == Int(number(item["c10"])))
            check(Double(c-512)/896,item["x420_chroma"])
        }
        let gyro = data["gyro_homography"] as! Object
        let q = gyro["q_t_to_r_xyzw"] as! [Double]
        let k = simd_double3x3(rows: (gyro["K_wide"] as! [[Double]]).map { SIMD3<Double>($0) })
        let h = LongMath.homography(simd_quatd(ix:q[0],iy:q[1],iz:q[2],r:q[3]),from:k,to:k)
        let expected = gyro["H_t_to_r"] as! [[Double]]
        for i in 0...2 { for j in 0...2 { check(h[j][i],expected[i][j]) } }
        let src = gyro["p_src_center"] as! [Double], dst = gyro["p_dst_center"] as! [Double]
        let point = h * SIMD3(src[0],src[1],1)
        check(point.x/point.z,dst[0]); check(point.y/point.z,dst[1])
        check(LongMath.midRow(ptsHost: 1,offset: 0.001,exposure: 0.03,readout: 0.012,y: 0,height: 3024),1.010)
        // FinderGeometry uses screen +Y down. Convert the device's +Y up
        // to screen space before differentiating the portrait transform.
        let d = LongMath.cameraFromDevice
        let origin = FinderGeometry.sensor(CGPoint(x: 0.5,y: 0.5),rotation: 1)
        for axis in [SIMD3<Double>(1,0,0),SIMD3<Double>(0,1,0)] {
            let screen = CGPoint(x: 0.5+axis.x/4,y: 0.5-axis.y/4)
            let sensor = FinderGeometry.sensor(screen,rotation: 1)
            let delta = SIMD3(Double(sensor.x-origin.x)*4,Double(sensor.y-origin.y)*4,0)
            precondition(d*axis == delta)
        }
        precondition(d*SIMD3<Double>(0,0,1) == SIMD3<Double>(0,0,-1) && simd_determinant(d) == 1)
        precondition(LongMath.missingFrames(gap: 0.1,fps: 30,reported: 1) == 1)
        precondition(LongMath.missingFrames(gap: 0.1,fps: 10,reported: 0) == 0)
        try blend(data)
        tripod()
        try checkpoint()
        try calibration()
        for style in LongExpStyle.allCases {
            var settings = LongSettings()
            settings.style = style
            settings.seconds = 3
            precondition(settings.fitsMemory(footprint: 262_179_136,available: 3_183_884_592))
            let delta = settings.captureBytes
            let maxFootprint = UInt64(1450*1024*1024-delta-1)
            let required = delta+450_000_000
            precondition(settings.fitsMemory(footprint: maxFootprint,available: required))
            precondition(!settings.fitsMemory(footprint: maxFootprint+1,available: required))
            precondition(!settings.fitsMemory(footprint: 0,available: required))
            precondition(!settings.fitsMemory(footprint: 1,available: required-1))
        }
        for iso in [32.0,35,40] { precondition(LongSettings.matchesISO(iso,target: 35)) }
        precondition(!LongSettings.matchesISO(500,target: 35))
        let base = Reading(iso: 35,seconds: 0.001)
        var options = LongSettings()
        options.seconds = 600
        precondition(options.pacing(base,controls: Controls(),lens: .wide,minimumFPS: 1).fps == 2)
        precondition(LongSettings.batchSize == 6 && LongSettings.peakLimit == 1_520_435_200)
        options.style = .lowLightBulb
        precondition(options.raw && options.targetFPS == 1 && !options.useDark)
        let low = Reading(iso: 35, seconds: 0.03, offset: -6.52)
        let auto = options.pacing(low,controls: Controls(),lens: .wide,minimumFPS: 1)
        precondition(abs(auto.iso - 1.05*exp2(6.52)) < 0.00001 && auto.seconds == 1)
        precondition(options.pacing(base,controls: Controls(),lens: .wide,minimumFPS: 1).iso == 35)
        precondition(LongMath.validBracket([284855.815899041,284856.816010041,284857.81612725],expected: 3))
        precondition(!LongMath.validBracket([1,2.3,3.6],expected: 3))
        precondition(LongMath.validBracket([1,2,3,4.662,5.662],expected: 5,groups: [3,2]))
        precondition(!LongMath.validBracket([1,2,3,4.662,5.662],expected: 5,groups: [2,3]))
        precondition(!LongMath.validBracket([1,2,3,5,6],expected: 5,groups: [3,2]))
        for bad: [Double] in [[1,2],[1,2,2],[1,1.9,3],[1,2,4],[1,2,.nan]] {
            precondition(!LongMath.validBracket(bad,expected: 3))
        }
        options.tripod = true
        precondition(options.suggestsDark(low, controls: Controls(), lens: .wide, elevated: false))
        precondition(!options.suggestsDark(base, controls: Controls(), lens: .wide, elevated: false))
        options.seconds = 3
        precondition(!options.suggestsDark(low, controls: Controls(), lens: .wide, elevated: true))
        options.tripod = false
        for duration in LongSettings.durations {
            options.seconds = duration
            if duration == 0 || duration >= 60 { precondition(options.bracketLimit == 4) }
            if duration == 3 { precondition(options.bracketLimit == 3) }
            let pace = options.pacing(low, controls: Controls(iso: 35), lens: .wide, minimumFPS: 1)
            precondition(options.raw && pace.fps == 1 && pace.seconds == 1 && pace.iso == 35)
        }
        for (duration,nominal) in [(3,30),(5,30),(9,15),(15,15),(30,15),(60,10),(120,5),(300,2),(600,2),(0,2)] {
            options.style = .lightTrails
            options.seconds = duration
            precondition(options.targetFPS == nominal && options.thermalLimit(elevated: true) < nominal)
            precondition(options.fitsMemory(footprint: 311_118_000,available: 2_803_349_160))
        }
        for style in [LongExpStyle.lightTrails, .motionSmooth] {
            options.style = style
            precondition(!options.raw && !options.suggestsDark(low, controls: Controls(), lens: .wide, elevated: true))
            options.seconds = 3
            let bright = options.pacing(base,controls: Controls(),lens: .wide,minimumFPS: 1)
            precondition(bright.fps == 30 && abs(bright.seconds-0.001) < 1e-8 && bright.ndStops > 5)
            options.physicalND = true
            let nd = options.pacing(base,controls: Controls(),lens: .wide,minimumFPS: 1)
            precondition(abs(90*nd.seconds-2.973) < 1e-6)
            options.physicalND = false
            let pinned = options.pacing(base,controls: Controls(iso: 350),lens: .wide,minimumFPS: 1,thermalLimit: 10)
            precondition(pinned.fps == 10 && pinned.iso == 350 && abs(pinned.seconds-0.0001) < 1e-8)
            let slow = options.pacing(low,controls: Controls(shutter: 0.4),lens: .wide,minimumFPS: 1)
            precondition(slow.fps == 2 && slow.seconds == 0.4)
            for lens in RearLens.allCases {
                for ev in -4...16 {
                    let meter = (lens == .wide ? 256.0 : 576.0)*exp2(-Double(ev))
                    let t = (meter/lens.iso.lowerBound).bounded(Controls.seconds.lowerBound...0.033)
                    let iso = (meter/t).bounded(lens.iso)
                    let scene = Reading(iso: iso,seconds: t,offset: log2(t*iso/meter))
                    let pace = options.pacing(scene,controls: Controls(),lens: lens,minimumFPS: 1)
                    let target = meter*exp2(-pace.protection)
                    let delivered = pace.iso*pace.seconds
                    precondition(abs(delivered-min(target,lens.iso.upperBound)) < 1e-6)
                    precondition(pace.duty <= 1 && pace.duty > 0)
                }
            }
            precondition(options.fitsMemory(footprint: 311_118_000,available: 2_803_349_160))
            precondition(options.captureBytes + 311_118_000 < LongSettings.peakLimit)
        }
        precondition(LongMath.displayScale(median: 0.03,frames: 3) == 1)
        precondition(LongMath.displayScale(median: 0.15,frames: 3) == 1)
        for median: Float in [0.30,0.50,0.75] {
            let key = median*LongMath.displayScale(median: median,frames: 3)
            precondition(key > 0.18 && key < 0.22)
        }
        var previous: Float = 0
        for n in 1...4000 {
            let median = Float(n)/1000
            let mapped = median*LongMath.displayScale(median: median,frames: 3)
            precondition(mapped > previous)
            previous = mapped
        }
        options.style = .lowLightBulb
        precondition(options.pacing(base,controls: Controls(),lens: .wide,minimumFPS: 1).excessStops > 9)
        precondition(options.pacing(low,controls: Controls(),lens: .wide,minimumFPS: 1).excessStops == 0)
        options.seconds = 9
        precondition(options.bracketLimit == 4 && options.stallTimeout == 10)
        precondition(options.fitsMemory(footprint: 311_118_000,available: 2_803_349_160))
        for lens in RearLens.allCases {
            let floorISO = lens.iso.lowerBound
            let limit = Reading(iso: floorISO,seconds: 0.5)
            let brighter = Reading(iso: floorISO,seconds: 0.499)
            let day = options.pacing(brighter,controls: Controls(),lens: lens,minimumFPS: 1)
            precondition(options.pacing(limit,controls: Controls(),lens: lens,minimumFPS: 1).warning(options) == nil)
            precondition(day.excessStops > 1 && day.warning(options) != nil)
        }
        let before = Reading(iso: 7800,seconds: 0.029999,offset: -0.49)
        let after = Reading(iso: 7800,seconds: 0.030001,offset: -0.51)
        let a = options.pacing(before,controls: Controls(),lens: .wide,minimumFPS: 1)
        let b = options.pacing(after,controls: Controls(),lens: .wide,minimumFPS: 1)
        precondition(abs(log2(b.iso/a.iso)-0.02) < 0.0001)
        for frames in [1,20,30,39,40,41,60,80,100,120] {
            let darkSum = Float(frames)*0.005
            precondition(LongMath.displayScale(median: darkSum,frames: frames) == 1)
            let bright = LongMath.displayScale(median: Float(frames)*0.25,frames: frames)
            precondition(abs(bright-LongMath.displayScale(median: 0.75,frames: 3)) < 1e-6)
        }
        print("PASS  Phase 2 P010, gyro, comet, Huber, Neumaier, dark and LRAWCHK1")
    }

    private static func tripod() {
        var gate = TripodBypass()
        func update(_ speed: Double = 0, _ drift: Double = 0, _ acceleration: Double = 0,
                    age: Double = 1, dot: Double = 1) -> Bool {
            gate.update(age: age,angular: speed,drift: drift,acceleration: acceleration,poseDot: dot,focal: 2980)
        }
        for _ in 0..<8 { precondition(!update(age: 0.24)) }
        for axis in 0..<3 {
            for _ in 0..<3 { precondition(!update()) }
            precondition(update())
            precondition(!update(dot: cos(0.5/2980)))
            precondition(update(0.004,0.007,0.02))
            precondition(!update(axis == 0 ? 0.007 : 0,axis == 1 ? 0.011 : 0,axis == 2 ? 0.031 : 0))
        }
    }

    private static func blend(_ data: Object) throws {
        // The JSON lists outputs only for comet and DS. These explicit stimuli
        // reproduce those vectors independently of the stored expected values.
        let a = data["light_trails_comet_lse"] as! Object
        let y = SIMD3(0.2289746,0.6917385,0.0792869)
        var bg = SIMD3<Double>.zero
        var m2 = 0.0
        for i in 1...15 {
            let input = SIMD3<Double>(repeating: 0.02)
            let dy = simd_dot(input-bg,y)
            bg += (input-bg)/Double(i)
            m2 += dy*simd_dot(input-bg,y)
        }
        let sigma = sqrt(max(m2/14,0.004*0.004))
        let first = SIMD3(0.95,0.08,0.03), second = SIMD3(0.65,0.35,0.02)
        var peak = simd_dot(first-bg,y)
        precondition(peak > max(0.04,5*sigma) && peak > max(0.025,3.5*sigma))
        var total = first, z = 1.0, m = 12*peak
        let gamma = number(a["gamma_d"])
        for _ in 0..<Int(number(a["decay_steps"])) {
            peak *= gamma; m += log(gamma)
        }
        check(peak,a["dY_peak_decayed"])
        let next = 12*simd_dot(second-bg,y)
        let scale = exp(m-next)
        total = total*scale+second
        z = z*scale+1
        m = next
        check(z,a["Z_after_new_hit"]); check(m,a["m_after_new_hit"])
        for (i,channel) in (a["T_mean_rgb"] as! [Double]).enumerated() { check(total[i]/z,channel) }

        let b = data["motion_smooth_huber"] as! Object
        for item in b["cases"] as! [Object] {
            var mean = 0.0
            for i in 1...12 { mean += (number(b["mu"])-mean)/Double(i) }
            let sample = number(item["y_in"])
            let u = (sample-mean)/number(b["sigma_y"])
            let w = min(1,number(b["huber_k"])/abs(u))
            check(u,item["u"]); check(w,item["w_huber"])
            mean += w*(sample-mean)/(12+w)
            check(mean,(12*number(b["mu"])+sample*w)/(12+w))
        }

        let c = data["bulb_neumaier_vs_naive_fp32"] as! Object
        var hi: Float = 0, lo: Float = 0
        for i in 0..<18_000 {
            let x: Float = i < 1000 ? 0.9 : 0.0005
            let t = hi+x
            lo += abs(hi) >= abs(x) ? (hi-t)+x : (x-t)+hi
            hi = t
        }
        let exact = number(c["exact_sum"])
        let ds = Double(hi)+Double(lo)
        check(Double(hi),c["naive_fp32_sum"]); check(ds,c["neumaier_ds_sum"])
        check(Double(hi)-exact,c["naive_abs_err"]); check(ds-exact,c["neumaier_abs_err"])
        check(max(-0.006,(515.0-528)/3567-0.0002),c["signed_dark_sub_sample_lin"])
    }

    private static func calibration() throws {
        let words: [UInt16] = [8448,8452,8464,8480]
        let stats = words.withUnsafeBufferPointer {
            SensorSamples(words: $0.baseAddress!,width: 4,height: 1,stride: 4)
        }
        let factor = try stats.scale(reference: [528,528,529,530],bits: 12,white: 4095,bayer: .bggr)
        precondition(factor.factor == 0.0625)
        let padded: [UInt16] = [2112,14271,65535,14006,14005,65535]
        let active = padded.withUnsafeBufferPointer {
            SensorSamples(words: $0.baseAddress!,width: 2,height: 2,stride: 3)
        }
        precondition(active.fractionAbove(3501.5,scale: 0.25) == 0.5)
        precondition(active.fractionAbove(3501.6,scale: 0.25) == 0.25)
        precondition(active.fractionAbove(4095,scale: 0.25) == 0)
        let surface = 64*48*4
        var data = Data(count: surface+8)
        try LongCodec.validateDark(data)
        data[surface] = 2
        precondition((try? LongCodec.validateDark(data)) == nil)
        data.append(Data(count: 16))
        precondition((try? LongCodec.validateDark(data)) == nil) // duplicate entries
        data[surface+16] = 1
        try LongCodec.validateDark(data)
        data[2] = 0xc0
        data[3] = 0x7f
        precondition((try? LongCodec.validateDark(data)) == nil) // NaN
    }

    private static func checkpoint() throws {
        var h = LrawCheckpointHeader()
        h.width = 1; h.height = 1; h.totalFrames = 18000; h.iso = 35
        h.payloadPlanes = 1; h.payloadByteCount = 16; h.frameShutterSec = 0.033
        let payload = Data(0..<16)
        let crc = payload.withUnsafeBytes { LRCRC32C(0,$0.baseAddress!,16) }
        precondition(crc == 0xd9c908eb)
        for fps in [2,5,10,15,30] {
            for k in fps...33 {
                let seconds = 1 / Double(k)
                let pace = LongPace(fps: fps,seconds: seconds,iso: 35,metered: 0)
                let locked = pace.videoTarget(minimum: 0.000015,maximum: 1,gains: 32...8000,pinned: true)
                precondition(LongPace.matches(seconds,target: locked.seconds,fps: fps) && locked.iso == 35)
            }
        }
        for seconds in [0.114837,0.117229,0.114161,0.114161,0.114837,0.114161] {
            let pace = LongPace(fps: 5,seconds: seconds,iso: 35,metered: 0)
            let locked = pace.videoTarget(minimum: 0.000015,maximum: 1,gains: 32...8000,pinned: true)
            precondition(locked.seconds == 1.0/9 && LongPace.matches(0.111105,target: locked.seconds,fps: 5))
        }
        var packed = h
        packed.version = 2
        packed.reserved.0 = 1
        packed.reserved.1 = 17
        let compressed = LongCodec.header(packed,crc: crc)
        let restored = try LongCodec.decode(compressed)
        precondition(restored.version == 2 && restored.reserved.1 == 17)
        for i in 0..<128 {
            var damaged = compressed
            damaged[i] ^= 1
            precondition((try? LongCodec.decode(damaged)) == nil)
        }
        var bytes = LongCodec.header(h,crc: crc)
        precondition(bytes.count == 128 && bytes.prefix(8) == Data("LRAWCHK1".utf8))
        let parsed = try LongCodec.decode(bytes)
        precondition(parsed.totalFrames == h.totalFrames && parsed.payloadCRC32C == crc)
        precondition(LongCodec.header(parsed,crc: crc) == bytes)
        for n in [0,1,127] {
            precondition((try? LongCodec.decode(Data(bytes.prefix(n)))) == nil)
        }
        var invalid = h
        invalid.iso = Float.greatestFiniteMagnitude
        let huge = LongCodec.header(invalid,crc: crc)
        precondition((try? LongCodec.decode(huge)) == nil)
        for i in 0..<128 {
            bytes[i] ^= 1
            precondition((try? LongCodec.decode(bytes)) == nil)
            bytes[i] ^= 1
        }
    }
}
