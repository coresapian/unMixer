import AuthenticationServices
import CryptoKit
import Foundation
import Security

// MARK: - Configuration (: fill these in)

/// Google OAuth client ID.
/// : Google Cloud Console → APIs & Services → Credentials → Create
/// Credentials → OAuth client ID → application type "iOS" (Google's type for
/// Apple platforms). Add "com.coresapian.unMixer:/oauth2redirect" as an
/// authorized redirect URI, then paste the client ID here.
let GOOGLE_CLIENT_ID = "180766485188-jl6v70rgfihp23nnjiqmnvt3j4fu21kr.apps.googleusercontent.com"

/// Must match the CFBundleURLTypes entry wired via INFOPLIST_KEY_CFBundleURLTypes.
/// NOTE: the authorized redirect URI in Google Cloud Console must also be
/// updated to "com.coresapian.unMixer:/oauth2redirect" — sign-in keeps
/// failing until the console entry matches this scheme.
let GOOGLE_REDIRECT_URI = "com.coresapian.unMixer:/oauth2redirect"
private let GOOGLE_CALLBACK_SCHEME = "com.coresapian.unMixer"

// MARK: - Session

/// A signed-in user. Stored in the Keychain; first sign-in IS sign-up
/// (there is no separate registration flow — Apple/Google own identity).
struct AuthSession: Codable {
    var provider: String   // "apple" | "google"
    var userID: String     // stable per provider
    var email: String?
    var displayName: String?
    var idToken: String?   // Apple's identityToken / Google's id_token
    var expiresAt: Double? // Google id_token exp (unix seconds); for Apple a
                           // local 7-day session expiry set at sign-in (round 2)
}

enum AuthError: LocalizedError {
    case notConfigured(String)
    case cancelled
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured(let m): return m
        case .cancelled: return "Sign-in was cancelled."
        case .failed(let m): return m
        }
    }
}

// MARK: - AuthManager

/// Client-side auth (no server). Session lives in the Keychain; sign-out
/// wipes it. Plain class with main-thread discipline, matching the rest of
/// the project's hand-written Swift (see BackendManager).
final class AuthManager: ObservableObject {
    static let shared = AuthManager()

    /// The signed-in session, or nil.
    @Published private(set) var session: AuthSession?
    /// Drives the first-launch sign-in gate. Set once the user signs in OR
    /// taps "Continue without signing in".
    @Published private(set) var didCompleteOnboarding: Bool

    var needsOnboarding: Bool { !didCompleteOnboarding }

    private let onboardingKey = "unMixer.didCompleteOnboarding"
    private let keychainService = "com.coresapian.unMixer.auth"
    private let keychainAccount = "session"

    /// Retained for the lifetime of an in-flight Google web-auth session.
    private var currentWebAuthSession: ASWebAuthenticationSession?

    private init() {
        didCompleteOnboarding = UserDefaults.standard.bool(forKey: onboardingKey)
        session = loadSession()
        // A Keychain session without completed onboarding shouldn't happen,
        // but if it does, treat it as signed in.
        if session != nil, !didCompleteOnboarding {
            didCompleteOnboarding = true
        }
    }

    // MARK: - Keychain

    private func keychainQuery() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: keychainService,
         kSecAttrAccount as String: keychainAccount]
    }

    private func loadSession() -> AuthSession? {
        var query = keychainQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let session = try? JSONDecoder().decode(AuthSession.self, from: data) else { return nil }
        // Stored sessions are re-validated on restore: an expired Google
        // session is not restored as signed-in (the user signs in again).
        // The signature was verified at sign-in; only the expiry can have
        // changed since, so the expiry check is the part that matters here.
        if let exp = session.expiresAt, exp <= Date().timeIntervalSince1970 {
            clearKeychain()
            return nil
        }
        return session
    }

    private func saveSession(_ s: AuthSession) {
        guard let data = try? JSONEncoder().encode(s) else { return }
        SecItemDelete(keychainQuery() as CFDictionary)
        var query = keychainQuery()
        query[kSecValueData as String] = data
        // kSecAttrAccessibleAfterFirstUnlock keeps background refresh working;
        // this app has none, but it's the conventional default.
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(query as CFDictionary, nil)
    }

    private func clearKeychain() {
        SecItemDelete(keychainQuery() as CFDictionary)
    }

    // MARK: - Sign out / skip

    func signOut() {
        clearKeychain()
        session = nil
    }

    func skipSignIn() {
        UserDefaults.standard.set(true, forKey: onboardingKey)
        didCompleteOnboarding = true
    }

    /// Re-opens the sign-in gate (for users who skipped the first time).
    func presentSignInAgain() {
        UserDefaults.standard.set(false, forKey: onboardingKey)
        didCompleteOnboarding = false
    }

    private func completeSignIn(_ s: AuthSession) {
        var s = s
        // Audit batch 4 (LOW, Apple token): an Apple identity token is
        // a one-time sign-in proof, not a session credential — it is
        // never persisted (not even into the Keychain session record)
        // and never logged. The stable Apple user id is the session
        // identity. Google's id_token is kept only because its expiry
        // is stored alongside it and checked on restore.
        if s.provider == "apple" {
            s.idToken = nil
        }
        saveSession(s)
        session = s
        UserDefaults.standard.set(true, forKey: onboardingKey)
        didCompleteOnboarding = true
    }

    // MARK: - Sign in with Apple

    /// Called from SignInWithAppleButton's onCompletion.
    func handleAppleAuthorization(_ result: Result<ASAuthorization, Error>) throws {
        switch result {
        case .failure(let error as ASAuthorizationError) where error.code == .canceled:
            throw AuthError.cancelled
        case .failure(let error):
            throw AuthError.failed(error.localizedDescription)
        case .success(let auth):
            guard let cred = auth.credential as? ASAuthorizationAppleIDCredential else {
                throw AuthError.failed("Unexpected Apple credential type.")
            }
            var session = AuthSession(provider: "apple", userID: cred.user)
            session.email = cred.email ?? self.session?.email
            if let name = cred.fullName, !(name.givenName ?? "").isEmpty {
                session.displayName = [name.givenName, name.familyName]
                    .compactMap { $0 }.joined(separator: " ")
            } else {
                session.displayName = self.session?.displayName
            }
            if let tokenData = cred.identityToken {
                session.idToken = String(data: tokenData, encoding: .utf8)
            }
            // Audit batch 4 round 2 (LOW, Apple session expiry): the
            // identity token itself is never persisted (completeSignIn
            // strips it), so the Apple session carries a local 7-day
            // expiry instead; loadSession() already refuses to
            // restore an expired session, for Apple exactly as for
            // Google.
            session.expiresAt = Date().timeIntervalSince1970 + 7 * 24 * 3600
            // NOTE: Apple only sends email/fullName on the FIRST authorization.
            // Later sign-ins return nil — we keep the previously stored values.
            completeSignIn(session)
        }
    }

    // MARK: - Sign in with Google (manual OAuth2 PKCE, no SDK)

    func signInWithGoogle() async throws {
        guard GOOGLE_CLIENT_ID != "YOUR_GOOGLE_CLIENT_ID", !GOOGLE_CLIENT_ID.isEmpty else {
            throw AuthError.notConfigured(
                "Google sign-in isn't configured yet — the developer needs to add the OAuth client ID.")
        }
        let verifier = Self.randomURLSafeString(length: 64)
        let challenge = Self.sha256Base64URL(verifier)
        let state = UUID().uuidString

        var comps = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        comps.queryItems = [
            URLQueryItem(name: "client_id", value: GOOGLE_CLIENT_ID),
            URLQueryItem(name: "redirect_uri", value: GOOGLE_REDIRECT_URI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: "openid email profile"),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
        ]
        guard let authURL = comps.url else {
            throw AuthError.failed("Could not build the Google auth URL.")
        }

        let code: String = try await withCheckedThrowingContinuation { cont in
            let webSession = ASWebAuthenticationSession(
                url: authURL, callbackURLScheme: GOOGLE_CALLBACK_SCHEME
            ) { [weak self] callbackURL, error in
                self?.currentWebAuthSession = nil
                if let sessionError = error as? ASWebAuthenticationSessionError,
                   sessionError.code == .canceledLogin {
                    cont.resume(throwing: AuthError.cancelled)
                    return
                }
                if let error {
                    cont.resume(throwing: AuthError.failed(error.localizedDescription))
                    return
                }
                guard let callbackURL,
                      let items = URLComponents(url: callbackURL,
                                                resolvingAgainstBaseURL: false)?.queryItems,
                      items.first(where: { $0.name == "state" })?.value == state,
                      let code = items.first(where: { $0.name == "code" })?.value,
                      !code.isEmpty else {
                    cont.resume(throwing: AuthError.failed("Google sign-in returned no code."))
                    return
                }
                cont.resume(returning: code)
            }
            webSession.presentationContextProvider = Self.presentationProvider
            // Ephemeral session: no shared cookies with Safari — the app never
            // sees the user's Google cookies, only the auth code.
            webSession.prefersEphemeralWebBrowserSession = true
            self.currentWebAuthSession = webSession
            if !webSession.start() {
                self.currentWebAuthSession = nil
                cont.resume(throwing: AuthError.failed("Could not open the sign-in window."))
            }
        }

        let idToken = try await exchangeCodeForIDToken(code: code, verifier: verifier)
        let claims = try await Self.validateIDToken(idToken)
        let session: AuthSession = {
            var s = AuthSession(provider: "google", userID: claims.sub)
            s.email = claims.email
            s.displayName = claims.name
            s.idToken = idToken
            s.expiresAt = claims.exp
            return s
        }()
        // Back on the main thread: the caller is a SwiftUI Task (main actor),
        // and all our other state changes happen there.
        await MainActor.run { self.completeSignIn(session) }
    }

    private static let presentationProvider = WebAuthPresentationProvider()

    private func exchangeCodeForIDToken(code: String, verifier: String) async throws -> String {
        var req = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded",
                     forHTTPHeaderField: "Content-Type")
        func enc(_ s: String) -> String {
            s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? s
        }
        let body = "code=\(enc(code))&client_id=\(enc(GOOGLE_CLIENT_ID))"
            + "&redirect_uri=\(enc(GOOGLE_REDIRECT_URI))"
            + "&grant_type=authorization_code&code_verifier=\(enc(verifier))"
        req.httpBody = Data(body.utf8)
        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let idToken = json["id_token"] as? String, !idToken.isEmpty else {
            throw AuthError.failed("Google token exchange failed.")
        }
        return idToken
    }

    private struct GoogleClaims {
        var sub: String
        var email: String?
        var name: String?
        var exp: Double
    }

    /// ID-token validation: claims (aud/iss/exp/sub) AND the RS256
    /// signature, verified against Google's JWKS via the signing key's
    /// x5c certificate. A token with valid claims but a bad signature is
    /// rejected; verification failure is fail-closed (no fallback to
    /// claims-only validation).
    private static func validateIDToken(_ token: String) async throws -> GoogleClaims {
        let parts = token.split(separator: ".")
        guard parts.count == 3,
              let headerData = Data(base64URLEncoded: String(parts[0])),
              let header = try? JSONSerialization.jsonObject(with: headerData) as? [String: Any],
              let alg = header["alg"] as? String, alg == "RS256",
              let kid = header["kid"] as? String,
              let signature = Data(base64URLEncoded: String(parts[2])),
              let payloadData = Data(base64URLEncoded: String(parts[1])),
              let json = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any],
              let sub = json["sub"] as? String, !sub.isEmpty,
              let aud = json["aud"] as? String, aud == GOOGLE_CLIENT_ID,
              let iss = json["iss"] as? String,
              (iss == "https://accounts.google.com" || iss == "accounts.google.com"),
              let exp = json["exp"] as? Double,
              exp > Date().timeIntervalSince1970 else {
            throw AuthError.failed("Google ID token failed validation.")
        }
        let headerPayload = "\(parts[0]).\(parts[1])"
        guard try await verifyIDTokenSignature(headerPayload: headerPayload,
                                               signature: signature, kid: kid) else {
            throw AuthError.failed("Google ID token signature verification failed.")
        }
        return GoogleClaims(sub: sub,
                            email: json["email"] as? String,
                            name: json["name"] as? String,
                            exp: exp)
    }

    /// Google's signing keys, cached for an hour so sign-in does not
    /// fetch them on every attempt.
    private static var cachedJWKS: (fetchedAt: Date, keys: [[String: Any]])?
    private static let jwksURL = URL(string: "https://www.googleapis.com/oauth2/v3/certs")!

    private static func googleJWKS() async throws -> [[String: Any]] {
        if let cached = cachedJWKS, Date().timeIntervalSince(cached.fetchedAt) < 3600 {
            return cached.keys
        }
        let (data, response) = try await URLSession.shared.data(from: jwksURL)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let keys = json["keys"] as? [[String: Any]] else {
            throw AuthError.failed("Could not fetch Google's signing keys.")
        }
        cachedJWKS = (Date(), keys)
        return keys
    }

    /// Verifies an RS256 signature against the JWKS key whose `kid`
    /// matches the token header, using that key's x5c certificate (no
    /// DER construction needed). Returns false on any mismatch.
    private static func verifyIDTokenSignature(headerPayload: String,
                                               signature: Data,
                                               kid: String) async throws -> Bool {
        let keys = try await googleJWKS()
        guard let entry = keys.first(where: { ($0["kid"] as? String) == kid }),
              let x5c = entry["x5c"] as? [String], let certB64 = x5c.first,
              let certData = Data(base64Encoded: certB64),
              let cert = SecCertificateCreateWithData(nil, certData as CFData),
              let pubKey = SecCertificateCopyKey(cert) else { return false }
        var error: Unmanaged<CFError>?
        return SecKeyVerifySignature(pubKey, .rsaSignatureMessagePKCS1v15SHA256,
                                     Data(headerPayload.utf8) as CFData,
                                     signature as CFData, &error)
    }

    // MARK: - PKCE helpers

    private static func randomURLSafeString(length: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: length)
        _ = SecRandomCopyBytes(kSecRandomDefault, length, &bytes)
        return Data(bytes).base64URLEncodedString()
    }

    private static func sha256Base64URL(_ s: String) -> String {
        Data(SHA256.hash(data: Data(s.utf8))).base64URLEncodedString()
    }
}

// MARK: - Helpers

private final class WebAuthPresentationProvider: NSObject,
    ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        NSApp.keyWindow ?? NSApp.windows.first ?? ASPresentationAnchor()
    }
}

private extension Data {
    /// base64url without padding, per RFC 7515.
    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    init?(base64URLEncoded s: String) {
        var b64 = s.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let pad = b64.count % 4
        if pad > 0 { b64 += String(repeating: "=", count: 4 - pad) }
        self.init(base64Encoded: b64)
    }
}
