import SwiftUI

/// Shared app-level state: which source the mixer window shows.
final class AppState: ObservableObject {
    @Published var mixerSource: MixSource?
}

@main
struct DemixerApp: App {
    @StateObject private var backend = BackendManager.shared
    @StateObject private var appState = AppState()
    @StateObject private var auth = AuthManager.shared
    @StateObject private var persistence = PersistenceController.shared

    init() {
        _ = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { _ in
            BackendManager.shared.shutdown()
        }
    }

    var body: some Scene {
        WindowGroup {
            if auth.needsOnboarding {
                // First launch: sign in with Apple/Google, or skip.
                SignInView()
                    .environmentObject(auth)
            } else {
                TabView {
                    ContentView()
                        .environmentObject(backend)
                        .environmentObject(appState)
                        .environmentObject(auth)
                        .environmentObject(persistence)
                        .tabItem { Label("Demix", systemImage: "film") }
                    LibraryView()
                        .environmentObject(appState)
                        .environmentObject(auth)
                        .environmentObject(persistence)
                        .tabItem { Label("Library", systemImage: "square.stack") }
                }
            }
        }
        WindowGroup("Mixer", id: "mixer") {
            if let source = appState.mixerSource {
                MixerView(source: source)
                    .id(source.id)
            } else {
                Text("No job selected").padding()
            }
        }
        .defaultSize(width: 620, height: 720)
    }
}
