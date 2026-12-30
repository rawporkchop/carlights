import SwiftUI
import UIKit

/// Demo mode: a pretend car you can play with, without the board. Pick the LED
/// colour with the hue slider and tap a door on the 3D car to open or close it.
/// Only the car and the background follow it; scenes and actions are untouched.
@MainActor @Observable
final class DemoMode {
    var on = ProcessInfo.processInfo.arguments.contains("-demomode")   // simulator screenshots
    var hue: Double = 0.13 { didSet { status = Self.make(hue: hue, doorOpen: doorOpen) } }
    var doorOpen = [Bool](repeating: ProcessInfo.processInfo.arguments.contains("-alldoors"), count: 4) {   // driver, passenger, rear left, rear right
        didSet { status = Self.make(hue: hue, doorOpen: doorOpen) }
    }
    /// Kept up to date by hue/doorOpen, so readers don't rebuild it each frame.
    private(set) var status = CarStatus()

    init() { status = Self.make(hue: hue, doorOpen: doorOpen) }

    func toggleDoor(_ i: Int) { doorOpen[i].toggle() }

    private static func make(hue: Double, doorOpen: [Bool]) -> CarStatus {
        var s = CarStatus()
        s.canAlive = true
        s.power = 0x07
        s.doorOpen = doorOpen.map { $0 }
        s.unlocked = [true, true, true, true]
        s.security = 0x00
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(hue: hue, saturation: 0.85, brightness: 1, alpha: 1).getRed(&r, green: &g, blue: &b, alpha: &a)
        s.r = UInt8(r * 255); s.g = UInt8(g * 255); s.b = UInt8(b * 255)
        s.brightness = 255
        return s
    }
}

/// The header's demo switch: a Liquid Glass capsule beside the power button.
struct DemoToggle: View {
    @Environment(DemoMode.self) private var demo

    var body: some View {
        @Bindable var demo = demo
        HStack(spacing: 8) {
            Text("Demo")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white.opacity(demo.on ? 1 : 0.6))
            Toggle("Demo mode", isOn: $demo.on.animation(.snappy))
                .labelsHidden()
                .tint(demo.status.color.opacity(0.8))
        }
        .padding(.leading, 16)
        .padding(.trailing, 6)
        .frame(height: 52)
        .glassEffect(.regular.interactive(), in: .capsule)
        .sensoryFeedback(.selection, trigger: demo.on)
    }
}

/// Hue picker for demo mode: a rainbow track in a glass capsule.
struct HueSlider: View {
    @Binding var hue: Double
    private let knob: CGFloat = 26

    var body: some View {
        VStack(spacing: 8) {
            GeometryReader { geo in
                let travel = max(1, geo.size.width - knob)
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(LinearGradient(colors: stride(from: 0.0, through: 1.0, by: 1.0 / 12).map {
                            Color(hue: $0, saturation: 0.85, brightness: 1)
                        }, startPoint: .leading, endPoint: .trailing))
                        .frame(height: 8)
                        .padding(.horizontal, knob / 2 - 4)
                    Circle()
                        .fill(Color(hue: hue, saturation: 0.85, brightness: 1))
                        .overlay(Circle().strokeBorder(.white, lineWidth: 3))
                        .shadow(color: .black.opacity(0.35), radius: 4, y: 1)
                        .frame(width: knob, height: knob)
                        .offset(x: hue * travel)
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                    hue = min(1, max(0, (v.location.x - knob / 2) / travel))
                })
            }
            .frame(height: knob)
            Text("Tap a door to open it")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.6))
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 8)
        .glassEffect(.regular, in: .rect(cornerRadius: 22))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Demo LED colour")
        .accessibilityValue("Hue \(Int(hue * 360)) degrees")
        .accessibilityAdjustableAction { dir in
            hue = min(1, max(0, hue + (dir == .increment ? 0.05 : -0.05)))
        }
    }
}
