// ble_roundtrip.swift - checks a CarLights board's Bluetooth scenes protocol
// from a Mac, end to end, and leaves the board exactly as it found it.
//
//   1. Downloads the board's scene document and control (mode, active scene).
//   2. Uploads a two-scene test document in chunks, then selects scene 2.
//   3. Downloads again and checks it matches the upload byte for byte, and
//      that the control reads back as scene 2.
//   4. Restores the original document and control, and checks that too.
//
// The test scenes are live for about a second: if a door is open the lights
// may flash red or blue. Run it on the bench.
//
// Only one phone or computer can be connected to the board at a time:
// close the CarLights app on your phone first (or turn off its Bluetooth).
// Plug the board into the Mac's USB so it can't fall asleep mid-test.
//
// Usage:  swiftc -O tools/ble_roundtrip.swift -o /tmp/ble_roundtrip && /tmp/ble_roundtrip
// Exit code 0 = pass, 1 = fail or timeout. macOS asks for Bluetooth permission
// for your terminal the first time.

import CoreBluetooth
import Foundation

let serviceUUID = CBUUID(string: "A919C11D-90BB-4000-B145-6D0291ECD904")
let controlUUID = CBUUID(string: "77628690-0961-4C2B-8AB8-D1D1D256AE35")
let scenesUUID = CBUUID(string: "B5A65667-B8ED-487C-ACD6-4317007FF3F6")

/// One 14-byte routine: source, state, RGBW, brightness, in/out/fade ms, enabled.
func routine(_ src: UInt8, _ st: UInt8, _ rgbw: [UInt8], _ bri: UInt8) -> [UInt8] {
    [src, st] + rgbw + [bri, 0, 0, 0xE8, 0x03, 0x2C, 0x01, 1]
}
// Scene 1: driver door open -> red.  Scene 2: engine running -> blue, else dim green.
let testDoc = Data([1, 2, 1] + routine(2, 0, [255, 0, 0, 0], 255)
                   + [2] + routine(6, 3, [0, 0, 255, 0], 200) + routine(0, 0, [0, 255, 0, 0], 60))

func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined(separator: " ") }

final class RoundTrip: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private var central: CBCentralManager!
    private var board: CBPeripheral?
    private var control: CBCharacteristic?
    private var scenes: CBCharacteristic?
    private let start = Date()

    // Sequenced steps: each async operation resumes `next` when done.
    private var writes: [(CBCharacteristic, Data)] = []
    private var afterWrites: (() -> Void)?
    private var download = Data()
    private var afterDownload: ((Data) -> Void)?
    private var afterControlRead: (([UInt8]) -> Void)?

    private var originalDoc = Data()
    private var originalControl: [UInt8] = []
    private var failures: [String] = []

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    private func log(_ s: String) {
        print(String(format: "%6.2fs  ", Date().timeIntervalSince(start)) + s)
        fflush(stdout)
    }

    private func check(_ ok: Bool, _ what: String) {
        log((ok ? "PASS  " : "FAIL  ") + what)
        if !ok { failures.append(what) }
    }

    // MARK: steps

    private func run() {
        readControl { c in
            self.originalControl = c
            self.log("board control: mode=\(c[0]) active scene=\(Int(c[1]) + 1)")
            self.downloadDoc { doc in
                self.originalDoc = doc
                self.log("saved the board's scenes (\(doc.count) bytes)")
                self.upload(testDoc, control: [1, 1]) {
                    self.downloadDoc { back in
                        self.check(back == testDoc, "board returns the uploaded document byte for byte")
                        self.readControl { c in
                            self.check(c == [1, 1], "board reports scene 2 selected (got \(c))")
                            self.restore()
                        }
                    }
                }
            }
        }
    }

    private func restore() {
        upload(originalDoc, control: originalControl) {
            self.downloadDoc { back in
                self.check(back == self.originalDoc, "original scenes restored")
                self.readControl { c in
                    self.check(c == self.originalControl, "original mode and scene restored")
                    self.log(self.failures.isEmpty ? "ALL PASSED" : "FAILED: \(self.failures.count) check(s)")
                    exit(self.failures.isEmpty ? 0 : 1)
                }
            }
        }
    }

    // MARK: protocol

    /// Upload: 01 len16, 02 off16 data..., 03 commit; then the 2-byte control.
    private func upload(_ doc: Data, control ctl: [UInt8], then: @escaping () -> Void) {
        guard let board, let scenes, let control else { return }
        let chunk = min(180, board.maximumWriteValueLength(for: .withoutResponse)) - 3
        var q: [(CBCharacteristic, Data)] = [(scenes, Data([0x01, UInt8(doc.count & 0xFF), UInt8(doc.count >> 8)]))]
        var off = 0
        while off < doc.count {
            let n = min(chunk, doc.count - off)
            q.append((scenes, Data([0x02, UInt8(off & 0xFF), UInt8(off >> 8)]) + doc.subdata(in: off..<off + n)))
            off += n
        }
        q.append((scenes, Data([0x03])))
        q.append((control, Data(ctl)))
        log("uploading \(doc.count) bytes in \(q.count - 3) chunk(s), then control \(ctl)")
        writes = q
        afterWrites = then
        writeNext()
    }

    private func writeNext() {
        guard let board else { return }
        if writes.isEmpty {
            let done = afterWrites
            afterWrites = nil
            done?()
            return
        }
        let (c, v) = writes.removeFirst()
        board.writeValue(v, for: c, type: .withResponse)
    }

    /// Download: write 10 off16 max8, the board notifies 11 total16 off16 data.
    private func downloadDoc(then: @escaping (Data) -> Void) {
        download = Data()
        afterDownload = then
        requestChunk(0)
    }

    private func requestChunk(_ off: Int) {
        guard let board, let scenes else { return }
        let max = UInt8(min(180, board.maximumWriteValueLength(for: .withoutResponse)))
        board.writeValue(Data([0x10, UInt8(off & 0xFF), UInt8(off >> 8), max]), for: scenes, type: .withResponse)
    }

    private func readControl(then: @escaping ([UInt8]) -> Void) {
        guard let board, let control else { return }
        afterControlRead = then
        board.readValue(for: control)
    }

    // MARK: CoreBluetooth

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        guard c.state == .poweredOn else {
            if c.state == .unauthorized { log("Bluetooth permission denied for this terminal"); exit(1) }
            return
        }
        log("scanning for a CarLights board...")
        c.scanForPeripherals(withServices: [serviceUUID])
    }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral,
                        advertisementData: [String: Any], rssi: NSNumber) {
        c.stopScan()
        board = p
        p.delegate = self
        c.connect(p)
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        log("connected")
        p.discoverServices([serviceUUID])
    }

    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        log("board disconnected" + (originalDoc.isEmpty ? "" : ": its scenes may not have been restored, rerun this test"))
        exit(1)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard let svc = p.services?.first(where: { $0.uuid == serviceUUID }) else { log("no CarLights service"); exit(1) }
        p.discoverCharacteristics([controlUUID, scenesUUID], for: svc)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        control = s.characteristics?.first { $0.uuid == controlUUID }
        scenes = s.characteristics?.first { $0.uuid == scenesUUID }
        guard let scenes, control != nil else { log("firmware has no scenes characteristic (needs 0.4.0+)"); exit(1) }
        p.setNotifyValue(true, for: scenes)  // download replies arrive as notifications
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        if c.uuid == scenesUUID && c.isNotifying { run() }
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        let b = [UInt8](c.value ?? Data())
        if c.uuid == controlUUID, b.count == 2, let then = afterControlRead {
            afterControlRead = nil
            then(b)
            return
        }
        guard c.uuid == scenesUUID, b.count >= 5, b[0] == 0x11, afterDownload != nil else { return }
        let total = Int(b[1]) | Int(b[2]) << 8, off = Int(b[3]) | Int(b[4]) << 8
        guard off == download.count else { return }  // duplicate or stray reply
        download.append(contentsOf: b[5...])
        if download.count < total { requestChunk(download.count); return }
        let then = afterDownload!
        afterDownload = nil
        then(download)
    }

    func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
        if let error { log("write refused: \(error.localizedDescription)"); failures.append("write refused") }
        if afterWrites != nil { writeNext() }  // download requests are answered by notification instead
    }
}

let test = RoundTrip()
DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
    print("TIMEOUT: no board found or no reply within 30 s (is the phone app still connected?)")
    exit(1)
}
RunLoop.main.run()
