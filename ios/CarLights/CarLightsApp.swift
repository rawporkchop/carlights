import SwiftUI

@main
struct CarLightsApp: App {
    // "-demo" launch argument: fake board + sample actions (simulator screenshots).
    private static let demo = ProcessInfo.processInfo.arguments.contains("-demo")
    @StateObject private var store = Store(demo: CarLightsApp.demo)
    @StateObject private var ble = BLEManager(demo: CarLightsApp.demo)
    @StateObject private var log = CANLogger()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
                .environmentObject(ble)
                .environmentObject(log)
                .preferredColorScheme(.dark)
                .onAppear {
                    log.attach(ble)
                    // The board is the source of truth: whatever it reports replaces the local copy.
                    ble.onBoardState = { [store] presets, selected, autoMode in
                        store.applyBoard(presets: presets, selected: selected, autoMode: autoMode)
                    }
                }
                .onChange(of: store.presets) { sync() }
                .onChange(of: store.selected) { sync() }
                .onChange(of: store.autoMode) { sync() }
                .onChange(of: phase) { _, p in if p != .active { store.saveNow() } }
        }
    }

    private func sync() {
        ble.sync(presets: store.presets, selected: store.selected, autoMode: store.autoMode)
    }
}
