import SwiftUI
import AVKit
import AVFoundation
import DSWaveformImage
import DSWaveformImageViews

// MARK: - Mix source

/// Everything the mixer needs: the video plus its three stems.
/// Built either from a finished live job (MixSource.fromJob) or from a
/// persisted Library record (DemixRecord.mixSource()).
/// Why a MixSource couldn't be built. Carries a human-readable message.
struct MixSourceError: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct MixStem: Identifiable {
    let key: String
    let title: String
    let url: URL
    var id: String { key }
}

struct MixSource: Identifiable {
    let id: String
    let baseName: String
    let videoURL: URL
    /// Ordered stems for this job. 3 for cinematic models
    /// (dialog/music/effect), 6 for HTDemucs 6s
    /// (vocals/drums/bass/guitar/piano/other) — never summed.
    let stems: [MixStem]
    /// Channel levels (0...1) by stem key, used to prefill the strips:
    /// 0.8 for fresh jobs, the record's last-used levels when reopened
    /// from the Library (3-stem records only; 6-stem levels reset).
    var initialLevels: [String: Double] = [:]
    /// Library record id when opened from the Library (nil for live jobs).
    var recordID: UUID?

    init(id: String, baseName: String, videoURL: URL, stems: [MixStem],
         initialLevels: [String: Double] = [:], recordID: UUID? = nil) {
        self.id = id
        self.baseName = baseName
        self.videoURL = videoURL
        self.stems = stems
        self.initialLevels = initialLevels
        self.recordID = recordID
    }

    /// Legacy 3-stem convenience init (Persistence / Compare paths).
    init(id: String, baseName: String, videoURL: URL,
         dialogURL: URL, musicURL: URL, effectURL: URL,
         initialLevels: (dialog: Double, music: Double, effect: Double) = (0.8, 0.8, 0.8),
         recordID: UUID? = nil) {
        self.init(id: id, baseName: baseName, videoURL: videoURL,
                  stems: [MixStem(key: "dialog", title: "Dialog", url: dialogURL),
                          MixStem(key: "music", title: "Music", url: musicURL),
                          MixStem(key: "effect", title: "Effect", url: effectURL)],
                  initialLevels: ["dialog": initialLevels.dialog,
                                  "music": initialLevels.music,
                                  "effect": initialLevels.effect],
                  recordID: recordID)
    }

    func stemURL(for key: String) -> URL? {
        stems.first(where: { $0.key == key })?.url
    }

    /// Builds a source from a finished live job by scanning its job dir.
    /// Stems are matched by filename suffix, not by reconstructed name, so
    /// this keeps working when api.py sanitizes odd upload filenames.
    /// 6-stem jobs are tried first, then the legacy 3-stem trio.
    @MainActor
    static func fromJob(_ job: DemixJob) -> Result<MixSource, MixSourceError> {
        let dir = URL(fileURLWithPath: job.jobDir)
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil) else {
            return .failure(MixSourceError(message: "Job folder not found:\n\(job.jobDir)"))
        }
        guard let videoURL = items.first(
            where: { $0.lastPathComponent.hasPrefix("upload.") }) else {
            return .failure(MixSourceError(message: "Missing video (upload.*) in job folder:\n\(job.jobDir)"))
        }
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
            let base = (job.filename as NSString).deletingPathExtension
            return .success(MixSource(id: job.id, baseName: base, videoURL: videoURL, stems: stems))
        }
        let three: [(String, String)] = [("dialog", "Dialog"), ("music", "Music"), ("effect", "Effect")]
        if let stems = stems(for: three) {
            let base = (job.filename as NSString).deletingPathExtension
            return .success(MixSource(id: job.id, baseName: base, videoURL: videoURL, stems: stems))
        }
        return .failure(MixSourceError(message: "Missing stem files in job folder:\n\(job.jobDir)"))
    }
}

// MARK: - Mixer model

@MainActor
final class MixerModel: ObservableObject {
    struct Channel: Identifiable {
        let key: String          // dialog | music | effect
        let title: String
        var level: Double        // 0...1
        var muted: Bool = false
        var pan: Double = 0      // -1 = left, 0 = centre, +1 = right
        var solo: Bool = false
        var id: String { key }
        var effectiveLevel: Double { muted ? 0 : level }
    }

    /// Solo-aware playback level: if any track is soloed, every
    /// non-solo track is silent regardless of its own level/mute.
    func playbackLevel(for ch: Channel) -> Double {
        if ch.muted { return 0 }
        if channels.contains(where: { $0.solo }) && !ch.solo { return 0 }
        return ch.level
    }

    private func refreshNodeLevels() {
        for ch in channels {
            nodes[ch.key]?.volume = Float(playbackLevel(for: ch))
            nodes[ch.key]?.pan = Float(ch.pan)
        }
    }

    @Published var channels: [Channel]
    @Published var isPlaying = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var loadError: String?
    @Published var exportMessage: String?
    @Published var isExporting = false
    /// DSWaveformImage analyzer samples per stem (8192, library
    /// scale: 0 = loud, 1 = silence), filled asynchronously after
    /// init so a long file does not block the UI.
    @Published var waveforms: [String: [Float]] = [:]

    private(set) var player: AVPlayer?

    private let source: MixSource
    private let engine = AVAudioEngine()
    private var nodes: [String: AVAudioPlayerNode] = [:]
    private var files: [String: AVAudioFile] = [:]
    private var timeObserver: Any?

    init(source: MixSource) {
        self.source = source
        channels = source.stems.map { stem in
            Channel(key: stem.key, title: stem.title,
                    level: source.initialLevels[stem.key] ?? 0.8)
        }
        player = AVPlayer(url: source.videoURL)
        // Stems (AVAudioEngine) are the ONLY audio. The video file carries
        // the original full mix, so if AVPlayer audio is left on, the
        // original track plays at full volume underneath the stems and
        // the Dialog/Music/Effect sliders appear to do nothing.
        player?.volume = 0
        player?.isMuted = true
        setupEngine()
        observeTime()
    }

    /// Current channel levels by stem key, so the Library record can
    /// remember them (3-stem records only; see Persistence).
    func currentLevels() -> [String: Double] {
        Dictionary(uniqueKeysWithValues: channels.map { ($0.key, $0.level) })
    }

    private func setupEngine() {
        do {
            for ch in channels {
                guard let url = source.stemURL(for: ch.key) else { continue }
                let file = try AVAudioFile(forReading: url)
                let node = AVAudioPlayerNode()
                engine.attach(node)
                engine.connect(node, to: engine.mainMixerNode,
                               format: file.processingFormat)
                node.scheduleFile(file, at: nil)
                node.volume = Float(playbackLevel(for: ch))
                node.pan = Float(ch.pan)
                files[ch.key] = file
                nodes[ch.key] = node
            }
            // Stem length is the reliable duration (video item may not be loaded yet).
            // Any stem works: all stems from one job share a length.
            if let firstKey = source.stems.first?.key, let f = files[firstKey] {
                duration = Double(f.length) / f.processingFormat.sampleRate
            }
        } catch {
            loadError = "Could not open stem audio:\n\(error.localizedDescription)"
        }
    }

    private func observeTime() {
        // Queue nil + a MainActor Task is the safe shape: a periodic
        // observer fired from AVFoundation is not a MainActor task, so
        // MainActor.assumeIsolated here was not a guarantee, and the
        // observer is the only thing driving the playhead. If it stops,
        // the playhead freezes even though the video keeps playing.
        timeObserver = player?.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.1, preferredTimescale: 600),
            queue: nil) { [weak self] t in
            let s = CMTimeGetSeconds(t)
            guard s.isFinite else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.currentTime = s
                if self.duration > 0, s >= self.duration - 0.05 {
                    self.pause()
                }
            }
        }
    }

    /// Re-adds the time observer if it was ever removed. Called on
    /// appear and on play, so switching tabs can never leave the
    /// playhead frozen for the rest of the session.
    func ensureTimeObserver() {
        if timeObserver == nil { observeTime() }
    }

    func teardown() {
        pause()
        if let o = timeObserver {
            player?.removeTimeObserver(o)
            timeObserver = nil
        }
        engine.stop()
    }

    // MARK: - Waveforms

    /// Waveform data now comes from the DSWaveformImage library, not
    /// from a hand-rolled peak scan. WaveformAnalyzer returns 8192
    /// samples per stem (measured 1.9 s on a 3055 s stem), so zooming
    /// has real detail to show instead of 600 stretched buckets.
    /// NOTE on the sample scale, verified from the library's source
    /// and by spike: the values are dB-derived and inverted — 0 is
    /// loud, 1 is silence. They are passed straight to the library's
    /// own WaveformShape, which renders them correctly; do NOT
    /// re-interpret them as peak magnitudes elsewhere.
    func loadWaveforms(sampleCount: Int = 8192) {
        let urls = source.stems.map { ($0.key, $0.url) }
        for (key, url) in urls {
            // The detached task is a pure operation over Sendable
            // inputs (URL + Int): it never captures self, so there is
            // no captured-var reference in concurrently-executing
            // code. It returns the samples, and the mutation of the
            // @MainActor-isolated `waveforms` happens back in this
            // model's own isolation, in the surrounding Task.
            Task { [weak self] in
                let samples = await Task.detached {
                    try? await WaveformAnalyzer()
                        .samples(fromAudioAt: url, count: sampleCount)
                }.value
                guard let self, let samples else { return }
                self.waveforms[key] = samples
            }
        }
    }

    // MARK: - Channels

    func setLevel(_ key: String, _ value: Double) {
        guard let i = channels.firstIndex(where: { $0.key == key }) else { return }
        channels[i].level = value
        nodes[key]?.volume = Float(playbackLevel(for: channels[i]))
    }

    func toggleMute(_ key: String) {
        guard let i = channels.firstIndex(where: { $0.key == key }) else { return }
        channels[i].muted.toggle()
        nodes[key]?.volume = Float(playbackLevel(for: channels[i]))
    }

    func toggleSolo(_ key: String) {
        guard let i = channels.firstIndex(where: { $0.key == key }) else { return }
        channels[i].solo.toggle()
        refreshNodeLevels()
    }

    func setPan(_ key: String, _ value: Double) {
        guard let i = channels.firstIndex(where: { $0.key == key }) else { return }
        channels[i].pan = value
        nodes[key]?.pan = Float(value)
    }

    // MARK: - Transport

    func togglePlay() { isPlaying ? pause() : play() }

    func play() {
        guard loadError == nil else { return }
        let wasRunning = engine.isRunning
        do {
            if !wasRunning { try engine.start() }
        } catch {
            loadError = "Audio engine failed to start:\n\(error.localizedDescription)"
            return
        }
        if duration > 0, currentTime >= duration - 0.05 {
            seek(to: 0, resume: true)
            return
        }
        // After an engine stop (tab switch / teardown), the scheduled
        // segments need re-seating at the current time, otherwise the
        // stems restart from 0 while the video plays from currentTime.
        if !wasRunning { seek(to: currentTime, resume: false) }
        nodes.values.forEach { if !$0.isPlaying { $0.play() } }
        player?.isMuted = true
        player?.play()
        isPlaying = true
    }

    func pause() {
        player?.pause()
        nodes.values.forEach { $0.pause() }
        isPlaying = false
    }

    func seek(to seconds: Double, resume: Bool? = nil) {
        let wasPlaying = resume ?? isPlaying
        pause()
        let t = max(0, min(seconds, duration))
        currentTime = t
        player?.seek(to: CMTime(seconds: t, preferredTimescale: 600),
                     toleranceBefore: .zero, toleranceAfter: .zero)
        for (key, node) in nodes {
            guard let file = files[key] else { continue }
            node.stop()
            let sr = file.processingFormat.sampleRate
            let startFrame = AVAudioFramePosition(t * sr)
            let frameCount = AVAudioFrameCount(max(0, file.length - startFrame))
            if frameCount > 0 {
                node.scheduleSegment(file, startingFrame: startFrame,
                                     frameCount: frameCount, at: nil)
            }
            if let ch = channels.first(where: { $0.key == key }) {
                node.volume = Float(playbackLevel(for: ch))
                node.pan = Float(ch.pan)
            }
        }
        if wasPlaying { play() }
    }

    // MARK: - Export

    static func resolveFFmpeg() -> String {
        let fm = FileManager.default
        // Prefer the ffmpeg bundled inside the app (Contents/Resources/
        // backend/bin, staged by bundle-backend.sh) so mixer export
        // works on machines without Homebrew.
        if let res = Bundle.main.resourceURL {
            let bundled = res.appendingPathComponent("backend/bin/ffmpeg").path
            if fm.isExecutableFile(atPath: bundled) { return bundled }
        }
        for c in ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
            where fm.isExecutableFile(atPath: c) {
            return c
        }
        return "ffmpeg" // last resort: PATH lookup via /usr/bin/env
    }

    func exportMix(to dest: URL) {
        isExporting = true
        exportMessage = "Mixing…"
        let ffmpeg = Self.resolveFFmpeg()
        // N stems, in channel order: input 0 is the video, inputs
        // 1...N are the stems, each volume-scaled then amix-ed.
        var filterParts: [String] = []
        var amixInputs: [String] = []
        for (i, ch) in channels.enumerated() {
            let tag = "s\(i)"
            filterParts.append("[\(i + 1):a]volume=\(ch.effectiveLevel)[\(tag)]")
            amixInputs.append("[\(tag)]")
        }
        let filter = filterParts.joined(separator: ";") + ";"
            + amixInputs.joined()
            + "amix=inputs=\(channels.count):duration=longest:dropout_transition=0[a]"
        var args: [String] = ["-hide_banner", "-loglevel", "error", "-y"]
        // Audit batch 4 (H1), round 2: whitelist is file-only,
        // same protocol whitelist as the Python
        // backend — every input is a local file, so ffmpeg must never
        // follow a network/playlist protocol out of a crafted source.
        // The option is an input option, so it precedes each -i.
        args += ["-protocol_whitelist", "file",
                 "-i", source.videoURL.path]
        for ch in channels {
            guard let url = source.stemURL(for: ch.key) else { continue }
            args += ["-protocol_whitelist", "file",
                     "-i", url.path]
        }
        args += ["-filter_complex", filter]
        args += ["-map", "0:v", "-map", "[a]"]
        args += ["-c:v", "copy", "-c:a", "aac", "-shortest"]
        args.append(dest.path)
        Task.detached(priority: .userInitiated) { [weak self] in
            let proc = Process()
            if ffmpeg == "ffmpeg" {
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                proc.arguments = ["ffmpeg"] + args
            } else {
                proc.executableURL = URL(fileURLWithPath: ffmpeg)
                proc.arguments = args
            }
            // Audit batch 4 (LOW, env): allowlisted environment for
            // the ffmpeg child, not a copy of the app's whole
            // environment (which can carry unrelated credentials).
            var env: [String: String] = [:]
            for key in ["HOME", "USER", "LOGNAME", "LANG", "LC_ALL",
                        "TMPDIR"] {
                if let value = ProcessInfo.processInfo.environment[key] {
                    env[key] = value
                }
            }
            env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:"
                + (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin")
            proc.environment = env
            let errPipe = Pipe()
            proc.standardError = errPipe
            do {
                try proc.run()
                proc.waitUntilExit()
                let err = String(
                    data: errPipe.fileHandleForReading.readDataToEndOfFile(),
                    encoding: .utf8) ?? ""
                await MainActor.run { [weak self] in
                    self?.isExporting = false
                    if proc.terminationStatus == 0 {
                        self?.exportMessage =
                            "Exported: \(dest.lastPathComponent)"
                    } else {
                        let last = err.split(separator: "\n").last
                            .map(String.init) ?? "unknown error"
                        self?.exportMessage = "Export failed: \(last)"
                    }
                }
            } catch {
                await MainActor.run { [weak self] in
                    self?.isExporting = false
                    self?.exportMessage =
                        "Export failed: \(error.localizedDescription)"
                }
            }
        }
    }
}

// MARK: - Video surface

/// NSViewRepresentable wrapper around AVPlayerView.
///
/// Replaces AVKit's SwiftUI `VideoPlayer`, which crashes this app on
/// macOS 26: while SwiftUI builds the Mixer window, its representable
/// machinery for `VideoPlayer` forces generic-metadata instantiation
/// inside Apple's _AVKit_SwiftUI framework, which dies in
/// `getSuperclassMetadata` (EXC_CRASH/SIGABRT) before the view exists.
/// AVPlayerView is a plain AppKit class and never enters that
/// metadata chain. Playback state stays in MixerModel's AVPlayer;
/// this view only displays it.
private struct PlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        // No built-in controls: AVPlayerView's own play/pause would drive
        // the video without the stem engine and without the model, so
        // the transport bar is the single source of truth for playback.
        view.controlsStyle = .none
        view.videoGravity = .resizeAspect
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }
}

// MARK: - Mixer view

struct MixerView: View {
    @Environment(\.brandMode) private var mode
    @StateObject private var model: MixerModel

    private let source: MixSource

    init(source: MixSource) {
        self.source = source
        _model = StateObject(wrappedValue: MixerModel(source: source))
    }

    var body: some View {
        VStack(spacing: 0) {
            if let err = model.loadError {
                Spacer()
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 40)).foregroundStyle(Color.brandSignal)
                Text(err).brandType(.body, size: 14).multilineTextAlignment(.center)
                Spacer()
            } else {
                // Preview on top, timeline below — Resolve / Final Cut layout.
                if let player = model.player {
                    PlayerView(player: player)
                        .frame(height: 260)
                        .cornerRadius(0)
                        .padding()
                }
                transportBar
                    .padding(.horizontal)
                    .padding(.bottom, 8)
                Divider()
                TimelineView(model: model)
                Divider()
                exportSection
                    .padding()
            }
        }
        .frame(minWidth: 860, minHeight: 720)
        .onAppear {
            model.loadWaveforms()
            // TabView fires onDisappear (teardown) on tab switch, so
            // re-adding the observer here is what keeps the playhead
            // moving after coming back to the Mixer tab.
            model.ensureTimeObserver()
        }
        .onDisappear {
            model.teardown()
            // Remember the channel levels on the Library record
            // (3-stem records; 6-stem levels are not persisted, see Persistence).
            if let recordID = source.recordID {
                PersistenceController.shared.updateMixLevels(
                    for: recordID, levels: model.currentLevels())
            }
        }
    }

    private var transportBar: some View {
        HStack(spacing: 10) {
            Button(action: { model.togglePlay() }) {
                Image(systemName: model.isPlaying
                    ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 28))
            }
            .buttonStyle(.plain)
            Text(timeString(model.currentTime))
                .brandType(.data, size: 12).monospacedDigit()
            Text("/ \(timeString(model.duration))")
                .brandType(.data, size: 12).monospacedDigit()
                .foregroundStyle(Color.brandMuted)
            Spacer()
            Text(source.baseName)
                .brandType(.body, size: 12).foregroundStyle(Color.brandMuted)
                .lineLimit(1).truncationMode(.middle)
        }
    }

    private var exportSection: some View {
        HStack(spacing: 10) {
            Button("Export…") { showExporter() }
                .buttonStyle(.brandSecondary)
                .disabled(model.isExporting)
            if model.isExporting {
                ProgressView().scaleEffect(0.7)
            }
            if let msg = model.exportMessage {
                Text(msg).brandType(.body, size: 12).foregroundStyle(Color.brandMuted)
                    .lineLimit(2)
            }
            Spacer()
        }
    }

    private func showExporter() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.nameFieldStringValue = "\(source.baseName)_mix.mp4"
        panel.begin { response in
            guard response == .OK, let dest = panel.url else { return }
            model.exportMix(to: dest)
        }
    }

    private func timeString(_ s: Double) -> String {
        guard s.isFinite else { return "0:00" }
        let total = Int(s)
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

// MARK: - Timeline (Resolve / Final Cut style)

// Timeline geometry — ONE source of truth, shared by the pinned header
// column and the scrolling waveform lanes (Audacity's one-track-rect
// rule, as a pattern only; no Audacity code is used here). The old code
// gave headers 96px rows and lanes 64px rows, so every lane drifted
// 32px per track: Dialog lined up, Music's waveform started 32px above
// Music's header, Effect's waveform landed in Music's row, and
// Effect's row sat empty. Both stacks now consume timelineRowHeight,
// and the total is computed from the channel count — never a second
// literal on either side. Separators are explicit 1px rectangles of
// a known height (not Divider, whose thickness is implicit), so the
// total is exact on both sides for 3 tracks (311) and 6 tracks (602).
private let timelineRulerHeight: CGFloat = 20
private let timelineRowHeight: CGFloat = 96
private let timelineSeparatorHeight: CGFloat = 1
/// Total timeline height for a given track count: ruler 20 +
/// N * (96 + 1). 3 tracks = 311, 6 tracks = 602. Never a second
/// literal on either side of the header/lane split.
private func timelineTotalHeight(trackCount: Int) -> CGFloat {
    timelineRulerHeight
        + CGFloat(trackCount) * (timelineRowHeight + timelineSeparatorHeight)
}

/// One shared time axis: a ruler, three waveform lanes (one per stem),
/// and a playhead that runs across all of them. Dragging or tapping the
/// waveform area scrubs; the stems re-sync on release, matching the old
/// transport slider's behaviour. Track headers (left) hold mute + volume,
/// so they never compete with the scrub gesture on the waveforms.
/// Reports the scroll content's leading edge in the timeline scroll
/// coordinate space. Its minX is the negative of the visible scroll
/// offset, which is how the follow-playhead logic knows what part of
/// the timeline is currently on screen.
private struct TimelineScrollOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

private struct TimelineView: View {
    @Environment(\.brandMode) private var mode
    @ObservedObject var model: MixerModel
    @State private var scrubTime: Double?
    /// Zoom as a multiplier on the viewport width: 1 = Fit (the old
    /// behaviour — content exactly as wide as the viewport). Content
    /// width = viewportWidth * zoomMultiplier, so zooming never depends
    /// on the window size and a ~50-minute film reaches 20+ px/sec
    /// well before the 100x cap (e.g. 700px viewport * 100 = 70,000px
    /// over 3000s = ~23 px/sec).
    @State private var zoomMultiplier: Double = 1
    /// Log-scale slider position (0...1) mapping to zoomMultiplier
    /// 1...100, so the slider stays precise at the overview end and
    /// still reaches the fine end. Always updated through setZoom.
    @State private var sliderValue: Double = 0
    /// Auto-follow during playback. Off = scroll freely; the playhead
    /// is never force-scrolled while this is off.
    @State private var follow: Bool = true
    /// Visible scroll offset in content coordinates (0 = scrolled to
    /// the very start), tracked via TimelineScrollOffsetKey.
    @State private var scrollOffset: CGFloat = 0
    /// Viewport width of the waveform area (window width minus the
    /// pinned header column), tracked from the GeometryReader below.
    @State private var viewportWidth: CGFloat = 680
    private let headerWidth: CGFloat = 180

    private var displayTime: Double { scrubTime ?? model.currentTime }

    private var contentWidth: CGFloat {
        max(viewportWidth, viewportWidth * zoomMultiplier)
    }

    private var pxPerSecond: CGFloat {
        model.duration > 0 ? contentWidth / CGFloat(model.duration) : 0
    }

    private var playheadX: CGFloat {
        let fraction = model.duration > 0
            ? min(1, max(0, displayTime / model.duration)) : 0
        return CGFloat(fraction) * contentWidth
    }

    private func setZoom(_ multiplier: Double) {
        let clamped = min(100, max(1, multiplier))
        zoomMultiplier = clamped
        sliderValue = clamped <= 1 ? 0 : log(clamped) / log(100)
    }

    var body: some View {
        VStack(spacing: 0) {
            zoomBar
            GeometryReader { geo in
                HStack(alignment: .top, spacing: 0) {
                    // Pinned track-header column: never scrolls away.
                    // Heights come from the shared timeline geometry
                    // above (ruler + row + 1px separator per track),
                    // so headers stay aligned with their lanes.
                    VStack(spacing: 0) {
                        Color.clear.frame(height: timelineRulerHeight)
                        ForEach(model.channels) { ch in
                            TrackHeaderView(
                                channel: ch,
                                onMute: { model.toggleMute(ch.key) },
                                onSolo: { model.toggleSolo(ch.key) },
                                onLevel: { model.setLevel(ch.key, $0) },
                                onPan: { model.setPan(ch.key, $0) })
                            Rectangle()
                                .fill(Color.brandLine)
                                .frame(height: timelineSeparatorHeight)
                        }
                    }
                    .frame(width: headerWidth, height: timelineTotalHeight(trackCount: model.channels.count), alignment: .top)
                    // Scrollable waveform area: ruler, lanes, playhead
                    // and scrub surface all share contentWidth, so they
                    // stay aligned at every scroll position and zoom.
                    ScrollViewReader { proxy in
                        ScrollView(.horizontal, showsIndicators: true) {
                            ZStack(alignment: .topLeading) {
                                VStack(spacing: 0) {
                                    rulerRow
                                    ForEach(model.channels) { ch in
                                        WaveformView(
                                            peaks: model.waveforms[ch.key] ?? [],
                                            color: color(for: ch.key),
                                            dimmed: ch.muted || (model.channels.contains(where: { $0.solo }) && !ch.solo))
                                            .frame(width: contentWidth, height: timelineRowHeight)
                                            .background(Color.brandSurface2)
                                        Rectangle()
                                            .fill(Color.brandLine)
                                            .frame(height: timelineSeparatorHeight)
                                    }
                                }
                                // Scroll-offset reporter at the content's
                                // leading edge (see TimelineScrollOffsetKey).
                                GeometryReader { inner in
                                    Color.clear.preference(
                                        key: TimelineScrollOffsetKey.self,
                                        value: inner.frame(in: .named("timelineScroll")).minX)
                                }
                                .frame(width: 0, height: 0)
                                // Playhead across the whole timeline
                                // (signal colour, not system red).
                                Rectangle()
                                    .fill(Color.brandPlayhead)
                                    .frame(width: 2, height: timelineTotalHeight(trackCount: model.channels.count))
                                    .offset(x: playheadX)
                                    .allowsHitTesting(false)
                                // Invisible marker the follow logic
                                // scrolls to; never intercepts touches.
                                Rectangle()
                                    .fill(Color.clear)
                                    .frame(width: 1, height: 1)
                                    .offset(x: playheadX)
                                    .id("playheadMarker")
                                    .allowsHitTesting(false)
                                // Playhead grab handle: a wide invisible
                                // strip centred on the signal line. Its
                                // gesture coordinates are in the scroll
                                // content's own space, so dragging works
                                // at any scroll offset.
                                Rectangle()
                                    .fill(Color.clear)
                                    .contentShape(Rectangle())
                                    .frame(width: 24, height: timelineTotalHeight(trackCount: model.channels.count))
                                    .offset(x: playheadX - 12)
                                    .highPriorityGesture(
                                        DragGesture(minimumDistance: 0)
                                            .onChanged { value in
                                                guard model.duration > 0 else { return }
                                                let absoluteX = playheadX - 12 + value.location.x
                                                let f = min(1, max(0, absoluteX / contentWidth))
                                                scrubTime = f * model.duration
                                            }
                                            .onEnded { _ in
                                                if let t = scrubTime { model.seek(to: t) }
                                                scrubTime = nil
                                            }
                                    )
                                // Scrub surface: the whole waveform
                                // area. highPriorityGesture so a drag
                                // on the waveforms scrubs instead of
                                // scrolling — scrolling is via the
                                // scrollbar, trackpad, or mouse wheel,
                                // exactly like a DAW timeline. Gesture
                                // coordinates are content-local, so
                                // scrubbing works at any scroll offset.
                                Rectangle()
                                    .fill(Color.clear)
                                    .contentShape(Rectangle())
                                    .frame(width: contentWidth, height: timelineTotalHeight(trackCount: model.channels.count))
                                    .highPriorityGesture(
                                        DragGesture(minimumDistance: 0)
                                            .onChanged { value in
                                                guard model.duration > 0 else { return }
                                                let f = min(1, max(0, value.location.x / contentWidth))
                                                scrubTime = f * model.duration
                                            }
                                            .onEnded { _ in
                                                if let t = scrubTime { model.seek(to: t) }
                                                scrubTime = nil
                                            }
                                    )
                            }
                            .frame(width: contentWidth, height: timelineTotalHeight(trackCount: model.channels.count), alignment: .topLeading)
                        }
                        .coordinateSpace(name: "timelineScroll")
                        .onPreferenceChange(TimelineScrollOffsetKey.self) {
                            scrollOffset = -$0
                        }
                        .onChange(of: model.currentTime) {
                            followPlayhead(proxy: proxy)
                        }
                        .onChange(of: follow) {
                            if follow { followPlayhead(proxy: proxy, force: true) }
                        }
                    }
                }
                .onAppear {
                    viewportWidth = max(100, geo.size.width - headerWidth)
                }
                .onChange(of: geo.size.width) { _, newWidth in
                    viewportWidth = max(100, newWidth - headerWidth)
                }
            }
            .frame(height: timelineTotalHeight(trackCount: model.channels.count))
        }
    }

    /// Keeps the playhead visible while playing, with hysteresis: it
    /// scrolls only when the playhead would leave the visible range
    /// (40px margin), then centres it — never a jump on every 0.1s
    /// tick. Never runs while paused, while scrubbing/dragging, or
    /// while Follow is off, so it can never fight the user's drag.
    private func followPlayhead(proxy: ScrollViewProxy, force: Bool = false) {
        guard model.isPlaying, follow, scrubTime == nil,
              model.duration > 0 else { return }
        let lo = scrollOffset + 40
        let hi = scrollOffset + viewportWidth - 40
        if force || playheadX < lo || playheadX > hi {
            withAnimation(.easeOut(duration: 0.25)) {
                proxy.scrollTo("playheadMarker", anchor: .center)
            }
        }
    }

    private var zoomBar: some View {
        HStack(spacing: 10) {
            Text("Zoom")
                .brandType(.label, size: 12, weight: .semibold)
                .brandCase()
                .foregroundStyle(Color.brandAccentDeep)
            Button("−") { setZoom(zoomMultiplier / 1.5) }
                .buttonStyle(.brandSecondary)
            Slider(value: $sliderValue, in: 0...1) { Text("Timeline zoom") }
                .tint(mode == .paper ? Color.brandAccentDeep : Color.brandAccent)
                .frame(minWidth: 120, maxWidth: 260)
                .onChange(of: sliderValue) { _, value in
                    setZoom(pow(100, value))
                }
            Button("+") { setZoom(zoomMultiplier * 1.5) }
                .buttonStyle(.brandSecondary)
            Text("\(pxPerSecond, specifier: "%.1f") px/s · \(Int(contentWidth)) px · \(Int(zoomMultiplier * 100))%")
                .brandType(.data, size: 12).monospacedDigit()
                .foregroundStyle(Color.brandMuted)
            Spacer()
            Button("Fit") { setZoom(1) }
                .buttonStyle(.brandSecondary)
            Button(follow ? "Follow on" : "Follow off") { follow.toggle() }
                .buttonStyle(.brandSecondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    /// Ruler ticks adapt to zoom: the smallest interval whose labels
    /// stay at least 60px apart, so labels never overlap. At Fit on a
    /// long film that means 5- or 10-minute ticks; zoomed in it drops
    /// to 60s, 30s, then 10s.
    private var rulerRow: some View {
        let interval = tickInterval
        let ticks = stride(from: 0.0, through: model.duration, by: interval)
        return ZStack(alignment: .topLeading) {
            ForEach(Array(ticks), id: \.self) { t in
                let x = max(0, min(CGFloat(t) * pxPerSecond, contentWidth - 48))
                ZStack(alignment: .topLeading) {
                    Text(timeString(t))
                        .brandType(.data, size: 12).monospacedDigit()
                        .foregroundStyle(Color.brandMuted)
                    Rectangle()
                        .fill(Color.brandLine)
                        .frame(width: 1, height: 5)
                        .offset(y: 15)
                }
                .offset(x: x)
            }
        }
        .frame(width: contentWidth, height: 20, alignment: .topLeading)
    }

    private var tickInterval: Double {
        for interval in [10.0, 30.0, 60.0, 300.0, 600.0] {
            if CGFloat(interval) * pxPerSecond >= 60 { return interval }
        }
        return 600
    }

    private func color(for key: String) -> Color {
        switch key {
        case "dialog", "vocals": return .brandStemDialog
        case "music", "drums": return .brandStemMusic
        case "effect", "bass": return .brandStemEffect
        case "guitar": return .brandAccent
        case "piano": return .brandSignal
        default: return .brandAccentSoft
        }
    }

    private func timeString(_ s: Double) -> String {
        guard s.isFinite else { return "0:00" }
        let total = Int(s)
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// Proper bordered button for the small mute/solo controls: the hit
/// area is the whole 26x26 button (explicit frame + contentShape), not
/// the glyph. Zero radius, brand styling. Active state colours carry
/// the semantics: muted = signal colour, solo active = accent.
private struct TrackControlButtonStyle: ButtonStyle {
    let active: Bool
    let activeColor: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(active ? activeColor : Color.brandText)
            .background(active ? activeColor.opacity(0.18) : Color.brandSurface)
            .overlay(BrandBorder(radii: .s, color: active ? activeColor : Color.brandLine))
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.7 : 1.0)
    }
}

/// Track header only (mute, solo, name, volume, pan) — the left,
/// pinned column of the timeline. Split out of the old TrackRow so
/// headers can stay put while the waveform lanes scroll.
///
/// Layout rule (the old clipping bug, fixed): the old code set
/// .frame(width: 180, height: 96) and THEN .padding(.horizontal, 8),
/// so 196px of content was squeezed into the 180px column and the
/// edges clipped. Padding now lives INSIDE the frame: the parent
/// column sets the 180px width, this view only sets its height
/// (the shared timelineRowHeight) and insets its own content by 8px
/// each side, so nothing ever paints wider than the column. Sliders
/// are native SwiftUI Sliders (VoiceOver adjustable trait + keyboard
/// adjustment for free — never a custom drag-thumb slider here), with
/// .labelsHidden() keeping their accessibility labels, and only short
/// captions/values beside them: "Vol"/"Pan" + the value. The captions
/// also inset the sliders from the column edges, so a thumb at either
/// extreme never touches the edge.
private struct TrackHeaderView: View {
    let channel: MixerModel.Channel
    let onMute: () -> Void
    let onSolo: () -> Void
    let onLevel: (Double) -> Void
    let onPan: (Double) -> Void

    private var panLabel: String {
        if channel.pan < -0.05 { return "L \(Int(-channel.pan * 100))%" }
        if channel.pan > 0.05 { return "R \(Int(channel.pan * 100))%" }
        return "C"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Button(action: onMute) {
                    Image(systemName: channel.muted
                        ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 13))
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(TrackControlButtonStyle(
                    active: channel.muted, activeColor: Color.brandSignal))
                .help(channel.muted ? "Unmute" : "Mute")
                Button(action: onSolo) {
                    Text("S")
                        .brandType(.label, size: 12, weight: .bold)
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(TrackControlButtonStyle(
                    active: channel.solo, activeColor: Color.brandAccent))
                .help(channel.solo ? "Unsolo" : "Solo (silence the other tracks)")
                Text(channel.title).brandType(.body, size: 13, weight: .medium)
                    .foregroundStyle(Color.brandText)
                    .lineLimit(1).truncationMode(.tail)
                Spacer()
                Text("\(Int(channel.level * 100))%")
                    .brandType(.data, size: 12).monospacedDigit()
            }
            HStack(spacing: 6) {
                Text("Vol").brandType(.body, size: 12).foregroundStyle(Color.brandMuted)
                    .frame(width: 26, alignment: .leading)
                Slider(value: Binding(
                    get: { channel.level },
                    set: { onLevel($0) }), in: 0...1) { Text("\(channel.title) volume") }
                    .labelsHidden()
                Text("\(Int(channel.level * 100))%")
                    .brandType(.data, size: 12).monospacedDigit()
                    .frame(width: 36, alignment: .trailing)
            }
            HStack(spacing: 6) {
                Text("Pan").brandType(.body, size: 12).foregroundStyle(Color.brandMuted)
                    .frame(width: 26, alignment: .leading)
                Slider(value: Binding(
                    get: { channel.pan },
                    set: { onPan($0) }), in: -1...1) { Text("\(channel.title) pan") }
                    .labelsHidden()
                Text(panLabel)
                    .brandType(.data, size: 12).monospacedDigit()
                    .frame(width: 36, alignment: .trailing)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(height: timelineRowHeight)
    }
}

private struct WaveformView: View {
    let peaks: [Float]
    let color: Color
    let dimmed: Bool

    var body: some View {
        // The waveform itself is drawn by DSWaveformImage's
        // WaveformShape from the analyzer samples — a continuous
        // mirrored envelope, not per-bucket boxes. Brand stem colour
        // is passed in as the shape's fill, dimmed when muted/soloed.
        ZStack {
            WaveformShape(samples: peaks)
                .fill(color.opacity(dimmed ? 0.25 : 0.8))
            // Centre line, so the waveform reads as audio even in
            // near-silent stretches where the envelope collapses.
            Rectangle()
                .fill(color.opacity(dimmed ? 0.15 : 0.35))
                .frame(height: 0.5)
        }
    }
}
