import Foundation
import simd

/// Body rates are in device axes. Multiplication on the right advances
/// device-to-world attitude. Retain the integrated prefix when trimming.
struct GyroPath {
    private struct Knot {
        let time: Double
        let rate: SIMD3<Double>
        let pose: simd_quatd
    }
    private var knots = [Knot]()
    private(set) var generation = 0

    private func advance(_ a: Knot, _ b: SIMD3<Double>, _ dt: Double) -> simd_quatd {
        let rotation = (a.rate+b)*(0.5*dt)
        let angle = simd_length(rotation)
        guard angle > 1e-15 else { return a.pose }
        return (a.pose * simd_quatd(angle: angle,axis: rotation/angle)).normalized
    }

    mutating func append(_ samples: [LrawGyroSample]) {
        for s in samples {
            let t = s.timestampHostSec
            let rate = SIMD3(s.rx,s.ry,s.rz)
            guard t.isFinite, simd_length(rate).isFinite else { continue }
            var pose = simd_quatd(ix: 0,iy: 0,iz: 0,r: 1)
            if let a = knots.last {
                let dt = t-a.time
                guard dt > 0 else { continue }
                if dt > 0.035 {
                    // A missing interval cannot be integrated or bridged by
                    // a clamped pose. Fall back to visual registration.
                    generation += 1
                    knots.removeAll(keepingCapacity: true)
                } else { pose = advance(a,rate,dt) }
            }
            knots.append(Knot(time: t,rate: rate,pose: pose))
        }
        if knots.count > 512 { knots.removeFirst(knots.count-512) }
    }

    private func point(_ time: Double) -> Knot? {
        guard let start = knots.first, let end = knots.last, knots.count >= 2,
              time >= start.time, time <= end.time else { return nil }
        var l = 0, r = knots.count-1
        while l+1 < r {
            let m = (l+r)/2
            if knots[m].time <= time { l=m } else { r=m }
        }
        let a = knots[l], b = knots[r]
        let dt = time-a.time
        let rate = a.rate+(b.rate-a.rate)*(dt/(b.time-a.time))
        return Knot(time: time,rate: rate,pose: advance(a,rate,dt))
    }

    func pose(at time: Double) -> simd_quatd? { point(time)?.pose }

    // Trapezoidal integral of angular speed over the shutter, including
    // fractional endpoints. Opposite excursions must not cancel. Use the
    // RMS image radius for roll, which does not move the principal point.
    func smear(start: Double, duration: Double, focal: Double) -> Double? {
        let end = start+duration
        guard duration > 0, var a = point(start), let last = point(end) else { return nil }
        func speed(_ v: SIMD3<Double>) -> Double {
            simd_length(SIMD3(v.x*focal,v.y*focal,v.z*sqrt((4032.0*4032+3024.0*3024)/12)))
        }
        var distance = 0.0
        for b in knots where b.time > start && b.time < end {
            distance += (speed(a.rate)+speed(b.rate))*0.5*(b.time-a.time)
            a = b
        }
        return distance+(speed(a.rate)+speed(last.rate))*0.5*(end-a.time)
    }
}
