import Foundation

/// A colour in the controller's native form: hue 0–359°, saturation and value 0–100.
public struct HSV: Hashable, Sendable, Codable {
    public var hue: Int
    public var saturation: Int
    public var value: Int

    public init(hue: Int, saturation: Int = 100, value: Int = 100) {
        self.hue = ((hue % 360) + 360) % 360
        self.saturation = min(max(saturation, 0), 100)
        self.value = min(max(value, 0), 100)
    }

    public static let off = HSV(hue: 0, saturation: 0, value: 0)
    public static let white = HSV(hue: 0, saturation: 0, value: 100)

    /// The 5-byte wire form: `H/2, S | (H&1)<<7, V, CT, W`.
    var tuple: [UInt8] {
        [UInt8(hue / 2), UInt8(saturation) | UInt8((hue & 1) << 7), UInt8(value), 0, 0]
    }

    init(tuple b: ArraySlice<UInt8>) {
        let b = Array(b)
        self.init(hue: Int(b[0]) * 2 + Int(b[1] >> 7), saturation: Int(b[1] & 0x7F), value: Int(b[2]))
    }
}

/// Transport framing for Zengge "IOTBT" controllers (frame version 0): an 8-byte header, no checksum.
///
/// `ctrl seq 80 00 lenHi lenLo (len+1) cmdId payload…`. Payloads too long for one write are split into
/// segments that share the sequence number.
public struct IOTBTFramer: Sendable {
    public static let commandID: UInt8 = 0x0A

    private var sequence: UInt8 = 0

    public init() {}

    /// Frames `payload` into one or more BLE writes of at most `maxWrite` bytes.
    public mutating func frames(_ payload: [UInt8], maxWrite: Int = 244) -> [[UInt8]] {
        sequence = sequence == 255 ? 1 : sequence + 1
        let limit = min(maxWrite, 255)
        let length = [UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)]
        if payload.count + 8 <= limit {
            return [[0x00, sequence, 0x80, 0x00] + length + [UInt8((payload.count + 1) & 0xFF), Self.commandID] + payload]
        }
        var out = [[0x40, sequence, 0x00, 0x00] + length + [UInt8(limit - 7), Self.commandID] + payload[..<(limit - 8)]]
        var offset = limit - 8, index: UInt16 = 1
        while offset < payload.count {
            let end = min(offset + limit - 5, payload.count)
            let marker = index | (end == payload.count ? 0x8000 : 0)
            out.append([0x40, sequence, UInt8(marker >> 8), UInt8(marker & 0xFF), UInt8(end - offset)] + payload[offset..<end])
            offset = end
            index += 1
        }
        return out
    }
}

/// Command payloads for product 0xC5 string lights. Each is passed to `IOTBTFramer.frames`.
public enum Command {
    public static let stateQuery: [UInt8] = [0xEA, 0x81, 0x8A, 0x8B, 0x59]

    public static func power(_ on: Bool) -> [UInt8] {
        [0xE0, 0x01, 0x00, on ? 0x23 : 0x24] + [UInt8](repeating: 0, count: 10)
    }

    /// Every bulb one colour.
    public static func solid(_ color: HSV) -> [UInt8] {
        [0xE0, 0x01, 0x00, 0xC1] + color.tuple + [0x00, 0x00, 0x14, 0x00, 0x00]
    }

    /// A static repeating pattern: bulbs take the palette colours in turn along the strand.
    public static func palette(_ colors: [HSV], brightness: Int = 100) -> [UInt8] {
        [0xEC, 0x07, 0x00, UInt8(min(max(brightness, 1), 100)), UInt8(colors.count)] + colors.flatMap(\.tuple)
    }

    /// A built-in animation drawn with `colors` over `background`. `speed` is 1–100.
    public static func scene(effect: UInt8, colors: [HSV], background: HSV = .off, speed: Int = 50,
                             brightness: Int = 100, direction: UInt8 = 0, option1: UInt8 = 0,
                             option2: UInt8 = 0) -> [UInt8] {
        [0xE1, 0x21, 0x00, UInt8(min(max(brightness, 1), 100)), effect, direction, option1, option2,
         UInt8(min(max(speed, 1), 100)), 0x00] + background.tuple + [UInt8(colors.count)] + colors.flatMap(\.tuple)
    }
}

/// The controller's reported state, from an `EA 81` reply or its advertisement.
public struct StrandState: Equatable, Sendable {
    public enum Mode: Equatable, Sendable {
        case solid, palette, scene(effect: UInt8), music(mode: UInt8), other(mode: UInt8, sub: UInt8)
    }

    public var isOn: Bool
    public var mode: Mode
    public var speed: Int
    public var color: HSV

    /// Parses the bytes from the power byte onward (offset 6 of an `EA 81` reply).
    init?(fromPower b: ArraySlice<UInt8>) {
        let b = Array(b)
        guard b.count >= 8, b[0] == 0x23 || b[0] == 0x24 else { return nil }
        isOn = b[0] == 0x23
        mode = switch (b[1], b[2]) {
        case (0x24, 0x14): .solid
        case (0x24, 0x01): .palette
        case (0x25, let effect): .scene(effect: effect)
        case (0x62, let music): .music(mode: music)
        case let (mode, sub): .other(mode: mode, sub: sub)
        }
        speed = Int(b[3])
        color = HSV(tuple: b[5..<8])
    }

    /// Parses a notification from FF02: an 8-byte header then JSON `{"code":0,"payload":"<hex>"}`.
    public init?(notification: Data) {
        guard notification.count > 8,
              let json = try? JSONSerialization.jsonObject(with: notification.dropFirst(8)) as? [String: Any],
              let hex = json["payload"] as? String else { return nil }
        let bytes = [UInt8](hex: hex)
        guard bytes.count >= 14, bytes[0] == 0xEA, bytes[1] == 0x81 else { return nil }
        self.init(fromPower: bytes[6...])
    }

    /// Parses advertised manufacturer data (company 0x5A02), which carries the state from its fourth byte.
    public init?(manufacturerData: Data) {
        guard manufacturerData.count >= 11 else { return nil }
        self.init(fromPower: [UInt8](manufacturerData)[3...])
    }
}

extension [UInt8] {
    /// Decodes a hex string; a trailing odd digit is ignored.
    public init(hex: String) {
        let digits = Array(hex.utf8)
        self = stride(from: 0, to: digits.count - 1, by: 2).compactMap {
            UInt8(String(decoding: digits[$0...($0 + 1)], as: UTF8.self), radix: 16)
        }
    }
}

extension StrandState {
    init(isOn: Bool, mode: Mode, speed: Int, color: HSV) {
        self.isOn = isOn
        self.mode = mode
        self.speed = speed
        self.color = color
    }
}
