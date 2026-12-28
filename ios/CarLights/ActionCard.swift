import SwiftUI

struct ActionCard: View {
    @Binding var action: Action
    let isActive: Bool
    let isExpanded: Bool
    let toggle: () -> Void
    let duplicate: () -> Void
    let delete: () -> Void

    @Environment(\.showsLoadingShimmer) private var showsLoadingShimmer
    @Environment(\.redactionReasons) private var redaction

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            header
            if isExpanded {
                // Drawer: the card's bottom edge slides down and uncovers the
                // editor (clipped to the card), which settles in from above.
                editor
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .offset(y: -14))
                            .animation(.easeOut(duration: 0.28).delay(0.04)),
                        removal: .opacity.animation(.easeIn(duration: 0.12))))
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .clipShape(.rect(cornerRadius: 24))
        .glassEffect(.regular.tint(Color.black.opacity(0.25)), in: .rect(cornerRadius: 24))
        .overlay {
            RoundedRectangle(cornerRadius: 24)
                .strokeBorder(isActive ? action.swatch.opacity(0.9) : Color.white.opacity(0.12),
                              lineWidth: isActive ? 2 : 1)
        }
        .overlay { if showsLoadingShimmer { ShimmerSweepOverlay(cornerRadius: 24) } }
        .shadow(color: isActive ? action.swatch.opacity(0.5) : .clear, radius: 14)
        .animation(.easeInOut(duration: 0.3), value: isActive)
    }

    // "while <trigger> is <state>" + colour dot + menu
    private var header: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(redaction.isEmpty ? action.swatch.opacity(0.35 + 0.65 * action.brightness) : Color.white.opacity(0.14))
                .frame(width: 28, height: 28)
                .overlay(Circle().strokeBorder(.white.opacity(0.35), lineWidth: 1))
                .shadow(color: redaction.isEmpty ? action.swatch.opacity(0.7 * action.brightness) : .clear, radius: 8)

            HStack(spacing: 6) {
                Text("while").foregroundStyle(.secondary)
                Menu {
                    Picker("Trigger", selection: Binding(get: { action.trigger }, set: { action.setTrigger($0) })) {
                        ForEach(Trigger.allCases) { Text($0.title).tag($0) }
                    }
                } label: {
                    Text(action.trigger.title).fontWeight(.semibold)
                }
                if !action.trigger.states.isEmpty {
                    Text("is").foregroundStyle(.secondary)
                    Menu {
                        Picker("State", selection: $action.state) {
                            ForEach(action.trigger.states) { Text($0.title).tag($0) }
                        }
                    } label: {
                        Text(action.state.title).fontWeight(.semibold)
                    }
                }
            }
            .font(.callout)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .tint(.white)

            Spacer(minLength: 4)

            Menu {
                Button("Duplicate", systemImage: "plus.square.on.square", action: duplicate)
                Button("Delete", systemImage: "trash", role: .destructive, action: delete)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .tint(.white)
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: toggle)
    }

    private var editor: some View {
        VStack(spacing: 16) {
            ColorWheel(hue: $action.hue, saturation: $action.saturation)
                .frame(height: 190)
                .frame(maxWidth: .infinity)
            VStack(spacing: 12) {
                ValueRow(icon: "sun.max.fill", value: $action.brightness, range: 0...1) { "\(Int(($0 * 100).rounded()))%" }
                ValueRow(icon: "lightbulb.fill", value: $action.white, range: 0...1) { "\(Int(($0 * 100).rounded()))%" }
                Divider().overlay(Color.white.opacity(0.1))
                ValueRow(icon: "arrow.right.to.line", value: $action.inDelay, range: 0...30, step: 0.5, format: seconds)
                ValueRow(icon: "arrow.left.to.line", value: $action.outDelay, range: 0...60, step: 0.5, format: seconds)
                ValueRow(icon: "circle.lefthalf.filled", value: $action.fade, range: 0...5, step: 0.1, format: seconds)
            }
        }
    }

    private func seconds(_ v: Double) -> String {
        v < 10 ? String(format: "%.1fs", v) : String(format: "%.0fs", v)
    }
}

private struct ValueRow: View {
    let icon: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double? = nil
    let format: (Double) -> String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 22)
            Group {
                if let step {
                    Slider(value: $value, in: range, step: step)
                } else {
                    Slider(value: $value, in: range)
                }
            }
            .tint(.white.opacity(0.85))
            Text(format(value))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 48, alignment: .trailing)
        }
    }
}

/// Hue around the rim, saturation from the centre (white) outwards.
struct ColorWheel: View {
    @Binding var hue: Double
    @Binding var saturation: Double

    var body: some View {
        GeometryReader { geo in
            let size = min(geo.size.width, geo.size.height)
            let r = size / 2
            let angle = hue * 2 * .pi
            ZStack {
                Circle()
                    .fill(AngularGradient(colors: stride(from: 0.0, through: 1.0, by: 1.0 / 12).map {
                        Color(hue: $0, saturation: 1, brightness: 1)
                    }, center: .center))
                Circle()
                    .fill(RadialGradient(colors: [.white, .white.opacity(0)], center: .center, startRadius: 0, endRadius: r))
                Circle().strokeBorder(.white.opacity(0.25), lineWidth: 1)
                Circle()
                    .fill(Color(hue: hue, saturation: saturation, brightness: 1))
                    .frame(width: 28, height: 28)
                    .overlay(Circle().strokeBorder(.white, lineWidth: 3))
                    .shadow(color: .black.opacity(0.4), radius: 4)
                    .position(x: r + cos(angle) * saturation * r, y: r + sin(angle) * saturation * r)
            }
            .frame(width: size, height: size)
            .contentShape(Circle())
            .highPriorityGesture(
                DragGesture(minimumDistance: 0).onChanged { v in
                    let dx = v.location.x - r, dy = v.location.y - r
                    var a = atan2(dy, dx)
                    if a < 0 { a += 2 * .pi }
                    hue = a / (2 * .pi)
                    saturation = min(1, hypot(dx, dy) / r)
                }
            )
            .position(x: geo.size.width / 2, y: geo.size.height / 2)
        }
        .accessibilityElement()
        .accessibilityLabel("Colour")
        .accessibilityValue("Hue \(Int(hue * 360)) degrees, saturation \(Int(saturation * 100)) percent")
    }
}
