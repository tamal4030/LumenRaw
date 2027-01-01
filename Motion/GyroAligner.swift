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

    func receive(_ m: CMDeviceMotion, handheldVideo: Bool) {
        let i = head.value.load(ordering: .relaxed)
        guard i-tail.value.load(ordering: .acquiring) < 2048 else { return }
        let q = m.attitude.quaternion
        let r = m.rotationRate
        let rate = SIMD3(r.x,r.y,r.z)
        // DeviceMotion rates are calibrated. Learning an extra bias from
        // small rates would erase a sustained slow pan from the integral.
        if !handheldVideo && simd_length(rate) < 0.003 { bias += (rate-bias)*0.02 }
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

    func drain(through end: Double, budget: Double) -> [LrawGyroSample] {
        var result = drain()
        guard budget > 0, primed else { return result }
        let deadline = ProcessInfo.processInfo.systemUptime + budget
        while (result.last?.timestampHostSec ?? -.infinity) < end,
              ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: 0.001)
            result.append(contentsOf: drain())
        }
        return result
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
    func start(handheldVideo: Bool = false) async {
        guard manager.isDeviceMotionAvailable else { return }
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInteractive
        manager.deviceMotionUpdateInterval = 1 / MotionWindow.requestedHz
        manager.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: queue) { @Sendable [ring] data,_ in
            if let data { ring.receive(data,handheldVideo: handheldVideo) }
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
    private var path = GyroPath()
    private var referenceRows = [simd_quatd]()
    private var referenceK = matrix_identity_double3x3
    private var referenceGeneration = -1
    private var gravityReference = SIMD3<Double>.zero
    private var referenceTime = 0.0
    private var bypass = TripodBypass()
    private(set) var rms = 0.0
    private(set) var smear: Double?
    private(set) var visualOnly = false
    private(set) var liveK = false
    private(set) var measuredReadout = false

    static func coverageEnd(pts: Double, shutter: Double, lens: RearLens) -> Double {
        let prefix = "rolling.\(lens.rawValue)."
        let delay = UserDefaults.standard.double(forKey: prefix+"offset")
        let measured = UserDefaults.standard.double(forKey: prefix+"readout")
        let valid = (0.001...0.032).contains(measured) && abs(delay)<0.05
        return pts + (valid ? delay : 0) + max(shutter,0.5*(shutter+(valid ? measured : 0.012)))
    }

    mutating func append(_ samples: [LrawGyroSample]) {
        path.append(samples)
        history.append(contentsOf: samples)
        if history.count > 512 { history.removeFirst(history.count-512) }
    }

    mutating func table(pts: Double, shutter: Double, lens: RearLens,
                        intrinsics: simd_float3x3?, destination: MTLBuffer, first: Bool, offsetBytes: Int) -> Bool {
        let f: Double = lens == .wide ? 2980 : 1485
        var k = simd_double3x3(columns: (SIMD3(f,0,0),SIMD3(0,f,0),SIMD3(2016,1512,1)))
        liveK = false
        if let m = intrinsics {
            let candidate = simd_double3x3(columns: (SIMD3<Double>(m.columns.0),SIMD3<Double>(m.columns.1),SIMD3<Double>(m.columns.2)))
            let a = candidate.columns.0, b = candidate.columns.1, c = candidate.columns.2
            if abs(a.x-f)<0.4*f, abs(b.y-f)<0.4*f, abs(c.x-2016)<400, abs(c.y-1512)<300,
               a.z == 0, b.z == 0, c.z == 1, abs(a.y)<1, abs(b.x)<1 {
                k = candidate
                liveK = true
            }
        }
        let focal = max(k.columns.0.x,k.columns.1.y)
        let prefix = "rolling.\(lens.rawValue)."
        let delay = UserDefaults.standard.double(forKey: prefix+"offset")
        let measured = UserDefaults.standard.double(forKey: prefix+"readout")
        measuredReadout = (0.001...0.032).contains(measured) && abs(delay)<0.05
        let readout = measuredReadout ? measured : 0.012
        let mid = pts+(measuredReadout ? delay : 0)+shutter*0.5
        let out = destination.contents().advanced(by: offsetBytes).assumingMemoryBound(to: Float.self)
        let window = history.filter { abs($0.timestampHostSec-mid) <= 0.06 }
        rms = 0
        smear = path.smear(start: mid-shutter*0.5,duration: shutter,focal: focal)
        // Rejected candidates never establish the rolling reference. If the
        // accepted first frame lacks gyro coverage, keep all seeds visual.
        if first { referenceGeneration = -1 }
        visualOnly = false
        if (smear ?? 0) > LongMath.blurLimit { return true }
        visualOnly = true
        guard window.count >= 4, let pose = path.pose(at: mid),
              path.pose(at: mid-readout*0.5) != nil, path.pose(at: mid+readout*0.5) != nil,
              first || referenceGeneration == path.generation else {
            bypass = TripodBypass()
            if !first {
                for row in 0..<3024 {
                    for j in 0..<9 { out[row*9+j] = j.isMultiple(of: 4) ? 1 : 0 }
                }
            }
            return !first
        }
        visualOnly = false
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
        gravity /= n
        if first {
            gravityReference = gravity
            referenceTime = mid
            referenceK = k
            referenceGeneration = path.generation
            referenceRows.removeAll(keepingCapacity: true)
            referenceRows.reserveCapacity(3024)
        } else {
            let similarity = abs(simd_dot(pose.vector,referenceRows[1512].vector))
            if bypass.update(age: mid-referenceTime,angular: rms,drift: simd_length(gravity-gravityReference),
                             acceleration: sqrt(linear/n),poseDot: similarity,focal: focal),
               (smear ?? .infinity) < 0.25, k.columns.2 == referenceK.columns.2,
               k.columns.0 == referenceK.columns.0, k.columns.1 == referenceK.columns.1 { return false }
        }
        // Both frames are rolling. Gather on the reference sensor grid,
        // independently of UI rotation. Offset is already included in mid.
        let d = LongMath.cameraFromDevice
        let left = k*d, right = d.transpose*referenceK.inverse
        for y in 0..<3024 {
            let time = mid+(Double(y)/3024-0.5)*readout
            // The two endpoint guards above prove the whole interval is covered.
            let row = path.pose(at: time) ?? pose
            if first { referenceRows.append(row); continue }
            let h = LongMath.projectRotation(row.inverse * referenceRows[y],destination: left,sourceInverse: right)
            for i in 0..<3 {
                out[y*9+i*3] = Float(h[0][i])
                out[y*9+i*3+1] = Float(h[1][i])
                out[y*9+i*3+2] = Float(h[2][i])
            }
        }
        return !first
    }
}
