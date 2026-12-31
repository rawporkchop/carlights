import Foundation
import UIKit

/// Raw CAN log over Bluetooth: the board streams every frame it receives
/// (firmware 0.7.0+, see canlog.h), this saves them all to a CSV file and,
/// like canable_safe_sniffer.py, either prints every frame or learns the
/// background traffic for a while and then prints only bits that change.
///
/// Kept apart from BLEManager so ~400 frames/s don't refresh the whole app:
/// the screen is updated four times a second.
final class CANLogger: ObservableObject {
    enum Show: String, CaseIterable { case changes = "Changes", all = "All frames" }
    enum Phase: Equatable { case idle, learning(Int), watching, stopped(String?) }

    struct Line: Identifiable { let id: Int; let text: String }
    struct Stats: Equatable { var fps = 0.0, ids = 0, frames = 0, lost = 0 }

    static let learnChoices = [5, 10, 20, 30, 60]
    @Published var learnSeconds = 10
    @Published var show: Show = .changes { didSet { if show != oldValue { lines = []; shown = [] } } }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var lines: [Line] = []
    @Published private(set) var stats = Stats()
    @Published private(set) var file: URL?
    @Published private(set) var savedLogs: [URL] = []

    var running: Bool {
        switch phase { case .learning, .watching: return true; default: return false }
    }

    private weak var ble: BLEManager?
    private var demoTimer: Timer?
    private var tick: Timer?

    // Session state, published by tick().
    private var startedAt = Date()
    private var firstMs: UInt32?
    private var lastData: [UInt32: [UInt8]] = [:]
    private var noisy: [UInt32: [UInt8]] = [:]
    private var learning = true
    private var total = 0, lost = 0
    private var rateFrames = 0, rateFrom = Date()
    private var shown: [Line] = []
    private var lineNo = 0
    private var out: FileHandle?
    private var csv = Data()

    private static let maxLines = 400

    func attach(_ ble: BLEManager) {
        guard self.ble == nil else { return }
        self.ble = ble
        ble.onLogPacket = { [weak self] in self?.ingest($0) }
        ble.onLogLinkLost = { [weak self] in
            guard let self, self.running else { return }
            self.finish("The board disconnected.")
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            guard let self, self.running else { return }
            self.stop(note: "Stopped when the app left the screen.")  // iOS pauses Bluetooth in the background
        }
        refreshSaved()
    }

    // MARK: Start / stop

    func start() {
        guard let ble, !running else { return }
        let name = "CAN " + Self.stamp.string(from: Date()) + ".csv"
        let url = Self.folder.appendingPathComponent(name)
        FileManager.default.createFile(atPath: url.path, contents: Data("time_s,id,extended,rtr,len,data_hex\n".utf8))
        out = try? FileHandle(forWritingTo: url)
        out?.seekToEndOfFile()
        file = url

        startedAt = Date()
        firstMs = nil
        lastData = [:]
        noisy = [:]
        learning = true
        total = 0; lost = 0
        rateFrames = 0; rateFrom = Date()
        shown = []; lines = []
        lineNo = 0
        csv = Data()
        stats = Stats()
        phase = .learning(learnSeconds)

        UIApplication.shared.isIdleTimerDisabled = true  // a locked screen would stop the log
        tick = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.publish() }
        if ble.isDemo { startDemo() } else { ble.setLogging(true) }
        refreshSaved()
    }

    func stop(note: String? = nil) {
        guard running else { return }
        ble?.setLogging(false)
        finish(note)
    }

    private func finish(_ note: String?) {
        demoTimer?.invalidate(); demoTimer = nil
        flushFile()
        try? out?.close()
        out = nil
        tick?.invalidate(); tick = nil
        publish()
        phase = .stopped(note)
        UIApplication.shared.isIdleTimerDisabled = false
        refreshSaved()
    }

    /// Back to the start screen (and the list of saved logs).
    func clear() {
        guard !running else { return }
        phase = .idle
        shown = []
        lines = []
        refreshSaved()
    }

    // MARK: Saved files

    /// Documents is shown in the Files app (On My iPhone › CarLights).
    static var folder: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }
    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return f
    }()

    func refreshSaved() {
        let urls = (try? FileManager.default.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: nil)) ?? []
        savedLogs = urls.filter { $0.pathExtension == "csv" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    func delete(_ url: URL) {
        guard url != file || !running else { return }
        try? FileManager.default.removeItem(at: url)
        refreshSaved()
    }

    static func size(_ url: URL) -> String {
        let n = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file)
    }

    // MARK: Packets (A1 t0 u32, drops u16, then dt u8, id u32, len u8, data)

    private func ingest(_ d: Data) {
        guard running else { return }
        let b = [UInt8](d)
        guard b.count >= 7, b[0] == 0xA1 else { return }
        var ms = u32(b, 1)
        lost = Int(UInt16(b[5]) | UInt16(b[6]) << 8)
        var i = 7
        while i + 6 <= b.count {
            ms &+= UInt32(b[i])
            let raw = u32(b, i + 1)
            let len = Int(b[i + 5])
            guard len <= 8, i + 6 + len <= b.count else { break }
            frame(ms: ms, raw: raw, data: Array(b[i + 6..<i + 6 + len]))
            i += 6 + len
        }
    }

    private func u32(_ b: [UInt8], _ i: Int) -> UInt32 {
        UInt32(b[i]) | UInt32(b[i + 1]) << 8 | UInt32(b[i + 2]) << 16 | UInt32(b[i + 3]) << 24
    }

    private func frame(ms: UInt32, raw: UInt32, data: [UInt8]) {
        if learning { checkLearning() }  // per frame, so learning ends exactly on time
        let ext = raw & (1 << 31) != 0, rtr = raw & (1 << 30) != 0
        let id = raw & 0x1FFF_FFFF
        let first = firstMs ?? ms
        firstMs = first
        let t = Double(ms &- first) / 1000
        total += 1
        rateFrames += 1

        let idText = ext ? String(format: "0x%08X", id) : String(format: "0x%03X", id)
        let hex = data.map { String(format: "%02x", $0) }.joined()
        csv.append(contentsOf: Array("\(String(format: "%.4f", t)),\(idText),\(ext ? 1 : 0),\(rtr ? 1 : 0),\(data.count),\(hex)\n".utf8))
        if csv.count > 32_768 { flushFile() }

        let key = id | (ext ? 1 << 31 : 0)
        let prev = lastData[key]
        lastData[key] = data

        if show == .all {
            add(String(format: "%9.3f  ", t) + idText + "  [\(data.count)]  " + data.map { String(format: "%02X", $0) }.joined(separator: " "))
        }
        guard let prev else { return }
        var mask = noisy[key] ?? [UInt8](repeating: 0, count: 8)
        var parts: [String] = []
        for k in 0..<min(prev.count, data.count, 8) where prev[k] != data[k] {
            let x = prev[k] ^ data[k]
            if learning {
                mask[k] |= x  // remember noisy bits ("notch")
            } else {
                // report only bits that were quiet while learning
                let fresh = x & ~mask[k]
                guard fresh != 0 else { continue }
                let bits = (0..<8).filter { fresh & (1 << $0) != 0 }.map(String.init).joined(separator: ",")
                parts.append(String(format: "byte%d: %02X->%02X (bit %@)", k, prev[k], data[k], bits))
            }
        }
        if learning { noisy[key] = mask }
        if show == .changes, !parts.isEmpty {
            add(String(format: "%9.3f  ", t) + idText + "  " + parts.joined(separator: "  "))
        }
    }

    private func add(_ text: String) {
        lineNo += 1
        shown.append(Line(id: lineNo, text: text))
        if shown.count > Self.maxLines + 100 { shown.removeFirst(shown.count - Self.maxLines) }
    }

    private func flushFile() {
        guard !csv.isEmpty else { return }
        out?.write(csv)
        csv = Data()
    }

    private func checkLearning() {
        guard Date().timeIntervalSince(startedAt) >= Double(learnSeconds) else { return }
        learning = false
        if show == .changes {
            add("— learned \(lastData.count) IDs. Now open doors, lock, switch lights —")
        }
    }

    // Four times a second: phase, stats, lines and the file.
    private func publish() {
        if running {
            if learning { checkLearning() }
            let left = Int((Double(learnSeconds) - Date().timeIntervalSince(startedAt)).rounded(.up))
            let p: Phase = learning ? .learning(max(left, 1)) : .watching
            if p != phase { phase = p }
        }
        let dt = Date().timeIntervalSince(rateFrom)
        var s = stats
        if dt >= 1 {
            s.fps = Double(rateFrames) / dt
            rateFrames = 0
            rateFrom = Date()
        }
        s.ids = lastData.count
        s.frames = total
        s.lost = lost
        if s != stats { stats = s }
        if shown.count > Self.maxLines { shown.removeFirst(shown.count - Self.maxLines) }
        if shown.last?.id != lines.last?.id { lines = shown }
        flushFile()
    }

    // MARK: Demo ("-demo" in the simulator): a few fake IDs, one bit flips later

    private func startDemo() {
        var ms: UInt32 = 50_000
        var counter: UInt8 = 0
        var n = 0
        demoTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self else { return }
            n += 1
            counter &+= 1
            let door: UInt8 = (n / 60) % 2 == 1 && Date().timeIntervalSince(self.startedAt) > Double(self.learnSeconds) + 1 ? 0x04 : 0
            var p: [UInt8] = [0xA1, UInt8(ms & 0xFF), UInt8(ms >> 8 & 0xFF), UInt8(ms >> 16 & 0xFF), UInt8(ms >> 24), 0, 0]
            let frames: [(UInt32, [UInt8])] = [
                (0x12F8_1234 | 1 << 31, [0x00, 0x00, door, 0x00, 0x10, 0x00, 0x00, counter]),
                (0x12F8_5250 | 1 << 31, [0x41, counter & 0x0F, 0x00, 0x00, 0x00, 0x00]),
                (0x1210_0110 | 1 << 31, [0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]),
            ]
            for (k, (id, data)) in frames.enumerated() {
                p.append(k == 0 ? 0 : 8)
                p += [UInt8(id & 0xFF), UInt8(id >> 8 & 0xFF), UInt8(id >> 16 & 0xFF), UInt8(id >> 24), UInt8(data.count)]
                p += data
            }
            ms &+= 50
            self.ingest(Data(p))
        }
    }
}
