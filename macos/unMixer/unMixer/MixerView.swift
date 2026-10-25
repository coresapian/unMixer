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
    /// Downsampled waveform peaks per stem (600 buckets, 0...1), filled
    /// asynchronously after init so a long file does not block the UI.
    @Published var waveforms: [String: [Float]] = [:]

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
        // Stems (AVAudioEngine) are the ONLY audio. The video file carries
        // the original full mix, so if AVPlayer audio is left on, the
        // original track plays at full volume underneath the stems and
        // the Dialog/Music/Effect sliders appear to do nothing.
        player?.volume = 0
        player?.isMuted = true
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
                node.volume = Float(playbackLevel(for: ch))
                node.pan = Float(ch.pan)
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

    /// Computes waveform peaks on a background task, then publishes them.
    /// Reads each stem in 1-second chunks and samples (not every frame),
    /// so a 50-minute stem does not need its full waveform in memory.
    func loadWaveforms(bucketCount: Int = 600) {
        let urls = ["dialog": source.dialogURL,
                    "music": source.musicURL,
                    "effect": source.effectURL]
        Task.detached { [weak self] in
            var result: [String: [Float]] = [:]
            for (key, url) in urls {
                result[key] = Self.waveformPeaks(url: url, bucketCount: bucketCount)
            }
            await MainActor.run { self?.waveforms = result }
        }
    }

    nonisolated static func waveformPeaks(url: URL, bucketCount: Int) -> [Float] {
        guard let file = try? AVAudioFile(forReading: url),
              file.length > 0 else { return [] }
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: file.processingFormat.sampleRate,
            channels: file.processingFormat.channelCount,
            interleaved: false) else { return [] }
        var peaks = [Float](repeating: 0, count: bucketCount)
        let total = file.length
        let framesPerBucket = Double(total) / Double(bucketCount)
        // Sample roughly 256 points per bucket: plenty for a display
        // waveform, and ~100x cheaper than scanning every frame.
        let stride = max(1, Int(framesPerBucket / 256))
        let chunkFrames = AVAudioFrameCount(min(44100, total))
        var offset: AVAudioFramePosition = 0
        while offset < total {
            let toRead = AVAudioFrameCount(min(Int64(chunkFrames), total - offset))
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: toRead) else { break }
            file.framePosition = offset
            do { try file.read(into: buffer, frameCount: toRead) } catch { break }
            guard buffer.frameLength > 0,
                  let data = buffer.floatChannelData else { break }
            let channelCount = Int(buffer.format.channelCount)
            var frame = 0
            while frame < Int(buffer.frameLength) {
                var peak: Float = 0
                for ch in 0..<channelCount {
                    peak = max(peak, abs(data[ch][frame]))
                }
                let bucket = min(bucketCount - 1,
                                 Int((Double(offset) + Double(frame)) / framesPerBucket))
                if peak > peaks[bucket] { peaks[bucket] = peak }
                frame += stride
            }
            offset += AVAudioFramePosition(toRead)
        }
        return peaks.map { min(1, $0) }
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
                Text(err).font(.brand(size: 14)).multilineTextAlignment(.center)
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
            // Remember the channel levels on the Library record.
            if let recordID = source.recordID {
                let lv = model.currentLevels()
                PersistenceController.shared.updateMixLevels(
                    for: recordID, dialog: lv.dialog, music: lv.music, effect: lv.effect)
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
                .font(.brand(size: 12)).monospacedDigit()
            Text("/ \(timeString(model.duration))")
                .font(.brand(size: 12)).monospacedDigit()
                .foregroundStyle(Color.brandMuted)
            Spacer()
            Text(source.baseName)
                .font(.brand(size: 12)).foregroundStyle(Color.brandMuted)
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
                Text(msg).font(.brand(size: 12)).foregroundStyle(Color.brandMuted)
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

/// One shared time axis: a ruler, three waveform lanes (one per stem),
/// and a playhead that runs across all of them. Dragging or tapping the
/// waveform area scrubs; the stems re-sync on release, matching the old
/// transport slider's behaviour. Track headers (left) hold mute + volume,
/// so they never compete with the scrub gesture on the waveforms.
private struct TimelineView: View {
    @ObservedObject var model: MixerModel
    @State private var scrubTime: Double?
    private let headerWidth: CGFloat = 180

    private var displayTime: Double { scrubTime ?? model.currentTime }

    var body: some View {
        GeometryReader { geo in
            let waveWidth = max(100, geo.size.width - headerWidth)
            let fraction = model.duration > 0
                ? min(1, max(0, displayTime / model.duration)) : 0
            let playheadX = headerWidth + CGFloat(fraction) * waveWidth
            ZStack(alignment: .topLeading) {
                VStack(spacing: 0) {
                    rulerRow(waveWidth: waveWidth)
                    ForEach(model.channels) { ch in
                        TrackRow(
                            channel: ch,
                            peaks: model.waveforms[ch.key] ?? [],
                            color: color(for: ch.key),
                            waveWidth: waveWidth,
                            dimmed: ch.muted || (model.channels.contains(where: { $0.solo }) && !ch.solo),
                            onMute: { model.toggleMute(ch.key) },
                            onSolo: { model.toggleSolo(ch.key) },
                            onLevel: { model.setLevel(ch.key, $0) },
                            onPan: { model.setPan(ch.key, $0) })
                        Divider()
                    }
                }
                // Playhead across the whole timeline (signal colour, not system red).
                Rectangle()
                    .fill(Color.brandPlayhead)
                    .frame(width: 2, height: geo.size.height)
                    .offset(x: playheadX)
                    .allowsHitTesting(false)
                // Playhead grab handle: a wide invisible strip centred
                // on the signal line, so the playhead itself can be
                // grabbed and dragged, not just the waveform area.
                Rectangle()
                    .fill(Color.clear)
                    .contentShape(Rectangle())
                    .frame(width: 24, height: geo.size.height)
                    .offset(x: playheadX - 12)
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                guard model.duration > 0 else { return }
                                let absoluteX = playheadX - 12 + value.location.x
                                let f = min(1, max(0, (absoluteX - headerWidth) / waveWidth))
                                scrubTime = f * model.duration
                            }
                            .onEnded { _ in
                                if let t = scrubTime { model.seek(to: t) }
                                scrubTime = nil
                            }
                    )
                // Scrub surface: waveform area only, so volume sliders
                // in the headers keep their own drags. Rectangle (not
                // Color.clear) with an explicit content shape, so taps
                // and drags reliably hit-test here.
                Rectangle()
                    .fill(Color.clear)
                    .contentShape(Rectangle())
                    .frame(width: waveWidth, height: geo.size.height)
                    .offset(x: headerWidth)
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                guard model.duration > 0 else { return }
                                let f = min(1, max(0, value.location.x / waveWidth))
                                scrubTime = f * model.duration
                            }
                            .onEnded { _ in
                                if let t = scrubTime { model.seek(to: t) }
                                scrubTime = nil
                            }
                    )
            }
        }
        .frame(height: 312)
    }

    private func rulerRow(waveWidth: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach([0.0, 0.25, 0.5, 0.75, 1.0], id: \.self) { f in
                Text(timeString(f * model.duration))
                    .font(.brand(size: 12)).monospacedDigit()
                    .foregroundStyle(Color.brandMuted)
                    .offset(x: headerWidth + CGFloat(f) * waveWidth)
            }
        }
        .frame(height: 20)
    }

    private func color(for key: String) -> Color {
        switch key {
        case "dialog": return .brandStemDialog
        case "music": return .brandStemMusic
        default: return .brandStemEffect
        }
    }

    private func timeString(_ s: Double) -> String {
        guard s.isFinite else { return "0:00" }
        let total = Int(s)
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

private struct TrackRow: View {
    let channel: MixerModel.Channel
    let peaks: [Float]
    let color: Color
    let waveWidth: CGFloat
    let dimmed: Bool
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
        HStack(spacing: 0) {
            // Track header: mute, solo, name, volume, pan — each track
            // adjustable individually.
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Button(action: onMute) {
                        Image(systemName: channel.muted
                            ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .foregroundStyle(channel.muted ? Color.brandSignal : Color.brandText)
                    }
                    .buttonStyle(.plain)
                    .help(channel.muted ? "Unmute" : "Mute")
                    Button(action: onSolo) {
                        Text("S")
                            .font(.brand(size: 12)).fontWeight(.bold)
                            .foregroundStyle(channel.solo ? Color.brandAccent : .secondary)
                            .frame(width: 18, height: 18)
                            .background(channel.solo ? Color.brandAccent.opacity(0.25) : Color.clear)
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help(channel.solo ? "Unsolo" : "Solo (silence the other tracks)")
                    Text(channel.title).font(.brand(size: 13, weight: .medium))
                    Spacer()
                    Text("\(Int(channel.level * 100))%")
                        .font(.brand(size: 12)).monospacedDigit()
                }
                Slider(value: Binding(
                    get: { channel.level },
                    set: { onLevel($0) }), in: 0...1) { Text("\(channel.title) volume") }
                HStack(spacing: 6) {
                    Text("Pan").font(.brand(size: 12)).foregroundStyle(Color.brandMuted)
                    Slider(value: Binding(
                        get: { channel.pan },
                        set: { onPan($0) }), in: -1...1) { Text("\(channel.title) pan") }
                    Text(panLabel)
                        .font(.brand(size: 12)).monospacedDigit()
                        .frame(width: 36, alignment: .trailing)
                }
            }
            .frame(width: 180)
            .padding(.horizontal, 8)
            // Waveform lane, aligned to the shared time axis. Dimmed
            // when muted or when another track is soloed.
            WaveformView(peaks: peaks, color: color, dimmed: dimmed)
                .frame(width: waveWidth, height: 64)
                .background(Color.brandSurface2)
        }
        .frame(height: 96)
    }
}

private struct WaveformView: View {
    let peaks: [Float]
    let color: Color
    let dimmed: Bool

    var body: some View {
        Canvas { context, size in
            guard !peaks.isEmpty, size.width > 0 else { return }
            let bucketWidth = size.width / CGFloat(peaks.count)
            let mid = size.height / 2
            for (i, peak) in peaks.enumerated() {
                let h = max(1, CGFloat(peak) * size.height * 0.9)
                let rect = CGRect(
                    x: CGFloat(i) * bucketWidth,
                    y: mid - h / 2,
                    width: max(1, bucketWidth - 0.5),
                    height: h)
                context.fill(Path(rect), with: .color(color.opacity(dimmed ? 0.25 : 0.8)))
            }
        }
    }
}
