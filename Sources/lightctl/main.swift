import ElectricitreeKit
import Foundation

// Command-line control for IOTBT light strands.
//
//   lightctl list
//   lightctl on|off [strand]
//   lightctl solid <hue> [sat] [value] [strand]
//   lightctl palette <hue,hue,…> [strand]          "x" in the list is a dark slot
//   lightctl scene <effect> <hue,hue,…> [speed] [strand]
//   lightctl play <routine name> [seconds]         a routine saved by the app; runs until done or interrupted
//
// [strand] is a name suffix such as B6A; without it the command goes to every strand.
// Commands go through the bridge at lumitree.local; put --bluetooth first to talk to the strands directly,
// which only works while the bridge is not holding them.

func usage() -> Never {
    print("usage: lightctl list | on|off [strand] | solid <hue> [sat] [value] [strand] | palette <hues> [strand] | scene <effect> <hues> [speed] [strand] | play <routine> [seconds]")
    exit(2)
}

func colors(_ list: String) -> [HSV] {
    list.split(separator: ",").map { Int($0).map { HSV(hue: $0) } ?? .off }
}

var args = Array(CommandLine.arguments.dropFirst())
var connection = Connection.bridge(host: Connection.defaultHost)
if args.first == "--bluetooth" {
    connection = .bluetooth
    args.removeFirst()
}
guard let command = args.first else { usage() }
args.removeFirst()

// A trailing non-numeric argument names the strand.
if command == "play" {
    guard let name = args.first else { usage() }
    guard let routine = Library().routines.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
        print("no routine named \(name)")
        exit(1)
    }
    let player = RoutinePlayer(hub: StrandHub(connection: connection))
    try await Task.sleep(for: .seconds(4))
    guard !player.hub.connected.isEmpty else {
        print("no strands connected")
        exit(1)
    }
    player.play(routine)
    let limit = args.count > 1 ? Double(args[1]) : nil
    var elapsed = 0.0
    while player.playing != nil, limit.map({ player.elapsed < $0 }) ?? true {
        elapsed = player.elapsed
        try await Task.sleep(for: .milliseconds(100))
    }
    for strand in player.hub.connected {
        print("\(strand.name)  \(strand.writeCount) commands in \(elapsed.formatted(.number.precision(.fractionLength(1)))) s")
    }
    exit(0)
}

var target: String?
if let last = args.last, Int(last) == nil, !last.contains(","), command != "list" {
    target = last.uppercased()
    args.removeLast()
}
let numbers = args.compactMap { Int($0) }

let payload: [UInt8]? = switch command {
case "list": nil
case "on": Command.power(true)
case "off": Command.power(false)
case "solid" where !numbers.isEmpty:
    Command.solid(HSV(hue: numbers[0], saturation: numbers.count > 1 ? numbers[1] : 100,
                      value: numbers.count > 2 ? numbers[2] : 100))
case "palette" where args.count == 1: Command.palette(colors(args[0]))
case "scene" where args.count >= 2 && Int(args[0]) != nil:
    Command.scene(effect: UInt8(Int(args[0])!), colors: colors(args[1]), speed: args.count > 2 ? Int(args[2]) ?? 50 : 50)
default: usage()
}

let hub = StrandHub(connection: connection)
// Strands advertise about once a second; give all of them time to appear and connect.
try await Task.sleep(for: .seconds(4))
guard !hub.strands.isEmpty else {
    print(connection == .bluetooth ? "no strands found (Bluetooth state \(hub.bluetoothState.rawValue))"
          : "no strands found: is the bridge at \(Connection.defaultHost) running?")
    exit(1)
}

if let payload {
    let chosen = hub.connected.filter { target == nil || $0.name.hasSuffix(target!) }
    guard !chosen.isEmpty else {
        print("no connected strand matches \(target ?? "any")")
        exit(1)
    }
    for strand in chosen {
        hub.send(payload, to: strand)
        hub.refreshState(of: strand)
    }
    try await Task.sleep(for: .seconds(1))
}

for strand in hub.strands {
    let state = strand.state.map { "\($0.isOn ? "on" : "off") \($0.mode) hue \($0.color.hue) sat \($0.color.saturation) value \($0.color.value)" } ?? "state unknown"
    print("\(strand.name)  \(strand.isConnected ? "connected" : "not connected")  rssi \(strand.rssi)  \(state)")
}
exit(0)
