import SwiftUI

/// Shared app-level state: which job the mixer window shows.
final class AppState: ObservableObject {
    @Published var mixerJob: DemixJob?
}

@main
struct DemixerApp: App {
    @StateObject private var backend = BackendManager.shared
    @StateObject private var appState = AppState()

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
            ContentView()
                .environmentObject(backend)
                .environmentObject(appState)
        }
        WindowGroup("Mixer", id: "mixer") {
            if let job = appState.mixerJob {
                MixerView(job: job)
                    .id(job.id)
            } else {
                Text("No job selected").padding()
            }
        }
        .defaultSize(width: 620, height: 720)
    }
}
