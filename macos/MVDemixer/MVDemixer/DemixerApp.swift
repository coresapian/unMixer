import SwiftUI

/// Shared app-level state: which source the embedded mixer shows, and
/// which main-window tab is selected. Tab tags: 0 = Demix, 1 = Library,
/// 2 = Mixer, 3 = History (Feature 4: persisted backend jobs + health). Mix buttons set mixerSource and jump to the Mixer tab, so
/// the mixer lives in the main window instead of a separate popup window.
final class AppState: ObservableObject {
    @Published var mixerSource: MixSource?
    @Published var selectedTab = 0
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
                TabView(selection: $appState.selectedTab) {
                    ContentView()
                        .environmentObject(backend)
                        .environmentObject(appState)
                        .environmentObject(auth)
                        .environmentObject(persistence)
                        .tabItem { Label("Demix", systemImage: "film") }
                        .tag(0)
                    LibraryView()
                        .environmentObject(appState)
                        .environmentObject(auth)
                        .environmentObject(persistence)
                        .tabItem { Label("Library", systemImage: "square.stack") }
                        .tag(1)
                    // Feature 4: History reads the backend's persisted
                    // registry (jobs.json), so it survives restarts;
                    // its header also opens the Health panel.
                    HistoryView()
                        .environmentObject(appState)
                        .tabItem { Label("History", systemImage: "clock.arrow.circlepath") }
                        .tag(3)
                    Group {
                        if let source = appState.mixerSource {
                            MixerView(source: source)
                                .id(source.id)
                        } else {
                            VStack(spacing: 12) {
                                Image(systemName: "waveform")
                                    .font(.system(size: 48))
                                    .foregroundStyle(.secondary)
                                Text("No mix selected").font(.title2)
                                Text("Demix a video, then tap Mix on a finished job, or open one from the Library.")
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .padding()
                        }
                    }
                    .tabItem { Label("Mixer", systemImage: "slider.horizontal.3") }
                    .tag(2)
                }
                .frame(minWidth: 900, minHeight: 620)
            }
        }
    }
}
