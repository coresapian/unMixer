import AuthenticationServices
import SwiftUI

/// First-launch gate: sign in with Apple or Google, or skip.
/// First sign-in IS sign-up — Apple/Google own identity, there is no
/// separate registration flow.
///
/// Brand masthead: the coresapian inc. brandline with one blinking block
/// cursor at the point of address, the four-rune masthead strip, the
/// AppLogo (artwork untouched), and the unMixer title. Company name stays
/// lowercase "coresapian inc." everywhere, including inside uppercase
/// surroundings; the product name stays "unMixer", never uppercased.
struct SignInView: View {
    @EnvironmentObject private var auth: AuthManager
    @Environment(\.colorScheme) private var scheme
    @State private var busy = false
    @State private var errorText: String?

    var body: some View {
        ZStack {
            BrandBackground().ignoresSafeArea()
            VStack(spacing: 18) {
                // Masthead card: 3px accent top edge, surface fill,
                // 1px line border.
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 0) {
                        Text("ᛉ ")
                            .foregroundStyle(Color.brandAccent)
                        Text("coresapian inc.")
                            .foregroundStyle(Color.brandAccent)
                        Text(" // UNMIXER")
                            .foregroundStyle(Color.brandAccent)
                        BrandCursor()
                    }
                    .font(.brand(size: 11, weight: .medium))
                    .tracking(1.2)
                    HStack(spacing: 16) {
                        Image("AppLogo")
                            .resizable()
                            .frame(width: 64, height: 64)
                            .clipShape(RoundedRectangle(cornerRadius: 0))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("unMixer")
                                .font(.brand(size: 32, weight: .bold))
                                .foregroundStyle(Color.brandAccentDeep)
                                .shadow(
                                    color: Color.brandAccent.opacity(
                                        scheme == .dark ? 0.38 : 0.18),
                                    radius: 8, x: 0, y: 0)
                        }
                    }
                    Text("Split any video's audio into dialog, music, and effects — right on your Mac.")
                        .font(.brand(size: 13))
                        .foregroundStyle(Color.brandMuted)
                }
                .padding(20)
                .brandMasthead()
                .overlay(alignment: .topTrailing) {
                    // Masthead rune strip: four runes at most, beside
                    // text labels everywhere else — never load-bearing.
                    Text("ᛉ ᛟ ᚠ ᛏ")
                        .font(.brand(size: 11))
                        .tracking(5)
                        .foregroundStyle(Color.brandAccent.opacity(0.6))
                        .padding(.top, 9)
                        .padding(.trailing, 18)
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
                            .font(.brand(size: 14, weight: .bold))
                            .foregroundStyle(Color.brandText)
                            .frame(width: 28, height: 28)
                            .background(Color.brandSurface2)
                            .cornerRadius(0)
                            .overlay(
                                RoundedRectangle(cornerRadius: 0)
                                    .stroke(Color.brandLine, lineWidth: 1))
                        Text("Continue with Google")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.brandSecondary)
                .disabled(busy)

                if busy { ProgressView().scaleEffect(0.8) }

                if let errorText {
                    Text(errorText)
                        .font(.brand(size: 12))
                        .foregroundStyle(Color.brandSignal)
                        .multilineTextAlignment(.center)
                }

                Button("Continue without signing in") {
                    auth.skipSignIn()
                }
                .buttonStyle(.brandSecondary)
                .disabled(busy)

                Spacer()
                Text("Your demixes stay on your Mac. Signing in is optional.")
                    .font(.brand(size: 11))
                    .foregroundStyle(Color.brandMuted)
            }
            .padding(40)
        }
        .tint(.brandAccent)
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
