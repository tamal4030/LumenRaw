import CoreGraphics
import CoreMedia
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox

struct DestinationCheck: Encodable, Sendable {
    let format: String
    let uti: String
    let advertised: Bool
    let destinationCreated: Bool
}

struct EncoderReport: Encodable, Sendable {
    let destinations: [DestinationCheck]
    let heicTests: [HEICCheck]
    let scope = "Hardware-only HEVC session creation and independent ImageIO 8-bit sRGB HEIC writes. ImageIO hardware use is unknown. No Main10 or HDR test."
}

struct HEICCheck: Encodable, Sendable {
    let size: PixelSize
    let hardwareHEVCSessionOSStatus: Int32?
    let hardwareHEVCSessionCreated: Bool?
    let availableBytesBeforeImageIO: Int
    let requiredHeadroomBytes: Int
    let thermalState: String
    let imageIO: ImageIOResult
}

struct ImageIOResult: Encodable, Sendable {
    let status: String
    var encodedBytes: Int?
    var decodedHeaderSize: PixelSize?
    var primaryItemType: String?
}

extension ProbeWorker {
    func destinations() -> [DestinationCheck] {
        let advertised = Set(CGImageDestinationCopyTypeIdentifiers() as? [String] ?? [])
        let types: [(String, UTType)] = [
            ("HEIC", .heic), ("JPEG", .jpeg), ("TIFF", .tiff), ("DNG", .dng)
        ]
        return types.map { label, type in
            let uti = type.identifier
            let listed = advertised.contains(uti)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: url) }
            let created = listed && CGImageDestinationCreateWithURL(
                url as CFURL, uti as CFString, 1, nil
            ) != nil
            return DestinationCheck(format: label, uti: uti, advertised: listed, destinationCreated: created)
        }
    }

    func inspectHEIC(_ size: PixelSize, imageIOAvailable: Bool) -> HEICCheck {
        autoreleasepool {
            // The two tests answer different questions. A HEIF grid can work even
            // when hardware cannot accept a single HEVC frame at this resolution.
            let hardware = hardwareHEVC(size)
            let available = os_proc_available_memory()
            let thermal = SystemSnapshot.thermalStateName
            // Allow three full RGBA8 equivalents plus 768 MiB for transient work.
            // A guardrail only. ImageIO owns the encoder's internal allocations.
            let budget = size.headroom
            let result: ImageIOResult
            if Task.isCancelled {
                result = ImageIOResult(status: "Cancelled")
            } else if !imageIOAvailable {
                result = ImageIOResult(status: "HEIC destination unavailable")
            } else if thermal != "nominal" && thermal != "fair" {
                result = ImageIOResult(status: "Skipped for thermal pressure")
            } else if available < budget {
                result = ImageIOResult(status: "Skipped for memory headroom")
            } else {
                result = writeHEIC(size)
            }
            return HEICCheck(
                size: size, hardwareHEVCSessionOSStatus: hardware.status,
                hardwareHEVCSessionCreated: hardware.created, availableBytesBeforeImageIO: available,
                requiredHeadroomBytes: budget, thermalState: thermal, imageIO: result
            )
        }
    }

    private func hardwareHEVC(_ size: PixelSize) -> (status: Int32?, created: Bool?) {
        let state = ProcessInfo.processInfo.thermalState
        guard state == .nominal || state == .fair,
              os_proc_available_memory() > 512 * 1_024 * 1_024 else { return (nil, nil) }
        let options = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true]
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(size.width), height: Int32(size.height),
            codecType: kCMVideoCodecType_HEVC, encoderSpecification: options as CFDictionary,
            imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil,
            refcon: nil, compressionSessionOut: &session
        )
        defer { if let session { VTCompressionSessionInvalidate(session) } }
        return (status, status == 0 && session != nil)
    }

    private func writeHEIC(_ size: PixelSize) -> ImageIOResult {
        // Generate neutral RGBX on demand. No photo, library write, full decoded
        // verification surface, or separately allocated 805 MB source bitmap.
        var callbacks = CGDataProviderDirectCallbacks(
            version: 0, getBytePointer: nil, releaseBytePointer: nil,
            getBytesAtPosition: { _, buffer, _, count in
                memset(buffer, 128, count)
                return count
            },
            releaseInfo: nil
        )
        guard let provider = CGDataProvider(
            directInfo: nil, size: off_t(size.pixels * 4), callbacks: &callbacks
        ), let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
           let image = CGImage(
            width: size.width, height: size.height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: size.width * 4, space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
           ) else { return ImageIOResult(status: "Synthetic image unavailable") }

        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".heic")
        defer { try? FileManager.default.removeItem(at: url) }
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL, UTType.heic.identifier as CFString, 1, nil
        ) else { return ImageIOResult(status: "Destination creation failed") }
        let options = [kCGImageDestinationLossyCompressionQuality as String: 0.95]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            return ImageIOResult(status: "HEIC finalization failed")
        }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let sourceType = CGImageSourceGetType(source),
              (sourceType as String) == UTType.heic.identifier,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
              let height = properties[kCGImagePropertyPixelHeight as String] as? Int else {
            return ImageIOResult(status: "Header read failed")
        }
        let actual = PixelSize(width: width, height: height)
        return ImageIOResult(
            status: actual == size ? "verified" : "Dimension mismatch",
            encodedBytes: data.count, decodedHeaderSize: actual,
            primaryItemType: HEIFInspector.primaryItemType(data)
        )
    }
}
