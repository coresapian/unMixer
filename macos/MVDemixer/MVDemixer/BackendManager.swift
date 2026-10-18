import Foundation
import Combine

enum BackendState: Equatable {
    case starting
    case ready
    case failed(String)
}

/// Owns the local FastAPI demix backend as a child process.
final class BackendManager: ObservableObject {
    static let shared = BackendManager()

    /// Absolute path to the experiment checkout on this Mac.
    static let repoDir = "/Users/core/coresapian_inc/Codebases/Experiments/MVSEP-CDX23"
    static let apiBase = URL(string: "http://127.0.0.1:7861")!

    @Published private(set) var state: BackendState = .starting
    @Published private(set) var statusMessage = "Starting local demix backend…"

    private var process: Process?
    private var healthTask: Task<Void, Never>?

    private init() {}

    /// Launches `api.py` and polls /api/health until it answers.
    func start() {
        guard process == nil else { return }
        state = .starting
        statusMessage = "Starting local demix backend…"

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: Self.repoDir + "/venv/bin/python")
        proc.arguments = [Self.repoDir + "/api.py"]
        proc.currentDirectoryURL = URL(fileURLWithPath: Self.repoDir)
        // GUI-launched apps get a minimal PATH without Homebrew. The backend
        // resolves ffmpeg itself, but give the child a sane PATH regardless.
        var env = ProcessInfo.processInfo.environment
        let brewBin = "/opt/homebrew/bin:/usr/local/bin"
        env["PATH"] = brewBin + ":" + (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
        proc.environment = env
        let pipe = Pipe() // keep the child's stdout/stderr off our console
        proc.standardOutput = pipe
        proc.standardError = pipe
        do {
            try proc.run()
        } catch {
            state = .failed("Could not launch backend process: \(error.localizedDescription)")
            return
        }
        process = proc
        healthTask = Task { [weak self] in
            await self?.waitForHealthy()
        }
    }

    func retry() {
        shutdown()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.start()
        }
    }

    /// Stops the backend child process (terminate, SIGKILL after 5s).
    func shutdown() {
        healthTask?.cancel()
        healthTask = nil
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

    private func waitForHealthy() async {
        let url = Self.apiBase.appendingPathComponent("api/health")
        let deadline = Date().addingTimeInterval(180)
        while Date() < deadline {
            if Task.isCancelled { return }
            if let proc = process, !proc.isRunning {
                await MainActor.run {
                    self.state = .failed("The backend process exited before becoming healthy.")
                }
                return
            }
            do {
                let (data, response) = try await URLSession.shared.data(from: url)
                if let http = response as? HTTPURLResponse, http.statusCode == 200,
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   json["ok"] as? Bool == true {
                    await MainActor.run {
                        self.state = .ready
                        self.statusMessage = "Backend ready on 127.0.0.1:7861"
                    }
                    return
                }
            } catch {
                // not up yet; keep polling
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        await MainActor.run {
            self.state = .failed("The backend did not answer within 3 minutes.")
        }
    }
}
