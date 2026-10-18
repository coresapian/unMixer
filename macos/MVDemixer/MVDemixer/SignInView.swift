import AuthenticationServices
import SwiftUI

/// First-launch gate: sign in with Apple or Google, or skip.
/// First sign-in IS sign-up — Apple/Google own identity, there is no
/// separate registration flow.
struct SignInView: View {
    @EnvironmentObject private var auth: AuthManager
    @State private var busy = false
    @State private var errorText: String?

    var body: some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "waveform.circle.fill")
                .font(.system(size: 64))
                .foregroundStyle(.tint)
            Text("MVDemixer")
                .font(.largeTitle).fontWeight(.bold)
            Text("Split any video's audio into dialog, music, and effects — right on your Mac.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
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
                        .font(.headline).fontWeight(.black)
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(Color(red: 0.26, green: 0.52, blue: 0.96)))
                    Text("Continue with Google")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .disabled(busy)

            if busy { ProgressView().scaleEffect(0.8) }

            if let errorText {
                Text(errorText)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
            }

            Button("Continue without signing in") {
                auth.skipSignIn()
            }
            .buttonStyle(.link)
            .foregroundStyle(.secondary)

            Spacer()
            Text("Your demixes stay on your Mac. Signing in is optional.")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding(40)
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
            .buttonStyle(.link)
            .help("Sign in with Apple or Google")
        }
    }
}
