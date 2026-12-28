import CoreBluetooth
import Foundation

/// Finds the CarLights board, keeps reconnecting, uploads the routine stack
/// and mode, and publishes the board's live car status.
final class BLEManager: NSObject, ObservableObject {
    static let serviceUUID = CBUUID(string: "A919C11D-90BB-4000-B145-6D0291ECD904")
    static let controlUUID = CBUUID(string: "77628690-0961-4C2B-8AB8-D1D1D256AE35")
    static let routinesUUID = CBUUID(string: "1D2C7693-ABFF-41EC-9D0E-06BDB6E7BA12")
    static let statusUUID = CBUUID(string: "8A2892EB-2905-4630-B61D-60323A45E787")
    static let infoUUID = CBUUID(string: "DB9D36D9-F57D-43C0-B5BD-8BFFECB8ECC5")

    enum Link: Equatable { case off, searching, connecting, connected }

    @Published private(set) var link: Link = .searching
    @Published private(set) var status: CarStatus?
    @Published private(set) var firmwareInfo: String?

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var controlChar: CBCharacteristic?
    private var routinesChar: CBCharacteristic?
    private let savedKey = "rememberedPeripheral.v2"

    private var desiredRoutines: [Action] = []
    private var desiredAuto = true
    private var writeQueue: [Data] = []
    private var writing = false
    private var pushAgain = false
    private var pushWork: DispatchWorkItem?

    init(demo: Bool = false) {
        super.init()
        if demo {
            let asleep = ProcessInfo.processInfo.arguments.contains("-asleep")
            link = asleep ? .connecting : .connected
            status = asleep ? nil : .demo
        } else {
            central = CBCentralManager(delegate: self, queue: .main)
        }
    }

    var isReady: Bool { controlChar != nil && routinesChar != nil }

    // MARK: - App → board

    func setRoutines(_ actions: [Action]) {
        desiredRoutines = actions
        pushWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.pushRoutines() }
        pushWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    func setMode(auto: Bool) {
        desiredAuto = auto
        if var s = status { s.autoMode = auto; status = s }  // reflect at once
        guard let p = peripheral, let c = controlChar else { return }
        p.writeValue(Data([auto ? 1 : 0]), for: c, type: .withResponse)
    }

    func forgetDevice() {
        UserDefaults.standard.removeObject(forKey: savedKey)
        let old = peripheral
        resetLink()
        peripheral = nil
        if let old { central?.cancelPeripheralConnection(old) }
        startConnecting()
    }

    private func pushRoutines() {
        guard isReady else { return }
        if writing {
            pushAgain = true
            return
        }
        var q = [Data([0x01, UInt8(desiredRoutines.count)])]
        for (i, a) in desiredRoutines.enumerated() { q.append(Data([0x02, UInt8(i)] + a.wire)) }
        q.append(Data([0x03]))
        writeQueue = q
        writing = true
        writeNext()
    }

    private func writeNext() {
        guard let p = peripheral, let c = routinesChar else { return }
        if writeQueue.isEmpty {
            writing = false
            if pushAgain {
                pushAgain = false
                pushRoutines()
            }
            return
        }
        p.writeValue(writeQueue.removeFirst(), for: c, type: .withResponse)
    }

    // MARK: - Connection

    private func startConnecting() {
        guard let central, central.state == .poweredOn else { return }
        if let idString = UserDefaults.standard.string(forKey: savedKey), let id = UUID(uuidString: idString),
           let p = central.retrievePeripherals(withIdentifiers: [id]).first {
            connect(p)
        } else {
            link = .searching
            central.scanForPeripherals(withServices: [Self.serviceUUID])
        }
    }

    private func connect(_ p: CBPeripheral) {
        peripheral = p
        p.delegate = self
        link = .connecting
        central?.connect(p)  // pending connect: completes whenever the board shows up
    }

    private func resetLink() {
        controlChar = nil
        routinesChar = nil
        writeQueue = []
        writing = false
        pushAgain = false
        status = nil
    }
}

extension BLEManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            startConnecting()
        } else {
            resetLink()
            link = .off
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover p: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard peripheral == nil else { return }
        central.stopScan()
        connect(p)
    }

    func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        guard p == peripheral else { return }
        UserDefaults.standard.set(p.identifier.uuidString, forKey: savedKey)
        p.discoverServices([Self.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        guard p == peripheral else { return }
        resetLink()
        connect(p)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        guard p == peripheral else { return }
        resetLink()
        connect(p)
    }
}

extension BLEManager: CBPeripheralDelegate {
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard let svc = p.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
            central?.cancelPeripheralConnection(p)  // old firmware: no v2 service
            return
        }
        p.discoverCharacteristics([Self.controlUUID, Self.routinesUUID, Self.statusUUID, Self.infoUUID], for: svc)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        for c in service.characteristics ?? [] {
            switch c.uuid {
            case Self.controlUUID: controlChar = c
            case Self.routinesUUID: routinesChar = c
            case Self.statusUUID:
                p.setNotifyValue(true, for: c)
                p.readValue(for: c)
            case Self.infoUUID: p.readValue(for: c)
            default: break
            }
        }
        guard isReady else { return }
        link = .connected
        // The app is the source of truth: push the mode and the current stack.
        setMode(auto: desiredAuto)
        pushRoutines()
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        guard error == nil, let data = c.value else { return }
        switch c.uuid {
        case Self.statusUUID:
            if let s = CarStatus(data: data) { status = s }
        case Self.infoUUID:
            firmwareInfo = String(data: data, encoding: .utf8)
        default:
            break
        }
    }

    func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
        guard c.uuid == Self.routinesUUID else { return }
        if error != nil {
            writeQueue = []  // board rejected a message: start the upload over
            writing = false
            pushRoutines()
            return
        }
        writeNext()
    }
}
