import SwiftUI

enum HelpTopic {
    case style(LongExpStyle), support, duration, trail, water, crowds, streaks, dark
    case look, resolution, zebras, peaking, histogram

    var copy: (title: String, what: String, when: String) {
        switch self {
        case .style(.lightTrails):
            ("Light Trails", "Builds a still background and adds light as it moves through the frame.",
             "Hold still as the scene locks, then follow passing headlights or paint with a flashlight.")
        case .style(.motionSmooth):
            ("Motion Smooth", "Blends motion over time while protecting stationary detail.",
             "Try three seconds on flowing water or a busy street.")
        case .style(.lowLightBulb):
            ("Low-Light Bulb", "Adds light from one-second Bayer RAW exposures. Frames remain in sensor coordinates.",
             "Set your iPhone on a firm support for night skies or dim interiors.")
        case .duration:
            ("Duration", "Sets the exposure length. Bulb keeps recording until you tap Stop.",
             "Start with three seconds and extend the time for longer trails.")
        case .support:
            ("Handheld or Tripod", "Handheld shows stability and corrects small movements in video. Tripod skips motion tracking.",
             "Choose Tripod on a stand or solid surface.")
        case .trail:
            ("Trail Style", "Permanent keeps the entire trail. Comet halves trail weight and peak contrast every four seconds.",
             "Try Comet when several trails cross and start to crowd the frame.")
        case .water:
            ("Preserve Water and Foam", "Lets more changing highlights contribute to the blend.",
             "Enable it for whitewater, waves or reflections.")
        case .crowds:
            ("Remove Passing Crowds", "Reduces the contribution of moving subjects that differ strongly from the background.",
             "Use a longer exposure in a plaza where people keep moving.")
        case .streaks:
            ("Preserve Bright Streaks", "Keeps brief flashes that noise reduction might otherwise remove.",
             "Turn it on for meteors or distant lightning.")
        case .dark:
            ("Dark-Frame Noise Cleanup", "Measures sensor heat noise with the lens covered. Only matching lens, ISO and temperature profiles are applied.",
             "Calibrate before a long night exposure for cleaner blacks.")
        case .look:
            ("Look", "Natural, Natural-Soft and Classic Chrome roll off bright colors. Flat keeps linear midtones. Looks apply to 12 MP TIFF, HEIC and JPEG.",
             "Use Natural for sharing or Flat for editing. LONG EXP inherits this choice.")
        case .resolution:
            ("Resolution", "12 MP uses the Bayer sensor data. The 1× camera can also request a processed 48 MP image.",
             "Choose 48 MP in bright light for small details or 12 MP for RAW.")
        case .zebras:
            ("Zebras", "Amber marks the RAW safety limit. White marks sensor clipping before white balance. Updated from periodic unsaved 12 MP stills.",
             "RAW ETTR measures highlights and sets manual shutter and ISO for a quarter stop of headroom. Return both to Auto to resume metering.")
        case .peaking:
            ("Focus peaking", "Highlights sharp edges. Auto shows them while you adjust focus.",
             "Turn it on when focusing manually with the 1× camera.")
        case .histogram:
            ("Histogram", "Shows brightness from shadows on the left to highlights on the right, together or by color.",
             "RAW RGB and RAW Wave sample unsaved Bayer stills about once a second. The preview may pause and the camera may click. RGB and Luma use live video.")
        }
    }
}

struct InfoButton: View {
    let topic: HelpTopic
    @State private var open = false
    init(_ topic: HelpTopic) { self.topic = topic }

    var body: some View {
        let copy = topic.copy
        Button { open = true } label: {
            Image(systemName: "info.circle").font(.system(size: 17))
                .foregroundStyle(.secondary).frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("About \(copy.title)")
        .popover(isPresented: $open) {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text(copy.title).font(.headline)
                    Text("What it does").bold()
                    Text(copy.what).foregroundStyle(.secondary)
                    Text("When to use it").bold().padding(.top, 4)
                    Text(copy.when).foregroundStyle(.secondary)
                }.font(.subheadline).padding(16).frame(width: 288, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(width: 288, height: 272)
            .presentationCompactAdaptation(.popover)
        }
    }
}

struct CalibrationSheet: View {
    let model: CameraModel
    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Image(systemName: model.darkSaved ? "checkmark.circle.fill" : "camera.aperture")
                    .font(.largeTitle).foregroundStyle(Color.cameraYellow)
                Text("Calibrate Sensor Heat Noise (5s)").font(.title2.bold())
                if model.darkSaved {
                    Text("Dark frame saved — uncover lens and shoot").font(.headline)
                } else {
                    Text("Cover the lens completely with your palm or place your iPhone face-down on a dark surface, then tap Record Dark Frames.")
                        .foregroundStyle(.secondary)
                    if model.calibrating {
                        ProgressView(value: Double(model.live.frameCount), total: 5) {
                            Text("\(model.live.frameCount) of 5 frames").monospacedDigit()
                        }
                    } else {
                        if let error = model.darkError { Text(error).foregroundStyle(.orange) }
                        Button("Record Dark Frames", action: model.calibrate).buttonStyle(.glassProminent)
                    }
                }
                Button(model.darkSaved ? "Done" : "Cancel", action: model.closeCalibration)
                    .frame(minHeight: 44)
            }
            .multilineTextAlignment(.center).padding(24)
        }
        .tint(.cameraYellow)
    }
}

struct DarkSuggestion: View {
    let model: CameraModel
    var body: some View {
        HStack(spacing: 0) {
            Text("Dark scene · Cleaner blacks").lineLimit(2)
            InfoButton(.dark)
            Button("Calibrate (5s)", action: model.showCalibration)
                .foregroundStyle(Color.cameraYellow).frame(minHeight: 44)
            Button(action: model.dismissDark) {
                Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle())
            }.accessibilityLabel("Dismiss calibration suggestion")
        }
        .font(.caption.bold()).padding(.leading, 16)
        .background(.black.opacity(0.76), in: Capsule()).padding(8)
    }
}
