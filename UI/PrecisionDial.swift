import SwiftUI

enum Dial: String, CaseIterable {
    case ev = "EV", shutter = "S", iso = "ISO", kelvin = "WB", tint = "TINT", focus = "FOCUS"

    var title: String {
        switch self {
        case .ev: "Exposure"
        case .shutter: "Shutter"
        case .iso: "ISO"
        case .kelvin: "Temperature"
        case .tint: "Tint"
        case .focus: "Focus"
        }
    }

    @MainActor func stops(_ model: CameraModel) -> [Double] {
        switch self {
        case .ev: (-9...9).map { Double($0) / 3 }
        case .shutter: Controls.shutters
        case .iso: Controls.isoStops(model.plan.lens)
        case .kelvin: Array(stride(from: 2500.0, through: 10000, by: 50))
        case .tint: (-150...150).map { Double($0) }
        case .focus: (0...200).map { FocusScale.position(Double($0) / 200) }
        }
    }

    func value(_ c: Controls) -> Double? {
        switch self {
        case .ev: c.ev
        case .shutter: c.shutter
        case .iso: c.iso
        case .kelvin: c.kelvin
        case .tint: c.kelvin == nil ? nil : c.tint
        case .focus: c.focus
        }
    }

    func measured(_ r: Reading) -> Double {
        switch self {
        case .ev: 0
        case .shutter: r.seconds
        case .iso: r.iso
        case .kelvin: r.kelvin
        case .tint: r.tint
        case .focus: r.focus
        }
    }

    func text(_ value: Double) -> String {
        switch self {
        case .ev: Controls.bias(value)
        case .shutter: Controls.duration(value)
        case .iso: String(format: "%.0f", value)
        case .kelvin: "\(Int(value.rounded())) K"
        case .tint: String(format: "%+.0f", value)
        case .focus: String(format: "%.2f", value)
        }
    }

    @MainActor func set(_ value: Double?, _ model: CameraModel) {
        let reading = model.reading
        model.adjust { c in
            switch self {
            case .ev: c.ev = value ?? 0
            case .shutter: c.shutter = value
            case .iso: c.iso = value
            case .kelvin:
                if c.kelvin == nil { c.tint = reading.tint.rounded() }
                c.kelvin = value
            case .tint:
                c.kelvin = value == nil ? nil : c.kelvin ?? reading.kelvin.rounded()
                c.tint = value ?? 0
            case .focus: c.focus = value
            }
        }
    }
}

struct PrecisionDial: View {
    let model: CameraModel
    let dial: Dial
    @State private var anchor: Int?
    @State private var focusAnchor: Double?
    private var spacing: CGFloat { dial == .focus ? 5 : 12 }

    var body: some View {
        let spacing = self.spacing
        let values = dial.stops(model)
        let manual = dial.value(model.controls)
        let value = manual ?? dial.measured(model.reading)
        let index = values.indices.min { abs(values[$0] - value) < abs(values[$1] - value) } ?? 0
        VStack(spacing: 0) {
            HStack {
                Text(dial.title).font(.caption.weight(.medium))
                if dial == .focus {
                    Text("Near  ·  Far").font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                Text(dial.text(value)).monospacedDigit().fontWeight(.semibold)
                    .foregroundStyle(manual == nil ? Color.white : .cameraYellow)
                Spacer()
                Button(dial == .ev ? "Reset" : "Auto") { dial.set(nil, model) }
                    .font(.caption.bold()).foregroundStyle(manual == nil ? Color.cameraYellow : .white)
                    .frame(minWidth: 48, minHeight: 32)
                    .glassEffect()
            }
            .padding(.horizontal, 12)
            Canvas { context, size in
                for i in max(0, index - 30)..<min(values.count, index + 31) {
                    let major = i.isMultiple(of: 5)
                    let x = size.width / 2 + CGFloat(i - index) * spacing
                    let height: CGFloat = i == index ? 25 : (major ? 17 : 9)
                    let bar = CGRect(x: x - 1, y: (size.height - height) / 2, width: i == index ? 3 : 1.5, height: height)
                    context.fill(Path(roundedRect: bar, cornerRadius: 1),
                                 with: .color(i == index ? .cameraYellow : .white.opacity(major ? 0.9 : 0.5)))
                }
            }
            .frame(height: 36)
            .mask(LinearGradient(colors: [.clear, .black, .black, .black, .clear], startPoint: .leading, endPoint: .trailing))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                if dial == .focus {
                    model.beginTrim()
                    let start = focusAnchor ?? FocusScale.coordinate(value)
                    focusAnchor = start
                    dial.set(FocusScale.position(start - Double(drag.translation.width) / 1000), model)
                    return
                }
                let start = anchor ?? index
                anchor = start
                let distance = Double(drag.translation.width / spacing)
                guard distance.isFinite else { return }
                let bound = Double(values.count)
                let delta = Int(distance.bounded(-bound...bound).rounded())
                dial.set(values[min(values.count - 1, max(0, start - delta))], model)
            }.onEnded { _ in
                anchor = nil
                focusAnchor = nil
                if dial == .focus { model.endTrim() }
            })
            .onDisappear { if dial == .focus { model.endTrim(immediate: true) } }
            .accessibilityElement()
            .accessibilityLabel(dial.title)
            .accessibilityValue(dial.text(value))
            .accessibilityAdjustableAction { direction in
                let step = direction == .increment ? 1 : -1
                dial.set(values[min(values.count - 1, max(0, index + step))], model)
            }
        }
        .padding(.vertical, 4)
    }
}

struct ControlStrip: View {
    let model: CameraModel
    var vertical = false
    var body: some View {
        let stack = vertical ? AnyLayout(VStackLayout(spacing: 5)) : AnyLayout(HStackLayout(spacing: 0))
        stack {
            if model.longMode {
                Button {
                    model.resetLongControls()
                } label: {
                    Text("AUTO").font(.caption.bold())
                        .frame(maxWidth: .infinity,minHeight: 44)
                        .foregroundStyle(model.controls == Controls() ? Color.cameraYellow : .white)
                        .background(.white.opacity(0.09),in: Capsule())
                }
                .accessibilityLabel("Automatic exposure, white balance and focus")
            }
            ForEach(Dial.allCases.filter { !model.longMode || $0 != .shutter }, id: \.self) { dial in
                let fixed = dial == .focus && model.plan.lens == .ultraWide
                let disabled = fixed || (dial == .ev && model.controls.iso != nil && model.controls.shutter != nil)
                let value = dial.value(model.controls)
                let active = model.dial == dial || (dial == .ev ? value != 0 : value != nil)
                Button {
                    withAnimation(.snappy) { model.dial = model.dial == dial ? nil : dial }
                } label: {
                    VStack(spacing: 4) {
                        Text(fixed ? "FIXED" : dial.rawValue).font(.system(size: 10, weight: .bold))
                        Text(fixed ? "Focus" : (disabled ? "—" : value.map(dial.text) ?? "Auto"))
                            .font(.system(size: 13, weight: .medium)).monospacedDigit()
                    }
                    .lineLimit(1).minimumScaleFactor(0.68)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .foregroundStyle(active ? Color.cameraYellow : .white)
                    .opacity(disabled ? 0.45 : 1)
                    .background(.white.opacity(vertical ? (active ? 0.17 : 0.08) : 0), in: Capsule())
                    .contentShape(Rectangle())
                }
                .disabled(disabled)
                .accessibilityLabel(fixed ? "Fixed Focus" : dial.title)
                .accessibilityValue(value.map(dial.text) ?? "Auto")
            }
        }
    }
}
