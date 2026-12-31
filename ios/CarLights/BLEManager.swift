import CoreBluetooth
import CryptoKit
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
    static let otaUUID = CBUUID(string: "5E1B7C3A-2F4D-4E8B-9A61-0C7D3F2B8E14")
    static let logUUID = CBUUID(string: "C3E0F4A2-7B19-4D6E-8F35-2A9B1D0E6C47")

    enum Link: Equatable { case off, searching, connecting, connected }

    @Published private(set) var link: Link = .searching
    /// True once the board's scenes and control have been downloaded; edits
    /// are only possible (and only sent) while synced.
    @Published private(set) var synced = false
    @Published private(set) var status: CarStatus?
    @Published private(set) var firmwareInfo: String?
    /// The board's info couldn't be read even though the link works: iOS is
    /// using an outdated copy of the board's characteristics (from before a
    /// firmware update that moved them). Only re-pairing clears it.
    @Published private(set) var staleCharacteristics = false

    /// What decides when each routine is active (trigger, delays, enabled),
    /// per scene, as the board has it. The status's routine index only maps
    /// onto the app's cards while the app's list matches this.
    @Published private(set) var boardTimings: [[[UInt8]]] = []
    static func timing(_ wire: [UInt8]) -> [UInt8] { [wire[0], wire[1], wire[7], wire[8], wire[9], wire[10], wire[13]] }
    private func publishBoardTimings() {
        guard let d = boardDoc.map([UInt8].init), d.count >= 2 else { boardTimings = []; return }
        var out: [[[UInt8]]] = []
        var i = 2
        for _ in 0..<Int(d[1]) {
            guard i < d.count else { break }
            let k = Int(d[i]); i += 1
            var scene: [[UInt8]] = []
            for _ in 0..<k where i + 14 <= d.count {
                scene.append(Self.timing(Array(d[i..<i + 14])))
                i += 14
            }
            out.append(scene)
        }
        if out != boardTimings { boardTimings = out }
    }

    /// Why the app stopped trying to connect; nil while all is well.
    enum PairingProblem: Equatable {
        case failed     // wrong PIN, or pairing cancelled
        case forgotten  // the board no longer has this phone's key
    }
    @Published private(set) var pairingProblem: PairingProblem?

    // MARK: Bluetooth firmware update

    enum UpdateState: Equatable {
        case starting
        case sending(Double)  // fraction the board has confirmed writing
        case finishing        // board checking the image
        case restarting       // board restarting into it
        case done(String)     // board reconnected with this version
        case failed(String)
    }
    @Published private(set) var update: UpdateState?

    /// The firmware image built into the app by firmware/build.sh, if any.
    struct BundledFirmware { let version: String; let image: Data }
    static let bundledFirmware: BundledFirmware? = {
        guard let bin = Bundle.main.url(forResource: "carlights", withExtension: "bin"),
              let json = Bundle.main.url(forResource: "firmware", withExtension: "json"),
              let image = try? Data(contentsOf: bin), !image.isEmpty,
              let meta = try? JSONSerialization.jsonObject(with: Data(contentsOf: json)) as? [String: String],
              let version = meta["version"] else { return nil }
        return BundledFirmware(version: version, image: image)
    }()

    /// The board's firmware version, from its info string ("CarLights 0.6.0; ...").
    var boardVersion: String? {
        guard let info = firmwareInfo else { return nil }
        let head = info.split(separator: ";").first ?? ""
        return head.split(separator: " ").last.map(String.init)
    }
    /// Drive mode triggers need firmware 0.7.3; older boards reject them.
    var supportsDriveMode: Bool { isDemo || Self.version(boardVersion ?? "0", atLeast: "0.7.3") }
    static func version(_ v: String, atLeast min: String) -> Bool {
        let a = v.split(separator: ".").map { Int($0) ?? 0 }, b = min.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return true
    }

    /// The board can take updates over Bluetooth (it has the ota characteristic).
    /// Doesn't wait for the scenes: an update must still be possible when
    /// syncing them is what's broken.
    var canUpdateFirmware: Bool {
        link == .connected && otaChar != nil && boardVersion != nil && Self.bundledFirmware != nil && update == nil
    }

    private var otaImage = Data()
    private var otaSent = 0
    private var otaChunk = 180
    private var updating: Bool {
        switch update { case .starting, .sending, .finishing: return true; default: return false }
    }

    /// Called with what the board holds (after a download, or when the board
    /// reports a control change). Any of the values may be nil.
    var onBoardState: ((_ presets: [Preset]?, _ selected: Int?, _ autoMode: Bool?) -> Void)?

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var controlChar: CBCharacteristic?
    private var scenesChar: CBCharacteristic?
    private var otaChar: CBCharacteristic?  // firmware 0.6.0+
    private var logChar: CBCharacteristic?  // firmware 0.7.0+

    // MARK: Raw CAN log (see CANLogger)

    /// The board can stream raw CAN frames (firmware 0.7.0+).
    @Published private(set) var canLog = false
    /// Each log packet from the board, as it arrives.
    var onLogPacket: ((Data) -> Void)?
    /// The link dropped: the board stopped logging.
    var onLogLinkLost: (() -> Void)?

    func setLogging(_ on: Bool) {
        guard let per = peripheral, let lc = logChar, link == .connected else { return }
        per.writeValue(Data([on ? 1 : 0]), for: lc, type: .withResponse)
    }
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

    /// Fake board for simulator screenshots ("-demo").
    let isDemo: Bool

    init(demo: Bool = false) {
        isDemo = demo
        super.init()
        if demo {
            let args = ProcessInfo.processInfo.arguments
            if args.contains("-asleep") {
                link = .connecting
            } else if args.contains("-updating") {
                link = .connected
                synced = true
                status = .demo
                update = .sending(0.42)
            } else if args.contains("-pairfail") || args.contains("-unpaired") {
                link = .connecting
                pairingProblem = args.contains("-pairfail") ? .failed : .forgotten
            } else if args.contains("-loading") {
                link = .connected
            } else {
                link = .connected
                synced = true
                status = .demo
                canLog = true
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
        guard link == .connected, !writing, !downloading, !pingInFlight, !updating, let per = peripheral, let sc = scenesChar else { return }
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

    /// Send the bundled firmware to the board. It writes it to its spare
    /// slot and only switches to it if the whole image checks out.
    func updateFirmware() {
        guard canUpdateFirmware, let fw = Self.bundledFirmware, let per = peripheral, let oc = otaChar else { return }
        otaImage = fw.image
        otaSent = 0
        otaChunk = min(240, per.maximumWriteValueLength(for: .withoutResponse)) - 5
        let n = UInt32(otaImage.count)
        let md5 = Insecure.MD5.hash(data: otaImage)
        var begin = Data([0x01, UInt8(n & 0xFF), UInt8(n >> 8 & 0xFF), UInt8(n >> 16 & 0xFF), UInt8(n >> 24)])
        begin.append(contentsOf: md5)
        update = .starting
        // A scene download still running would compete for the link; the
        // board's restart ends with a fresh sync anyway.
        downloading = false
        downloadWatchdog?.cancel()
        UIApplication.shared.isIdleTimerDisabled = true  // the screen locking would pause it
        per.writeValue(begin, for: oc, type: .withResponse)
    }

    /// Clear a finished or failed update from the screen.
    func dismissUpdate() {
        if !updating { update = nil }
    }

    /// Sends chunks while the link has room. iOS calls
    /// peripheralIsReady(toSendWriteWithoutResponse:) when there is more.
    private func pumpFirmware() {
        guard case .sending = update, let per = peripheral, let oc = otaChar else { return }
        while otaSent < otaImage.count && per.canSendWriteWithoutResponse {
            let n = min(otaChunk, otaImage.count - otaSent)
            let off = UInt32(otaSent)
            var chunk = Data([0x02, UInt8(off & 0xFF), UInt8(off >> 8 & 0xFF), UInt8(off >> 16 & 0xFF), UInt8(off >> 24)])
            chunk.append(otaImage.subdata(in: otaSent..<otaSent + n))
            per.writeValue(chunk, for: oc, type: .withoutResponse)
            otaSent += n
        }
        if otaSent == otaImage.count {
            update = .finishing
            per.writeValue(Data([0x03]), for: oc, type: .withResponse)
        }
    }

    private func handleOtaReply(_ v: Data) {
        let b = [UInt8](v)
        guard let op = b.first else { return }
        let rc = b.count > 1 ? b[1] : 0
        switch op {
        case 0x81:
            if rc == 0 { update = .sending(0); pumpFirmware() } else { failUpdate(rc) }
        case 0x82 where b.count >= 5:
            let written = Int(b[1]) | Int(b[2]) << 8 | Int(b[3]) << 16 | Int(b[4]) << 24
            if case .sending = update { update = .sending(Double(written) / Double(max(otaImage.count, 1))) }
        case 0x83:
            if rc == 0 { update = .restarting; UIApplication.shared.isIdleTimerDisabled = false } else { failUpdate(rc) }
        case 0x8F:
            failUpdate(rc)
        default:
            break
        }
    }

    private func failUpdate(_ rc: UInt8) {
        let why: String
        switch rc {
        case 2: why = "The firmware is too big for the board."
        case 3: why = "Writing to the board's flash failed."
        case 4: why = "The board rejected the image (checksum or format)."
        case 5: why = "The board couldn't start the update."
        default: why = "The transfer got out of step."
        }
        endUpdate(failed: why)
    }

    private func endUpdate(failed why: String) {
        update = .failed(why + " The board kept its current firmware.")
        otaImage = Data()
        UIApplication.shared.isIdleTimerDisabled = false
        if pending != nil { flushSync() }  // edits made during the update
        if !synced, link == .connected, scenesChar != nil { startDownload() }  // it was set aside for the update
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
        if updating { return }  // edits wait until the update is over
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
            publishBoardTimings()  // every write acknowledged: the board has this document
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
        armDownloadWatchdog()
    }

    // A chunk reply can be lost (the services changing under it, a dropped
    // notification). Without this the app would wait for it forever.
    private var downloadWatchdog: DispatchWorkItem?
    private var downloadRetries = 0
    private func armDownloadWatchdog() {
        downloadWatchdog?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.downloading, self.link == .connected, !self.updating else { return }
            self.downloadRetries += 1
            if self.downloadRetries <= 3 {
                self.startDownload()
            } else if let p = self.peripheral {
                self.central?.cancelPeripheralConnection(p)  // start over with a fresh connection
            }
        }
        downloadWatchdog = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    private func handleChunk(_ v: Data) {
        let b = [UInt8](v)
        guard downloading, b.count >= 5, b[0] == 0x11 else { return }
        let total = Int(b[1]) | Int(b[2]) << 8, off = Int(b[3]) | Int(b[4]) << 8
        guard off == download.count else { startDownload(); return }  // out of step: start over
        download.append(contentsOf: b[5...])
        if download.count < total {
            requestChunk(offset: download.count)
            armDownloadWatchdog()
            return
        }
        downloading = false
        downloadWatchdog?.cancel()
        downloadRetries = 0
        guard let presets = SceneDoc.decode(download) else { return }
        boardDoc = download
        publishBoardTimings()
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
        otaChar = nil
        logChar = nil
        canLog = false
        queue = []
        writing = false
        downloading = false
        downloadWatchdog?.cancel()
        downloadRetries = 0
        download = Data()
        boardDoc = nil
        boardControl = nil
        boardTimings = []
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
        onLogLinkLost?()
        if updating { endUpdate(failed: "The connection dropped.") }
        if forgetting {
            forgetting = false
            pairingProblem = .forgotten  // our key is gone on the board: don't reconnect with it
        }
        if let problem = Self.pairingProblem(from: error), pairingProblem == nil { pairingProblem = problem }
        if pairingProblem == nil { connect(p) }  // no reconnect loop against a refusing board
    }
}

extension BLEManager: CBPeripheralDelegate {
    func peripheralIsReady(toSendWriteWithoutResponse p: CBPeripheral) {
        pumpFirmware()
    }

    /// The board's services changed (new firmware): look them up again, or
    /// iOS keeps using its cached list and misses new characteristics.
    func peripheral(_ p: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        guard p == peripheral, invalidatedServices.contains(where: { $0.uuid == Self.serviceUUID }) else { return }
        // Everything in flight went to characteristics that no longer exist:
        // drop it and sync again from scratch once they're found again.
        onLogLinkLost?()
        resetLink()
        p.discoverServices([Self.serviceUUID])
    }

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard let svc = p.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
            central?.cancelPeripheralConnection(p)
            return
        }
        p.discoverCharacteristics([Self.controlUUID, Self.scenesUUID, Self.statusUUID, Self.infoUUID, Self.otaUUID, Self.logUUID], for: svc)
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
            case Self.otaUUID:
                otaChar = c
                p.setNotifyValue(true, for: c)
            case Self.logUUID:
                logChar = c
                p.setNotifyValue(true, for: c)
                canLog = true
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
        // A fresh subscription means a fresh characteristic: restart any download.
        if c.uuid == Self.scenesUUID, c.isNotifying, !synced { startDownload() }
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        if let problem = Self.pairingProblem(from: error) { return stopForPairing(problem, p) }
        if error != nil, c.uuid == Self.infoUUID { staleCharacteristics = true }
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
            staleCharacteristics = false
            // Back after an update's restart: report the version it now runs.
            // If the new firmware failed its trial, the bootloader went back.
            if update == .restarting, let v = boardVersion {
                if v == Self.bundledFirmware?.version {
                    update = .done(v)
                } else {
                    update = .failed("The new firmware didn't start, so the board went back to \(v).")
                }
            }
        case Self.otaUUID:
            handleOtaReply(data)
        case Self.logUUID:
            onLogPacket?(data)
        default:
            break
        }
    }

    func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
        if c.uuid == Self.logUUID { return }  // log start / stop: frames (or none) are the answer
        if c.uuid == Self.otaUUID {  // begin / finish; their outcome arrives as a notification
            if error != nil, updating { endUpdate(failed: "The board refused the update.") }
            return
        }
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
