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
    }
    private var edges = [Point]()
    private var rates = [LrawGyroSample]()

    mutating func add(_ sample: StreamFrame, gyro: [LrawGyroSample]) {
        rates.append(contentsOf: gyro)
        let b = sample.pixels
        guard CVPixelBufferGetPlaneCount(b) == 2, CVPixelBufferLockBaseAddress(b,.readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(b,.readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(b,0) else { return }
        let w = CVPixelBufferGetWidthOfPlane(b,0), h = CVPixelBufferGetHeightOfPlane(b,0)
        let format = CVPixelBufferGetPixelFormatType(b)
        guard StreamCode.priority.contains(format) else { return }
        let ten = format != StreamCode.full
        guard w > 8, h >= 24, CVPixelBufferGetBytesPerRowOfPlane(b,0) >= w * (ten ? 2 : 1) else { return }
        // Average five scanlines to retain a blurred edge on Ultra Wide.
        // Track one local transition, never the centroid of the whole scene.
        let stride = CVPixelBufferGetBytesPerRowOfPlane(b,0)
        func edge(_ row: Int, near: Double?, polarity: Int) -> (Double,Int)? {
            let center = Int(near ?? Double(w/2))
            let radius = near == nil ? w : 150
            let start = max(5,center-radius), end = min(w-5,center+radius)
            guard start < end else { return nil }
            func pixel(_ x: Int, _ dy: Int) -> Int {
                let offset = (row+dy)*stride
                if ten { return Int(base.loadUnaligned(fromByteOffset: offset+2*x,as: UInt16.self) >> 8) }
                return Int(base.load(fromByteOffset: offset+x,as: UInt8.self))
            }
            var gradients = [Int]()
            gradients.reserveCapacity(end-start)
            var best = 0, at = 0
            for x in start..<end {
                var g = 0
                for dy in -2...2 { g += pixel(x+4,dy)-pixel(x-4,dy) }
                gradients.append(g)
                if abs(g)>abs(best) && (polarity == 0 || g*polarity>0) { best = g; at = x }
            }
            guard abs(best) >= 80 else { return nil }
            let sign = best > 0 ? 1 : -1
            var sum = 0.0, mass = 0.0
            for x in max(start,at-14)...min(end-1,at+14) {
                let weight = Double(max(0,sign*gradients[x-start]-max(20,abs(best)/8)))
                sum += Double(x)*weight
                mass += weight
            }
            return mass > 0 ? (sum/mass,sign) : nil
        }
        guard let (x,sign) = edge(h/2,near: nil,polarity: 0),
              let (top,_) = edge(h/8,near: x,polarity: sign),
              let (bottom,_) = edge(7*h/8,near: x,polarity: sign),
              abs(top+bottom-2*x) < 20 else { return }
        edges.append(Point(t: sample.pts,x: x,skew: (bottom-top)/0.75,
                           focal: Double(sample.k?.columns.0.x ?? 0)))
    }

    func fit(_ lens: RearLens, shutter: Double, save: Bool) -> [String:String] {
        var result = ["probe":"3","edges":String(edges.count),"gyroSamples":String(rates.count),
                      "status":"Insufficient clean motion. Pan repeatedly across a single vertical edge."]
        result["reason"] = "insufficient matched edges or gyro samples"
        guard edges.count >= 24, rates.count > 100, let first = rates.first, let last = rates.last else { return result }
        var pairs = [(Point,Double)]()
        var power = 0.0
        for i in 1..<(edges.count-1) {
            let a = edges[i-1], b = edges[i+1]
            guard b.t > a.t, b.t-a.t < 0.1 else { continue }
            let v = (b.x-a.x)/(b.t-a.t)
            let p = edges[i]
            guard abs(v) > 80, abs(v) < 6000, abs(p.skew) < 180 else { continue }
            guard p.t-0.05 > first.timestampHostSec, p.t+0.05+shutter < last.timestampHostSec,
                  abs((a.x+b.x)*0.5-p.x)<20 else { continue }
            pairs.append((p,v))
            power += v*v
        }
        result["pairs"] = String(pairs.count)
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
                guard span <= 0.035 else { error = .infinity; break }
                let x = (p.x-2016)/f
                let u = (r.rx + (next.rx-r.rx)*fraction)*f*(1+x*x)
                error += (v-u)*(v-u)
            }
            if error < best { best = error; delta = shift }
        }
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
            let key = "rolling.\(lens.rawValue)."
            UserDefaults.standard.set(readout,forKey: key+"readout")
            UserDefaults.standard.set(delta,forKey: key+"offset")
            result["status"] = "Saved empirical fit"
        }
        return result
    }
}
