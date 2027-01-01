import SwiftUI
import AVFoundation
import Combine

extension Color {
    static let cameraYellow = Color(red: 1, green: 214.0 / 255, blue: 10.0 / 255)
}

struct CameraView: View {
    let usbMode: USBMode?
    @Environment(\.scenePhase) private var phase
    @Bindable var model: CameraModel

    private struct SessionKey: Equatable {
        let running: Bool
        let lens: RearLens
        let retry: Int
        let remoteFinished: Bool
    }

    var body: some View {
        let key = SessionKey(running: phase != .background && model.panel == nil, lens: usbMode == .remote && !model.remoteFinished ? .wide : model.plan.lens, retry: model.retry, remoteFinished: model.remoteFinished)
        GeometryReader { geo in
            let wide = geo.size.width > geo.size.height
            ZStack(alignment: .top) {
                if wide {
                    landscape(width: geo.size.width, height: geo.size.height)
                } else {
                    VStack(spacing: 0) {
                        topBar.frame(height: 52)
                        Spacer(minLength: 0)
                        FinderView(model: model)
                            .aspectRatio(3.0 / 4, contentMode: .fit)
                            .layoutPriority(-1)
                        Spacer(minLength: 0)
                        controls
                    }
                }
                if model.drawer {
                    Color.clear.contentShape(Rectangle()).onTapGesture { toggleDrawer() }
                    CameraDrawer(model: model)
                        .frame(maxWidth: 420, maxHeight: min(380, geo.size.height - 62))
                        .padding(.horizontal, 16).padding(.top, wide ? 8 : 56)
                        .transition(.opacity)
                }
                if let message = model.problem {
                    recovery(message)
                }
                if let notice = model.notice {
                    Button { model.notice = nil } label: {
                        HStack {
                            Text(notice).multilineTextAlignment(.leading)
                            Image(systemName: "xmark.circle.fill")
                        }
                        .font(.callout).padding(16)
                    }
                    .glassEffect(.regular, in: .rect(cornerRadius: 24))
                    .padding(.horizontal, 16).padding(.top, 62)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .disabled(model.usbRunning)
            .overlay(alignment: .top) {
                if model.usbRunning {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("USB Diagnostics Running…").font(.subheadline.bold())
                    }
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .background(.regularMaterial, in: Capsule()).padding(.top, 8)
                }
            }
        }
        .foregroundStyle(.white)
        .background { Color.black.ignoresSafeArea() }
        .tint(.cameraYellow)
        .statusBarHidden()
        .task(id: key) { await model.connect(key.running, usb: usbMode) }
        .task(id: key.running) { if key.running { await model.sensors.run() } }
        .onChange(of: phase, initial: true) {
            if usbMode == .remote { model.remoteScene(phase) }
            if phase != .active {
                if model.remaining > 0 { model.cancelTimer() }
                model.interrupt()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in model.interrupt() }
        .onReceive(NotificationCenter.default.publisher(for: UIScene.willDeactivateNotification)) { _ in model.interrupt() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willTerminateNotification)) { _ in
            model.terminateRemote()
            model.interrupt()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            model.pressureChanged()
        }
        .onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)
            .receive(on: DispatchQueue.main)) { _ in
            if ProcessInfo.processInfo.thermalState != .nominal { model.pressureChanged() }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureSession.wasInterruptedNotification)
            .receive(on: DispatchQueue.main)) { event in
            if let session = event.object as? AVCaptureSession {
                let reason = (event.userInfo?[AVCaptureSessionInterruptionReasonKey] as? NSNumber)?.intValue ?? -1
                model.sessionEvent(ObjectIdentifier(session),reason: reason)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureSession.interruptionEndedNotification)
            .receive(on: DispatchQueue.main)) { event in
            if let session = event.object as? AVCaptureSession { model.sessionEvent(ObjectIdentifier(session),reason: nil) }
        }
        .sheet(isPresented: $model.needsDark, onDismiss: model.closeCalibration) {
            CalibrationSheet(model: model)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .interactiveDismissDisabled(model.calibrating)
        }
        .alert("Recover long exposure?", isPresented: $model.recovery) {
            Button("Finish and save") { model.recover(true) }
            Button("Discard", role: .destructive) { model.recover(false) }
            Button("Later", role: .cancel) {}
        } message: { Text("The last complete checkpoint can be developed and saved to Photos.") }
        .onChange(of: model.geotag) { model.sensors.track(model.geotag && key.running) }
        .fullScreenCover(item: $model.panel, onDismiss: { model.refresh() }) { panel in
            switch panel {
            case .diagnostics:
                NavigationStack {
                    if model.cameraReleased { ProbeView { model.panel = nil } }
                    else { ProgressView("Releasing camera…") }
                }
            case .review:
                if model.cameraReleased { ReviewView(album: model.album,cameraReleased: model.cameraReleased) }
                else { ProgressView("Releasing camera…") }
            case .logs: LogConsoleView()
            }
        }
    }

    private func toggleDrawer() {
        model.drawer.toggle()
    }

    private func modes(vertical: Bool) -> some View {
        let layout = vertical ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
        return layout {
            ForEach([true,false], id: \.self) { active in
                Button { model.selectMode(active) } label: {
                    Text(active ? "LONG EXP" : "PRO")
                        .font(.system(size: vertical ? 10 : 12,weight: .bold)).tracking(0.5)
                        .foregroundStyle(model.longMode == active ? Color.black : .white)
                        .frame(width: vertical ? 76 : 104,height: 44)
                        .background(model.longMode == active ? Color.cameraYellow : .clear,in: Capsule())
                        .contentShape(Rectangle())
                }
            }
        }.background(.white.opacity(0.09),in: vertical ? AnyShape(RoundedRectangle(cornerRadius: 18)) : AnyShape(Capsule()))
            .disabled(model.locked && !model.recording)
    }

    private var styleMenu: some View {
        Menu {
            ForEach(LongExpStyle.allCases,id: \.self) { style in
                Button { model.long.style = style } label: {
                    if style == model.long.style { Label(style.title,systemImage: "checkmark") }
                    else { Text(style.title) }
                }
            }
        } label: {
            Text(model.long.style.title).font(.caption.bold()).lineLimit(2).multilineTextAlignment(.center)
                .padding(.horizontal,8).frame(minHeight: 44).glassEffect()
        }
    }

    private var durationMenu: some View {
        Menu {
            ForEach(LongSettings.durations,id: \.self) { s in
                Button {
                    model.long.seconds = s
                } label: {
                    if s == model.long.seconds { Label(LongSettings.label(s),systemImage: "checkmark") }
                    else { Text(LongSettings.label(s)) }
                }
            }
        } label: {
            Text(LongSettings.label(model.long.seconds)).font(.subheadline.bold()).foregroundStyle(Color.cameraYellow)
                .frame(minWidth: 56,minHeight: 44).glassEffect()
        }
    }

    private var modeMenu: some View {
        Menu {
            Button("Zero Processing · 12 MP") { model.plan.high = false }
            if model.plan.lens == .wide {
                Button("48 MP · Processed") { model.plan.high = true; model.plan.constrain() }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "camera.aperture")
                Text(model.plan.high ? "48 MP" : "12 MP")
            }.padding(.horizontal, 8).frame(height: 44).glassEffect()
        }
        .accessibilityLabel(model.plan.high ? "48 megapixel processed" : "Zero Processing 12 megapixel")
    }

    private var tools: some View {
        Button(action: toggleDrawer) {
            HStack(spacing: 5) {
                Image(systemName: "slider.horizontal.3")
                Image(systemName: model.drawer ? "chevron.up" : "chevron.down").font(.caption2)
            }
            .foregroundStyle(model.drawer ? Color.cameraYellow : .white)
            .frame(width: 62, height: 44).glassEffect()
        }.accessibilityLabel("Camera tools")
    }

    private var formatMenu: some View {
        Menu {
            ForEach(model.plan.formats.filter { !model.longMode || $0 != .raw }, id: \.self) { kind in
                Button { model.plan.format = kind } label: {
                    let title = model.plan.label(for: kind)
                    if model.plan.format == kind { Label(title, systemImage: "checkmark") }
                    else { Text(title) }
                }
            }
            if !model.longMode && model.plan.format == .heic {
                Toggle("EDR Gain Map", isOn: $model.plan.edr)
            }
        } label: {
            Text(model.plan.format == .raw ? "RAW" : model.plan.format.rawValue)
                .foregroundStyle(Color.cameraYellow)
                .frame(minWidth: 74, minHeight: 44).glassEffect()
        }
        .accessibilityLabel(model.plan.formatLabel)
    }

    private var thumbnail: some View {
        Button { model.panel = .review } label: {
            Group {
                if let thumb = model.thumbnail {
                    Image(uiImage: thumb).resizable().scaledToFill()
                } else {
                    Image(systemName: "photo.on.rectangle").font(.title3)
                }
            }
            .frame(width: 52, height: 52)
            .background(.white.opacity(0.1))
            .clipShape(.rect(cornerRadius: 15))
            .overlay(RoundedRectangle(cornerRadius: 15).stroke(.white.opacity(0.28), lineWidth: 0.8))
        }
        .accessibilityLabel("Review LumenRaw album")
    }

    private var timerMenu: some View {
        Menu {
            ForEach([0, 3, 5, 10], id: \.self) { delay in
                Button(delay == 0 ? "Off" : "\(delay) seconds") { model.timer = delay }
            }
        } label: {
            VStack(spacing: 1) {
                Image(systemName: "timer").font(.title2)
                if model.timer > 0 { Text("\(model.timer)s").font(.caption.bold()) }
            }
            .foregroundStyle(model.timer == 0 ? Color.white : .cameraYellow)
            .frame(width: 52, height: 52).glassEffect()
        }.accessibilityLabel("Self-timer")
    }

    private var shutter: some View {
        Button(action: model.shutter) {
            ZStack {
                Circle().stroke(.white, lineWidth: 3).frame(width: 76, height: 76)
                if model.recording {
                    ProgressRing(live: model.live, seconds: model.long.seconds, calibration: model.calibrating)
                    RoundedRectangle(cornerRadius: 7).fill(.red).frame(width: 29,height: 29)
                } else if model.busy {
                    ProgressView().tint(.cameraYellow)
                } else if model.remaining > 0 {
                    RoundedRectangle(cornerRadius: 7).fill(Color.cameraYellow).frame(width: 28, height: 28)
                } else {
                    Circle().fill(.white).frame(width: 65, height: 65)
                }
            }
        }
        .accessibilityLabel(model.calibrating ? "Cancel calibration" : (model.recording ? "Stop and save" : (model.remaining > 0 ? "Cancel timer" : "Take photo")))
        .disabled(!model.active || (model.busy && !model.recording))
        .opacity(model.active ? 1 : 0.45)
    }

    private func lenses(vertical: Bool) -> some View {
        let stack = vertical ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
        return stack {
            ForEach([RearLens.ultraWide, .wide], id: \.self) { lens in
                let selected = model.plan.lens == lens
                Button { model.switchLens(lens) } label: {
                    Text(lens == .wide ? "1×" : "0.5×")
                        .font(.subheadline.weight(.semibold)).monospacedDigit()
                        .foregroundStyle(selected ? Color.cameraYellow : Color.white)
                        .frame(width: 60, height: 44)
                        .background(.white.opacity(selected ? 0.16 : 0), in: Capsule())
                }.accessibilityLabel(lens.title)
            }
        }
        .glassEffect()
    }

    private func landscape(width: CGFloat, height: CGFloat) -> some View {
        let gate = max(1, min((height - 16) * 4 / 3, width - 264))
        return HStack(spacing: 0) {
            ZStack {
                VStack(spacing: 8) {
                    if model.longMode { styleMenu } else { modeMenu }
                    formatMenu
                    Spacer(minLength: 0)
                    tools
                    thumbnail
                }
                lenses(vertical: true)
            }
            .font(.caption.bold()).lineLimit(1).minimumScaleFactor(0.75)
            .frame(width: 96).disabled(model.locked)
            Spacer(minLength: 0)
            FinderView(model: model)
                .frame(width: gate, height: gate * 0.75)
                .overlay(alignment: .bottom) {
                    if let dial = model.dial {
                        PrecisionDial(model: model, dial: dial).id(dial)
                            .frame(maxWidth: 352).background(.black.opacity(0.76), in: .rect(cornerRadius: 16))
                            .padding(12).disabled(model.locked)
                    } else {
                        MeterLine(model: model)
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .background(.black.opacity(0.58), in: Capsule()).padding(.bottom, 8)
                    }
                }
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                ControlStrip(model: model, vertical: true)
                    .frame(width: 64).disabled(model.locked)
                ZStack {
                    VStack(spacing: 8) {
                        if model.recording { cancelButton }
                        else {
                            timerMenu.disabled(model.locked)
                            if model.longMode { durationMenu.disabled(model.locked) }
                        }
                        Spacer(minLength: 0)
                        modes(vertical: true)
                    }
                    shutter
                }.frame(width: 80)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 8)
        .frame(width: width, height: height)
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            if model.longMode { styleMenu } else { modeMenu }
            Spacer(minLength: 0)
            if model.longMode { durationMenu }
            formatMenu
            tools
        }
        .font(.subheadline.weight(.semibold)).padding(.horizontal, 16)
        .disabled(model.locked)
    }

    private var cancelButton: some View {
        Button("Cancel",action: model.cancelExposure)
            .font(.caption.bold()).frame(width: 62,height: 44).glassEffect()
    }

    private var controls: some View {
        VStack(spacing: 8) {
            ZStack {
                if let dial = model.dial {
                    PrecisionDial(model: model, dial: dial).id(dial)
                } else {
                    VStack(spacing: 8) {
                        MeterLine(model: model)
                        lenses(vertical: false)
                    }
                }
            }
            .frame(height: 84)
            .disabled(model.locked)
            ControlStrip(model: model).disabled(model.locked)
            modes(vertical: false)
            ZStack {
                HStack {
                    thumbnail.disabled(model.locked)
                    Spacer()
                    if model.recording { cancelButton } else { timerMenu.disabled(model.locked) }
                }
                shutter
            }
            .padding(.horizontal, 24).frame(height: 88)
        }.padding(.horizontal, 8)
    }

    private func recovery(_ message: String) -> some View {
        VStack(spacing: 16) {
            Text(message).multilineTextAlignment(.center)
            HStack {
                Button("Retry") { model.retry += 1 }
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    Link("Settings", destination: url)
                }
                Button("Diagnostics") { model.panel = .diagnostics }
                Button("Logs") { model.panel = .logs }
            }.font(.callout.weight(.medium)).buttonStyle(.glass)
        }
        .padding(20).glassEffect(.regular, in: .rect(cornerRadius: 26))
        .padding(.horizontal, 14).frame(maxHeight: .infinity)
    }
}

private struct CameraDrawer: View {
    @Bindable var model: CameraModel
    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                HStack {
                    Text("Camera tools").font(.headline)
                    Spacer()
                    Button("Close", systemImage: "xmark") { model.drawer = false }
                        .labelStyle(.iconOnly).frame(width: 44, height: 44).glassEffect()
                }
                Picker("Aspect ratio", selection: $model.plan.ratio) {
                    ForEach(FrameRatio.allCases, id: \.self) { ratio in Text(ratio.rawValue).tag(ratio) }
                }.pickerStyle(.segmented)
                if model.longMode {
                    LongTools(model: model)
                } else {
                    HStack(spacing: 0) {
                        Text("Look")
                        InfoButton(.look)
                        Spacer(minLength: 8)
                        Picker("Look", selection: $model.plan.look) {
                            ForEach(ZeroProcessLook.allCases, id: \.self) { look in Text(look.rawValue).tag(look) }
                        }.labelsHidden().pickerStyle(.menu).frame(maxWidth: 184)
                            .disabled(!model.plan.rendersBayer)
                    }
                    HStack(spacing: 0) {
                        Text("Resolution")
                        InfoButton(.resolution)
                        Spacer(minLength: 8)
                        Picker("Resolution", selection: Binding(get: { model.plan.high }, set: { high in
                            model.plan.high = high
                            model.plan.constrain()
                        })) {
                            Text("12 MP").tag(false)
                            Text("48 MP").tag(true)
                        }.labelsHidden().pickerStyle(.segmented).frame(maxWidth: 184)
                            .disabled(model.plan.lens != .wide)
                    }
                }
                Grid(horizontalSpacing: 8, verticalSpacing: 8) {
                    GridRow {
                        tool("Grid", "grid", $model.grid)
                        tool("Level", "level", $model.level)
                    }
                }
                HStack(spacing: 0) {
                    Text("RAW zebras")
                    InfoButton(.zebras)
                    Spacer()
                    Button("RAW ETTR") { model.ettr() }
                        .disabled(model.longMode || model.plan.high || model.locked)
                    Toggle("Zebras", isOn: $model.zebras).labelsHidden()
                        .disabled(model.longMode || model.plan.high)
                }
                HStack(spacing: 0) {
                    Text("Focus peaking")
                    InfoButton(.peaking)
                    Spacer()
                    Picker("Focus peaking", selection: $model.peaking) {
                        ForEach(Peaking.allCases, id: \.self) { mode in Text(mode.rawValue).tag(mode) }
                    }.labelsHidden().pickerStyle(.segmented).frame(maxWidth: 180)
                }
                HStack(spacing: 0) {
                    Text("Histogram")
                    InfoButton(.histogram)
                    Spacer()
                    Picker("Histogram", selection: $model.scope) {
                        ForEach(ScopeMode.allCases, id: \.self) { mode in
                            Text(mode.rawValue).tag(mode).disabled(mode.sensor && (model.longMode || model.plan.high))
                        }
                    }.labelsHidden().pickerStyle(.menu).frame(maxWidth: 170)
                }
                Toggle(isOn: $model.geotag) {
                    HStack {
                        Label("Geotagging", systemImage: "location")
                        Text(model.sensors.gpsStatus).foregroundStyle(.secondary).font(.caption)
                    }
                }
                Divider()
                HStack(spacing: 8) {
                    destination("Diagnostics", "waveform.path.ecg", .diagnostics)
                    destination("Logs", "doc.text", .logs)
                }
            }
            .font(.subheadline.weight(.medium)).padding(16)
        }
        .scrollIndicators(.hidden)
        .background(.black.opacity(0.54), in: .rect(cornerRadius: 28))
        .glassEffect(.regular, in: .rect(cornerRadius: 28))
    }

    private func destination(_ title: String, _ icon: String, _ panel: Panel) -> some View {
        let alert = panel == .logs && LogStore.shared.hasUnreadCrash
        return Button {
            model.drawer = false
            model.panel = panel
        } label: {
            HStack(spacing: 6) {
                Label(title, systemImage: icon).multilineTextAlignment(.leading)
                if alert { Circle().fill(.orange).frame(width: 7, height: 7) }
            }
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        .accessibilityValue(alert ? "New crash report" : "")
    }

    private func tool(_ label: String, _ icon: String, _ on: Binding<Bool>) -> some View {
        Button { on.wrappedValue.toggle() } label: {
            HStack {
                Label(label, systemImage: icon)
                Spacer(minLength: 0)
            }
            .foregroundStyle(on.wrappedValue ? Color.cameraYellow : .white)
            .padding(.horizontal, 12).frame(maxWidth: .infinity, minHeight: 44)
            .background(.white.opacity(0.10), in: .rect(cornerRadius: 15))
        }
        .accessibilityValue(on.wrappedValue ? "On" : "Off")
    }
}

private struct LongTools: View {
    @Bindable var model: CameraModel
    var body: some View {
        VStack(alignment: .leading,spacing: 8) {
            HStack(spacing: 0) {
                Picker("Style", selection: $model.long.style) {
                    ForEach(LongExpStyle.allCases, id: \.self) { Text($0.title).tag($0) }
                }.labelsHidden().pickerStyle(.menu)
                InfoButton(.style(model.long.style))
                Menu {
                    Toggle("Physical ND mounted · Next shot",isOn: $model.long.physicalND)
                    Text("Bypasses brightness protection. Use only with a fitted filter.")
                } label: {
                    Text(model.long.physicalND ? "ND ✓" : "ND")
                        .foregroundStyle(model.long.physicalND ? Color.cameraYellow : Color.white)
                }
                .accessibilityLabel("Physical ND filter override")
                Spacer()
                Text(LongSettings.label(model.long.seconds)).monospacedDigit()
                InfoButton(.duration)
            }
            HStack(spacing: 8) {
                ForEach([false, true], id: \.self) { tripod in
                    let selected = tripod == model.long.tripod
                    Button { model.long.tripod = tripod } label: {
                        Label(tripod ? "Tripod" : "Handheld", systemImage: tripod ? "camera.on.rectangle" : "hand.raised")
                            .lineLimit(1).minimumScaleFactor(0.75).frame(maxWidth: .infinity, minHeight: 44)
                            .foregroundStyle(selected ? Color.black : .white)
                            .background(selected ? Color.cameraYellow : Color.white.opacity(0.1), in: Capsule())
                    }
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
                InfoButton(.support)
            }
            switch model.long.style {
            case .lightTrails:
                HStack(spacing: 0) {
                    Text("Trail Style")
                    InfoButton(.trail)
                    Spacer(minLength: 8)
                    Picker("Trail Style", selection: $model.long.comet) {
                        Text("Permanent").tag(false)
                        Text("Comet 4s").tag(true)
                    }.labelsHidden().pickerStyle(.segmented).frame(maxWidth: 208)
                }
            case .motionSmooth:
                option("Preserve Water and Foam", $model.long.water, .water)
                option("Remove Passing Crowds", $model.long.tukey, .crowds)
            case .lowLightBulb:
                option("Preserve Bright Streaks", $model.long.meteors, .streaks)
                option("Dark-Frame Noise Cleanup", Binding(get: { model.long.useDark }, set: model.useDark), .dark)
                Button("Calibrate Dark Frame", action: model.showCalibration).frame(minHeight: 44)
            }
        }
    }

    private func option(_ title: String, _ value: Binding<Bool>, _ topic: HelpTopic) -> some View {
        HStack(spacing: 0) {
            Text(title)
            InfoButton(topic)
            Spacer(minLength: 8)
            Toggle(title, isOn: value).labelsHidden()
        }
    }
}

private struct MeterLine: View {
    let model: CameraModel
    var body: some View {
        let reading = model.live.reading
        HStack(spacing: 16) {
            Text("ISO \(Int(reading.iso.rounded()))")
            Text(Controls.duration(reading.seconds))
            Text("\(Int(reading.kelvin.rounded())) K")
            Text("EV \(Controls.bias(reading.offset))")
            Text(model.plan.ratio.rawValue)
        }.lineLimit(1).minimumScaleFactor(0.8).monospacedDigit().font(.caption).foregroundStyle(.secondary)
    }
}

private struct ProgressRing: View {
    let live: LiveReadings
    let seconds: Int
    let calibration: Bool
    var body: some View {
        let duration = Double(seconds)
        let timed = duration > 0 ? min(1, live.elapsed / duration) : live.elapsed.truncatingRemainder(dividingBy: 60) / 60
        let progress = calibration ? Double(live.frameCount) / 5 : timed
        Circle().trim(from: 0, to: progress)
            .stroke(Color.cameraYellow, style: StrokeStyle(lineWidth: 5, lineCap: .round))
            .rotationEffect(.degrees(-90)).frame(width: 76, height: 76)
    }
}
