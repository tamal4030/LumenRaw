import AVFoundation
import Darwin
import Foundation

protocol StillCapturing: Sendable {
    func take(_ plan: CapturePlan, controls: Controls, orientation: Int, location: Position?) async throws -> CapturedStill
}

/// The delegate hands a finalized, immutable photo to one serial exporter.
/// Neither the UI nor the camera actor touches it after delivery.
struct CapturedStill: @unchecked Sendable {
    let photo: AVCapturePhoto
    let shot: Shot
}

private final class PhotoReceiver: NSObject, AVCapturePhotoCaptureDelegate {
    private let shot: Shot
    private let continuation: CheckedContinuation<CapturedStill, Error>
    private var result: Result<CapturedStill, Error>?

    init(_ shot: Shot, _ continuation: CheckedContinuation<CapturedStill, Error>) {
        self.shot = shot
        self.continuation = continuation
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto,
                     error: Error?) {
        if let error {
            result = .failure(error)
        } else if photo.isRawPhoto == shot.plan.high {
            result = .failure(CameraFailure("The camera delivered an unexpected photo format."))
        } else {
            result = .success(CapturedStill(photo: photo, shot: shot))
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        let size = resolvedSettings.photoDimensions
        LogStore.shared.notice("Capture requested=\(shot.plan.dimensions.label) " +
                               "resolvedSettings.photoDimensions=\(size.width)×\(size.height)")
        if let error {
            continuation.resume(throwing: error)
        } else {
            continuation.resume(with: result ?? .failure(CameraFailure("The camera returned no photo.")))
        }
    }
}

enum WorkBudget {
    static func check(_ size: PixelSize) throws {
        let state = ProcessInfo.processInfo.thermalState
        guard state == .nominal || state == .fair else {
            throw CameraFailure("Let iPhone cool before shooting again.")
        }
        guard os_proc_available_memory() >= size.headroom else {
            throw CameraFailure("Memory is low. Close other apps and try again.")
        }
    }
}

actor CameraEngine: StillCapturing {
    private let executor = DispatchSerialQueue(label: "com.lumenraw.session", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }

    private lazy var session = AVCaptureSession()
    private let frames = DispatchQueue(label: "com.lumenraw.preview", qos: .userInteractive)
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
    private var preparingShot = false

    private var startup = UUID()
    private var focusLog: Task<Void, Never>?

    func start(_ lens: RearLens, controls: Controls, surface: PreviewSurface) async throws {
        try Task.checkCancellation()
        stopAfterShot = false
        guard receiver == nil else { return }
        if current != lens || !session.isRunning { stop() }
        let request = UUID()
        startup = request
        do {
            if current == nil {
                if preview == nil { preview = try PreviewRenderer(surface: surface) }
                try configure(lens) // commits and releases the device lock before starting
                session.startRunning()
            }
            // AVFoundation may publish the connection and RAW types on separate
            // turns after commit. Never tear down a newer session after sleeping.
            for delay in [0, 25, 50, 100, 150, 200] {
                if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
                try Task.checkCancellation()
                guard startup == request, current == lens, let output else { throw CancellationError() }
                if session.isRunning, !session.isInterrupted, output.connection(with: .video)?.isActive == true,
                   output.availableRawPhotoPixelFormatTypes.contains(lens.bayer.rawValue),
                   AVCapturePhotoOutput.isBayerRAWPixelFormat(lens.bayer.rawValue) {
                    try apply(controls)
                    LogStore.shared.notice("Started \(lens.title) format 54 Bayer=\(FourCC(lens.bayer.rawValue).fourCC)")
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

    func stop() {
        startup = UUID()
        focusLog?.cancel()
        focusLog = nil
        if receiver != nil { stopAfterShot = true; return }
        if session.isRunning {
            session.stopRunning()
            LogStore.shared.notice("Camera stopped")
        }
        session.beginConfiguration()
        for output in session.outputs { session.removeOutput(output) }
        for input in session.inputs { session.removeInput(input) }
        session.commitConfiguration()
        camera = nil
        output = nil
        current = nil
        applied = nil
        companion = nil
        exposureID = nil
        pending.removeAll()
    }

    private func configure(_ lens: RearLens) throws {
        guard let device = AVCaptureDevice.default(lens.deviceType, for: .video, position: .back),
              !device.isVirtualDevice, device.formats.indices.contains(54) else {
            throw CameraFailure("The physical \(lens.title) camera is unavailable.")
        }
        let format = device.formats[54]
        let gate = CameraFormat(format, index: 54)
        let largest = lens == .wide ? PixelSize.high : .gate
        guard gate.videoDimensions == .gate, gate.mediaSubType.fourCC == "420f",
              gate.frameRates.contains(where: { $0.minFPS <= 1 && $0.maxFPS == 30 }),
              !gate.isVideoBinned, gate.has12MP, gate.has48MP == (lens == .wide),
              let maximum = format.supportedMaxPhotoDimensions.first(where: {
                  Int($0.width) == largest.width && Int($0.height) == largest.height
              }), device.isExposureModeSupported(.custom),
              device.isLockingWhiteBalanceWithCustomDeviceGainsSupported,
              lens == .ultraWide || device.isLockingFocusWithCustomLensPositionSupported else {
            throw CameraFailure("Format 54 differs from the measured 4:3 profile. Check Hardware Diagnostics.")
        }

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
        video.alwaysDiscardsLateVideoFrames = true
        video.automaticallyConfiguresOutputBufferDimensions = false
        video.deliversPreviewSizedOutputBuffers = false
        video.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        video.setSampleBufferDelegate(preview, queue: frames)
        // Keep both data paths in sensor order. Presentation and EXIF handle rotation.
        for connection in [video.connection(with: .video), still.connection(with: .video)].compactMap({ $0 }) {
            if connection.isVideoRotationAngleSupported(0) { connection.videoRotationAngle = 0 }
        }
        output = still
        camera = device
        current = lens
    }

    private func completion(_ id: UUID = UUID()) -> @Sendable (CMTime) -> Void {
        pending.insert(id)
        return { [weak self] _ in Task { await self?.settled(id) } }
    }

    private func settled(_ id: UUID) {
        guard pending.remove(id) != nil, exposureID == id, let device = camera else { return }
        exposureID = nil
        // Wait for a fresh metered frame instead of applying a stale offset
        // repeatedly while a slow exposure is still in flight.
        let interval = device.activeVideoMaxFrameDuration.seconds
        lastMeterFrame = preview?.surface.frameNumber ?? 0
        nextMeter = ContinuousClock.now.advanced(by: .seconds(interval.bounded(0.08...1)))
        LogStore.shared.notice("Exposure settled S=\(device.exposureDuration.seconds)s ISO=\(device.iso) " +
            "frame=\(device.activeVideoMinFrameDuration.seconds)...\(interval)s offset=\(device.exposureTargetOffset)")
    }

    /// Called only under the session actor's device configuration lock.
    private func expose(_ d: AVCaptureDevice, _ c: Controls, setBias: Bool = false,
                        correction: Double = 1) throws {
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
        let plan = try ExposurePlan(c, liveSeconds: live.isNumeric ? live.seconds : .nan, liveISO: Double(liveISO),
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
        let mode = c.autoExposure ? "AE" : "custom"
        LogStore.shared.notice("Exposure \(current?.title ?? "") \(mode) live=\(live.seconds)s/\(liveISO) " +
            "S=\(duration.value)/\(duration.timescale) ISO=\(plan.iso) EV=\(c.ev) bias=\(bias) exposureTargetOffset=\(d.exposureTargetOffset) " +
            "limits=\(low.seconds)...\(high.seconds)s/\(f.minISO)...\(f.maxISO) frame=\(frame.seconds)s")
        let id = UUID()
        exposureID = id
        if let reason = LRSetExposure(d, c.autoExposure, duration, plan.iso, frame, bias, setBias, completion(id)) {
            pending.remove(id)
            exposureID = nil
            LogStore.shared.error("Exposure rejected | \(reason)")
            throw CameraFailure("The camera rejected this exposure. Try Auto.")
        }
    }

    func apply(_ requested: Controls, point: CGPoint? = nil) throws {
        guard let device = camera, let current, receiver == nil else { return }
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
                try expose(device, c, setBias: biasChanged)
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
            LogStore.shared.notice("WB \(c.kelvin.map { String($0) } ?? "auto") tint=\(c.tint)")
            if let k = c.kelvin {
                let wb = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: Float(k), tint: Float(c.tint))
                let gains = safe(device.deviceWhiteBalanceGains(for: wb), device)
                device.setWhiteBalanceModeLocked(with: gains, completionHandler: completion())
            } else {
                device.whiteBalanceMode = .continuousAutoWhiteBalance
            }
        }
        if current == .wide, old == nil || c.focus != old?.focus || point != nil || holdChanged {
            focusLog?.cancel()
            if let focus = c.focus {
                if old?.focus == nil { LogStore.shared.notice("Focus manual") }
                focusLog = Task {
                    try? await Task.sleep(for: .milliseconds(300))
                    guard !Task.isCancelled else { return }
                    LogStore.shared.notice(String(format: "Focus settled %.3f", focus))
                }
                device.setFocusModeLocked(lensPosition: Float(focus), completionHandler: completion())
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
        guard companion != nil, pending.isEmpty, receiver == nil, let applied,
              hasFreshReading,
              let correction = ExposurePlan.correction(offset: device.exposureTargetOffset, ev: applied.ev) else { return }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            try expose(device, applied, correction: correction)
        } catch {
            companion = nil
            LogStore.shared.error("Companion metering stopped | \(error.localizedDescription)")
        }
    }

    func read() -> Reading? {
        guard session.isRunning, !session.isInterrupted, let d = camera, let current else { return nil }
        if !preparingShot { updateMeter(d) }
        let wb = d.temperatureAndTintValues(for: safe(d.deviceWhiteBalanceGains, d))
        return Reading(iso: Double(d.iso).bounded(current.iso), seconds: d.exposureDuration.seconds.bounded(Controls.seconds),
                       kelvin: Double(wb.temperature).bounded(2500...10000),
                       tint: Double(wb.tint).bounded(-150...150), focus: Double(d.lensPosition).bounded(0...1))
    }

    func take(_ plan: CapturePlan, controls: Controls, orientation: Int, location: Position?) async throws -> CapturedStill {
        guard !preparingShot else { throw CameraFailure("Another photo is in progress.") }
        preparingShot = true
        defer { preparingShot = false }
        try apply(controls)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline {
            if pending.isEmpty {
                if controls.hold && !lockSettled() {
                    try await Task.sleep(for: .milliseconds(20))
                    continue
                }
                guard companion != nil, let camera else { break }
                if hasFreshReading {
                    updateMeter(camera)
                    if pending.isEmpty { break } // settled or at a hardware limit
                }
            }
            try await Task.sleep(for: .milliseconds(12))
        }
        let settleDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !pending.isEmpty && ContinuousClock.now < settleDeadline {
            try await Task.sleep(for: .milliseconds(12))
        }
        guard pending.isEmpty, !controls.hold || lockSettled(), receiver == nil, current == plan.lens,
              let reading = read(), let output, output.connection(with: .video)?.isActive == true,
              plan.formats.contains(plan.format), !plan.high || plan.lens == .wide else {
            throw CameraFailure("Camera is still adjusting or interrupted. Try again.")
        }
        try WorkBudget.check(plan.dimensions)
        let settings: AVCapturePhotoSettings
        if plan.high {
            guard output.availablePhotoCodecTypes.contains(.hevc) else { throw CameraFailure("48 MP HEVC unavailable.") }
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
            if stopAfterShot { stop() }
        }
        return try await withCheckedThrowingContinuation { continuation in
            let delegate = PhotoReceiver(shot, continuation)
            receiver = delegate
            output.capturePhoto(with: settings, delegate: delegate)
        }
    }
}
