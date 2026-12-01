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

    let peripheral: CBPeripheral
    var writeCharacteristic: CBCharacteristic?
    var framer = IOTBTFramer()
    /// Command payloads written to the link so far, for measuring how fast it accepts them.
    public internal(set) var writeCount = 0
    /// Newest payload waiting for the link to accept another write; older unsent payloads are dropped.
    var pending: [UInt8]?

    init(peripheral: CBPeripheral, name: String) {
        id = peripheral.identifier
        self.name = name
        self.peripheral = peripheral
    }
}

/// Finds every "IOTBT…" controller in range, keeps them connected, and sends them commands.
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

    @ObservationIgnored private var central: CBCentralManager!

    public override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    public var connected: [Strand] { strands.filter(\.isConnected) }

    /// Sends a command payload, framing it for the link. If the link is busy only the newest payload is kept.
    public func send(_ payload: [UInt8], to strand: Strand) {
        guard strand.isConnected, strand.writeCharacteristic != nil else { return }
        if strand.peripheral.canSendWriteWithoutResponse {
            write(payload, to: strand)
        } else {
            strand.pending = payload
        }
    }

    public func refreshState(of strand: Strand) {
        send(Command.stateQuery, to: strand)
    }

    private func write(_ payload: [UInt8], to strand: Strand) {
        guard let characteristic = strand.writeCharacteristic else { return }
        strand.writeCount += 1
        let limit = strand.peripheral.maximumWriteValueLength(for: .withoutResponse)
        for frame in strand.framer.frames(payload, maxWrite: limit) {
            strand.peripheral.writeValue(Data(frame), for: characteristic, type: .withoutResponse)
        }
    }

    @discardableResult
    private func adopt(_ peripheral: CBPeripheral, name: String) -> Strand {
        let strand = Strand(peripheral: peripheral, name: name)
        strands.append(strand)
        strands.sort { $0.name < $1.name }
        peripheral.delegate = self
        central.connect(peripheral)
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
