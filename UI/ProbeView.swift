import SwiftUI

struct ProbeView: View {
    @Environment(\.scenePhase) private var phase
    let onDone: () -> Void
    @State private var model = ProbeModel()
    @State private var calibrating = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                header
                if !model.running {
                    NavigationLink {
                        DeviceProbeRunner(running: $calibrating)
                    } label: {
                        Label("Run Phase 2–4 Calibration Probes",systemImage: "camera.metering.center.weighted")
                            .frame(maxWidth: .infinity)
                    }.buttonStyle(.glass)
                }
                if let message = model.message {
                    Text(message).font(.callout).foregroundStyle(.orange)
                }
                if let result = model.result, !model.running {
                    ReportView(result: result)
                } else {
                    instrument
                    checklist
                }
            }
            .frame(maxWidth: 580)
            .padding(.horizontal, 22)
            .padding(.vertical, 18)
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.hidden)
        .safeAreaInset(edge: .bottom, spacing: 0) { controls }
        .background {
            RadialGradient(
                colors: [Color(red: 0.05, green: 0.15, blue: 0.16), .black],
                center: .topTrailing, startRadius: 0, endRadius: 660
            )
            .ignoresSafeArea()
        }
        .tint(.mint)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done",action: onDone).disabled(model.running || calibrating)
            }
        }
        .interactiveDismissDisabled(model.running || calibrating)
        .onDisappear { model.cancel() }
        .onChange(of: phase) {
            if phase == .background { model.cancel() }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label {
                    Text("LUMENRAW").tracking(2)
                } icon: {
                    Image(systemName: "camera.aperture")
                }
                .foregroundStyle(.mint)
                Spacer()
                if model.result != nil && !model.running {
                    Button("Run again", systemImage: "arrow.clockwise") { model.start() }
                        .buttonStyle(.glass)
                } else {
                    Text("PHASE 0").foregroundStyle(.secondary)
                }
            }
            .font(.caption.weight(.bold))
            Text("Hardware probe")
                .font(.largeTitle.bold())
                .accessibilityAddTraits(.isHeader)
            let device = model.running ? model.system : model.result?.report.system ?? model.system
            Text("\(device.modelIdentifier)  ·  iOS \(device.iOSVersion)")
                .font(.subheadline.monospaced())
                .foregroundStyle(.secondary)
        }
    }

    private var instrument: some View {
        VStack(spacing: 14) {
            ProbeDial(progress: model.running ? model.progress : nil)
                .aspectRatio(1, contentMode: .fit)
                .frame(maxWidth: 204)
                .accessibilityHidden(true)
            Text(model.running ? model.step : "Place iPhone on a steady table")
                .font(.headline)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.updatesFrequently)
            Text(model.running
                ? "Leave the phone still and keep LumenRaw open."
                : "After camera access, you have two seconds to set it down before motion sampling begins.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity)
    }

    private var checklist: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Gyroscope and acceleration", systemImage: "waveform.path.ecg")
            Label("Wide and Ultra Wide lenses", systemImage: "camera.aperture")
            Label("GPU and memory limits", systemImage: "cpu")
            Label("ImageIO and 12K / 16K HEIC", systemImage: "photo.stack")
        }
        .font(.subheadline.weight(.medium))
        .labelStyle(ProbeLabelStyle())
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
        .background(.white.opacity(0.06), in: .rect(cornerRadius: 24))
    }

    private var controls: some View {
        VStack(spacing: 10) {
            if model.running {
                ProgressView(value: model.progress)
                    .accessibilityLabel(model.step)
                    .padding(.horizontal)
                Button("Stop probe", systemImage: "stop.fill") { model.cancel() }
                    .buttonStyle(.glass)
            } else if let result = model.result {
                Button(action: model.copy) {
                    Label(model.copied ? "Copied" : "Copy JSON Report",
                          systemImage: model.copied ? "checkmark" : "doc.on.doc")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                ShareLink(item: result.json, preview: SharePreview("LumenRaw-Report.json")) {
                    Label("Share JSON", systemImage: "square.and.arrow.up")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
            } else {
                Button(action: model.start) {
                    Label("Run hardware probe", systemImage: "scope")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                Text("No photos taken. Results stay on this device until shared.")
                    .font(.caption)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
            }
        }
        .font(.headline)
        .controlSize(.large)
        .frame(maxWidth: 580)
        .padding(.horizontal, 22)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
        .background(.ultraThinMaterial)
    }
}

private struct ProbeLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 14) {
            configuration.icon.frame(width: 24).foregroundStyle(.mint)
            configuration.title
        }
    }
}

private struct ProbeDial: View {
    let progress: Double?

    var body: some View {
        ZStack {
            Circle().fill(.black.opacity(0.3))
            Circle().stroke(.white.opacity(0.12), lineWidth: 2)
            Circle()
                .trim(from: 0, to: progress ?? 0.75)
                .stroke(AngularGradient(colors: [.cyan, .mint], center: .center),
                        style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.easeOut(duration: 0.25), value: progress)
            Canvas { context, size in
                let radius = min(size.width, size.height) / 2
                context.translateBy(x: size.width / 2, y: size.height / 2)
                for tick in 0..<60 {
                    let major = tick.isMultiple(of: 5)
                    var mark = Path()
                    mark.move(to: CGPoint(x: 0, y: 10 - radius))
                    mark.addLine(to: CGPoint(x: 0, y: (major ? 22 : 15) - radius))
                    context.stroke(mark, with: .color(.white.opacity(major ? 0.7 : 0.3)), lineWidth: 1.5)
                    context.rotate(by: .degrees(6))
                }
            }
            VStack(spacing: 6) {
                Image(systemName: progress == nil ? "waveform" : "scope").foregroundStyle(.mint)
                Text(progress.map { "\(Int(($0 * 100).rounded()))%" } ?? "3 s")
                    .font(.system(size: 42, weight: .medium, design: .rounded))
                    .monospacedDigit()
                Text(progress == nil ? "STILL SAMPLE" : "PROBING")
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(1.4)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
