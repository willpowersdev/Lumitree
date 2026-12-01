import Foundation
import Testing
@testable import ElectricitreeKit

private let red = HSV(hue: 0), green = HSV(hue: 120), blue = HSV(hue: 240)

@Test func sceneTableParses() {
    #expect(LightScene.all.count == 42)
    let meteor = LightScene.all[24]
    #expect(meteor.name == "Meteor Shower" && meteor.effect == 0x0B && meteor.background == blue)
    let hex = meteor.command().map { String(format: "%02x", $0) }.joined()
    #expect(hex == "e12100640b00056450007864640000011e64640000")
}

@Test func lookPowersOnADarkStrand() {
    #expect(Look.solid(red).commands(strandIsOn: false) == [Command.solid(red), Command.power(true), Command.solid(red)])
    #expect(Look.solid(red).commands(strandIsOn: true) == [Command.solid(red)])
    #expect(Look.off.commands(strandIsOn: false).isEmpty)
}

@Test func colourRoundTripsThroughRGB() {
    for color in [red, green, blue, HSV(hue: 300, saturation: 50, value: 80), .white, .off] {
        let rgb = color.rgb
        #expect(HSV(r: rgb.r, g: rgb.g, b: rgb.b) == color)
    }
    #expect(red.mixed(with: blue, fraction: 0.5) == HSV(hue: 300, saturation: 100, value: 50))
}

@Test func chaseStepsColoursAcrossStrands() {
    let chase = Program(kind: .chase, colors: [red, green, blue], period: 1)
    #expect(chase.frame(at: 0.5, of: 10, strands: 4).looks == [.solid(red), .solid(green), .solid(blue), .solid(red)])
    #expect(chase.frame(at: 1.5, of: 10, strands: 4).looks == [.solid(blue), .solid(red), .solid(green), .solid(blue)])
}

@Test func shuffleAsksForAResendEachBeat() {
    let shuffle = Program(kind: .shuffle, colors: [red, green], period: 2)
    #expect(shuffle.frame(at: 1, of: 10, strands: 1).beat != shuffle.frame(at: 3, of: 10, strands: 1).beat)
    #expect(shuffle.frame(at: 1, of: 10, strands: 1).looks == [.palette([red, green])])
}

@Test func routineWalksStepsAndFades() throws {
    let routine = Routine(name: "t", steps: [
        Step(seconds: 4, content: .looks([.solid(red)])),
        Step(seconds: 4, fade: 2, content: .looks([.solid(blue), .off])),
    ], repeats: false)
    #expect(routine.frame(at: 1, strands: 2)?.looks == [.solid(red), .solid(red)])
    #expect(routine.frame(at: 5, strands: 2)?.looks == [.solid(red.mixed(with: blue, fraction: 0.5)), .solid(red.mixed(with: .off, fraction: 0.5))])
    #expect(routine.frame(at: 7, strands: 2)?.looks == [.solid(blue), .off])
    #expect(routine.frame(at: 8, strands: 2) == nil)
    var looping = routine
    looping.repeats = true
    #expect(looping.frame(at: 9, strands: 1)?.looks == [.solid(red)])
}

@Test func routinesSurviveEncoding() throws {
    let data = try JSONEncoder().encode(Routine.samples)
    #expect(try JSONDecoder().decode([Routine].self, from: data) == Routine.samples)
}

private let cyan = HSV(hue: 180)
private let midnightFade = Look.scene(index: 37, colors: [cyan], speed: 80)

@Test func transporterHoldsThenTransitions() {
    #expect(LightScene.all[37].name == "Midnight City")
    let beam = Program(kind: .transporter, colors: [cyan], period: 4)
    func looks(_ time: Double) -> [Look] { beam.frame(at: time, of: 14, strands: 2).looks }
    #expect(looks(0) == [.solid(cyan), .solid(cyan)] && looks(9.9) == [.solid(cyan), .solid(cyan)])
    #expect(looks(10) == [midnightFade, midnightFade] && looks(13.9) == [midnightFade, midnightFade])
}

@Test func transporterLookRepeatsAndRestsDim() {
    let look = Look.transporter(cyan), dim = Look.solid(HSV(hue: 180, value: 8))
    #expect(look.isAnimated && !Look.solid(cyan).isAnimated)
    #expect([0, 9.9, 10, 13.9, 14, 17.9, 18, 28].map(look.resolved(at:))
        == [.solid(cyan), .solid(cyan), midnightFade, midnightFade, dim, dim, .solid(cyan), midnightFade])
    #expect(Look.solid(red).resolved(at: 5) == .solid(red))
    // In a routine step it plays from the start of the step.
    let routine = Routine(name: "t", steps: [Step(seconds: 18, content: .looks([look]))])
    #expect(routine.frame(at: 5, strands: 2)?.looks == [.solid(cyan), .solid(cyan)])
}
