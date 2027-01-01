import Darwin
import Foundation
import Metal
import simd

struct LongImage: @unchecked Sendable {
    // Only immutable once the resolve command's completion has fired.
    let buffer: MTLBuffer
    let shot: Shot
    let style: LongExpStyle
    let frames: Int
    let elapsed: Double
    let start: Double
    let shutter: Double
    let dark: Bool
    var noise = SIMD2<Float>.zero

    var effective: Double { Double(frames) * shutter }
    // A one-second frame can already exceed the meter at minimum ISO.
    // Use one global display exposure for both HEIF branches. Leave dark
    // scenes, linear snapshot, checkpoint, and integrated shutter untouched.
    func displayScale(_ crop: Crop) -> Float {
        guard style == .lowLightBulb else { return 1 }
        let pixels = buffer.contents().assumingMemoryBound(to: SIMD4<Float>.self)
        var values = [Float]()
        let luma = SIMD4<Float>(0.2289746,0.6917385,0.0792869,0)
        for y in stride(from: crop.y+15,to: crop.y+crop.size.height,by: 31) {
            for x in stride(from: crop.x+15,to: crop.x+crop.size.width,by: 31) {
                let value = simd_dot(pixels[y*4032+x],luma)
                if value.isFinite { values.append(value) }
            }
        }
        guard !values.isEmpty else { return 1 }
        values.sort()
        return LongMath.displayScale(median: values[values.count/2],frames: frames)
    }

    func validExposure(_ encoded: Double) -> Bool {
        // EXIF ExposureTime is an unsigned rational. Allow rounding but never zero.
        encoded.isFinite && encoded > 0 && abs(encoded-effective) <= max(0.000001,min(0.001,effective*0.01))
    }
    var description: String {
        "LONG EXP \(style.title) | \(frames) frames | \(effective)s integrated | \(elapsed)s elapsed | dark=\(dark)"
    }
}

enum LongFiles {
    static func folder(_ name: String) throws -> URL {
        var url = URL.applicationSupportDirectory.appending(path: "LumenRaw").appending(path: name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
        return url
    }
}

/// Each immutable snapshot already includes the entire prefix of the run,
/// including nonlinear gates and DS corrections. Eager compaction needs only
/// the current and previous generations plus one atomic write in progress.
actor CheckpointStore {
    static let shared = CheckpointStore()
    static let usb = CheckpointStore("USBInFlight")
    private let folder: String
    private init(_ folder: String = "InFlight") { self.folder = folder }
    private let executor = DispatchSerialQueue(label: "com.lumenraw.inflight", qos: .utility)
    nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }

    private struct Manifest: Codable {
        var index: Int
        var orientation: Int
        var ratio: String
        var format: String
        var date: Date
        var look: String?
        var location: Position?
        var kelvin: Double?
        var tint: Double?
        var exposureBias: Double?
        var manualWB: Bool?
        var aperture: Double?
        var noise: SIMD2<Float>?
    }
    private func segment(_ root: URL, _ index: Int) -> URL {
        root.appending(path: String(format: "seg_%04d.lrawchk", index))
    }
    private func manifest(_ root: URL) -> Manifest? {
        let url = root.appending(path: "manifest.json")
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let size = values.fileSize, (1...4096).contains(size),
              let data = try? Data(contentsOf: url),
              let meta = try? JSONDecoder().decode(Manifest.self, from: data),
              (0...1).contains(meta.index), [1,3,6,8].contains(meta.orientation),
              meta.format != OutputKind.raw.rawValue,
              FrameRatio(rawValue: meta.ratio) != nil,
              abs(meta.date.timeIntervalSinceNow) < 3_155_760_000 else { return nil }
        return meta
    }
    private(set) var savedFrames = 0
    private(set) var storedBytes = 0
    private static let chunkPixels = 16_384
    // One bounded scratch allocation shared by every chunk in this transfer.
    private static func packedTransfer(_ fd: Int32, _ ptr: UnsafeMutableRawPointer, _ raw: Int,
                                       reading stored: Int? = nil) throws -> Int {
        let capacity = 5 + chunkPixels*16 + 4*(chunkPixels/32)
        let scratch = UnsafeMutableRawPointer.allocate(byteCount: capacity,alignment: 16)
        defer { scratch.deallocate() }
        let invalid = CameraFailure("Invalid packed checkpoint.")
        guard raw > 0, raw % 16 == 0 else { throw invalid }
        var offset = 0
        for start in stride(from: 0,to: raw,by: chunkPixels*16) {
            let pixels = min(chunkPixels,(raw-start)/16)
            let address = ptr.advanced(by: start)
            if let stored {
                guard stored-offset >= 5 else { throw invalid }
                try transfer(fd,scratch,4,128+offset,write: false)
                let n = Int(scratch.load(as: UInt32.self))
                guard n >= 5, n <= pixels*16+5, n <= stored-offset else { throw invalid }
                try transfer(fd,scratch.advanced(by: 4),n-4,132+offset,write: false)
                guard LRUnpackChunk(scratch,n,address,pixels) == 1 else { throw invalid }
                offset += n
            } else {
                let n = LRPackChunk(address,pixels,scratch,capacity)
                guard n > 0 else { throw invalid }
                try transfer(fd,scratch,n,128+offset,write: true)
                offset += n
            }
        }
        if let stored, offset != stored { throw invalid }
        return offset
    }

    func available() -> Bool {
        guard let root = try? LongFiles.folder(folder) else { return false }
        return (0...1).contains { FileManager.default.fileExists(atPath: segment(root,$0).path) }
    }
    func clear() {
        savedFrames = 0
        storedBytes = 0
        guard let root = try? LongFiles.folder(folder) else { return }
        for url in [segment(root,0),segment(root,1),root.appending(path: "manifest.json"),root.appending(path: "pending")] {
            try? FileManager.default.removeItem(at: url)
        }
    }

    static func transfer(_ fd: Int32, _ address: UnsafeMutableRawPointer, _ length: Int,
                          _ offset: Int, write: Bool) throws {
        var done = 0
        while done < length {
            let count = min(length-done, 4 * 1024 * 1024)
            let pos = off_t(offset+done)
            let n = write ? pwrite(fd,address.advanced(by: done),count,pos)
                          : pread(fd,address.advanced(by: done),count,pos)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw CameraFailure("Exposure I/O failed. Check free storage.") }
            done += n
        }
    }

    private func syncDirectory(_ root: URL) throws {
        let fd = open(root.path,O_RDONLY | O_DIRECTORY)
        guard fd >= 0 else { throw CameraFailure("Cannot open checkpoint directory.") }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw CameraFailure("Checkpoint directory sync failed.") }
    }

    func save(_ image: LongImage) throws {
        let root = try LongFiles.folder(folder)
        let index = manifest(root)?.index == 0 ? 1 : 0
        let pending = root.appending(path: "pending")
        defer { try? FileManager.default.removeItem(at: pending) }
        let fd = open(pending.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else { throw CameraFailure("Cannot open checkpoint file.") }
        defer { close(fd) }
        _ = fcntl(fd, F_NOCACHE, 1)
        var h = LrawCheckpointHeader()
        h.modeID = UInt32(image.style.rawValue)
        h.width = 4032
        h.height = 3024
        h.totalFrames = UInt64(image.frames)
        h.framesInChunk = UInt32(clamping: image.frames)
        h.chunkIndex = UInt32(index)
        h.elapsedSec = image.elapsed
        h.startHostSec = image.start
        h.iso = Float(image.shot.reading.iso)
        h.frameShutterSec = Float(image.shutter)
        h.exposureScale = 1
        h.kappaDark = image.dark ? 1 : 0
        h.cfaPattern = image.shot.plan.lens == .wide ? 0 : 1
        h.appliedFlags = 1 << 2 // LR_APPLIED_WB
        h.payloadPlanes = 1
        h.payloadByteCount = UInt64(image.buffer.length)
        let ptr = image.buffer.contents()
        let began = ProcessInfo.processInfo.systemUptime
        let stored = try Self.packedTransfer(fd,ptr,image.buffer.length)
        h.version = 2
        h.reserved.0 = 1
        h.reserved.1 = UInt64(stored)
        var bytes = LongCodec.header(h, crc: LRCRC32C(0,ptr,image.buffer.length))
        try bytes.withUnsafeMutableBytes { try Self.transfer(fd,$0.baseAddress!,128,0,write:true) }
        guard fsync(fd) == 0, rename(pending.path,segment(root,index).path) == 0 else {
            throw CameraFailure("Checkpoint sync failed.")
        }
        try syncDirectory(root)
        let plan = image.shot.plan
        let meta = Manifest(index: index, orientation: image.shot.orientation, ratio: plan.ratio.rawValue,
                            format: plan.format.rawValue, date: image.shot.date,
                            look: plan.look.rawValue, location: image.shot.location,
                            kelvin: image.shot.reading.kelvin, tint: image.shot.reading.tint,
                            exposureBias: image.shot.reading.exposureBias, manualWB: image.shot.reading.manualWB,
                            aperture: image.shot.reading.aperture, noise: image.noise)
        let data = try JSONEncoder().encode(meta)
        let url = root.appending(path: "manifest.json")
        try data.write(to: pending, options: .completeFileProtectionUntilFirstUserAuthentication)
        let file = try FileHandle(forWritingTo: pending)
        try file.synchronize()
        try file.close()
        guard rename(pending.path,url.path) == 0 else { throw CameraFailure("Checkpoint manifest failed.") }
        try syncDirectory(root)
        savedFrames = image.frames
        storedBytes = stored+128
        LogStore.shared.notice("Checkpoint frames=\(savedFrames) raw=\(image.buffer.length) disk=\(storedBytes) seconds=\(ProcessInfo.processInfo.systemUptime-began)")
    }

    func recover() throws -> LongImage {
        let root = try LongFiles.folder(folder)
        let meta = manifest(root)
        // The manifest is the commit record. Only legacy or torn
        // manifests need a best-effort timestamp fallback.
        let order = meta.map { [$0.index,1-$0.index] } ?? [0,1].sorted {
            let a = try? segment(root,$0).resourceValues(forKeys: [.contentModificationDateKey])
            let b = try? segment(root,$1).resourceValues(forKeys: [.contentModificationDateKey])
            return (a?.contentModificationDate ?? .distantPast) > (b?.contentModificationDate ?? .distantPast)
        }
        try WorkBudget.check(.gate)
        guard let buffer = MTLCreateSystemDefaultDevice()?.makeBuffer(length: PixelSize.gate.pixels * 16,
                                                                      options: .storageModeShared) else {
            throw CameraFailure("Not enough memory to restore the exposure.")
        }
        for index in order {
            let fd = open(segment(root,index).path,O_RDONLY)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            _ = fcntl(fd,F_NOCACHE,1)
            var bytes = Data(count: 128)
            do {
                try bytes.withUnsafeMutableBytes { try Self.transfer(fd,$0.baseAddress!,128,0,write:false) }
                let h = try LongCodec.decode(bytes)
                let stored = h.version == 2 ? Int(h.reserved.1) : buffer.length
                guard h.payloadByteCount == buffer.length, h.chunkIndex == index,
                      h.width == 4032, h.height == 3024,
                      lseek(fd,0,SEEK_END) == off_t(stored+128),
                      let style = LongExpStyle(rawValue: Int(h.modeID)) else { continue }
                if h.version == 1 {
                    try Self.transfer(fd,buffer.contents(),buffer.length,128,write:false)
                } else {
                    _ = try Self.packedTransfer(fd,buffer.contents(),buffer.length,reading: stored)
                }
                guard LRCRC32C(0,buffer.contents(),buffer.length) == h.payloadCRC32C else { continue }
                var plan = CapturePlan()
                plan.lens = h.cfaPattern == 0 ? .wide : .ultraWide
                plan.format = .heic
                plan.look = ZeroProcessLook(rawValue: meta?.look ?? "") ?? .natural
                plan.ratio = FrameRatio(rawValue: meta?.ratio ?? "") ?? .gate
                let reading = Reading(iso: Double(h.iso),seconds: Double(h.frameShutterSec),
                                      kelvin: meta?.kelvin ?? 5500,tint: meta?.tint ?? 0,
                                      exposureBias: meta?.exposureBias ?? 0,manualWB: meta?.manualWB ?? false,
                                      aperture: meta?.aperture)
                let shot = Shot(plan: plan,orientation: meta?.orientation ?? 6,reading: reading,
                                location: meta?.location,date: meta?.date ?? Date())
                return LongImage(buffer: buffer,shot: shot,style: style,frames: Int(h.totalFrames),
                                 elapsed: h.elapsedSec,start: h.startHostSec,shutter: reading.seconds,dark: h.kappaDark>0,noise: meta?.noise ?? .zero)
            } catch { LogStore.shared.warning("Checkpoint \(index) | \(error.localizedDescription)") }
        }
        throw CameraFailure("No complete checkpoint passed CRC32C validation.")
    }
}
