import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var ble: BLEManager
    @State private var expanded: UUID?
    @State private var scroll = ScrollDepth()

    private var carStatus: CarStatus? { ble.status }

    private var ledColor: Color? {
        guard let s = carStatus, s.isLit else { return nil }
        return s.color
    }

    var body: some View {
        ZStack {
            AppBackground(color: ledColor)
            // The car never moves (no re-layout of the 3D view while scrolling):
            // it sits behind the scroll view, and scrolling only dims it.
            VStack(spacing: 0) {
                Header()
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    .hidden()
                // "-no3d": leave the 3D car out (to compare scrolling performance)
                if ProcessInfo.processInfo.arguments.contains("-no3d") {
                    Color.clear.frame(height: CarView.height)
                } else {
                    CarView(status: carStatus, glow: ledColor)
                        .frame(height: CarView.height)
                        .padding(.horizontal, 12)
                }
                Spacer(minLength: 0)
            }
            ScrollDim(scroll: scroll)
            VStack(spacing: 0) {
                Header()
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                ActionStack(expanded: $expanded, glow: ledColor, scroll: scroll)
                    // banners float over the car, so the list never jumps
                    .overlay(alignment: .top) {
                        Group {
                            if let state = ble.update {
                                UpdateBanner(state: state)
                                    .padding(.horizontal, 16)
                                    .padding(.top, 12)
                                    .transition(.opacity.combined(with: .move(edge: .top)))
                            } else if let problem = ble.pairingProblem {
                                PairingBanner(problem: problem)
                                    .padding(.horizontal, 16)
                                    .padding(.top, 12)
                                    .transition(.opacity.combined(with: .move(edge: .top)))
                            }
                        }
                        .animation(.snappy, value: ble.update)
                        .animation(.snappy, value: ble.pairingProblem)
                    }
            }
        }
        .safeAreaInset(edge: .bottom) {
            SceneBar()
                .padding(.horizontal, 16)
                .padding(.bottom, 4)
        }
        .animation(.easeInOut(duration: 0.6), value: ble.status)
        .onAppear {
            if ProcessInfo.processInfo.arguments.contains("-expand") { expanded = store.actions.first?.id }
        }
        .task {
            // "-animdemo": open and close the first card on a loop (simulator recordings).
            guard ProcessInfo.processInfo.arguments.contains("-animdemo"), let id = store.actions.first?.id else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                withAnimation(.spring(response: 0.42, dampingFraction: 0.88)) { expanded = expanded == id ? nil : id }
            }
        }
    }
}

// MARK: - Scroll dimming

/// The scroll offset, in a reference the scroll view writes and only the dim
/// layer reads, so scrolling doesn't re-evaluate the rest of the screen.
@MainActor @Observable
final class ScrollDepth {
    var offset: CGFloat = 0
}

/// Darkens the car and background as the actions scroll up over them.
private struct ScrollDim: View {
    static let range: CGFloat = 240
    let scroll: ScrollDepth
    var body: some View {
        Color.black
            .opacity(0.72 * scroll.offset / Self.range)
            .ignoresSafeArea()
            .allowsHitTesting(false)
    }
}

// MARK: - Background follows the LEDs, dimmed so content stays readable

private struct AppBackground: View {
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
    @EnvironmentObject private var ble: BLEManager

    var body: some View {
        HStack(alignment: .center) {
            Text("oliverkl")
                .font(.largeTitle.weight(.bold))
            Spacer()
            BoardMenu()
            PowerButton()
        }
    }
}

/// Shown when the app stopped connecting because pairing failed or the
/// board forgot this phone.
private struct PairingBanner: View {
    @EnvironmentObject private var ble: BLEManager
    let problem: BLEManager.PairingProblem

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: problem == .failed ? "lock.trianglebadge.exclamationmark" : "link.badge.plus")
                .font(.system(size: 20, weight: .semibold))
            Text(problem == .failed
                 ? "Pairing failed. Check the PIN and try again."
                 : "Not paired. In Settings › Bluetooth, forget oliverkl, then pair again with the PIN.")
                .font(.subheadline.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(problem == .failed ? "Try again" : "Pair") { ble.retryPairing() }
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .glassEffect(.regular.interactive(), in: .capsule)
                .buttonStyle(.plain)
        }
        .foregroundStyle(.white)
        .padding(16)
        .cardBlur(in: RoundedRectangle(cornerRadius: 20))
    }
}

/// Progress and outcome of a Bluetooth firmware update.
private struct UpdateBanner: View {
    @EnvironmentObject private var ble: BLEManager
    let state: BLEManager.UpdateState

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 20, weight: .semibold))
                    .symbolEffect(.pulse, isActive: busy)
                Text(title)
                    .font(.subheadline.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if !busy {
                    Button("OK") { ble.dismissUpdate() }
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .glassEffect(.regular.interactive(), in: .capsule)
                        .buttonStyle(.plain)
                }
            }
            if case .sending(let f) = state {
                ProgressView(value: f).tint(.white)
            }
        }
        .foregroundStyle(.white)
        .padding(16)
        .cardBlur(in: RoundedRectangle(cornerRadius: 20))
        .animation(.snappy, value: state)
    }

    private var busy: Bool {
        switch state { case .done, .failed: return false; default: return true }
    }
    private var icon: String {
        switch state {
        case .done: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .restarting: return "arrow.clockwise"
        default: return "arrow.down.circle"
        }
    }
    private var title: String {
        switch state {
        case .starting: return "Starting the update…"
        case .sending(let f): return "Updating the board… \(Int(f * 100))%. Keep the app open."
        case .finishing: return "Checking the new firmware…"
        case .restarting: return "Restarting the board…"
        case .done(let v): return "Board updated to \(v)."
        case .failed(let why): return "Update failed. \(why)"
        }
    }
}

/// Board settings: how long it stays awake once the car goes quiet,
/// firmware updates, and forgetting paired phones.
private struct BoardMenu: View {
    @EnvironmentObject private var ble: BLEManager
    @State private var confirmForget = false
    @State private var confirmUpdate = false
    @State private var showLog = false
    @EnvironmentObject private var log: CANLogger
    static let choices = [10, 30, 60, 120, 300]

    var body: some View {
        let current = ble.status?.sleepSeconds
        Menu {
            if let current {
                // inline, so the times sit in this menu instead of a second, stacked one
                Section("Sleep after the car goes quiet") {
                    Picker("Sleep after", selection: Binding(get: { current }, set: { ble.setSleep(seconds: $0) })) {
                        ForEach(Self.choices, id: \.self) { Text(Self.label($0)).tag($0) }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
            } else {
                Text(ble.synced ? "Update the board firmware to change sleep"
                     : ble.link == .connected ? "Connected, loading scenes…" : "Board asleep")
            }
            if ble.staleCharacteristics && ble.boardVersion == nil {
                Section("Firmware") {
                    Text("iPhone has an old copy of the board's settings. Forget oliverkl in Settings › Bluetooth, then reopen the app and pair with the PIN.")
                }
            }
            if let fw = BLEManager.bundledFirmware, let board = ble.boardVersion {
                Section("Firmware \(board)") {
                    if board != fw.version {
                        Button("Update board to \(fw.version)", systemImage: "arrow.down.circle") { confirmUpdate = true }
                            .disabled(!ble.canUpdateFirmware || log.running)
                    } else {
                        Text("Up to date")
                    }
                }
            }
            Section {
                Button(log.running ? "CAN log (recording)" : "CAN log…", systemImage: "waveform.path.ecg") { showLog = true }
                    .disabled(!(ble.isDemo || ble.canLog) && !log.running && log.savedLogs.isEmpty)
            }
            Divider()
            Button("Forget all phones", systemImage: "iphone.slash", role: .destructive) { confirmForget = true }
                .disabled(!ble.synced)
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white.opacity(0.85))
                .frame(width: 52, height: 52)
                .contentShape(Circle())
        }
        // the same Liquid Glass circle as the power button, not the menu's own chrome
        .menuStyle(.button)
        .buttonStyle(.plain)
        .glassEffect(.regular.tint(.white.opacity(0.18)).interactive(), in: .circle)
        .accessibilityLabel("Board settings")
        .sheet(isPresented: $showLog) { CANLogView() }
        .onAppear {  // simulator screenshots: "-demo -canlog" opens the log
            if ble.isDemo, ProcessInfo.processInfo.arguments.contains("-canlog") { showLog = true }
        }
        .confirmationDialog("Update the board?", isPresented: $confirmUpdate, titleVisibility: .visible) {
            Button("Update to \(BLEManager.bundledFirmware?.version ?? "")") { ble.updateFirmware() }
        } message: {
            Text("Keep the app open and the phone near the board; it takes about a minute. "
                 + "If anything goes wrong, the board keeps its current firmware.")
        }
        .confirmationDialog("Forget all phones?", isPresented: $confirmForget, titleVisibility: .visible) {
            Button("Forget all phones", role: .destructive) { ble.forgetAllPhones() }
        } message: {
            Text("The board removes every paired phone, this one included. Then forget oliverkl in Settings › Bluetooth and pair again with the PIN.")
        }
    }

    static func label(_ s: Int) -> String { s < 60 ? "\(s) seconds" : s == 60 ? "1 minute" : "\(s / 60) minutes" }
}

/// Auto / off. While the board can't be reached (deep sleep turns its radio
/// off) the button shows a moon and can't be pressed.
private struct PowerButton: View {
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var ble: BLEManager

    var body: some View {
        let asleep = ble.link != .connected
        let on = store.autoMode && ble.synced
        Button {
            store.autoMode.toggle()
        } label: {
            Image(systemName: asleep ? "moon.zzz.fill" : "power")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(on ? Color.white : Color.white.opacity(0.45))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 52, height: 52)
        }
        .buttonStyle(.plain)
        .disabled(!ble.synced)
        .glassEffect(on ? .regular.tint(.white.opacity(0.18)).interactive() : .regular.interactive(), in: .circle)
        .sensoryFeedback(.impact(weight: .medium), trigger: store.autoMode)
        .animation(.snappy, value: asleep)
        .accessibilityLabel(asleep ? "Board asleep" : (on ? "Lights follow actions. Turn off" : "Lights off. Follow actions"))
    }
}

// MARK: - Car + action stack (one scroll view)

private struct ActionStack: View {
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var ble: BLEManager
    @Binding var expanded: UUID?
    let glow: Color?
    let scroll: ScrollDepth
    @State private var confirmClear = false
    @State private var dragging: UUID?

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                // a window onto the car behind
                Color.clear
                    .frame(height: CarView.height)

                if ble.synced {
                    liveStack
                } else {
                    skeleton
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
            .animation(.snappy, value: dragging)
            .animation(.easeInOut(duration: 0.35), value: ble.synced)
        }
        // clamped to the dimming range: once fully dimmed, scrolling updates nothing
        .onScrollGeometryChange(for: CGFloat.self) { min(ScrollDim.range, max(0, $0.contentOffset.y + $0.contentInsets.top)) } action: { _, y in
            scroll.offset = y
        }
        .scrollIndicators(.hidden)
        // "-scrolltest": start scrolled down (simulator screenshots)
        .defaultScrollAnchor(ProcessInfo.processInfo.arguments.contains("-scrolltest") ? .center : .top)
        // A drop outside any card still ends the drag.
        .onDrop(of: [.text], delegate: EndDrag(dragging: $dragging))
    }

    /// Last-known scenes while the board is asleep (no shimmer) or still
    /// sending its scenes (shimmer). Nothing responds to touch.
    private var skeleton: some View {
        let cached = store.actions.isEmpty ? Store.placeholderActions : store.actions
        let loading = ble.link == .connected
        return VStack(spacing: 12) {
            HStack {
                Label(ble.pairingProblem != nil ? "Not connected"
                        : loading ? "Loading scenes" : "Board asleep · open a door to wake it",
                      systemImage: ble.pairingProblem != nil ? "lock.fill"
                        : loading ? "arrow.down.circle" : "moon.zzz.fill")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .unredacted()
                Spacer()
                Text("Clear all")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .cardBlur(in: .capsule)
            }
            ForEach(cached) { a in
                ActionCard(action: .constant(a), isActive: false, isExpanded: false,
                           toggle: {}, duplicate: {}, delete: {})
            }
        }
        .environment(\.showsLoadingShimmer, ble.link == .connected)
        .redacted(reason: .placeholder)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(loading ? "Loading scenes from the board" : "Board asleep. Editing is available once it wakes.")
        .transition(.opacity)
    }

    @ViewBuilder
    private var liveStack: some View {
                HStack {
                    Spacer()
                    Button("Clear all", role: .destructive) { confirmClear = true }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white.opacity(store.actions.isEmpty ? 0.3 : 0.85))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .cardBlur(in: .capsule)       // same blur as the cards
                        .buttonStyle(.plain)
                        .disabled(store.actions.isEmpty)
                        .confirmationDialog("Clear all actions in this scene?", isPresented: $confirmClear,
                                            titleVisibility: .visible) {
                            Button("Clear all", role: .destructive) { withAnimation(.snappy) { store.clearActions() } }
                        }
                }

                // The board's "routine n is on" only maps onto card n when it is
                // reporting this scene and holds the same list (an edit may
                // still be on its way).
                let sel = store.selected
                let boardHasThisList = ble.isDemo || ble.status?.activeScene == sel
                    && sel < ble.boardTimings.count
                    && ble.boardTimings[sel] == store.actions.map { BLEManager.timing($0.wire) }
                ForEach($store.presets[store.selected].actions) { $action in
                    let id = action.id
                    let index = store.actions.firstIndex(where: { $0.id == id }) ?? 0
                    ActionCard(action: $action,
                               isActive: boardHasThisList && ble.status?.activeIndex == index && store.autoMode,
                               isExpanded: expanded == id,
                               toggle: { withAnimation(.spring(response: 0.42, dampingFraction: 0.88)) {
                                   expanded = expanded == id ? nil : id
                               } },
                               duplicate: { withAnimation(.snappy) { store.duplicate(id) } },
                               delete: { withAnimation(.snappy) { store.delete(id) } })
                        .opacity(dragging == id ? 0.35 : 1)
                        .scaleEffect(dragging == id ? 0.97 : 1)
                        // Long-press to lift, drag over other cards to reorder.
                        .onDrag {
                            dragging = id
                            return NSItemProvider(object: id.uuidString as NSString)
                        }
                        .onDrop(of: [.text], delegate: ReorderDrop(target: id, dragging: $dragging, store: store))
                        .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
                }

                if store.actions.count < Store.maxActions {
                    Button {
                        withAnimation(.spring(response: 0.42, dampingFraction: 0.88)) {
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
                    .cardBlur(in: RoundedRectangle(cornerRadius: 22))
                    .accessibilityLabel("Add action")
                }
    }
}

/// Moves the dragged card into the hovered card's slot as soon as it enters.
private struct ReorderDrop: DropDelegate {
    let target: UUID
    @Binding var dragging: UUID?
    let store: Store

    func dropEntered(info: DropInfo) {
        guard let d = dragging, d != target,
              let from = store.actions.firstIndex(where: { $0.id == d }),
              let to = store.actions.firstIndex(where: { $0.id == target }) else { return }
        withAnimation(.snappy) {
            store.move(from: IndexSet(integer: from), to: to > from ? to + 1 : to)
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }

    func performDrop(info: DropInfo) -> Bool {
        dragging = nil
        return true
    }
}

private struct EndDrag: DropDelegate {
    @Binding var dragging: UUID?
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }
    func performDrop(info: DropInfo) -> Bool {
        dragging = nil
        return true
    }
}

// MARK: - Scenes:  [−]  1 2 3  [+]

private struct SceneBar: View {
    @EnvironmentObject private var store: Store
    @Namespace private var ns
    @State private var confirmRemove = false

    @EnvironmentObject private var ble: BLEManager

    var body: some View {
        bar
            .redacted(reason: ble.synced ? [] : .placeholder)
            .allowsHitTesting(ble.synced)
    }

    private var bar: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                circleButton("minus", label: "Remove scene", enabled: store.presets.count > 1) { confirmRemove = true }
                    .confirmationDialog("Remove scene \(store.selected + 1)?", isPresented: $confirmRemove,
                                        titleVisibility: .visible) {
                        Button("Remove", role: .destructive) { withAnimation(.snappy) { store.removeActiveScene() } }
                    }

                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(store.presets.indices, id: \.self) { i in
                                scene(i).id(i)
                            }
                        }
                        .padding(.horizontal, 2)
                    }
                    .scrollClipDisabled()
                    .onChange(of: store.selected) { withAnimation { proxy.scrollTo(store.selected, anchor: .center) } }
                }
                .frame(height: 44)
                .fixedSize(horizontal: store.presets.count <= 4, vertical: false)

                circleButton("plus", label: "New scene", enabled: store.presets.count < Store.maxScenes) {
                    withAnimation(.snappy) { store.addScene() }
                }
            }
        }
    }

    private func scene(_ i: Int) -> some View {
        let selected = store.selected == i
        return Button {
            withAnimation(.snappy) { store.selected = i }
        } label: {
            Text("\(i + 1)")
                .font(.headline.weight(selected ? .bold : .medium))
                .foregroundStyle(.white.opacity(selected ? 1 : 0.6))
                .frame(width: 52, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .glassEffect(selected ? .regular.tint(.white.opacity(0.22)).interactive() : .regular.interactive(), in: .capsule)
        .glassEffectID(i, in: ns)
        .sensoryFeedback(.selection, trigger: selected)
        .accessibilityLabel("Scene \(i + 1)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func circleButton(_ symbol: String, label: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(.white.opacity(enabled ? 0.9 : 0.3))
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel(label)
    }
}
