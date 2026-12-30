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

    var primed: Bool { head.value.load(ordering: .acquiring) >= 8 }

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
    func start() async {
        guard manager.isDeviceMotionAvailable else { return }
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInteractive
        manager.deviceMotionUpdateInterval = 0.01
        manager.startDeviceMotionUpdates(to: queue) { @Sendable [ring] data,_ in
            if let data { ring.receive(data) }
        }
        // Establish a history before the first reference frame. If motion
        // is denied, a bounded wait leaves the visual solver available.
        for _ in 0..<15 {
            if ring.primed || Task.isCancelled { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
    func stop() { manager.stopDeviceMotionUpdates() }
}

struct GyroAligner {
    private var history: [LrawGyroSample] = []
    private var reference: (simd_quatd,simd_double3x3)?
    private var gravityReference = SIMD3<Double>.zero
    private var referenceTime = 0.0
    private var bypass = TripodBypass()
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
        // Use samples at the frame time even when the worker is draining
        // a backlog. Never infer stillness from stale or missing IMU data.
        let window = history.filter { abs($0.timestampHostSec-mid) <= 0.06 }
        guard (first || reference != nil), window.count >= 4,
              let oldest = history.first, let newest = history.last,
              oldest.timestampHostSec <= mid, newest.timestampHostSec >= mid else {
            rms = 0
            bypass = TripodBypass()
            let out = destination.contents().advanced(by: offsetBytes).assumingMemoryBound(to: Float.self)
            for row in 0..<3024 {
                for j in 0..<9 { out[row*9+j] = j.isMultiple(of: 4) ? 1 : 0 }
            }
            return !first
        }
        var angular = 0.0, linear = 0.0
        var gravity = SIMD3<Double>.zero
        for s in window {
            let a = SIMD3<Double>(Double(s.ax),Double(s.ay),Double(s.az))
            angular += s.rx*s.rx + s.ry*s.ry + s.rz*s.rz
            linear += simd_dot(a,a)
            gravity += SIMD3(Double(s.gx),Double(s.gy),Double(s.gz))
        }
        let n = Double(window.count)
        rms = sqrt(angular/n)
        let acceleration = sqrt(linear/n)
        gravity /= n
        if first {
            reference = (attitude(mid),k)
            gravityReference = gravity
            referenceTime = mid
        }
        guard !first, let ref = reference else { return false }
        let drift = simd_length(gravity-gravityReference)
        let similarity = abs(simd_dot(attitude(mid).vector,ref.0.vector))
        let focal = max(f,k.columns.0.x,k.columns.1.y)
        if bypass.update(age: mid-referenceTime,angular: rms,drift: drift,acceleration: acceleration,
                         poseDot: similarity,focal: focal) { return false }
        // The AV connection is fixed at 0 degrees in every UI orientation.
        // D maps device -> sensor. Only the presentation pass rotates to the UI.
        let d = LongMath.cameraFromDevice
        let left = k*d
        let right = d.transpose*ref.1.inverse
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
