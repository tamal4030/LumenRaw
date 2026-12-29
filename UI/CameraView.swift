import SwiftUI

extension Color {
    static let cameraYellow = Color(red: 1, green: 214.0 / 255, blue: 10.0 / 255)
}

struct CameraView: View {
    @Environment(\.scenePhase) private var phase
    @State private var model = CameraModel()

    private struct SessionKey: Equatable {
        let running: Bool
        let lens: RearLens
        let retry: Int
    }

    var body: some View {
        let key = SessionKey(running: phase != .background && model.panel == nil, lens: model.plan.lens, retry: model.retry)
        GeometryReader { geo in
            let wide = geo.size.width > geo.size.height
            ZStack(alignment: .top) {
                if wide {
                    landscape(width: geo.size.width, height: geo.size.height + geo.safeAreaInsets.bottom)
                } else {
                    VStack(spacing: 0) {
                        topBar.frame(height: 50)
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
                        .padding(.horizontal, 10).padding(.top, wide ? 4 : 54)
                        .transition(.move(edge: .top).combined(with: .opacity))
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
        }
        .foregroundStyle(.white)
        .background { Color.black.ignoresSafeArea() }
        .tint(.cameraYellow)
        .statusBarHidden()
        .task(id: key) { await model.connect(key.running) }
        .task(id: key.running) { if key.running { await model.sensors.run() } }
        .onChange(of: phase) { if phase != .active && model.remaining > 0 { model.cancelTimer() } }
        .onChange(of: model.geotag) { model.sensors.track(model.geotag && key.running) }
        .fullScreenCover(item: $model.panel, onDismiss: { Task { await model.refresh() } }) { panel in
            switch panel {
            case .diagnostics:
                NavigationStack {
                    ProbeView()
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { model.panel = nil }
                            }
                        }
                }
            case .review: ReviewView(album: model.album)
            case .logs: LogConsoleView()
            }
        }
    }

    private func toggleDrawer() {
        withAnimation(.snappy(duration: 0.24)) { model.drawer.toggle() }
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
            }.padding(.horizontal, 7).frame(height: 38).glassEffect()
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
            .frame(width: 62, height: 38).glassEffect()
        }.accessibilityLabel("Camera tools")
    }

    private var formatMenu: some View {
        Menu {
            ForEach(model.plan.formats, id: \.self) { kind in
                Button { model.plan.format = kind } label: {
                    let title = model.plan.label(for: kind)
                    if model.plan.format == kind { Label(title, systemImage: "checkmark") }
                    else { Text(title) }
                }
            }
        } label: {
            Text(model.plan.format == .raw ? "RAW" : model.plan.format.rawValue)
                .foregroundStyle(Color.cameraYellow)
                .frame(minWidth: 74, minHeight: 38).glassEffect()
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
                if model.busy {
                    ProgressView().tint(.cameraYellow)
                } else if model.remaining > 0 {
                    RoundedRectangle(cornerRadius: 7).fill(Color.cameraYellow).frame(width: 28, height: 28)
                } else {
                    Circle().fill(.white).frame(width: 65, height: 65)
                }
            }
        }
        .accessibilityLabel(model.remaining > 0 ? "Cancel timer" : "Take photo")
        .disabled(!model.active || model.busy)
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
                        .frame(width: 60, height: 38)
                        .background(.white.opacity(selected ? 0.16 : 0), in: Capsule())
                }.accessibilityLabel(lens.title)
            }
        }
        .padding(3).glassEffect()
    }

    private func landscape(width: CGFloat, height: CGFloat) -> some View {
        let gate = height * 4 / 3
        let margin = (width - gate - 230) / 2
        return ZStack(alignment: .topLeading) {
            FinderView(model: model)
                .frame(width: gate, height: height)
                .overlay(alignment: .bottomTrailing) {
                    if let dial = model.dial {
                        PrecisionDial(model: model, dial: dial).id(dial)
                            .frame(width: min(350, gate - 60), height: 76)
                            .background(.black.opacity(0.7), in: .rect(cornerRadius: 19))
                            .overlay(RoundedRectangle(cornerRadius: 19).stroke(.white.opacity(0.2)))
                            .padding(.trailing, max(12, -margin + 12)).padding(.bottom, 18)
                            .disabled(model.locked)
                    }
                }
                .offset(x: 80 + margin)
            HStack(spacing: 0) {
                VStack(spacing: 9) {
                    modeMenu
                    formatMenu
                    Spacer(minLength: 0)
                    lenses(vertical: true)
                    tools
                    Spacer(minLength: 0)
                    thumbnail
                }
                .font(.caption.bold()).lineLimit(1).minimumScaleFactor(0.75)
                .frame(width: 80).disabled(model.locked)
                Spacer(minLength: 0)
                HStack(spacing: 6) {
                    ControlStrip(model: model, vertical: true)
                        .frame(width: 65).disabled(model.locked)
                    VStack(spacing: 0) {
                        timerMenu.disabled(model.locked)
                        Spacer(minLength: 0)
                        shutter
                        Spacer(minLength: 0)
                        VStack(spacing: 3) {
                            Text("ISO \(Int(model.reading.iso.rounded()))")
                            Text(Controls.duration(model.reading.seconds))
                            Text(model.plan.ratio.rawValue)
                        }
                        .font(.caption2.weight(.medium)).monospacedDigit().foregroundStyle(.secondary)
                        .frame(height: 52)
                    }
                }.frame(width: 150)
            }
            .padding(.vertical, 18)
        }
        .frame(width: width, height: height, alignment: .topLeading)
    }

    private var topBar: some View {
        HStack {
            modeMenu
            Spacer()
            tools
            Spacer()
            formatMenu
        }
        .font(.subheadline.weight(.semibold)).padding(.horizontal, 12)
        .disabled(model.locked)
    }

    private var controls: some View {
        VStack(spacing: 4) {
            ZStack {
                if let dial = model.dial {
                    PrecisionDial(model: model, dial: dial).id(dial)
                } else {
                    VStack(spacing: 7) {
                        HStack(spacing: 14) {
                            Text("ISO \(Int(model.reading.iso.rounded()))")
                            Text(Controls.duration(model.reading.seconds))
                            Text("\(Int(model.reading.kelvin.rounded())) K")
                            Text(model.plan.ratio.rawValue)
                        }.monospacedDigit().font(.caption).foregroundStyle(.secondary)
                        lenses(vertical: false)
                    }
                }
            }
            .frame(height: 76)
            .disabled(model.locked)
            ControlStrip(model: model).disabled(model.locked)
            ZStack {
                HStack {
                    thumbnail
                    Spacer()
                    timerMenu
                }
                .disabled(model.locked)
                shutter
            }
            .padding(.horizontal, 26).frame(height: 88)
        }.padding(.horizontal, 6)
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
            VStack(spacing: 14) {
                HStack {
                    Text("Camera tools").font(.headline)
                    Spacer()
                    Button("Close", systemImage: "xmark") { withAnimation(.snappy) { model.drawer = false } }
                        .labelStyle(.iconOnly).frame(width: 34, height: 34).glassEffect()
                }
                Picker("Aspect ratio", selection: $model.plan.ratio) {
                    ForEach(FrameRatio.allCases, id: \.self) { ratio in Text(ratio.rawValue).tag(ratio) }
                }.pickerStyle(.segmented)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Zero Process Look")
                        Spacer(minLength: 6)
                        Picker("Zero Process Look", selection: $model.plan.look) {
                            ForEach(ZeroProcessLook.allCases, id: \.self) { look in
                                Text(look.rawValue).tag(look)
                            }
                        }.labelsHidden().pickerStyle(.segmented).frame(maxWidth: 162)
                            .disabled(!model.plan.rendersBayer)
                    }
                    Text(model.lookCaption).font(.caption).foregroundStyle(.secondary)
                }
                Grid(horizontalSpacing: 10, verticalSpacing: 10) {
                    GridRow {
                        tool("Grid", "grid", $model.grid)
                        tool("Level", "level", $model.level)
                    }
                    GridRow {
                        tool("Zebras", "sun.max", $model.zebras)
                        Text(model.plan.lens == .wide ? "1× · AF / MF" : "0.5× · Fixed focus").font(.caption).foregroundStyle(.secondary)
                    }
                }
                HStack {
                    Label("Focus peaking", systemImage: "viewfinder")
                    Spacer()
                    Picker("Focus peaking", selection: $model.peaking) {
                        ForEach(Peaking.allCases, id: \.self) { mode in Text(mode.rawValue).tag(mode) }
                    }.labelsHidden().pickerStyle(.segmented).frame(maxWidth: 180)
                }
                HStack {
                    Label("Histogram", systemImage: "chart.bar.fill")
                    Spacer()
                    Picker("Histogram", selection: $model.scope) {
                        ForEach(ScopeMode.allCases, id: \.self) { mode in Text(mode.rawValue).tag(mode) }
                    }.labelsHidden().pickerStyle(.segmented).frame(maxWidth: 170)
                }
                Toggle(isOn: $model.geotag) {
                    HStack {
                        Label("Geotagging", systemImage: "location")
                        Text(model.sensors.gpsStatus).foregroundStyle(.secondary).font(.caption)
                    }
                }
                Divider()
                HStack(spacing: 10) {
                    destination("Hardware Diagnostics", "waveform.path.ecg", .diagnostics)
                    destination("Error & Crash Logs", "doc.text", .logs)
                }
            }
            .font(.subheadline.weight(.medium)).padding(18)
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
            .padding(.horizontal, 12).frame(maxWidth: .infinity, minHeight: 42)
            .background(.white.opacity(0.10), in: .rect(cornerRadius: 15))
        }
        .accessibilityValue(on.wrappedValue ? "On" : "Off")
    }
}
