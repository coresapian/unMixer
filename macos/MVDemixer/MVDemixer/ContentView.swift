import SwiftUI
import UniformTypeIdentifiers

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
    @Published var isFailed = false

    init(id: String, filename: String) {
        self.id = id
        self.filename = filename
    }

    var isDone: Bool { status == "done" }
    var isActive: Bool { !isDone && !isFailed }

    var baseName: String {
        (filename as NSString).deletingPathExtension
    }

    var statusText: String {
        switch status {
        case "queued": return "Queued"
        case "extracting": return "Extracting audio…"
        case "demixing": return "Demixing…"
        case "done": return "Done"
        case "error": return "Failed"
        default: return status.capitalized
        }
    }
}

struct ContentView: View {
    @EnvironmentObject private var backend: BackendManager
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var persistence: PersistenceController
    @State private var jobs: [DemixJob] = []
    @State private var models: [ModelInfo] = []
    @State private var selectedModelId = "cdx23-single"
    @State private var isTargeted = false
    @State private var errorText: String?
    @State private var pollTask: Task<Void, Never>?
    /// Job ids already persisted to the Library (session-local; the job list
    /// itself doesn't survive restarts, so no cross-launch dedupe needed).
    @State private var recordedJobIDs = Set<String>()

    var body: some View {
        VStack(spacing: 0) {
            statusLight
            modelPickerRow
            Divider()
            if jobs.isEmpty {
                emptyState
            } else {
                List {
                    ForEach(jobs) { job in
                        JobRow(job: job, onSaveStem: saveStem,
                               onReveal: revealJob, onMix: openMixer)
                    }
                }
                .listStyle(.inset)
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
            Text(errorText ?? "Unknown error")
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
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.accentColor, lineWidth: 3)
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
    /// Green = backend ready, pulsing yellow = work in flight,
    /// red = not ready / failed (click the red dot to retry).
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
        case .ready: isWorking ? .yellow : .green
        case .starting, .failed: .red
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
                Text("Model:").font(.callout).foregroundStyle(.secondary)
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
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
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
                .foregroundStyle(.secondary)
            Text("Drop a video file here").font(.title2)
            Text("Audio is extracted and split into dialog / music / effect stems.")
                .foregroundStyle(.secondary)
            Button("Choose File…") { chooseFiles() }
                .disabled(!backendIsReady)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var errorBinding: Binding<Bool> {
        Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })
    }

    // MARK: - Uploads

    private func enqueueUpload(_ url: URL) {
        let modelId = selectedModelId
        let modelName = models.first(where: { $0.id == modelId })?.name ?? ""
        Task { @MainActor in
            do {
                let jobID = try await DemixerClient.shared.upload(fileURL: url, modelId: modelId)
                let job = DemixJob(id: jobID, filename: url.lastPathComponent)
                job.modelName = modelName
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
                job.jobDir = st.jobDir
                if let name = st.modelName, !name.isEmpty { job.modelName = name }
                if st.status == "error" { job.isFailed = true }
                // A finished job joins the persistent Library exactly once.
                if st.status == "done", wasActive,
                   !recordedJobIDs.contains(job.id) {
                    recordedJobIDs.insert(job.id)
                    persistence.addRecord(videoName: job.filename,
                                          jobDir: URL(fileURLWithPath: st.jobDir),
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

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "film").foregroundStyle(.secondary)
                Text(job.filename)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                if !job.modelName.isEmpty {
                    Text(job.modelName).font(.caption2).foregroundStyle(.secondary)
                }
                Text(job.statusText).font(.caption).foregroundStyle(.secondary)
            }
            if job.status == "queued" {
                // Waiting on the demixer lock: honest spinner, no progress bar.
                HStack(spacing: 8) {
                    ProgressView()
                        .scaleEffect(0.7)
                    Text(job.message).font(.caption).foregroundStyle(.secondary)
                }
            } else if job.isActive {
                ProgressView(value: job.progress) {
                    Text(job.message).font(.caption)
                }
            } else if job.isFailed {
                Text(job.message).font(.caption).foregroundStyle(.red)
            } else {
                Text(job.message).font(.caption).foregroundStyle(.secondary)
            }
            if job.isDone {
                ForEach(job.stems) { stem in
                    HStack {
                        Image(systemName: "waveform").foregroundStyle(.secondary)
                        Text("\(stem.name).wav").font(.callout)
                        Spacer()
                        Button("Save…") { onSaveStem(stem, job) }
                            .buttonStyle(.link)
                    }
                }
                HStack {
                    Spacer()
                    Button("Mix") { onMix(job) }
                        .buttonStyle(.link)
                        .font(.caption)
                    Button("Reveal in Finder") { onReveal(job) }
                        .buttonStyle(.link)
                        .font(.caption)
                }
            }
        }
        .padding(.vertical, 4)
    }
}
