import Foundation

struct StemInfo: Decodable, Identifiable {
    let name: String
    let url: String
    var id: String { name }
}

struct ModelInfo: Decodable, Identifiable {
    let id: String
    let name: String
    let description: String
    let stems: [String]
    let available: Bool
}

struct ModelsResponse: Decodable {
    let models: [ModelInfo]
}

// MARK: - Feature 1: job metrics

/// One stem's level measurements (linear 0...1 amplitudes, not dB).
/// Decoded from api.py's metrics; the UI formats them as dBFS.
struct StemMetrics: Decodable {
    let rms: Double
    let peak: Double
}

/// Per-job inspection metrics from api.py (nil until the job completes).
/// Deliberately NOT a quality score: there is no ground truth, so there
/// is no SDR and no "winner". `residualDerived` is true for AudioSep /
/// DeepFilterNet3, whose music stem is mix-minus-dialog by construction —
/// their residual is ~0 by construction and must be labelled as derived,
/// never presented as a good score.
struct JobMetrics: Decodable {
    let modelId: String?
    let modelName: String?
    let device: String?
    let runtimeSeconds: Double?
    let inputDurationSeconds: Double?
    let stems: [String: StemMetrics]?
    let residualRms: Double?
    let residualDerived: Bool?
    // MARK: - Feature 2: audition range (from metrics.json in the
    // Library; nil for pre-feature jobs, which are full-length).
    let startSeconds: Double?
    let durationSeconds: Double?
    let sourceDurationSeconds: Double?
    let isAudition: Bool?

    var isDerivedResidual: Bool { residualDerived == true }
    var isAuditionJob: Bool { isAudition == true }
}

struct JobStatus: Decodable {
    let jobId: String
    // MARK: - Feature 4: creation time (nil for pre-feature backends);
    // the History list sorts newest-first on this.
    let createdAt: Double?
    let filename: String
    let modelId: String?
    let modelName: String?
    /// Absolute job dir, from backends before F-6 (kept for compat with
    /// hand-started backends that still send it).
    let jobDir: String?
    /// Job dir name (basename) from backends after F-6; the folder lives
    /// under AppPaths.outputsRoot for every backend this app launches.
    let jobDirName: String?

    /// The job folder on disk, preferring the F-6 relative name.
    var jobDirURL: URL? {
        if let name = jobDirName, !name.isEmpty {
            return AppPaths.outputsRoot.appendingPathComponent(name)
        }
        if let dir = jobDir, !dir.isEmpty {
            return URL(fileURLWithPath: dir)
        }
        return nil
    }

    let status: String
    let progress: Double
    let message: String
    let duration: Double
    // MARK: - Feature 3: batch queue. `stage` mirrors `status`;
    // `queuePosition` is set only for waiting jobs (running counts as
    // #1, so the first waiting job is #2 when one job runs);
    // `elapsedSeconds` ticks for running jobs and reuses the Feature 1
    // metrics runtime once done — never a second, competing number.
    // `progress` is stage completion only (see api.py): it does not
    // move inside the demix stage, so the UI must not render it as a
    // percentage through the demixing itself.
    let stage: String?
    let queuePosition: Int?
    let elapsedSeconds: Double?
    // MARK: - Feature 2: audition range from the live job view.
    let startSeconds: Double?
    let durationSeconds: Double?
    let sourceDurationSeconds: Double?
    let isAudition: Bool?
    let metrics: JobMetrics?
    let stems: [StemInfo]

    var isAuditionJob: Bool { isAudition == true }
}

// MARK: - Feature 4: persistent history + health

/// One job as listed by GET /api/jobs (newest first). The list is the
/// same job view as a single status poll, so History rows reuse
/// JobStatus wholesale — including jobs restored from jobs.json after
/// a backend restart. `createdAt` is nil for pre-feature backends.
struct JobsResponse: Decodable {
    let jobs: [JobStatus]
    let count: Int?
}

/// Per-model health, measured by the backend at request time (file
/// existence checks, not the registry's cached availability alone).
/// All fields optional: an older backend's health response decodes
/// with everything but `ok` as nil.
struct ModelHealth: Decodable {
    let id: String
    let name: String
    let type: String?
    let available: Bool?
    let runnerExists: Bool?
    let venvPythonExists: Bool?
    let checkpointsPresent: [String]?
    let checkpointsMissing: [String]?
}

struct DiskInfo: Decodable {
    let path: String?
    let freeBytes: Int?
    let totalBytes: Int?
    let usedBytes: Int?
}

struct CheckpointInfo: Decodable {
    let dir: String?
    let present: [String]?
    let missing: [String]?
}

struct JobCounts: Decodable {
    let total: Int?
    let byStatus: [String: Int]?
}

struct HealthResponse: Decodable {
    let ok: Bool
    let uptimeSeconds: Double?
    let outputsRoot: String?
    let diskFreeBytes: Int?
    let diskFreeBytesSystem: Int?
    let disk: [String: DiskInfo]?
    let models: [ModelHealth]?
    let checkpoints: CheckpointInfo?
    let jobs: JobCounts?
    let queueDepth: Int?
}

struct JobCreated: Decodable {
    let jobId: String
    // MARK: - Feature 3: queue position at creation (nil for old
    // backends); the live job view is authoritative after polling.
    let status: String?
    let queuePosition: Int?
}

/// Feature 3: the tail of a job's backend log (oldest first).
struct JobLogs: Decodable {
    let jobId: String
    let status: String?
    let lines: [String]
    let count: Int?
}

enum DemixerClientError: LocalizedError {
    case httpError(Int, String)
    case decodeError(String)

    var errorDescription: String? {
        switch self {
        case .httpError(let code, let what):
            return "\(what) (HTTP \(code))"
        case .decodeError(let what):
            return "Bad server response: \(what)"
        }
    }
}

/// Async HTTP client for the local demix API.
final class DemixerClient {
    static let shared = DemixerClient()

    private let base = BackendManager.apiBase
    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }()

    private init() {}

    /// Request for an API call, carrying this launch's bearer token
    /// (F-3/F-8). Every call goes through here so no endpoint is missed.
    private func authorizedRequest(for url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue("Bearer \(BackendManager.localToken)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// Lists the models the backend can run, with availability.
    /// Returns nil on any failure so the UI can fall back to the CDX23 list.
    func models() async -> [ModelInfo]? {
        let url = base.appendingPathComponent("api/models")
        guard let (data, response) = try? await URLSession.shared.data(for: authorizedRequest(for: url)),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              let decoded = try? decoder.decode(ModelsResponse.self, from: data) else {
            return nil
        }
        return decoded.models
    }

    /// Uploads a video/audio file with the chosen model; returns the job id.
    ///
    /// The file is streamed through a temp multipart body so even a multi-GB
    /// video never sits fully in memory (the old version built the whole
    /// ~2x-file-size body as one Data, partly on the main thread).
    /// Feature 2: start/duration in seconds, nil = full length (the
    /// default submission is always a full-length job). Non-nil values
    /// are sent as query params alongside `model`, matching api.py.
    func upload(fileURL: URL, modelId: String? = nil,
                startSeconds: Double? = nil,
                durationSeconds: Double? = nil) async throws -> String {
        let boundary = "Boundary-\(UUID().uuidString)"
        var url = base.appendingPathComponent("api/jobs")
        if var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            var items: [URLQueryItem] = []
            if let modelId, !modelId.isEmpty {
                items.append(URLQueryItem(name: "model", value: modelId))
            }
            if let startSeconds {
                items.append(URLQueryItem(name: "start_seconds", value: String(startSeconds)))
            }
            if let durationSeconds {
                items.append(URLQueryItem(name: "duration_seconds", value: String(durationSeconds)))
            }
            if !items.isEmpty { components.queryItems = items }
            url = components.url ?? url
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(BackendManager.localToken)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)",
                         forHTTPHeaderField: "Content-Type")

        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("upload-\(UUID().uuidString).bin")
        do {
            try await Task.detached(priority: .userInitiated) {
                try Self.writeMultipartBody(fileURL: fileURL, boundary: boundary, to: tmp)
            }.value
        } catch {
            throw DemixerClientError.httpError(
                -1, "Could not read file: \(error.localizedDescription)")
        }
        defer { try? FileManager.default.removeItem(at: tmp) }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.upload(for: request, fromFile: tmp)
        } catch {
            throw DemixerClientError.httpError(
                -1, "Upload failed: \(error.localizedDescription)")
        }
        guard let http = response as? HTTPURLResponse else {
            throw DemixerClientError.httpError(-1, "Upload failed")
        }
        guard (200..<300).contains(http.statusCode) else {
            let detail = String(data: data, encoding: .utf8) ?? ""
            throw DemixerClientError.httpError(http.statusCode, "Upload failed: \(detail)")
        }
        do {
            return try decoder.decode(JobCreated.self, from: data).jobId
        } catch {
            throw DemixerClientError.decodeError(error.localizedDescription)
        }
    }

    /// Writes a multipart/form-data body to disk in 1MB chunks.
    private static func writeMultipartBody(fileURL: URL, boundary: String, to dest: URL) throws {
        FileManager.default.createFile(atPath: dest.path, contents: nil)
        let out = try FileHandle(forWritingTo: dest)
        defer { try? out.close() }
        // Audit batch 4 (LOW, CRLF filename): strip quotes AND every
        // control character (CR/LF included) from the name placed in
        // the multipart header — a crafted filename must not be able
        // to inject extra header lines into the upload request.
        var safeName = fileURL.lastPathComponent
            .replacingOccurrences(of: "\"", with: "_")
        safeName = safeName.components(separatedBy: .controlCharacters)
            .joined(separator: "_")
        try out.write(contentsOf: Data("--\(boundary)\r\n".utf8))
        try out.write(contentsOf: Data(
            "Content-Disposition: form-data; name=\"file\"; filename=\"\(safeName)\"\r\n".utf8))
        try out.write(contentsOf: Data("Content-Type: application/octet-stream\r\n\r\n".utf8))
        let inp = try FileHandle(forReadingFrom: fileURL)
        defer { try? inp.close() }
        while let chunk = try inp.read(upToCount: 1 << 20), !chunk.isEmpty {
            try out.write(contentsOf: chunk)
        }
        try out.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
    }

    func status(jobID: String) async throws -> JobStatus {
        let url = base.appendingPathComponent("api/jobs/\(jobID)")
        let (data, response) = try await URLSession.shared.data(for: authorizedRequest(for: url))
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw DemixerClientError.httpError(
                (response as? HTTPURLResponse)?.statusCode ?? -1, "Status check failed")
        }
        do {
            return try decoder.decode(JobStatus.self, from: data)
        } catch {
            throw DemixerClientError.decodeError(error.localizedDescription)
        }
    }

    // MARK: - Feature 3: cancel pending jobs, read log tails

    /// Cancels a PENDING (queued) job. A running job returns HTTP 409
    /// from the backend — there is deliberately no cancel affordance
    /// for running jobs in the UI, so this should only surface if a
    /// job started between the row rendering and the tap.
    func cancel(jobID: String) async throws -> JobStatus {
        let url = base.appendingPathComponent("api/jobs/\(jobID)/cancel")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(BackendManager.localToken)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw DemixerClientError.httpError(-1, "Cancel failed")
        }
        guard (200..<300).contains(http.statusCode) else {
            let detail = String(data: data, encoding: .utf8) ?? ""
            throw DemixerClientError.httpError(http.statusCode, "Cancel failed: \(detail)")
        }
        do {
            return try decoder.decode(JobStatus.self, from: data)
        } catch {
            throw DemixerClientError.decodeError(error.localizedDescription)
        }
    }

    /// Last `limit` backend log lines for a job (default 200), oldest
    /// first. Never throws on an empty tail — an empty list just means
    /// the backend has logged nothing for this job yet.
    func logs(jobID: String, limit: Int = 200) async throws -> JobLogs {
        var url = base.appendingPathComponent("api/jobs/\(jobID)/logs")
        if var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            components.queryItems = [URLQueryItem(name: "limit", value: String(limit))]
            url = components.url ?? url
        }
        let (data, response) = try await URLSession.shared.data(for: authorizedRequest(for: url))
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw DemixerClientError.httpError(
                (response as? HTTPURLResponse)?.statusCode ?? -1, "Log check failed")
        }
        do {
            return try decoder.decode(JobLogs.self, from: data)
        } catch {
            throw DemixerClientError.decodeError(error.localizedDescription)
        }
    }

    // MARK: - Feature 4: history list + health

    /// All jobs in the backend registry, newest first — including jobs
    /// restored from jobs.json after a restart. Returns nil on any
    /// failure (old backend without the endpoint, backend down) so the
    /// History view can show its fallback state instead of crashing.
    func allJobs() async -> [JobStatus]? {
        let url = base.appendingPathComponent("api/jobs")
        guard let (data, response) = try? await URLSession.shared.data(for: authorizedRequest(for: url)),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              let decoded = try? decoder.decode(JobsResponse.self, from: data) else {
            return nil
        }
        return decoded.jobs
    }

    /// Extended health (Feature 4): per-model availability, checkpoint
    /// presence, disk free space, uptime. Nil on any failure; the
    /// Health panel then shows "backend unreachable" rather than
    /// invented numbers. Decodes old backends too (only `ok` set).
    func health() async -> HealthResponse? {
        let url = base.appendingPathComponent("api/health")
        guard let (data, response) = try? await URLSession.shared.data(for: authorizedRequest(for: url)),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              let decoded = try? decoder.decode(HealthResponse.self, from: data) else {
            return nil
        }
        return decoded
    }

    /// The only stem-path shape downloadStem will ever request
    /// (audit batch 4 round 2, MEDIUM: stem URL regex).
    private static let stemPathRegex = try! NSRegularExpression(
        pattern: "^/api/jobs/[A-Za-z0-9_-]{1,64}/stems/[A-Za-z0-9_-]+\\.wav$")

    /// Downloads a stem to a temp file; the caller moves it where it belongs.
    func downloadStem(jobID: String, stem: StemInfo) async throws -> URL {
        // Audit batch 4 (MEDIUM): never build a request URL by string
        // concatenation with a server-supplied path. A stem.url that
        // was an absolute URL (or carried a host) would send this
        // launch's Bearer token — attached by authorizedRequest — to
        // whatever host it named. Only the PATH of the supplied value
        // is used, and only when it is a plain /api/jobs/... path with
        // no ".." component; scheme, host and query are discarded and
        // the request always goes to our own loopback base.
        // Round 2 tightening: the supplied path must match the one
        // shape the backend ever returns, validated by the strict
        // regex above; the request URL is then rebuilt with
        // URLComponents on OUR fixed scheme/host/port (this client's
        // base), never on anything the server supplied.
        guard let supplied = URLComponents(string: stem.url),
              supplied.scheme == nil, supplied.host == nil,
              Self.stemPathRegex.firstMatch(
                in: supplied.path,
                range: NSRange(supplied.path.startIndex...,
                               in: supplied.path)) != nil,
              var comps = URLComponents(url: base, resolvingAgainstBaseURL: false)
        else {
            throw DemixerClientError.httpError(-1, "Bad stem URL")
        }
        comps.path = supplied.path
        comps.query = nil
        comps.fragment = nil
        guard let url = comps.url else {
            throw DemixerClientError.httpError(-1, "Bad stem URL")
        }
        let (tmpURL, response) = try await URLSession.shared.download(for: authorizedRequest(for: url))
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw DemixerClientError.httpError(
                (response as? HTTPURLResponse)?.statusCode ?? -1, "Stem download failed")
        }
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("stem-\(UUID().uuidString).wav")
        try FileManager.default.moveItem(at: tmpURL, to: dest)
        return dest
    }
}
