@preconcurrency import CoreBluetooth
import Foundation
import Observation

/// One light strand's controller.
@MainActor @Observable
public final class Strand: Identifiable {
    public nonisolated let id: UUID
    public let name: String
    public internal(set) var rssi = 0
    public internal(set) var isConnected = false
    /// Last state the controller reported, from a reply or its advertisement.
    public internal(set) var state: StrandState?

    /// Nil for a strand reached through the bridge.
    let peripheral: CBPeripheral?
    var writeCharacteristic: CBCharacteristic?
    var framer = IOTBTFramer()
    /// Command payloads written to the link so far, for measuring how fast it accepts them.
    public internal(set) var writeCount = 0
    /// Newest payload waiting for the link to accept another write; older unsent payloads are dropped.
    var pending: [UInt8]?

    public var isViaBridge: Bool { peripheral == nil }

    init(peripheral: CBPeripheral, name: String) {
        id = peripheral.identifier
        self.name = name
        self.peripheral = peripheral
    }

    /// A strand the bridge holds. Its identifier is derived from the name so it is the same on every launch.
    init(bridgeName name: String) {
        var bytes = [UInt8](repeating: 0, count: 16)
        for (index, byte) in name.utf8.enumerated() { bytes[index % 16] = bytes[index % 16] &* 31 &+ byte }
        id = NSUUID(uuidBytes: bytes) as UUID
        self.name = name
        peripheral = nil
    }
}

/// How the app reaches the strands. Each strand accepts one Bluetooth central, so while the bridge is
/// running it holds them and direct Bluetooth finds nothing.
public enum Connection: Equatable, Sendable {
    case bluetooth
    case bridge(host: String)

    public static let defaultHost = "lumitree.local"

    /// The choice kept in user defaults; the bridge at `defaultHost` until one is saved.
    public static var saved: Connection {
        get {
            let defaults = UserDefaults.standard
            if defaults.string(forKey: "connection") == "bluetooth" { return .bluetooth }
            return .bridge(host: defaults.string(forKey: "bridgeHost") ?? defaultHost)
        }
        set {
            let defaults = UserDefaults.standard
            switch newValue {
            case .bluetooth: defaults.set("bluetooth", forKey: "connection")
            case .bridge(let host):
                defaults.set("bridge", forKey: "connection")
                defaults.set(host, forKey: "bridgeHost")
            }
        }
    }
}

/// Keeps the strands reachable and sends them commands, either directly over Bluetooth (finding every
/// "IOTBT…" controller in range) or through the Lumitree bridge on the local network.
///
/// Everything runs on the main actor; CoreBluetooth delivers its callbacks on the main queue.
@MainActor @Observable
public final class StrandHub: NSObject {
    public static let namePrefix = "IOTBT"
    static let serviceUUID = CBUUID(string: "FFFF")
    static let writeUUID = CBUUID(string: "FF01")
    static let notifyUUID = CBUUID(string: "FF02")

    /// Strands in name order, so their order is the same on every launch.
    public private(set) var strands: [Strand] = []
    public private(set) var bluetoothState: CBManagerState = .unknown

    public let connection: Connection
    /// Whether the bridge is answering. Always false over Bluetooth.
    public private(set) var isBridgeConnected = false

    @ObservationIgnored private var central: CBCentralManager?
    @ObservationIgnored private var socket: URLSessionWebSocketTask?
    @ObservationIgnored private var bridgeTask: Task<Void, Never>?

    public init(connection: Connection = .saved) {
        self.connection = connection
        super.init()
        switch connection {
        case .bluetooth:
            central = CBCentralManager(delegate: self, queue: .main)
        case .bridge(let host):
            bridgeTask = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    await self.bridgeSession(host: host)
                    try? await Task.sleep(for: .seconds(2))
                }
            }
        }
    }

    /// Lets go of the strands, so another hub (or the bridge) can take them.
    public func close() {
        bridgeTask?.cancel()
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        isBridgeConnected = false
        if let central {
            central.stopScan()
            strands.compactMap(\.peripheral).forEach(central.cancelPeripheralConnection)
            central.delegate = nil
        }
        strands.forEach { $0.isConnected = false }
    }

    public var connected: [Strand] { strands.filter(\.isConnected) }

    /// Sends a command payload, framing it for the link. If the link is busy only the newest payload is kept.
    public func send(_ payload: [UInt8], to strand: Strand) {
        guard strand.isConnected else { return }
        guard let peripheral = strand.peripheral else {
            strand.writeCount += 1
            let hex = payload.map { String(format: "%02x", $0) }.joined()
            socket?.send(.string(#"{"strand":"\#(strand.name)","payload":"\#(hex)"}"#)) { _ in }
            return
        }
        guard strand.writeCharacteristic != nil else { return }
        if peripheral.canSendWriteWithoutResponse {
            write(payload, to: strand)
        } else {
            strand.pending = payload
        }
    }

    /// Asks the controller for its state. The bridge reads state back by itself, so this is a no-op there.
    public func refreshState(of strand: Strand) {
        if !strand.isViaBridge { send(Command.stateQuery, to: strand) }
    }

    private func write(_ payload: [UInt8], to strand: Strand) {
        guard let peripheral = strand.peripheral, let characteristic = strand.writeCharacteristic else { return }
        strand.writeCount += 1
        let limit = peripheral.maximumWriteValueLength(for: .withoutResponse)
        for frame in strand.framer.frames(payload, maxWrite: limit) {
            peripheral.writeValue(Data(frame), for: characteristic, type: .withoutResponse)
        }
    }

    // MARK: Bridge

    /// What the bridge pushes over its WebSocket whenever a strand's connection or state changes.
    private struct Snapshot: Decodable {
        struct Entry: Decodable {
            let name: String
            let connected: Bool
            /// The controller's state bytes from the power byte onward, as hex.
            let raw: String?
        }
        let strands: [Entry]
    }

    /// One WebSocket connection to the bridge, from opening it until it drops.
    private func bridgeSession(host: String) async {
        let authority = host.contains(":") ? host : "\(host):8080"
        guard let url = URL(string: "ws://\(authority)/api/socket") else { return }
        let task = URLSession.shared.webSocketTask(with: url)
        socket = task
        task.resume()
        do {
            while true {
                let message = try await task.receive()
                isBridgeConnected = true
                if case .string(let text) = message, let snapshot = try? JSONDecoder().decode(Snapshot.self, from: Data(text.utf8)) {
                    apply(snapshot)
                }
            }
        } catch {
            // The bridge is unreachable or went away; the caller tries again shortly.
        }
        task.cancel(with: .goingAway, reason: nil)
        if socket === task { socket = nil }
        isBridgeConnected = false
        strands.forEach { $0.isConnected = false }
    }

    private func apply(_ snapshot: Snapshot) {
        for entry in snapshot.strands {
            let strand = strands.first { $0.name == entry.name } ?? {
                let strand = Strand(bridgeName: entry.name)
                strands.append(strand)
                strands.sort { $0.name < $1.name }
                return strand
            }()
            strand.isConnected = entry.connected
            if let raw = entry.raw, let state = StrandState(fromPower: [UInt8](hex: raw)[...]) { strand.state = state }
        }
    }

    // MARK: Bluetooth

    @discardableResult
    private func adopt(_ peripheral: CBPeripheral, name: String) -> Strand {
        let strand = Strand(peripheral: peripheral, name: name)
        strands.append(strand)
        strands.sort { $0.name < $1.name }
        peripheral.delegate = self
        central?.connect(peripheral)
        return strand
    }

    private func strand(for peripheral: CBPeripheral) -> Strand? {
        strands.first { $0.id == peripheral.identifier }
    }
}

extension StrandHub: @preconcurrency CBCentralManagerDelegate {
    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        bluetoothState = central.state
        if central.state == .poweredOn {
            // A strand another app on this Mac is connected to has stopped advertising, so ask for those directly.
            for peripheral in central.retrieveConnectedPeripherals(withServices: [Self.serviceUUID]) {
                if let name = peripheral.name, name.hasPrefix(Self.namePrefix) { adopt(peripheral, name: name) }
            }
            central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        } else {
            strands.forEach { $0.isConnected = false }
        }
    }

    public func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                               advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name ?? ""
        guard name.hasPrefix(Self.namePrefix) else { return }
        let strand = strand(for: peripheral) ?? adopt(peripheral, name: name)
        strand.rssi = RSSI.intValue
        if !strand.isConnected, let data = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data,
           let state = StrandState(manufacturerData: data) {
            strand.state = state
        }
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices(nil)
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        central.connect(peripheral)
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                               error: Error?) {
        guard let strand = strand(for: peripheral) else { return }
        strand.isConnected = false
        strand.writeCharacteristic = nil
        strand.pending = nil
        // A pending connect never times out, so the strand rejoins whenever it comes back into range.
        central.connect(peripheral)
    }
}

extension StrandHub: @preconcurrency CBPeripheralDelegate {
    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        peripheral.services?.forEach { peripheral.discoverCharacteristics([Self.writeUUID, Self.notifyUUID], for: $0) }
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let strand = strand(for: peripheral) else { return }
        for characteristic in service.characteristics ?? [] {
            if characteristic.uuid == Self.notifyUUID { peripheral.setNotifyValue(true, for: characteristic) }
            if characteristic.uuid == Self.writeUUID {
                strand.writeCharacteristic = characteristic
                strand.isConnected = true
                refreshState(of: strand)
            }
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let value = characteristic.value, let state = StrandState(notification: value) else { return }
        strand(for: peripheral)?.state = state
    }

    public func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard let strand = strand(for: peripheral), let payload = strand.pending else { return }
        strand.pending = nil
        write(payload, to: strand)
    }
}
