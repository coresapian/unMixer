import XCTest
@testable import unMixer

// NOTE: @testable requires the app target's Debug config to carry
// ENABLE_TESTABILITY = YES (the Xcode-template default this
// hand-written project was missing; added in Step 2, Debug only).

/// Characterization tests (Phase 2, Step 2): pin the CURRENT behaviour
/// of the app's pure / contract-level code — the API decoding shapes in
/// DemixerClient.swift, the backend constants in BackendManager.swift,
/// and the path/ID constants in Persistence.swift. Expected values were
/// derived by reading + running the code as-is on 2026-11-25, before
/// any condense step. They claim the code has not changed, not that it
/// is right. Deliberately NOT pinned: network calls, UI, Core Data
/// writes, and the Phase 1 dead-code candidates (pinning a candidate
/// would manufacture a caller for it).
final class UnMixerCharacterizationTests: XCTestCase {

    /// Same decoder configuration DemixerClient uses.
    private func makeDecoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }

    // MARK: - DemixerClient decoding (fixtures mirror api.py's shapes)

    func testJobStatusDecoding() throws {
        let json = """
        {"job_id":"abc123","created_at":1700000000.0,"filename":"clip.mp4",
         "model_id":"cdx23-single","model_name":"CDX23 (single)",
         "job_dir":"/tmp/job","status":"done","stage":"done","progress":1.0,
         "message":"Done","duration":12.5,"queue_position":null,
         "elapsed_seconds":42.0,"start_seconds":0.0,"duration_seconds":12.5,
         "source_duration_seconds":12.5,"is_audition":false,
         "metrics":{"model_id":"cdx23-single","model_name":"CDX23 (single)",
           "device":"mps","runtime_seconds":42.0,
           "input_duration_seconds":12.5,
           "stems":{"dialog":{"rms":0.1,"peak":0.5}},
           "residual_rms":0.01,"residual_derived":false,
           "start_seconds":0.0,"duration_seconds":12.5,
           "source_duration_seconds":12.5,"is_audition":false},
         "stems":[{"name":"dialog","url":"/api/jobs/abc123/stems/dialog.wav"}]}
        """
        let job = try makeDecoder().decode(JobStatus.self, from: Data(json.utf8))
        XCTAssertEqual(job.jobId, "abc123")
        XCTAssertEqual(job.createdAt, 1700000000.0)
        XCTAssertEqual(job.filename, "clip.mp4")
        XCTAssertEqual(job.modelName, "CDX23 (single)")
        XCTAssertEqual(job.status, "done")
        XCTAssertEqual(job.progress, 1.0)
        XCTAssertEqual(job.duration, 12.5)
        XCTAssertEqual(job.elapsedSeconds, 42.0)
        XCTAssertNil(job.queuePosition)
        XCTAssertFalse(job.isAuditionJob)
        XCTAssertEqual(job.stems.count, 1)
        XCTAssertEqual(job.stems[0].id, "dialog")
        XCTAssertEqual(job.stems[0].url, "/api/jobs/abc123/stems/dialog.wav")
        XCTAssertEqual(job.metrics?.stems?["dialog"]?.peak, 0.5)
        XCTAssertEqual(job.metrics?.isDerivedResidual, false)
        XCTAssertEqual(job.metrics?.isAuditionJob, false)
    }

    func testHealthResponseDecoding() throws {
        let json = """
        {"ok":true,"uptime_seconds":123.0,"outputs_root":"/x/outputs",
         "disk_free_bytes":1000,"disk_free_bytes_system":2000,
         "disk":{"outputs":{"path":"/x","free_bytes":1000,"total_bytes":5000,
                  "used_bytes":4000},
                 "system":{"path":"/","free_bytes":2000,"total_bytes":9000,
                  "used_bytes":7000}},
         "models":[{"id":"cdx23-single","name":"CDX23 (single)",
           "type":"cdx23","available":true,
           "checkpoints_present":["a.th"],"checkpoints_missing":[]}],
         "checkpoints":{"dir":"/x/models","present":["a.th"],"missing":[]},
         "jobs":{"total":3,"by_status":{"done":2,"queued":1}},
         "queue_depth":1}
        """
        let health = try makeDecoder().decode(HealthResponse.self, from: Data(json.utf8))
        XCTAssertTrue(health.ok)
        XCTAssertEqual(health.uptimeSeconds, 123.0)
        XCTAssertEqual(health.disk?["outputs"]?.freeBytes, 1000)
        XCTAssertEqual(health.disk?["outputs"]?.totalBytes, 5000)
        XCTAssertEqual(health.disk?["outputs"]?.usedBytes, 4000)
        XCTAssertEqual(health.disk?["system"]?.path, "/")
        XCTAssertEqual(health.models?.first?.checkpointsPresent, ["a.th"])
        XCTAssertEqual(health.jobs?.total, 3)
        XCTAssertEqual(health.jobs?.byStatus?["done"], 2)
        XCTAssertEqual(health.jobs?.byStatus?["queued"], 1)
        XCTAssertEqual(health.queueDepth, 1)
    }

    func testModelsAndJobCreatedDecoding() throws {
        let modelsJSON = """
        {"models":[{"id":"cdx23-single","name":"CDX23 (single)",
          "description":"d","stems":["dialog","music","effect"],
          "available":true}]}
        """
        let models = try makeDecoder().decode(ModelsResponse.self, from: Data(modelsJSON.utf8))
        XCTAssertEqual(models.models.count, 1)
        XCTAssertEqual(models.models[0].id, "cdx23-single")
        XCTAssertEqual(models.models[0].stems, ["dialog", "music", "effect"])
        XCTAssertTrue(models.models[0].available)

        let createdJSON = """
        {"job_id":"xyz","status":"queued","queue_position":2}
        """
        let created = try makeDecoder().decode(JobCreated.self, from: Data(createdJSON.utf8))
        XCTAssertEqual(created.jobId, "xyz")
        XCTAssertEqual(created.status, "queued")
        XCTAssertEqual(created.queuePosition, 2)
    }

    func testClientErrorDescriptions() {
        XCTAssertEqual(
            DemixerClientError.httpError(500, "Upload failed").errorDescription,
            "Upload failed (HTTP 500)")
        XCTAssertEqual(
            DemixerClientError.decodeError("bad json").errorDescription,
            "Bad server response: bad json")
    }

    // MARK: - BackendManager constants

    /// Audit batch 4 round 2: downloadStem must reject any supplied
    /// URL that is not exactly /api/jobs/<id>/stems/<name>.wav -
    /// before any network call is made.
    func testDownloadStemRejectsBadURLs() async {
        let bad = [
            "https://evil.example/api/jobs/abc123/stems/dialog.wav",
            "/api/jobs/../stems/dialog.wav",
            "/api/jobs/abc123/stems/dialog.exe",
            "/api/jobs/abc123/other/dialog.wav",
            "/etc/passwd",
            "",
        ]
        for url in bad {
            do {
                _ = try await DemixerClient.shared.downloadStem(
                    jobID: "abc123", stem: StemInfo(name: "dialog", url: url))
                XCTFail("downloadStem accepted bad stem URL: \(url)")
            } catch {
                // DemixerClientError.httpError(-1, "Bad stem URL")
            }
        }
    }

    func testBackendConstants() {
        XCTAssertEqual(BackendManager.apiBase.absoluteString,
                       "http://127.0.0.1:7861")
        XCTAssertEqual(
            BackendManager.apiBase.appendingPathComponent("api/health").absoluteString,
            "http://127.0.0.1:7861/api/health")
        XCTAssertEqual(BackendManager.repoDir,
                       "/Users/core/coresapian_inc/Codebases/Experiments/MVSEP-CDX23")
    }

    func testBackendStateEquality() {
        XCTAssertEqual(BackendState.ready, BackendState.ready)
        XCTAssertNotEqual(BackendState.starting, BackendState.ready)
        XCTAssertEqual(BackendState.failed("x"), BackendState.failed("x"))
        XCTAssertNotEqual(BackendState.failed("x"), BackendState.failed("y"))
    }

    // MARK: - Persistence constants

    func testPersistenceConstants() {
        XCTAssertEqual(kCloudKitContainerID, "iCloud.com.coresapian.mvdemixer")
        let root = AppPaths.outputsRoot
        XCTAssertTrue(root.path.hasSuffix("unMixer/outputs"),
                      "outputsRoot is \(root.path)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.path))
    }
}
