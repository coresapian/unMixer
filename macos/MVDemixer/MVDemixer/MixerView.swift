import SwiftUI
import AVKit
import AVFoundation

// MARK: - Mix source

/// Everything the mixer needs: the video plus its three stems.
/// Built either from a finished live job (MixSource.fromJob) or from a
/// persisted Library record (DemixRecord.mixSource()).
/// Why a MixSource couldn't be built. Carries a human-readable message.
struct MixSourceError: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct MixSource: Identifiable {
    let id: String
    let baseName: String
    let videoURL: URL
    let dialogURL: URL
    let musicURL: URL
    let effectURL: URL
    /// Channel levels (0...1) used to prefill the strips: 0.8 for fresh jobs,
    /// the record's last-used levels when reopened from the Library.
    var initialLevels: (dialog: Double, music: Double, effect: Double) = (0.8, 0.8, 0.8)
    /// Library record id when opened from the Library (nil for live jobs).
    var recordID: UUID?

    func stemURL(for key: String) -> URL {
        switch key {
        case "dialog": return dialogURL
        case "music": return musicURL
        default: return effectURL
        }
    }

    /// Builds a source from a finished live job by scanning its job dir.
    /// Stems are matched by filename suffix, not by reconstructed name, so
    /// this keeps working when api.py sanitizes odd upload filenames.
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
        var missing: [String] = []
        func stem(_ key: String) -> URL? {
            if let url = items.first(
                where: { $0.lastPathComponent.hasSuffix("_\(key).wav") }) {
                return url
            }
            missing.append("\(key).wav")
            return nil
        }
        guard let dialogURL = stem("dialog"),
              let musicURL = stem("music"),
              let effectURL = stem("effect") else {
            return .failure(MixSourceError(message: "Missing files in job folder:\n" + missing.joined(separator: "\n")))
        }
        let base = (job.filename as NSString).deletingPathExtension
        return .success(MixSource(id: job.id, baseName: base, videoURL: videoURL,
                                  dialogURL: dialogURL, musicURL: musicURL,
                                  effectURL: effectURL))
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
        var id: String { key }
        var effectiveLevel: Double { muted ? 0 : level }
    }

    @Published var channels: [Channel]
    @Published var isPlaying = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var loadError: String?
    @Published var exportMessage: String?
    @Published var isExporting = false

    private(set) var player: AVPlayer?

    private let source: MixSource
    private let engine = AVAudioEngine()
    private var nodes: [String: AVAudioPlayerNode] = [:]
    private var files: [String: AVAudioFile] = [:]
    private var timeObserver: Any?

    init(source: MixSource) {
        self.source = source
        let lv = source.initialLevels
        channels = [
            Channel(key: "dialog", title: "Dialog", level: lv.dialog),
            Channel(key: "music", title: "Music", level: lv.music),
            Channel(key: "effect", title: "Effect", level: lv.effect),
        ]
        player = AVPlayer(url: source.videoURL)
        setupEngine()
        observeTime()
    }

    /// Current channel levels, so the Library record can remember them.
    func currentLevels() -> (dialog: Double, music: Double, effect: Double) {
        (channels[0].level, channels[1].level, channels[2].level)
    }

    private func setupEngine() {
        do {
            for ch in channels {
                let url = source.stemURL(for: ch.key)
                let file = try AVAudioFile(forReading: url)
                let node = AVAudioPlayerNode()
                engine.attach(node)
                engine.connect(node, to: engine.mainMixerNode,
                               format: file.processingFormat)
                node.scheduleFile(file, at: nil)
                node.volume = Float(ch.effectiveLevel)
                files[ch.key] = file
                nodes[ch.key] = node
            }
            // Stem length is the reliable duration (video item may not be loaded yet).
            if let f = files["dialog"] {
                duration = Double(f.length) / f.processingFormat.sampleRate
            }
        } catch {
            loadError = "Could not open stem audio:\n\(error.localizedDescription)"
        }
    }

    private func observeTime() {
        timeObserver = player?.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.15, preferredTimescale: 600),
            queue: .main) { [weak self] t in
            // Runs on .main (queue above), so this is sound.
            MainActor.assumeIsolated {
                guard let self else { return }
                let s = CMTimeGetSeconds(t)
                guard s.isFinite else { return }
                self.currentTime = s
                if self.duration > 0, s >= self.duration - 0.05 {
                    self.pause()
                }
            }
        }
    }

    func teardown() {
        pause()
        if let o = timeObserver {
            player?.removeTimeObserver(o)
            timeObserver = nil
        }
        engine.stop()
    }

    // MARK: - Channels

    func setLevel(_ key: String, _ value: Double) {
        guard let i = channels.firstIndex(where: { $0.key == key }) else { return }
        channels[i].level = value
        nodes[key]?.volume = Float(channels[i].effectiveLevel)
    }

    func toggleMute(_ key: String) {
        guard let i = channels.firstIndex(where: { $0.key == key }) else { return }
        channels[i].muted.toggle()
        nodes[key]?.volume = Float(channels[i].effectiveLevel)
    }

    // MARK: - Transport

    func togglePlay() { isPlaying ? pause() : play() }

    func play() {
        guard loadError == nil else { return }
        do {
            if !engine.isRunning { try engine.start() }
        } catch {
            loadError = "Audio engine failed to start:\n\(error.localizedDescription)"
            return
        }
        if duration > 0, currentTime >= duration - 0.05 {
            seek(to: 0, resume: true)
            return
        }
        nodes.values.forEach { if !$0.isPlaying { $0.play() } }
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
            node.volume = Float(
                channels.first(where: { $0.key == key })?.effectiveLevel ?? 0.8)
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
        let vol = Dictionary(uniqueKeysWithValues:
            channels.map { ($0.key, $0.effectiveLevel) })
        let volD: Double = vol["dialog"] ?? 0.8
        let volM: Double = vol["music"] ?? 0.8
        let volE: Double = vol["effect"] ?? 0.8
        let filter = "[1:a]volume=\(volD)[d];"
            + "[2:a]volume=\(volM)[m];"
            + "[3:a]volume=\(volE)[e];"
            + "[d][m][e]amix=inputs=3:duration=longest:dropout_transition=0[a]"
        var args: [String] = ["-hide_banner", "-loglevel", "error", "-y"]
        args += ["-i", source.videoURL.path]
        args += ["-i", source.dialogURL.path]
        args += ["-i", source.musicURL.path]
        args += ["-i", source.effectURL.path]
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
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:"
                + (env["PATH"] ?? "/usr/bin:/bin")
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
        view.controlsStyle = .default
        view.videoGravity = .resizeAspect
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }
}

// MARK: - Mixer view

struct MixerView: View {
    @StateObject private var model: MixerModel
    @State private var scrub: Double = 0
    @State private var scrubbing = false

    private let source: MixSource

    init(source: MixSource) {
        self.source = source
        _model = StateObject(wrappedValue: MixerModel(source: source))
    }

    var body: some View {
        VStack(spacing: 12) {
            if let err = model.loadError {
                Spacer()
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 40)).foregroundStyle(.orange)
                Text(err).multilineTextAlignment(.center)
                Spacer()
            } else {
                videoSection
                transportSection
                Divider()
                channelStrips
                Divider()
                exportSection
            }
        }
        .padding()
        .frame(minWidth: 600, minHeight: 680)
        .onDisappear {
            model.teardown()
            // Remember the channel levels on the Library record.
            if let recordID = source.recordID {
                let lv = model.currentLevels()
                PersistenceController.shared.updateMixLevels(
                    for: recordID, dialog: lv.dialog, music: lv.music, effect: lv.effect)
            }
        }
    }

    private var videoSection: some View {
        Group {
            if let player = model.player {
                PlayerView(player: player)
                    .frame(minHeight: 280)
                    .cornerRadius(8)
            }
        }
    }

    private var transportSection: some View {
        HStack(spacing: 10) {
            Button(action: { model.togglePlay() }) {
                Image(systemName: model.isPlaying
                    ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 32))
            }
            .buttonStyle(.plain)
            Text(timeString(model.currentTime))
                .font(.caption).monospacedDigit()
            Slider(value: $scrub,
                   in: 0...(model.duration > 0 ? model.duration : 1),
                   onEditingChanged: { editing in
                       scrubbing = editing
                       if !editing { model.seek(to: scrub) }
                   })
            Text(timeString(model.duration))
                .font(.caption).monospacedDigit()
        }
        .onChange(of: model.currentTime) { _, t in
            if !scrubbing { scrub = t }
        }
    }

    private var channelStrips: some View {
        VStack(spacing: 8) {
            ForEach($model.channels) { $ch in
                HStack(spacing: 8) {
                    Button(action: { model.toggleMute(ch.key) }) {
                        Image(systemName: ch.muted
                            ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .foregroundStyle(ch.muted ? .red : .primary)
                    }
                    .buttonStyle(.plain)
                    .frame(width: 28)
                    .help(ch.muted ? "Unmute" : "Mute")
                    Text(ch.title)
                        .frame(width: 60, alignment: .leading)
                    Slider(value: $ch.level, in: 0...1) { Text(ch.title) }
                        .onChange(of: ch.level) { _, v in
                            model.setLevel(ch.key, v)
                        }
                    Text("\(Int(ch.level * 100))%")
                        .font(.caption).monospacedDigit()
                        .frame(width: 42, alignment: .trailing)
                }
            }
        }
    }

    private var exportSection: some View {
        HStack(spacing: 10) {
            Button("Export…") { showExporter() }
                .disabled(model.isExporting)
            if model.isExporting {
                ProgressView().scaleEffect(0.7)
            }
            if let msg = model.exportMessage {
                Text(msg).font(.caption).foregroundStyle(.secondary)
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
