import SwiftUI
import UIKit

struct ContentView: View {
    @EnvironmentObject private var ble: BLEManager

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    StatusPill(status: ble.status)
                    PreviewAndPower()
                    Group {
                        PresetGrid()
                        ColorPicker("Custom color", selection: rgbColor, supportsOpacity: false)
                            .padding(.horizontal, 4)
                        SliderCard()
                    }
                    .disabled(!ble.isReady)
                    .opacity(ble.isReady ? 1 : 0.4)
                    if let info = ble.firmwareInfo {
                        Text(info)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                }
                .padding()
            }
            .navigationTitle("CarLights")
            .toolbar {
                if ble.hasRememberedDevice {
                    Menu {
                        Button("Forget this board", role: .destructive) { ble.forgetDevice() }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
        }
    }

    /// The RGB part of the state as a SwiftUI colour (white is separate).
    private var rgbColor: Binding<Color> {
        Binding(
            get: {
                Color(red: Double(ble.light.r) / 255, green: Double(ble.light.g) / 255,
                      blue: Double(ble.light.b) / 255)
            },
            set: { newColor in
                var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
                UIColor(newColor).getRed(&r, green: &g, blue: &b, alpha: &a)
                var l = ble.light
                l.r = toByte(r); l.g = toByte(g); l.b = toByte(b)
                l.on = true
                ble.light = l
            })
    }
}

private func toByte(_ v: CGFloat) -> UInt8 {
    UInt8((min(max(v, 0), 1) * 255).rounded())
}

private struct StatusPill: View {
    let status: BLEManager.Status

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(text).font(.subheadline)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(.thinMaterial, in: Capsule())
    }

    private var text: String {
        switch status {
        case .unsupported: return "Bluetooth LE not supported"
        case .unauthorized: return "Bluetooth permission denied (Settings → CarLights)"
        case .poweredOff: return "Bluetooth is off"
        case .searching: return "Searching for CarLights…"
        case .waiting(let n): return "Waiting for \(n)…"
        case .connecting(let n): return "Connecting to \(n)…"
        case .connected(let n): return "Connected to \(n)"
        }
    }

    private var color: Color {
        switch status {
        case .connected: return .green
        case .connecting, .waiting, .searching: return .orange
        default: return .red
        }
    }
}

private struct PreviewAndPower: View {
    @EnvironmentObject private var ble: BLEManager

    var body: some View {
        let l = ble.light
        let lit = l.on && ble.isReady
        Button {
            ble.light.on.toggle()
        } label: {
            ZStack {
                Circle()
                    .fill(previewColor(l))
                    .frame(width: 180, height: 180)
                    .shadow(color: lit ? previewColor(l) : .clear, radius: 40)
                Image(systemName: "power")
                    .font(.system(size: 44, weight: .semibold))
                    .foregroundStyle(lit ? .black.opacity(0.6) : .white.opacity(0.7))
            }
        }
        .buttonStyle(.plain)
        .disabled(!ble.isReady)
        .accessibilityLabel(l.on ? "Turn lights off" : "Turn lights on")
        .padding(.vertical, 12)
        .animation(.easeInOut(duration: 0.2), value: l)
    }

    /// Rough on-screen preview: RGB plus a warm-white tint, dimmed with brightness.
    private func previewColor(_ l: LightState) -> Color {
        guard l.on, ble.isReady else { return Color(white: 0.18) }
        let w = Double(l.w) / 255
        let scale = 0.3 + 0.7 * Double(l.brightness) / 255
        func mix(_ c: UInt8, _ tint: Double) -> Double { min(1, Double(c) / 255 + w * tint) * scale }
        return Color(red: mix(l.r, 1.0), green: mix(l.g, 0.82), blue: mix(l.b, 0.6))
    }
}

private struct PresetGrid: View {
    @EnvironmentObject private var ble: BLEManager
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 12), count: 5)

    var body: some View {
        LazyVGrid(columns: columns, spacing: 12) {
            ForEach(Preset.all) { p in
                Button {
                    var l = ble.light
                    l.r = p.r; l.g = p.g; l.b = p.b; l.w = p.w
                    l.on = true
                    ble.light = l
                } label: {
                    VStack(spacing: 4) {
                        Circle()
                            .fill(swatch(p))
                            .frame(width: 40, height: 40)
                            .overlay(Circle().stroke(.white.opacity(isCurrent(p) ? 0.9 : 0), lineWidth: 2))
                        Text(p.name).font(.caption2).foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func swatch(_ p: Preset) -> Color {
        let w = Double(p.w) / 255
        return Color(red: min(1, Double(p.r) / 255 + w), green: min(1, Double(p.g) / 255 + w * 0.82),
                     blue: min(1, Double(p.b) / 255 + w * 0.6))
    }

    private func isCurrent(_ p: Preset) -> Bool {
        let l = ble.light
        return l.r == p.r && l.g == p.g && l.b == p.b && l.w == p.w
    }
}

private struct SliderCard: View {
    @EnvironmentObject private var ble: BLEManager

    var body: some View {
        VStack(spacing: 14) {
            row("Brightness", systemImage: "sun.max", value: byte(\.brightness), tint: .yellow)
            Divider()
            row("Red", systemImage: "r.circle", value: byte(\.r), tint: .red)
            row("Green", systemImage: "g.circle", value: byte(\.g), tint: .green)
            row("Blue", systemImage: "b.circle", value: byte(\.b), tint: .blue)
            row("White", systemImage: "w.circle", value: byte(\.w), tint: .white)
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Label("Fade", systemImage: "timer")
                    Spacer()
                    Text("\(ble.light.fadeMs) ms").monospacedDigit().foregroundStyle(.secondary)
                }
                Slider(value: fade, in: 0...2000, step: 50)
            }
        }
        .padding()
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private func row(_ title: String, systemImage: String, value: Binding<Double>, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label(title, systemImage: systemImage)
                Spacer()
                Text("\(Int(value.wrappedValue))").monospacedDigit().foregroundStyle(.secondary)
            }
            Slider(value: value, in: 0...255).tint(tint)
        }
    }

    private func byte(_ kp: WritableKeyPath<LightState, UInt8>) -> Binding<Double> {
        Binding(
            get: { Double(ble.light[keyPath: kp]) },
            set: { v in
                var l = ble.light
                l[keyPath: kp] = UInt8(clamping: Int(v.rounded()))
                ble.light = l
            })
    }

    private var fade: Binding<Double> {
        Binding(
            get: { Double(ble.light.fadeMs) },
            set: { v in
                var l = ble.light
                l.fadeMs = UInt16(clamping: Int(v.rounded()))
                ble.light = l
            })
    }
}
