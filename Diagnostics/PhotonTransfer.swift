import Foundation

/// Measurements on one 64x64 CFA plane. Lag one means one site of
/// the same color in either direction. Keep the two greens independent.
struct PhotonTransfer {
    let mean: Double
    let variance: Double
    let rhoX: Double
    let rhoY: Double
    let drift: Double
    let n: Int
    let maximum: Double
    let minimum: Double
    let median: Double
    let mad: Double
    let cutoff: Double
    let rejectedLow: Int
    let rejectedHigh: Int
    let invalid: Int

    init(_ a: [Double],_ b: [Double],phase: Int,dark: Bool) {
        var signal = [Double](), delta = [Double]()
        for y in 0..<64 {
            for x in 0..<64 {
                let i = (2*y+phase/2)*128 + 2*x+phase%2
                signal.append(0.5*(a[i]+b[i]))
                delta.append(a[i]-b[i])
            }
        }
        let finite = signal.indices.filter { signal[$0].isFinite && delta[$0].isFinite }
        let values = finite.map { signal[$0] }
        invalid = signal.count-finite.count
        minimum = values.min() ?? .nan
        maximum = values.max() ?? .nan
        let middle = dark && !values.isEmpty ? values.sorted()[values.count/2] : 0
        let spread = dark && !values.isEmpty ? values.map { abs($0-middle) }.sorted()[values.count/2] : 0
        // Use the pair mean only. Truncating differences would bias the
        // temporal noise estimate. A quantized median can have zero MAD.
        // Keep two sensor DN (eight quarter-DN steps) on the 4095-528 range.
        let limit = dark ? max(2.0/3567.0,3*spread) : Double.infinity
        median = middle
        mad = spread
        cutoff = limit
        rejectedLow = values.filter { middle-$0 > limit }.count
        rejectedHigh = values.filter { $0-middle > limit }.count
        var keep = [Bool](repeating: false,count: signal.count)
        for i in finite { keep[i] = abs(signal[i]-middle) <= limit }
        let indices = signal.indices.filter { keep[$0] }
        n = indices.count
        let count = Double(max(n,1))
        let mu = indices.reduce(0.0) { $0+signal[$1] }/count
        let bias = indices.reduce(0.0) { $0+delta[$1] }/count
        mean = mu
        drift = abs(bias)/max(mu,1e-8)
        var energy = 0.0, xx = 0.0, yy = 0.0
        var nx = 0.0, ny = 0.0
        for i in indices {
            let v = delta[i]-bias
            energy += v*v
            if i%64 > 0 && keep[i-1] { xx += v*(delta[i-1]-bias); nx += 1 }
            if i >= 64 && keep[i-64] { yy += v*(delta[i-64]-bias); ny += 1 }
        }
        variance = 0.5*energy/max(1,count-1)
        rhoX = xx*count/max(1e-24,energy*nx)
        rhoY = yy*count/max(1e-24,energy*ny)
    }

    static let darkThresholds = "finite variance > 0, abs(mean) < 0.015, n > 3500"
    var darkFailures: [String] {
        var failed = [String]()
        if !variance.isFinite || variance <= 0 { failed.append("variance") }
        if !mean.isFinite || abs(mean) >= 0.015 { failed.append("mean") }
        if n <= 3500 { failed.append("n") }
        if invalid > 0 { failed.append("nonfinite") }
        return failed
    }

    func valid(clip: Double) -> Bool {
        invalid == 0 && mean >= 0.02 && mean <= 0.60 && mean < 0.70*clip && maximum < clip &&
            variance > 0 && drift <= 0.01 && max(abs(rhoX),abs(rhoY)) <= 0.05
    }

    // Fixed independently measured intercept. For Gaussian temporal
    // differences Var(sample variance) = 2*variance^2/(n-1).
    static func fit(_ values: [Self],floor: Double) -> Double? {
        guard values.count == 8, floor > 0, values.last!.mean > 10*values.first!.mean else { return nil }
        var slope = values.last!.variance/values.last!.mean
        for _ in 0..<4 {
            var xy = 0.0, xx = 0.0
            for p in values {
                let v = slope*p.mean+floor
                let w = Double(p.n-1)/(2*v*v)
                xy += w*p.mean*(p.variance-floor)
                xx += w*p.mean*p.mean
            }
            slope = xy/xx
            guard slope.isFinite, slope > 0 else { return nil }
        }
        guard values.allSatisfy({ abs($0.variance / (slope * $0.mean + floor) - 1) < 0.15 }) else { return nil }
        return slope
    }
}
