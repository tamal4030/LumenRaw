import AVFoundation
import SwiftUI

typealias ProbeRow = [String:String]

private struct Distribution {
    var mean = 0.0
    var m2 = 0.0
    var n = 0.0
    mutating func add(_ value: Double) {
        n += 1
        let delta = value-mean
        mean += delta/n
        m2 += delta*(value-mean)
    }
    var variance: Double { m2/max(n-1,1) }
    var summary: String { "mean \(mean) sd \(sqrt(variance))" }
}

private struct ProbeFrame {
    let samples: SensorSamples
    let format: String
    let dng: NativeDNG
    let scale: Double
    let black: [Double]
    let raw: [Double]
    let bands: [Distribution]

    init(_ still: CapturedStill) throws {
        guard let b = still.photo.pixelBuffer, let data = still.photo.fileDataRepresentation(),
              CVPixelBufferLockBaseAddress(b,.readOnly) == kCVReturnSuccess else { throw CameraFailure("Missing probe data.") }
        defer { CVPixelBufferUnlockBaseAddress(b,.readOnly) }
        guard CVPixelBufferGetPlaneCount(b) <= 1,
              CVPixelBufferGetPixelFormatType(b) == still.shot.plan.lens.bayer.rawValue else {
            throw CameraFailure("Unexpected sensor format.")
        }
        let one = CVPixelBufferGetPlaneCount(b) == 1
        let base = one ? CVPixelBufferGetBaseAddressOfPlane(b,0) : CVPixelBufferGetBaseAddress(b)
        guard let p = base?.assumingMemoryBound(to: UInt16.self) else { throw CameraFailure("Cannot lock Bayer probe.") }
        let row = one ? CVPixelBufferGetBytesPerRowOfPlane(b,0) : CVPixelBufferGetBytesPerRow(b)
        let w = one ? CVPixelBufferGetWidthOfPlane(b,0) : CVPixelBufferGetWidth(b)
        let h = one ? CVPixelBufferGetHeightOfPlane(b,0) : CVPixelBufferGetHeight(b)
        let tags = try NativeDNG(data)
        dng = tags
        format = FourCC(CVPixelBufferGetPixelFormatType(b)).fourCC
        guard let width = try tags.tag(256).first.flatMap(Int.init(exactly:)),
              let height = try tags.tag(257).first.flatMap(Int.init(exactly:)),
              let bits = try tags.tag(258).first.flatMap(Int.init(exactly:)), (1...16).contains(bits) else {
            throw CameraFailure("Invalid dimensions or depth in probe frame.")
        }
        let layout = try SensorLayout(buffer: PixelSize(width: w,height: h),bytesPerRow: row,
                                      image: PixelSize(width: width,height: height),area: tags.tag(50829))
        let start = p.advanced(by: layout.offset)
        let codes = SensorSamples(words: start,width: 4032,height: 3024,stride: row/2)
        samples = codes
        let reference = (try? tags.referenceCodes(layout: layout,samples: codes)) ?? []
        let white = try tags.tag(50717).first ?? 4095
        guard white.isFinite, (1...65535).contains(white) else { throw CameraFailure("Invalid WhiteLevel.") }
        let multiplier = try codes.scale(reference: reference,bits: bits,
                                          white: Float(white),bayer: still.shot.plan.lens.bayer)
        scale = Double(multiplier.factor)
        let levels = try tags.tag(50714)
        guard (levels.count == 1 || levels.count == 4), levels.allSatisfy({ $0 >= 0 && $0 < white }) else { throw CameraFailure("Invalid BlackLevel.") }
        black = levels
        var patch = [Double]()
        for y in 1448..<1576 {
            for x in 1952..<2080 {
                let site = ((y & 1)*2 + (x & 1)) ^ layout.phase
                let b = levels[site % levels.count]
                let sample = Double(start[y*layout.stride+x]) * Double(multiplier.factor)
                patch.append((sample-b)/(white-b))
            }
        }
        raw = patch
        var areas = [Distribution](repeating: Distribution(),count: 3)
        if w == 4224 {
            for y in 0..<h {
                for x in 0..<w {
                    areas[x<96 ? 0 : (x<4128 ? 1 : 2)].add(Double(p[y*layout.stride+x])*Double(multiplier.factor))
                }
            }
        }
        bands = areas
    }

    func opcode(_ tag: Int) throws -> ProbeRow {
        let data = try dng.opcodeBytes(tag)
        var row = ["probe":"6","tag":String(tag),"byteCount":String(data.count),"base64":data.base64EncodedString()]
        guard data.count >= 4 else { return row }
        func number(_ offset: Int) -> Int {
            Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset,as: UInt32.self).bigEndian })
        }
        func real(_ offset: Int) -> Double {
            Double(bitPattern: data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset,as: UInt64.self).bigEndian })
        }
        var offset = 4
        for n in 0..<min(4096,number(0)) {
            guard offset+16 <= data.count else { throw CameraFailure("Truncated opcode list.") }
            let id = number(offset), length = number(offset+12)
            var info = "id=\(id) version=\(number(offset+4)) flags=\(number(offset+8)) paramSize=\(length)"
            offset += 16
            guard offset+length <= data.count else { throw CameraFailure("Invalid opcode size.") }
            if id == 9 && length >= 76 {
                info += " MapOrigin=\(real(offset+56)),\(real(offset+64)) MapSpacing=\(real(offset+40)),\(real(offset+48))"
            }
            row["opcode\(n)"] = info
            offset += length
        }
        return row
    }
}

actor CalibrationLab {
    private let executor = DispatchSerialQueue(label: "com.lumenraw.probes",qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }
    private let engine = CameraEngine()
    private var masked: [Distribution]?

    func run(_ step: Int, automated: Bool = false) async throws -> [ProbeRow] {
        var rows = [ProbeRow]()
        do {
            for lens in RearLens.allCases {
                try Task.checkCancellation()
                try await engine.start(lens,controls: Controls(),surface: PreviewSurface())
                try await Task.sleep(for: .milliseconds(600))
                let first = rows.count
                let minimum = lens.iso.lowerBound
                switch step {
                case 0:
                    rows.append(await engine.calibrationFormat())
                    let still = try await engine.probeStill(iso: minimum,shutter: 1)
                    let f = try ProbeFrame(still)
                    rows.append(["probe":"1","FourCC":f.format,"observedMaxADU":String(f.samples.maximum),
                                 "medianDN":String(f.samples.median),"BlackLevel":String(describing: f.black),
                                 "BlackLevelRepeatDim":String(describing: try f.dng.tag(50713)),
                                 "wordToDNG":String(f.scale),"rawShift":f.scale == 0.0625 ? "2" : "0",
                                 "usedBits":String(f.samples.usedBits,radix: 16),"maxLocked":String(still.shot.reading.seconds)])
                    for tag in [51008,51009,51022] { rows.append(try f.opcode(tag)) }
                    if lens == .ultraWide {
                        if !automated || abs(f.raw.reduce(0,+) / Double(f.raw.count)) < 0.025 { masked = f.bands }
                        rows.append(["probe":"4","covered":automated ? "unverified" : "true","left":f.bands[0].summary,
                                     "active":f.bands[1].summary,"right":f.bands[2].summary])
                    }
                case 1: rows += try await ramp(lens)
                case 2: rows.append(try await engine.measureStream(fps: 30,seconds: 7,pan: true, saveFit: !automated))
                default:
                    let start = await MainActor.run { UIDevice.current.batteryLevel }
                    var item = try await engine.measureStream(fps: step == 3 ? 30 : 15,seconds: 120,pan: false)
                    let end = await MainActor.run { UIDevice.current.batteryLevel }
                    item["batteryFractionChange"] = String(start-end)
                    item["mW"] = "External meter required. iOS exposes battery fraction only."
                    rows.append(item)
                }
                for i in first..<rows.count { rows[i]["lens"] = lens.title }
                await engine.stop()
            }
        } catch {
            await engine.stop()
            throw error
        }
        return rows
    }

    private func ramp(_ lens: RearLens) async throws -> [ProbeRow] {
        var rows = [ProbeRow]()
        var gains = [(Double,Double)]()
        let base = (await engine.read()) ?? Reading()
        let levels: [Double] = [18,35,50,64,100,200,400,800,1600,3200,7840]
        for iso in levels.filter(lens.iso.contains) {
            var signals = [[Double]](repeating: [],count: 3)
            var noise = signals
            for factor in [0.25,1.0,2.0] {
                try Task.checkCancellation()
                let time = (base.seconds*base.iso/iso*factor).bounded(0.000015...0.033)
                let a = try ProbeFrame(await engine.probeStill(iso: iso,shutter: time))
                let b = try ProbeFrame(await engine.probeStill(iso: iso,shutter: time))
                if lens == .ultraWide && factor == 1 && iso == 18 && masked == nil {
                    rows.append(["probe":"4","shielding":"inconclusive without a dark reference",
                                 "left":a.bands[0].summary,"active":a.bands[1].summary,"right":a.bands[2].summary])
                }
                if lens == .ultraWide && factor == 1 && iso == 18, let masked {
                    let area = a.bands
                    let rise = area[1].mean-masked[1].mean
                    let side = max(abs(area[0].mean-masked[0].mean),abs(area[2].mean-masked[2].mean))
                    let verdict = area[0].n == 0 || rise < 100 ? "inconclusive" :
                        (side < 0.02*rise ? "shielded candidate" : "illuminated")
                    rows.append(["probe":"4","covered":"false","left":area[0].summary,"active":area[1].summary,
                                 "right":area[2].summary,"shielding":verdict])
                }
                var mean = [Distribution](repeating: Distribution(),count: 3), differences = mean
                for i in a.raw.indices {
                    let parity = ((i/128)%2*2+i%2)^lens.bayer.redSite
                    let channel = parity == 3 ? 2 : min(1,parity)
                    mean[channel].add((a.raw[i]+b.raw[i])*0.5)
                    differences[channel].add(a.raw[i]-b.raw[i])
                }
                for c in 0..<3 where (0.003...0.75).contains(mean[c].mean) {
                    signals[c].append(mean[c].mean)
                    noise[c].append(differences[c].variance/2)
                }
            }
            var row: ProbeRow = ["probe":"5","iso":String(iso)]
            for c in 0..<3 {
                let x = signals[c], y = noise[c]
                guard x.count >= 2 else { row["channel\(c)"] = "insufficient unsaturated flats"; continue }
                let mx = x.reduce(0,+)/Double(x.count), my = y.reduce(0,+)/Double(y.count)
                var xy = 0.0, xx = 0.0
                for j in x.indices { xy += (x[j]-mx)*(y[j]-my); xx += (x[j]-mx)*(x[j]-mx) }
                guard xx > 1e-8 else { continue }
                let slope = xy/xx
                row["channel\(c)"] = "S=\(slope) O=\(my-mx*slope)"
                if c == 1 && slope > 0 { gains.append((iso,slope)) }
            }
            rows.append(row)
        }
        if let a = gains.first, let b = gains.dropFirst().first, a.0 == lens.iso.lowerBound {
            let ratio = (a.1/a.0)/(b.1/b.0)
            rows.append(["probe":"5","lowISO":String(a.0),"normalizedSlopeRatio":String(ratio),
                         "knee":(0.8...1.2).contains(ratio) ? "consistent with analog gain" : "possible extended gain"])
        }
        return rows
    }
}

struct DeviceProbeRunner: View {
    @Binding private var running: Bool

    init(running: Binding<Bool>) { _running = running }

    @Environment(\.scenePhase) private var phase
    @State private var lab = CalibrationLab()
    @State private var task: Task<Void,Never>?
    @State private var power = ExposurePower()
    @State private var rows: [ProbeRow] = []
    @State private var message = "No photos are saved. Keep this screen open during each pass."
    @State private var step = 0
    @State private var watts = ""
    private let instructions = [
        "Cover both rear lenses. Record packing, black levels, Format 54, overscan and DNG opcodes.",
        "Uncover both lenses and aim at an evenly lit flat field. Hold still for paired ISO ramps.",
        "Pan left and right across one vertical high-contrast edge for 14 seconds. Keep the phone in landscape.",
        "Unplug the charger. Run 30 fps for two minutes on each lens.",
        "Repeat at 15 fps for two minutes on each lens.",
        "Test screen dimming and brightness restoration. You can also lock the screen during this test."
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading,spacing: 16) {
                Text("Day 1 calibration").font(.title.bold())
                Text("Pass \(step+1) of 6 · Both lenses").foregroundStyle(.mint)
                Text(instructions[step])
                if step == 3 || step == 4 {
                    Text("iOS reports battery level only. Enter an external meter reading after the pass if available.")
                    TextField("Measured mean mW",text: $watts).keyboardType(.decimalPad)
                    Button("Record meter result") {
                        if let measured = Double(watts), measured > 0 {
                            add(["probe":"2","source":"external","mW":String(measured),"fps":step == 3 ? "30" : "15"])
                            watts = ""
                        }
                    }
                }
                if task == nil {
                    Button("Run this pass",action: start).buttonStyle(.glassProminent)
                    HStack {
                        Button("Previous") { step -= 1 }.disabled(step == 0)
                        Spacer()
                        Button("Next") { step += 1 }.disabled(step == 5)
                    }
                } else {
                    ProgressView()
                    Button("Stop") { task?.cancel() }
                }
                Text(message).font(.callout).foregroundStyle(.secondary)
                if !rows.isEmpty {
                    Button("Copy full calibration JSON") {
                        do {
                            let data = try JSONEncoder().encode(rows)
                            UIPasteboard.general.string = String(decoding: data,as: UTF8.self)
                            message = "Copied \(rows.count) calibration records."
                        } catch { message = error.localizedDescription }
                    }.buttonStyle(.glass)
                    ForEach(rows.indices.reversed(),id: \.self) { i in
                        let row = rows[i]
                        let number = row["probe"] ?? ""
                        let lens = row["lens"] ?? "Display"
                        let status = row["status"] ?? row["shielding"] ?? "Recorded"
                        Text("Probe \(number) · \(lens) · \(status)").font(.caption)
                    }
                }
            }.padding(20)
        }
        .navigationBarBackButtonHidden(running)
        .interactiveDismissDisabled(running)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            if power.isActive { task?.cancel(); restore() }
        }
        .onChange(of: phase) {
            if phase == .background || (phase != .active && power.isActive) { task?.cancel(); restore() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willTerminateNotification)) { _ in restore() }
        .onDisappear { task?.cancel(); restore() }
    }

    private func add(_ row: ProbeRow) {
        rows.append(row)
        let short = row.filter { $0.key != "base64" }
        if let bytes = try? JSONEncoder().encode(short) {
            LogStore.shared.notice(String(decoding: bytes,as: UTF8.self))
        }
    }
    private func restore() {
        guard power.isActive else { return }
        let record = step == 5
        power.restore { restored in
            if record { add(["probe":"7","brightnessRestored":String(restored)]) }
        }
    }
    private func start() {
        guard task == nil, !running else { return }
        running = true
        message = "Running pass \(step+1)…"
        task = Task {
            defer { restore(); task = nil; running = false }
            do {
                if step != 5 {
                    guard await AVCaptureDevice.requestAccess(for: .video) else { throw CameraFailure("Allow camera access.") }
                }
                try Task.checkCancellation()
                while UIApplication.shared.applicationState == .inactive {
                    try await Task.sleep(for: .milliseconds(50))
                }
                guard UIApplication.shared.applicationState == .active else { throw CancellationError() }
                power.start()
                if step == 5 {
                    power.dim()
                    try await Task.sleep(for: .seconds(3))
                    let restored = await power.restoreAndVerify()
                    add(["probe":"7","brightnessRestored":String(restored)])
                } else {
                    for row in try await lab.run(step) { add(row) }
                }
                message = "Pass complete. Review the readings or continue to the next pass."
            } catch {
                message = Task.isCancelled ? "Stopped." : error.localizedDescription
            }
        }
    }
}
