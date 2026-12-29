import AVKit
import MetalKit
import SwiftUI

struct MetalFinder: UIViewRepresentable {
    let model: CameraModel
    let flags: OverlaySettings
    let enabled: Bool
    @Binding var rotation: UInt32

    final class Finder: MTKView {
        var rotated: ((UInt32) -> Void)?
        override func layoutSubviews() {
            super.layoutSubviews()
            guard let orientation = window?.windowScene?.effectiveGeometry.interfaceOrientation else { return }
            let value: UInt32 = switch orientation {
            case .landscapeRight: 0
            case .landscapeLeft: 2
            case .portraitUpsideDown: 3
            default: 1
            }
            rotated?(value)
        }
    }

    func makeUIView(context: Context) -> Finder {
        let view = Finder(frame: .zero, device: MTLCreateSystemDefaultDevice())
        view.isPaused = true
        view.enableSetNeedsDisplay = false
        view.colorPixelFormat = .bgra8Unorm
        view.framebufferOnly = true
        view.autoResizeDrawable = true
        view.rotated = { value in
            Task { @MainActor in if rotation != value { rotation = value } }
        }
        let hardware = AVCaptureEventInteraction { [weak model] event in
            if event.phase == .ended { model?.shutter() }
        }
        view.addInteraction(hardware)
        return view
    }

    func updateUIView(_ view: Finder, context: Context) {
        model.surface.attach(view.layer as? CAMetalLayer, flags: flags)
        for case let hardware as AVCaptureEventInteraction in view.interactions { hardware.isEnabled = enabled }
    }
}

struct FinderView: View {
    let model: CameraModel
    @State private var rotation: UInt32 = 1
    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let flags = OverlaySettings(rotation: rotation, zebra: model.zebras,
                                        peak: model.peaking || (model.dial == .focus && model.plan.lens == .wide),
                                        scope: model.scope, ratio: model.plan.ratio)
            ZStack {
                MetalFinder(model: model, flags: flags, enabled: model.active && !model.busy && model.panel == nil,
                            rotation: $rotation)
                Guides(ratio: model.plan.ratio, grid: model.grid)
                if model.level { Horizon(sensors: model.sensors) }
                if let point = model.reticle {
                    Rectangle().stroke(Color.cameraYellow, lineWidth: 1.4)
                        .frame(width: 68, height: 68)
                        .position(x: size.width * point.x, y: size.height * point.y)
                }
                if model.remaining > 0 {
                    Text("\(model.remaining)").font(.system(size: 82, weight: .semibold, design: .rounded))
                        .monospacedDigit().shadow(radius: 8).contentTransition(.numericText(countsDown: true))
                        .animation(.snappy, value: model.remaining)
                        .accessibilityLabel("Cancel countdown")
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { point in
                if model.remaining > 0 { model.cancelTimer(); return }
                model.meter(CGPoint(x: point.x / size.width, y: point.y / size.height), rotation: rotation)
            }
            .overlay(alignment: .topLeading) {
                if model.scope != .off {
                    Histogram(bins: model.histogram, mode: model.scope)
                        .frame(width: 122, height: 58).padding(7)
                        .background(.black.opacity(0.53), in: .rect(cornerRadius: 12)).padding(12)
                        .allowsHitTesting(false)
                }
            }
        }
        .clipped()
    }
}

private struct Guides: View {
    let ratio: FrameRatio
    let grid: Bool

    var body: some View {
        Canvas { context, size in
            let portrait = size.height > size.width
            let crop = ratio.crop(.gate)
            let w = CGFloat(crop.size.width) / 4032
            let h = CGFloat(crop.size.height) / 3024
            let full = CGRect(origin: .zero, size: size)
            let frame = full.insetBy(dx: size.width * (1 - (portrait ? h : w)) / 2,
                                     dy: size.height * (1 - (portrait ? w : h)) / 2)
            var mask = Path(full)
            mask.addRect(frame)
            context.fill(mask, with: .color(.black.opacity(0.57)), style: FillStyle(eoFill: true))
            if ratio != .gate { context.stroke(Path(frame), with: .color(.white.opacity(0.45)), lineWidth: 0.6) }
            if grid {
                var lines = Path()
                for step in [CGFloat(1) / 3, CGFloat(2) / 3] {
                    let x = frame.minX + step * frame.width, y = frame.minY + step * frame.height
                    lines.move(to: CGPoint(x: x, y: frame.minY))
                    lines.addLine(to: CGPoint(x: x, y: frame.maxY))
                    lines.move(to: CGPoint(x: frame.minX, y: y))
                    lines.addLine(to: CGPoint(x: frame.maxX, y: y))
                }
                context.stroke(lines, with: .color(.white.opacity(0.5)), lineWidth: 0.7)
            }
        }
    }
}

private struct Horizon: View {
    let sensors: ViewfinderSensors
    var body: some View {
        if let roll = sensors.roll {
            ZStack {
                HStack { Capsule(); Spacer().frame(width: 80); Capsule() }
                    .frame(width: 136, height: 2).opacity(0.65)
                Capsule().fill(abs(roll) < 0.018 ? Color.cameraYellow : .white)
                    .frame(width: 76, height: 2.5).rotationEffect(.radians(roll))
            }
            .shadow(radius: 2)
        }
    }
}

struct Histogram: View {
    let bins: [UInt32]
    let mode: ScopeMode
    var body: some View {
        Canvas { context, size in
            let channels = mode == .rgb ? [0, 1, 2] : [3]
            guard let last = channels.last, bins.count >= (last + 1) * 256 else { return }
            let colors: [Color] = [.red, .green, .blue, .white]
            let ceiling = CGFloat(max(1, bins[(channels[0] * 256)..<((last + 1) * 256)].max() ?? 1))
            context.blendMode = .plusLighter
            for channel in channels {
                var path = Path()
                path.move(to: CGPoint(x: 0, y: size.height))
                for i in 0..<256 {
                    let v = CGFloat(bins[256 * channel + i]) / ceiling
                    path.addLine(to: CGPoint(x: CGFloat(i) / 255 * size.width, y: size.height * (1 - v)))
                }
                path.addLine(to: CGPoint(x: size.width, y: size.height))
                context.fill(path, with: .color(colors[channel].opacity(0.48)))
                context.stroke(path, with: .color(colors[channel]), lineWidth: 0.8)
            }
        }
        .accessibilityLabel("\(mode.rawValue) histogram")
    }
}
