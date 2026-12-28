import SwiftUI

@main
struct CarLightsApp: App {
    // "-demo" launch argument: fake board + sample actions (simulator screenshots).
    private static let demo = ProcessInfo.processInfo.arguments.contains("-demo")
    @StateObject private var store = Store(demo: CarLightsApp.demo)
    @StateObject private var ble = BLEManager(demo: CarLightsApp.demo)

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
                .environmentObject(ble)
                .preferredColorScheme(.dark)
                .onAppear {
                    ble.setMode(auto: store.autoMode)
                    ble.setRoutines(store.actions)
                }
                .onChange(of: store.presets) { ble.setRoutines(store.actions) }
                .onChange(of: store.selected) { ble.setRoutines(store.actions) }
                .onChange(of: store.autoMode) { ble.setMode(auto: store.autoMode) }
        }
    }
}
