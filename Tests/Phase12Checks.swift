import CoreGraphics
import Foundation
import Metal
import simd

enum Phase12Checks {
    static func run() throws {
        try exposure()
        try mosaic()
        try Phase13Checks.run()
        finder()
        print("PASS  Phase 1.2 stride, ActiveArea, clipped skies, frame recovery, priority EV, ISP fallback and finder")
    }

    private static func exposure() throws {
        func plan(_ c: Controls, _ seconds: Double, _ correction: Double = 1) throws -> ExposurePlan {
            try ExposurePlan(c, liveSeconds: seconds, liveISO: 800, minSeconds: 0.000015,
                             maxSeconds: 1, minISO: 35, maxISO: 7840, maxFrameSeconds: 1, correction: correction)
        }
        var live = 0.01
        for time in [1, 0.25, ExposurePlan.preview, 0.025, 1, 0.25] {
            let next = try plan(Controls(shutter: time), live)
            precondition(next.frameSeconds == max(time, ExposurePlan.preview))
            live = next.seconds
        }
        let auto = try plan(Controls(), live)
        precondition(auto.frameSeconds == ExposurePlan.preview)
        for ev in [-1.0, 0, 1] {
            for initial in [0.001, 1.0] {
                var shutter = initial
                for _ in 0..<16 {
                    let offset = log2(shutter / 0.125)
                    guard let factor = ExposurePlan.correction(offset: Float(offset), ev: ev) else { break }
                    let next = try plan(Controls(ev: ev, iso: 800), shutter, factor)
                    precondition(next.iso == 800 && next.frameSeconds >= next.seconds)
                    let error = ev - log2(next.seconds / 0.125)
                    precondition(abs(error) < abs(ev - offset) && error * (ev - offset) >= 0)
                    shutter = next.seconds
                }
                precondition(abs(ev - log2(shutter / 0.125)) <= 0.101 && shutter > ExposurePlan.preview)
            }
        }
        let high = CapturePlan(high: true, format: .heic)
        precondition(high.deliveryNotice(.gate) == "Saved 12 MP · 48 MP requested")
        precondition(high.deliveryNotice(.high) == nil && CapturePlan().deliveryNotice(.gate) == nil)
        precondition(high.ratio.crop(.gate).size == .gate)
    }

    private static func finder() {
        for r in UInt32(0)...3 {
            let p = CGPoint(x: 0.25, y: 0.125)
            let sensor = FinderGeometry.sensor(p, rotation: r)
            precondition(FinderGeometry.screen(sensor, rotation: r) == p)
            if r.isMultiple(of: 2) {
                let size = CGSize(width: 600, height: 450)
                let region = FinderGeometry.loupeRegion(point: sensor, rotation: r,
                    window: CGSize(width: 150, height: 112.5), finder: size)
                precondition(region == SIMD4<Float>(0.25, 0.125, 0.1, 0.1))
                for ratio in FrameRatio.allCases {
                    let crop = ratio.crop(.gate)
                    let frame = FinderGeometry.guide(ratio, size: size)
                    let corner = CGPoint(x: frame.minX / size.width, y: frame.minY / size.height)
                    let start = FinderGeometry.sensor(corner, rotation: r)
                    let x = r == 0 ? crop.x : crop.x + crop.size.width
                    let y = r == 0 ? crop.y : crop.y + crop.size.height
                    precondition(abs(start.x * 4032 - CGFloat(x)) < 0.001)
                    precondition(abs(start.y * 3024 - CGFloat(y)) < 0.001)
                }
            }
            if r == 0 { precondition(sensor == p && FinderGeometry.exif(r) == 1) }
            if r == 2 { precondition(sensor == CGPoint(x: 0.75, y: 0.875) && FinderGeometry.exif(r) == 3) }
        }
        for i in 0...100 {
            let n = Double(i) / 100
            precondition(abs(FocusScale.position(FocusScale.coordinate(n)) - n) < 1e-10)
        }
        precondition(FocusScale.position(0.81) - FocusScale.position(0.80) < 0.01)
        precondition(!Peaking.off.visible(.wide, adjusting: true))
        precondition(!Peaking.auto.visible(.wide, adjusting: false) && Peaking.auto.visible(.wide, adjusting: true))
        precondition(Peaking.on.visible(.wide, adjusting: false) && !Peaking.on.visible(.ultraWide, adjusting: true))
    }

    private static func mosaic() throws {
        let size = PixelSize(width: 12, height: 8)
        let full = PixelSize(width: 16, height: 12)
        let area: [Double] = [1, 1, 9, 13]
        let layout = try SensorLayout(buffer: full, bytesPerRow: 64, image: full, area: area, gate: size)
        let trimmed = try SensorLayout(buffer: size, bytesPerRow: 64, image: full, area: area, gate: size)
        precondition(layout.offset == 33 && layout.sameOrigin && layout.bufferPhase == 3)
        precondition(trimmed.offset == 0 && !trimmed.sameOrigin && trimmed.bufferPhase == 0)
        precondition((try? SensorLayout(buffer: full, bytesPerRow: 30, image: full, area: area, gate: size)) == nil)
        let skies: [SIMD3<Float>] = [SIMD3(0.35,0.55,0.74), SIMD3(0.72,0.45,0.18), SIMD3(1,1,1)]
        let daylight: [Double] = [0.5, 1, 1 / 1.7]
        var tags: [Int: [Double]] = [
            256: [16], 257: [12], 50829: area, 258: [14], 33421: [2, 2], 33422: [2, 1, 1, 0],
            50713: [2, 2], 50714: [64, 80, 96, 112], 50717: [10064], 50728: daylight,
            50964: [0.50, 0.30, 0.1642, 0.20, 0.70, 0.10, 0.02, 0.10, 0.7051]
        ]
        let profile = try BayerCalibration(tags, bayer: .rggb, kelvin: 5500, layout: layout)
        let other = try BayerCalibration(tags, bayer: .bggr, kelvin: 5500, layout: trimmed)
        precondition(profile.redSite == 3 && other.redSite == profile.redSite && profile.gains.min() == 1)
        precondition(abs(profile.gains.z - 1.7) < 0.001 && profile.gains.x == 2)
        // Odd horizontal inset within ActiveArea shifts the green sites too.
        let inset = try SensorLayout(buffer: full, bytesPerRow: 64, image: full, area: [], gate: PixelSize(width: 14, height: 12))
        tags[50829] = []
        tags[33422] = [0, 1, 1, 2]
        let shifted = try BayerCalibration(tags, bayer: .rggb, kelvin: 5500, layout: inset)
        precondition(shifted.redSite == 1 && shifted.black == SIMD4(80, 64, 112, 96))
        tags[50728] = [1.2, 1, 0.8]
        let warm = try BayerCalibration(tags, bayer: .rggb, kelvin: 3000, layout: inset)
        precondition(warm.gains.min() == 1 && warm.gains.y > 1)
        let gray = SIMD3<Float>(repeating: 0.18)
        precondition(simd_length(profile.transform * (profile.neutral * gray * profile.gains) - gray) < 0.0001)
        let device = MTLCreateSystemDefaultDevice()
        if device == nil { print("SKIP  No host Metal device. Running CPU patch checks.") }
        for sky in skies {
            var storage = [UInt16](repeating: 65535, count: layout.stride * full.height)
            for y in 0..<size.height {
                for x in 0..<size.width {
                    let site = (y % 2) * 2 + x % 2
                    let channel = site ^ profile.redSite
                    let value = sky[channel == 3 ? 2 : min(1, channel)]
                    let black = profile.black[site]
                    storage[layout.offset + y * layout.stride + x] = UInt16((black + value * (profile.white - black)).rounded())
                }
            }
            let stats = storage.withUnsafeBufferPointer {
                SensorSamples(words: $0.baseAddress! + layout.offset, width: size.width, height: size.height, stride: layout.stride)
            }
            precondition(stats.maximum <= Int(profile.white))
            func code(_ site: Int) -> Float {
                let sample = storage[layout.offset + (site / 2) * layout.stride + site % 2]
                return profile.normalized(sample, site: site, scale: 1)
            }
            let raw = SIMD3(code(3), (code(1) + code(2)) / 2, code(0))
            precondition(simd_length(raw - sky) < 0.0002)
            if sky.max() < profile.clip {
                let rgb = profile.transform * (raw * profile.gains)
                precondition(rgb.max()-rgb.min() > 0.1)
            }
            if let device {
                try shaders(device, profile, layout, storage)
                // Vertical black-to-sky boundary. White reconstruction may not
                // spread onto the dark side of a high-contrast window frame.
                for y in 0..<size.height {
                    for x in 0..<(size.width / 2) {
                        let site = (y % 2) * 2 + x % 2
                        storage[layout.offset + y * layout.stride + x] = UInt16(profile.black[site])
                    }
                }
                try shaders(device, profile, layout, storage, edge: true)
            }
        }
        if device != nil { print("PASS  Production Metal opposed/RCD kernel, padded Bayer sky patches") }
    }

    static func shaders(_ device: MTLDevice, _ profile: BayerCalibration,
                        _ layout: SensorLayout, _ storage: [UInt16], edge: Bool = false,
                        scale: Float = 1, look: ZeroProcessLook = .natural, ramp: Bool = false) throws {
        let common = try String(contentsOfFile: "Metal/BayerPipeline.h", encoding: .utf8)
        let source = try String(contentsOfFile: "Metal/Demosaic.metal", encoding: .utf8)
            .replacingOccurrences(of: "#include \"BayerPipeline.h\"", with: common)
        let options = MTLCompileOptions()
        options.mathMode = .safe
        let library = try device.makeLibrary(source: source, options: options)
        let queue = device.makeCommandQueue()!
        let command = queue.makeCommandBuffer()!
        let size = layout.origin.size
        let region = MTLRegionMake2D(0, 0, size.width, size.height)
        func texture(_ format: MTLPixelFormat) -> MTLTexture {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: size.width,
                                                               height: size.height, mipmapped: false)
            desc.storageMode = .shared
            desc.usage = [.shaderRead, .shaderWrite]
            return device.makeTexture(descriptor: desc)!
        }
        let raw = texture(.r16Uint), output = texture(.rgba16Unorm)
        storage.withUnsafeBufferPointer {
            raw.replace(region: region, mipmapLevel: 0, withBytes: $0.baseAddress! + layout.offset,
                        bytesPerRow: layout.stride * 2)
        }
        let crop = Crop(x: 0, y: 0, size: size)
        var data = profile.constants(crop: crop, scale: scale, look: look)
        let count = ((size.width + 14) / 15) * ((size.height + 14) / 15)
        let samples = device.makeBuffer(length: count * 16, options: .storageModeShared)!
        let mono = texture(.r32Float), camera = texture(.rgba32Float)
        for name in ["prepareBayer","demosaicBayer"] {
            let pass = command.makeComputeCommandEncoder()!
            pass.setComputePipelineState(try device.makeComputePipelineState(function: library.makeFunction(name: name)!))
            let inputs = name == "prepareBayer" ? [raw,mono] : [mono,mono,camera]
            for (i,t) in inputs.enumerated() { pass.setTexture(t,index: i) }
            pass.setBytes(&data,length: MemoryLayout<Calibration>.stride,index: 0)
            if name == "demosaicBayer" {
                var n: Float = 0
                pass.setBytes(&n,length: 4,index: 1)
            }
            pass.dispatchThreads(region.size,threadsPerThreadgroup: MTLSize(width: 4,height: 4,depth: 1))
            pass.endEncoding()
        }
        let pipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "developBayer")!)
        let encoder = command.makeComputeCommandEncoder()!
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(camera, index: 0)
        encoder.setTexture(output, index: 1)
        encoder.setBuffer(samples, offset: 0, index: 1)
        encoder.setBytes(&data, length: MemoryLayout<Calibration>.stride, index: 0)
        encoder.dispatchThreads(region.size, threadsPerThreadgroup: MTLSize(width: 4, height: 4, depth: 1))
        encoder.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        precondition(command.status == .completed)
        var pixels = [UInt16](repeating: 0, count: size.pixels * 4)
        pixels.withUnsafeMutableBytes {
            output.getBytes($0.baseAddress!, bytesPerRow: size.width * 8, from: region, mipmapLevel: 0)
        }
        for index in 0..<size.pixels {
            let start = 4 * index
            let rgb = pixels[start..<(start + 3)]
            let x = index % size.width
            if ramp {
                if x%8 == 4 && x > 8 {
                    precondition(Int(pixels[start+1])+4 >= Int(pixels[start-31]))
                }
            } else if edge && x < size.width/2-2 {
                precondition(rgb.max()! < 10000)
            } else if !edge || x >= size.width/2+2 {
                precondition(rgb.max()! > 10000)
                if !edge && storage[layout.offset + min(x,size.width-1)] >= UInt16((profile.white-1)/scale) {
                    precondition(Int(rgb.max()!) - Int(rgb.min()!) < 300)
                }
            }
        }
    }
}
