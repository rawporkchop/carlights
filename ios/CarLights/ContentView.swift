import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var ble: BLEManager
    @State private var expanded: UUID?

    private var ledColor: Color? {
        guard let s = ble.status, s.isLit else { return nil }
        return s.color
    }

    var body: some View {
        ZStack {
            Background(color: ledColor)
            VStack(spacing: 0) {
                Header()
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                CarView(status: ble.status, glow: ledColor)
                    .frame(height: 225)
                    .padding(.horizontal, 12)
                ActionStack(expanded: $expanded)
            }
        }
        .safeAreaInset(edge: .bottom) {
            PresetBar()
                .padding(.bottom, 4)
        }
        .animation(.easeInOut(duration: 0.6), value: ble.status)
        .onAppear {
            if ProcessInfo.processInfo.arguments.contains("-expand") { expanded = store.actions.first?.id }
        }
    }
}

// MARK: - Background follows the LEDs, dimmed so content stays readable

private struct Background: View {
    let color: Color?

    var body: some View {
        ZStack {
            Color.black
            if let color {
                LinearGradient(colors: [color.opacity(0.55), color.opacity(0.28), color.opacity(0.12)],
                               startPoint: .top, endPoint: .bottom)
                RadialGradient(colors: [color.opacity(0.35), .clear], center: .init(x: 0.5, y: 0.22),
                               startRadius: 10, endRadius: 320)
            }
        }
        .ignoresSafeArea()
    }
}

// MARK: - Header

private struct Header: View {
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var ble: BLEManager

    var body: some View {
        HStack(alignment: .center) {
            Text("CarLights")
                .font(.largeTitle.weight(.bold))
            Circle()
                .fill(ble.link == .connected ? Color.green : Color.orange)
                .frame(width: 7, height: 7)
                .opacity(ble.link == .connected ? 0.9 : 0.7)
                .contextMenu {
                    Button("Forget board", systemImage: "xmark.circle", role: .destructive) { ble.forgetDevice() }
                }
            Spacer()
            PowerButton()
        }
    }
}

private struct PowerButton: View {
    @EnvironmentObject private var store: Store

    var body: some View {
        let on = store.autoMode
        Button {
            store.autoMode.toggle()
        } label: {
            Image(systemName: "power")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(on ? Color.white : Color.white.opacity(0.45))
                .frame(width: 52, height: 52)
        }
        .buttonStyle(.plain)
        .glassEffect(on ? .regular.tint(.white.opacity(0.18)).interactive() : .regular.interactive(), in: .circle)
        .sensoryFeedback(.impact(weight: .medium), trigger: on)
        .accessibilityLabel(on ? "Lights follow actions. Turn off" : "Lights off. Follow actions")
    }
}

// MARK: - Action stack

private struct ActionStack: View {
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var ble: BLEManager
    @Binding var expanded: UUID?

    var body: some View {
        List {
            ForEach($store.presets[store.selected].actions) { $action in
                let index = store.actions.firstIndex(where: { $0.id == action.id }) ?? 0
                ActionCard(action: $action,
                           isActive: ble.status?.activeIndex == index && store.autoMode,
                           isExpanded: expanded == action.id,
                           toggle: { withAnimation(.snappy) { expanded = expanded == action.id ? nil : action.id } },
                           duplicate: { withAnimation { store.duplicate(action.id) } },
                           delete: { withAnimation { store.delete(action.id) } })
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
            }
            .onMove { store.move(from: $0, to: $1) }

            if store.actions.count < Store.maxActions {
                Button {
                    withAnimation(.snappy) {
                        store.addAction()
                        expanded = store.actions.last?.id
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 20, weight: .semibold))
                        .frame(maxWidth: .infinity, minHeight: 52)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 22))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                .accessibilityLabel("Add action")
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, 0)
    }
}

// MARK: - Presets

private struct PresetBar: View {
    @EnvironmentObject private var store: Store
    @Namespace private var ns

    var body: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                ForEach(0..<Store.presetCount, id: \.self) { i in
                    let selected = store.selected == i
                    let empty = store.presets[i].actions.isEmpty
                    Button {
                        withAnimation(.snappy) { store.selected = i }
                    } label: {
                        Text("\(i + 1)")
                            .font(.headline.weight(selected ? .bold : .medium))
                            .foregroundStyle(.white.opacity(selected ? 1 : (empty ? 0.35 : 0.7)))
                            .frame(width: 56, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .glassEffect(selected ? .regular.tint(.white.opacity(0.22)).interactive() : .regular.interactive(),
                                 in: .capsule)
                    .glassEffectID(i, in: ns)
                    .contextMenu {
                        Button("Clear", systemImage: "trash", role: .destructive) { store.clearPreset(i) }
                            .disabled(empty)
                    }
                    .sensoryFeedback(.selection, trigger: selected)
                    .accessibilityLabel("Preset \(i + 1)\(empty ? ", empty" : "")")
                }
            }
        }
    }
}
