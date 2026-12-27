import CoreBluetooth
import Foundation

/// Finds the CarLights board, keeps reconnecting to it, and streams state
/// changes to it (coalesced to at most 30 writes per second).
final class BLEManager: NSObject, ObservableObject {
    static let serviceUUID = CBUUID(string: "384FE3C3-6530-4631-9B6E-E4C9C087B2F2")
    static let stateUUID = CBUUID(string: "69D3FFFC-838F-48BE-86BC-C4F57791C058")
    static let infoUUID = CBUUID(string: "DB9D36D9-F57D-43C0-B5BD-8BFFECB8ECC5")

    enum Status: Equatable {
        case unsupported, unauthorized, poweredOff
        case searching
        case waiting(String)    // remembered board, not in range yet
        case connecting(String)
        case connected(String)
    }

    @Published private(set) var status: Status = .searching
    @Published private(set) var firmwareInfo: String?
    /// True once the board's current state has been read, so the UI never
    /// overwrites it with the app's defaults.
    @Published private(set) var isReady = false
    @Published var light = LightState() {
        didSet { if !applyingRemote && light != oldValue { queueSend() } }
    }

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var stateChar: CBCharacteristic?
    private var applyingRemote = false
    private var lastSend = Date.distantPast
    private var sendScheduled = false
    private var sendWhenReady = false
    private let minInterval: TimeInterval = 1.0 / 30.0
    private let savedKey = "rememberedPeripheral"

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    var hasRememberedDevice: Bool { UserDefaults.standard.string(forKey: savedKey) != nil }

    /// Drop the remembered board and look for any CarLights board.
    func forgetDevice() {
        UserDefaults.standard.removeObject(forKey: savedKey)
        let old = peripheral
        resetLink()
        peripheral = nil
        if let old { central.cancelPeripheralConnection(old) }
        startConnecting()
    }

    // MARK: - Connection

    private func startConnecting() {
        guard central.state == .poweredOn else { return }
        if let idString = UserDefaults.standard.string(forKey: savedKey),
           let id = UUID(uuidString: idString),
           let p = central.retrievePeripherals(withIdentifiers: [id]).first {
            // A pending connect never times out: iOS connects as soon as the
            // board shows up (for example when the car powers it).
            connect(p, waiting: true)
        } else {
            status = .searching
            central.scanForPeripherals(withServices: [Self.serviceUUID])
        }
    }

    private func connect(_ p: CBPeripheral, waiting: Bool) {
        peripheral = p
        p.delegate = self
        status = waiting ? .waiting(p.name ?? "CarLights") : .connecting(p.name ?? "CarLights")
        central.connect(p)
    }

    private func resetLink() {
        stateChar = nil
        isReady = false
        sendScheduled = false
        sendWhenReady = false
    }

    // MARK: - Sending

    private func queueSend() {
        guard isReady else { return }
        let elapsed = Date().timeIntervalSince(lastSend)
        if elapsed >= minInterval {
            flush()
        } else if !sendScheduled {
            sendScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + (minInterval - elapsed)) { [weak self] in
                guard let self, self.sendScheduled else { return }
                self.sendScheduled = false
                self.flush()
            }
        }
    }

    private func flush() {
        guard let p = peripheral, let c = stateChar, isReady else { return }
        if p.canSendWriteWithoutResponse {
            p.writeValue(light.data, for: c, type: .withoutResponse)
            lastSend = Date()
        } else {
            sendWhenReady = true
        }
    }

    private func applyRemote(_ s: LightState) {
        applyingRemote = true
        light = s
        applyingRemote = false
    }
}

extension BLEManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            startConnecting()
        case .unauthorized:
            resetLink(); status = .unauthorized
        case .unsupported:
            resetLink(); status = .unsupported
        default:
            resetLink(); status = .poweredOff
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover p: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard peripheral == nil else { return }
        central.stopScan()
        connect(p, waiting: false)
    }

    func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        guard p == peripheral else { return }
        UserDefaults.standard.set(p.identifier.uuidString, forKey: savedKey)
        status = .connecting(p.name ?? "CarLights")
        p.discoverServices([Self.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        guard p == peripheral else { return }
        resetLink()
        connect(p, waiting: true)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        guard p == peripheral else { return }  // nil after forgetDevice()
        resetLink()
        connect(p, waiting: true)  // reconnect whenever it comes back
    }
}

extension BLEManager: CBPeripheralDelegate {
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard let svc = p.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
            central.cancelPeripheralConnection(p)
            return
        }
        p.discoverCharacteristics([Self.stateUUID, Self.infoUUID], for: svc)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        for c in service.characteristics ?? [] {
            switch c.uuid {
            case Self.stateUUID:
                stateChar = c
                p.setNotifyValue(true, for: c)
                p.readValue(for: c)
            case Self.infoUUID:
                p.readValue(for: c)
            default:
                break
            }
        }
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        guard error == nil, let data = c.value else { return }
        switch c.uuid {
        case Self.stateUUID:
            if let s = LightState(data: data) {
                applyRemote(s)
                if !isReady {
                    isReady = true
                    status = .connected(p.name ?? "CarLights")
                }
            }
        case Self.infoUUID:
            firmwareInfo = String(data: data, encoding: .utf8)
        default:
            break
        }
    }

    func peripheralIsReady(toSendWriteWithoutResponse p: CBPeripheral) {
        if sendWhenReady {
            sendWhenReady = false
            flush()
        }
    }
}
