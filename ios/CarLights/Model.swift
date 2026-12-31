import Foundation
import SwiftUI

// MARK: - Triggers (mirror firmware routines.h)

enum Trigger: String, Codable, CaseIterable, Identifiable {
    case always, anyDoor, driverDoor, passengerDoor, rearLeftDoor, rearRightDoor, power, alarm, driveMode

    var id: String { rawValue }

    var wire: UInt8 {
        switch self {
        case .always: return 0
        case .anyDoor: return 1
        case .driverDoor: return 2
        case .passengerDoor: return 3
        case .rearLeftDoor: return 4
        case .rearRightDoor: return 5
        case .power: return 6
        case .alarm: return 7
        case .driveMode: return 8  // firmware 0.7.3+
        }
    }

    var title: String {
        switch self {
        case .always: return "Always"
        case .anyDoor: return "Any door"
        case .driverDoor: return "Driver door"
        case .passengerDoor: return "Passenger door"
        case .rearLeftDoor: return "Rear left door"
        case .rearRightDoor: return "Rear right door"
        case .power: return "Power"
        case .alarm: return "Alarm"
        case .driveMode: return "Drive mode"
        }
    }

    var states: [TriggerState] {
        switch self {
        case .always: return []
        case .power: return [.off, .accessory, .ignition, .running]
        case .alarm: return [.armed, .disarmed]
        case .driveMode: return [.normal, .sport, .individual]
        default: return [.open, .closed, .locked, .unlocked]
        }
    }
}

enum TriggerState: String, Codable, CaseIterable, Identifiable {
    case open, closed, locked, unlocked
    case off, accessory, ignition, running
    case armed, disarmed
    case normal, sport, individual

    var id: String { rawValue }

    var wire: UInt8 {
        switch self {
        case .open, .off, .armed, .normal: return 0
        case .closed, .accessory, .disarmed, .sport: return 1
        case .locked, .ignition, .individual: return 2
        case .unlocked, .running: return 3
        }
    }

    var title: String {
        switch self {
        case .accessory: return "accessory on"
        case .ignition: return "ignition on"
        default: return rawValue
        }
    }
}

// MARK: - Action (one routine)

struct Action: Codable, Identifiable, Equatable {
    var id = UUID()
    var trigger: Trigger = .anyDoor
    var state: TriggerState = .open
    var hue: Double = 0.08
    var saturation: Double = 0.65
    var white: Double = 0
    var brightness: Double = 0.8
    var inDelay: Double = 0      // seconds
    var outDelay: Double = 2     // seconds
    var fade: Double = 0.5       // seconds

    var rgb: (r: Double, g: Double, b: Double) { hsv(hue, saturation, 1) }

    /// 14-byte routine for the firmware: source, state, R G B W, brightness,
    /// in/out delay ms, fade ms (little-endian), flags.
    var wire: [UInt8] {
        let c = rgb
        func byte(_ v: Double) -> UInt8 { UInt8((min(max(v, 0), 1) * 255).rounded()) }
        func ms(_ s: Double) -> [UInt8] {
            let v = UInt16(clamping: Int((s * 1000).rounded()))
            return [UInt8(v & 0xFF), UInt8(v >> 8)]
        }
        let stateByte = trigger == .always ? 0 : state.wire
        return [trigger.wire, stateByte, byte(c.r), byte(c.g), byte(c.b), byte(white), byte(brightness)]
            + ms(inDelay) + ms(outDelay) + ms(fade) + [1]
    }

    var swatch: Color { ledColor(r: rgb.r, g: rgb.g, b: rgb.b, w: white, brightness: 1) }

    init(trigger: Trigger = .anyDoor, state: TriggerState = .open, hue: Double = 0.08, saturation: Double = 0.65,
         white: Double = 0, brightness: Double = 0.8, inDelay: Double = 0, outDelay: Double = 2, fade: Double = 0.5) {
        self.trigger = trigger; self.state = state; self.hue = hue; self.saturation = saturation
        self.white = white; self.brightness = brightness
        self.inDelay = inDelay; self.outDelay = outDelay; self.fade = fade
    }

    /// From the board's 14-byte routine (inverse of `wire`).
    init?(wire b: ArraySlice<UInt8>) {
        let b = Array(b)
        guard b.count == 14, let t = Trigger.allCases.first(where: { $0.wire == b[0] }) else { return nil }
        trigger = t
        if !t.states.isEmpty {
            guard let st = t.states.first(where: { $0.wire == b[1] }) else { return nil }
            state = st
        }
        let r = Double(b[2]) / 255, g = Double(b[3]) / 255, bl = Double(b[4]) / 255
        let mx = max(r, g, bl), mn = min(r, g, bl), d = mx - mn
        saturation = mx > 0 ? d / mx : 0
        if d == 0 { hue = 0 }
        else if mx == r { hue = ((g - bl) / d).truncatingRemainder(dividingBy: 6) / 6 }
        else if mx == g { hue = ((bl - r) / d + 2) / 6 }
        else { hue = ((r - g) / d + 4) / 6 }
        if hue < 0 { hue += 1 }
        white = Double(b[5]) / 255
        brightness = Double(b[6]) / 255
        inDelay = Double(UInt16(b[7]) | UInt16(b[8]) << 8) / 1000
        outDelay = Double(UInt16(b[9]) | UInt16(b[10]) << 8) / 1000
        fade = Double(UInt16(b[11]) | UInt16(b[12]) << 8) / 1000
    }

    func duplicated() -> Action {
        var a = self
        a.id = UUID()
        return a
    }

    /// Keeps `state` valid when the trigger changes.
    mutating func setTrigger(_ t: Trigger) {
        trigger = t
        if !t.states.isEmpty && !t.states.contains(state) { state = t.states[0] }
    }
}

func hsv(_ h: Double, _ s: Double, _ v: Double) -> (r: Double, g: Double, b: Double) {
    let h6 = (h - floor(h)) * 6
    let i = Int(h6) % 6
    let f = h6 - floor(h6)
    let p = v * (1 - s), q = v * (1 - s * f), t = v * (1 - s * (1 - f))
    switch i {
    case 0: return (v, t, p)
    case 1: return (q, v, p)
    case 2: return (p, v, t)
    case 3: return (p, q, v)
    case 4: return (t, p, v)
    default: return (v, p, q)
    }
}

/// On-screen approximation of the strip: RGB plus a warm-white tint.
func ledColor(r: Double, g: Double, b: Double, w: Double, brightness: Double) -> Color {
    Color(red: min(1, r + w) * brightness, green: min(1, g + w * 0.85) * brightness,
          blue: min(1, b + w * 0.65) * brightness)
}

// MARK: - Presets

struct Preset: Codable, Identifiable, Equatable {
    var id = UUID()
    var actions: [Action] = []
}

/// The board's scene document (firmware scenes.h):
/// [version 1][n scenes] then per scene [k] + k * 14-byte routines.
enum SceneDoc {
    static func encode(_ presets: [Preset]) -> Data {
        var d: [UInt8] = [1, UInt8(presets.count)]
        for p in presets {
            d.append(UInt8(p.actions.count))
            for a in p.actions { d += a.wire }
        }
        return Data(d)
    }

    static func decode(_ data: Data) -> [Preset]? {
        let d = [UInt8](data)
        guard d.count >= 2, d[0] == 1, d[1] >= 1 else { return nil }
        var i = 2
        var out: [Preset] = []
        for _ in 0..<d[1] {
            guard i < d.count else { return nil }
            let k = Int(d[i]); i += 1
            guard i + k * 14 <= d.count else { return nil }
            var actions: [Action] = []
            for r in 0..<k {
                guard let a = Action(wire: d[(i + r * 14)..<(i + r * 14 + 14)]) else { return nil }
                actions.append(a)
            }
            i += k * 14
            out.append(Preset(actions: actions))
        }
        return i == d.count ? out : nil
    }
}

final class Store: ObservableObject {
    static let maxScenes = 9
    static let maxActions = 16

    @Published var presets: [Preset] { didSet { save() } }
    @Published var selected: Int { didSet { save() } }
    @Published var autoMode: Bool { didSet { save() } }

    private let key = "store.v2"
    private let persist: Bool

    private struct Saved: Codable {
        var presets: [Preset]
        var selected: Int
        var autoMode: Bool
    }

    init(demo: Bool = false) {
        persist = !demo
        var loaded: Saved?
        if !demo, let data = UserDefaults.standard.data(forKey: key) {
            loaded = try? JSONDecoder().decode(Saved.self, from: data)
        } else if !demo, let data = UserDefaults.standard.data(forKey: "store.v1"),
                  var old = try? JSONDecoder().decode(Saved.self, from: data) {
            // v1 had four fixed slots: keep the ones that were used.
            old.presets = old.presets.filter { !$0.actions.isEmpty }
            old.selected = 0
            loaded = old
        }
        if let s = loaded, !s.presets.isEmpty {
            presets = Array(s.presets.prefix(Self.maxScenes))
            selected = min(max(s.selected, 0), min(s.presets.count, Self.maxScenes) - 1)
            autoMode = s.autoMode
        } else {
            presets = [Preset()]
            selected = 0
            autoMode = true
        }
        if demo { presets = [Preset(actions: Store.demoActions), Preset()] }
    }

    var actions: [Action] {
        get { presets[selected].actions }
        set { presets[selected].actions = newValue }
    }

    func addAction() {
        guard actions.count < Self.maxActions else { return }
        actions.append(Action())
    }

    func duplicate(_ id: UUID) {
        guard actions.count < Self.maxActions, let i = actions.firstIndex(where: { $0.id == id }) else { return }
        actions.insert(actions[i].duplicated(), at: i + 1)
    }

    func delete(_ id: UUID) { actions.removeAll { $0.id == id } }

    func move(from: IndexSet, to: Int) { actions.move(fromOffsets: from, toOffset: to) }

    func clearActions() { actions = [] }

    /// Replaces everything with what the board holds (it is the source of truth).
    func applyBoard(presets newPresets: [Preset]?, selected newSelected: Int?, autoMode newAuto: Bool?) {
        if let newPresets, !newPresets.isEmpty, SceneDoc.encode(newPresets) != SceneDoc.encode(presets) {
            presets = newPresets
        }
        if let newSelected { selected = min(max(newSelected, 0), presets.count - 1) }
        if let newAuto, newAuto != autoMode { autoMode = newAuto }
        if selected >= presets.count { selected = presets.count - 1 }
    }

    /// Skeleton stand-ins when nothing has been downloaded yet.
    static let placeholderActions: [Action] = [
        Action(trigger: .anyDoor, state: .open),
        Action(trigger: .driverDoor, state: .unlocked),
        Action(trigger: .power, state: .running),
    ]

    /// New scene = copy of the active one, appended and selected.
    func addScene() {
        guard presets.count < Self.maxScenes else { return }
        presets.append(Preset(actions: actions.map { $0.duplicated() }))
        selected = presets.count - 1
    }

    func removeActiveScene() {
        guard presets.count > 1 else { return }
        let i = selected
        selected = max(0, i - 1)
        presets.remove(at: i)
    }

    private var saveWork: DispatchWorkItem?

    /// Coalesces saves: a slider drag changes the presets many times a second.
    private func save() {
        guard persist else { return }
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.saveNow() }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    /// Writes immediately (also used when the app goes to the background).
    func saveNow() {
        saveWork?.cancel(); saveWork = nil
        guard persist, let data = try? JSONEncoder().encode(Saved(presets: presets, selected: selected, autoMode: autoMode))
        else { return }
        UserDefaults.standard.set(data, forKey: key)
    }

    static let demoActions: [Action] = [
        Action(trigger: .anyDoor, state: .open, hue: 0.08, saturation: 0.55, white: 0.3, brightness: 1, inDelay: 0, outDelay: 3, fade: 0.4),
        Action(trigger: .driverDoor, state: .unlocked, hue: 0.53, saturation: 0.9, white: 0, brightness: 0.6, inDelay: 0, outDelay: 30, fade: 1.5),
        Action(trigger: .power, state: .running, hue: 0.75, saturation: 0.8, white: 0, brightness: 0.35, inDelay: 2, outDelay: 0, fade: 2),
    ]
}

// MARK: - Car status from the board

struct CarStatus: Equatable {
    var canAlive = false
    var power: UInt8?
    var doorOpen: [Bool?] = [nil, nil, nil, nil]     // driver, passenger, rear left, rear right
    var unlocked: [Bool?] = [nil, nil, nil, nil]
    var security: UInt8?
    var activeIndex: Int?
    var autoMode = true
    var r: UInt8 = 0, g: UInt8 = 0, b: UInt8 = 0, w: UInt8 = 0, brightness: UInt8 = 0
    /// Seconds of quiet before the board sleeps (firmware 0.4.2+; nil before).
    var sleepSeconds: Int?
    /// The scene activeIndex refers to (the board's active scene).
    var activeScene: Int?
    /// 0 normal, 1 sport, 2 individual, 3 other (firmware 0.7.3+; nil if unknown).
    var driveMode: Int?

    init() {}

    init?(data: Data) {
        let d = [UInt8](data)
        guard d.count >= 12 else { return nil }
        canAlive = d[0] & 1 != 0
        power = d[1] == 0xFF ? nil : d[1]
        for i in 0..<4 {
            doorOpen[i] = d[2] & (1 << (i + 4)) != 0 ? d[2] & (1 << i) != 0 : nil
            unlocked[i] = d[3] & (1 << (i + 4)) != 0 ? d[3] & (1 << i) != 0 : nil
        }
        security = d[4] == 0xFF ? nil : d[4]
        activeIndex = d[5] == 0xFF ? nil : Int(d[5])
        autoMode = d[6] == 1
        r = d[7]; g = d[8]; b = d[9]; w = d[10]; brightness = d[11]
        if d.count >= 13 { activeScene = Int(d[12]) }
        if d.count >= 15 { sleepSeconds = Int(d[13]) | Int(d[14]) << 8 }
        if d.count >= 16, d[15] != 0xFF { driveMode = Int(d[15]) }
    }

    var powerLabel: String? {
        switch power {
        case 0x00: return "OFF"
        case 0x07: return "ACC"
        case 0x08: return "ON"
        case 0x0A: return "START"
        case 0x09: return "RUN"
        case nil: return nil
        default: return "—"
        }
    }

    var armed: Bool { security == 0x40 }

    /// Shown only when it isn't Normal, to keep the badge short.
    var driveModeLabel: String? {
        switch driveMode {
        case 1: return "Sport"
        case 2: return "Individual"
        default: return nil
        }
    }

    var isLit: Bool { brightness > 0 && (r | g | b | w) > 0 }

    var color: Color {
        ledColor(r: Double(r) / 255, g: Double(g) / 255, b: Double(b) / 255, w: Double(w) / 255,
                 brightness: 0.35 + 0.65 * Double(brightness) / 255)
    }

    static let demo: CarStatus = {
        var s = CarStatus()
        s.canAlive = true
        s.power = 0x07
        s.doorOpen = [true, false, false, false]
        s.unlocked = [true, true, true, true]
        s.security = 0x00
        s.activeIndex = 0
        let c = Store.demoActions[0]
        let rgb = c.rgb
        s.r = UInt8(rgb.r * 255); s.g = UInt8(rgb.g * 255); s.b = UInt8(rgb.b * 255)
        s.w = UInt8(c.white * 255); s.brightness = 255
        s.sleepSeconds = 60
        s.activeScene = 0
        s.driveMode = 1
        return s
    }()
}
