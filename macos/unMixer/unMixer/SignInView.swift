import AuthenticationServices
import SwiftUI

/// First-launch gate: sign in with Apple or Google, or skip.
/// First sign-in IS sign-up — Apple/Google own identity, there is no
/// separate registration flow.
///
/// Brand masthead: the fixed coresapian inc. lockup (triangles mark,
/// lowercase wordmark, exact tagline "Protect the CORE", one guard
/// rune ᛉ beside the wordmark, one blinking block cursor at the
/// point of address), the unMixer title, and the theme toggle.
/// The old four-rune strip (ᛉ ᛟ ᚠ ᛏ) is removed: Othala
/// (story/archive) has no meaning at an authorization gate, and a
/// strip with no labels cannot carry meaning. The AppLogo waveform
/// artwork is not the bible mark and is no longer used here; the
/// asset file itself is untouched.
struct SignInView: View {
    @EnvironmentObject private var auth: AuthManager
    @Environment(\.brandMode) private var mode
    @State private var busy = false
    @State private var errorText: String?

    var body: some View {
        ZStack {
            BrandBackground().ignoresSafeArea()
            VStack(spacing: 18) {
                // Masthead card: 3px accent top edge, surface fill,
                // mode border, sketch radius + slight rotation on Paper.
                VStack(alignment: .leading, spacing: 12) {
                    BrandLockup()
                    Text("unMixer")
                        .brandType(.display, size: 32, weight: .bold)
                        .foregroundStyle(Color.brandAccentDeep)
                        .shadow(
                            color: Color.brandAccent.opacity(
                                mode == .screen ? 0.38 : 0),
                            radius: 8, x: 0, y: 0)
                    Text(Brand.voice(
                        screen: "Split any video's audio into dialog, music, and effects — right on your Mac.",
                        paper: "Any video's audio can be split into dialog, music, and effects, right on your Mac.",
                        mode: mode))
                        .brandType(.body, size: 13)
                        .foregroundStyle(Color.brandMuted)
                }
                .padding(20)
                .brandMasthead()

                // Theme toggle on the sign-in surface too, so every
                // surface offers the manual Paper/Screen choice.
                HStack {
                    Spacer()
                    BrandThemeToggle()
                    Spacer()
                }

                Spacer()

                SignInWithAppleButton(.signIn) { request in
                    request.requestedScopes = [.email, .fullName]
                } onCompletion: { result in
                    Task {
                        busy = true
                        defer { busy = false }
                        do {
                            try auth.handleAppleAuthorization(result)
                        } catch {
                            errorText = error.localizedDescription
                        }
                    }
                }
                .signInWithAppleButtonStyle(.black)
                .frame(height: 44)
                .disabled(busy)

                Button {
                    Task {
                        busy = true
                        defer { busy = false }
                        do {
                            try await auth.signInWithGoogle()
                        } catch {
                            errorText = error.localizedDescription
                        }
                    }
                } label: {
                    HStack {
                        Text("G")
                            .brandType(.label, size: 14, weight: .bold)
                            .foregroundStyle(Color.brandText)
                            .frame(width: 28, height: 28)
                            .background(Color.brandSurface2)
                            .overlay(BrandBorder(radii: .s))
                        Text("Continue with Google")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.brandSecondary)
                .disabled(busy)

                if busy { ProgressView().scaleEffect(0.8) }

                if let errorText {
                    Text(errorText)
                        .brandType(.small, size: 12)
                        .foregroundStyle(Color.brandSignal)
                        .multilineTextAlignment(.center)
                }

                Button("Continue without signing in") {
                    auth.skipSignIn()
                }
                .buttonStyle(.brandSecondary)
                .disabled(busy)

                Spacer()
                Text(Brand.voice(
                    screen: "Your demixes stay on your Mac. Signing in is optional.",
                    paper: "Your demixes stay on your Mac, and signing in is optional.",
                    mode: mode))
                    .brandType(.small, size: 11)
                    .foregroundStyle(Color.brandMuted)
            }
            .padding(40)
        }
        .tint(mode == .paper ? .brandAccentDeep : .brandAccent)
        .frame(minWidth: 440, minHeight: 560)
    }
}

/// Small account indicator for the main window toolbar.
struct AccountStatusView: View {
    @EnvironmentObject private var auth: AuthManager

    var body: some View {
        if let session = auth.session {
            Menu {
                Text(session.displayName ?? session.email ?? session.userID)
                Button("Sign out") { auth.signOut() }
            } label: {
                Label(session.displayName ?? session.email ?? "Account",
                      systemImage: "person.circle")
            }
            .menuStyle(.borderlessButton)
            .help("Signed in with \(session.provider == "apple" ? "Apple" : "Google")")
        } else {
            Button {
                auth.presentSignInAgain()
            } label: {
                Label("Sign in", systemImage: "person.circle")
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.brandMuted)
            .help("Sign in with Apple or Google")
        }
    }
}
