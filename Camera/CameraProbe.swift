import AVFoundation
import CoreMedia
import Foundation

enum RearLens: String, CaseIterable, Encodable, Sendable {
    case wide = "builtInWideAngleCamera"
    case ultraWide = "builtInUltraWideCamera"

    var title: String { self == .wide ? "1× Wide" : "0.5× Ultra Wide" }

    var deviceType: AVCaptureDevice.DeviceType {
        self == .wide ? .builtInWideAngleCamera : .builtInUltraWideCamera
    }
}

struct CameraReport: Encodable, Sendable {
    let lens: RearLens
    let status: String
    let device: CameraDetails?
    let photoOutput: PhotoCapabilities?
}

struct CameraDetails: Encodable, Sendable {
    let name: String
    let isVirtualDevice: Bool
    let isFocusModeLockedSupported: Bool
    let isAutoFocusSupported: Bool
    let isContinuousAutoFocusSupported: Bool
    let isLockingFocusWithCustomLensPositionSupported: Bool
    let isCustomExposureSupported: Bool
    let isWhiteBalanceModeLockedSupported: Bool
    let isLockingWhiteBalanceWithCustomDeviceGainsSupported: Bool
    let maxWhiteBalanceGain: Float
    let activeFormat: CameraFormat
    let formats: [CameraFormat]

    init(_ camera: AVCaptureDevice) {
        name = camera.localizedName
        isVirtualDevice = camera.isVirtualDevice
        isFocusModeLockedSupported = camera.isFocusModeSupported(.locked)
        isAutoFocusSupported = camera.isFocusModeSupported(.autoFocus)
        isContinuousAutoFocusSupported = camera.isFocusModeSupported(.continuousAutoFocus)
        isLockingFocusWithCustomLensPositionSupported = camera.isLockingFocusWithCustomLensPositionSupported
        isCustomExposureSupported = camera.isExposureModeSupported(.custom)
        isWhiteBalanceModeLockedSupported = camera.isWhiteBalanceModeSupported(.locked)
        isLockingWhiteBalanceWithCustomDeviceGainsSupported = camera.isLockingWhiteBalanceWithCustomDeviceGainsSupported
        maxWhiteBalanceGain = camera.maxWhiteBalanceGain
        let all = camera.formats
        let active = camera.activeFormat
        activeFormat = CameraFormat(active, index: all.firstIndex { $0 === active })
        formats = all.enumerated().map { CameraFormat($0.element, index: $0.offset) }
    }
}

private extension PixelSize {
    init(_ dimensions: CMVideoDimensions) {
        self.init(width: Int(dimensions.width), height: Int(dimensions.height))
    }
}

struct CameraFormat: Encodable, Sendable {
    struct FrameRates: Encodable, Sendable {
        let minFPS: Double
        let maxFPS: Double
    }

    let index: Int?
    let videoDimensions: PixelSize
    let mediaSubType: FourCC
    let frameRates: [FrameRates]
    let isVideoBinned: Bool
    let isHighPhotoQualitySupported: Bool
    let minISO: Float
    let maxISO: Float
    let minExposureDurationSeconds: Double?
    let maxExposureDurationSeconds: Double?
    let supportedMaxPhotoDimensions: [PixelSize.PhotoDimension]
    let has12MP: Bool
    let has48MP: Bool

    init(_ format: AVCaptureDevice.Format, index: Int?) {
        self.index = index
        let description = format.formatDescription
        videoDimensions = PixelSize(CMVideoFormatDescriptionGetDimensions(description))
        mediaSubType = FourCC(CMFormatDescriptionGetMediaSubType(description))
        frameRates = format.videoSupportedFrameRateRanges.map {
            FrameRates(minFPS: $0.minFrameRate, maxFPS: $0.maxFrameRate)
        }
        isVideoBinned = format.isVideoBinned
        isHighPhotoQualitySupported = format.isHighPhotoQualitySupported
        minISO = format.minISO
        maxISO = format.maxISO
        let shortest = format.minExposureDuration.seconds
        let longest = format.maxExposureDuration.seconds
        minExposureDurationSeconds = shortest.isFinite ? shortest : nil
        maxExposureDurationSeconds = longest.isFinite ? longest : nil
        let dimensions = format.supportedMaxPhotoDimensions.map { PixelSize($0).photoDimension }
        supportedMaxPhotoDimensions = dimensions
        has12MP = dimensions.contains { $0.photoClass == "12MP" }
        has48MP = dimensions.contains { $0.photoClass == "48MP" }
    }
}

struct PhotoCapabilities: Encodable, Sendable {
    struct RawFormat: Encodable, Sendable {
        let pixelFormat: FourCC
        let isBayerRAW: Bool
        let isAppleProRAW: Bool
    }

    let sessionPreset = "photo"
    let maxPhotoDimensions: PixelSize
    let availableRawPhotoPixelFormatTypes: [RawFormat]
    let availablePhotoCodecTypes: [String]
    let isResponsiveCaptureSupported: Bool
    let isAppleProRAWSupported: Bool
    let isAppleProRAWEnabled: Bool
    let isAutoDeferredPhotoDeliverySupported: Bool
    let maxBracketedCapturePhotoCount: Int
    let defaultMaxPhotoQualityPrioritization: String
    let maxPhotoQualityPrioritization: String

    init(_ output: AVCapturePhotoOutput, initialQuality: String) {
        maxPhotoDimensions = PixelSize(output.maxPhotoDimensions)
        availableRawPhotoPixelFormatTypes = output.availableRawPhotoPixelFormatTypes.map { code in
            RawFormat(
                pixelFormat: FourCC(code),
                isBayerRAW: AVCapturePhotoOutput.isBayerRAWPixelFormat(code),
                isAppleProRAW: AVCapturePhotoOutput.isAppleProRAWPixelFormat(code)
            )
        }
        availablePhotoCodecTypes = output.availablePhotoCodecTypes.map(\.rawValue)
        isResponsiveCaptureSupported = output.isResponsiveCaptureSupported
        isAppleProRAWSupported = output.isAppleProRAWSupported
        isAppleProRAWEnabled = output.isAppleProRAWEnabled
        isAutoDeferredPhotoDeliverySupported = output.isAutoDeferredPhotoDeliverySupported
        maxBracketedCapturePhotoCount = output.maxBracketedCapturePhotoCount
        defaultMaxPhotoQualityPrioritization = initialQuality
        maxPhotoQualityPrioritization = Self.qualityName(output.maxPhotoQualityPrioritization)
    }

    static func qualityName(_ value: AVCapturePhotoOutput.QualityPrioritization) -> String {
        switch value {
        case .speed: "speed"
        case .balanced: "balanced"
        case .quality: "quality"
        @unknown default: "unknown (\(value.rawValue))"
        }
    }
}

extension ProbeWorker {
    /// Keep every non-Sendable AV object inside one synchronous actor turn.
    /// A fresh, short-lived photo session prevents cross-lens capability leakage.
    func inspect(_ lens: RearLens, authorization: String) -> CameraReport {
        autoreleasepool {
            guard authorization == "authorized" else {
                return CameraReport(lens: lens, status: authorization, device: nil, photoOutput: nil)
            }
            guard let camera = AVCaptureDevice.default(lens.deviceType, for: .video, position: .back) else {
                return CameraReport(lens: lens, status: "Lens unavailable", device: nil, photoOutput: nil)
            }
            func partial(_ reason: String) -> CameraReport {
                CameraReport(lens: lens, status: reason, device: CameraDetails(camera), photoOutput: nil)
            }
            let input: AVCaptureDeviceInput
            do {
                input = try AVCaptureDeviceInput(device: camera)
            } catch {
                return partial(error.localizedDescription)
            }

            let session = AVCaptureSession()
            let output = AVCapturePhotoOutput()
            guard session.canAddInput(input) else { return partial("Cannot attach input") }
            session.addInput(input)
            guard session.canSetSessionPreset(.photo) else { return partial("Photo preset unavailable") }
            session.sessionPreset = .photo
            guard session.canAddOutput(output) else { return partial("Cannot attach photo output") }
            session.addOutput(output)

            // Use the committed photo format. Never set dimensions from another format.
            let initialQuality = PhotoCapabilities.qualityName(output.maxPhotoQualityPrioritization)
            session.beginConfiguration()
            output.maxPhotoQualityPrioritization = .quality
            if let largest = camera.activeFormat.supportedMaxPhotoDimensions.max(by: {
                PixelSize($0).pixels < PixelSize($1).pixels
            }) {
                output.maxPhotoDimensions = largest
            }
            session.commitConfiguration()
            guard !Task.isCancelled else { return partial("Cancelled") }
            session.startRunning()
            defer { if session.isRunning { session.stopRunning() } }
            guard session.isRunning, !session.isInterrupted,
                  let connection = output.connection(with: .video), connection.isActive else {
                return partial("Photo connection inactive")
            }
            return CameraReport(
                lens: lens, status: "complete", device: CameraDetails(camera),
                photoOutput: PhotoCapabilities(output, initialQuality: initialQuality)
            )
        }
    }
}
