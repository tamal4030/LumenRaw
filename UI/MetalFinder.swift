import AVKit
import MetalKit
import SwiftUI

struct MetalFinder: UIViewRepresentable {
    let model: CameraModel
    let flags: OverlaySettings
    let enabled: Bool

    final class Finder: MTKView {
        weak var model: CameraModel?
        var surface: PreviewSurface?
        private var retry: Task<Void,Never>?

        // A scene activation can precede both the first layout and a valid scale.
        private func retryAttachment() {
            guard retry == nil, window != nil else { return }
            retry = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard let self else { return }
                retry = nil
                if window?.windowScene?.activationState == .foregroundActive { updateSurface() }
            }
        }

        func tearDown() {
            NotificationCenter.default.removeObserver(self)
            rotationTask?.cancel()
            retry?.cancel()
            suspendSurface()
            surface = nil
            model = nil
        }

        func observeSurface() {
            autoResizeDrawable = true
            isPaused = true
            enableSetNeedsDisplay = false
            colorPixelFormat = .bgra8Unorm
            framebufferOnly = true
            if let metal = layer as? CAMetalLayer {
                metal.maximumDrawableCount = 3
                metal.allowsNextDrawableTimeout = true
            }
            let center = NotificationCenter.default
            for name in [UIApplication.willResignActiveNotification, UIScene.willDeactivateNotification] {
                center.addObserver(self,selector: #selector(suspendSurface),name: name,object: nil)
            }
            for name in [UIApplication.didBecomeActiveNotification, UIScene.didActivateNotification] {
                center.addObserver(self,selector: #selector(updateSurface),name: name,object: nil)
            }
            center.addObserver(self,selector: #selector(orientationChanged),
                               name: UIDevice.orientationDidChangeNotification,object: nil)
            lastDirection = UIDevice.current.orientation
        }

        @objc func meter(_ gesture: UIGestureRecognizer) {
            let hold = gesture is UILongPressGestureRecognizer
            guard gesture.state == (hold ? .began : .ended), bounds.width > 0, bounds.height > 0 else { return }
            let p = gesture.location(in: self)
            guard bounds.contains(p) else { return }
            model?.meter(CGPoint(x: p.x / bounds.width, y: p.y / bounds.height), hold: hold)
        }

        var overlay = OverlaySettings()
        override func didMoveToWindow() {
            super.didMoveToWindow()
            updateSurface()
        }
        @objc func suspendSurface() {
            guard let surface, surface.snapshot().layer === layer else { return }
            surface.attach(nil,flags: overlay)
        }
        @objc func updateSurface() {
            guard let window, window.windowScene?.activationState == .foregroundActive,
                  bounds.width > 0, bounds.height > 0, let metal = layer as? CAMetalLayer else {
                suspendSurface()
                retryAttachment()
                return
            }
            let scale = traitCollection.displayScale
            let size = CGSize(width: (bounds.width*scale).rounded(),height: (bounds.height*scale).rounded())
            guard scale.isFinite, scale > 0, size.width.isFinite, size.height.isFinite,
                  size.width >= 1, size.height >= 1 else {
                suspendSurface()
                retryAttachment()
                return
            }
            if drawableSize != size || metal.drawableSize != size {
                suspendSurface()
                drawableSize = size
                metal.drawableSize = size
            }
            surface?.attach(metal,flags: overlay)
        }

        var rotationTask: Task<Void,Never>?
        var rotated: ((UInt32) -> Void)?
        override func layoutSubviews() {
            super.layoutSubviews()
            updateSurface()
            syncOrientation()
        }

        // Device pitch has no interface rotation. Remember the last valid
        // direction across the flat interval, including an unchanged-size flip.
        private var lastDirection: UIDeviceOrientation = .unknown
        @objc func orientationChanged() {
            let direction = UIDevice.current.orientation
            guard direction.isValidInterfaceOrientation, direction != lastDirection else { return }
            let first = !lastDirection.isValidInterfaceOrientation
            lastDirection = direction
            // A view can be created while flat. UIKit names the two
            // landscape interface orientations opposite to the device.
            if first, let current = window?.windowScene?.effectiveGeometry.interfaceOrientation {
                switch (direction,current) {
                case (.landscapeLeft,.landscapeRight), (.landscapeRight,.landscapeLeft),
                     (.portrait,.portrait), (.portraitUpsideDown,.portraitUpsideDown): return
                default: break
                }
            }
            suspendSurface()
            rotationTask?.cancel()
            rotationTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
                self?.syncOrientation()
                self?.updateSurface()
            }
        }

        func syncOrientation() {
            guard let orientation = window?.windowScene?.effectiveGeometry.interfaceOrientation else { return }
            let value: UInt32 = switch orientation {
            case .landscapeRight: 0
            case .landscapeLeft: 2
            case .portraitUpsideDown: 3
            default: 1
            }
            if let rotated { rotated(value) }
            else if overlay.rotation != value { overlay.rotation = value; updateSurface() }
        }
    }

    func makeUIView(context: Context) -> Finder {
        let view = Finder(frame: .zero, device: MTLCreateSystemDefaultDevice())
        view.model = model
        view.surface = model.surface
        view.observeSurface()
        view.rotated = { [weak model] value in
            Task { @MainActor in if model?.rotation != value { model?.rotation = value } }
        }
        let tap = UITapGestureRecognizer(target: view, action: #selector(Finder.meter(_:)))
        let hold = UILongPressGestureRecognizer(target: view, action: #selector(Finder.meter(_:)))
        hold.minimumPressDuration = 0.45
        tap.require(toFail: hold)
        view.addGestureRecognizer(tap)
        view.addGestureRecognizer(hold)
        let hardware = AVCaptureEventInteraction { [weak model] event in
            if event.phase == .ended { model?.shutter() }
        }
        view.addInteraction(hardware)
        return view
    }

    static func dismantleUIView(_ view: Finder, coordinator: ()) {
        view.tearDown()
    }

    func updateUIView(_ view: Finder, context: Context) {
        view.syncOrientation()
        view.overlay = flags
        view.updateSurface()
        for case let hardware as AVCaptureEventInteraction in view.interactions { hardware.isEnabled = enabled }
    }
}

// Only mounted while a manual rolling-shutter sweep is running.
struct SweepFinder: UIViewRepresentable {
    let surface: PreviewSurface
    func makeUIView(context: Context) -> MetalFinder.Finder {
        let view = MetalFinder.Finder(frame: .zero,device: MTLCreateSystemDefaultDevice())
        view.surface = surface
        view.observeSurface()
        return view
    }
    func updateUIView(_ view: MetalFinder.Finder, context: Context) { view.updateSurface() }
    static func dismantleUIView(_ view: MetalFinder.Finder, coordinator: ()) { view.tearDown() }
}

/// A second drawable samples the same frame, in display coordinates before
/// rotation. It never zooms the capture device or changes the histogram crop.
private struct Loupe: UIViewRepresentable {
    let surface: PreviewSurface
    let region: SIMD4<Float>

    final class Lens: MTKView {
        var surface: PreviewSurface?
    }

    func makeUIView(context: Context) -> Lens {
        let lens = Lens(frame: .zero, device: MTLCreateSystemDefaultDevice())
        lens.isPaused = true
        lens.enableSetNeedsDisplay = false
        lens.surface = surface
        return lens
    }

    func updateUIView(_ view: Lens, context: Context) {
        surface.magnify(view.layer as? CAMetalLayer, region: region)
    }

    static func dismantleUIView(_ view: Lens, coordinator: ()) {
        view.surface?.magnify(nil, region: .zero)
    }
}

struct FinderView: View {
    let model: CameraModel
    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let rotation = model.rotation
            let flags = OverlaySettings(rotation: rotation, zebra: model.zebras && !model.longMode && !model.plan.high,
                                        peak: model.peaking.visible(model.plan.lens, adjusting: model.trimming),
                                        loupePeak: model.peaking.visible(model.plan.lens, adjusting: model.trimming),
                                        scope: model.scope, ratio: model.plan.ratio)
            ZStack {
                MetalFinder(model: model, flags: flags, enabled: !model.usbRunning && model.active && (!model.busy || model.recording) && model.panel == nil)
                    .transaction { $0.animation = nil }
                Guides(ratio: model.plan.ratio, grid: model.grid).allowsHitTesting(false)
                if model.level { Horizon(sensors: model.sensors).allowsHitTesting(false) }
                if let sensor = model.reticle {
                    let point = FinderGeometry.screen(sensor, rotation: rotation)
                    Rectangle().stroke(Color.cameraYellow, lineWidth: 1.4)
                        .frame(width: 68, height: 68).allowsHitTesting(false)
                        .position(x: size.width * point.x, y: size.height * point.y)
                }
                if model.recording {
                    RecordingHUD(model: model)
                        .padding(.top, 12).frame(maxHeight: .infinity, alignment: .top).allowsHitTesting(false)
                } else if model.longMode && model.long.raw && model.suggestDark && !model.locked {
                    DarkSuggestion(model: model).frame(maxHeight: .infinity, alignment: .top)
                }
                if model.remaining > 0 {
                    Text("\(model.remaining)").font(.system(size: 82, weight: .semibold, design: .rounded))
                        .monospacedDigit().shadow(radius: 8).contentTransition(.numericText(countsDown: true))
                        .animation(.snappy, value: model.remaining)
                        .accessibilityLabel("Cancel countdown").allowsHitTesting(false)
                }
            }
            .overlay(alignment: .topTrailing) {
                if model.loupe && model.plan.lens == .wide {
                    magnifier(size).transition(.opacity).allowsHitTesting(false)
                }
            }
            .overlay(alignment: .bottom) {
                VStack(spacing: 6) {
                    if model.longMode && !model.locked && model.remaining == 0 {
                        let limit = model.long.thermalLimit(elevated: CapturePressure.current != .nominal)
                        let pace = model.long.pacing(model.live.reading,controls: model.controls,lens: model.plan.lens,
                                                     minimumFPS: 1,thermalLimit: limit)
                        if let warning = pace.warning(model.long) {
                            Text(warning)
                                .foregroundStyle(Color.cameraYellow).padding(.horizontal, 10).padding(.vertical, 6)
                                .background(.black.opacity(0.75), in: Capsule())
                        }
                    }
                    if model.recording, let message = model.live.cadenceNotice {
                        Text(message).foregroundStyle(Color.cameraYellow)
                    }
                    if model.lockConfirmed {
                        Text("AE/AF LOCK").foregroundStyle(.black)
                            .padding(.horizontal, 10).padding(.vertical, 5).background(Color.cameraYellow, in: Capsule())
                    }
                    if let status = model.status {
                        Text(status).padding(.horizontal, 12).padding(.vertical, 7)
                            .background(.black.opacity(0.7), in: Capsule())
                    }
                }
                .font(.caption.bold()).padding(.bottom, size.width > size.height && model.dial != nil ? 102 : 12).allowsHitTesting(false)
            }
            .overlay(alignment: .topLeading) {
                if model.scope != .off && (!model.scope.sensor || (!model.longMode && !model.plan.high)) && !model.recording && !(model.longMode && model.long.raw && model.suggestDark) {
                    LiveHistogram(live: model.live, mode: model.scope)
                        .frame(width: 122, height: 58).padding(7)
                        .background(.black.opacity(0.53), in: .rect(cornerRadius: 12)).padding(12)
                        .allowsHitTesting(false)
                }
            }
        }
        .clipped()
    }

    private func magnifier(_ size: CGSize) -> some View {
        let w = min(180, size.width * 0.45), h = w * 0.75
        let region = FinderGeometry.loupeRegion(point: model.focusPoint, rotation: model.rotation,
                                                window: CGSize(width: w, height: h), finder: size)
        return Loupe(surface: model.surface, region: region)
            .frame(width: w, height: h)
            .overlay(alignment: .bottomLeading) {
                Text("2.5×").font(.caption2.bold()).padding(5).background(.black.opacity(0.62), in: Capsule()).padding(7)
            }
            .clipShape(.rect(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(.white.opacity(0.85), lineWidth: 1.25))
            .shadow(radius: 7).padding(12)
    }
}

private struct Guides: View {
    let ratio: FrameRatio
    let grid: Bool

    var body: some View {
        Canvas { context, size in
            let full = CGRect(origin: .zero, size: size)
            let frame = FinderGeometry.guide(ratio, size: size)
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
            if mode == .wave {
                guard bins.count == 128*64 else { return }
                let w = size.width/128, h = size.height/64
                for i in bins.indices where bins[i] > 0 {
                    let rect = CGRect(x: CGFloat(i%128)*w,y: CGFloat(i/128)*h,width: w,height: h)
                    context.fill(Path(rect),with: .color(.mint.opacity(min(1,0.15+Double(bins[i])/120))))
                }
                return
            }
            let channels = mode == .rgb || mode == .raw ? [0, 1, 2] : [3]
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

private struct LiveHistogram: View {
    let live: LiveReadings
    let mode: ScopeMode
    var body: some View {
        Histogram(bins: live.histogram, mode: mode)
            .overlay(alignment: .topTrailing) {
                if mode.sensor { Text("RAW").font(.caption2.bold()).foregroundStyle(.white) }
            }
    }
}

private struct RecordingHUD: View {
    let model: CameraModel
    var body: some View {
        let live = model.live
        let locking = model.long.style == .lightTrails && live.frameCount < live.warmupFrames
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Circle().fill(.red).frame(width: 8, height: 8)
                if locking {
                    Text("Locking scene…").transition(.opacity)
                } else {
                    Text(String(format: "%.1fs", live.elapsed))
                    Text("\(live.frameCount) frames").foregroundStyle(.secondary)
                }
            }.animation(.easeOut(duration: 0.18), value: locking)
            if !model.long.tripod && !model.calibrating && !locking {
                let amount = min(1, live.motionRMS / 0.08)
                ProgressView(value: 1 - amount).tint(amount < 0.4 ? .green : .orange).frame(width: 108)
                    .accessibilityLabel("Stability")
            }
        }
        .font(.caption.monospacedDigit().bold()).padding(.horizontal, 16).padding(.vertical, 8)
        .background(.black.opacity(0.7), in: Capsule())
    }
}
