import CoreLocation
import CoreMotion
import Observation

@MainActor
@Observable
final class ViewfinderSensors: NSObject, CLLocationManagerDelegate {
    private let motion = CMMotionManager()
    private let gps = CLLocationManager()
    private var tracking = false
    private(set) var roll: Double?
    private(set) var orientation = 6
    private(set) var gpsStatus = "Off"
    private var latest: CLLocation?

    override init() {
        super.init()
        gps.desiredAccuracy = kCLLocationAccuracyBest
        gps.delegate = self
    }

    func run() async {
        guard motion.isDeviceMotionAvailable else { return }
        motion.deviceMotionUpdateInterval = 1 / 30
        motion.startDeviceMotionUpdates()
        defer { motion.stopDeviceMotionUpdates() }
        while !Task.isCancelled {
            if let gravity = motion.deviceMotion?.gravity {
                let x = gravity.x
                let y = gravity.y
                if hypot(x, y) > 0.32 {
                    if abs(x) > abs(y) + 0.12 { orientation = x < 0 ? 1 : 3 }
                    if abs(y) > abs(x) + 0.12 { orientation = y < 0 ? 6 : 8 }
                    let angle = atan2(x, -y)
                    roll = angle - (angle / (.pi / 2)).rounded() * (.pi / 2)
                } else {
                    roll = nil
                }
            }
            try? await Task.sleep(for: .milliseconds(33))
        }
    }

    func track(_ enabled: Bool) {
        tracking = enabled
        guard enabled else {
            gps.stopUpdatingLocation()
            latest = nil
            gpsStatus = "Off"
            return
        }
        switch gps.authorizationStatus {
        case .notDetermined: gps.requestWhenInUseAuthorization()
        case .authorizedWhenInUse, .authorizedAlways:
            gpsStatus = "Locating"
            gps.startUpdatingLocation()
        default: gpsStatus = "Denied"
        }
    }

    var position: Position? {
        guard tracking, let fix = latest,
              gps.authorizationStatus == .authorizedWhenInUse || gps.authorizationStatus == .authorizedAlways else { return nil }
        return Position(latitude: fix.coordinate.latitude, longitude: fix.coordinate.longitude,
                        altitude: fix.verticalAccuracy >= 0 ? fix.altitude : nil,
                        accuracy: fix.horizontalAccuracy, date: fix.timestamp, now: Date())
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in if tracking { track(true) } }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let fix = locations.last
        Task { @MainActor in
            guard tracking else { return }
            latest = fix
            gpsStatus = position == nil ? "Locating" : "Ready"
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in
            latest = nil
            if tracking { gpsStatus = "No fix" }
        }
    }
}
