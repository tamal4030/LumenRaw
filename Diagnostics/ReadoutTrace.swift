import AVFoundation
import simd

/// For a vertical high-contrast edge, regress row skew on frame-to-frame
/// velocity. Fit clock offset independently by correlating optical and angular
/// velocity. Reject weak motion or an ambiguous/low-contrast sweep.
struct ReadoutTrace {
    private struct Point {
        let t: Double
        let x: Double
        let skew: Double
        let focal: Double
        let track: Int
        let sign: Int32
    }
    private var edges = [Point]()
    private var rates = [LrawGyroSample]()
    private let ultra: Bool
    private var track = 0
    private var lost = true
    private var rejected = ["inputFail":0,"centerFail":0,"sideFail":0,"rowFail":0,"reacquired":0]

    init(ultra: Bool = false) { self.ultra = ultra }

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
        let top = edge(h/8,mid.x,150,mid.sign)
        let bottom = edge(7*h/8,mid.x,150,mid.sign)
        guard top.sign != 0, bottom.sign != 0 else { rejected["sideFail",default: 0] += 1; return }
        guard abs(top.x+bottom.x-2*mid.x) < 20 else { rejected["rowFail",default: 0] += 1; return }
        if !continuing {
            if last != nil { rejected["reacquired",default: 0] += 1 }
            track += 1
        }
        lost = false
        edges.append(Point(t: sample.pts,x: mid.x,skew: (bottom.x-top.x)/0.75,
                           focal: Double(sample.k?.columns.0.x ?? 0),track: track,sign: mid.sign))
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
        var pairs = [(Point,Double)]()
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
            guard p.t-0.05 > start, p.t+0.05+shutter < end else { failures["gyroFail",default: 0] += 1; continue }
            guard abs(a.x+v*(p.t-a.t)-p.x) < 20 else { failures["linearFail",default: 0] += 1; continue }
            pairs.append((p,v))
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
        // A slightly tilted chart adds static row skew. Estimate the
        // intercept instead of forcing zero skew at zero velocity.
        let n = Double(pairs.count)
        let mv = pairs.reduce(0.0) { $0+$1.1 }/n
        let ms = pairs.reduce(0.0) { $0+$1.0.skew }/n
        var vv = 0.0, vs = 0.0, ss = 0.0
        for (p,v) in pairs {
            vv += (v-mv)*(v-mv)
            vs += (v-mv)*(p.skew-ms)
            ss += (p.skew-ms)*(p.skew-ms)
        }
        result["reason"] = "insufficient variation in velocity or skew"
        guard vv>0, ss>0 else { return result }
        let readout = vs/vv
        let score = vs/sqrt(vv*ss)
        result["skewInterceptPx"] = String(ms-readout*mv)
        var best = Double.infinity, delta = 0.0
        var gaps = 0
        for ms in -50...50 {
            let shift = Double(ms)/1000
            var index = 0
            var error = 0.0
            for (p,v) in pairs {
                let time = p.t+shift+0.5*shutter
                while index+1 < rates.count && rates[index+1].timestampHostSec < time { index += 1 }
                let r = rates[index]
                let f = p.focal > 0 ? p.focal : (lens == .wide ? 2980 : 1485)
                // Interpolate the two bracketing 100 Hz rates. Holding
                // the previous sample biases the fitted clock by ~5 ms.
                let next = rates[min(index+1,rates.count-1)]
                let span = max(1e-8,next.timestampHostSec-r.timestampHostSec)
                let fraction = ((time-r.timestampHostSec)/span).bounded(0...1)
                guard span <= 0.035 else { gaps += 1; error = .infinity; break }
                let x = (p.x-2016)/f
                let u = (r.rx + (next.rx-r.rx)*fraction)*f*(1+x*x)
                error += (v-u)*(v-u)
            }
            if error < best { best = error; delta = shift }
        }
        result["gyroGapOffsets"] = String(gaps)
        guard best.isFinite else { result["reason"] = "no continuous gyro interval"; return result }
        result["T_ro_s"] = String(readout)
        result["ptsOffset_s"] = String(delta)
        result["rowCorrelation"] = String(score)
        result["gyroResidualPxPer30HzFrame"] = String(sqrt(best/Double(pairs.count))/30)
        result["reason"] = score <= 0.8 ? "low skew correlation" :
            (!(0.001...0.032).contains(readout) ? "readout outside bounds" :
            (best/power >= 0.25 ? "gyro mismatch" : "clock offset at search limit"))
        if score > 0.8 && (0.001...0.032).contains(readout) && best/power < 0.25 && abs(delta)<0.05 {
            result.removeValue(forKey: "reason")
            guard save else { result["status"] = "Measured empirical fit"; return result }
            Self.persist(lens,readout: readout,offset: delta)
            result["status"] = "Saved empirical fit"
        }
        return result
    }
}
