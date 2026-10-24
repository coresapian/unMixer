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

    /// Adopts a backend that's already answering (orphaned by an earlier app
    /// crash, or started by hand) instead of spawning a competing server
    /// that would die on the busy port.
    private func startOrAdopt() async {
        if await isHealthy() {
            await MainActor.run {
                self.state = .ready
                self.statusMessage = "Backend ready on 127.0.0.1:7861 (already running)"
            }
            return
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: Self.backendDir + "/venv/bin/python")
        proc.arguments = [Self.backendDir + "/api.py"]
        proc.currentDirectoryURL = URL(fileURLWithPath: Self.backendDir)
        // GUI-launched apps get a minimal PATH without Homebrew. The backend
        // resolves ffmpeg itself, but give the child a sane PATH regardless.
        var env = ProcessInfo.processInfo.environment
        let brewBin = "/opt/homebrew/bin:/usr/local/bin"
        env["PATH"] = brewBin + ":" + (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
        // Job outputs live in Application Support (see AppPaths) — never
        // inside the app bundle (read-only once signed) or the checkout.
        env["MVDEMIXER_OUTPUTS"] = AppPaths.outputsRoot.path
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

    private func isHealthy() async -> Bool {
        let url = Self.apiBase.appendingPathComponent("api/health")
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  json["ok"] as? Bool == true else { return false }
            return true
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
