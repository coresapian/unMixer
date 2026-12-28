import Foundation
import Combine

enum BackendState: Equatable {
    case starting
    case ready
    case failed(String)
}

/// Owns the local FastAPI demix backend as a child process.
///
/// All mutable state is touched on the main thread only; the health-polling
/// tasks hop back via `MainActor.run`. The spawned child (if any) is passed
/// as a parameter rather than read cross-thread.
final class BackendManager: ObservableObject {
    static let shared = BackendManager()

    /// Absolute path to the experiment checkout on this Mac. Fallback only,
    /// for dev runs of an app bundle that carries no bundled backend.
    static let repoDir = "/Users/core/coresapian_inc/Codebases/Experiments/MVSEP-CDX23"

    /// Directory the backend is launched from: the copy bundled inside the
    /// app (Contents/Resources/backend, staged at build time by
    /// macos/package/bundle-backend.sh) when present, else the repo checkout.
    static let backendDir: String = {
        if let res = Bundle.main.resourceURL {
            let bundled = res.appendingPathComponent("backend").path
            let fm = FileManager.default
            if fm.isExecutableFile(atPath: bundled + "/venv/bin/python"),
               fm.fileExists(atPath: bundled + "/api.py") {
                return bundled
            }
        }
        return repoDir
    }()
    static let apiBase = URL(string: "http://127.0.0.1:7861")!

    /// Per-launch token for the localhost API (F-3/F-8). Passed to the
    /// backend child via UNMIXER_LOCAL_TOKEN and sent as
    /// `Authorization: Bearer` on every API request. A server that does
    /// not present this token is never adopted or trusted.
    ///
    /// Audit batch 4 (H2): the token is a `var`, not a `let` — it is
    /// ROTATED on every retry and whenever a port squatter is detected.
    /// A token that was ever sent to an unverified listener is treated
    /// as leaked and never reused: rotation happens before any new
    /// backend is spawned with it, so the leaked value is useless.
    static var localToken: String = UUID().uuidString

    static func rotateLocalToken() {
        localToken = UUID().uuidString
    }

    @Published private(set) var state: BackendState = .starting
    @Published private(set) var statusMessage = "Starting local demix backend…"

    private var process: Process?
    private var healthTask: Task<Void, Never>?
    private var startRequested = false

    private init() {}

    /// Launches `api.py` (or adopts one that's already answering) and
    /// reports readiness via `state`.
    func start() {
        if startRequested { return }
        startRequested = true
        state = .starting
        statusMessage = "Starting local demix backend…"
        healthTask?.cancel()
        healthTask = Task { [weak self] in
            await self?.startOrAdopt()
        }
    }

    func retry() {
        // Audit batch 4 (H2): never reuse the previous token on a
        // retry — it may have been presented to a squatter or an
        // orphan. The new child is spawned with the fresh token.
        Self.rotateLocalToken()
        // Capture the old child on this (main) thread; shutdown() clears it.
        let old = process
        shutdown()
        startRequested = true
        state = .starting
        statusMessage = "Restarting local demix backend…"
        healthTask?.cancel()
        healthTask = Task { [weak self] in
            // Wait for the old child to actually exit so startOrAdopt()
            // doesn't adopt a dying server.
            if let old {
                let deadline = Date().addingTimeInterval(10)
                while old.isRunning && Date() < deadline && !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
            }
            await self?.startOrAdopt()
        }
    }

    /// Stops the backend child process (terminate, SIGKILL after 5s).
    /// No-op when we adopted an already-running server (process == nil).
    func shutdown() {
        healthTask?.cancel()
        healthTask = nil
        startRequested = false
        guard let proc = process else { return }
        process = nil
        if proc.isRunning {
            proc.terminate()
            let pid = proc.processIdentifier
            DispatchQueue.global(qos: .utility).async {
                let deadline = Date().addingTimeInterval(5)
                while proc.isRunning && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.2)
                }
                if proc.isRunning {
                    kill(pid, SIGKILL)
                }
            }
        }
    }

    /// Adopts a backend that's already answering with this launch's
    /// token (e.g. an earlier startOrAdopt in the same launch) instead of
    /// spawning a competing server that would die on the busy port. A
    /// server that answers without the token — a foreign backend, or an
    /// orphan from an earlier app run (per-launch tokens never match
    /// across launches) — is never adopted: the conflict is reported
    /// instead of trusting it with the user's media.
    private func startOrAdopt() async {
        if await portAnswersHTTP() {
            // Audit batch 4 (H2): verify the listener is the unMixer
            // backend BEFORE sending the token anywhere. The identity
            // probe is unauthenticated; the token is only ever sent
            // after the service identity checks out.
            guard await isOurBackend() else {
                // A squatter may already have seen a token from an
                // earlier probe in this launch — rotate so that value
                // can never be used against a backend we spawn later.
                Self.rotateLocalToken()
                await MainActor.run {
                    self.startRequested = false
                    self.state = .failed("Another server is already listening on 127.0.0.1:7861 but is not the unMixer backend (its identity check failed) — the app's token was not sent to it. Stop it first (lsof -ti:7861 | xargs kill), then retry.")
                }
                return
            }
            if await isHealthy() {
                await MainActor.run {
                    self.state = .ready
                    self.statusMessage = "Backend ready on 127.0.0.1:7861 (already running)"
                }
                return
            }
            await MainActor.run {
                self.startRequested = false
                self.state = .failed("Another server is already listening on 127.0.0.1:7861 but did not present this app's token — it may be a backend orphaned by an earlier run. Stop it first (lsof -ti:7861 | xargs kill), then retry.")
            }
            return
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: Self.backendDir + "/venv/bin/python")
        proc.arguments = [Self.backendDir + "/api.py"]
        proc.currentDirectoryURL = URL(fileURLWithPath: Self.backendDir)
        // GUI-launched apps get a minimal PATH without Homebrew. The backend
        // resolves ffmpeg itself, but give the child a sane PATH regardless.
        // Audit batch 4 (LOW, env): the child gets an ALLOWLISTED
        // environment, not a copy of the app's whole environment —
        // unrelated variables (credentials a user exported into their
        // shell, tokens for other tools) never reach the backend or
        // anything it logs.
        var env: [String: String] = [:]
        for key in ["HOME", "USER", "LOGNAME", "LANG", "LC_ALL",
                    "TMPDIR", "SHELL"] {
            if let value = ProcessInfo.processInfo.environment[key] {
                env[key] = value
            }
        }
        let brewBin = "/opt/homebrew/bin:/usr/local/bin"
        env["PATH"] = brewBin + ":" + (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
        // Job outputs live in Application Support (see AppPaths) — never
        // inside the app bundle (read-only once signed) or the checkout.
        env["UNMIXER_OUTPUTS"] = AppPaths.outputsRoot.path
        env["UNMIXER_LOCAL_TOKEN"] = Self.localToken
        proc.environment = env
        // Never attach an unread Pipe: uvicorn logs every request and a
        // filled 64KB pipe buffer would block the child forever.
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            await MainActor.run {
                self.startRequested = false
                self.state = .failed("Could not launch backend process: \(error.localizedDescription)")
            }
            return
        }
        await MainActor.run { self.process = proc }
        await waitForHealthy(proc: proc)
    }

    /// Health probe that only trusts a server presenting this launch's
    /// token. A 200 without the token is not an adoption candidate.
    private func isHealthy() async -> Bool {
        let url = Self.apiBase.appendingPathComponent("api/health")
        var request = URLRequest(url: url)
        request.setValue("Bearer \(Self.localToken)", forHTTPHeaderField: "Authorization")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  json["ok"] as? Bool == true else { return false }
            return true
        } catch {
            return false
        }
    }

    /// Unauthenticated identity probe (audit batch 4, H2): true only
    /// when the listener presents the unMixer backend service identity
    /// at /api/identity. Deliberately sends NO Authorization header —
    /// this is the check that must pass before the token is sent.
    private func isOurBackend() async -> Bool {
        let url = Self.apiBase.appendingPathComponent("api/identity")
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  json["service"] as? String == "unmixer-backend" else { return false }
            return true
        } catch {
            return false
        }
    }

    /// True when anything answers HTTP on the API port at all (any
    /// status, including 401) — used to tell "a server is already
    /// listening" apart from "nothing is there".
    private func portAnswersHTTP() async -> Bool {
        let url = Self.apiBase.appendingPathComponent("api/health")
        do {
            let (_, response) = try await URLSession.shared.data(from: url)
            return response is HTTPURLResponse
        } catch {
            return false
        }
    }

    private func waitForHealthy(proc: Process) async {
        let deadline = Date().addingTimeInterval(180)
        while Date() < deadline {
            if Task.isCancelled { return }
            if !proc.isRunning {
                await MainActor.run {
                    self.startRequested = false
                    self.state = .failed("The backend process exited before becoming healthy.")
                }
                return
            }
            if await isHealthy() {
                await MainActor.run {
                    self.state = .ready
                    self.statusMessage = "Backend ready on 127.0.0.1:7861"
                }
                return
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        await MainActor.run {
            self.state = .failed("The backend did not answer within 3 minutes.")
        }
    }
}
