import Foundation
import Observation

/// Applies looks to strands and plays routines on them.
@MainActor @Observable
public final class RoutinePlayer {
    /// How often playing looks are re-evaluated: about 30 times a second, near the fastest the Bluetooth link
    /// takes writes. When a strand's link is still busy the hub skips to the newest frame instead of queueing.
    public static let tick: Duration = .milliseconds(33)

    public let hub: StrandHub
    public private(set) var playing: Routine.ID?
    /// Seconds into the playing routine.
    public private(set) var elapsed = 0.0

    @ObservationIgnored private var task: Task<Void, Never>?
    /// Animated looks set by `show`, and the task that keeps them moving. They share one clock, so strands
    /// given the same look move in unison.
    @ObservationIgnored private var animated: [Strand.ID: Look] = [:]
    @ObservationIgnored private var animation: Task<Void, Never>?
    @ObservationIgnored private var lastSent: [Strand.ID: Look] = [:]
    @ObservationIgnored private var lastBeat = 0

    public init(hub: StrandHub) {
        self.hub = hub
    }

    /// Shows `look` on `strand` now. Stops any playing routine.
    public func show(_ look: Look, on strand: Strand) {
        stopRoutine()
        guard look.isAnimated else {
            animated[strand.id] = nil
            apply(look, to: strand, force: true)
            return
        }
        animated[strand.id] = look
        guard animation == nil else { return }
        let clock = ContinuousClock(), start = clock.now
        animation = Task {
            while !Task.isCancelled, !animated.isEmpty {
                let time = (clock.now - start) / .seconds(1)
                for strand in hub.connected {
                    if let look = animated[strand.id] { apply(look.resolved(at: time), to: strand, force: false) }
                }
                try? await Task.sleep(for: Self.tick)
            }
            if !Task.isCancelled { animation = nil }
        }
    }

    public func play(_ routine: Routine) {
        stop()
        playing = routine.id
        let clock = ContinuousClock(), start = clock.now
        task = Task {
            while !Task.isCancelled {
                let time = (clock.now - start) / .seconds(1)
                let strands = hub.connected
                guard let frame = routine.frame(at: time, strands: strands.count) else { break }
                elapsed = time
                let resend = frame.beat != lastBeat
                lastBeat = frame.beat
                for (strand, look) in zip(strands, frame.looks) {
                    apply(look, to: strand, force: resend)
                }
                try? await Task.sleep(for: Self.tick)
            }
            if !Task.isCancelled { playing = nil }
        }
    }

    /// Stops the playing routine and any animated looks. The strands keep showing what they last showed.
    public func stop() {
        stopRoutine()
        animation?.cancel()
        animation = nil
        animated = [:]
    }

    private func stopRoutine() {
        task?.cancel()
        task = nil
        playing = nil
        elapsed = 0
    }

    private func apply(_ look: Look, to strand: Strand, force: Bool) {
        guard force || lastSent[strand.id] != look else { return }
        lastSent[strand.id] = look
        // An unknown power state is treated as off so the strand is certain to light.
        let isOn = strand.state?.isOn ?? false
        for payload in look.commands(strandIsOn: isOn) {
            hub.send(payload, to: strand)
        }
        if look == .off { strand.state?.isOn = false } else { strand.state?.isOn = true }
    }
}
