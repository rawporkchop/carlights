import CoreBluetooth
import Foundation
import UIKit

/// Talks to the CarLights board. The board is the source of truth: on every
/// connect the app downloads all scenes, the active scene and the mode, and
/// afterwards uploads only real changes made in the app.
final class BLEManager: NSObject, ObservableObject {
    static let serviceUUID = CBUUID(string: "A919C11D-90BB-4000-B145-6D0291ECD904")
    static let controlUUID = CBUUID(string: "77628690-0961-4C2B-8AB8-D1D1D256AE35")
    static let scenesUUID = CBUUID(string: "B5A65667-B8ED-487C-ACD6-4317007FF3F6")
    static let statusUUID = CBUUID(string: "8A2892EB-2905-4630-B61D-60323A45E787")
    static let infoUUID = CBUUID(string: "DB9D36D9-F57D-43C0-B5BD-8BFFECB8ECC5")

    enum Link: Equatable { case off, searching, connecting, connected }

    @Published private(set) var link: Link = .searching
    /// True once the board's scenes and control have been downloaded; edits
    /// are only possible (and only sent) while synced.
    @Published private(set) var synced = false
    @Published private(set) var status: CarStatus?
    @Published private(set) var firmwareInfo: String?

    /// Why the app stopped trying to connect; nil while all is well.
    enum PairingProblem: Equatable {
        case failed     // wrong PIN, or pairing cancelled
        case forgotten  // the board no longer has this phone's key
    }
    @Published private(set) var pairingProblem: PairingProblem?

    /// Called with what the board holds (after a download, or when the board
    /// reports a control change). Any of the values may be nil.
    var onBoardState: ((_ presets: [Preset]?, _ selected: Int?, _ autoMode: Bool?) -> Void)?

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var controlChar: CBCharacteristic?
    private var scenesChar: CBCharacteristic?
    private let savedKey = "rememberedPeripheral.v2"

    // What the board holds, as last confirmed.
    private var boardDoc: Data?
    private var boardControl: [UInt8]?
    private var gotControl = false
    // Download in progress.
    private var download = Data()
    private var downloading = false
    // Upload queue: (characteristic, value) written one at a time with response.
    private var queue: [(CBCharacteristic, Data)] = []
    private var writing = false
    private var pending: (doc: Data, control: [UInt8])?
    private var syncWork: DispatchWorkItem?
    // Keepalive: the board sleeps 10 s after the last write, so while the app
    // is open in the foreground it pings every 4 s. In the background it
    // stops, and the board is free to sleep (and disconnects first).
    private var keepalive: Timer?
    private var pingInFlight = false

    init(demo: Bool = false) {
        super.init()
        if demo {
            let args = ProcessInfo.processInfo.arguments
            if args.contains("-asleep") {
                link = .connecting
            } else if args.contains("-pairfail") || args.contains("-unpaired") {
                link = .connecting
                pairingProblem = args.contains("-pairfail") ? .failed : .forgotten
            } else if args.contains("-loading") {
                link = .connected
            } else {
                link = .connected
                synced = true
                status = .demo
            }
        } else {
            central = CBCentralManager(delegate: self, queue: .main)
            let nc = NotificationCenter.default
            nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.startKeepalive()
            }
            nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.keepalive?.invalidate()
                self?.keepalive = nil
            }
        }
    }

    private func startKeepalive() {
        keepalive?.invalidate()
        keepalive = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in self?.ping() }
    }

    private func ping() {
        guard link == .connected, !writing, !downloading, !pingInFlight, let per = peripheral, let sc = scenesChar else { return }
        pingInFlight = true
        per.writeValue(Data([0x20]), for: sc, type: .withResponse)
    }

    // MARK: - App → board

    /// Call on every edit; uploads 0.3 s after the last one, only what differs.
    func sync(presets: [Preset], selected: Int, autoMode: Bool) {
        pending = (SceneDoc.encode(presets), [autoMode ? 1 : 0, UInt8(selected)])
        syncWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.flushSync() }
        syncWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    /// How long the board stays awake after the car goes quiet. The board
    /// clamps it to 10 s...5 min and reports what it uses in its status.
    func setSleep(seconds: Int) {
        guard synced, let sc = scenesChar else { return }
        let s = UInt16(clamping: seconds)
        queue.append((sc, Data([0x30, UInt8(s & 0xFF), UInt8(s >> 8)])))
        if !writing && !pingInFlight { writeNext() }
    }

    /// Try again after a pairing problem (a new PIN prompt, or after the
    /// board was forgotten in Settings › Bluetooth).
    func retryPairing() {
        pairingProblem = nil
        // Start from scratch: a leftover peripheral would also make a scan
        // ignore the board (didDiscover only connects when there is none).
        if let p = peripheral { central?.cancelPeripheralConnection(p) }
        peripheral = nil
        startConnecting()
    }

    /// Make the board forget every paired phone, this one included. iOS keeps
    /// its own copy of the key, which only Settings › Bluetooth can remove.
    func forgetAllPhones() {
        guard synced, let sc = scenesChar else { return }
        queue.append((sc, Data([0x31])))
        if !writing && !pingInFlight { writeNext() }
        // Lock editing now; the banner shows once the board drops the link,
        // so the screen never says "connected" and "not paired" at once.
        synced = false
        forgetting = true
    }
    private var forgetting = false

    /// Stop connecting and say why.
    private func stopForPairing(_ problem: PairingProblem, _ p: CBPeripheral) {
        if pairingProblem == nil { pairingProblem = problem }
        central?.cancelPeripheralConnection(p)
    }

    private static func pairingProblem(from error: Error?) -> PairingProblem? {
        if let e = error as? CBError {
            switch e.code {
            case .peerRemovedPairingInformation: return .forgotten
            case .encryptionTimedOut: return .failed
            default: return nil
            }
        }
        if let e = error as? CBATTError, e.code == .insufficientAuthentication || e.code == .insufficientEncryption {
            return .failed
        }
        return nil
    }

    private func flushSync() {
        guard synced, let p = pending, let sc = scenesChar, let cc = controlChar, let per = peripheral else { return }
        if writing || pingInFlight { return }  // re-run when the write in flight completes
        pending = nil
        if p.doc != boardDoc {
            let chunk = min(180, per.maximumWriteValueLength(for: .withoutResponse)) - 3
            var q: [(CBCharacteristic, Data)] = [(sc, Data([0x01, UInt8(p.doc.count & 0xFF), UInt8(p.doc.count >> 8)]))]
            var off = 0
            while off < p.doc.count {
                let n = min(chunk, p.doc.count - off)
                q.append((sc, Data([0x02, UInt8(off & 0xFF), UInt8(off >> 8)]) + p.doc.subdata(in: off..<off + n)))
                off += n
            }
            q.append((sc, Data([0x03])))
            queue += q
            boardDoc = p.doc
        }
        if p.control != boardControl {
            queue.append((cc, Data(p.control)))
            boardControl = p.control
        }
        writeNext()
    }

    private func writeNext() {
        guard let per = peripheral else { return }
        if queue.isEmpty {
            writing = false
            if pending != nil { flushSync() }
            return
        }
        writing = true
        let (c, v) = queue.removeFirst()
        per.writeValue(v, for: c, type: .withResponse)
    }

    // MARK: - Board → app

    private func requestChunk(offset: Int) {
        guard let per = peripheral, let sc = scenesChar else { return }
        let max = UInt8(min(180, per.maximumWriteValueLength(for: .withoutResponse)))
        per.writeValue(Data([0x10, UInt8(offset & 0xFF), UInt8(offset >> 8), max]), for: sc, type: .withResponse)
    }

    private func startDownload() {
        download = Data()
        downloading = true
        requestChunk(offset: 0)
    }

    private func handleChunk(_ v: Data) {
        let b = [UInt8](v)
        guard downloading, b.count >= 5, b[0] == 0x11 else { return }
        let total = Int(b[1]) | Int(b[2]) << 8, off = Int(b[3]) | Int(b[4]) << 8
        guard off == download.count else { startDownload(); return }  // out of step: start over
        download.append(contentsOf: b[5...])
        if download.count < total {
            requestChunk(offset: download.count)
            return
        }
        downloading = false
        guard let presets = SceneDoc.decode(download) else { return }
        boardDoc = download
        onBoardState?(presets, nil, nil)
        finishSyncIfReady()
    }

    private func handleControl(_ v: Data) {
        let b = [UInt8](v)
        guard b.count == 2 else { return }
        boardControl = b
        gotControl = true
        onBoardState?(nil, Int(b[1]), b[0] == 1)
        finishSyncIfReady()
    }

    private func finishSyncIfReady() {
        guard !synced, gotControl, boardDoc != nil, !downloading else { return }
        // Apply the board's scene selection only after its scenes are in.
        if let c = boardControl { onBoardState?(nil, Int(c[1]), c[0] == 1) }
        pending = nil
        synced = true
    }

    // MARK: - Connection

    private func startConnecting() {
        guard let central, central.state == .poweredOn, pairingProblem == nil else { return }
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
        if link != .connected { link = .connecting }
        central?.connect(p)  // pending connect: completes whenever the board shows up
    }

    private func resetLink() {
        pingInFlight = false
        controlChar = nil
        scenesChar = nil
        queue = []
        writing = false
        downloading = false
        download = Data()
        boardDoc = nil
        boardControl = nil
        gotControl = false
        synced = false
        status = nil
        link = .connecting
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
        if let problem = Self.pairingProblem(from: error), pairingProblem == nil { pairingProblem = problem }
        if pairingProblem == nil { connect(p) }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        guard p == peripheral else { return }
        resetLink()
        if forgetting {
            forgetting = false
            pairingProblem = .forgotten  // our key is gone on the board: don't reconnect with it
        }
        if let problem = Self.pairingProblem(from: error), pairingProblem == nil { pairingProblem = problem }
        if pairingProblem == nil { connect(p) }  // no reconnect loop against a refusing board
    }
}

extension BLEManager: CBPeripheralDelegate {
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard let svc = p.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
            central?.cancelPeripheralConnection(p)
            return
        }
        p.discoverCharacteristics([Self.controlUUID, Self.scenesUUID, Self.statusUUID, Self.infoUUID], for: svc)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        for c in service.characteristics ?? [] {
            switch c.uuid {
            case Self.controlUUID:
                controlChar = c
                p.setNotifyValue(true, for: c)
                p.readValue(for: c)
            case Self.scenesUUID:
                scenesChar = c
                p.setNotifyValue(true, for: c)
            case Self.statusUUID:
                p.setNotifyValue(true, for: c)
                p.readValue(for: c)
            case Self.infoUUID:
                p.readValue(for: c)
            default:
                break
            }
        }
        guard controlChar != nil, scenesChar != nil else {
            central?.cancelPeripheralConnection(p)  // firmware without scenes
            return
        }
        link = .connected
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        // Ask for the scenes once their notifications (the replies) are on.
        if c.uuid == Self.scenesUUID, c.isNotifying, !synced, !downloading { startDownload() }
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        if let problem = Self.pairingProblem(from: error) { return stopForPairing(problem, p) }
        guard error == nil, let data = c.value else { return }
        switch c.uuid {
        case Self.statusUUID:
            // Only publish real changes: every publish refreshes the whole UI.
            if let s = CarStatus(data: data), s != status { status = s }
        case Self.controlUUID:
            handleControl(data)
        case Self.scenesUUID:
            handleChunk(data)
        case Self.infoUUID:
            firmwareInfo = String(data: data, encoding: .utf8)
        default:
            break
        }
    }

    func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
        if pingInFlight {
            // Pings only go out with nothing else in flight, so this is its reply.
            pingInFlight = false
            if pending != nil { flushSync() } else if !queue.isEmpty && !writing { writeNext() }
            return
        }
        if downloading { return }  // download requests: the reply arrives as a notification
        if error != nil {
            // The board refused part of an upload: resync from the board.
            queue = []
            writing = false
            synced = false
            boardDoc = nil
            startDownload()
            return
        }
        writeNext()
    }
}
