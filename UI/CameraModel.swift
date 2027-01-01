import AVFoundation
import AudioToolbox
import Observation
import Photos
import SwiftUI

enum Panel: String, Identifiable {
    case review, diagnostics, logs
    var id: String { rawValue }
}

@MainActor @Observable
final class LiveReadings {
    var reading = Reading()
    var histogram: [UInt32] = []
    var elapsed = 0.0
    var frameCount = 0
    var warmupFrames = 15
    var cadenceNotice: String?
    var motionRMS = 0.0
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
            if oldValue.style != long.style {
                long.physicalND = false
                calibratedReading = nil
                darkRecommended = false
            }
        }
    }
    private var alternatePlan = CapturePlan(format: .heic)
    private var alternateControls = Controls()
    private var exposure: ExposureControl?
    var recording: Bool { exposure != nil }
    var calibrating = false
    let live = LiveReadings()
    var needsDark = false
    var darkSaved = false
    var darkError: String?
    private var darkKey: String?
    private var dismissedKey: String?
    private var cachedDark = false
    private var darkCheck: Task<Void, Never>?
    private var darkRecommended = false
    var suggestDark: Bool { darkRecommended && !cachedDark && darkKey != dismissedKey && !needsDark }
    private var returnToPro = false
    private var armed = false
    private var usbConsumed = false
    @ObservationIgnored private var remoteTask: Task<Void, Never>?
    @ObservationIgnored private var remote: USBRemote?
    @ObservationIgnored private var remotePhase = ScenePhase.inactive
    // Hold normal camera connection until the mailbox releases the session.
    var remoteFinished = false
    var usbRunning = false
    var recovery = false
    private var calibratedReading: Reading?
    private var backgroundID = UIBackgroundTaskIdentifier.invalid
    private let power = ExposurePower()
    var plan = CapturePlan()
    var controls = Controls()
    var scope = ScopeMode.off {
        didSet { if oldValue != scope { live.histogram = []; nextRAW = .now } }
    }
    var peaking = Peaking.auto
    var trimming = false
    var loupe = false
    var focusPoint = CGPoint(x: 0.5, y: 0.5)
    var lockConfirmed = false
    var rotation: UInt32 = 1
    private var loupeTask: Task<Void, Never>?
    var zebras = false {
        didSet { surface.publishMask(nil); nextRAW = .now }
    }
    private var meteringRAW = false
    private var nextRAW = ContinuousClock.now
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
    private var thumbnailTask: Task<Void,Never>?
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
    var locked: Bool { busy || armed || remaining > 0 || usbRunning }

    // The app owns this model. Reconstructing a view or changing its task ID
    // cannot tear down the sole consumer of a sequenced USB mailbox.
    func remoteScene(_ phase: ScenePhase) {
        remotePhase = phase
        remote?.scene(active: phase == .active, background: phase == .background)
        guard phase == .active, !remoteFinished, remoteTask == nil,
              let id = USBRemote.session(ProcessInfo.processInfo.arguments) else { return }
        usbRunning = true
        let session = USBRemote(self,engine,exporter)
        remote = session
        remoteTask = Task { @MainActor in
            let oldIdle = UIApplication.shared.isIdleTimerDisabled
            UIApplication.shared.isIdleTimerDisabled = true
            defer {
                UIApplication.shared.isIdleTimerDisabled = oldIdle
                remote = nil
                remoteTask = nil
                usbRunning = false
                remoteFinished = true
            }
            if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
                _ = await AVCaptureDevice.requestAccess(for: .video)
            }
            guard !Task.isCancelled, AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
                problem = "Camera access is required for USB diagnostics."
                return
            }
            let histogram = Task { @MainActor in
                var last: UInt64 = 0
                while !Task.isCancelled {
                    if remotePhase == .active, active, scope != .off, !scope.sensor,
                       surface.snapshot().flags.scope == scope, let bins = surface.freshHistogram(after: last) {
                        last = surface.histogramNumber
                        live.histogram = bins
                    }
                    do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                }
            }
            defer { histogram.cancel() }
            usbConsumed = await session.run(id)
        }
    }

    func terminateRemote() {
        remote?.scene(active: false,background: true)
        remoteTask?.cancel()
    }

    func connect(_ enabled: Bool, usb: USBMode?) async {
        if usb == .remote && !remoteFinished { return }
        active = false
        surface.publishMask(nil)
        live.histogram = []
        cameraReleased = false
        controls.hold = false
        lockConfirmed = false
        endTrim(immediate: true)
        reticleTask?.cancel()
        reticle = nil
        cancelTimer()
        sensors.track(false)
        if !enabled {
            thumbnailTask?.cancel()
            interrupt()
            cancelTuning()
            reticleTask?.cancel()
            await engine.stop()
            while !Task.isCancelled {
                let released = await engine.released
                if !busy && released {
                    if !Task.isCancelled { cameraReleased = true }
                    break
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return
        }
        problem = nil
        if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .video)
        }
        guard !Task.isCancelled else { return }
        do {
            while usbRunning { try await Task.sleep(for: .milliseconds(50)) }
            if let usb, usb != .remote, !usbConsumed {
                usbConsumed = true
                usbRunning = true
                UIApplication.shared.isIdleTimerDisabled = true
                await USBTestRunner(engine: engine, surface: surface, mode: usb).run()
                UIApplication.shared.isIdleTimerDisabled = false
                usbRunning = false
                try Task.checkCancellation()
            }
            guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
                problem = "Allow camera access in Settings to open the viewfinder."
                return
            }
            try await engine.start(plan.lens, controls: controls, surface: surface)
            guard !Task.isCancelled else { return }
            active = true
            if !busy { recovery = await CheckpointStore.shared.available() }
            sensors.track(geotag)
            if usb == nil { refresh() }
            var misses = 0
            while !Task.isCancelled {
                let paused = await engine.interrupted
                if paused {
                    misses = 0
                    active = false
                    try await Task.sleep(for: .milliseconds(250))
                    continue
                }
                if let sample = await engine.read(meter: !armed && !recording && !needsDark) {
                    active = true
                    live.reading = sample
                    if longMode && long.raw && !busy && !needsDark { updateDark(sample) }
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
                if scope != .off && !scope.sensor && !recording { live.histogram = surface.histogram() }
                if !locked && !recording && !longMode && !plan.high && reticle == nil && (zebras || scope.sensor) &&
                   !drawer && !trimming && !meteringRAW && ContinuousClock.now >= nextRAW {
                    await refreshRAW()
                }
                try await Task.sleep(for: .milliseconds(100))
            }
        } catch {
            guard !Task.isCancelled else { return }
            active = false
            problem = error.localizedDescription
        }
    }

    private func refreshRAW() async {
        guard await engine.silentMeterAvailable else {
            if !Task.isCancelled {
                notice = "Silent RAW metering unavailable on this device."
                zebras = false
                if scope.sensor { scope = .off }
            }
            return
        }
        let requested = plan, settings = controls, angle = rotation
        meteringRAW = true
        defer {
            meteringRAW = false
            nextRAW = .now.advanced(by: .milliseconds(850))
        }
        do {
            let m = try await engine.measureRAW(requested,controls: settings,rotation: angle)
            guard !Task.isCancelled, active, requested == plan, settings == controls, angle == rotation else { return }
            surface.publishMask(zebras ? m.mask : nil)
            if scope.sensor { live.histogram = scope == .wave ? m.wave : m.bins }
        } catch {
            if !Task.isCancelled {
                surface.publishMask(nil)
                if scope.sensor { live.histogram = [] }
                LogStore.shared.warning("RAW meter | \(error.localizedDescription)")
            }
        }
    }

    func ettr() {
        guard active, !locked, !longMode, !plan.high else { return }
        busy = true
        cancelTuning()
        reticleTask?.cancel()
        reticle = nil
        drawer = false
        Task {
            defer { busy = false; nextRAW = .now }
            do {
                try await runETTR()
            } catch { if active { notice = error.localizedDescription } }
        }
    }

    func runETTR() async throws {
        while meteringRAW { try await Task.sleep(for: .milliseconds(20)) }
        for pass in 0...4 {
            guard active, panel == nil else { throw CancellationError() }
            let m = try await engine.measureRAW(plan,controls: controls,rotation: rotation)
            guard active, panel == nil else { throw CancellationError() }
            if pass == 4 || (pass > 0 && !m.clipped && abs(m.correction) < 0.12) {
                surface.publishMask(zebras ? m.mask : nil)
                if abs(m.correction) >= 0.12 { notice = "ETTR reached an exposure limit. Check RAW highlights." }
                return
            }
            let target = m.iso*m.seconds*exp2(m.correction)
            // Prefer optical exposure over gain within the motion
            // budget. An existing slow manual shutter extends it.
            let ceiling = max(controls.shutter ?? 0,plan.lens == .wide ? 1.0/30 : 1.0/15)
            let time = min(ceiling,target/plan.lens.iso.lowerBound).bounded(Controls.seconds)
            controls.hold = false
            lockConfirmed = false
            controls.ev = 0
            controls.shutter = time
            controls.iso = (target/time).bounded(plan.lens.iso)
            try await engine.apply(controls)
        }
    }

    func refresh() {
        thumbnailTask?.cancel()
        let library = album
        thumbnailTask = Task { [weak self] in
            let first = await library.recent().first
            guard !Task.isCancelled else { return }
            let next: UIImage?
            if let first { next = await library.thumbnail(first) } else { next = nil }
            guard !Task.isCancelled else { return }
            self?.latest = first
            self?.thumbnail = next
        }
    }

    func switchLens(_ lens: RearLens) {
        guard !locked, lens != plan.lens else { return }
        cancelTuning()
        reticleTask?.cancel()
        active = false
        dial = nil
        reticle = nil
        focusPoint = CGPoint(x: 0.5, y: 0.5)
        calibratedReading = nil
        long.physicalND = false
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
        surface.publishMask(nil)
        tick.selectionChanged()
        scheduleControls()
    }

    private func scheduleControls() {
        // At most one writer and one pending value. The dial and haptics
        // update synchronously, regardless of how slow the camera lock is.
        guard tuneTask == nil else { return }
        tuneTask = Task {
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(16))
                    if meteringRAW { continue }
                    let latest = controls
                    try await engine.apply(latest)
                    if latest == controls { break }
                } catch {
                    if !Task.isCancelled { notice = error.localizedDescription }
                    break
                }
            }
            if !Task.isCancelled { tuneTask = nil }
        }
    }

    private func cancelTuning() {
        tuneTask?.cancel()
        tuneTask = nil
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
            loupe = false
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
        cancelTuning()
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
                while meteringRAW { try await Task.sleep(for: .milliseconds(15)) }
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
        armed = false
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
        guard active, !busy, !usbRunning, panel == nil, countdown == nil, (!longMode || !recovery), !needsDark else { return }
        armed = true
        cancelTuning()
        reticleTask?.cancel()
        drawer = false
        notice = nil
        countdown = Task {
            defer { if !Task.isCancelled { armed = false } }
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
            while meteringRAW {
                do { try await Task.sleep(for: .milliseconds(15)) } catch { return }
            }
            guard active, !busy, panel == nil else { return }
            if longMode {
                busy = true
                let incomplete = await CheckpointStore.shared.available()
                busy = false
                guard active, !Task.isCancelled else { return }
                if incomplete { recovery = true; return }
                armed = false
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
                await engine.flushPreview()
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
                refresh()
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
        if !isLong && recording && !calibrating {
            returnToPro = true
            cancelExposure()
            return
        }
        guard !locked, longMode != isLong else { return }
        let lens = plan.lens
        let previousPlan = plan
        let previousControls = controls
        plan = alternatePlan
        plan.look = previousPlan.look
        alternatePlan = previousPlan
        live.histogram = []
        surface.publishMask(nil)
        plan.lens = lens
        plan.constrain()
        controls = alternateControls
        alternateControls = previousControls
        controls.hold = false
        controls.constrain(lens)
        longMode = isLong
        long.physicalND = false
        tick.selectionChanged()
        calibratedReading = nil
        dial = nil
        endTrim(immediate: true)
        reticleTask?.cancel()
        reticle = nil
        lockConfirmed = false
        cancelTuning()
        scheduleControls()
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

    func pressureChanged() {
        surface.publishMask(nil)
        live.histogram = []
        Task { await engine.flushPreview() }
    }

    func sessionEvent(_ id: ObjectIdentifier, reason: Int?) {
        Task {
            guard await engine.ownsSession(id) else { return }
            if let reason {
                LogStore.shared.warning("Camera interrupted reason=\(reason)")
                remote?.interrupted()
                interrupt()
            } else {
                LogStore.shared.notice("Camera interruption ended")
            }
        }
    }

    func interrupt() {
        guard let exposure else { return }
        backgroundSave()
        exposure.end(.interrupted)
        power.restore()
    }

    private func updateDark(_ sample: Reading) {
        let thermal = ProcessInfo.processInfo.thermalState
        let pace = long.pacing(sample, controls: controls, lens: plan.lens, minimumFPS: 1)
        let key = DarkMaster.key(plan.lens, iso: pace.iso, bucket: thermal.rawValue)
        let recommended = long.suggestsDark(sample, controls: controls, lens: plan.lens, elevated: thermal != .nominal)
        if darkRecommended != recommended { darkRecommended = recommended }
        guard key != darkKey else { return }
        darkKey = key
        cachedDark = true // wait for the file lookup before showing a suggestion
        darkCheck?.cancel()
        darkCheck = Task {
            let found = await Task.detached(priority: .utility) { DarkMaster.load(key) != nil }.value
            guard !Task.isCancelled, key == darkKey else { return }
            cachedDark = found
        }
    }

    func dismissDark() { dismissedKey = darkKey }

    func useDark(_ enabled: Bool) {
        if !enabled { long.useDark = false; dismissDark(); return }
        let sample = live.reading
        updateDark(sample)
        let key = darkKey
        Task {
            await darkCheck?.value
            guard !locked, longMode, long.raw, key == darkKey else { return }
            if cachedDark { long.useDark = true }
            else { showCalibration() }
        }
    }

    func showCalibration() {
        guard active, !locked, longMode, long.raw else { return }
        drawer = false
        calibratedReading = live.reading
        darkSaved = false
        darkError = nil
        needsDark = true
    }

    func closeCalibration() {
        if calibrating { cancelExposure() }
        if !darkSaved { calibratedReading = nil }
        needsDark = false
    }

    func calibrate() {
        guard !locked, needsDark else { return }
        darkError = nil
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
                    await engine.flushPreview()
                    refresh()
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
        cancelTuning()
        reticleTask?.cancel()
        reticle = nil
        let control = ExposureControl()
        exposure = control
        calibrating = opt.calibration
        live.elapsed = 0
        live.frameCount = 0
        live.warmupFrames = 15
        live.cadenceNotice = nil
        live.motionRMS = 0
        dial = nil
        endTrim(immediate: true)
        power.start()
        let hud = Task {
            while !Task.isCancelled && control.exit == .running {
                let progress = control.progress
                live.elapsed = progress.elapsed
                live.motionRMS = progress.rms
                live.frameCount = progress.count
                let metrics = control.metrics
                if metrics.fps > 0 {
                    live.warmupFrames = max(1,metrics.fps/2)
                    if metrics.currentFPS < metrics.fps {
                        live.cadenceNotice = "\(metrics.currentFPS) fps · Reduced capture rate"
                    }
                }
                if progress.elapsed >= 5 && opt.longRun && !opt.calibration { power.dim() }
                let battery = UIDevice.current.batteryLevel
                if !opt.calibration && opt.seconds == 0 && battery >= 0 && battery < 0.08 { control.end(.stop) }
                do { try await Task.sleep(for: .seconds(1/opt.hudHz)) }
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
            if !opt.calibration { long.physicalND = false }
            if opt.calibration && !needsDark && !darkSaved { calibratedReading = nil }
            calibrating = false
            busy = false
            endBackgroundSave()
            if returnToPro {
                returnToPro = false
                selectMode(false)
            }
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
                    if control.metrics.bracketErrors > 0 {
                        status = "Bulb stopped early · Saved \(image.frames) frames"
                    }
                    await engine.flushPreview()
                    await CheckpointStore.shared.clear()
                    refresh()
                } catch {
                    let exportError = error
                    do { try await CheckpointStore.shared.save(image) }
                    catch { LogStore.shared.error("Backup after export failure | \(error.localizedDescription)") }
                    throw exportError
                }
            } else if control.exit == .interrupted {
                recovery = await CheckpointStore.shared.available()
            } else if opt.calibration && control.exit == .stop && control.progress.count == 5 {
                darkCheck?.cancel()
                darkKey = nil
                long.useDark = true
                darkSaved = true
                live.frameCount = 5
            }
        } catch {
            if opt.calibration {
                darkError = error.localizedDescription
                return
            }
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
    private var startBrightness: CGFloat = 0
    private var target: CGFloat = 0
    private var dimmed = false
    private var battery = false

    func start() {
        guard screen == nil else { return }
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else { return }
        screen = scene.screen
        startBrightness = scene.screen.brightness
        target = startBrightness
        battery = UIDevice.current.isBatteryMonitoringEnabled
        UIDevice.current.isBatteryMonitoringEnabled = true
        UIApplication.shared.isIdleTimerDisabled = true
    }
    func dim() {
        guard let screen, !dimmed else { return }
        target = screen.brightness
        screen.brightness = min(target,0.01)
        dimmed = true
    }

    // Write immediately, including from resignation and termination handlers.
    // Keep an immutable copy for delayed readback even after the UI has reset.
    private func restoreScreen() -> (@MainActor () -> Bool)? {
        guard let screen else { return nil }
        let start = startBrightness
        let target = self.target
        let low = screen.brightness
        let check = dimmed
        if check { screen.brightness = target }
        dimmed = false
        self.screen = nil
        UIApplication.shared.isIdleTimerDisabled = false
        UIDevice.current.isBatteryMonitoringEnabled = battery
        guard check else { return nil }
        return {
            let actual = screen.brightness
            let restored = abs(actual-target) <= 0.06 ||
                (target <= 0.15 && actual >= min(target,0.04) && actual > low)
            LogStore.shared.notice("Brightness start=\(start) dimmed=\(low) target=\(target) actual=\(actual) matched=\(restored)")
            return restored
        }
    }

    func restore(onReadback: (@MainActor (Bool) -> Void)? = nil) {
        guard let readback = restoreScreen() else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            let restored = readback()
            onReadback?(restored)
        }
    }

    func restoreAndVerify() async -> Bool {
        guard let readback = restoreScreen() else { return false }
        try? await Task.sleep(for: .milliseconds(150))
        return readback()
    }
}
