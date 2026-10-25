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

struct JobStatus: Decodable {
    let jobId: String
    let filename: String
    let modelId: String?
    let modelName: String?
    let jobDir: String
    let status: String
    let progress: Double
    let message: String
    let duration: Double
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

    /// Lists the models the backend can run, with availability.
    /// Returns nil on any failure so the UI can fall back to the CDX23 list.
    func models() async -> [ModelInfo]? {
        let url = base.appendingPathComponent("api/models")
        guard let (data, response) = try? await URLSession.shared.data(from: url),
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
    func upload(fileURL: URL, modelId: String? = nil) async throws -> String {
        let boundary = "Boundary-\(UUID().uuidString)"
        var url = base.appendingPathComponent("api/jobs")
        if let modelId, !modelId.isEmpty,
           var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            components.queryItems = [URLQueryItem(name: "model", value: modelId)]
            url = components.url ?? url
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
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
        let safeName = fileURL.lastPathComponent.replacingOccurrences(of: "\"", with: "_")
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
