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
        // Brand: bundle IBM Plex Mono and register it at launch, so the
        // shipped app never depends on the font being installed.
        Brand.registerFonts()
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
                // Brand shell: paper grid / scanline background, brand
                // tab bar, accent tint for sliders, toggles, progress
                // and inline link actions. The tab bar replaces the
                // system TabView chrome; selection state and all four
                // views are unchanged, only the look.
                ZStack {
                    BrandBackground().ignoresSafeArea()
                    VStack(spacing: 0) {
                        BrandTabBar(selection: $appState.selectedTab)
                            .padding(.horizontal, 12)
                            .padding(.top, 12)
                            .padding(.bottom, 8)
                        mainTabContent
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .tint(.brandAccent)
                .font(.brand(size: 13))
                .frame(minWidth: 900, minHeight: 620)
            }
        }
    }

    @ViewBuilder
    private var mainTabContent: some View {
        switch appState.selectedTab {
        case 0:
            ContentView()
                .environmentObject(backend)
                .environmentObject(appState)
                .environmentObject(auth)
                .environmentObject(persistence)
        case 1:
            LibraryView()
                .environmentObject(appState)
                .environmentObject(auth)
                .environmentObject(persistence)
        case 3:
            HistoryView()
                .environmentObject(appState)
        case 2:
            mixerTab
        default:
            ContentView()
                .environmentObject(backend)
                .environmentObject(appState)
                .environmentObject(auth)
                .environmentObject(persistence)
        }
    }

    @ViewBuilder
    private var mixerTab: some View {
        if let source = appState.mixerSource {
            MixerView(source: source)
                .id(source.id)
        } else {
            VStack(spacing: 12) {
                Image(systemName: "waveform")
                    .font(.system(size: 48))
                    .foregroundStyle(Color.brandMuted)
                BrandHeading("No mix selected")
                Text("Demix a video, then tap Mix on a finished job, or open one from the Library.")
                    .font(.brand(size: 13))
                    .foregroundStyle(Color.brandMuted)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding()
        }
    }
}
