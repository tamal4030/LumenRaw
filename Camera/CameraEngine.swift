import AVFoundation
import Darwin
import Foundation
import os

protocol StillCapturing: Sendable {
    func take(_ plan: CapturePlan, controls: Controls, orientation: Int, location: Position?) async throws -> CapturedStill
}

/// The delegate hands a finalized, immutable photo to one serial exporter.
/// Neither the UI nor the camera actor touches it after delivery.
struct CapturedStill: @unchecked Sendable {
    let photo: AVCapturePhoto
    let shot: Shot
}

private final class PhotoReceiver: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    private let shot: Shot
    private let continuation: CheckedContinuation<[CapturedStill], Error>
    private let stream: AsyncStream<CapturedStill>.Continuation?
    private let expected: Int
    private let control: ExposureControl?
    private struct Delivery {
        var firstWill: Double?
        var delivered = 0
        var photos = [CapturedStill]()
        var failure: Error?
        var finished = false
    }
    private let delivery = OSAllocatedUnfairLock(initialState: Delivery())

    init(_ shot: Shot, expected: Int, control: ExposureControl?,
         stream: AsyncStream<CapturedStill>.Continuation?,
         _ continuation: CheckedContinuation<[CapturedStill], Error>) {
        self.stream = stream
        self.expected = expected
        self.control = control
        self.shot = shot
        self.continuation = continuation
    }

    func expire() {
        let resume = delivery.withLock { state in
            guard !state.finished else { return false }
            state.finished = true
            state.photos.removeAll()
            return true
        }
        if resume { continuation.resume(throwing: CameraFailure("Camera stopped delivering photos. Please retry.")) }
    }

    nonisolated func photoOutput(_ output: AVCapturePhotoOutput,
                                 willCapturePhotoFor settings: AVCaptureResolvedPhotoSettings) {
        if control != nil {
            delivery.withLock { if $0.firstWill == nil { $0.firstWill = ProcessInfo.processInfo.systemUptime } }
            LogStore.shared.notice("RAW willCapture id=\(settings.uniqueID)")
        }
    }

    nonisolated func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto,
                     error: Error?) {
        if let error {
            logFailure(error,id: photo.resolvedSettings.uniqueID,stage: "processing")
            delivery.withLock { $0.failure = error }
            return
        }
        let still = CapturedStill(photo: photo,shot: shot)
        let raw = photo.isRawPhoto
        let pts = photo.timestamp.seconds
        let accepted = delivery.withLock { state in
            guard !state.finished, state.failure == nil else { return false }
            guard raw != shot.plan.high, state.delivered < expected, stream == nil || pts.isFinite else {
                state.failure = CameraFailure("Invalid photo format, bracket count or sensor timestamp.")
                return false
            }
            if stream != nil { control?.processedRAW(pts,first: state.delivered == 0) }
            if state.delivered == 0, let first = state.firstWill {
                control?.firstProcessed(after: ProcessInfo.processInfo.systemUptime-first)
            }
            state.delivered += 1
            if let stream { _ = stream.yield(still) }
            else { state.photos.append(still) }
            return true
        }
        if accepted, let control {
            LogStore.shared.notice("RAW processed id=\(photo.resolvedSettings.uniqueID) pts=\(pts)")
            control.receivedPhoto()
        }
    }

    private func logFailure(_ error: Error, id: Int64, stage: String) {
        let ns = error as NSError
        LogStore.shared.error("Photo \(stage) id=\(id) domain=\(ns.domain) code=\(ns.code) \(ns.localizedDescription)")
    }

    nonisolated func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        if let error { logFailure(error,id: resolvedSettings.uniqueID,stage: "capture") }
        let size = resolvedSettings.photoDimensions
        LogStore.shared.notice("Capture requested=\(shot.plan.dimensions.label) " +
                               "resolvedSettings.photoDimensions=\(size.width)×\(size.height)")
        let final = delivery.withLock { state -> Result<[CapturedStill], Error>? in
            guard !state.finished else { return nil }
            state.finished = true
            defer { state.photos.removeAll() }
            if let error = state.failure ?? error { return .failure(error) }
            guard state.delivered == expected else { return .failure(CameraFailure("Incomplete photo bracket.")) }
            return .success(state.photos)
        }
        if let final { continuation.resume(with: final) }
    }
}

enum WorkBudget {
    static func check(_ size: PixelSize) throws {
        let state = ProcessInfo.processInfo.thermalState
        guard state == .nominal || state == .fair else {
            throw CameraFailure("Let iPhone cool before shooting again.")
        }
        // headroom includes free system reserve. Charge only incremental
        // surfaces and codec scratch to our process, once per phase.
        let footprint = LRProcessFootprint()
        let delta = size.pixels*16 + 256*1024*1024
        guard footprint > 0, delta < LongSettings.peakLimit,
              footprint < UInt64(LongSettings.peakLimit-delta),
              os_proc_available_memory() >= size.headroom else {
            throw CameraFailure("Memory is low. Close other apps and try again.")
        }
    }
}

actor CameraEngine: StillCapturing {
    private let executor = DispatchSerialQueue(label: "com.lumenraw.session", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }

    private lazy var session = AVCaptureSession()
    private let frames = DispatchQueue(label: "com.lumenraw.preview", qos: .userInteractive, autoreleaseFrequency: .workItem)
    private var streamOutput: AVCaptureVideoDataOutput?
    private var longControl: ExposureControl?
    private var output: AVCapturePhotoOutput?
    private var camera: AVCaptureDevice?
    private var current: RearLens?
    private var applied: Controls?
    private var receiver: PhotoReceiver?
    private var stopAfterShot = false
    private var preview: PreviewRenderer?
    private var pending: Set<UUID> = []
    private enum Companion: String { case shutter, iso }
    private var companion: Companion?
    private var nextMeter = ContinuousClock.now
    private var lastMeterFrame: UInt64 = 0
    private var exposureID: UUID?
    private var focusID: UUID?
    private var balanceID: UUID?
    private var preparingShot = false
    private(set) var lastStillSettleMS = 0.0

    private var startup = UUID()
    private var exposureLog: Task<Void, Never>?
    private var focusLog: Task<Void, Never>?

    func start(_ lens: RearLens, controls: Controls, surface: PreviewSurface) async throws {
        try Task.checkCancellation()
        let generation = startup
        // A foreground restart may arrive while the preceding capture is still
        // draining. Never clear its deferred stop or report a false ready state.
        while preparingShot || receiver != nil || longControl != nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        try Task.checkCancellation()
        guard generation == startup else { throw CancellationError() }
        stopAfterShot = false
        if current != lens || !session.isRunning { stop() }
        let request = UUID()
        startup = request
        do {
            if current == nil {
                if preview?.surface !== surface { preview = try PreviewRenderer(surface: surface) }
                surface.invalidate()
                try configure(lens) // commits and releases the device lock before starting
                session.startRunning()
            }
            // AVFoundation may publish the connection and RAW types on separate
            // turns after commit. Never tear down a newer session after sleeping.
            for delay in [0, 25, 50, 100, 150, 200, 300, 500, 800] {
                while session.isInterrupted {
                    guard startup == request else { throw CancellationError() }
                    try await Task.sleep(for: .milliseconds(120))
                }
                if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
                try Task.checkCancellation()
                guard startup == request, current == lens, let output else { throw CancellationError() }
                if session.isRunning, !session.isInterrupted, output.connection(with: .video)?.isActive == true,
                   output.availableRawPhotoPixelFormatTypes.contains(lens.bayer.rawValue),
                   AVCapturePhotoOutput.isBayerRAWPixelFormat(lens.bayer.rawValue) {
                    try apply(controls)
                    LogStore.shared.notice("Started \(lens.title) Bayer=\(FourCC(lens.bayer.rawValue).fourCC)")
                    return
                }
            }
            let types = output?.availableRawPhotoPixelFormatTypes.map { "\(FourCC($0).fourCC)(\($0))" } ?? []
            let active = output?.connection(with: .video)?.isActive == true
            LogStore.shared.error("Bayer readiness \(lens.title) running=\(session.isRunning) interrupted=\(session.isInterrupted) " +
                                  "active=\(active) availableRawPhotoPixelFormatTypes=\(types)")
            throw CameraFailure("The measured Bayer capture format is unavailable. Retry or run diagnostics.")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            LogStore.shared.error("Camera start \(lens.title) | \(error.localizedDescription)")
            if startup == request { stop() }
            throw error
        }
    }

    func ownsSession(_ id: ObjectIdentifier) -> Bool { ObjectIdentifier(session) == id }
    var interrupted: Bool { session.isInterrupted }
    var released: Bool { camera == nil && receiver == nil && longControl == nil && !preparingShot }

    func stop() {
        startup = UUID()
        stopSession()
    }

    private func stopSession() {
        focusLog?.cancel()
        focusLog = nil
        exposureLog?.cancel()
        if let longControl {
            longControl.end(.interrupted)
            stopAfterShot = true
            return
        }
        if receiver != nil { stopAfterShot = true; return }
        streamOutput?.setSampleBufferDelegate(nil,queue: nil)
        if session.isRunning {
            session.stopRunning()
            LogStore.shared.notice("Camera stopped")
        }
        preview?.flush()
        session.beginConfiguration()
        for output in session.outputs { session.removeOutput(output) }
        for input in session.inputs { session.removeInput(input) }
        session.commitConfiguration()
        camera = nil
        streamOutput = nil
        output = nil
        current = nil
        applied = nil
        companion = nil
        exposureID = nil
        focusID = nil
        balanceID = nil
        pending.removeAll()
    }

    private func configure(_ lens: RearLens) throws {
        guard let device = AVCaptureDevice.default(lens.deviceType, for: .video, position: .back),
              !device.isVirtualDevice else {
            throw CameraFailure("The physical \(lens.title) camera is unavailable.")
        }
        let candidates = device.formats.enumerated().filter { index, format in
            let gate = CameraFormat(format,index: index)
            return gate.videoDimensions == .gate && gate.mediaSubType.value == StreamCode.full &&
                !gate.isVideoBinned && gate.has12MP && (gate.maxExposureDurationSeconds ?? 0) >= 1 &&
                gate.frameRates.contains { $0.minFPS <= 1 && $0.maxFPS >= 30 } &&
                format.supportedMaxPhotoDimensions.contains { PixelSize($0) == .gate }
        }
        let high = lens == .wide ? candidates.first { item in
            item.element.supportedMaxPhotoDimensions.contains { PixelSize($0) == .high }
        } : nil
        let largest = high == nil ? PixelSize.gate : .high
        guard let (index, format) = high ?? candidates.first,
              let maximum = format.supportedMaxPhotoDimensions.first(where: {
                  Int($0.width) == largest.width && Int($0.height) == largest.height
              }), device.isExposureModeSupported(.custom),
              device.isLockingWhiteBalanceWithCustomDeviceGainsSupported,
              lens == .ultraWide || device.isLockingFocusWithCustomLensPositionSupported else {
            throw CameraFailure("No compatible 4:3 full-gate format. Check Hardware Diagnostics.")
        }

        LogStore.shared.notice("Selected format \(index) · 420f · \(largest.label)")
        let input = try AVCaptureDeviceInput(device: device)
        let still = AVCapturePhotoOutput()
        let video = AVCaptureVideoDataOutput()
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard session.canAddInput(input) else { throw CameraFailure("Camera input is busy.") }
        session.addInput(input)
        guard session.canSetSessionPreset(.photo) else { throw CameraFailure("Photo preset unavailable.") }
        session.sessionPreset = .photo
        guard session.canAddOutput(still) else { throw CameraFailure("Photo output unavailable.") }
        session.addOutput(still)
        guard session.canAddOutput(video) else { throw CameraFailure("Preview unavailable.") }
        session.addOutput(video)
        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }
        // Prefer the probed .photo selection. Only pin the active format if
        // adding the video output changed it (AVFoundation then uses inputPriority).
        if device.activeFormat !== format { device.activeFormat = format }
        still.maxPhotoQualityPrioritization = .quality
        still.maxPhotoDimensions = maximum
        if LRSetVideoOutput(video,StreamCode.full,true) != nil { throw CameraFailure("Preview unavailable.") }
        video.setSampleBufferDelegate(preview, queue: frames)
        // Keep both data paths in sensor order. Presentation and EXIF handle rotation.
        for connection in [video.connection(with: .video), still.connection(with: .video)].compactMap({ $0 }) {
            if connection.isVideoRotationAngleSupported(0) { connection.videoRotationAngle = 0 }
        }
        streamOutput = video
        output = still
        camera = device
        current = lens
    }

    private func completion(_ id: UUID = UUID()) -> @Sendable (CMTime) -> Void {
        pending.insert(id)
        return { @Sendable [weak self] _ in Task { await self?.settled(id) } }
    }

    private func settled(_ id: UUID) {
        guard pending.remove(id) != nil, let device = camera else { return }
        if id == balanceID {
            let gains = safe(device.deviceWhiteBalanceGains,device)
            let wb = device.temperatureAndTintValues(for: gains)
            LogStore.shared.notice("Manual WB applied=\(wb.temperature) K tint=\(wb.tint) gains=\(gains.redGain),\(gains.greenGain),\(gains.blueGain)")
        }
        guard exposureID == id else { return }
        exposureID = nil
        // Wait for a fresh metered frame instead of applying a stale offset
        // repeatedly while a slow exposure is still in flight.
        let interval = device.activeVideoMaxFrameDuration.seconds
        lastMeterFrame = preview?.surface.frameNumber ?? 0
        nextMeter = ContinuousClock.now.advanced(by: .seconds(interval.bounded(0.08...1)))
    }

    /// Called only under the session actor's device configuration lock.
    private func expose(_ d: AVCaptureDevice, _ c: Controls, setBias: Bool = false,
                        correction: Double = 1, restoreSeconds: Double? = nil) throws {
        let f = d.activeFormat
        let low = f.minExposureDuration, high = f.maxExposureDuration
        let preview = CMTime(value: 1, timescale: 30)
        guard low.isNumeric, high.isNumeric, low.epoch == 0, high.epoch == 0,
              let range = f.videoSupportedFrameRateRanges.first(where: {
                  $0.minFrameDuration.isNumeric && $0.maxFrameDuration.isNumeric &&
                  $0.minFrameDuration <= preview && preview <= $0.maxFrameDuration && $0.minFrameRate <= 1
              }), d.isExposureModeSupported(c.autoExposure ? .continuousAutoExposure : .custom) else {
            throw CameraFailure("The active format cannot apply this exposure.")
        }
        let live = d.exposureDuration
        let liveISO = d.iso
        let plan = try ExposurePlan(c, liveSeconds: restoreSeconds ?? (live.isNumeric ? live.seconds : .nan), liveISO: Double(liveISO),
                                    minSeconds: low.seconds, maxSeconds: high.seconds, minISO: f.minISO,
                                    maxISO: f.maxISO, maxFrameSeconds: range.maxFrameDuration.seconds,
                                    correction: correction)
        let rounded = plan.seconds == ExposurePlan.preview ? preview :
            CMTime(seconds: plan.seconds, preferredTimescale: 1_000_000_000)
        let duration = min(high, range.maxFrameDuration, max(low, rounded))
        let frame = plan.frameSeconds == ExposurePlan.preview ? preview : max(preview, duration)
        if correction != 1 {
            if c.iso == nil && abs(liveISO - plan.iso) < 0.5 { return }
            if c.shutter == nil && abs(live.seconds - duration.seconds) < 0.000001 { return }
        }
        guard duration.isNumeric, duration.value > 0, duration.timescale > 0, duration.epoch == 0,
              duration >= low, duration <= high, frame <= range.maxFrameDuration,
              plan.iso.isFinite, plan.iso >= f.minISO, plan.iso <= f.maxISO else {
            throw CameraFailure("Custom shutter or ISO is outside the current format.")
        }
        if !c.autoExposure, !f.supportsExposureModeCustom(lensAperture: AVCaptureDevice.currentLensAperture,
                                                          duration: duration, iso: plan.iso) {
            throw CameraFailure("Unsupported exposure combination on \(current?.title ?? "camera").")
        }
        let bias = min(d.maxExposureTargetBias, max(d.minExposureTargetBias, Float(c.autoExposure ? c.ev : 0)))
        exposureLog?.cancel()
        exposureLog = Task {
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            guard let d = self.camera else { return }
            LogStore.shared.notice("Exposure S=\(d.exposureDuration.seconds)s ISO=\(d.iso) offset=\(d.exposureTargetOffset)")
        }
        if let exposureID { pending.remove(exposureID) }
        let id = UUID()
        exposureID = id
        if let reason = LRSetExposure(d, c.autoExposure, duration, plan.iso, frame, bias, setBias, completion(id)) {
            pending.remove(id)
            exposureID = nil
            LogStore.shared.error("Exposure rejected | \(reason)")
            throw CameraFailure("The camera rejected this exposure. Try Auto.")
        }
    }

    func apply(_ requested: Controls, point: CGPoint? = nil, restoreSeconds: Double? = nil) throws {
        try Task.checkCancellation()
        guard !preparingShot else { return }
        try configureControls(requested, point: point, restoreSeconds: restoreSeconds)
    }

    // Restoration must also run in a cancelled task.
    private func configureControls(_ requested: Controls, point: CGPoint? = nil, restoreSeconds: Double? = nil,
                                   restoring: Bool = false) throws {
        guard restoring || longControl == nil, let device = camera, let current, receiver == nil else { return }
        var c = requested
        c.constrain(current)
        let old = applied
        guard old != c || point != nil else { return }
        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }

        let holdChanged = old?.hold != c.hold
        if c.hold && (holdChanged || point != nil) {
            guard device.isExposureModeSupported(.autoExpose), device.isFocusModeSupported(.autoFocus),
                  device.isExposurePointOfInterestSupported, device.isFocusPointOfInterestSupported else {
                throw CameraFailure("AE/AF lock is unavailable on this camera.")
            }
        }
        if let point, device.isExposurePointOfInterestSupported {
            device.exposurePointOfInterest = point
        }
        let biasChanged = old?.ev != c.ev || old?.autoExposure != c.autoExposure
        if biasChanged || old?.iso != c.iso || old?.shutter != c.shutter || point != nil || holdChanged {
            do {
                try expose(device, c, setBias: biasChanged, restoreSeconds: restoreSeconds)
                let next: Companion? = c.autoExposure ? nil : (c.iso == nil ? .iso : (c.shutter == nil ? .shutter : nil))
                if let next, next != companion {
                    LogStore.shared.notice("Using metered companion: \(next.rawValue)")
                }
                companion = next
                if c.hold { device.exposureMode = .autoExpose }
            } catch {
                applied = nil
                companion = nil
                throw error
            }
        }
        if old == nil || c.kelvin != old?.kelvin || c.tint != old?.tint {
            if let k = c.kelvin {
                let wb = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: Float(k), tint: Float(c.tint))
                let gains = safe(device.deviceWhiteBalanceGains(for: wb), device)
                LogStore.shared.notice("Manual WB requested=\(k) K tint=\(c.tint) gains=\(gains.redGain),\(gains.greenGain),\(gains.blueGain)")
                if let balanceID { pending.remove(balanceID) }
                let id = UUID()
                balanceID = id
                device.setWhiteBalanceModeLocked(with: gains, completionHandler: completion(id))
            } else {
                if let balanceID { pending.remove(balanceID) }
                balanceID = nil
                device.whiteBalanceMode = .continuousAutoWhiteBalance
            }
        }
        if current == .wide, old == nil || c.focus != old?.focus || point != nil || holdChanged {
            focusLog?.cancel()
            if let focusID { pending.remove(focusID) }
            focusID = nil
            if let focus = c.focus {
                if old?.focus == nil { LogStore.shared.notice("Focus manual") }
                focusLog = Task {
                    try? await Task.sleep(for: .milliseconds(300))
                    guard !Task.isCancelled else { return }
                    LogStore.shared.notice(String(format: "Focus settled %.3f", focus))
                }
                let id = UUID()
                focusID = id
                device.setFocusModeLocked(lensPosition: Float(focus), completionHandler: completion(id))
            } else {
                if old?.focus != nil { LogStore.shared.notice("Focus auto") }
                if let point, device.isFocusPointOfInterestSupported { device.focusPointOfInterest = point }
                let single = (point != nil || c.hold) && device.isFocusModeSupported(.autoFocus)
                device.focusMode = single ? .autoFocus : .continuousAutoFocus
            }
        }
        applied = c
    }

    func lockSettled() -> Bool {
        guard applied?.hold == true, let camera else { return false }
        return camera.exposureMode == .locked && camera.focusMode == .locked
    }

    private func safe(_ gains: AVCaptureDevice.WhiteBalanceGains, _ device: AVCaptureDevice) -> AVCaptureDevice.WhiteBalanceGains {
        func clamp(_ f: Float) -> Float { Controls.gain(f, maximum: device.maxWhiteBalanceGain) }
        return AVCaptureDevice.WhiteBalanceGains(redGain: clamp(gains.redGain), greenGain: clamp(gains.greenGain),
                                                 blueGain: clamp(gains.blueGain))
    }

    private var hasFreshReading: Bool {
        guard let frame = preview?.surface.frameNumber else { return false }
        return frame != lastMeterFrame && ContinuousClock.now >= nextMeter
    }

    private func updateMeter(_ device: AVCaptureDevice) {
        guard longControl == nil, companion != nil, pending.isEmpty, receiver == nil, let applied,
              hasFreshReading,
              let correction = ExposurePlan.correction(offset: device.exposureTargetOffset, ev: applied.ev) else { return }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            try expose(device, applied, correction: correction)
        } catch {
            nextMeter = ContinuousClock.now.advanced(by: .milliseconds(150))
            LogStore.shared.warning("Companion metering will retry | \(error.localizedDescription)")
        }
    }

    var silentMeterAvailable: Bool { output?.isShutterSoundSuppressionSupported == true }

    func read(meter: Bool = true) -> Reading? {
        guard session.isRunning, !session.isInterrupted, let d = camera, let current else { return nil }
        if meter && !preparingShot && longControl == nil { updateMeter(d) }
        let wb = d.temperatureAndTintValues(for: safe(d.deviceWhiteBalanceGains, d))
        return Reading(iso: Double(d.iso).bounded(current.iso), seconds: d.exposureDuration.seconds.bounded(Controls.seconds),
                       kelvin: Double(wb.temperature).bounded(2500...10000),
                       tint: Double(wb.tint).bounded(-150...150), focus: Double(d.lensPosition).bounded(0...1),
                       offset: Double(d.exposureTargetOffset).bounded(-12...12))
    }

    func take(_ plan: CapturePlan, controls: Controls, orientation: Int, location: Position?) async throws -> CapturedStill {
        try await take(plan,controls: controls,orientation: orientation,location: location,silentMeter: false)
    }

    func take(_ plan: CapturePlan, controls: Controls, orientation: Int, location: Position?,
              silentMeter: Bool) async throws -> CapturedStill {
        guard !preparingShot else { throw CameraFailure("Another photo is in progress.") }
        preparingShot = true
        defer { preparingShot = false }
        try Task.checkCancellation()
        let began = ProcessInfo.processInfo.systemUptime
        try configureControls(controls)
        let slow = (controls.shutter ?? camera?.exposureDuration.seconds ?? 0) > 0.1
        let settleMS = controls.hold ? 1800 : (companion == nil ? 350 : (slow ? 1500 : 800))
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(settleMS))
        while ContinuousClock.now < deadline {
            if pending.isEmpty {
                if controls.hold && !lockSettled() {
                    try await Task.sleep(for: .milliseconds(20))
                    continue
                }
                guard companion != nil, let camera else { break }
                if hasFreshReading {
                    if abs(Double(camera.exposureTargetOffset)-controls.ev) <= 0.15 { break }
                    updateMeter(camera)
                    if pending.isEmpty && hasFreshReading { break } // reached the hardware limit
                }
            }
            try await Task.sleep(for: .milliseconds(12))
        }
        if !pending.isEmpty {
            LogStore.shared.notice("PRO using current settings after bounded settle")
            pending.removeAll()
            exposureID = nil
        }
        lastStillSettleMS = 1000 * (ProcessInfo.processInfo.systemUptime - began)
        guard receiver == nil, current == plan.lens,
              let reading = read(), let output, output.connection(with: .video)?.isActive == true,
              plan.formats.contains(plan.format), !plan.high || plan.lens == .wide else {
            throw CameraFailure("Camera connection interrupted. Try again.")
        }
        try WorkBudget.check(plan.dimensions)
        let settings: AVCapturePhotoSettings
        if plan.high {
            guard PixelSize(output.maxPhotoDimensions) == .high, output.availablePhotoCodecTypes.contains(.hevc) else { throw CameraFailure("48 MP HEVC unavailable.") }
            settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc,
                AVVideoCompressionPropertiesKey: [AVVideoQualityKey: 1.0]])
            settings.photoQualityPrioritization = controls.autoExposure && !controls.hold ? .quality : .speed
        } else {
            guard output.availableRawPhotoPixelFormatTypes.contains(plan.lens.bayer.rawValue) else {
                let types = output.availableRawPhotoPixelFormatTypes.map { FourCC($0).fourCC }
                LogStore.shared.error("Capture availableRawPhotoPixelFormatTypes=\(types)")
                throw CameraFailure("Bayer capture was interrupted. Try again.")
            }
            settings = AVCapturePhotoSettings(rawPixelFormatType: plan.lens.bayer.rawValue)
            settings.photoQualityPrioritization = .speed
        }
        if silentMeter {
            guard output.isShutterSoundSuppressionSupported else {
                throw CameraFailure("Silent RAW metering unavailable on this device.")
            }
            settings.isShutterSoundSuppressionEnabled = true
        }
        settings.maxPhotoDimensions = CMVideoDimensions(width: Int32(plan.dimensions.width),
                                                       height: Int32(plan.dimensions.height))
        if let device = camera {
            LogStore.shared.notice("Capture \(plan.lens.title) \(plan.formatLabel) requested=\(plan.dimensions.label) " +
                "path=\(plan.high ? "ISP" : "Bayer") inspectHDR=\(plan.usesISPGainMap) priority=\(settings.photoQualityPrioritization.rawValue) " +
                "exposureMode=\(device.exposureMode.rawValue) iso=\(device.iso) duration=\(device.exposureDuration.seconds)s " +
                "exposureTargetOffset=\(device.exposureTargetOffset) EV=\(controls.ev) EXIF=\(orientation)")
        }
        let shot = Shot(plan: plan, orientation: orientation, reading: reading, location: location, date: Date())
        defer {
            receiver = nil
            preview?.flush()
            if stopAfterShot { stopSession() }
        }
        return try await capture(output, settings, shot)[0]
    }

    private func capture(_ output: AVCapturePhotoOutput, _ settings: AVCapturePhotoSettings,
                         _ shot: Shot, expected: Int = 1,
                         stream: AsyncStream<CapturedStill>.Continuation? = nil) async throws -> [CapturedStill] {
        let watchdog = Task {
            do { try await Task.sleep(for: .seconds(12 + 2*(expected-1))) } catch { return }
            guard !Task.isCancelled else { return }
            self.receiver?.expire()
            self.stopAfterShot = true
        }
        defer { watchdog.cancel() }
        return try await withCheckedThrowingContinuation { continuation in
            let delegate = PhotoReceiver(shot, expected: expected, control: longControl, stream: stream, continuation)
            receiver = delegate
            output.capturePhoto(with: settings, delegate: delegate)
        }
    }
}

extension CameraEngine {
    private func manualLock(_ d: AVCaptureDevice, _ pace: LongPace, _ lens: RearLens, bracket: Bool = false) throws {
        try d.lockForConfiguration()
        defer { d.unlockForConfiguration() }
        d.automaticallyAdjustsVideoHDREnabled = false
        if d.activeFormat.isVideoHDRSupported { d.isVideoHDREnabled = false }
        if d.isLowLightBoostSupported { d.automaticallyEnablesLowLightBoostWhenAvailable = false }
        if d.isSmoothAutoFocusSupported { d.isSmoothAutoFocusEnabled = false }
        let frame = CMTime(value: 1,timescale: Int32(pace.fps))
        let duration = min(d.activeFormat.maxExposureDuration,max(d.activeFormat.minExposureDuration,
            CMTime(seconds: pace.seconds,preferredTimescale: 1_000_000_000)))
        let iso = max(d.activeFormat.minISO,min(d.activeFormat.maxISO,Float(pace.iso)))
        guard d.activeFormat.videoSupportedFrameRateRanges.contains(where: {
            $0.minFrameDuration <= frame && $0.maxFrameDuration >= frame
        }), d.activeFormat.supportsExposureModeCustom(lensAperture: AVCaptureDevice.currentLensAperture,
                                                       duration: duration,iso: iso) else {
            throw CameraFailure("Camera rejected this shutter and frame rate.")
        }
        // Freeze current optical state immediately, even while AE/AF are hunting.
        if lens == .wide {
            d.setFocusModeLocked(lensPosition: d.lensPosition, completionHandler: completion())
        }
        d.setWhiteBalanceModeLocked(with: safe(d.deviceWhiteBalanceGains,d),completionHandler: completion())
        if bracket {
            // Leave AE on the preview. Only the still-photo bracket owns the
            // one-second shutter. No late custom-video callback can override it.
            guard pace.fps == 1, pace.seconds == 1, duration == CMTime(value: 1,timescale: 1),
                  d.isExposureModeSupported(.continuousAutoExposure) else {
                throw CameraFailure("One-second manual RAW brackets unavailable.")
            }
            d.exposureMode = .continuousAutoExposure
            d.activeVideoMaxFrameDuration = frame
            // Only the manual RAW exposures need one second. Do not let
            // inter-bracket AE spend additional seconds exposing preview frames.
            d.activeVideoMinFrameDuration = CMTime(value: 1,timescale: 30)
            d.activeMaxExposureDuration = min(frame,max(d.activeFormat.minExposureDuration,
                CMTime(value: 1,timescale: 30)))
            return
        }
        let id = UUID()
        if let reason = LRSetExposure(d,false,duration,iso,frame,0,true,completion(id)) {
            pending.remove(id)
            LogStore.shared.error(reason)
            throw CameraFailure("The camera rejected the requested shutter speed.")
        }
    }

    @discardableResult
    private func settle(control: ExposureControl? = nil) async throws -> Double {
        let start = ProcessInfo.processInfo.systemUptime
        while !pending.isEmpty && (control == nil || control?.exit == .running) {
            if ProcessInfo.processInfo.systemUptime-start >= 1 {
                LogStore.shared.notice("Still/probe settle deadline, pending=\(pending.count)")
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        pending.removeAll()
        exposureID = nil
        return 1000 * (ProcessInfo.processInfo.systemUptime - start)
    }

    // A completion signals that a setting was applied. It does not prove the
    // current frame bounds survived the switch from the preview pool.
    private func settleVideo(_ d: AVCaptureDevice, pace: LongPace, previous: Double,
                             control: ExposureControl, code: UInt32) async throws -> Reading? {
        let start = ProcessInfo.processInfo.systemUptime
        let period = 1 / Double(pace.fps)
        let limit = LongMath.lockBudget(period: period,previous: previous,shutter: pace.seconds)
        var since: Double?
        while control.exit == .running {
            try Task.checkCancellation()
            let elapsed = ProcessInfo.processInfo.systemUptime-start
            let actual = d.exposureDuration.seconds, iso = Double(d.iso)
            let low = d.activeVideoMinFrameDuration.seconds, high = d.activeVideoMaxFrameDuration.seconds
            let modeOK = d.exposureMode == .custom && !d.isAdjustingExposure
            let gainOK = LongSettings.matchesISO(iso,target: pace.iso) && abs(iso-pace.iso) <= max(1,0.01*pace.iso)
            let shutterOK = LongPace.matches(actual,target: pace.seconds,fps: pace.fps)
            let cadenceOK = abs(low-period) < 0.0001 && abs(high-period) < 0.0001
            if modeOK && gainOK && shutterOK && cadenceOK {
                if since == nil { since = elapsed }
            } else { since = nil }
            let stable = since.map { elapsed-$0 >= min(period,0.1) } ?? false
            let expired = elapsed >= limit + 0.25
            if expired || (stable && pending.isEmpty) {
                control.configure(code: code,latency: elapsed*1000,fps: pace.fps)
                let trace = "video lock target S=\(pace.seconds) ISO=\(pace.iso) period=\(period) " +
                    "actual S=\(actual) ISO=\(iso) min=\(low) max=\(high) elapsedMS=\(elapsed*1000) " +
                    "mode=\(d.exposureMode.rawValue) adjusting AE=\(d.isAdjustingExposure) WB=\(d.isAdjustingWhiteBalance) AF=\(d.isAdjustingFocus) " +
                    "pending=\(pending.count) modeOK=\(modeOK) gainOK=\(gainOK) shutterOK=\(shutterOK) cadenceOK=\(cadenceOK) stable=\(stable)"
                guard stable, d.whiteBalanceMode == .locked, !d.isAdjustingWhiteBalance,
                      var reading = read(meter: false) else {
                    if !expired { try await Task.sleep(for: .milliseconds(10)); continue }
                    LogStore.shared.warning(trace)
                    throw CameraFailure("LONG EXP shutter, ISO, WB or cadence did not lock.")
                }
                if !pending.isEmpty { LogStore.shared.warning("Late callback | \(trace)") }
                else { LogStore.shared.notice(trace) }
                pending.removeAll()
                reading.seconds = actual
                reading.iso = iso
                control.lockVideo(seconds: actual,iso: iso)
                return reading
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }

    private func detach(_ video: AVCaptureVideoDataOutput) async {
        video.setSampleBufferDelegate(nil, queue: nil)
        await withCheckedContinuation { done in frames.async { done.resume() } }
    }

    private func videoCode(_ video: AVCaptureVideoDataOutput, _ code: OSType, live: Bool) throws {
        video.setSampleBufferDelegate(nil,queue: nil)
        preview?.flush()
        if let reason = LRSetVideoOutput(video,code,!live) {
            LogStore.shared.error(reason)
            throw CameraFailure("Cannot configure the video stream.")
        }
        if let c = video.connection(with: .video) {
            if c.isVideoStabilizationSupported { c.preferredVideoStabilizationMode = .off }
            if c.isCameraIntrinsicMatrixDeliverySupported { c.isCameraIntrinsicMatrixDeliveryEnabled = live }
        }
        if !live { video.setSampleBufferDelegate(preview,queue: frames) }
    }

    private func lockedRAW(_ shot: Shot) async throws -> CapturedStill {
        guard let output, output.availableRawPhotoPixelFormatTypes.contains(shot.plan.lens.bayer.rawValue),
              output.connection(with: .video)?.isActive == true else { throw CameraFailure("RAW stream interrupted.") }
        let settings = AVCapturePhotoSettings(rawPixelFormatType: shot.plan.lens.bayer.rawValue)
        if output.isShutterSoundSuppressionSupported { settings.isShutterSoundSuppressionEnabled = true }
        settings.photoQualityPrioritization = .speed
        settings.maxPhotoDimensions = CMVideoDimensions(width: 4032,height: 3024)
        defer { receiver = nil }
        return try await capture(output, settings, shot)[0]
    }

    private func bulbBracket(_ shot: Shot, count: Int, gpu: MetalComputeEngine,
                             control: ExposureControl, options: LongSettings) async throws {
        let raw = shot.plan.lens.bayer.rawValue
        guard let camera, let output, output.connection(with: .video)?.isActive == true,
              output.availableRawPhotoPixelFormatTypes.contains(raw),
              count > 0, count <= Int(output.maxBracketedCapturePhotoCount) else {
            throw CameraFailure("Manual RAW brackets unavailable.")
        }
        let rearmTime = ProcessInfo.processInfo.systemUptime
        let rearm = ContinuousClock.now
        let deadline = rearm.advanced(by: .seconds(2))
        while output.captureReadiness != .ready {
            guard control.exit == .running else { return }
            guard ContinuousClock.now < deadline else { throw CameraFailure("RAW output did not rearm.") }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard control.exit == .running else { return }
        let format = camera.activeFormat
        let targetISO = min(format.maxISO,max(format.minISO,Float(shot.reading.iso)))
        let frames = (0..<count).map { _ in
            AVCaptureManualExposureBracketedStillImageSettings.manualExposureSettings(
                exposureDuration: CMTime(value: 1, timescale: 1), iso: targetISO)
        }
        let settings = AVCapturePhotoBracketSettings(rawPixelFormatType: raw, processedFormat: nil,
                                                     bracketedSettings: frames)
        settings.photoQualityPrioritization = .speed
        settings.maxPhotoDimensions = CMVideoDimensions(width: 4032,height: 3024)
        defer { receiver = nil }
        LogStore.shared.notice("RAW trigger id=\(settings.uniqueID) count=\(count) readinessWait=\(rearm.duration(to: .now))")
        if options.trace {
            control.requestedBracket(waitMS: (ProcessInfo.processInfo.systemUptime-rearmTime)*1000,
                maximum: Int(output.maxBracketedCapturePhotoCount),cap: options.bracketCap ?? options.bracketLimit,
                ae: camera.activeMaxExposureDuration.seconds)
        }
        // AVF delivers each processed RAW about one second apart. Consume
        // them in order while this request is still exposing. Always join
        // both the final delegate callback and GPU drain before rearming.
        let pipe = AsyncStream<CapturedStill>.makeStream(bufferingPolicy: .bufferingOldest(count))
        let consumer = Task {
            for await still in pipe.stream {
                guard control.exit == .running else { continue }
                try await gpu.consume(still: still)
            }
        }
        do {
            _ = try await capture(output,settings,shot,expected: count,stream: pipe.continuation)
        } catch {
            pipe.continuation.finish()
            try await consumer.value
            throw error
        }
        pipe.continuation.finish()
        try await consumer.value
        if options.trace { control.bracketCompleted(count) }
        LogStore.shared.notice("RAW drained id=\(settings.uniqueID) count=\(count)")
    }

    func flushPreview() async {
        await withCheckedContinuation { done in frames.async { done.resume() } }
        preview?.flush()
        LRReleaseExportMemory()
    }

    private func watch(_ control: ExposureControl, options: LongSettings) async {
        var limit = control.cadence
        var lastReduction = -Double.infinity
        var spillsAtReduction = 0
        while control.exit == .running {
            let pressure = CapturePressure.current
            if !options.raw, let camera {
                control.sampleExposure(seconds: camera.exposureDuration.seconds,iso: Double(camera.iso))
                // Step down once per pressure tier. Never oscillate or alter
                // the exposure of already accumulated observations.
                let fair = options.thermalLimit(elevated: true)
                let serious = LongSettings.ladder.first { $0 < fair } ?? 1
                var next = pressure == .serious ? serious : (pressure == .fair ? fair : limit)
                // The disk queue absorbs spikes. If pressure persists,
                // lower the source rate before its bounded slots run out.
                let metrics = control.metrics
                let now = ProcessInfo.processInfo.systemUptime
                if metrics.queuedFrames >= LongSettings.batchSize+2,
                   metrics.spilledFrames-spillsAtReduction >= 3, now-lastReduction >= 1,
                   let lower = LongSettings.ladder.first(where: { $0 < limit }) {
                    next = min(next,lower)
                }
                if next < limit {
                    do {
                        try camera.lockForConfiguration()
                        defer { camera.unlockForConfiguration() }
                        let period = CMTime(value: 1,timescale: Int32(next))
                        if let reason = LRSlowVideo(camera,period) { throw CameraFailure(reason) }
                        limit = next
                        lastReduction = now
                        spillsAtReduction = metrics.spilledFrames
                        control.slowed(to: next)
                        LogStore.shared.warning("LONG EXP slowed to \(next) fps, shutter unchanged.")
                    } catch {
                        LogStore.shared.warning("Cannot reduce cadence | \(error.localizedDescription)")
                        control.end(.interrupted)
                    }
                }
            }
            if session.isInterrupted || !session.isRunning || camera?.systemPressureState.level == .shutdown ||
                control.stalled(after: options.stallTimeout) ||
                pressure == .critical {
                control.end(.interrupted)
            } else if !options.raw && options.seconds > 0 &&
                        control.progress.elapsed > Double(options.seconds) + max(0.5,2/Double(limit)) {
                // The video delegate normally stops on the last frame.
                // Never silently integrate a longer scene to fill gaps.
                control.end(.interrupted)
            } else if options.calibration && control.progress.elapsed > 30 {
                control.end(.interrupted)
            }
            do { try await Task.sleep(for: .milliseconds(30)) } catch { return }
        }
    }

    func exposeLong(plan: CapturePlan, controls: Controls, orientation: Int, location: Position?,
                    options: LongSettings, control: ExposureControl, fixed: Reading?) async throws -> LongImage? {
        guard !plan.high, plan.format != .raw, !preparingShot, longControl == nil, let video = streamOutput, let d = camera,
              let surface = preview?.surface, current == plan.lens else { throw CameraFailure("Camera unavailable.") }
        let thermal = ProcessInfo.processInfo.thermalState
        guard thermal == .nominal || thermal == .fair else { throw CameraFailure("Let iPhone cool before shooting again.") }
        preview?.flush()
        LRReleaseExportMemory()
        let footprint = LRProcessFootprint()
        let available = os_proc_available_memory()
        LogStore.shared.notice("LONG EXP preflight footprint=\(footprint) available=\(available) delta=\(options.captureBytes) cap=\(LongSettings.peakLimit) bytes (\(LongSettings.peakLimit/1_048_576) MiB)")
        guard options.fitsMemory(footprint: footprint, available: available) else {
            throw CameraFailure("Free memory before starting LONG EXP.")
        }
        try Task.checkCancellation()
        preparingShot = true
        longControl = control
        // Invalidate companion and dial completions from the previous generation.
        companion = nil
        exposureID = nil
        focusID = nil
        balanceID = nil
        pending.removeAll()
        exposureLog?.cancel()
        focusLog?.cancel()
        let oldAEMax = d.activeMaxExposureDuration
        let oldHDR = d.automaticallyAdjustsVideoHDREnabled
        let oldHDRValue = d.isVideoHDREnabled
        let oldStabilization = video.connection(with: .video)?.preferredVideoStabilizationMode
        let oldIntrinsics = video.connection(with: .video)?.isCameraIntrinsicMatrixDeliveryEnabled ?? false
        let oldBoost = d.automaticallyEnablesLowLightBoostWhenAvailable
        let oldFocus = d.isSmoothAutoFocusEnabled
        defer {
            preparingShot = false
            longControl = nil
            if stopAfterShot { stopSession() }
        }

        // Keep the lifecycle guard through the asynchronous AE recovery on
        // success, interruption, cancellation and all setup failures.
        let outcome: Result<LongImage?, Error>
        do {
            outcome = .success(try await runLong(plan: plan, controls: controls, orientation: orientation,
                location: location, options: options, control: control, fixed: fixed, video: video, d: d, surface: surface))
        } catch { outcome = .failure(error) }
        control.end(.interrupted)
        receiver = nil
        pending.removeAll()
        exposureID = nil
        focusID = nil
        balanceID = nil
        companion = nil
        applied = nil
        do {
            // At one fps the first preview-sized output change can reset the
            // camera service while the device is still locked to a 1 s period.
            // Retire the long shutter with the full-size pool still in place.
            let slowVideo = !options.raw && control.metrics.fps == 1
            if slowVideo {
                guard !stopAfterShot, session.isRunning, !session.isInterrupted else {
                    throw CameraFailure("Session stopped before video restoration.")
                }
                try restorePreview(d, controls, aeMax: oldAEMax, hdr: oldHDR, hdrValue: oldHDRValue, boost: oldBoost, smoothFocus: oldFocus)
                let settleBy = ContinuousClock.now.advanced(by: .milliseconds(3200))
                while !previewRecovered(d) || !pending.isEmpty {
                    guard !stopAfterShot, session.isRunning, !session.isInterrupted, ContinuousClock.now < settleBy else {
                        throw CameraFailure("One-second shutter did not release before preview reconfiguration.")
                    }
                    await withCheckedContinuation { done in
                        frames.asyncAfter(deadline: .now() + .milliseconds(25)) { done.resume() }
                    }
                }
                guard !stopAfterShot, session.isRunning, !session.isInterrupted else {
                    throw CameraFailure("Session interrupted before preview reconfiguration.")
                }
                // Commit dimensions, discard policy and connection properties
                // together. No await or device lock spans the transaction.
                do {
                    session.beginConfiguration()
                    defer { session.commitConfiguration() }
                    try videoCode(video,StreamCode.full,live: false)
                    if let c = video.connection(with: .video) {
                        if let oldStabilization, c.isVideoStabilizationSupported { c.preferredVideoStabilizationMode = oldStabilization }
                        if c.isCameraIntrinsicMatrixDeliverySupported { c.isCameraIntrinsicMatrixDeliveryEnabled = oldIntrinsics }
                    }
                }
                let initial = surface.frameNumber
                let deadline = ContinuousClock.now.advanced(by: .milliseconds(2500))
                repeat {
                    await withCheckedContinuation { done in
                        frames.asyncAfter(deadline: .now() + .milliseconds(25)) { done.resume() }
                    }
                    if surface.frameNumber > initial && previewRecovered(d) { break }
                } while session.isRunning && !session.isInterrupted && !stopAfterShot && ContinuousClock.now < deadline
                guard session.isRunning, !session.isInterrupted, !stopAfterShot,
                      video.connection(with: .video)?.isActive == true, surface.frameNumber > initial,
                      previewRecovered(d) else { throw CameraFailure("No live frame after one-second shutter.") }
            } else {
                try videoCode(video,StreamCode.full,live: false)
                if let c = video.connection(with: .video) {
                    if let oldStabilization, c.isVideoStabilizationSupported { c.preferredVideoStabilizationMode = oldStabilization }
                    if c.isCameraIntrinsicMatrixDeliverySupported { c.isCameraIntrinsicMatrixDeliveryEnabled = oldIntrinsics }
                }
                guard !session.isInterrupted else { throw CameraFailure("Session interrupted during restoration.") }
                try restorePreview(d, controls, aeMax: oldAEMax, hdr: oldHDR, hdrValue: oldHDRValue, boost: oldBoost, smoothFocus: oldFocus)
                let deadline = ContinuousClock.now.advanced(by: .milliseconds(options.raw ? 3200 : 500))
                repeat {
                    // Dispatch delay also runs when the parent task was cancelled.
                    await withCheckedContinuation { done in
                        frames.asyncAfter(deadline: .now() + .milliseconds(25)) { done.resume() }
                    }
                    if previewRecovered(d), pending.isEmpty { break }
                } while ContinuousClock.now < deadline
                guard previewRecovered(d) else { throw CameraFailure("Preview AE did not recover.") }
            }
            if !stopAfterShot && !options.diagnostic {
                try configureControls(controls,restoring: true)
            }
            nextMeter = ContinuousClock.now.advanced(by: .milliseconds(100))
        } catch {
            LogStore.shared.error("Restore exposure \(error.localizedDescription)")
            stopAfterShot = true
        }
        return try outcome.get()
    }

    private func previewRecovered(_ d: AVCaptureDevice) -> Bool {
        d.exposureMode == .continuousAutoExposure && d.exposureDuration.seconds < 0.2 &&
            abs(d.activeVideoMinFrameDuration.seconds-ExposurePlan.preview) < 0.001 &&
            abs(d.activeVideoMaxFrameDuration.seconds-ExposurePlan.preview) < 0.001
    }

    private func restorePreview(_ d: AVCaptureDevice, _ controls: Controls, aeMax: CMTime, hdr: Bool, hdrValue: Bool,
                                boost: Bool, smoothFocus: Bool) throws {
        try d.lockForConfiguration()
        defer { d.unlockForConfiguration() }
        d.activeMaxExposureDuration = aeMax.isNumeric && aeMax >= d.activeFormat.minExposureDuration &&
            aeMax <= d.activeFormat.maxExposureDuration ? aeMax : .invalid
        if !hdr && d.activeFormat.isVideoHDRSupported && !d.automaticallyAdjustsVideoHDREnabled {
            d.isVideoHDREnabled = hdrValue
        }
        d.automaticallyAdjustsVideoHDREnabled = hdr
        if d.isLowLightBoostSupported { d.automaticallyEnablesLowLightBoostWhenAvailable = boost }
        if d.isSmoothAutoFocusSupported { d.isSmoothAutoFocusEnabled = smoothFocus }
        if controls.kelvin == nil { d.whiteBalanceMode = .continuousAutoWhiteBalance }
        if controls.focus == nil && d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
        // The automatic path of LRSetExposure sets both bounds to 1/30.
        // Reapply the user controls after the preview cadence has recovered.
        try expose(d,Controls(),setBias: true)
    }

    private func longMeter(_ d: AVCaptureDevice, control: ExposureControl) async throws -> Reading {
        // Validate device values before read() can clamp a non-finite offset.
        // Do not synthesize a meter value, including when a dark key is pinned.
        for attempt in 0..<3 {
            if attempt > 0 {
                LogStore.shared.warning("Rearming exposure meter, attempt \(attempt)")
                if attempt == 2 {
                    session.stopRunning()
                    guard control.exit == .running, !session.isInterrupted else { throw CancellationError() }
                    session.startRunning()
                }
                try d.lockForConfiguration()
                do {
                    defer { d.unlockForConfiguration() }
                    try expose(d,Controls(),setBias: true)
                }
                try await Task.sleep(for: .milliseconds(180))
            }
            for _ in 0..<20 {
                guard control.exit == .running, !session.isInterrupted else { throw CancellationError() }
                if d.exposureTargetOffset.isFinite, d.iso.isFinite, d.iso > 0,
                   d.exposureDuration.isNumeric, d.exposureDuration.seconds > 0,
                   let sample = read(meter: false) { return sample }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        stopAfterShot = true
        throw CameraFailure("Camera meter did not recover. Reconnecting camera.")
    }

    private func runLong(plan: CapturePlan, controls: Controls, orientation: Int, location: Position?,
                         options: LongSettings, control: ExposureControl, fixed: Reading?,
                         video: AVCaptureVideoDataOutput, d: AVCaptureDevice, surface: PreviewSurface) async throws -> LongImage? {
        guard control.exit == .running else { return nil }
        let reading = try await longMeter(d,control: control)
        guard let range = d.activeFormat.videoSupportedFrameRateRanges.first(where: {
            $0.maxFrameRate >= 30 && $0.minFrameRate <= 1
        }) else { throw CameraFailure("The camera stream is unavailable.") }
        let formats = options.stress30 ? [StreamCode.full] : StreamCode.priority
        let code = options.raw ? plan.lens.bayer.rawValue :
            formats.first(where: video.availableVideoPixelFormatTypes.contains)
        guard let code else { throw CameraFailure("No compatible video stream.") }
        let pressure = CapturePressure.current
        let thermal = options.thermalLimit(elevated: pressure != .nominal)
        let minimum = Int(ceil(range.minFrameRate))
        var pace = options.pacing(fixed ?? reading,controls: controls,lens: plan.lens,
                                  minimumFPS: minimum,thermalLimit: thermal)
        if options.stress30 && pace.fps != 30 { throw CameraFailure("30 fps stress unavailable at current pressure or exposure.") }
        let format = d.activeFormat
        pace.iso = pace.iso.bounded(Double(format.minISO)...Double(format.maxISO))
        let requested = pace
        if !options.raw {
            pace = pace.videoTarget(minimum: format.minExposureDuration.seconds,
                maximum: format.maxExposureDuration.seconds,gains: Double(format.minISO)...Double(format.maxISO),
                pinned: controls.iso != nil)
            LogStore.shared.notice("Video request S=\(requested.seconds) ISO=\(requested.iso) quantized S=\(pace.seconds) ISO=\(pace.iso)")
        }
        control.setTarget(pace,physicalND: options.physicalND,pressure: pressure,original: requested)
        LogStore.shared.notice("LONG EXP \(pace.fps)fps S=\(pace.seconds) ISO=\(pace.iso) duty=\(pace.duty) ND=\(pace.ndStops) override=\(options.physicalND) excess=\(pace.excessStops) EV")
        if options.raw && !options.calibration && !options.physicalND {
            // A pre-cover calibration can pin gain, never permission to
            // expose a different, brighter scene with that gain.
            let live = options.pacing(reading,controls: controls,lens: plan.lens,
                                      minimumFPS: minimum,thermalLimit: thermal)
            let excess = max(pace.excessStops,log2(pace.iso/live.metered))
            if excess > 1 {
                control.blockDaylight()
                throw CameraFailure("Too bright for 1 s Bulb. Use Motion Smooth or fit a \(Int(ceil(excess)))-stop ND filter.")
            }
        }
        await detach(video)
        preview?.flush()
        if !options.raw { try videoCode(video,code,live: true) }
        // Changing the video pool can reconfigure the connection. Lock
        // only after the capture-size stream has been selected.
        let previous = max(d.activeVideoMinFrameDuration.seconds,d.activeVideoMaxFrameDuration.seconds)
        try manualLock(d,pace,plan.lens,bracket: options.raw)
        var locked: Reading
        if options.raw {
            let latency = try await settle(control: control)
            control.configure(code: code,latency: latency,fps: pace.fps)
            guard control.exit == .running else { return nil }
            guard let value = read(meter: false) else { throw CameraFailure("Camera connection interrupted.") }
            locked = value
            locked.iso = pace.iso
            locked.seconds = pace.seconds
        } else {
            guard let value = try await settleVideo(d,pace: pace,previous: previous,control: control,code: code) else { return nil }
            locked = value
        }
        locked.exposureBias = controls.ev
        locked.manualWB = controls.kelvin != nil
        locked.aperture = Double(d.lensAperture)
        let shot = Shot(plan: plan,orientation: orientation,reading: locked,location: location,date: Date())
        let motion = MotionEngine()
        let run = LongRun(shot: shot,options: options,fps: pace.fps,code: code,
                          bucket: ProcessInfo.processInfo.thermalState.rawValue,surface: surface,control: control,ring: motion.ring)
        LogStore.shared.notice("LONG EXP \(options.style.title) \(run.key) \(FourCC(run.code).fourCC) \(pace.fps)fps")
        let gpu = try autoreleasepool { try MetalComputeEngine(run) }
        guard control.exit == .running else { return nil }
        let clock = session.synchronizationClock
        if !options.tripod && !options.calibration {
            if clock != nil || options.raw { await motion.start(handheldVideo: !options.raw) }
            else { LogStore.shared.warning("No host synchronization clock. Using visual alignment only.") }
        }
        guard control.exit == .running else { await motion.stop(); return nil }
        let delivery = StreamReceiver(clock: clock, control: control, gpu: gpu)
        control.begin()
        let monitor = Task { await self.watch(control,options: options) }
        defer { monitor.cancel() }
        do {
            try await withTaskCancellationHandler {
                if options.raw {
                    let maximum = Int(output?.maxBracketedCapturePhotoCount ?? 0)
                    var retried = false
                    var cadence = BulbCadence()
                    let adaptive = !options.calibration && options.bracketCap == nil && maximum == 3 &&
                        (options.seconds == 0 || options.seconds >= 15)
                    LogStore.shared.notice("RAW bracket maximum=\(maximum) cap=\(options.bracketCap ?? options.bracketLimit) AEmax=\(d.activeMaxExposureDuration.seconds)")
                    while control.exit == .running {
                        let completed = control.progress.count
                        let pressure = CapturePressure.current
                        // A fair thermal reading with nominal free memory can use the
                        // same three-photo bound as the first request of a 5 s stack.
                        let headroom = pressure == .fair && os_proc_available_memory() >= 1_200_000_000
                        var group = options
                        if adaptive { group.bracketCap = cadence.cap }
                        let count = group.bracketSize(completed: completed,maximum: maximum,
                                                        elevated: pressure != .nominal,fairHeadroom: headroom)
                        if count == 0 && completed > 0 { control.end(.stop); break }
                        do {
                            try await bulbBracket(shot,count: count,gpu: gpu,control: control,options: group)
                            if let gap = control.bracketBoundary, control.progress.count-completed == count {
                                if adaptive { cadence.observe(count: count,boundary: gap) }
                                let progress = control.progress
                                let duty = Double(progress.count)/max(progress.elapsed,1)
                                LogStore.shared.notice("Bulb group=\(count) boundary_s=\(gap) duty=\(duty) nextCap=\(cadence.cap ?? maximum)")
                            }
                        } catch {
                            let frames = control.progress.count
                            let failure = error as NSError
                            if !retried, frames == completed, control.exit == .running,
                               failure.domain == AVFoundationErrorDomain, failure.code == -11800,
                               session.isRunning, !session.isInterrupted {
                                // Final delegate and GPU consumer have joined. Retrying a
                                // partially consumed group would double-count its prefix.
                                retried = true
                                control.rearmed()
                                LogStore.shared.warning("Rearming empty RAW bracket after -11800")
                                try await Task.sleep(for: .milliseconds(150))
                                try manualLock(d,pace,plan.lens,bracket: true)
                                _ = try await settle(control: control)
                                continue
                            }
                            control.bracketFailed()
                            guard !options.calibration, frames > 0 else { throw error }
                            LogStore.shared.error("Bulb retained \(frames) frames | \(error.localizedDescription)")
                            control.end(.stop)
                        }
                    }
                } else {
                    video.setSampleBufferDelegate(delivery,queue: frames)
                    while control.exit == .running { try await Task.sleep(for: .milliseconds(15)) }
                }
            } onCancel: { control.end(.interrupted) }
        } catch {
            control.end(.interrupted)
            await detach(video)
            await motion.stop()
            await gpu.abort()
            throw error
        }
        await detach(video)
        if let failure = delivery.failure {
            await gpu.abort()
            await motion.stop()
            throw failure
        }
        do {
            let image = try await gpu.finish()
            await motion.stop()
            return image
        } catch {
            await motion.stop()
            throw error
        }
    }
}

extension CameraEngine {
    func calibrationFormat() -> [String:String] {
        guard let d = camera, let streamOutput else { return [:] }
        let types = streamOutput.availableVideoPixelFormatTypes.map { FourCC($0).fourCC }
        let ranges = d.activeFormat.videoSupportedFrameRateRanges.map { "\($0.minFrameRate)...\($0.maxFrameRate)" }
        return ["probe":"2","format":String(d.formats.firstIndex(where: { $0 === d.activeFormat }) ?? -1),"available":types.joined(separator: ","),
                "fps":ranges.joined(separator: ","),"maxExposure":String(d.activeFormat.maxExposureDuration.seconds)]
    }

    func probeStill(iso: Double, shutter: Double) async throws -> CapturedStill {
        guard let d = camera, let current else { throw CameraFailure("Reopen Diagnostics.") }
        try manualLock(d,LongPace(fps: shutter > 0.033 ? 1 : 30,seconds: shutter,iso: iso),current)
        try await settle()
        guard let reading = read() else { throw CameraFailure("Camera interrupted.") }
        return try await lockedRAW(Shot(plan: CapturePlan(lens: current),orientation: 1,
                                         reading: reading,location: nil,date: Date()))
    }

    func measureStream(fps: Int, seconds: Double, pan: Bool, saveFit: Bool = true) async throws -> [String:String] {
        guard let d = camera, let video = streamOutput, let current,
              let code = StreamCode.priority.first(where: video.availableVideoPixelFormatTypes.contains) else {
            throw CameraFailure("Full-gate video unavailable.")
        }
        let motion = MotionEngine()
        let surface = preview?.surface
        let display: SweepDisplay?
        if pan, let surface { display = try SweepDisplay(surface: surface) }
        else { display = nil }
        try videoCode(video,code,live: true)
        defer { try? videoCode(video,StreamCode.full,live: false) }
        let meter = read() ?? Reading()
        let duration = pan ? (meter.iso*meter.seconds/current.iso.upperBound).bounded(0.002...0.006) : LongPace.exposure(fps)
        try manualLock(d,LongPace(fps: fps,seconds: duration,iso: meter.iso*meter.seconds/duration),current)
        try await settle()
        if pan {
            guard session.synchronizationClock != nil else { throw CameraFailure("No synchronized gyro clock.") }
            await motion.start(handheldVideo: true)
        }
        let control = ExposureControl()
        surface?.invalidate()
        let initial = surface?.calibrationFrames ?? 0
        var previous = initial
        var lastChange = ContinuousClock.now
        var stall = false
        let receiver = StreamReceiver(clock: session.synchronizationClock,control: control,ring: pan ? motion.ring : nil,
                                      display: display,ultra: current == .ultraWide)
        video.setSampleBufferDelegate(receiver,queue: frames)
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while ContinuousClock.now < deadline && !Task.isCancelled && CapturePressure.current != .critical {
            try? await Task.sleep(for: .milliseconds(50))
            if pan, let surface {
                let count = surface.calibrationFrames
                if count != previous { previous = count; lastChange = .now }
                if ContinuousClock.now >= lastChange.advanced(by: .seconds(1)) { stall = true }
            }
        }
        control.end(.stop)
        await detach(video)
        await motion.stop()
        try Task.checkCancellation()
        let count = receiver.received
        guard count > 0, CapturePressure.current != .critical else {
            throw CameraFailure("The probe stream stopped before completing this pass.")
        }
        let displayed = (surface?.calibrationFrames ?? 0) &- initial
        surface?.invalidate()
        let healthy = !stall && displayed > 0 && surface?.drawableFailures == 0 &&
            control.metrics.dropped == 0 && control.metrics.outOfBuffers == 0
        var result = pan ? receiver.trace.fit(current,shutter: d.exposureDuration.seconds, save: saveFit && healthy) :
            ["probe":"2","fps":String(fps),"format":FourCC(code).fourCC,"received":String(count),
                "seconds":String(seconds),"lockedShutter":String(d.exposureDuration.seconds)]
        if pan {
            result["calibrationFrames"] = String(displayed)
            result["received"] = String(count)
            result["format"] = FourCC(code).fourCC
            result["continuousPreview"] = String(healthy)
            if !healthy { result["status"] = "Inconclusive. Preview stalled or measurement dropped." }
        }
        result["dropped"] = String(control.metrics.dropped)
        result["outOfBuffers"] = String(control.metrics.outOfBuffers)
        return result
    }
}
