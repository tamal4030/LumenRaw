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
        guard w > 8, h >= 8, CVPixelBufferGetBytesPerRowOfPlane(b,0) >= w * (ten ? 2 : 1) else { return }
        func edge(_ row: Int) -> Double? {
            let p = base.advanced(by: row*CVPixelBufferGetBytesPerRowOfPlane(b,0))
            func code(_ x: Int) -> Int {
                ten ? Int((p.loadUnaligned(fromByteOffset: x*2,as: UInt16.self) >> 6) >> 2) : Int(p.load(fromByteOffset: x,as: UInt8.self))
            }
            var weighted = 0.0, weight = 0.0
            for x in 4..<(w-4) {
                let gradient = Double(max(0,abs(code(x+3)-code(x-3))-25))
                weighted += Double(x)*gradient
                weight += gradient
            }
            return weight > 120 ? weighted/weight : nil
        }
        if let top = edge(h/8), let bottom = edge(7*h/8), let middle = edge(h/2) {
            edges.append(Point(t: sample.pts,x: middle,skew: (bottom-top)/0.75,
                               focal: Double(sample.k?.columns.0.x ?? 0)))
        }
    }

    func fit(_ lens: RearLens, shutter: Double, save: Bool) -> [String:String] {
        var result = ["probe":"3","edges":String(edges.count),"gyroSamples":String(rates.count),
                      "status":"Insufficient clean motion. Pan repeatedly across a single vertical edge."]
        guard edges.count > 40, rates.count > 100 else { return result }
        var pairs = [(Point,Double)]()
        var vv = 0.0, vs = 0.0, ss = 0.0
        for i in 1..<(edges.count-1) {
            let a = edges[i-1], b = edges[i+1]
            guard b.t > a.t, b.t-a.t < 0.1 else { continue }
            let v = (b.x-a.x)/(b.t-a.t)
            let p = edges[i]
            guard abs(v) > 80, abs(v) < 6000, abs(p.skew) < 180 else { continue }
            pairs.append((p,v))
            vv += v*v; vs += v*p.skew; ss += p.skew*p.skew
        }
        guard pairs.count > 30, ss > 0, vv > 0 else { return result }
        let readout = vs/vv
        let score = vs/sqrt(vv*ss)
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
                let u = (r.rx + (next.rx-r.rx)*fraction)*f
                error += (v-u)*(v-u)
            }
            if error < best { best = error; delta = shift }
        }
        result["T_ro_s"] = String(readout)
        result["ptsOffset_s"] = String(delta)
        result["rowCorrelation"] = String(score)
        result["gyroResidualPxPer30HzFrame"] = String(sqrt(best/Double(pairs.count))/30)
        if score > 0.8 && (0.001...0.032).contains(readout) && best/vv < 0.25 && abs(delta)<0.05 {
            guard save else { result["status"] = "Measured empirical fit"; return result }
            let key = "rolling.\(lens.rawValue)."
            UserDefaults.standard.set(readout,forKey: key+"readout")
            UserDefaults.standard.set(delta,forKey: key+"offset")
            result["status"] = "Saved empirical fit"
        }
        return result
    }
}
