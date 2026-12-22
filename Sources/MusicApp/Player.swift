import SwiftUI
import AVFoundation

@MainActor
final class PlayerEngine: NSObject, ObservableObject, AVAudioPlayerDelegate {

    // MARK: Published state

    @Published private(set) var currentTrack: Track? = nil
    @Published private(set) var duration: TimeInterval = 0
    /// Sequential → list loop → single loop → shuffle. Kept in UserDefaults so
    /// the app comes back the way it was left.
    @Published var playMode: PlayMode = .sequential {
        didSet {
            defaults.set(playMode.rawValue, forKey: PlayMode.storageKey)
            if oldValue != playMode {
                shuffleBack.removeAll()
                shuffleForward.removeAll()
            }
        }
    }
    /// Volume has its own key (not the session snapshot) so it survives switching
    /// tracks. 100% is the default: the reference player ships at unity gain.
    static let volumeKey = "player.volume"
    /// One-shot: sessions saved before the default changed stored 0.72, and those
    /// would otherwise stick forever.
    static let volumeMigrationKey = "player.volume.migrated"

    @Published var volume: Double = 1.0 {
        didSet {
            let clamped = min(max(volume, 0), 1)
            if clamped != volume { volume = clamped; return }
            player?.volume = Float(volume)
            scheduleVolumePersist()
        }
    }
    /// Flushes the deferred volume write; called on quit so closing the app right
    /// after a drag does not lose the setting.
    func flushVolume() {
        volumePersistWork?.cancel()
        defaults.set(volume, forKey: Self.volumeKey)
    }

    /// Dragging the slider publishes on every frame; writing `UserDefaults` that
    /// often is pure overhead, so the write is deferred until the value settles
    /// (and repeated on quit, in case the app is closed mid-drag).
    private var volumePersistWork: DispatchWorkItem?
    private func scheduleVolumePersist() {
        volumePersistWork?.cancel()
        let value = volume
        let work = DispatchWorkItem { [defaults] in defaults.set(value, forKey: Self.volumeKey) }
        volumePersistWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    /// Where the small playback settings (volume, play mode) live. Injected so
    /// the self test can run against a scratch suite — a test run must not change
    /// what the user's next launch restores.
    private let defaults: UserDefaults

    /// High-frequency state lives in separate objects so that observing the engine
    /// does not redraw the whole window on every tick.
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        super.init()
        playMode = PlayMode(rawValue: defaults.integer(forKey: PlayMode.storageKey)) ?? .sequential
        if defaults.bool(forKey: Self.volumeMigrationKey) {
            volume = min(max(defaults.double(forKey: Self.volumeKey), 0), 1)
        } else {
            volume = 1.0
            defaults.set(true, forKey: Self.volumeMigrationKey)
        }
    }

    let cursor = PlaybackCursor()
    let clock = ProgressClock()
    let bands = SpectrumBands()

    var isPlaying: Bool {
        get { cursor.isPlaying }
        set { cursor.isPlaying = newValue }
    }

    var progress: TimeInterval {
        get { clock.progress }
        set { clock.progress = newValue }
    }

    /// Real playhead even while the UI is frozen in the background: the audio
    /// player (or the demo clock) keeps advancing without publishing `progress`.
    var livePosition: TimeInterval {
        player?.currentTime ?? simulatedClock
    }

    /// 56 raw spectrum target values in 0...1, for the visualiser.
    var spectrum: [CGFloat] {
        get { bands.values }
        set { bands.values = newValue }
    }

    /// Called when a track starts, so the library can bump play counts.
    var onTrackStarted: ((Track) -> Void)?

    /// Whether the window is on screen, driven by its occlusion state. While it is
    /// occluded — another window on top, the app hidden or minimised — `tick`
    /// still persists the playhead but skips the progress/spectrum publishes and
    /// the meter, so nothing redraws for a window no one can see. Audio playback
    /// itself is unaffected.
    private(set) var uiIsVisible = true
    /// False while another app is active. Background playback keeps going, but
    /// UI publishing, spectrum analysis and the meter's display link all stop.
    private(set) var appIsActive = true
    /// Mirrors the "显示频谱" appearance switch. When off, the 60 Hz analysis
    /// timer stops as well as the strip disappearing from the panel.
    private(set) var showsSpectrum = true

    func setSpectrumEnabled(_ enabled: Bool) {
        guard enabled != showsSpectrum else { return }
        showsSpectrum = enabled
        if !enabled {
            spectrum = Array(repeating: 0, count: SpectrumAnalyzer.bandCount)
        }
        updateSpectrumTimer()
    }

    /// Internal probe for the self test: whether the 60 Hz analysis timer is live.
    var isSpectrumTimerRunning: Bool { spectrumTimer != nil }

    func setUIVisible(_ visible: Bool) {
        guard visible != uiIsVisible else { return }
        uiIsVisible = visible
        bands.isVisible = visible
        updateSpectrumTimer()
        if visible {
            // Catch the UI up immediately so the bar is not stale on the way back in.
            tick()
        }
    }

    func setAppActive(_ active: Bool) {
        guard active != appIsActive else { return }
        appIsActive = active
        bands.isAppActive = active
        updateSpectrumTimer()
    }

    private var shouldAnimateUI: Bool { uiIsVisible && appIsActive }
    private var canRunSpectrum: Bool {
        isPlaying && shouldAnimateUI && showsSpectrum && bands.isAnalyzable
    }

    private func updateSpectrumTimer() {
        let analyzable = currentTrack?.url != nil
        if bands.isAnalyzable != analyzable {
            bands.isAnalyzable = analyzable
        }
        if canRunSpectrum { startSpectrumTimer() } else { stopSpectrumTimer() }
    }

    // MARK: Private

    private var player: AVAudioPlayer?
    private var queue: [Track] = []
    /// Shuffle jump history: IDs played before the current track, and IDs we
    /// backed out of with `previous()`. Without this, previous in shuffle just
    /// picked another random track instead of the one just heard.
    private var shuffleBack: [UUID] = []
    private var shuffleForward: [UUID] = []
    private var timer: Timer?
    private var spectrumTimer: Timer?
    private var simulatedClock: TimeInterval = 0
    /// Real FFT of the audio at the playhead (see SpectrumAnalyzer).
    private let analyzer = SpectrumAnalyzer()
    private var isAnalysisInFlight = false
    /// Set once a track has handed over to the next one, so the timer and the
    /// player delegate cannot both advance on the same ending.
    private var endHandled = false
    private var lastPersistAt = Date.distantPast

    var isSimulated: Bool { currentTrack?.url == nil }

    var progressFraction: Double {
        guard duration > 0 else { return 0 }
        return min(1, max(0, progress / duration))
    }

    // MARK: - Transport API

    func play(_ track: Track, in tracks: [Track]) {
        if queue.map(\.id) != tracks.map(\.id) {
            queue = tracks
            shuffleBack.removeAll()
            shuffleForward.removeAll()
        }
        start(track)
    }

    func toggle() {
        guard currentTrack != nil else {
            if let first = queue.first { start(first) }
            return
        }
        if isPlaying { pause() } else { resume() }
    }

    func pause() {
        guard isPlaying else { return }
        if let player { player.pause() }
        isPlaying = false
        stopTimer()
    }

    func resume() {
        guard let track = currentTrack else { return }
        guard track.url != nil else {
            isPlaying = true
            startTimer()
            return
        }
        if player == nil {
            start(track)
            return
        }
        player?.play()
        isPlaying = true
        syncCursor()
        startTimer()
    }

    func stop() {
        persistPlayback(force: true)
        player?.stop()
        player = nil
        isPlaying = false
        progress = 0
        stopTimer()
        spectrum = Array(repeating: 0, count: SpectrumAnalyzer.bandCount)
        analyzer.reset()
    }

    /// Cycles 顺序 → 列表循环 → 单曲循环 → 随机.
    func cyclePlayMode() {
        let all = PlayMode.allCases
        let index = all.firstIndex(of: playMode) ?? 0
        playMode = all[(index + 1) % all.count]
    }

    func next() {
        guard let current = currentTrack else {
            if let first = queue.first { start(first) }
            return
        }
        switch playMode {
        case .repeatOne:
            start(current)
        case .shuffle:
            guard let idx = queue.firstIndex(where: { $0.id == current.id }) else { return }
            pushShuffleBack(current.id)
            while let id = shuffleForward.popLast() {
                if let next = queue.first(where: { $0.id == id }) {
                    start(next)
                    return
                }
            }
            start(queue[randomIndex(excluding: idx)])
        case .repeatAll:
            guard let idx = queue.firstIndex(where: { $0.id == current.id }) else { return }
            start(queue[(idx + 1) % queue.count])
        case .sequential:
            guard let idx = queue.firstIndex(where: { $0.id == current.id }) else { return }
            let nextIdx = idx + 1
            guard nextIdx < queue.count else {
                // End of the list: stop, keeping the track in the panel at 00:00.
                stop()
                return
            }
            start(queue[nextIdx])
        }
    }

    func previous() {
        guard let current = currentTrack else { return }
        if progress > 4 {
            seek(to: 0)
            return
        }
        guard let idx = queue.firstIndex(where: { $0.id == current.id }) else { return }
        if playMode == .shuffle {
            while let id = shuffleBack.popLast() {
                if let previous = queue.first(where: { $0.id == id }) {
                    shuffleForward.append(current.id)
                    start(previous)
                    return
                }
            }
            if queue.count > 1 {
                start(queue[randomIndex(excluding: idx)])
                return
            }
        }
        start(queue[(idx - 1 + queue.count) % queue.count])
    }

    func seek(to time: TimeInterval) {
        let clamped = min(max(0, time), max(duration, 0))
        progress = clamped
        player?.currentTime = clamped
        simulatedClock = clamped
        persistPlayback()
    }

    // MARK: - Resume across launches

    /// Writes the current track and playhead so the next launch can pick up where
    /// this one stopped. Called on a slow cadence from the tick, and instantly on
    /// pause / stop / seek / quit.
    func persistPlayback(force: Bool = false, position overridePosition: TimeInterval? = nil) {
        guard let track = currentTrack else { return }
        let now = Date()
        if !force, now.timeIntervalSince(lastPersistAt) < 3 { return }
        lastPersistAt = now
        PlaybackMemory.save(PlaybackSnapshot(
            filePath: track.url?.path,
            album: track.album,
            albumArtist: track.albumArtist,
            title: track.title,
            trackNumber: track.trackNumber,
            position: overridePosition ?? livePosition,
            volume: volume,
            playMode: playMode.rawValue,
            savedAt: now
        ))
    }

    /// Puts the last session back on screen without starting playback.
    /// Returns the restored track so the table can select it.
    @discardableResult
    func restore(into tracks: [Track]) -> Track? {
        guard currentTrack == nil, let snapshot = PlaybackMemory.load() else { return nil }
        guard let track = tracks.first(where: { matches($0, snapshot) }) else { return nil }

        queue = tracks
        NSLog("Nocturne: engine restore \(track.title) self=\(ObjectIdentifier(self))")
        currentTrack = track
        syncCursor()
        duration = track.duration
        isPlaying = false
        if let mode = PlayMode(rawValue: snapshot.playMode) { playMode = mode }

        if let url = track.url {
            // Hand the file to the analyser first, so the meter has something to
            // read as soon as the first tick asks for it.
            analyzer.prepare(url: url)
            do {
                let p = try AVAudioPlayer(contentsOf: url)
                p.volume = Float(volume)
                p.delegate = self
                p.prepareToPlay()
                player = p
                if p.duration > 0 { duration = p.duration }
                let resumePoint = min(snapshot.position, max(0, p.duration - 0.5))
                p.currentTime = resumePoint
                progress = resumePoint
                simulatedClock = resumePoint
            } catch {
                progress = snapshot.position
            }
        } else {
            let resumePoint = min(snapshot.position, max(0, track.duration - 0.5))
            progress = resumePoint
            simulatedClock = resumePoint
        }
        return track
    }

    private func matches(_ track: Track, _ snapshot: PlaybackSnapshot) -> Bool {
        if let path = snapshot.filePath, let url = track.url, url.path == path { return true }
        return track.album == snapshot.album
            && track.albumArtist == snapshot.albumArtist
            && track.title == snapshot.title
            && track.trackNumber == snapshot.trackNumber
    }

    // MARK: - Internal playback

    /// Keeps the row marker in sync with the playing track.
    private func syncCursor() {
        cursor.trackID = currentTrack?.id
    }

    private func start(_ track: Track) {
        NSLog("Nocturne: engine start \(track.title) self=\(ObjectIdentifier(self))")
        player?.stop()
        player = nil
        currentTrack = track
        syncCursor()
        progress = 0
        duration = track.duration
        simulatedClock = 0
        endHandled = false

        if let url = track.url {
            // Hand the file to the analyser first, so the meter has something to
            // read as soon as the first tick asks for it.
            analyzer.prepare(url: url)
            do {
                let p = try AVAudioPlayer(contentsOf: url)
                p.volume = Float(volume)
                p.delegate = self
                p.prepareToPlay()
                p.play()
                player = p
                if p.duration > 0 { duration = p.duration }
            } catch {
                NSLog("播放失败 \(url.lastPathComponent): \(error.localizedDescription)")
            }
        } else {
            analyzer.reset()
        }

        isPlaying = true
        startTimer()
        onTrackStarted?(track)
    }

    private func pushShuffleBack(_ id: UUID) {
        shuffleBack.append(id)
        if shuffleBack.count > 500 { shuffleBack.removeFirst(shuffleBack.count - 500) }
    }

    private func randomIndex(excluding idx: Int) -> Int {
        guard queue.count > 1 else { return idx }
        var candidate = idx
        while candidate == idx {
            candidate = Int.random(in: 0..<queue.count)
        }
        return candidate
    }

    // MARK: - Timer

    private func startTimer() {
        stopTimer()
        let t = Timer(timeInterval: 1.0 / 15.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        updateSpectrumTimer()
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
        stopSpectrumTimer()
    }

    /// The 60 Hz analysis timer only runs while a real track is playing, the
    /// window is visible and the app is active; backgrounding stops it.
    private func startSpectrumTimer() {
        guard spectrumTimer == nil else { return }
        let s = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.spectrumTick() }
        }
        RunLoop.main.add(s, forMode: .common)
        spectrumTimer = s
    }

    private func stopSpectrumTimer() {
        spectrumTimer?.invalidate()
        spectrumTimer = nil
    }

    private func tick() {
        guard isPlaying else { return }
        // No explicit position: persistPlayback prefers the live playhead, so
        // the snapshot stays accurate while the UI is frozen in the background.
        persistPlayback()

        if let player {
            // Occluded/inactive: the audio player advances itself, so there is
            // nothing to drive here — skip publishing and the meter.
            guard shouldAnimateUI else { return }
            progress = player.currentTime
            // Only publish a new duration when it really changed: assigning the
            // same value every tick invalidates every observer of the engine
            // (the whole window plus every visible row) on every tick.
            let reported = player.duration
            if reported > 0, abs(reported - duration) > 0.05 { duration = reported }
            // AVAudioPlayer resets currentTime to 0 once it reaches the end, so
            // the position alone cannot tell us the track finished — the delegate
            // above is the reliable signal. This branch only catches players that
            // stop without firing it.
            if !player.isPlaying, progress >= duration - 0.15, duration > 0, isPlaying {
                handleTrackEnd()
                return
            }
        } else {
            // Simulated transport for the bundled demo library. Only tracks that
            // genuinely have no file take this path: a file that failed to open
            // must not look like it is playing.
            guard currentTrack?.url == nil else {
                isPlaying = false
                stopTimer()
                return
            }
            // No delegate fires for the simulated clock, so it has to keep
            // advancing even while the window is hidden — a real file keeps
            // playing when occluded, and the demo must behave the same. Only the
            // publishes/meter are skipped for an unseen window.
            simulatedClock += 1.0 / 15.0
            if shouldAnimateUI {
                progress = simulatedClock
                // The demo library has no files behind it, so there is no PCM to
                // analyse — the meter sits at rest instead of faking a curve.
                if spectrum.contains(where: { $0 > 0 }) {
                    spectrum = Array(repeating: 0, count: SpectrumAnalyzer.bandCount)
                }
            }
            if simulatedClock >= duration, duration > 0 {
                handleTrackEnd()
                return
            }
        }
    }

    /// Called by the timer (and by the player delegate) when a track runs out.
    /// Guarded so one ending never advances twice.
    func handleTrackEnd() {
        guard !endHandled else { return }
        endHandled = true
        next()
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            self?.handleTrackEnd()
        }
    }

    // MARK: - Spectrum

    /// Asks the analyser for the bands at the current playhead. One request is
    /// in flight at a time so a slow disk read cannot pile up.
    private func spectrumTick() {
        guard isPlaying, shouldAnimateUI, showsSpectrum, let track = currentTrack, track.url != nil else { return }
        requestSpectrum()
    }

    /// Asks the analyser for the raw target bands at the current playhead. One
    /// request is in flight at a time so a slow disk read cannot pile up.
    private func requestSpectrum() {
        guard !isAnalysisInFlight, let track = currentTrack, track.url != nil else { return }
        isAnalysisInFlight = true
        let position = progress
        analyzer.bands(at: position) { [weak self] values in
            guard let self else { return }
            self.isAnalysisInFlight = false
            self.spectrum = values
        }
    }

    /// Offscreen rendering has no timer, so the analyser is asked synchronously.
    func settleSpectrumForRender(at time: Double? = nil) {
        guard let track = currentTrack, track.url != nil else {
            spectrum = Array(repeating: 0, count: SpectrumAnalyzer.bandCount)
            return
        }
        spectrum = analyzer.bandsSync(at: time ?? progress)
    }

    // MARK: - Formatting

    var elapsedText: String { Self.clock(progress) }
    var durationText: String { Self.clock(duration) }

    static func clock(_ t: TimeInterval) -> String {
        guard t.isFinite, t >= 0 else { return "00:00:00" }
        let total = Int(t.rounded(.down))
        return String(format: "%02d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }
}
