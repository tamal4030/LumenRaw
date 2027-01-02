import Foundation
#if os(iOS)
import AVFoundation
#endif
import simd

/// For a vertical high-contrast edge, regress row skew on frame-to-frame
/// velocity. Fit clock offset independently by correlating optical and angular
/// velocity. Reject weak motion or an ambiguous/low-contrast sweep.
struct ReadoutTrace {
    struct Point {
        let t: Double
        let x: Double
        let skew: Double
        let fx, fy, cx, cy: Double
        let height: Double
        var u: Double { (x-cx)/fx }
        var v: Double { (height*0.5-cy)/fy }
        let track: Int
        let sign: Int32
        var liveK = false
    }
    private var edges = [Point]()
    private var rates = [LrawGyroSample]()
    private let ultra: Bool
    private var track = 0
    private var lost = true
    private var rejected = ["inputFail":0,"centerFail":0,"sideFail":0,"rowFail":0,"reacquired":0]

    init(ultra: Bool = false, edges: [Point] = [], rates: [LrawGyroSample] = []) {
        self.ultra = ultra
        self.edges = edges
        self.rates = rates
    }

    #if os(iOS)

    mutating func add(_ sample: StreamFrame, gyro: [LrawGyroSample]) {
        rates.append(contentsOf: gyro)
        let hadTrack = !lost
        lost = true
        rejected["inputFail",default: 0] += 1
        let b = sample.pixels
        guard CVPixelBufferGetPlaneCount(b) == 2, CVPixelBufferLockBaseAddress(b,.readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(b,.readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(b,0) else { return }
        let w = CVPixelBufferGetWidthOfPlane(b,0), h = CVPixelBufferGetHeightOfPlane(b,0)
        let format = CVPixelBufferGetPixelFormatType(b)
        guard StreamCode.priority.contains(format) else { return }
        let ten = format != StreamCode.full
        guard w > 8, h >= 24, CVPixelBufferGetBytesPerRowOfPlane(b,0) >= w * (ten ? 2 : 1) else { return }
        rejected["inputFail",default: 0] -= 1
        let stride = CVPixelBufferGetBytesPerRowOfPlane(b,0)
        let last = edges.last
        let dt = sample.pts - (last?.t ?? sample.pts)
        let continuing = hadTrack && dt > 0 && dt < 0.08
        var x0 = Double(w/2)
        var sign: Int32 = 0
        var radius = w
        if continuing, let last {
            var v = 0.0
            if edges.count >= 2 {
                let previous = edges[edges.count-2]
                if previous.track == last.track && last.t > previous.t {
                    v = (last.x-previous.x)/(last.t-previous.t)
                }
            }
            x0 = LRTrackPrediction(last.x,v,dt,Int32(w))
            radius = max(150,Int(ceil(6000*dt))+16)
            sign = last.sign
        }
        let threshold: Int32 = ultra ? (continuing ? 35 : 45) : 80
        func edge(_ row: Int, _ near: Double, _ search: Int, _ polarity: Int32) -> LREdge {
            let p = base.advanced(by: (row-2)*stride).assumingMemoryBound(to: UInt8.self)
            return LRFindEdge(p,stride,Int32(w),ten ? 1 : 0,near,Int32(search),polarity,threshold)
        }
        let mid = edge(h/2,x0,radius,sign)
        guard mid.sign != 0 else { rejected["centerFail",default: 0] += 1; return }
        // Inner rows reduce Ultra Wide barrel curvature. Normalize the
        // actual measured span to a full-height readout on both lenses.
        let distance = ultra ? h/6 : 3*h/8
        let top = edge(h/2-distance,mid.x,150,mid.sign)
        let bottom = edge(h/2+distance,mid.x,150,mid.sign)
        guard top.sign != 0, bottom.sign != 0 else { rejected["sideFail",default: 0] += 1; return }
        guard abs(top.x+bottom.x-2*mid.x) < 20 else { rejected["rowFail",default: 0] += 1; return }
        if !continuing {
            if last != nil { rejected["reacquired",default: 0] += 1 }
            track += 1
        }
        lost = false
        let fallback = ultra ? 1485.0 : 2980.0
        var fx = fallback, fy = fallback, cx = Double(w)/2, cy = Double(h)/2
        var liveK = false
        if let k = sample.k, abs(Double(k.columns.0.x)-fallback) < 0.4*fallback,
           abs(Double(k.columns.1.y)-fallback) < 0.4*fallback,
           abs(Double(k.columns.2.x)-cx) < 400, abs(Double(k.columns.2.y)-cy) < 300 {
            liveK = true
            fx = Double(k.columns.0.x)
            fy = Double(k.columns.1.y)
            cx = Double(k.columns.2.x)
            cy = Double(k.columns.2.y)
        }
        let skew = (bottom.x-top.x)*Double(h)/Double(2*distance)
        edges.append(Point(t: sample.pts,x: mid.x,skew: skew,fx: fx,fy: fy,cx: cx,cy: cy,
                           height: Double(h),track: track,sign: mid.sign,liveK: liveK))
    }
    #endif

    static let searchMS = 100
    static let maxResidual = 3.0

    static func valid(readout: Double, offset: Double) -> Bool {
        (0.001...0.032).contains(readout) && abs(offset) < Double(searchMS)/1000
    }

    static func accepted(_ row: [String:String]) -> Bool {
        guard row["status"] == "Measured empirical fit", row["continuousPreview"] == "true",
              row["dropped"] == "0", row["outOfBuffers"] == "0", row["offsetAtLimit"] == "false",
              row["gyroGapOffsets"] == "0", (row["edges"].flatMap(Int.init) ?? 0) >= 24,
              (row["gyroSamples"].flatMap(Int.init) ?? 0) > 100,
              (row["pairs"].flatMap(Int.init) ?? 0) >= 20,
              let readout = row["T_ro_s"].flatMap(Double.init), let offset = row["ptsOffset_s"].flatMap(Double.init),
              let score = row["rowCorrelation"].flatMap(Double.init), score > 0.8,
              let ratio = row["gyroErrorRatio"].flatMap(Double.init), ratio >= 0, ratio < 0.25,
              let error = row["gyroResidualPxPer30HzFrame"].flatMap(Double.init), (0...maxResidual).contains(error)
        else { return false }
        return valid(readout: readout,offset: offset)
    }

    // Integrate the passive rotation of the sensor ray, in chronological
    // order. Each clipped linear rate segment contributes its exact mean.
    // Keeping both half intervals also handles nonuniform video timestamps.
    private func rotation(from start: Double, to end: Double, index: inout Int) -> simd_quatd? {
        while index+1 < rates.count && rates[index+1].timestampHostSec <= start { index += 1 }
        var time = start
        var total = simd_quatd(real: 1, imag: .zero)
        while time < end {
            guard index+1 < rates.count else { return nil }
            let r = rates[index], next = rates[index+1]
            let span = next.timestampHostSec-r.timestampHostSec
            guard span > 0, span <= 0.035, time >= r.timestampHostSec else { return nil }
            let until = min(end,next.timestampHostSec)
            let f = (0.5*(time+until)-r.timestampHostSec)/span
            let rate = SIMD3(r.rx + (next.rx-r.rx)*f,r.ry + (next.ry-r.ry)*f,r.rz + (next.rz-r.rz)*f)
            let omega = LongMath.cameraFromDevice * rate
            let speed = simd_length(omega)
            guard speed.isFinite else { return nil }
            if speed > 0 {
                let step = simd_quatd(angle: -speed*(until-time),axis: omega/speed)
                total = step * total
            }
            time = until
            if time == next.timestampHostSec { index += 1 }
        }
        return total
    }

    // A plumb line and the optical center define a plane. Rotate its
    // normal and intersect the endpoint's own center row. The observation
    // is a secant across a..b, not an instantaneous derivative at p.
    private func projectedX(_ normal: SIMD3<Double>, at point: Point) -> Double? {
        guard abs(normal.x) > 1e-9 else { return nil }
        let x = point.cx-point.fx*(normal.y*point.v+normal.z)/normal.x
        return x.isFinite ? x : nil
    }

    // Only the center ray and gravity are simultaneous. The top and bottom
    // rows see different poses, so their skew belongs in the readout fit.
    private func plumbNormal(_ p: Point, at time: Double, index: inout Int) -> SIMD3<Double>? {
        guard let gravity = cameraGravity(at: time,index: &index) else { return nil }
        // Plane normal = gravity × center ray. No division by the slope
        // denominator or landscape acceptance test at speculative offsets.
        return simd_cross(gravity,SIMD3<Double>(p.u,p.v,1))
    }

    // Post-capture only. Explicit little-endian doubles, independent of
    // Swift/C padding. Never publish a partial sweep as replayable data.
    private func replay(shutter: Double, costs: [(Double,Double)]) -> String? {
        guard edges.count <= 256, rates.count <= 1024, costs.count <= 201 else { return nil }
        var data = Data(capacity: 8*(5+11*edges.count+7*rates.count+2*costs.count))
        func put(_ x: Double) {
            withUnsafeBytes(of: x.bitPattern.littleEndian) { data.append(contentsOf: $0) }
        }
        put(1); put(shutter); put(Double(edges.count)); put(Double(rates.count)); put(Double(costs.count))
        for p in edges {
            put(p.t); put(p.x); put(p.skew); put(p.fx); put(p.fy); put(p.cx); put(p.cy)
            put(p.height); put(Double(p.track)); put(Double(p.sign)); put(p.liveK ? 1 : 0)
        }
        for r in rates {
            put(r.timestampHostSec); put(r.rx); put(r.ry); put(r.rz)
            put(Double(r.gx)); put(Double(r.gy)); put(Double(r.gz))
        }
        for (shift,error) in costs { put(shift); put(error) }
        return data.base64EncodedString()
    }

    private func cameraGravity(at time: Double, index: inout Int) -> SIMD3<Double>? {
        while index+1 < rates.count && rates[index+1].timestampHostSec <= time { index += 1 }
        guard index+1 < rates.count else { return nil }
        let a = rates[index], b = rates[index+1]
        let span = b.timestampHostSec-a.timestampHostSec
        guard span > 0, span <= 0.035, time >= a.timestampHostSec else { return nil }
        let f = (time-a.timestampHostSec)/span
        let g = SIMD3<Double>(Double(a.gx),Double(a.gy),Double(a.gz))
        let next = SIMD3<Double>(Double(b.gx),Double(b.gy),Double(b.gz))
        return LongMath.cameraFromDevice * (g+(next-g)*f)
    }

    // A plumb edge follows the projection of gravity. Remove its changing
    // geometric slope. The remaining fixed chart tilt is an intercept.
    private func verticalSkew(_ p: Point, at time: Double, index: inout Int) -> Double? {
        guard let gravity = cameraGravity(at: time,index: &index) else { return nil }
        let vertical = gravity.y-p.v*gravity.z
        guard abs(vertical) > 0.6 else { return nil }
        return p.height*(p.fx/p.fy)*(gravity.x-p.u*gravity.z)/vertical
    }

    static func persist(_ lens: RearLens, readout: Double, offset: Double) {
        let key = "rolling.\(lens.rawValue)."
        UserDefaults.standard.set(readout,forKey: key+"readout")
        UserDefaults.standard.set(offset,forKey: key+"offset")
    }

    func fit(_ lens: RearLens, shutter: Double, save: Bool) -> [String:String] {
        var result = ["probe":"3","edges":String(edges.count),"gyroSamples":String(rates.count),
                      "status":"Insufficient clean motion. Pan repeatedly across a single vertical edge."]
        result["reason"] = "insufficient matched edges or gyro samples"
        var failures = rejected
        for name in ["dtFail","velLow","velHigh","skewFail","gyroFail","linearFail","trackFail"] {
            failures[name] = 0
        }
        guard shutter.isFinite, shutter > 0 else { return result }
        var pairs = [(Point,Double,Point,Point)]()
        let bound = Double(Self.searchMS)/1000
        var power = 0.0
        let start = rates.first?.timestampHostSec ?? .infinity
        let end = rates.last?.timestampHostSec ?? -.infinity
        for i in 1..<max(1,edges.count-1) {
            let a = edges[i-1], b = edges[i+1], p = edges[i]
            guard a.track == b.track else { failures["trackFail",default: 0] += 1; continue }
            let dt = b.t-a.t
            guard dt > 0, dt < 0.1, a.t < p.t, p.t < b.t else { failures["dtFail",default: 0] += 1; continue }
            let v = (b.x-a.x)/dt
            guard abs(v) > 80 else { failures["velLow",default: 0] += 1; continue }
            guard abs(v) < 6000 else { failures["velHigh",default: 0] += 1; continue }
            guard abs(p.skew) < 180 else { failures["skewFail",default: 0] += 1; continue }
            guard a.t-bound >= start, b.t+bound+shutter <= end else { failures["gyroFail",default: 0] += 1; continue }
            guard abs(a.x+v*(p.t-a.t)-p.x) < 20 else { failures["linearFail",default: 0] += 1; continue }
            pairs.append((p,v,a,b))
            power += v*v
        }
        for (key,count) in failures { result[key] = String(count) }
        let positive = pairs.filter { $0.1 > 0 }.count
        result["dirCounts"] = "positive=\(positive),negative=\(pairs.count-positive)"
        result["pairs"] = String(pairs.count)
        result["gyroGapOffsets"] = "0"
        guard edges.count >= 24, rates.count > 100 else { return result }
        result["reason"] = "need motion in both directions"
        guard pairs.count >= 20, pairs.filter({ $0.1>0 }).count>=6,
              pairs.filter({ $0.1<0 }).count>=6 else { return result }
        let n = Double(pairs.count)
        var best = Double.infinity, delta = 0.0
        var costs = [(Double,Double)]()
        var gaps = 0
        for ms in (-Self.searchMS)...Self.searchMS {
            let shift = Double(ms)/1000
            let center = shift+0.5*shutter
            var index = 0
            var error = 0.0
            for (p,v,a,b) in pairs {
                // Adjacent central differences overlap. Carry only the start
                // cursor forward across pairs, never the previous end cursor.
                while index+1 < rates.count && rates[index+1].timestampHostSec <= a.t+center { index += 1 }
                var cursor = index
                guard let left = rotation(from: a.t+center,to: p.t+center,index: &cursor),
                      let normal = plumbNormal(p,at: p.t+center,index: &cursor),
                      let right = rotation(from: p.t+center,to: b.t+center,index: &cursor),
                      let xa = projectedX(left.inverse.act(normal),at: a),
                      let xb = projectedX(right.act(normal),at: b) else {
                    gaps += 1
                    error = .infinity
                    break
                }
                let diff = v-(xb-xa)/(b.t-a.t)
                error += diff*diff
            }
            costs.append((shift,error))
            if error < best { best = error; delta = shift }
        }
        if !save {
            if let payload = replay(shutter: shutter,costs: costs) {
                result["sweepF64LE"] = payload
            } else {
                result["sweepReplay"] = "over capacity"
            }
        }
        result["gyroGapOffsets"] = String(gaps)
        guard best.isFinite else { result["reason"] = "no continuous gyro interval"; return result }
        let rms = sqrt(best/n)/30
        result["ptsOffset_s"] = String(delta)
        result["gyroResidualPxPer30HzFrame"] = String(rms)
        result["gyroErrorRatio"] = String(best/power)
        let boundary = abs(delta) >= bound
        result["offsetAtLimit"] = String(boundary)
        var index = 0, corrected = [(Double,Double)]()
        for (p,v,_,_) in pairs {
            guard let tilt = verticalSkew(p,at: p.t+delta+0.5*shutter,index: &index) else {
                result["reason"] = "need landscape sweep and continuous gravity"
                return result
            }
            corrected.append((v,p.skew-tilt))
        }
        let mv = corrected.reduce(0.0) { $0+$1.0 }/n
        let ms = corrected.reduce(0.0) { $0+$1.1 }/n
        var vv = 0.0, vs = 0.0, ss = 0.0
        for (v,s) in corrected {
            vv += (v-mv)*(v-mv)
            vs += (v-mv)*(s-ms)
            ss += (s-ms)*(s-ms)
        }
        result["reason"] = "insufficient variation in velocity or skew"
        guard vv>0, ss>0 else { return result }
        let readout = vs/vv
        let score = vs/sqrt(vv*ss)
        result["skewInterceptPx"] = String(ms-readout*mv)
        result["T_ro_s"] = String(readout)
        result["rowCorrelation"] = String(score)
        if boundary { result["reason"] = "clock offset at search limit"; return result }
        if gaps != 0 { result["reason"] = "incomplete common gyro support"; return result }
        if costs.contains(where: { abs($0.0-delta) >= 0.010 && $0.1 <= best*1.01+1e-8 }) {
            result["reason"] = "ambiguous clock offset"
            return result
        }
        guard score > 0.8 else { result["reason"] = "low skew correlation"; return result }
        guard Self.valid(readout: readout,offset: delta) else { result["reason"] = "readout outside bounds"; return result }
        guard best/power < 0.25, rms <= Self.maxResidual else { result["reason"] = "gyro mismatch"; return result }
        result.removeValue(forKey: "reason")
        guard save else { result["status"] = "Measured empirical fit"; return result }
        Self.persist(lens,readout: readout,offset: delta)
        result["status"] = "Saved empirical fit"
        return result
    }
}
