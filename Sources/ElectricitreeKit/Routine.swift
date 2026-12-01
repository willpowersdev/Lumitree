import Foundation

/// A pattern the Mac computes over time and plays across the strands.
public struct Program: Hashable, Sendable, Codable {
    public enum Kind: String, CaseIterable, Sendable, Codable {
        /// Each strand a solid colour, the hues drifting round the colour wheel, offset from strand to strand.
        case rainbow
        /// The colours step from strand to strand, one strand per beat.
        case chase
        /// Every strand fades between the colours in turn.
        case breathe
        /// Every strand shows all the colours scattered over its bulbs, reshuffled each beat.
        case shuffle
        /// Every strand together holds a solid colour, then transitions out with the controller's Midnight City
        /// animation in that one colour. The transition takes `period`; the hold fills the rest of the step.
        case transporter

        public var title: String {
            switch self {
            case .rainbow: "Rainbow drift"
            case .chase: "Chase across strands"
            case .breathe: "Breathe"
            case .shuffle: "Shuffle sparkle"
            case .transporter: "Transporter beam"
            }
        }
    }

    public var kind: Kind
    public var colors: [HSV]
    /// Seconds per beat (chase, shuffle), per full cycle (rainbow, breathe) or for the transition (transporter).
    public var period: Double

    public init(kind: Kind, colors: [HSV] = [HSV(hue: 0), HSV(hue: 120)], period: Double = 2) {
        self.kind = kind
        self.colors = colors
        self.period = period
    }

    /// The look for each strand at `time` seconds into a program that runs for `duration` seconds.
    ///
    /// `beat` in the result changes when a palette should be resent to reshuffle it.
    public func frame(at time: Double, of duration: Double, strands: Int) -> (looks: [Look], beat: Int) {
        let period = max(period, 0.2)
        let beat = Int(time / period)
        let palette = colors.isEmpty ? [HSV.white] : colors
        if kind == .transporter {
            let look = palette[0].transporter(at: time, of: duration, fade: min(period, duration))
            return (Array(repeating: look, count: strands), 0)
        }
        let looks: [Look] = (0..<strands).map { strand in
            switch kind {
            case .rainbow:
                let turn = time / period + Double(strand) / Double(max(strands, 1))
                return .solid(HSV(hue: Int(turn * 360) % 360))
            case .chase:
                return .solid(palette[((strand - beat) % palette.count + palette.count) % palette.count])
            case .breathe:
                let position = time / period * Double(palette.count)
                let from = palette[Int(position) % palette.count], to = palette[(Int(position) + 1) % palette.count]
                return .solid(from.mixed(with: to, fraction: position - position.rounded(.down)))
            case .shuffle, .transporter:
                return .palette(palette)
            }
        }
        return (looks, kind == .shuffle ? beat : 0)
    }
}

/// One stage of a routine: what the strands do, and for how long.
public struct Step: Hashable, Sendable, Codable, Identifiable {
    public enum Content: Hashable, Sendable, Codable {
        /// A look per strand, in strand order. With fewer looks than strands the list repeats.
        case looks([Look])
        case program(Program)
    }

    public var id = UUID()
    public var seconds: Double
    /// Seconds spent cross-fading into this step from the one before, where both show solid colours.
    public var fade: Double
    public var content: Content

    public init(seconds: Double = 5, fade: Double = 0, content: Content) {
        self.seconds = seconds
        self.fade = fade
        self.content = content
    }

    func frame(at time: Double, strands: Int) -> (looks: [Look], beat: Int) {
        switch content {
        case .looks(let looks):
            guard !looks.isEmpty else { return (Array(repeating: .off, count: strands), 0) }
            return ((0..<strands).map { looks[$0 % looks.count].resolved(at: time) }, 0)
        case .program(let program):
            return program.frame(at: time, of: max(seconds, 0.1), strands: strands)
        }
    }
}

/// A sequence of steps, played in order.
public struct Routine: Hashable, Sendable, Codable, Identifiable {
    public var id = UUID()
    public var name: String
    public var steps: [Step]
    public var repeats: Bool

    public init(name: String, steps: [Step] = [], repeats: Bool = true) {
        self.name = name
        self.steps = steps
        self.repeats = repeats
    }

    public var duration: Double { steps.reduce(0) { $0 + max($1.seconds, 0.1) } }

    /// The look for each strand at `time` seconds after the routine starts, or nil once it has finished.
    ///
    /// `beat` in the result changes whenever the looks should be sent again even if they are unchanged.
    public func frame(at time: Double, strands: Int) -> (looks: [Look], beat: Int)? {
        let total = duration
        guard !steps.isEmpty, total > 0, repeats || time < total else { return nil }
        let lap = Int(time / total)
        var local = time - Double(lap) * total
        for (index, step) in steps.enumerated() {
            let length = max(step.seconds, 0.1)
            if local >= length {
                local -= length
                continue
            }
            var frame = step.frame(at: local, strands: strands)
            frame.beat += (lap * steps.count + index) * 1_000_000
            let isFirstEver = lap == 0 && index == 0
            if local < step.fade, !isFirstEver {
                let previous = steps[(index + steps.count - 1) % steps.count]
                let before = previous.frame(at: max(previous.seconds, 0.1), strands: strands).looks
                frame.looks = zip(before, frame.looks).map { old, new in
                    guard case .solid(let a) = old.fadeable, case .solid(let b) = new.fadeable else { return new }
                    return .solid(a.mixed(with: b, fraction: local / step.fade))
                }
            }
            return frame
        }
        return nil
    }
}

private extension Look {
    /// Off fades like solid black; palettes and scenes cannot be faded.
    var fadeable: Look { self == .off ? .solid(.off) : self }
}

extension Routine {
    /// Starter routines for a new library.
    public static let samples: [Routine] = [
        Routine(name: "Christmas chase", steps: [
            Step(seconds: 30, content: .program(Program(kind: .chase, colors: [HSV(hue: 0), HSV(hue: 120), .white, HSV(hue: 120)], period: 1))),
        ]),
        Routine(name: "Rainbow drift", steps: [
            Step(seconds: 60, content: .program(Program(kind: .rainbow, colors: [], period: 20))),
        ]),
        Routine(name: "Red and green sparkle", steps: [
            Step(seconds: 60, content: .program(Program(kind: .shuffle, colors: [HSV(hue: 0), HSV(hue: 120), .white], period: 1.5))),
        ]),
        Routine(name: "Transporter beam", steps: [
            Step(seconds: 14, content: .program(Program(kind: .transporter, colors: [Look.transporterCyan], period: 4))),
            Step(seconds: 4, content: .looks([.solid(HSV(hue: 180, value: 8))])),
        ]),
        Routine(name: "Slow colour wash", steps: [
            Step(seconds: 8, fade: 4, content: .looks([.solid(HSV(hue: 0))])),
            Step(seconds: 8, fade: 4, content: .looks([.solid(HSV(hue: 40))])),
            Step(seconds: 8, fade: 4, content: .looks([.solid(HSV(hue: 120))])),
            Step(seconds: 8, fade: 4, content: .looks([.solid(HSV(hue: 220))])),
        ]),
    ]
}
