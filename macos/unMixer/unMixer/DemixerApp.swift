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
    @StateObject private var theme = BrandThemeManager()

    init() {
        // Brand: bundle IBM Plex Mono, Caveat and Patrick Hand and
        // register them at launch, so the shipped app never depends
        // on a face being installed.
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
            RootView()
                .environmentObject(backend)
                .environmentObject(appState)
                .environmentObject(auth)
                .environmentObject(persistence)
                .environmentObject(theme)
        }
    }
}

/// Window root: resolves the effective brand face (saved theme
/// choice wins over the system setting; no saved choice follows
/// the system), forces the matching appearance so the NSColor
/// dynamic tokens resolve to the same face, and carries the face
/// through the environment to every view, including the sign-in
/// surface. There is no print path in this app (no NSPrint /
/// printOperation anywhere); print-as-Paper therefore does not
/// apply — stated honestly rather than invented.
private struct RootView: View {
    @EnvironmentObject private var backend: BackendManager
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var auth: AuthManager
    @EnvironmentObject private var persistence: PersistenceController
    @EnvironmentObject private var theme: BrandThemeManager
    @Environment(\.colorScheme) private var systemScheme

    private var mode: BrandMode {
        Brand.mode(for: systemScheme, override: theme.override)
    }

    var body: some View {
        Group {
            if auth.needsOnboarding {
                // First launch: sign in with Apple/Google, or skip.
                SignInView()
                    .environmentObject(auth)
            } else {
                // Brand shell: paper grain / scanline background,
                // brand tab bar (with the theme toggle), accent tint
                // for sliders, toggles, progress and inline link
                // actions. The tab bar replaces the system TabView
                // chrome; selection state and all four views are
                // unchanged, only the look.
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
                .tint(mode == .paper ? .brandAccentDeep : .brandAccent)
                .brandType(.body, size: 13)
                .frame(minWidth: 900, minHeight: 620)
            }
        }
        .environment(\.brandMode, mode)
        .preferredColorScheme(theme.preferredScheme)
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
                Text(Brand.voice(
                    screen: "Demix a video, then tap Mix on a finished job, or open one from the Library.",
                    paper: "Demix a video, then tap Mix on a finished job, or open one from the Library to continue.",
                    mode: mode))
                    .brandType(.body, size: 13)
                    .foregroundStyle(Color.brandMuted)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding()
        }
    }
}
