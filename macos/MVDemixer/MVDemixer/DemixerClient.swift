import Foundation

struct StemInfo: Decodable, Identifiable {
    let name: String
    let url: String
    var id: String { name }
}

struct JobStatus: Decodable {
    let jobId: String
    let filename: String
    let jobDir: String
    let status: String
    let progress: Double
    let message: String
    let stems: [StemInfo]
}

struct JobCreated: Decodable {
    let jobId: String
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

    /// Uploads a video/audio file; returns the job id.
    func upload(fileURL: URL) async throws -> String {
        let boundary = "Boundary-\(UUID().uuidString)"
        var request = URLRequest(url: base.appendingPathComponent("api/jobs"))
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)",
                         forHTTPHeaderField: "Content-Type")

        var body = Data()
        func append(_ string: String) {
            body.append(Data(string.utf8))
        }
        append("--\(boundary)\r\n")
        append("Content-Disposition: form-data; name=\"file\"; "
            + "filename=\"\(fileURL.lastPathComponent)\"\r\n")
        append("Content-Type: application/octet-stream\r\n\r\n")
        body.append(try Data(contentsOf: fileURL))
        append("\r\n--\(boundary)--\r\n")
        request.httpBody = body

        let (data, response) = try await URLSession.shared.data(for: request)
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

    func status(jobID: String) async throws -> JobStatus {
        let url = base.appendingPathComponent("api/jobs/\(jobID)")
        let (data, response) = try await URLSession.shared.data(from: url)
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

    /// Downloads a stem to a temp file; the caller moves it where it belongs.
    func downloadStem(jobID: String, stem: StemInfo) async throws -> URL {
        guard let url = URL(string: base.absoluteString + stem.url) else {
            throw DemixerClientError.httpError(-1, "Bad stem URL")
        }
        let (tmpURL, response) = try await URLSession.shared.download(from: url)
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
