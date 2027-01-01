import AVFoundation
import SwiftUI
import ImageIO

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

    init(_ still: CapturedStill, overscan: Bool = true) throws {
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
        if w == 4224 && overscan {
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
    private var dark = [String: [Double]]()

    private var lastPatch = ProbeRow()
    private var partialSweep = [ProbeRow]()

    func run(_ step: Int, automated: Bool = false, surface: PreviewSurface? = nil, deferFits: Bool = false) async throws -> [ProbeRow] {
        partialSweep.removeAll()
        var rows = [ProbeRow]()
        if step == 6 { dark.removeAll() }
        do {
            for lens in RearLens.allCases {
                try Task.checkCancellation()
                let target = step == 2 ? (surface ?? PreviewSurface()) : PreviewSurface()
                try await engine.start(lens,controls: Controls(),surface: target)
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
                case 1:
                    // Keep the overscan cross-check independent of the controlled PTC.
                    let flat = try ProbeFrame(await engine.probeStill(iso: minimum,shutter: 0.01))
                    if lens == .ultraWide, let masked {
                        let rise = flat.bands[1].mean-masked[1].mean
                        let side = max(abs(flat.bands[0].mean-masked[0].mean),abs(flat.bands[2].mean-masked[2].mean))
                        let verdict = flat.bands[0].n == 0 || rise < 100 ? "inconclusive" :
                            (side < 0.02*rise ? "shielded candidate" : "illuminated")
                        rows.append(["probe":"4","shielding":verdict,"covered":"false"])
                    }
                    if automated {
                        rows.append(["probe":"5","status":"Inconclusive. Run capped and DC LED passes in Diagnostics."])
                    } else { rows += try await sweep(lens,covered: false) }
                case 6: rows += try await sweep(lens,covered: true)
                case 2: rows.append(try await engine.measureStream(fps: 30,seconds: 7,pan: true, saveFit: !automated && !deferFits))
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
            if step == 6 { dark.removeAll() }
            await engine.stop()
            if !partialSweep.isEmpty { return rows + partialSweep }
            throw error
        }
        return rows
    }

    private func patch(_ iso: Double, _ t: Double) async throws -> [Double] {
        try Task.checkCancellation()
        guard CapturePressure.current.rawValue < CapturePressure.serious.rawValue else {
            throw CameraFailure("Probe 5 paused by thermal or memory pressure. Cool the phone and retry.")
        }
        let still = try await engine.probeStill(iso: iso,shutter: t)
        let exif = still.photo.metadata[kCGImagePropertyExifDictionary as String] as? [String:Any]
        guard let sensitivity = (exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first,
              let duration = exif?[kCGImagePropertyExifExposureTime as String] as? NSNumber,
              LongSettings.matchesISO(sensitivity.doubleValue,target: iso),
              abs(duration.doubleValue-t) <= max(0.00002,t*0.03) else {
            throw CameraFailure("Probe 5 exposure did not settle.")
        }
        let frame = try autoreleasepool { try ProbeFrame(still,overscan: false) }
        lastPatch = ["measuredISO":sensitivity.stringValue,"measuredSeconds":String(duration.doubleValue),
                     "wordToDNG":String(frame.scale),"black":String(describing: frame.black)]
        return frame.raw
    }

    private func sweep(_ lens: RearLens, covered: Bool) async throws -> [ProbeRow] {
        let clip = lens == .wide ? 0.83354 : 0.87716
        let levels: [Double] = [18,35,50,64,100,200,320,400,500,640,800,1000,1250,1600,3200,6400,7840]
        var rows = [ProbeRow]()
        var previous: (iso: Double, normalized: Double, read: Double)?
        for iso in levels.filter(lens.iso.contains) {
            let key = lens.title + String(iso)
            var row: ProbeRow = ["probe":"5","iso":String(iso),"stage":covered ? "dark" : "DC LED"]
            if covered {
                dark[key] = nil
                var sum = [Double](repeating: 0,count: 4)
                var offset = 0.0
                for pair in 0..<16 {
                    let t = 0.000015*pow(0.001/0.000015,Double(pair)/15)
                    var a = try await patch(iso,t)
                    var first = lastPatch
                    var b = try await patch(iso,t)
                    var retries = 0
                    func matched(_ x: ProbeRow, _ y: ProbeRow) -> Bool {
                        guard let left = x["measuredSeconds"].flatMap(Double.init),
                              let right = y["measuredSeconds"].flatMap(Double.init) else { return false }
                        return x["measuredISO"] == y["measuredISO"] &&
                            abs(left-right) <= max(0.000001,t*0.03)
                    }
                    // The first exposure after a step can be one setting late.
                    // Keep the latest frame and reacquire only on EXIF mismatch.
                    while !matched(first,lastPatch) && retries < 2 {
                        row["pair\(pair)_mismatch\(retries)"] = "\(first) -> \(lastPatch)"
                        a = b
                        first = lastPatch
                        b = try await patch(iso,t)
                        retries += 1
                    }
                    row["pair\(pair)_exposures"] = "\(first) / \(lastPatch)"
                    for phase in 0..<4 {
                        let p = PhotonTransfer(a,b,phase: phase,dark: true)
                        let mask = ["median":String(p.median),"MAD":String(p.mad),"cutoff":String(p.cutoff),
                                    "min":String(p.minimum),"max":String(p.maximum),"low":String(p.rejectedLow),
                                    "high":String(p.rejectedHigh),"invalid":String(p.invalid),"rejected":String(4096-p.n)]
                        row["pair\(pair)_\(phase)_mask"] = mask.keys.sorted().map { "\($0)=\(mask[$0]!)" }.joined(separator: ",")
                        var failures = p.darkFailures
                        if !matched(first,lastPatch) { failures.append("exposure mismatch") }
                        if !failures.isEmpty {
                            row["status"] = "Inconclusive. Invalid dark pair"
                            row["lens"] = lens.title
                            row["pair"] = String(pair)
                            row["phase"] = String(phase)
                            row["seconds"] = String(t)
                            row["mean"] = String(p.mean)
                            row["variance"] = String(p.variance)
                            row["rawN"] = "4096"
                            row["n"] = String(p.n)
                            row["failed"] = failures.joined(separator: ",")
                            for (key,value) in mask { row[key] = value }
                            row["thresholds"] = PhotonTransfer.darkThresholds
                            for (key,value) in first { row["A."+key] = value }
                            for (key,value) in lastPatch { row["B."+key] = value }
                            partialSweep = rows.map { prior in
                                var entry = prior
                                entry["lens"] = lens.title
                                return entry
                            } + [row]
                            LogStore.shared.error("Invalid dark pair \(row)")
                            throw CameraFailure("Invalid dark pair. Cover both lenses and repeat Probe 5.")
                        }
                        sum[phase] += p.variance/16
                        offset = max(offset,abs(p.mean))
                        row["pair\(pair)_\(phase)"] = "\(t),\(p.mean),\(p.variance),\(p.n)"
                    }
                }
                dark[key] = sum
                row["darkVariance"] = String(describing: sum)
                row["maxOffset"] = String(offset)
                row["status"] = "16 dark pairs"
            } else {
                guard let floor = dark[key] else { throw CameraFailure("Run the capped Probe 5 pass first.") }
                // Meter the flat on the sensor. Automatic video metering includes
                // an ISP tone curve and is unsuitable for choosing PTC steps.
                var time = (0.002*100/iso).bounded(Controls.seconds)
                for _ in 0..<4 {
                    let pilot = try await patch(iso,time)
                    let green = PhotonTransfer(pilot,pilot,phase: 1,dark: false).mean
                    if (0.12...0.28).contains(green) { time *= 0.18/green; break }
                    time = (time*(0.18/max(green,0.001)).bounded(0.125...8)).bounded(Controls.seconds)
                }
                var series = [[PhotonTransfer]](repeating: [],count: 4)
                let targets = [0.024,0.045,0.08,0.13,0.20,0.30,0.42,0.54]
                for (index,target) in targets.enumerated() {
                    let t = time*target/0.18
                    guard Controls.seconds.contains(t) else { continue }
                    let a = try await patch(iso,t), b = try await patch(iso,t)
                    for phase in 0..<4 {
                        let p = PhotonTransfer(a,b,phase: phase,dark: false)
                        row["flat\(index)_\(phase)"] = "\(t),\(p.mean),\(p.variance),\(p.rhoX),\(p.rhoY),\(p.drift)"
                        if p.valid(clip: clip) { series[phase].append(p) }
                    }
                }
                var green = [Double]()
                for phase in 0..<4 {
                    guard let fit = PhotonTransfer.fit(series[phase],floor: floor[phase]) else {
                        row["phase\(phase)"] = "Inconclusive. Check range, correlation, flicker or linearity."
                        continue
                    }
                    row["phase\(phase)"] = "S=\(fit) O=\(floor[phase]) inputRead=\(sqrt(floor[phase])/fit)"
                    if phase == 1 || phase == 2 { green.append(fit) }
                }
                if green.count == 2 {
                    let slope = (green[0]+green[1])*0.5
                    let normalized = slope/iso
                    let read = sqrt((floor[1]+floor[2])*0.5)/slope
                    row["S_G/ISO"] = String(normalized)
                    row["inputRead"] = String(read)
                    row["status"] = "Valid green PTC"
                    if let previous {
                        row["previousISO"] = String(previous.iso)
                        row["readRatio"] = String(read/previous.read)
                        if read <= 0.75*previous.read && abs(normalized/previous.normalized-1) <= 0.1 {
                            row["status"] = "Candidate read-noise drop. Repeat both passes independently."
                        }
                    }
                    previous = (iso,normalized,read)
                } else {
                    row["status"] = "Inconclusive green PTC"
                    previous = nil
                }
            }
            rows.append(row)
        }
        return rows
    }
}

struct DeviceProbeRunner: View {
    @Binding private var running: Bool

    init(running: Binding<Bool>) { _running = running }

    @Environment(\.scenePhase) private var phase
    @State private var lab = CalibrationLab()
    @State private var sweepSurface = PreviewSurface()
    @State private var task: Task<Void,Never>?
    @State private var power = ExposurePower()
    @State private var rows: [ProbeRow] = []
    @State private var message = "No photos are saved. Keep this screen open during each pass."
    @State private var step = 0
    @State private var watts = ""
    private let instructions = [
        "Cover both rear lenses. Record packing, black levels, the active format, overscan and DNG opcodes.",
        "Probe 5 flats. Run the capped sweep first. Illuminate a uniform diffuser with a flicker-free DC LED. Avoid PWM. Keep steady through both lenses.",
        "Pan left and right across one vertical high-contrast edge for 14 seconds. Keep the phone in landscape.",
        "Unplug the charger. Run 30 fps for two minutes on each lens.",
        "Repeat at 15 fps for two minutes on each lens.",
        "Test screen dimming and brightness restoration. You can also lock the screen during this test.",
        "Probe 5 dark sweep. Cap both lenses tightly. Keep the phone cool for 16 pairs per ISO. Then run the DC LED flats in pass 2."
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading,spacing: 16) {
                Text("Day 1 calibration").font(.title.bold())
                Text("Pass \(step+1) of 7 · Both lenses").foregroundStyle(.mint)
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
                        Button("Next") { step += 1 }.disabled(step == 6)
                    }
                    if step == 1 || step == 6 {
                        Button(step == 1 ? "Go to capped sweep" : "Go to DC LED flats") { step = step == 1 ? 6 : 1 }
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
        .overlay {
            if step == 2 && task != nil {
                ZStack(alignment: .bottom) {
                    Color.black
                    SweepFinder(surface: sweepSurface).aspectRatio(4.0/3.0,contentMode: .fit)
                        .frame(maxWidth: .infinity,maxHeight: .infinity).allowsHitTesting(false)
                    Button("Stop") { task?.cancel() }.buttonStyle(.glass).padding()
                }
            }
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
                    let output = try await lab.run(step,surface: sweepSurface)
                    for row in output { add(row) }
                    if let failure = output.first(where: { $0["status"]?.hasPrefix("Inconclusive") == true }) {
                        message = failure["status"] ?? "Probe incomplete."
                        return
                    }
                }
                message = "Pass complete. Review the readings or continue to the next pass."
            } catch {
                message = Task.isCancelled ? "Stopped." : error.localizedDescription
            }
        }
    }
}
