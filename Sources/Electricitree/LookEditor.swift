import ElectricitreeKit
import SwiftUI

extension HSV {
    var color: Color {
        Color(hue: Double(hue) / 360, saturation: Double(saturation) / 100, brightness: Double(value) / 100)
    }

    init(_ color: Color) {
        #if os(macOS)
        let c = NSColor(color).usingColorSpace(.sRGB) ?? .white
        self.init(r: c.redComponent, g: c.greenComponent, b: c.blueComponent)
        #else
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
        UIColor(color).getRed(&r, green: &g, blue: &b, alpha: nil)
        // Wide-gamut picks can fall outside 0…1.
        self.init(r: min(max(r, 0), 1), g: min(max(g, 0), 1), b: min(max(b, 0), 1))
        #endif
    }
}

extension Look {
    enum Kind: String, CaseIterable {
        case off = "Off", solid = "Solid", palette = "Mix", scene = "Scene"
    }

    var kind: Kind {
        switch self {
        case .off: .off
        case .solid: .solid
        case .palette: .palette
        case .scene, .transporter: .scene
        }
    }

    /// The colours this look uses, for carrying over when its kind changes.
    var colors: [HSV] {
        switch self {
        case .off: []
        case .solid(let color), .transporter(let color): [color]
        case .palette(let colors), .scene(_, let colors, _): colors
        }
    }

    func converted(to kind: Kind) -> Look {
        let colors = colors.isEmpty ? [HSV(hue: 0), HSV(hue: 120)] : colors
        return switch kind {
        case .off: .off
        case .solid: .solid(colors[0])
        case .palette: .palette(colors.count > 1 ? colors : colors + [HSV(hue: (colors[0].hue + 120) % 360)])
        case .scene: .scene(index: 0, colors: [], speed: LightScene.all[0].speed)
        }
    }
}

/// Edits one look: its kind, then the colours or scene for that kind.
struct LookEditor: View {
    @Binding var look: Look

    /// Picker tag for the transporter beam, which sits above the controller's own scenes.
    private static let transporterTag = -1

    private func scenePicker(selected: Int) -> some View {
        Picker("Scene", selection: Binding(get: { selected }, set: { choice in
            look = choice == Self.transporterTag
                ? .transporter(Look.transporterCyan)
                : .scene(index: choice, colors: [], speed: LightScene.all[choice].speed)
        })) {
            Text("Transporter Beam").tag(Self.transporterTag)
            Divider()
            ForEach(LightScene.all.indices, id: \.self) { Text(LightScene.all[$0].name).tag($0) }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Kind", selection: Binding(get: { look.kind }, set: { look = look.converted(to: $0) })) {
                ForEach(Look.Kind.allCases, id: \.self) { Text($0.rawValue) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            switch look {
            case .off:
                EmptyView()
            case .solid(let color):
                ColorPicker("Colour", selection: Binding(get: { color.color }, set: { look = .solid(HSV($0)) }),
                            supportsOpacity: false)
            case .palette(let colors):
                ColorRow(colors: Binding(get: { colors }, set: { look = .palette($0) }), minimum: 2)
                Text("The controller scatters these over the bulbs at random.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .scene(let index, let colors, let speed):
                scenePicker(selected: index)
                Slider(value: Binding(get: { Double(speed) }, set: { look = .scene(index: index, colors: colors, speed: Int($0)) }),
                       in: 1...100) { Text("Speed") }
                Toggle("Custom colours", isOn: Binding(get: { !colors.isEmpty }, set: {
                    look = .scene(index: index, colors: $0 ? LightScene.all[index].colors : [], speed: speed)
                }))
                if !colors.isEmpty {
                    ColorRow(colors: Binding(get: { colors }, set: { look = .scene(index: index, colors: $0, speed: speed) }),
                             minimum: 1)
                }
            case .transporter(let color):
                scenePicker(selected: Self.transporterTag)
                ColorPicker("Colour", selection: Binding(get: { color.color }, set: { look = .transporter(HSV($0)) }),
                            supportsOpacity: false)
                Text("Runs only while this app is open.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// A row of colour wells with buttons to add and remove colours. The controller accepts up to 8.
struct ColorRow: View {
    @Binding var colors: [HSV]
    var minimum = 1

    var body: some View {
        HStack(spacing: 4) {
            ForEach(colors.indices, id: \.self) { index in
                ColorPicker("Colour \(index + 1)", selection: Binding(get: { colors[index].color }, set: { colors[index] = HSV($0) }),
                            supportsOpacity: false)
                    .labelsHidden()
            }
            Button("Remove Colour", systemImage: "minus") { colors.removeLast() }
                .disabled(colors.count <= minimum)
            Button("Add Colour", systemImage: "plus") {
                colors.append(HSV(hue: ((colors.last?.hue ?? 0) + 60) % 360))
            }
            .disabled(colors.count >= 8)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
    }
}
