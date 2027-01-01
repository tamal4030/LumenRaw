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

    init(_ a: [Double],_ b: [Double],phase: Int,dark: Bool) {
        var signal = [Double](), delta = [Double]()
        for y in 0..<64 {
            for x in 0..<64 {
                let i = (2*y+phase/2)*128 + 2*x+phase%2
                signal.append(0.5*(a[i]+b[i]))
                delta.append(a[i]-b[i])
            }
        }
        var keep = [Bool](repeating: true,count: signal.count)
        if dark {
            // Identify hot sites by the pair MEAN. Clipping differences
            // directly would bias the temporal variance downward.
            let median = signal.sorted()[2048]
            let deviation = signal.map { abs($0-median) }
            let cutoff = max(1.0/14268,3*deviation.sorted()[2048])
            keep = deviation.map { $0 <= cutoff }
        }
        let indices = signal.indices.filter { keep[$0] }
        n = indices.count
        maximum = signal.max() ?? 0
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
        return failed
    }

    func valid(clip: Double) -> Bool {
        mean >= 0.02 && mean <= 0.60 && mean < 0.70*clip && maximum < clip &&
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
