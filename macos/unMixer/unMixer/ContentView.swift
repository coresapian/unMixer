import SwiftUI
import UniformTypeIdentifiers

// MARK: - Feature 1: metric formatting (shared by Demix + Library rows)

/// Linear amplitude (0...1) as dBFS; silence shows as -inf dBFS.
func dbFSString(_ linear: Double) -> String {
    guard linear > 0 else { return "-inf dBFS" }
    return String(format: "%.1f dBFS", 20 * log10(linear))
}

func secondsString(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "—" }
    if seconds < 60 { return String(format: "%.1fs", seconds) }
    let total = Int(seconds)
    return String(format: "%d:%02d", total / 60, total % 60)
}

/// One compact metrics line set, used in job rows and Library rows.
/// Never claims a winner: levels only, judge by listening.
struct MetricsSummaryView: View {
    let metrics: JobMetrics

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                if let runtime = metrics.runtimeSeconds {
                    Text("Runtime \(secondsString(runtime))")
                }
                if let device = metrics.device, !device.isEmpty {
                    Text("· \(device)")
                }
                if let input = metrics.inputDurationSeconds, input > 0 {
                    Text("· input \(secondsString(input))")
                }
            }
            .brandType(.data, size: 12)
            .foregroundStyle(Color.brandMuted)
            if let stems = metrics.stems {
                ForEach(["dialog", "music", "effect", "vocals", "drums", "bass", "guitar", "piano", "other"], id: \.self) { key in
                    if let stem = stems[key] {
                        Text("\(key): RMS \(dbFSString(stem.rms)), peak \(dbFSString(stem.peak))")
                            .brandType(.data, size: 12)
                            .foregroundStyle(Color.brandMuted)
                    }
                }
            }
            if metrics.isDerivedResidual {
                Text("Residual: derived, not a quality signal")
                    .brandType(.body, size: 12)
                    .foregroundStyle(Color.brandMuted)
            } else if let residual = metrics.residualRms {
                Text("Residual RMS \(dbFSString(residual))")
                    .brandType(.data, size: 12)
                    .foregroundStyle(Color.brandMuted)
            }
        }
    }
}

// MARK: - Feature 2: audition badge (shared by Demix + Library rows)

/// Unmissable label for audition jobs, so a trimmed demix can never be
/// mistaken for a full-length one. Shows the source range, e.g.
/// "AUDITION 2.0s–5.0s". Full-length jobs never render this view.
struct AuditionBadgeView: View {
    let startSeconds: Double
    let durationSeconds: Double

    var body: some View {
        Text("Audition \(secondsString(startSeconds))–\(secondsString(startSeconds + durationSeconds))")
            .brandType(.micro, size: 11, weight: .bold)
            .brandCase()
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.brandAccentSoft)
            .foregroundStyle(Color.brandAccentDeep)
            .overlay(BrandBorder(radii: .s))
            .help("Audition: only this range of the source was demixed, not the full file.")
    }
}

/// Parses one optional audition text field. Empty = full length (nil).
/// Returns nil + an error message for non-numeric input, so the UI can
/// show a visible error instead of silently failing or uploading.
func parseAuditionField(_ text: String, name: String) -> (Double?, String?) {
    let trimmed = text.trimmingCharacters(in: .whitespaces)
    guard !trimmed.isEmpty else { return (nil, nil) }
    guard let value = Double(trimmed) else {
        return (nil, "\(name) must be a number in seconds (or blank for full length).")
    }
    return (value, nil)
}

/// Reads a job dir's metrics.json (written by api.py on completion).
/// Returns nil for pre-feature jobs and for unreadable files — the UI
/// then simply shows no metrics rather than invented numbers.
func metricsFromJobDir(_ jobDir: URL) -> JobMetrics? {
    let url = jobDir.appendingPathComponent("metrics.json")
    guard let data = try? Data(contentsOf: url) else { return nil }
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return try? decoder.decode(JobMetrics.self, from: data)
}

/// Same directory scan as MixSource.fromJob, but non-@MainActor so the
/// Compare sheet's computed job list can build it without a Task hop.
/// (fromJob is @MainActor because it reads @MainActor DemixJob state;
/// this helper takes plain values instead.)
func mixSourceFromJobDir(jobID: String, filename: String,
                         jobDirPath: String) -> MixSource? {
    let dir = URL(fileURLWithPath: jobDirPath)
    guard let items = try? FileManager.default.contentsOfDirectory(
        at: dir, includingPropertiesForKeys: nil),
          let videoURL = items.first(
              where: { $0.lastPathComponent.hasPrefix("upload.") })
    else { return nil }
    let base = (filename as NSString).deletingPathExtension
    func stems(for keys: [(String, String)]) -> [MixStem]? {
        var out: [MixStem] = []
        for (key, title) in keys {
            guard let url = items.first(
                where: { $0.lastPathComponent.hasSuffix("_\(key).wav") }) else {
                return nil
            }
            out.append(MixStem(key: key, title: title, url: url))
        }
        return out
    }
    let six: [(String, String)] = [("vocals", "Vocals"), ("drums", "Drums"),
                                    ("bass", "Bass"), ("guitar", "Guitar"),
                                    ("piano", "Piano"), ("other", "Other")]
    if let stems = stems(for: six) {
        return MixSource(id: jobID, baseName: base, videoURL: videoURL, stems: stems)
    }
    let three: [(String, String)] = [("dialog", "Dialog"), ("music", "Music"), ("effect", "Effect")]
    if let stems = stems(for: three) {
        return MixSource(id: jobID, baseName: base, videoURL: videoURL, stems: stems)
    }
    return nil
}

@MainActor
final class DemixJob: ObservableObject, Identifiable {
    let id: String
    let filename: String
    @Published var status: String = "queued"
    @Published var progress: Double = 0.0
    @Published var message: String = "Queued."
    @Published var stems: [StemInfo] = []
    @Published var jobDir: String = ""
    @Published var modelName: String = ""
    @Published var metrics: JobMetrics?
    // MARK: - Feature 2: audition range (from the job view; a job with
    // no range info, e.g. from an older backend, is full-length).
    @Published var startSeconds: Double = 0.0
    @Published var durationSeconds: Double = 0.0
    @Published var sourceDurationSeconds: Double?
    @Published var isAudition: Bool = false
    @Published var isFailed = false
    // MARK: - Feature 3: batch queue state from the job view.
    // queuePosition is set only while waiting; elapsedSeconds ticks
    // while running (and reuses the Feature 1 metrics runtime once
    // done); stage mirrors the backend stage. Cancelled jobs are
    // terminal and are never polled again.
    @Published var queuePosition: Int?
    @Published var elapsedSeconds: Double = 0.0
    @Published var stage: String = "queued"

    init(id: String, filename: String) {
        self.id = id
        self.filename = filename
    }

    var isDone: Bool { status == "done" }
    var isCancelled: Bool { status == "cancelled" }
    var isActive: Bool { !isDone && !isFailed && !isCancelled }
    var isRunning: Bool {
        ["extracting", "trimming", "demixing", "writing"].contains(status)
    }

    var baseName: String {
        (filename as NSString).deletingPathExtension
    }

    var statusText: String {
        switch status {
        case "queued": return "Queued"
        case "extracting": return "Extracting audio…"
        case "trimming": return "Trimming…"
        case "demixing": return "Demixing…"
        case "writing": return "Writing stems…"
        case "done": return "Done"
        case "error": return "Failed"
        case "cancelled": return "Cancelled"
        default: return status.capitalized
        }
    }

    /// Feature 3: the queue label shown on the row. A waiting job
    /// shows its pipeline position ("Queued #2" when one job runs);
    /// a running job shows "Running"; terminal jobs show their state.
    /// Running jobs deliberately have no cancel affordance (see JobRow).
    var queueLabel: String {
        if status == "queued" {
            if let queuePosition { return "Queued #\(queuePosition)" }
            return "Queued"
        }
        if isRunning { return "Running" }
        return statusText
    }
}

struct ContentView: View {
    @EnvironmentObject private var backend: BackendManager
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var persistence: PersistenceController
    @Environment(\.brandMode) private var mode
    @State private var jobs: [DemixJob] = []
    @State private var models: [ModelInfo] = []
    @State private var selectedModelId = "cdx23-single"
    // MARK: - Feature 2: audition fields. Both blank = full length,
    // which is the default submission. A range is validated in
    // enqueueUpload before any upload starts; errors show inline.
    @State private var auditionStartText = ""
    @State private var auditionDurationText = ""
    @State private var auditionErrorText: String?
    @State private var isTargeted = false
    @State private var errorText: String?
    @State private var pollTask: Task<Void, Never>?
    /// Job ids already persisted to the Library (session-local; the job list
    /// itself doesn't survive restarts, so no cross-launch dedupe needed).
    @State private var recordedJobIDs = Set<String>()
    @State private var showCompare = false
    // MARK: - Feature 3: log tail. logJobID is the job whose backend
    // log tail is shown in the panel under the list (nil = hidden).
    // Only one tail is polled, for the job the user asked to see.
    @State private var logJobID: String?
    @State private var logLines: [String] = []
    @State private var logStatus: String?

    var body: some View {
        VStack(spacing: 0) {
            statusLight
            modelPickerRow
            auditionRangeRow
            if !doneJobs.isEmpty {
                HStack {
                    Text("\(doneJobs.count) finished job\(doneJobs.count == 1 ? "" : "s")")
                        .brandType(.micro, size: 12)
                        .foregroundStyle(Color.brandMuted)
                    Spacer()
                    // Compare needs 2+ finished jobs; the sheet itself
                    // groups by source file and requires same-file picks.
                    Button("Compare jobs…") { showCompare = true }
                        .buttonStyle(.link)
                        .disabled(comparableJobs.count < 2)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
            }
            Divider()
            if jobs.isEmpty {
                emptyState
            } else {
                List {
                    ForEach(jobs) { job in
                        JobRow(job: job, onSaveStem: saveStem,
                               onReveal: revealJob, onMix: openMixer,
                               onCancel: cancelQueuedJob,
                               onShowLogs: toggleLogs,
                               showingLogs: logJobID == job.id)
                    }
                }
                .listStyle(.inset)
                // MARK: - Feature 3: log tail panel for the selected job.
                if let logJob = jobs.first(where: { $0.id == logJobID }) {
                    logTailPanel(for: logJob)
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                HStack {
                    AccountStatusView()
                    Button("Choose File…") { chooseFiles() }
                        .disabled(!backendIsReady)
                }
            }
        }
        .frame(minWidth: 680, minHeight: 480)
        .onAppear {
            if case .starting = backend.state { backend.start() }
            Task { await loadModels() }
            startPolling()
        }
        .onDisappear { pollTask?.cancel() }
        .alert("Error", isPresented: errorBinding) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(errorText ?? "Unknown error. Check the backend, then try again.")
        }
        .sheet(isPresented: $showCompare) {
            CompareView(jobs: comparableJobs) { comparable in
                // Load the picked comparison job's stems into the Mixer.
                if let source = comparable.mixSource {
                    appState.mixerSource = source
                    appState.selectedTab = 2
                    showCompare = false
                }
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isTargeted) { providers in
            guard backendIsReady else { return false }
            for provider in providers {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in enqueueUpload(url) }
                }
            }
            return true
        }
        .overlay {
            if isTargeted {
                BrandBorder(radii: .b, color: .brandAccent)
                    .padding(8)
            }
        }
    }

    // MARK: - Status light

    private var backendIsReady: Bool {
        if case .ready = backend.state { return true }
        return false
    }

    private var isWorking: Bool {
        jobs.contains(where: { $0.isActive })
    }

    /// A single status dot, no visible label (VoiceOver gets one).
    /// Ok = backend ready, pulsing accent = work in flight,
    /// signal = not ready / failed (click the signal dot to retry).
    private var statusLight: some View {
        HStack {
            Spacer()
            statusDot
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var statusColor: Color {
        switch backend.state {
        case .ready: isWorking ? Color.brandAccent : Color.brandOk
        case .starting, .failed: Color.brandSignal
        }
    }

    private var statusLabel: String {
        switch backend.state {
        case .ready: isWorking ? "Processing" : "Backend ready"
        case .starting: "Backend starting"
        case .failed: "Backend failed"
        }
    }

    @ViewBuilder
    private var statusDot: some View {
        let dot = Circle()
            .fill(statusColor)
            .frame(width: 10, height: 10)
            .accessibilityLabel(statusLabel)
        if case .failed = backend.state {
            Button(action: { backend.retry() }) { dot }
                .buttonStyle(.plain)
        } else if isWorking, case .ready = backend.state {
            dot.phaseAnimator([1.0, 0.35]) { content, phase in
                content.opacity(phase)
            } animation: { _ in
                .easeInOut(duration: 0.8)
            }
        } else {
            dot
        }
    }

    /// Model picker: fetched from /api/models, falling back to the CDX23
    /// list if the backend predates the endpoint. Unavailable models are
    /// shown greyed out so a missing runner is visible, not a mystery error.
    private var modelPickerRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                BrandLabel("Model")
                Picker("", selection: $selectedModelId) {
                    ForEach(models) { model in
                        Text(model.available ? model.name : "\(model.name) (not connected)")
                            .tag(model.id)
                            .disabled(!model.available)
                    }
                }
                .pickerStyle(.menu)
                Spacer()
            }
            if let model = models.first(where: { $0.id == selectedModelId }) {
                Text(model.description)
                    .brandType(.body, size: 12)
                    .foregroundStyle(Color.brandMuted)
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    // MARK: - Feature 2: audition range row

    /// Start + duration fields for a time-range audition. Both blank
    /// means the whole file (the default). Only one filled is allowed:
    /// start-only auditions to the end of the file, duration-only
    /// auditions from the start. The backend still validates the range
    /// against the real source duration and rejects out-of-range
    /// requests with a 400, which surfaces as an upload error.
    private var auditionRangeRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                BrandLabel("Audition range")
                TextField("Start (s)", text: $auditionStartText)
                    .brandField()
                    .frame(width: 90)
                    .onChange(of: auditionStartText) { _, _ in auditionErrorText = nil }
                Text("s").brandType(.body, size: 12).foregroundStyle(Color.brandMuted)
                TextField("Duration (s)", text: $auditionDurationText)
                    .brandField()
                    .frame(width: 110)
                    .onChange(of: auditionDurationText) { _, _ in auditionErrorText = nil }
                Text("s").brandType(.body, size: 12).foregroundStyle(Color.brandMuted)
                Text("Blank = full length")
                    .brandType(.body, size: 12)
                    .foregroundStyle(Color.brandMuted)
                Spacer()
            }
            if let auditionErrorText {
                Text(auditionErrorText)
                    .brandType(.body, size: 12)
                    .foregroundStyle(Color.brandSignal)
            } else {
                Text("Only this range is demixed — faster than the full file, and labelled AUDITION so it can't be confused with a full demix.")
                    .brandType(.body, size: 12)
                    .foregroundStyle(Color.brandMuted)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    // MARK: - Feature 1: compare

    private var doneJobs: [DemixJob] { jobs.filter { $0.isDone } }

    /// Finished session jobs as comparable entries. A job whose folder
    /// vanished (or whose stems are missing) still compares on metrics
    /// but has no Mixer source, so its Load button stays disabled.
    private var comparableJobs: [ComparableJob] {
        doneJobs.map { job in
            ComparableJob(id: job.id, filename: job.filename,
                          modelName: job.modelName,
                          metrics: job.metrics,
                          isAudition: job.isAudition,
                          startSeconds: job.startSeconds,
                          durationSeconds: job.durationSeconds,
                          mixSource: mixSourceFromJobDir(
                              jobID: job.id, filename: job.filename,
                              jobDirPath: job.jobDir))
        }
    }

    private func loadModels() async {
        if let fetched = await DemixerClient.shared.models(), !fetched.isEmpty {
            models = fetched
        } else {
            models = [
                ModelInfo(id: "cdx23-single", name: "CDX23 (single)",
                          description: "One CDX23 checkpoint. Fastest.",
                          stems: ["dialog", "music", "effect"], available: true),
                ModelInfo(id: "cdx23-ensemble", name: "CDX23 ensemble",
                          description: "All 3 CDX23 checkpoints averaged.",
                          stems: ["dialog", "music", "effect"], available: true),
                ModelInfo(id: "cdx23-ensemble-s3", name: "CDX23 ensemble, shifts 3",
                          description: "3 checkpoints + shifts=3, overlap=0.9. Slowest.",
                          stems: ["dialog", "music", "effect"], available: true),
            ]
        }
        if models.first(where: { $0.id == selectedModelId })?.available != true {
            selectedModelId = models.first(where: { $0.available })?.id ?? "cdx23-single"
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "film")
                .font(.system(size: 48))
                .foregroundStyle(Color.brandMuted)
            BrandHeading("Drop a video file here")
            Text(Brand.voice(
                screen: "Audio is extracted and split into dialog / music / effect stems.",
                paper: "The audio is extracted and split into dialog, music, and effect stems.",
                mode: mode))
                .foregroundStyle(Color.brandMuted)
            // Feature 3: batching is just choosing several files —
            // they queue and demix one at a time, in order.
            Text(Brand.voice(
                screen: "Choose several files to queue them: they demix one at a time, in order.",
                paper: "Choose several files to queue them. They demix one at a time, in order.",
                mode: mode))
                .brandType(.body, size: 12)
                .foregroundStyle(Color.brandMuted)
            Button("Choose File…") { chooseFiles() }
                .buttonStyle(.brandPrimary)
                .disabled(!backendIsReady)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Feature 3: log tail panel

    /// Backend log tail for one job, refreshed by the poll loop while
    /// visible. Monospaced, scrollable, newest at the bottom.
    private func logTailPanel(for job: DemixJob) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Logs — \(job.filename)")
                    .brandType(.body, size: 12)
                    .fontWeight(.semibold)
                if let logStatus, !logStatus.isEmpty {
                    Text("(\(logStatus))").brandType(.body, size: 12).foregroundStyle(Color.brandMuted)
                }
                Spacer()
                Button("Hide logs") { logJobID = nil }
                    .buttonStyle(.link)
                    .brandType(.body, size: 12)
            }
            ScrollView {
                Text(logLines.isEmpty
                     ? "No log lines yet for this job."
                     : logLines.joined(separator: "\n"))
                    .brandType(.body, size: 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(6)
            }
            .frame(height: 120)
            .background(Color.brandSurface2)
            .clipShape(mode == .paper ? AnyShape(SketchShape(radii: .s, wobble: 0)) : AnyShape(Rectangle()))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .brandPanel(paperRotation: -0.35)
    }

    private func toggleLogs(_ job: DemixJob) {
        if logJobID == job.id {
            logJobID = nil
        } else {
            logJobID = job.id
            logLines = []
            logStatus = job.status
            Task { @MainActor in await refreshLogs() }
        }
    }

    private func refreshLogs() async {
        guard let id = logJobID else { return }
        do {
            let tail = try await DemixerClient.shared.logs(jobID: id)
            logLines = tail.lines
            logStatus = tail.status
        } catch {
            // Transient hiccup; keep the last tail rather than blanking it.
        }
    }

    /// Feature 3: cancel a PENDING job. The backend removes it from the
    /// queue and marks it cancelled; the row stays visible as
    /// "Cancelled" (out of the queue, never polled again) so the result
    /// is visible rather than silently vanishing. A 409 here means the
    /// job started running between render and tap — it keeps running,
    /// untouched, and the next poll shows its running state.
    private func cancelQueuedJob(_ job: DemixJob) {
        Task { @MainActor in
            do {
                let st = try await DemixerClient.shared.cancel(jobID: job.id)
                job.status = st.status
                job.stage = st.stage ?? st.status
                job.queuePosition = nil
                job.message = st.message
                job.elapsedSeconds = st.elapsedSeconds ?? 0.0
            } catch {
                errorText = "Cancel failed: \(error.localizedDescription)"
            }
        }
    }

    private var errorBinding: Binding<Bool> {
        Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })
    }

    // MARK: - Uploads

    private func enqueueUpload(_ url: URL) {
        // Feature 2: validate the audition fields here, before any
        // upload, with a visible inline error — never a silent failure.
        let (start, startError) = parseAuditionField(auditionStartText, name: "Start")
        let (duration, durationError) = parseAuditionField(auditionDurationText, name: "Duration")
        if let startError { auditionErrorText = startError; return }
        if let durationError { auditionErrorText = durationError; return }
        if let start, start < 0 {
            auditionErrorText = "Start must be 0 or later."
            return
        }
        if let duration, duration <= 0 {
            auditionErrorText = "Duration must be greater than 0."
            return
        }
        auditionErrorText = nil
        let modelId = selectedModelId
        let modelName = models.first(where: { $0.id == modelId })?.name ?? ""
        Task { @MainActor in
            do {
                let jobID = try await DemixerClient.shared.upload(
                    fileURL: url, modelId: modelId,
                    startSeconds: start, durationSeconds: duration)
                let job = DemixJob(id: jobID, filename: url.lastPathComponent)
                job.modelName = modelName
                job.startSeconds = start ?? 0.0
                job.durationSeconds = duration ?? 0.0
                job.isAudition = start != nil || duration != nil
                jobs.append(job)
            } catch {
                errorText = "Upload failed: \(error.localizedDescription)"
            }
        }
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .audio]
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.begin { response in
            guard response == .OK else { return }
            for url in panel.urls {
                enqueueUpload(url)
            }
        }
    }

    // MARK: - Polling

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { @MainActor in
            while !Task.isCancelled {
                // Don't pointlessly hit the backend when nothing is in flight.
                if jobs.contains(where: { $0.isActive }) {
                    await refreshJobs()
                }
                // Feature 3: the visible log tail refreshes on the same
                // cadence, even for a finished job whose tail is open.
                if logJobID != nil {
                    await refreshLogs()
                }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    private func refreshJobs() async {
        for job in jobs where job.isActive {
            do {
                let st = try await DemixerClient.shared.status(jobID: job.id)
                let wasActive = job.isActive
                job.status = st.status
                job.progress = st.progress
                job.message = st.message
                job.stems = st.stems
                job.jobDir = st.jobDirURL?.path ?? ""
                job.metrics = st.metrics
                // Feature 3: queue position, stage, elapsed.
                job.queuePosition = st.queuePosition
                job.stage = st.stage ?? st.status
                job.elapsedSeconds = st.elapsedSeconds ?? 0.0
                // Feature 2: authoritative range from the job view
                // (finalised once the backend knows the source length).
                job.startSeconds = st.startSeconds ?? 0.0
                job.durationSeconds = st.durationSeconds ?? st.duration
                job.sourceDurationSeconds = st.sourceDurationSeconds
                job.isAudition = st.isAuditionJob
                if let name = st.modelName, !name.isEmpty { job.modelName = name }
                if st.status == "error" { job.isFailed = true }
                // A finished job joins the persistent Library exactly once.
                if st.status == "done", wasActive,
                   !recordedJobIDs.contains(job.id),
                   let jobDirURL = st.jobDirURL {
                    recordedJobIDs.insert(job.id)
                    persistence.addRecord(videoName: job.filename,
                                          jobDir: jobDirURL,
                                          duration: st.duration)
                }
            } catch {
                // transient hiccup; keep last known state
            }
        }
    }

    // MARK: - Stems

    private func saveStem(_ stem: StemInfo, for job: DemixJob) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.wav]
        panel.nameFieldStringValue = "\(job.baseName)_\(stem.name).wav"
        panel.begin { response in
            guard response == .OK, let dest = panel.url else { return }
            Task { @MainActor in
                do {
                    let tmp = try await DemixerClient.shared.downloadStem(
                        jobID: job.id, stem: stem)
                    if FileManager.default.fileExists(atPath: dest.path) {
                        try FileManager.default.removeItem(at: dest)
                    }
                    try FileManager.default.moveItem(at: tmp, to: dest)
                } catch {
                    errorText = "Save failed: \(error.localizedDescription)"
                }
            }
        }
    }

    private func revealJob(_ job: DemixJob) {
        guard !job.jobDir.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(
            [URL(fileURLWithPath: job.jobDir)])
    }

    private func openMixer(_ job: DemixJob) {
        // fromJob touches @MainActor DemixJob state; hop there explicitly.
        Task { @MainActor in
            switch MixSource.fromJob(job) {
            case .success(let source):
                appState.mixerSource = source
                appState.selectedTab = 2
            case .failure(let error):
                errorText = error.message
            }
        }
    }
}

struct JobRow: View {
    @ObservedObject var job: DemixJob
    var onSaveStem: (StemInfo, DemixJob) -> Void
    var onReveal: (DemixJob) -> Void
    var onMix: (DemixJob) -> Void
    // MARK: - Feature 3: cancel (pending jobs only) + log tail toggle.
    var onCancel: (DemixJob) -> Void
    var onShowLogs: (DemixJob) -> Void
    var showingLogs: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "film").foregroundStyle(Color.brandMuted)
                Text(job.filename)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .truncationMode(.middle)
                // Feature 2: audition jobs are labelled on the row
                // itself, not just in a detail view.
                if job.isAudition {
                    AuditionBadgeView(startSeconds: job.startSeconds,
                                      durationSeconds: job.durationSeconds)
                }
                Spacer()
                if !job.modelName.isEmpty {
                    Text(job.modelName).brandType(.body, size: 11).foregroundStyle(Color.brandMuted)
                }
                // Feature 3: queue position / Running / Done, not just
                // the raw backend status.
                Text(job.queueLabel).brandType(.body, size: 12).foregroundStyle(Color.brandMuted)
            }
            if job.status == "queued" {
                // Waiting in the batch queue: honest spinner, no
                // progress bar, plus the position and a real Cancel.
                HStack(spacing: 8) {
                    ProgressView()
                        .scaleEffect(0.7)
                    Text(job.message).brandType(.body, size: 12).foregroundStyle(Color.brandMuted)
                    Spacer()
                    Button("Cancel") { onCancel(job) }
                        .buttonStyle(.link)
                        .brandType(.body, size: 12)
                        .help("Cancel this queued job. Running jobs cannot be cancelled — once a job starts demixing it runs to completion.")
                }
            } else if job.isRunning {
                // Feature 3: NO determinate progress bar here on
                // purpose. The backend's progress is stage completion
                // only and does not move inside the demix, so a bar
                // would sit still and imply a fake percentage. The live
                // signal is the stage message + ticking elapsed time.
                // Deliberately NO Cancel button on a running job: the
                // backend refuses to cancel running jobs (HTTP 409),
                // so a button here would be a fake affordance.
                HStack(spacing: 8) {
                    ProgressView()
                        .scaleEffect(0.7)
                    Text("\(job.message) • \(secondsString(job.elapsedSeconds)) elapsed")
                        .brandType(.body, size: 12).foregroundStyle(Color.brandMuted)
                    Spacer()
                    Button(showingLogs ? "Hide logs" : "Logs") { onShowLogs(job) }
                        .buttonStyle(.link)
                        .brandType(.body, size: 12)
                }
            } else if job.isFailed {
                Text(job.message).brandType(.body, size: 12).foregroundStyle(Color.brandSignal)
            } else if job.isCancelled {
                // Out of the queue, terminal, never polled again. The
                // row stays so the cancellation itself is visible.
                Text(job.message).brandType(.body, size: 12).foregroundStyle(Color.brandMuted)
            } else {
                Text(job.message).brandType(.body, size: 12).foregroundStyle(Color.brandMuted)
            }
            if job.isDone {
                HStack {
                    Spacer()
                    Button(showingLogs ? "Hide logs" : "Logs") { onShowLogs(job) }
                        .buttonStyle(.link)
                        .brandType(.body, size: 12)
                }
                if let metrics = job.metrics {
                    MetricsSummaryView(metrics: metrics)
                }
                ForEach(job.stems) { stem in
                    HStack {
                        Image(systemName: "waveform").foregroundStyle(Color.brandMuted)
                        Text("\(stem.name).wav").brandType(.body, size: 13)
                        Spacer()
                        Button("Save…") { onSaveStem(stem, job) }
                            .buttonStyle(.link)
                    }
                }
                HStack {
                    Spacer()
                    Button("Mix") { onMix(job) }
                        .buttonStyle(.link)
                        .brandType(.body, size: 12)
                    Button("Reveal in Finder") { onReveal(job) }
                        .buttonStyle(.link)
                        .brandType(.body, size: 12)
                }
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Feature 1: model A/B comparison

/// One finished job, from the Demix tab or the Library, in the shape the
/// Compare sheet needs. `mixSource` is nil when the stems are not on
/// this Mac, in which case metrics still compare but Load stays disabled.
struct ComparableJob: Identifiable {
    let id: String
    let filename: String
    let modelName: String
    let metrics: JobMetrics?
    // MARK: - Feature 2: audition range; defaults = full-length job.
    let isAudition: Bool
    let startSeconds: Double
    let durationSeconds: Double
    let mixSource: MixSource?

    init(id: String, filename: String, modelName: String,
         metrics: JobMetrics?, isAudition: Bool = false,
         startSeconds: Double = 0.0, durationSeconds: Double = 0.0,
         mixSource: MixSource?) {
        self.id = id
        self.filename = filename
        self.modelName = modelName
        self.metrics = metrics
        // Library jobs carry the range in metrics.json; prefer it
        // when the caller did not supply a live-job range.
        self.isAudition = isAudition || (metrics?.isAuditionJob ?? false)
        self.startSeconds = startSeconds != 0.0 ? startSeconds
            : (metrics?.startSeconds ?? 0.0)
        self.durationSeconds = durationSeconds != 0.0 ? durationSeconds
            : (metrics?.durationSeconds ?? 0.0)
        self.mixSource = mixSource
    }
}

/// Side-by-side metrics for 2+ finished jobs of the SAME source file.
/// The source picker only offers files with 2+ jobs, so a cross-file
/// comparison cannot be built by accident. No winner is declared:
/// metrics describe levels and timing only — listen to judge quality,
/// and remember there is no SDR or ground-truth score.
struct CompareView: View {
    let jobs: [ComparableJob]
    var onLoad: (ComparableJob) -> Void

    /// Stem keys present in any selected job's metrics, in a stable
    /// order (legacy trio first, then Demucs sources), so a 6-stem
    /// job compares on all six tracks instead of only dialog/music/effect.
    private var compareStemKeys: [String] {
        let order = ["dialog", "music", "effect", "vocals", "drums", "bass", "guitar", "piano", "other"]
        let present = Set(selectedJobs.compactMap { $0.metrics?.stems?.keys }.flatMap { $0 })
        return order.filter { present.contains($0) }
            + present.filter { !order.contains($0) }.sorted()
    }

    @Environment(\.dismiss) private var dismiss
    @State private var selectedFile: String?
    @State private var selectedIDs = Set<String>()

    private var sourceFiles: [String] {
        let counts = Dictionary(grouping: jobs, by: { $0.filename })
        return counts.filter { $0.value.count >= 2 }.map { $0.key }.sorted()
    }

    private var fileJobs: [ComparableJob] {
        guard let file = selectedFile else { return [] }
        return jobs.filter { $0.filename == file }
    }

    private var selectedJobs: [ComparableJob] {
        fileJobs.filter { selectedIDs.contains($0.id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                BrandHeading("Compare jobs")
                Spacer()
                Button("Done") { dismiss() }
            }
            Text("Metrics describe levels and timing only. There is no ground-truth score — listen to the stems to judge quality; no model is declared a winner here.")
                .brandType(.body, size: 12)
                .foregroundStyle(Color.brandMuted)
            if sourceFiles.isEmpty {
                Text("Need 2+ finished jobs for the same source file before anything can be compared.")
                    .foregroundStyle(Color.brandMuted)
            } else {
                Picker("Source file:", selection: $selectedFile) {
                    ForEach(sourceFiles, id: \.self) { file in
                        Text(file).tag(Optional(file))
                    }
                }
                .pickerStyle(.menu)
                .onAppear {
                    if selectedFile == nil { selectedFile = sourceFiles.first }
                }
                .onChange(of: selectedFile) { _, _ in selectedIDs = [] }
                List {
                    ForEach(fileJobs) { job in
                        Toggle(isOn: Binding(
                            get: { selectedIDs.contains(job.id) },
                            set: { on in
                                if on { selectedIDs.insert(job.id) }
                                else { selectedIDs.remove(job.id) }
                            })) {
                            Text(job.modelName.isEmpty ? job.id : job.modelName)
                        }
                    }
                }
                .frame(height: 120)
                if selectedJobs.count >= 2 {
                    ScrollView(.horizontal) {
                        VStack(alignment: .leading, spacing: 4) {
                            compareRow(label: "Model") { job in
                                job.modelName.isEmpty ? "—" : job.modelName
                            }
                            // Feature 2: an audition job in a comparison
                            // must be recognisable as trimmed, not full.
                            compareRow(label: "Range") { job in
                                job.isAudition
                                    ? "AUDITION \(secondsString(job.startSeconds))–\(secondsString(job.startSeconds + job.durationSeconds))"
                                    : "Full length"
                            }
                            compareRow(label: "Runtime") { job in
                                job.metrics?.runtimeSeconds.map(secondsString) ?? "—"
                            }
                            compareRow(label: "Device") { job in
                                job.metrics?.device ?? "—"
                            }
                            compareRow(label: "Input duration") { job in
                                job.metrics?.inputDurationSeconds.map(secondsString) ?? "—"
                            }
                            ForEach(compareStemKeys, id: \.self) { key in
                                compareRow(label: "\(key) RMS") { job in
                                    job.metrics?.stems?[key].map { dbFSString($0.rms) } ?? "—"
                                }
                                compareRow(label: "\(key) peak") { job in
                                    job.metrics?.stems?[key].map { dbFSString($0.peak) } ?? "—"
                                }
                            }
                            compareRow(label: "Residual") { job in
                                guard let metrics = job.metrics else { return "—" }
                                if metrics.isDerivedResidual {
                                    return "derived, not a quality signal"
                                }
                                return metrics.residualRms.map(dbFSString) ?? "—"
                            }
                            HStack(spacing: 16) {
                                Text("").frame(width: 110, alignment: .leading)
                                ForEach(selectedJobs) { job in
                                    Button("Load in Mixer") { onLoad(job) }
                                        .buttonStyle(.link)
                                        .disabled(job.mixSource == nil)
                                        .frame(width: 170, alignment: .leading)
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    }
                } else {
                    Text("Select 2 or more jobs above to compare them.")
                        .brandType(.body, size: 12)
                        .foregroundStyle(Color.brandMuted)
                }
            }
            Spacer()
        }
        .padding()
        .frame(minWidth: 680, minHeight: 480)
    }

    private func compareRow(label: String,
                            value: @escaping (ComparableJob) -> String) -> some View {
        HStack(spacing: 16) {
            Text(label).brandType(.body, size: 12).foregroundStyle(Color.brandMuted)
                .frame(width: 110, alignment: .leading)
            ForEach(selectedJobs) { job in
                Text(value(job)).brandType(.data, size: 12)
                    .frame(width: 170, alignment: .leading)
                    .lineLimit(2)
            }
        }
    }
}
