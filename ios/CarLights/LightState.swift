import Foundation

/// Mirrors the firmware's 8-byte state characteristic:
/// [flags(bit0 = on), R, G, B, W, brightness, fadeMs lo, fadeMs hi].
struct LightState: Equatable {
    var on = true
    var r: UInt8 = 255
    var g: UInt8 = 120
    var b: UInt8 = 40
    var w: UInt8 = 0
    var brightness: UInt8 = 128
    var fadeMs: UInt16 = 300

    init() {}

    init?(data: Data) {
        let bytes = [UInt8](data)
        guard bytes.count == 8, bytes[0] & ~0x01 == 0 else { return nil }
        on = bytes[0] & 0x01 != 0
        r = bytes[1]
        g = bytes[2]
        b = bytes[3]
        w = bytes[4]
        brightness = bytes[5]
        fadeMs = UInt16(bytes[6]) | UInt16(bytes[7]) << 8
    }

    var data: Data {
        Data([on ? 1 : 0, r, g, b, w, brightness, UInt8(fadeMs & 0xFF), UInt8(fadeMs >> 8)])
    }
}

struct Preset: Identifiable {
    let name: String
    let r: UInt8, g: UInt8, b: UInt8, w: UInt8
    var id: String { name }

    static let all: [Preset] = [
        Preset(name: "Red", r: 255, g: 0, b: 0, w: 0),
        Preset(name: "Orange", r: 255, g: 70, b: 0, w: 0),
        Preset(name: "Amber", r: 255, g: 140, b: 20, w: 0),
        Preset(name: "Green", r: 0, g: 255, b: 0, w: 0),
        Preset(name: "Cyan", r: 0, g: 255, b: 200, w: 0),
        Preset(name: "Blue", r: 0, g: 40, b: 255, w: 0),
        Preset(name: "Purple", r: 150, g: 0, b: 255, w: 0),
        Preset(name: "Pink", r: 255, g: 0, b: 120, w: 0),
        Preset(name: "Warm", r: 0, g: 0, b: 0, w: 255),
        Preset(name: "White", r: 255, g: 255, b: 255, w: 255),
    ]
}
