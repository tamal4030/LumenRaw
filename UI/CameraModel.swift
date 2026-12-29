import AVFoundation
import Observation
import Photos
import SwiftUI

enum Panel: String, Identifiable {
    case review, diagnostics, logs
    var id: String { rawValue }
}

@MainActor
@Observable
final class CameraModel {
    let surface = PreviewSurface()
    let sensors = ViewfinderSensors()
    let album = PhotoAlbum()
    private let engine = CameraEngine()
    private let exporter = PhotoExporter()
    private var countdown: Task<Void, Never>?
    private var reticleTask: Task<Void, Never>?
    private var tuneTask: Task<Void, Never>?
    private let tick = UISelectionFeedbackGenerator()

    var plan = CapturePlan()
    var controls = Controls()
    var reading = Reading()
    var histogram: [UInt32] = []
    var scope = ScopeMode.off
    var peaking = false
    var zebras = false
    var grid = false
    var level = false
    var geotag = false
    var timer = 0
    var remaining = 0
    var panel: Panel?
    var drawer = false
    var dial: Dial?
    var active = false
    var busy = false
    var notice: String? {
        didSet { if let notice { LogStore.shared.warning(notice) } }
    }
    var problem: String? {
        didSet { if let problem { LogStore.shared.error(problem) } }
    }
    var retry = 0
    var reticle: CGPoint?
    var thumbnail: UIImage?
    var latest: AlbumItem?
    var locked: Bool { busy || remaining > 0 }

    func connect(_ enabled: Bool) async {
        active = false
        cancelTimer()
        sensors.track(false)
        if !enabled {
            tuneTask?.cancel()
            reticleTask?.cancel()
            await engine.stop()
            return
        }
        problem = nil
        if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .video)
        }
        guard !Task.isCancelled else { return }
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            problem = "Allow camera access in Settings to open the viewfinder."
            return
        }
        do {
            try await engine.start(plan.lens, controls: controls, surface: surface)
            guard !Task.isCancelled else { return }
            active = true
            sensors.track(geotag)
            Task { await refresh() }
            var misses = 0
            while !Task.isCancelled {
                if let sample = await engine.read() {
                    reading = sample
                    misses = 0
                } else if !busy {
                    misses += 1
                    if misses > 5 {
                        active = false
                        cancelTimer()
                        try await engine.start(plan.lens, controls: controls, surface: surface)
                        active = true
                        misses = 0
                    }
                }
                if scope != .off { histogram = surface.histogram() }
                try await Task.sleep(for: .milliseconds(100))
            }
        } catch {
            guard !Task.isCancelled else { return }
            active = false
            problem = error.localizedDescription
        }
    }

    func refresh() async {
        let first = await album.recent().first
        latest = first
        if let first { thumbnail = await album.thumbnail(first) } else { thumbnail = nil }
    }

    func switchLens(_ lens: RearLens) {
        guard !locked, lens != plan.lens else { return }
        tuneTask?.cancel()
        reticleTask?.cancel()
        active = false
        dial = nil
        reticle = nil
        plan.lens = lens
        plan.constrain()
        controls.constrain(lens)
        tick.selectionChanged()
    }

    func adjust(_ change: (inout Controls) -> Void) {
        guard !locked else { return }
        var next = controls
        change(&next)
        next.constrain(plan.lens)
        guard controls != next else { return }
        controls = next
        tick.selectionChanged()
        tuneTask?.cancel()
        tuneTask = Task {
            guard !Task.isCancelled else { return }
            do { try await engine.apply(next) } catch {
                guard !Task.isCancelled else { return }
                notice = error.localizedDescription
            }
        }
    }

    func meter(_ point: CGPoint, rotation: UInt32) {
        if drawer { drawer = false; return }
        guard active, !locked else { return }
        let sensor: CGPoint = switch rotation {
        case 1: CGPoint(x: point.y, y: 1 - point.x)
        case 2: CGPoint(x: 1 - point.x, y: 1 - point.y)
        case 3: CGPoint(x: 1 - point.y, y: point.x)
        default: point
        }
        reticle = point
        reticleTask?.cancel()
        reticleTask = Task {
            do {
                try await engine.apply(controls, point: sensor)
                try await Task.sleep(for: .milliseconds(1300))
                reticle = nil
            } catch is CancellationError {
            } catch { notice = error.localizedDescription }
        }
    }

    func cancelTimer() {
        countdown?.cancel()
        countdown = nil
        remaining = 0
    }

    func shutter() {
        if remaining > 0 { cancelTimer(); return }
        guard active, !busy, panel == nil else { return }
        drawer = false
        notice = nil
        countdown = Task {
            if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined {
                _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            }
            guard PhotoAlbum.authorized else {
                problem = "Allow Photos access in Settings to create the LumenRaw album and save pictures."
                return
            }
            guard !Task.isCancelled, active else { return }
            remaining = timer
            let deadline = ContinuousClock.now.advanced(by: .seconds(timer))
            while remaining > 0 {
                tick.selectionChanged()
                do {
                    try await Task.sleep(until: deadline.advanced(by: .seconds(1 - remaining)), clock: .continuous)
                } catch { return }
                remaining -= 1
            }
            guard active, !Task.isCancelled, !busy else { return }
            countdown = nil
            busy = true
            let background = UIApplication.shared.beginBackgroundTask(withName: "Save photograph")
            defer {
                busy = false
                if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
            }
            do {
                let fix = geotag ? sensors.position : nil
                let still = try await engine.take(plan, controls: controls, orientation: sensors.orientation, location: fix)
                try await exporter.save(still, into: album)
                if geotag && fix == nil { notice = "Saved without GPS. No recent location fix." }
                await refresh()
            } catch {
                LogStore.shared.error("Capture/export \(plan.format.label) | \(error.localizedDescription)")
                notice = "Photo not saved. \(error.localizedDescription)"
            }
        }
    }
}
