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

    func start(_ lens: RearLens, controls: Controls, surface: PreviewSurface) throws {
        stopAfterShot = false
        guard receiver == nil else { return }
        do {
            if current != lens || !session.isRunning {
                stop()
                if preview == nil { preview = try PreviewRenderer(surface: surface) }
                try configure(lens)
                session.startRunning()
            }
            guard session.isRunning, !session.isInterrupted,
                  let output, output.connection(with: .video)?.isActive == true,
                  output.availableRawPhotoPixelFormatTypes.contains(lens.bayer.rawValue),
                  AVCapturePhotoOutput.isBayerRAWPixelFormat(lens.bayer.rawValue) else {
                throw CameraFailure("The measured Bayer capture format is unavailable. Retry or run diagnostics.")
            }
            try apply(controls)
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        if receiver != nil { stopAfterShot = true; return }
        if session.isRunning { session.stopRunning() }
        session.beginConfiguration()
        for output in session.outputs { session.removeOutput(output) }
        for input in session.inputs { session.removeInput(input) }
        session.commitConfiguration()
        camera = nil
        output = nil
        current = nil
        applied = nil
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
        device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
        device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 30)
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

    private func completion() -> @Sendable (CMTime) -> Void {
        let id = UUID()
        pending.insert(id)
        return { [weak self] _ in Task { await self?.settled(id) } }
    }

    private func settled(_ id: UUID) { pending.remove(id) }

    func apply(_ requested: Controls, point: CGPoint? = nil) throws {
        guard let device = camera, let current, receiver == nil else { return }
        var c = requested
        c.constrain(current)
        let old = applied
        guard old != c || point != nil else { return }
        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }

        if let point, device.isExposurePointOfInterestSupported {
            device.exposurePointOfInterest = point
        }
        if old == nil || old?.iso != c.iso || old?.shutter != c.shutter || point != nil {
            let format = device.activeFormat
            let frame = CMTime(value: 1, timescale: 30)
            let exposure = c.shutter.map {
                CMTime(seconds: $0.bounded(format.minExposureDuration.seconds...format.maxExposureDuration.seconds),
                       preferredTimescale: 1_000_000_000)
            }
            device.activeVideoMaxFrameDuration = max(frame, exposure ?? frame)
            if c.autoExposure {
                device.exposureMode = .continuousAutoExposure
            } else {
                let iso = c.iso.map { min(format.maxISO, max(format.minISO, Float($0))) }
                device.setExposureModeCustom(duration: exposure ?? AVCaptureDevice.autoExposureDuration,
                                             iso: iso ?? AVCaptureDevice.autoISO, completionHandler: completion())
            }
        }
        if old?.ev != c.ev || old?.autoExposure != c.autoExposure {
            let ev = min(device.maxExposureTargetBias, max(device.minExposureTargetBias, Float(c.autoExposure ? c.ev : 0)))
            device.setExposureTargetBias(ev, completionHandler: completion())
        }
        if old == nil || c.kelvin != old?.kelvin || c.tint != old?.tint {
            if let k = c.kelvin {
                let wb = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: Float(k), tint: Float(c.tint))
                let gains = safe(device.deviceWhiteBalanceGains(for: wb), device)
                device.setWhiteBalanceModeLocked(with: gains, completionHandler: completion())
            } else {
                device.whiteBalanceMode = .continuousAutoWhiteBalance
            }
        }
        if current == .wide, old == nil || c.focus != old?.focus || point != nil {
            if let focus = c.focus {
                device.setFocusModeLocked(lensPosition: Float(focus), completionHandler: completion())
            } else {
                if let point, device.isFocusPointOfInterestSupported { device.focusPointOfInterest = point }
                device.focusMode = point == nil ? .continuousAutoFocus : .autoFocus
            }
        }
        applied = c
    }

    private func safe(_ gains: AVCaptureDevice.WhiteBalanceGains, _ device: AVCaptureDevice) -> AVCaptureDevice.WhiteBalanceGains {
        func clamp(_ f: Float) -> Float { Controls.gain(f, maximum: device.maxWhiteBalanceGain) }
        return AVCaptureDevice.WhiteBalanceGains(redGain: clamp(gains.redGain), greenGain: clamp(gains.greenGain),
                                                 blueGain: clamp(gains.blueGain))
    }

    func read() -> Reading? {
        guard session.isRunning, !session.isInterrupted, let d = camera else { return nil }
        let wb = d.temperatureAndTintValues(for: safe(d.deviceWhiteBalanceGains, d))
        return Reading(iso: Double(d.iso), seconds: d.exposureDuration.seconds,
                       kelvin: Double(wb.temperature).bounded(2500...10000),
                       tint: Double(wb.tint).bounded(-150...150), focus: Double(d.lensPosition))
    }

    func take(_ plan: CapturePlan, controls: Controls, orientation: Int, location: Position?) async throws -> CapturedStill {
        try apply(controls)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !pending.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(12))
        }
        guard pending.isEmpty, receiver == nil, current == plan.lens,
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
            settings.photoQualityPrioritization = controls.autoExposure ? .quality : .speed
        } else {
            settings = AVCapturePhotoSettings(rawPixelFormatType: plan.lens.bayer.rawValue)
            settings.photoQualityPrioritization = .speed
        }
        settings.maxPhotoDimensions = CMVideoDimensions(width: Int32(plan.dimensions.width),
                                                       height: Int32(plan.dimensions.height))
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
