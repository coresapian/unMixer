import SwiftUI

/// The persistent Library: every finished demix, newest first.
/// Tap "Open in Mixer" to remix; delete removes the record and its files.
struct LibraryView: View {
    @Environment(\.brandMode) private var mode
    @EnvironmentObject private var persistence: PersistenceController
    @EnvironmentObject private var appState: AppState
    @State private var pendingDelete: DemixRecord?
    @State private var showCompare = false

    /// Library records that can be compared: stems on this Mac, grouped
    /// by source file in the Compare sheet (which requires 2+ per file).
    /// Metrics come from the job dir's metrics.json, so pre-feature
    /// records compare with "—" for metric cells rather than failing.
    private var comparableJobs: [ComparableJob] {
        persistence.records.compactMap { record in
            guard let source = record.mixSource() else { return nil }
            let metrics: JobMetrics?
            if let dir = record.videoURL?.deletingLastPathComponent() {
                metrics = metricsFromJobDir(dir)
            } else {
                metrics = nil
            }
            return ComparableJob(id: record.id?.uuidString ?? UUID().uuidString,
                                 filename: record.videoName ?? "Untitled",
                                 modelName: metrics?.modelName ?? "",
                                 metrics: metrics, mixSource: source)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if persistence.records.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "square.stack")
                        .font(.system(size: 48))
                        .foregroundStyle(Color.brandMuted)
                    BrandHeading("No demixes yet")
                    Text(Brand.voice(
                        screen: "Demix a video and it will be saved here automatically.",
                        paper: "Demix a video, and it will be saved here automatically.",
                        mode: mode))
                        .foregroundStyle(Color.brandMuted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                if comparableJobs.count >= 2 {
                    HStack {
                        Text("\(persistence.records.count) demix\(persistence.records.count == 1 ? "" : "es")")
                            .brandType(.body, size: 12)
                            .foregroundStyle(Color.brandMuted)
                        Spacer()
                        Button("Compare jobs…") { showCompare = true }
                            .buttonStyle(.link)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
                }
                List {
                    ForEach(persistence.records, id: \.objectID) { record in
                        LibraryRow(record: record,
                                   onOpen: { openInMixer(record) },
                                   onDelete: { pendingDelete = record })
                    }
                }
                .listStyle(.inset)
            }
        }
        .sheet(isPresented: $showCompare) {
            CompareView(jobs: comparableJobs) { comparable in
                if let source = comparable.mixSource {
                    appState.mixerSource = source
                    appState.selectedTab = 2
                    showCompare = false
                }
            }
        }
        .frame(minWidth: 680, minHeight: 480)
        .alert("Delete this demix?", isPresented: deleteBinding) {
            Button("Delete", role: .destructive) {
                if let record = pendingDelete {
                    persistence.deleteRecord(record)
                    pendingDelete = nil
                }
            }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
        } message: {
            Text("This removes the record and its audio files from this Mac. This can't be undone.")
        }
    }

    private var deleteBinding: Binding<Bool> {
        Binding(get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } })
    }

    private func openInMixer(_ record: DemixRecord) {
        guard let source = record.mixSource() else { return }
        appState.mixerSource = source
        appState.selectedTab = 2
    }
}

private struct LibraryRow: View {
    let record: DemixRecord
    var onOpen: () -> Void
    var onDelete: () -> Void
    // Feature 1: metrics.json from the job dir, if this record was made
    // after the feature landed. Pre-feature records show no metrics row.
    @State private var metrics: JobMetrics?

    var body: some View {
        HStack(alignment: .top) {
            Image(systemName: "film").foregroundStyle(Color.brandMuted)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(record.videoName ?? "Untitled")
                        .fontWeight(.medium)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    // Feature 2: audition jobs are labelled on the
                    // Library row itself (range from metrics.json).
                    if let metrics, metrics.isAuditionJob,
                       let start = metrics.startSeconds,
                       let dur = metrics.durationSeconds {
                        AuditionBadgeView(startSeconds: start,
                                          durationSeconds: dur)
                    }
                }
                Text("\(dateString) · \(durationString)")
                    .brandType(.body, size: 12)
                    .foregroundStyle(Color.brandMuted)
                if let metrics {
                    MetricsSummaryView(metrics: metrics)
                }
            }
            .onAppear {
                if metrics == nil,
                   let dir = record.videoURL?.deletingLastPathComponent() {
                    metrics = metricsFromJobDir(dir)
                }
            }
            Spacer()
            if record.mixSource() != nil {
                Button("Open in Mixer", action: onOpen)
                    .buttonStyle(.link)
            } else {
                // Record synced via CloudKit; the audio lives on another Mac.
                Text("Files not on this Mac")
                    .brandType(.body, size: 12)
                    .foregroundStyle(Color.brandMuted)
                    .help("This record synced from another Mac — its audio files stay where the demix was made.")
            }
            Button("Delete", action: onDelete)
                .buttonStyle(.link)
                .foregroundStyle(Color.brandSignal)
        }
        .padding(.vertical, 4)
    }

    private var dateString: String {
        guard let date = record.createdAt else { return "Unknown date" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    private var durationString: String {
        let total = Int(record.duration)
        guard total > 0 else { return "—" }
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

// MARK: - Feature 4: persistent History + Health panel
//
// History is the backend's job registry (GET /api/jobs), which the
// backend persists to jobs.json inside UNMIXER_OUTPUTS on creation,
// completion, error, and cancellation and reloads at startup. That is
// why this list survives a backend restart while the Demix tab's
// session-local job list does not. It is deliberately separate from
// the Library above: the Library is Core Data records for finished
// demixes on this Mac; History is every backend job, including
// interrupted ones. Filter by model and/or source filename; a job
// interrupted by a restart shows as Cancelled with its backend
// message — never as running, and never silently re-queued.
struct HistoryView: View {
    @Environment(\.brandMode) private var mode
    @EnvironmentObject private var appState: AppState
    @State private var jobs: [JobStatus] = []
    @State private var models: [ModelInfo] = []
    @State private var modelFilter = "all"
    @State private var filenameFilter = ""
    @State private var showHealth = false
    @State private var loadFailed = false
    @State private var isLoading = false

    private var filteredJobs: [JobStatus] {
        jobs.filter { job in
            (modelFilter == "all" || job.modelId == modelFilter)
                && (filenameFilter.trimmingCharacters(in: .whitespaces).isEmpty
                    || job.filename.localizedCaseInsensitiveContains(
                        filenameFilter.trimmingCharacters(in: .whitespaces)))
        }
    }

    private var statusText: (JobStatus) -> String {
        { job in
            switch job.status {
            case "queued": return "Queued"
            case "extracting": return "Extracting…"
            case "trimming": return "Trimming…"
            case "demixing": return "Demixing…"
            case "writing": return "Writing…"
            case "done": return "Done"
            case "error": return "Failed"
            case "cancelled": return "Cancelled"
            default: return job.status.capitalized
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("Model", selection: $modelFilter) {
                    Text("All models").tag("all")
                    ForEach(models) { model in
                        Text(model.name).tag(model.id)
                    }
                }
                .labelsHidden()
                .frame(width: 220)
                TextField("Filter by source filename", text: $filenameFilter)
                    .brandField()
                    .frame(maxWidth: 320)
                Text("\(filteredJobs.count) of \(jobs.count) jobs")
                    .brandType(.body, size: 12)
                    .foregroundStyle(Color.brandMuted)
                Spacer()
                Button("Backend health…") { showHealth = true }
                    .buttonStyle(.link)
                Button("Refresh") { Task { await refresh() } }
            }
            .padding(12)
            Divider()
            Text(Brand.voice(
                screen: "History survives backend restarts: completed jobs reload from jobs.json in the outputs folder, with metrics, model, and audition range intact. A job interrupted by a restart returns as Cancelled — it is never shown as running and never re-run without you resubmitting it.",
                paper: "History survives backend restarts. Completed jobs reload from jobs.json in the outputs folder, with metrics, model, and audition range intact. A job interrupted by a restart returns as Cancelled. It is never shown as running, and never re-run without you resubmitting it.",
                mode: mode))
                .brandType(.body, size: 12)
                .foregroundStyle(Color.brandMuted)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            Divider()
            if isLoading && jobs.isEmpty {
                Spacer()
                ProgressView("Loading history…")
                Spacer()
            } else if loadFailed && jobs.isEmpty {
                Spacer()
                VStack(spacing: 8) {
                    BrandHeading("History unavailable")
                    Text(Brand.voice(
                    screen: "The backend did not answer the jobs list. Check that the backend is running, then Refresh.",
                    paper: "The backend did not answer the jobs list. Check that the backend is running, then Refresh to continue.",
                    mode: mode))
                        .foregroundStyle(Color.brandMuted)
                        .multilineTextAlignment(.center)
                    Button("Refresh") { Task { await refresh() } }
                }
                .padding()
                Spacer()
            } else if filteredJobs.isEmpty {
                Spacer()
                VStack(spacing: 8) {
                    BrandHeading(jobs.isEmpty ? "No jobs yet" : "No jobs match these filters")
                    Text(jobs.isEmpty ? "Demix a video and it will appear here — and stay here across backend restarts." : "Clear the model or filename filter to see more jobs.")
                        .foregroundStyle(Color.brandMuted)
                }
                .padding()
                Spacer()
            } else {
                List {
                    ForEach(filteredJobs, id: \.jobId) { job in
                        HistoryRow(job: job, statusText: statusText(job),
                                   onOpen: { openInMixer(job) })
                    }
                }
                .listStyle(.inset)
            }
        }
        .frame(minWidth: 680, minHeight: 480)
        .task { await refresh() }
        .sheet(isPresented: $showHealth) {
            HealthView()
        }
    }

    private func refresh() async {
        isLoading = true
        defer { isLoading = false }
        async let fetchedJobs = DemixerClient.shared.allJobs()
        async let fetchedModels = DemixerClient.shared.models()
        if let fetchedJobs = await fetchedJobs {
            jobs = fetchedJobs
            loadFailed = false
        } else {
            loadFailed = true
        }
        if let fetchedModels = await fetchedModels {
            models = fetchedModels
        }
    }

    private func openInMixer(_ job: JobStatus) {
        guard let dir = job.jobDirURL,
              let source = mixSourceFromJobDir(jobID: job.jobId,
                                               filename: job.filename,
                                               jobDirPath: dir.path) else { return }
        appState.mixerSource = source
        appState.selectedTab = 2
    }
}

private struct HistoryRow: View {
    let job: JobStatus
    let statusText: String
    var onOpen: () -> Void

    /// True only for jobs the backend restored as cancelled after a
    /// restart (as opposed to user-cancelled queued jobs): the message
    /// says so explicitly, and the row surfaces it verbatim.
    private var isRestartCancelled: Bool {
        job.status == "cancelled" && job.message.contains("backend restarted")
    }

    var body: some View {
        HStack(alignment: .top) {
            Image(systemName: "clock.arrow.circlepath").foregroundStyle(Color.brandMuted)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(job.filename)
                        .fontWeight(.medium)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if job.isAuditionJob,
                       let start = job.startSeconds,
                       let dur = job.durationSeconds {
                        AuditionBadgeView(startSeconds: start,
                                          durationSeconds: dur)
                    }
                }
                Text("\(job.modelName ?? job.modelId ?? "") · \(statusText)")
                    .brandType(.body, size: 12)
                    .foregroundStyle(Color.brandMuted)
                if isRestartCancelled {
                    Text(job.message)
                        .brandType(.body, size: 12)
                        .foregroundStyle(Color.brandAccent)
                } else if !job.message.isEmpty, job.status != "done" {
                    Text(job.message)
                        .brandType(.body, size: 12)
                        .foregroundStyle(Color.brandMuted)
                        .lineLimit(2)
                }
                if let metrics = job.metrics {
                    MetricsSummaryView(metrics: metrics)
                }
            }
            Spacer()
            // jobDir is optional (nil from current backends, which send
            // jobDirName instead); an absent path finds no mix source.
            // (Pre-existing compile error at 8e7fe1e — String? was passed
            // to a String parameter — fixed in the batch 4 round so the
            // app builds again; behaviour is unchanged.)
            if job.status == "done",
               mixSourceFromJobDir(jobID: job.jobId, filename: job.filename,
                                   jobDirPath: job.jobDir ?? "") != nil {
                Button("Open in Mixer", action: onOpen)
                    .buttonStyle(.link)
            }
        }
        .padding(.vertical, 4)
    }
}

/// Backend health, measured live by GET /api/health — never invented
/// here. Shows per-model availability (run.py + venv python for
/// subprocess models, checkpoint presence for CDX23), disk free space
/// for the outputs volume and the system volume, and backend uptime.
/// An older backend decodes with only `ok` set; the panel then says
/// which fields are unavailable instead of showing zeros.
struct HealthView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var health: HealthResponse?
    @State private var loadFailed = false

    private func bytesString(_ bytes: Int?) -> String {
        guard let bytes else { return "unknown" }
        return ByteCountFormatter.string(fromByteCount: Int64(bytes),
                                         countStyle: .file)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                BrandHeading("Backend health")
                Spacer()
                Button("Refresh") { Task { await refresh() } }.buttonStyle(.brandSecondary)
                Button("Close") { dismiss() }.buttonStyle(.brandSecondary)
            }
            .padding(12)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if loadFailed {
                        Text("Backend unreachable — no health data to show. The backend may not be running yet.")
                            .foregroundStyle(Color.brandMuted)
                    } else if let health {
                        Group {
                            BrandLabel("Backend")
                            if let uptime = health.uptimeSeconds {
                                Text("Uptime: \(secondsString(uptime))")
                            } else {
                                Text("Uptime: not reported by this backend")
                            }
                            // The API no longer reports its outputs root
                            // (F-6); the app launched the backend, so its
                            // own outputs root is the backend's.
                            Text("Outputs folder: \(AppPaths.outputsRoot.path)")
                                .textSelection(.enabled)
                            Text("Disk free (outputs volume): \(bytesString(health.diskFreeBytes))")
                            Text("Disk free (system volume): \(bytesString(health.diskFreeBytesSystem))")
                            if let total = health.jobs?.total {
                                Text("Jobs in registry: \(total)" + (health.queueDepth.map { " · queued: \($0)" } ?? ""))
                            }
                        }
                        .brandType(.body, size: 14)
                        Group {
                            BrandLabel("Models")
                            if let models = health.models, !models.isEmpty {
                                ForEach(models, id: \.id) { model in
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Image(systemName: (model.available == true) ? "checkmark.circle.fill" : "xmark.circle")
                                                .foregroundStyle((model.available == true) ? Color.brandOk : Color.brandSignal)
                                            Text(model.name).fontWeight(.medium)
                                            Text((model.available == true) ? "available" : "unavailable")
                                                .foregroundStyle(Color.brandMuted)
                                        }
                                        if model.type == "subprocess" {
                                            Text("run.py: \((model.runnerExists == true) ? "present" : "missing") · venv python: \((model.venvPythonExists == true) ? "present" : "missing")")
                                                .brandType(.body, size: 12)
                                                .foregroundStyle(Color.brandMuted)
                                        } else if model.type == "cdx23" {
                                            if let missing = model.checkpointsMissing, !missing.isEmpty {
                                                Text("Missing checkpoints: \(missing.joined(separator: ", "))")
                                                    .brandType(.body, size: 12)
                                                    .foregroundStyle(Color.brandAccent)
                                            } else {
                                                Text("Checkpoints present: \((model.checkpointsPresent ?? []).count) file(s)")
                                                    .brandType(.body, size: 12)
                                                    .foregroundStyle(Color.brandMuted)
                                            }
                                        }
                                    }
                                }
                            } else {
                                Text("Per-model availability not reported by this backend.")
                                    .foregroundStyle(Color.brandMuted)
                            }
                        }
                        Group {
                            BrandLabel("CDX23 checkpoints")
                            if let ckpts = health.checkpoints {
                                if let present = ckpts.present, !present.isEmpty {
                                    ForEach(present, id: \.self) { name in
                                        Text("ᛉ \(name)").brandType(.small, size: 12).foregroundStyle(Color.brandOk)
                                    }
                                }
                                if let missing = ckpts.missing, !missing.isEmpty {
                                    Text("Missing: \(missing.joined(separator: ", "))")
                                        .brandType(.body, size: 12)
                                        .foregroundStyle(Color.brandSignal)
                                } else {
                                    Text("All expected checkpoints present.")
                                        .brandType(.body, size: 12)
                                        .foregroundStyle(Color.brandMuted)
                                }
                            } else {
                                Text("Checkpoint info not reported by this backend.")
                                    .foregroundStyle(Color.brandMuted)
                            }
                        }
                    } else {
                        ProgressView("Loading health…")
                    }
                }
                .padding(12)
            }
        }
        .frame(width: 560, height: 520)
        .task { await refresh() }
    }

    private func refresh() async {
        if let fetched = await DemixerClient.shared.health() {
            health = fetched
            loadFailed = false
        } else {
            loadFailed = true
        }
    }
}
