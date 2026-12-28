import SwiftUI

struct ReportView: View {
    let result: ProbeResult
    private var report: ProbeReport { result.report }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label(report.needsReview ? "Review results" : "Report ready",
                      systemImage: report.needsReview ? "exclamationmark.circle" : "checkmark.circle.fill")
                    .font(.headline)
                    .foregroundStyle(report.needsReview ? Color.orange : Color.mint)
                Spacer()
                Text(ByteCountFormatter.string(fromByteCount: Int64(result.json.data.count), countStyle: .file))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if report.cameraAuthorization != "authorized" {
                Text("Allow camera access in Settings and run again to include lens data.")
                    .font(.callout).foregroundStyle(.orange)
            }
            motion
            ForEach(report.cameras, id: \.lens.rawValue) { camera in
                lens(camera)
            }
            graphics
            encoders
            Text("Measured \(report.completedAt.formatted(date: .abbreviated, time: .standard))")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var motion: some View {
        let sample = report.motion
        return card("Motion", icon: "waveform.path.ecg") {
            if sample.status != "complete" { warning(sample.status) }
            row("Samples", "\(sample.sampleCount) in \(decimal(sample.elapsedSeconds, places: 2)) s")
            if let rotation = sample.rotationRateRadPerSec, let acceleration = sample.userAccelerationG {
                row("Mean rotation", "\(decimal(rotation.mean)) rad/s")
                row("Peak rotation", "\(decimal(rotation.peak)) rad/s")
                row("Mean acceleration", "\(decimal(acceleration.mean)) g")
                row("Peak acceleration", "\(decimal(acceleration.peak)) g")
            }
        }
    }

    private func lens(_ camera: CameraReport) -> some View {
        card(camera.lens.title, icon: "camera.aperture") {
            if camera.status != "complete" { warning(camera.status) }
            if let device = camera.device {
                let active = device.activeFormat
                row("Formats", "\(device.formats.count)")
                row("12 MP / 48 MP", [
                    device.formats.contains { $0.has12MP } ? "Yes" : "No",
                    device.formats.contains { $0.has48MP } ? "Yes" : "No"
                ].joined(separator: " / "))
                row("Active ISO", "\(Int(active.minISO))–\(Int(active.maxISO))")
                row("Manual focus", device.isLockingFocusWithCustomLensPositionSupported ? "Yes" : "No")
            }
            if let output = camera.photoOutput {
                let raw = output.availableRawPhotoPixelFormatTypes.map { $0.pixelFormat.fourCC }
                row("RAW FourCC", raw.isEmpty ? "None listed" : raw.joined(separator: ", "))
                row("Photo limit", output.maxPhotoDimensions.label)
            }
        }
    }

    private var graphics: some View {
        card("Metal and memory", icon: "cpu") {
            if let gpu = report.metal {
                row("GPU", gpu.name)
                if let edge = gpu.maxTexture2DWidth { row("2D edge", "\(edge) px") }
                row("Max buffer", bytes(UInt64(gpu.maxBufferLengthBytes)))
                row("Working set", bytes(gpu.recommendedMaxWorkingSetSizeBytes))
            } else {
                warning("Metal unavailable")
            }
            row("Physical RAM", bytes(report.system.physicalMemoryBytes))
            row("App headroom", bytes(UInt64(report.system.osProcAvailableMemoryBytes)))
            row("Thermal state", report.system.thermalState.capitalized)
        }
    }

    private var encoders: some View {
        card("Image export", icon: "photo.stack") {
            ForEach(report.encoders.destinations, id: \.uti) { type in
                row(type.format, type.destinationCreated ? "Destination available" : "Unavailable")
            }
            Divider()
            Text("HEIC test writes").font(.subheadline.bold())
            ForEach(report.encoders.heicTests, id: \.size.width) { test in
                let info = test.imageIO
                let layout = info.primaryItemType.map { " · \($0)" } ?? ""
                row(test.size.label, info.status == "verified" ? "Verified" + layout : info.status)
                let hardware = test.hardwareHEVCSessionCreated.map { $0 ? "Accepted" : "Rejected" }
                row("Hardware HEVC session", hardware ?? "Skipped")
            }
            Text("A grid uses tiles. Hardware session checks and ImageIO writes run independently.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func card<Content: View>(
        _ title: String, icon: String, @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            Label(title, systemImage: icon)
                .foregroundStyle(.mint)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
                .padding(.bottom, 3)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(.white.opacity(0.065), in: .rect(cornerRadius: 22))
    }

    private func row(_ title: String, _ value: String) -> some View {
        LabeledContent {
            Text(value).multilineTextAlignment(.trailing).monospacedDigit()
        } label: {
            Text(title).foregroundStyle(.secondary)
        }
        .font(.subheadline)
        .foregroundStyle(.primary)
    }

    private func warning(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.orange)
    }

    private func bytes(_ count: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: count), countStyle: .memory)
    }

    private func decimal(_ value: Double, places: Int = 5) -> String {
        value.formatted(.number.precision(.fractionLength(places)))
    }
}
