import Foundation
import Testing
@testable import ElectricitreeKit

private func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined() }

// Expected bytes below were sent to a real controller and confirmed by its state reply or on camera.

@Test func framesShortCommandInOneWrite() {
    var framer = IOTBTFramer()
    #expect(hex(framer.frames(Command.stateQuery)[0]) == "000180000005060aea818a8b59")
    #expect(hex(framer.frames(Command.power(false))[0]) == "00028000000e0f0ae001002400000000000000000000")
}

@Test func solidColourEncodesHue() {
    #expect(hex(Command.solid(HSV(hue: 240))) == "e00100c178646400000000140000")
    #expect(hex(Command.solid(HSV(hue: 271, saturation: 50, value: 40))) == "e00100c187b22800000000140000")
}

@Test func paletteListsColourTuples() {
    #expect(hex(Command.palette([HSV(hue: 0), HSV(hue: 120)])) == "ec0700640200646400003c64640000")
}

@Test func longPayloadIsSegmented() {
    var framer = IOTBTFramer()
    let payload = [UInt8](0..<50)
    let frames = framer.frames(payload, maxWrite: 20)
    #expect(frames.map(\.count) == [20, 20, 20, 13])
    #expect(hex(Array(frames[0][..<8])) == "40010000 0032 0d 0a".replacingOccurrences(of: " ", with: ""))
    #expect(Array(frames[1][..<5]) == [0x40, 0x01, 0x00, 0x01, 15])
    #expect(Array(frames[3][..<5]) == [0x40, 0x01, 0x80, 0x03, 8])
    #expect(frames[0][8...] + frames.dropFirst().flatMap { $0[5...] } == payload)
}

@Test func parsesStateNotification() throws {
    let json = #"{"code":0,"payload":"EA810000C50823241450007864640000000019000000013B010019"}"#
    let state = try #require(StrandState(notification: Data([0x04, 0x9C, 0x80, 0, 0, 0x4D, 0x4E, 0x0A]) + Data(json.utf8)))
    #expect(state == StrandState(isOn: true, mode: .solid, speed: 80, color: HSV(hue: 240)))
}

@Test func parsesAdvertisedState() throws {
    let data = Data([UInt8](hex: "025a5b23241450003c64640000000019000000013b0100190000000001"))
    let state = try #require(StrandState(manufacturerData: data))
    #expect(state.isOn && state.mode == .solid && state.color == HSV(hue: 120))
}
