import Foundation

/// What one strand shows.
public enum Look: Hashable, Sendable, Codable {
    case off
    /// Every bulb one colour.
    case solid(HSV)
    /// Several colours at once. The controller scatters them over the bulbs at random, and picks a new
    /// scatter every time the look is sent.
    case palette([HSV])
    /// A built-in animation, by index into `LightScene.all`, drawn with `colors` (the scene's own if empty).
    case scene(index: Int, colors: [HSV], speed: Int)
    /// The transporter beam, repeating: the colour holds solid, transitions out, then rests dim.
    /// The Mac or phone steps it from stage to stage, so it only runs while the app does.
    case transporter(HSV)

    /// Seconds of hold, transition, and dim rest in one repeat of the transporter look.
    public static let transporterHold = 10.0, transporterFade = 4.0, transporterRest = 4.0

    /// The transporter's usual colour.
    public static let transporterCyan = HSV(hue: 180)

    /// Whether the look changes over time and must be re-sent as it plays.
    public var isAnimated: Bool {
        if case .transporter = self { true } else { false }
    }

    /// The look to show `time` seconds after an animated look started. Other looks are returned as is.
    public func resolved(at time: Double) -> Look {
        guard case .transporter(let color) = self else { return self }
        let beam = Self.transporterHold + Self.transporterFade
        let local = time.truncatingRemainder(dividingBy: beam + Self.transporterRest)
        return local < beam ? color.transporter(at: local, of: beam, fade: Self.transporterFade) : .solid(color.transporterDim)
    }

    /// The command payloads that put a strand into this look, given whether it is currently powered.
    public func commands(strandIsOn: Bool) -> [[UInt8]] {
        let body: [UInt8]
        switch self {
        case .transporter: return resolved(at: 0).commands(strandIsOn: strandIsOn)
        case .off: return strandIsOn ? [Command.power(false)] : []
        case .solid(let color): body = Command.solid(color)
        case .palette(let colors):
            guard !colors.isEmpty else { return [] }
            body = colors.count == 1 ? Command.solid(colors[0]) : Command.palette(colors)
        case .scene(let index, let colors, let speed):
            guard LightScene.all.indices.contains(index) else { return [] }
            body = LightScene.all[index].command(colors: colors, speed: speed)
        }
        // A strand powers on showing its last look. Sending the new one first as well is an attempt to have
        // it wake straight into the new look instead of flashing the old one.
        return strandIsOn ? [body] : [body, Command.power(true), body]
    }
}

extension HSV {
    /// The controller scene whose single-colour fade the transporter uses to arrive and leave.
    static let transporterScene = LightScene.all.firstIndex { $0.name == "Midnight City" } ?? 0

    /// The colour at the transporter's resting brightness, 8%. It never rests fully dark.
    var transporterDim: HSV {
        var dim = self
        dim.value = max(1, value * 8 / 100)
        return dim
    }

    /// The transporter `time` seconds into a beam lasting `duration`: the tree fully lit in this colour,
    /// then the controller's Midnight City animation in this one colour for the last `fade` seconds.
    func transporter(at time: Double, of duration: Double, fade: Double) -> Look {
        time < duration - fade
            ? .solid(self)
            : .scene(index: Self.transporterScene, colors: [self], speed: LightScene.all[Self.transporterScene].speed)
    }

    /// Red, green and blue in 0…1.
    public var rgb: (r: Double, g: Double, b: Double) {
        let s = Double(saturation) / 100, v = Double(value) / 100
        let h = Double(hue) / 60, c = v * s, x = c * (1 - abs(h.truncatingRemainder(dividingBy: 2) - 1)), m = v - c
        let (r, g, b): (Double, Double, Double) = switch Int(h) {
        case 0: (c, x, 0)
        case 1: (x, c, 0)
        case 2: (0, c, x)
        case 3: (0, x, c)
        case 4: (x, 0, c)
        default: (c, 0, x)
        }
        return (r + m, g + m, b + m)
    }

    public init(r: Double, g: Double, b: Double) {
        let maxV = max(r, g, b), delta = maxV - min(r, g, b)
        var h = 0.0
        if delta > 0 {
            h = switch maxV {
            case r: ((g - b) / delta).truncatingRemainder(dividingBy: 6)
            case g: (b - r) / delta + 2
            default: (r - g) / delta + 4
            }
        }
        self.init(hue: Int((h * 60).rounded()), saturation: maxV > 0 ? Int((delta / maxV * 100).rounded()) : 0,
                  value: Int((maxV * 100).rounded()))
    }

    /// The colour `fraction` of the way from this one to `other`, mixed as light (in RGB).
    public func mixed(with other: HSV, fraction: Double) -> HSV {
        let a = rgb, b = other.rgb, t = min(max(fraction, 0), 1)
        return HSV(r: a.r + (b.r - a.r) * t, g: a.g + (b.g - a.g) * t, b: a.b + (b.b - a.b) * t)
    }
}
