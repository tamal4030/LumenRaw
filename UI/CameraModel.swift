import AVFoundation
import AudioToolbox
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

    var longMode = false
    var long = LongSettings() {
        didSet {
            if oldValue.style != long.style || oldValue.raw != long.raw { calibratedReading = nil }
        }
    }
    private var alternatePlan = CapturePlan(format: .heic)
    private var alternateControls = Controls()
    private var exposure: ExposureControl?
    var recording: Bool { exposure != nil }
    var calibrating = false
    var elapsed = 0.0
    var frameCount = 0
    var motionRMS = 0.0
    var needsDark = false
    var recovery = false
    private var calibratedReading: Reading?
    private var backgroundID = UIBackgroundTaskIdentifier.invalid
    private let power = ExposurePower()
    var plan = CapturePlan()
    var lookCaption: String {
        if plan.high { return "48 MP uses the camera’s processed image." }
        if plan.format == .raw { return "Applies to 12 MP TIFF, HEIC and JPEG. RAW stays native." }
        return plan.look == .natural ? "Lifted shadows and a soft highlight roll-off." : "Neutral color and linear midtones for grading."
    }
    var controls = Controls()
    var reading = Reading()
    var histogram: [UInt32] = []
    var scope = ScopeMode.off
    var peaking = Peaking.auto
    var trimming = false
    var loupe = false
    var focusPoint = CGPoint(x: 0.5, y: 0.5)
    var lockConfirmed = false
    var rotation: UInt32 = 1
    private var loupeTask: Task<Void, Never>?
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
    var cameraReleased = false
    private var refreshID = UUID()
    var busy = false
    private var statusTask: Task<Void, Never>?
    var status: String?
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
        cameraReleased = false
        controls.hold = false
        lockConfirmed = false
        endTrim(immediate: true)
        reticleTask?.cancel()
        reticle = nil
        cancelTimer()
        sensors.track(false)
        if !enabled {
            interrupt()
            tuneTask?.cancel()
            reticleTask?.cancel()
            await engine.stop()
            if !Task.isCancelled { cameraReleased = true }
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
            if !busy { recovery = await CheckpointStore.shared.available() }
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
                        guard !Task.isCancelled else { return }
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
        let request = UUID()
        refreshID = request
        let first = await album.recent().first
        let next: UIImage?
        if let first { next = await album.thumbnail(first) } else { next = nil }
        guard refreshID == request else { return }
        latest = first
        thumbnail = next
    }

    func switchLens(_ lens: RearLens) {
        guard !locked, lens != plan.lens else { return }
        tuneTask?.cancel()
        reticleTask?.cancel()
        active = false
        dial = nil
        reticle = nil
        focusPoint = CGPoint(x: 0.5, y: 0.5)
        calibratedReading = nil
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
        if controls.hold {
            reticleTask?.cancel()
            reticle = nil
            lockConfirmed = false
            next.hold = false
        }
        calibratedReading = nil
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

    func beginTrim() {
        guard plan.lens == .wide, !locked, !trimming else { return }
        loupeTask?.cancel()
        trimming = true
        loupe = true
    }

    func endTrim(immediate: Bool = false) {
        trimming = false
        loupeTask?.cancel()
        if immediate { loupe = false; return }
        loupeTask = Task {
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.18)) { loupe = false }
        }
    }

    func meter(_ point: CGPoint, hold: Bool) {
        if drawer { drawer = false; return }
        if remaining > 0 { cancelTimer(); return }
        guard active, !locked, !hold || plan.lens == .wide else { return }
        let sensor = FinderGeometry.sensor(point, rotation: rotation)
        calibratedReading = nil
        focusPoint = sensor
        reticle = sensor
        tuneTask?.cancel()
        reticleTask?.cancel()
        controls.focus = nil
        controls.hold = hold
        lockConfirmed = false
        if hold {
            controls.iso = nil
            controls.shutter = nil
        }
        let requested = controls
        reticleTask = Task {
            do {
                try Task.checkCancellation()
                try await engine.apply(requested, point: sensor)
                if hold {
                    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
                    while !(await engine.lockSettled()) {
                        guard ContinuousClock.now < deadline else { throw CameraFailure("AE/AF did not settle.") }
                        try await Task.sleep(for: .milliseconds(40))
                    }
                    try Task.checkCancellation()
                    lockConfirmed = true
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
                try await Task.sleep(for: .milliseconds(1300))
                reticle = nil
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                controls.hold = false
                reticle = nil
                notice = error.localizedDescription
                try? await engine.apply(controls)
            }
        }
    }

    func cancelTimer() {
        countdown?.cancel()
        countdown = nil
        remaining = 0
    }

    func shutter() {
        if recording {
            if calibrating { cancelExposure(); return }
            backgroundSave()
            exposure?.end(.stop)
            return
        }
        if remaining > 0 { cancelTimer(); return }
        guard active, !busy, panel == nil, countdown == nil, !recovery, !needsDark else { return }
        drawer = false
        notice = nil
        countdown = Task {
            if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined {
                _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            }
            guard !Task.isCancelled else { return }
            guard PhotoAlbum.authorized else {
                countdown = nil
                problem = "Allow Photos access in Settings to create the LumenRaw album and save pictures."
                return
            }
            guard active, panel == nil else { countdown = nil; return }
            remaining = timer
            let deadline = ContinuousClock.now.advanced(by: .seconds(timer))
            while remaining > 0 {
                tick.selectionChanged()
                AudioServicesPlaySystemSound(1104)
                do {
                    try await Task.sleep(until: deadline.advanced(by: .seconds(1 - remaining)), clock: .continuous)
                } catch { return }
                remaining -= 1
            }
            guard !Task.isCancelled else { return }
            countdown = nil
            guard active, !busy, panel == nil else { return }
            if longMode {
                busy = true
                let incomplete = await CheckpointStore.shared.available()
                busy = false
                if incomplete { recovery = true; return }
                await runLong(long)
                return
            }
            busy = true
            let background = UIApplication.shared.beginBackgroundTask(withName: "Save photograph")
            defer {
                busy = false
                if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
            }
            do {
                let fix = geotag ? sensors.position : nil
                let still = try await engine.take(plan, controls: controls, orientation: rotation.isMultiple(of: 2) ? FinderGeometry.exif(rotation) : sensors.orientation, location: fix)
                let delivered = try await exporter.save(still, into: album)
                statusTask?.cancel()
                status = still.shot.plan.deliveryNotice(delivered)
                if let status {
                    LogStore.shared.notice(status)
                    statusTask = Task {
                        try? await Task.sleep(for: .seconds(3))
                        if !Task.isCancelled { self.status = nil }
                    }
                }
                if geotag && fix == nil { notice = "Saved without GPS. No recent location fix." }
                await refresh()
            } catch {
                LogStore.shared.error("Capture/export \(plan.formatLabel) | \(error.localizedDescription)")
                notice = "Photo not saved. \(error.localizedDescription)"
            }
        }
    }
}

extension CameraModel {
    func resetLongControls() {
        calibratedReading = nil
        adjust { $0 = Controls() }
        dial = nil
    }

    func selectMode(_ isLong: Bool) {
        guard !locked, longMode != isLong else { return }
        let lens = plan.lens
        let previousPlan = plan
        let previousControls = controls
        plan = alternatePlan
        alternatePlan = previousPlan
        plan.lens = lens
        plan.constrain()
        controls = alternateControls
        alternateControls = previousControls
        controls.hold = false
        controls.constrain(lens)
        longMode = isLong
        tick.selectionChanged()
        calibratedReading = nil
        dial = nil
        endTrim(immediate: true)
        reticleTask?.cancel()
        reticle = nil
        lockConfirmed = false
        tuneTask?.cancel()
        tuneTask = Task {
            do { try await engine.apply(controls) } catch { notice = error.localizedDescription }
        }
    }

    func cancelExposure() {
        exposure?.end(.discard)
        power.restore()
    }

    private func backgroundSave() {
        if backgroundID == .invalid {
            backgroundID = UIApplication.shared.beginBackgroundTask(withName: "Finalize long exposure") { [weak self] in
                Task { @MainActor in self?.endBackgroundSave() }
            }
        }
    }

    private func endBackgroundSave() {
        if backgroundID != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundID)
            backgroundID = .invalid
        }
    }

    func interrupt() {
        guard let exposure else { return }
        backgroundSave()
        exposure.end(.interrupted)
        power.restore()
    }

    func cancelDarkPrompt() {
        needsDark = false
        calibratedReading = nil
    }

    func calibrate() {
        guard !locked else { return }
        var opt = long
        opt.calibration = true
        Task { await runLong(opt) }
    }

    func recover(_ save: Bool) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                if save {
                    let image = try await CheckpointStore.shared.recover()
                    try await exporter.saveLong(image,into: album)
                    await refresh()
                }
                await CheckpointStore.shared.clear()
            } catch { notice = error.localizedDescription }
        }
    }

    private func runLong(_ opt: LongSettings) async {
        guard !busy, active, panel == nil, !Task.isCancelled,
              UIApplication.shared.applicationState == .active else { return }
        busy = true
        status = nil
        tuneTask?.cancel()
        reticleTask?.cancel()
        reticle = nil
        let control = ExposureControl()
        exposure = control
        calibrating = opt.calibration
        elapsed = 0
        frameCount = 0
        motionRMS = 0
        dial = nil
        endTrim(immediate: true)
        power.start()
        let hud = Task {
            while !Task.isCancelled && control.exit == .running {
                let progress = control.progress
                elapsed = progress.elapsed
                motionRMS = progress.rms
                frameCount = progress.count
                if elapsed >= 5 && opt.longRun && !opt.calibration { power.dim() }
                let battery = UIDevice.current.batteryLevel
                if !opt.calibration && opt.seconds == 0 && battery >= 0 && battery < 0.08 { control.end(.stop) }
                do { try await Task.sleep(for: .seconds(1/min(opt.hudHz,CapturePressure.current.hz))) }
                catch { return }
            }
            if !Task.isCancelled {
                if control.exit == .interrupted { backgroundSave() }
                power.restore()
            }
        }
        defer {
            hud.cancel()
            power.restore()
            exposure = nil
            if opt.calibration && (control.exit != .stop || control.progress.count != 5) { calibratedReading = nil }
            calibrating = false
            busy = false
            endBackgroundSave()
        }
        do {
            let orientation = rotation.isMultiple(of: 2) ? FinderGeometry.exif(rotation) : sensors.orientation
            // Reuse the pre-cover meter reading for calibration and its
            // associated shot only. Further auto shots meter the current scene.
            let fixed = calibratedReading
            if !opt.calibration { calibratedReading = nil }
            let image = try await engine.exposeLong(plan: plan,controls: controls,orientation: orientation,
                location: geotag ? sensors.position : nil,options: opt,control: control,fixed: fixed)
            hud.cancel()
            exposure = nil
            power.restore()
            if let image {
                backgroundSave()
                do {
                    try await exporter.saveLong(image,into: album)
                    await CheckpointStore.shared.clear()
                    await refresh()
                } catch {
                    let exportError = error
                    do { try await CheckpointStore.shared.save(image) }
                    catch { LogStore.shared.error("Backup after export failure | \(error.localizedDescription)") }
                    throw exportError
                }
            } else if control.exit == .interrupted {
                recovery = await CheckpointStore.shared.available()
            } else if opt.calibration && control.exit == .stop && control.progress.count == 5 {
                notice = "Dark master saved. Uncover the lens and press the shutter to begin."
            }
        } catch let request as DarkNeeded {
            calibratedReading = request.reading
            needsDark = true
        } catch {
            calibratedReading = nil
            notice = error.localizedDescription
            recovery = await CheckpointStore.shared.available()
        }
    }
}

@MainActor
final class ExposurePower {
    private var screen: UIScreen?
    var isActive: Bool { screen != nil }
    private var brightness: CGFloat?
    private var dimmed = false
    private var idle = false
    private var battery = false

    func start() {
        guard screen == nil else { return }
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else { return }
        screen = scene.screen
        brightness = scene.screen.brightness
        idle = UIApplication.shared.isIdleTimerDisabled
        battery = UIDevice.current.isBatteryMonitoringEnabled
        UIDevice.current.isBatteryMonitoringEnabled = true
        UIApplication.shared.isIdleTimerDisabled = true
    }
    func dim() {
        guard let screen, !dimmed, screen.brightness > 0.05 else { return }
        brightness = screen.brightness
        screen.brightness = 0.05
        dimmed = true
    }
    @discardableResult func restore() -> Bool {
        guard let screen, let brightness else { return false }
        if dimmed { screen.brightness = brightness }
        dimmed = false
        let restored = abs(screen.brightness-brightness) < 0.01
        LogStore.shared.notice("Brightness restore target=\(brightness) actual=\(screen.brightness) matched=\(restored)")
        self.screen = nil
        self.brightness = nil
        UIApplication.shared.isIdleTimerDisabled = idle
        UIDevice.current.isBatteryMonitoringEnabled = battery
        return restored
    }
}
