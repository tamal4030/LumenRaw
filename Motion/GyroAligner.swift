import CoreMotion
import Foundation
import Metal
import Synchronization
import simd

private final class Cursor: Sendable {
    let value = Atomic<Int>(0)
    private let padding = (SIMD64<UInt8>.zero, SIMD64<UInt8>.zero)
}

/// Exactly one CoreMotion producer, one serial alignment consumer. A full ring
/// drops the newest measurement instead of overwriting data under the reader.
final class MotionRing: @unchecked Sendable {
    private let storage = UnsafeMutablePointer<LrawGyroSample>.allocate(capacity: 2048)
    private let head = Cursor()
    private let tail = Cursor()
    private var bias = SIMD3<Double>.zero
    deinit { storage.deallocate() }

    func receive(_ m: CMDeviceMotion) {
        let i = head.value.load(ordering: .relaxed)
        guard i-tail.value.load(ordering: .acquiring) < 2048 else { return }
        let q = m.attitude.quaternion
        let r = m.rotationRate
        let rate = SIMD3(r.x,r.y,r.z)
        if simd_length(rate) < 0.003 { bias += (rate-bias)*0.02 }
        let g = m.gravity, a = m.userAcceleration
        var s = LrawGyroSample()
        s.timestampHostSec = m.timestamp
        s.qx = q.x; s.qy = q.y; s.qz = q.z; s.qw = q.w
        s.rx = r.x-bias.x; s.ry = r.y-bias.y; s.rz = r.z-bias.z
        s.gx = Float(g.x); s.gy = Float(g.y); s.gz = Float(g.z)
        s.ax = Float(a.x); s.ay = Float(a.y); s.az = Float(a.z)
        s.flags = 1
        storage[i & 2047] = s
        head.value.store(i+1,ordering: .releasing)
    }

    func drain() -> [LrawGyroSample] {
        let i = tail.value.load(ordering: .relaxed)
        let end = head.value.load(ordering: .acquiring)
        let result = (i..<end).map { storage[$0 & 2047] }
        tail.value.store(end,ordering: .releasing)
        return result
    }
}

actor MotionEngine {
    private let manager = CMMotionManager()
    private let queue = OperationQueue()
    nonisolated let ring = MotionRing()
    func start() {
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInteractive
        manager.deviceMotionUpdateInterval = 0.01
        manager.startDeviceMotionUpdates(to: queue) { @Sendable [ring] data,_ in
            if let data { ring.receive(data) }
        }
    }
    func stop() { manager.stopDeviceMotionUpdates() }
}

struct GyroAligner {
    private var history: [LrawGyroSample] = []
    private var reference: (simd_quatd,simd_double3x3)?
    private var still = false
    private var stationaryFrames = 0
    private(set) var rms = 0.0

    private func attitude(_ time: Double) -> simd_quatd {
        func q(_ s: LrawGyroSample) -> simd_quatd {
            simd_quatd(ix: s.qx,iy: s.qy,iz: s.qz,r: s.qw).normalized
        }
        var l = 0, r = history.count-1
        while l+1 < r {
            let m = (l+r)/2
            if history[m].timestampHostSec <= time { l=m } else { r=m }
        }
        let a = history[l], b = history[r]
        let f = (time-a.timestampHostSec)/max(b.timestampHostSec-a.timestampHostSec,1e-8)
        return simd_slerp(q(a),q(b),f.bounded(0...1))
    }

    mutating func table(_ samples: [LrawGyroSample], pts: Double, shutter: Double, lens: RearLens,
                        intrinsics: simd_float3x3?, destination: MTLBuffer, first: Bool, offsetBytes: Int = 0) -> Bool {
        history.append(contentsOf: samples)
        if history.count > 256 { history.removeFirst(history.count-256) }
        guard history.count >= 2 else {
            // A denied or late motion stream still gets the visual solve.
            let out = destination.contents().advanced(by: offsetBytes).assumingMemoryBound(to: Float.self)
            for row in 0..<3024 {
                for j in 0..<9 { out[row*9+j] = j.isMultiple(of: 4) ? 1 : 0 }
            }
            return !first
        }
        let recent = history.suffix(12)
        let energy = recent.reduce(0.0) { sum, sample in
            sum + sample.rx * sample.rx + sample.ry * sample.ry + sample.rz * sample.rz
        }
        rms = sqrt(energy / Double(recent.count))
        stationaryFrames = rms < 0.003 ? stationaryFrames+1 : 0
        if stationaryFrames >= 4 { still = true }
        if rms > 0.006 { still = false }
        let f: Double = lens == .wide ? 2980 : 1485
        // The video clean aperture is already 4032 wide (no UW overscan).
        let k = intrinsics.map { m in
            simd_double3x3(columns: (SIMD3<Double>(m.columns.0),SIMD3<Double>(m.columns.1),SIMD3<Double>(m.columns.2)))
        } ??
            simd_double3x3(columns: (SIMD3(f,0,0),SIMD3(0,f,0),SIMD3(2016,1512,1)))
        let prefix = "rolling.\(lens.rawValue)."
        let offset = UserDefaults.standard.double(forKey: prefix+"offset")
        let measured = UserDefaults.standard.double(forKey: prefix+"readout")
        let readout = measured > 0 ? measured : 0.012
        let mid = pts+offset+shutter*0.5
        if first || reference == nil { reference = (attitude(mid),k) }
        guard !first, let ref = reference else { return false }
        // Low angular velocity does not imply the camera returned to its
        // original pose. Only bypass the warp within a quarter pixel of it.
        if still {
            let similarity = abs(simd_dot(attitude(mid).vector,ref.0.vector))
            if similarity >= cos(0.125 / f) { return false }
        }
        // The AV connection is fixed at 0 degrees in every UI orientation.
        // D maps device -> sensor. Only the presentation pass rotates to the UI.
        let d = simd_double3x3(diagonal: SIMD3(1,-1,-1))
        let left = k*d
        let right = d*ref.1.inverse
        let out = destination.contents().advanced(by: offsetBytes).assumingMemoryBound(to: Float.self)
        for y in 0..<3024 {
            let time = LongMath.midRow(ptsHost: pts,offset: offset,exposure: shutter,
                                       readout: readout,y: y,height: 3024)
            let relative = attitude(time).inverse * ref.0
            let h = LongMath.projectRotation(relative,destination: left,sourceInverse: right)
            for i in 0..<3 {
                out[y*9+i*3] = Float(h[0][i])
                out[y*9+i*3+1] = Float(h[1][i])
                out[y*9+i*3+2] = Float(h[2][i])
            }
        }
        return true
    }
}
