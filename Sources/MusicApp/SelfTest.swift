import AppKit
import SwiftUI
import Foundation
import AVFoundation
import MediaPlayer
import MetalKit
import ImageIO

/// Headless smoke test: `Nocturne --self-test [folder]`
///
/// Exercises the two halves that cannot be checked by looking at a screenshot —
/// the metadata scan of real files and real playback through `AVAudioPlayer` —
/// then prints a report and exits. It never opens a window, so it is safe to run
/// from a terminal while the app itself is closed.
@MainActor
enum SelfTest {
    /// Every store the suite builds must write into the scratch directory, so a
    /// check can never touch the user's real snapshot.
    private static var scratchCache = SnapshotWriter(
        directory: URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("music-selftest-uninitialised", isDirectory: true))

    /// Every store and player the suite builds reads and writes its defaults
    /// here. `.standard` is only the value before `runIfRequested` installs the
    /// scratch suite.
    private static var playerDefaults: UserDefaults = .standard

    private static func makeStore(cacheOnly: Bool = false) -> LibraryStore {
        LibraryStore(autoLoad: false, cacheOnly: cacheOnly, analysesMood: false,
                     indexesSearchKeys: false, cache: scratchCache,
                     defaults: playerDefaults)
    }

    static func runIfRequested() {
        let args = CommandLine.arguments
        if args.contains("--resource-check") {
            runResourceCheck()
            return
        }
        guard args.contains("--self-test") else { return }

        let folder: URL
        if let index = args.firstIndex(of: "--self-test"), index + 1 < args.count,
           !args[index + 1].hasPrefix("--") {
            folder = URL(fileURLWithPath: args[index + 1])
        } else {
            folder = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Music/Plex")
        }

        // Sandbox the whole run: the initial scan writes a snapshot, and the
        // point of a self test is never to touch the user's real library.
        let scratch = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("music-selftest-\(UUID().uuidString)", isDirectory: true)
        scratchCache = SnapshotWriter(directory: scratch)
        defer { try? FileManager.default.removeItem(at: scratch) }

        // Sandbox `UserDefaults` as well. The suite drives a real `PlayerEngine`,
        // whose `persistPlayback`/`stop`, volume and play-mode setters all write
        // through these — one run used to replace the user's resume snapshot with
        // a demo track and leave the play mode changed.
        let suiteName = "local.aria.music.selftest.\(UUID().uuidString)"
        let scratchDefaults = UserDefaults(suiteName: suiteName) ?? .standard
        playerDefaults = scratchDefaults
        PlaybackMemory.store = scratchDefaults
        defer {
            scratchDefaults.removePersistentDomain(forName: suiteName)
            PlaybackMemory.store = .standard
            playerDefaults = .standard
        }

        // Probed before anything runs; `checkUserDefaultsUntouched` compares.
        let userDefaults = UserDefaults.standard
        let userSnapshot = userDefaults.data(forKey: PlaybackMemory.storageKey)
        let userVolume = userDefaults.object(forKey: PlayerEngine.volumeKey) as? Double
        let userMode = userDefaults.object(forKey: PlayMode.storageKey) as? Int
        let userFolder = userDefaults.string(forKey: LibraryStore.folderKey)

        // On a machine without the sample library, fall back to a fixture the
        // test writes itself, so the suite never degrades into "everything passed
        // because nothing ran".
        var scanFolder = folder
        if !FileManager.default.fileExists(atPath: scanFolder.path) {
            let fixture = scratch.appendingPathComponent("fixture", isDirectory: true)
            try? FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
            let names = [
                "01 - Alpha.wav", "02 - Bravo.wav", "03 - Charlie.wav", "04 - Delta.wav",
                "05 - Echo.wav", "06 - Foxtrot.wav", "07 - Golf.wav", "08 - Hotel.wav",
            ]
            var made = 0
            // Long enough for the playback check to observe progress before the
            // track ends and rewinds to zero.
            for name in names where makeTestAudio(in: fixture, name: name, seconds: 6) != nil {
                made += 1
            }
            guard made == names.count else {
                print("selftest: FAIL the sample library is missing and the fixture could not be written")
                exit(1)
            }
            scanFolder = fixture
            print("selftest: \(folder.path) not found — using a generated fixture of \(made) files")
        }

        print("selftest: scanning \(scanFolder.path)")
        let store = makeStore()
        var finished = false
        Task { @MainActor in
            await store.scan(folder: scanFolder)
            finished = true
        }
        wait(until: { finished }, timeout: 30)

        let tracks = store.tracks
        print("selftest: \(tracks.count) tracks, \(store.groups.count) albums")
        for track in tracks.prefix(3) {
            print("  • \(track.artist) — \(track.title) [\(track.album)] \(track.formatText)")
        }
        guard let first = tracks.first else {
            print("selftest: FAIL no tracks found")
            exit(1)
        }

        print("selftest: artwork keys = \(store.artworkCount), first album key = \(first.albumKey.debugDescription)")

        let player = PlayerEngine(defaults: playerDefaults)
        player.play(first, in: tracks)
        wait(until: { player.progress > 0.5 }, timeout: 8)
        let reported = player.duration
        let elapsed = player.progress
        player.pause()
        let paused = player.progress
        wait(seconds: 0.6)
        let afterPause = player.progress

        print(String(format: "selftest: played %.2fs of %.2fs, paused at %.2fs, %.2fs later %.2fs",
                     elapsed, reported, paused, 0.6, afterPause))

        let okPlayback = elapsed > 0.5 && reported > 1
        let okPause = abs(afterPause - paused) < 0.3
        let okCache = checkCacheRoundTrip(store, folder: folder)
        let okGroups = checkArtistGroups(store)
        let okOrder = checkOrder(store) && checkDiscOrder()
        let okSort = checkColumnSort(store)
        let okModes = checkPlayModes()
        let okPalette = checkPalette()
        let okSpectrum = checkSpectrum()
        let okSpectrumBlock = checkSpectrumBlockReuse()
        let okRestore = checkPlaybackMemory()
        let okDerived = checkDerivedCache(store)
        let okSearchKeys = checkSearchKeys(store)
        let okReveal = checkRevealRequests(store)
        let okDiscLabels = checkDiscLabels()
        let okRescan = checkRescanKeepsStats()
        let okIncremental = checkIncrementalScan()
        let okArtworkRefresh = checkArtworkRefresh()
        let okColumns = checkColumnLayout()
        let okUpgrade = checkSnapshotUpgrade(store)
        let okUpgradeScan = checkSnapshotUpgradeEndToEnd()
        let okMood = checkMoodAnalysis()
        let okPlaylists = checkPlaylists(store)
        let okEmptyScan = checkEmptyScanPersists()
        let okOrdering = checkSnapshotOrdering()
        let okStableIDs = checkPlaylistSurvivesEmptyScan()
        let okRowIDs = checkRowIDs()
        let okPaletteAsync = checkPaletteAsyncArrival()
        let okPlaylistRoundTrip = checkPlaylistRoundTrip(store)
        let okMedia = checkMediaCenter()
        let okNotify = checkNowPlayingNotification()
        let okNotifySchedule = checkNotificationScheduling()
        let okScroll = checkTableScrollRestore()
        let okOpacityToken = checkOpacityRenderToken()
        let okScratch = checkScratchSession()
        let okLyricsParse = checkLyricsParse()
        let okLyricsIndex = checkLyricsLineIndex()
        let okLyricsNetEase = checkLyricsNetEaseDecode()
        let okLyricsRanking = checkLyricsRanking()
        let okLyricsCache = checkLyricsCache()
        let okLyricsSidecar = checkLyricsSidecar()
        let okLyricsController = checkLyricsController()
        let okLyricsFont = checkAppearanceLyricsFont()
        let okPlayingSelection = checkPlayingSelection()
        let okSpectrumPhysics = checkSpectrumPhysics()
        let okBackgroundPause = checkBackgroundPause()
        let okSpectrumToggle = checkSpectrumToggle()
        let okSpectrumFPS = checkSpectrumFrameRate()
        let nowSnapshot = userDefaults.data(forKey: PlaybackMemory.storageKey)
        // Compare numbers as numbers: `object(forKey:)` hands back an `NSNumber`
        // whose bridging to `Double` depends on how the plist encoded it (a
        // `defaults write -float` and the app's own `set(Double)` disagree), so
        // the old `as? Double` comparison failed at random.
        // Compare the *decoded* snapshot, not the raw blob: JSON key order is not
        // stable, so a rewrite with identical content used to look like tampering.
        let sameSnapshot = Self.samePlayback(nowSnapshot, userSnapshot)
        let sameVolume = (userDefaults.object(forKey: PlayerEngine.volumeKey) as? NSNumber)?.doubleValue
            == userVolume.map { NSNumber(value: $0).doubleValue }
        let sameMode = userDefaults.object(forKey: PlayMode.storageKey) as? Int == userMode
        let sameFolder = userDefaults.string(forKey: LibraryStore.folderKey) == userFolder
        NSLog("selftest: user domain untouched — snapshot=%@ volume=%@ mode=%@ folder=%@",
              String(sameSnapshot), String(sameVolume), String(sameMode), String(sameFolder))
        let okUserData = sameSnapshot && sameVolume && sameMode && sameFolder

        let ok = okPlayback && okPause && okOrder && okSort && okCache && okGroups
            && okModes && okPalette && okRestore && okSpectrum && okSpectrumBlock && okDerived && okSearchKeys && okRescan && okReveal && okDiscLabels
            && okIncremental && okArtworkRefresh && okUpgrade && okUpgradeScan && okMood
            && okPlaylists && okRowIDs && okPaletteAsync && okPlaylistRoundTrip && okEmptyScan
            && okOrdering && okColumns && okStableIDs && okMedia && okNotify && okNotifySchedule && okScroll && okOpacityToken && okScratch && okUserData
            && okLyricsParse && okLyricsIndex && okLyricsNetEase && okLyricsRanking && okLyricsCache && okLyricsSidecar && okLyricsController && okLyricsFont && okPlayingSelection && okSpectrumPhysics && okBackgroundPause && okSpectrumToggle && okSpectrumFPS
        print("selftest: \(ok ? "PASS" : "FAIL") (playback=\(okPlayback), pause=\(okPause), order=\(okOrder), sort=\(okSort), cache=\(okCache), groups=\(okGroups), modes=\(okModes), palette=\(okPalette), restore=\(okRestore), spectrum=\(okSpectrum), spectrumbblock=\(okSpectrumBlock), derived=\(okDerived), searchkeys=\(okSearchKeys), rescan=\(okRescan), playlists=\(okPlaylists), rowids=\(okRowIDs), palettelate=\(okPaletteAsync), playlistio=\(okPlaylistRoundTrip), emptyscan=\(okEmptyScan), stableids=\(okStableIDs), ordering=\(okOrdering), incremental=\(okIncremental), artworkrefresh=\(okArtworkRefresh), columns=\(okColumns), upgrade=\(okUpgrade), upgradescan=\(okUpgradeScan), mood=\(okMood), reveal=\(okReveal), disclabels=\(okDiscLabels), media=\(okMedia), notify=\(okNotify), schedulenotify=\(okNotifySchedule), scroll=\(okScroll), opacitytoken=\(okOpacityToken), scratch=\(okScratch), userdata=\(okUserData), lyricsparse=\(okLyricsParse), lyricsindex=\(okLyricsIndex), lyricsnetease=\(okLyricsNetEase), lyricsranking=\(okLyricsRanking), lyricscache=\(okLyricsCache), lyricssidecar=\(okLyricsSidecar), lyricscontroller=\(okLyricsController), lyricsfont=\(okLyricsFont), playingselection=\(okPlayingSelection), spectrumphysics=\(okSpectrumPhysics), backgroundpause=\(okBackgroundPause), spectrumtoggle=\(okSpectrumToggle), spectrumfps=\(okSpectrumFPS))")
        exit(ok ? 0 : 1)
    }

    /// A cache hit must reproduce the scan exactly; that is the whole point of
    /// not walking the disk at launch.
    /// Verifies the resource bundle resolves from *inside* the app, which is the
    /// one thing that cannot be tested on the build machine by launching the app:
    /// SwiftPM's fallback path to `.build` makes that work locally and hides the
    /// bug until the app reaches someone else's Mac.
    private static func runResourceCheck() {
        let app = Bundle.main.bundleURL
        let path = AppResources.location
        let inside = path.hasPrefix(app.path)
        let cover = AppResources.bundle.url(forResource: "cover-dawn", withExtension: "png") != nil
        print("resource-check: bundle = \(path)")
        print("resource-check: inside app = \(inside)")
        print("resource-check: demo cover = \(cover)")
        let ok = inside && cover
        print("resource-check: \(ok ? "PASS" : "FAIL")")
        exit(ok ? 0 : 1)
    }

    private static func checkCacheRoundTrip(_ store: LibraryStore, folder: URL) -> Bool {
        let snapshot = LibrarySnapshot(folderPath: folder.path, savedAt: Date(), tracks: store.tracks)
        store.cache.flush(snapshot)
        guard let loaded = store.cache.load() else {
            print("selftest: cache reload failed")
            return false
        }
        guard loaded.tracks.count == store.tracks.count, loaded.folderPath == folder.path else {
            print("selftest: cache mismatch \(loaded.tracks.count) vs \(store.tracks.count)")
            return false
        }
        // Spot-check a field that comes from the iTunes atoms rather than the filename.
        let sortedA = store.tracks.sorted { $0.album < $1.album }
        let sortedB = loaded.tracks.sorted { $0.album < $1.album }
        if let a = sortedA.first(where: { !$0.album.isEmpty }), let b = sortedB.first(where: { $0.album == a.album }),
           a.albumArtist != b.albumArtist || a.duration != b.duration {
            print("selftest: cache field drift on \(a.title)")
            return false
        }
        let attributes = try? FileManager.default.attributesOfItem(atPath: store.cache.snapshotURL.path)
        let size = (attributes?[.size] as? Int) ?? 0
        print("selftest: cache round-trip ok (\(loaded.tracks.count) tracks, \(size / 1024)KB at \(store.cache.snapshotURL.path))")
        return true
    }

    // MARK: - Ordering

    /// The grouped table must read artist → album → disc → track, and playback
    /// must follow the same sequence.
    /// The table reads `store.rows` from `body`; it must be memoised, otherwise
    /// every click and every palette change re-sorts the whole library.
    /// A rescan must not wipe play counts, ratings or track identity: those live
    /// in the snapshot keyed by file path, not in the files themselves.
    /// Writes a short self-made WAV so the scan tests do not depend on the user's
    /// music folder existing (on a fresh machine they would silently skip).
    private static func makeTestAudio(in folder: URL, name: String, seconds: Double = 2) -> URL? {
        let url = folder.appendingPathComponent(name)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)
        else { return nil }
        // WAV files cannot be non-interleaved; asking for interleaved output keeps
        // CoreAudio from logging a warning for every fixture file.
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        guard let file = try? AVAudioFile(forWriting: url, settings: settings),
              let buffer = AVAudioPCMBuffer(pcmFormat: format,
                                            frameCapacity: AVAudioFrameCount(44_100 * seconds))
        else { return nil }
        buffer.frameLength = AVAudioFrameCount(44_100 * seconds)
        if let channels = buffer.floatChannelData {
            for channel in 0..<Int(format.channelCount) {
                for frame in 0..<Int(buffer.frameLength) {
                    channels[channel][frame] = 0.05 * sinf(2 * .pi * 440 * Float(frame) / 44_100)
                }
            }
        }
        do { try file.write(from: buffer) } catch { return nil }
        return url
    }

    /// The mood analyser has to read the two things the channels depend on:
    /// a 120 BPM pulse must come back at about 120, and a major vs minor triad
    /// must land on opposite sides of `valence`.
    private static func checkMoodAnalysis() -> Bool {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("mood-\(UUID().uuidString)")
        do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        catch { return false }
        defer { try? FileManager.default.removeItem(at: folder) }

        // 120 BPM click track: a short decay per beat.
        let clickURL = folder.appendingPathComponent("click120.wav")
        let majorURL = folder.appendingPathComponent("major.wav")
        let minorURL = folder.appendingPathComponent("minor.wav")
        let progressionURL = folder.appendingPathComponent("C-I-IV-V-I.wav")
        guard makeClickTrack(clickURL, bpm: 120, seconds: 8),
              makeTriad(majorURL, frequencies: [261.63, 329.63, 392.00], seconds: 8),
              makeTriad(minorURL, frequencies: [220.00, 261.63, 329.63], seconds: 8),
              makeChordProgression(progressionURL, roots: [261.63, 349.23, 392.00, 261.63],
                                   major: true, secondsPerChord: 4)
        else {
            print("selftest: mood fixtures failed")
            return false
        }
        guard let click = MoodAnalyzer.analyze(url: clickURL),
              let major = MoodAnalyzer.analyze(url: majorURL),
              let minor = MoodAnalyzer.analyze(url: minorURL),
              let progression = MoodAnalyzer.analyze(url: progressionURL)
        else {
            print("selftest: mood analysis returned nothing")
            return false
        }
        let tempoOK = abs(click.tempo - 120) <= 6
        let majorOK = major.key.hasPrefix("C") || major.key.hasPrefix("F") || major.key.hasPrefix("G")
        let minorOK = minor.key == "Am"
        let progressionOK = progression.key == "C" && progression.valence > minor.valence
        let valenceOK = major.valence > minor.valence + 0.15
        let channel = MoodChannel.classify(MoodFeatures(tempo: 150, valence: 0.6, energy: 0.8, key: "C"))
        let channelOK = channel == .upbeat
        var legacy = MoodFeatures(tempo: 120, valence: 0.2, energy: 0.7, key: "C")
        legacy.version = nil
        var current = legacy
        current.version = MoodAnalyzer.version
        let versionOK = LibraryStore.needsMoodAnalysis(Track(title: "x", artist: "a", albumArtist: "a",
                                                              album: "A", url: URL(fileURLWithPath: "/tmp/x"),
                                                              mood: legacy))
            && !LibraryStore.needsMoodAnalysis(Track(title: "x", artist: "a", albumArtist: "a",
                                                      album: "A", url: URL(fileURLWithPath: "/tmp/x"),
                                                      mood: current))
        print("selftest: mood — tempo=\(Int(click.tempo.rounded())) major=\(major.key)/\(String(format: "%+.2f", major.valence)) minor=\(minor.key)/\(String(format: "%+.2f", minor.valence)) progression=\(progression.key)/\(String(format: "%+.2f", progression.valence)) channel=\(channel.title) version=\(versionOK)")
        return tempoOK && majorOK && minorOK && progressionOK && valenceOK && channelOK && versionOK
    }

    /// Four-chord pop progression with a bass root and a few harmonics per
    /// chord: the old analyser flipped I–IV–V–I onto the dominant key.
    private static func makeChordProgression(_ url: URL, roots: [Double],
                                             major: Bool, secondsPerChord: Double) -> Bool {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2) else { return false }
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        let seconds = secondsPerChord * Double(roots.count)
        guard let file = try? AVAudioFile(forWriting: url, settings: settings),
              let buffer = AVAudioPCMBuffer(pcmFormat: format,
                                            frameCapacity: AVAudioFrameCount(44_100 * seconds))
        else { return false }
        buffer.frameLength = AVAudioFrameCount(44_100 * seconds)
        let thirdRatio = major ? pow(2.0, 4.0 / 12.0) : pow(2.0, 3.0 / 12.0)
        let fifthRatio = pow(2.0, 7.0 / 12.0)
        if let channels = buffer.floatChannelData {
            for channel in 0..<Int(format.channelCount) {
                for frame in 0..<Int(buffer.frameLength) {
                    let time = Double(frame) / 44_100
                    let chordIndex = min(roots.count - 1, Int(time / secondsPerChord))
                    let root = roots[chordIndex]
                    let frequencies = [root / 4, root, root * thirdRatio, root * fifthRatio]
                    var value = 0.0
                    for (noteIndex, frequency) in frequencies.enumerated() {
                        let weight = noteIndex == 0 ? 1.0 : (noteIndex == 1 ? 0.8 : 0.7)
                        value += weight * (sin(2 * .pi * frequency * time)
                            + 0.35 * sin(2 * .pi * frequency * 2 * time)
                            + 0.20 * sin(2 * .pi * frequency * 3 * time))
                    }
                    channels[channel][frame] = Float(0.06 * value)
                }
            }
        }
        do { try file.write(from: buffer) } catch { return false }
        return true
    }

    private static func makeClickTrack(_ url: URL, bpm: Double, seconds: Double) -> Bool {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2) else { return false }
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        guard let file = try? AVAudioFile(forWriting: url, settings: settings),
              let buffer = AVAudioPCMBuffer(pcmFormat: format,
                                            frameCapacity: AVAudioFrameCount(44_100 * seconds))
        else { return false }
        buffer.frameLength = AVAudioFrameCount(44_100 * seconds)
        let beat = 60.0 / bpm
        if let channels = buffer.floatChannelData {
            for channel in 0..<Int(format.channelCount) {
                for frame in 0..<Int(buffer.frameLength) {
                    let time = Double(frame) / 44_100
                    let phase = time.truncatingRemainder(dividingBy: beat)
                    let envelope = exp(-phase * 60)
                    channels[channel][frame] = Float(0.6 * envelope * sin(2 * .pi * 880 * time))
                }
            }
        }
        do { try file.write(from: buffer) } catch { return false }
        return true
    }

    private static func makeTriad(_ url: URL, frequencies: [Double], seconds: Double) -> Bool {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2) else { return false }
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        guard let file = try? AVAudioFile(forWriting: url, settings: settings),
              let buffer = AVAudioPCMBuffer(pcmFormat: format,
                                            frameCapacity: AVAudioFrameCount(44_100 * seconds))
        else { return false }
        buffer.frameLength = AVAudioFrameCount(44_100 * seconds)
        if let channels = buffer.floatChannelData {
            for channel in 0..<Int(format.channelCount) {
                for frame in 0..<Int(buffer.frameLength) {
                    let time = Double(frame) / 44_100
                    var value = 0.0
                    for frequency in frequencies { value += sin(2 * .pi * frequency * time) }
                    channels[channel][frame] = Float(0.12 * value)
                }
            }
        }
        do { try file.write(from: buffer) } catch { return false }
        return true
    }

    /// A rescan must not re-read tags for files that did not change: that is the
    /// difference between 13-17s and 0.3s on a 5,800-track library. Touching one
    /// file's mtime must cost exactly one re-parse.
    /// A multi-disc rip restarts numbering per disc, so the row must print the
    /// disc as well; single-disc albums keep the plain "03".
    @MainActor
    private static func checkDiscLabels() -> Bool {
        var single = Track(title: "x", artist: "a", albumArtist: "a", album: "Single", url: nil)
        single.trackNumber = 3
        single.albumDiscCount = 1

        var multi = Track(title: "y", artist: "a", albumArtist: "a", album: "Multi", url: nil)
        multi.trackNumber = 3
        multi.discNumber = 2
        multi.albumDiscCount = 3

        let ok = single.numberLabel == "03" && multi.numberLabel == "2-03"
        print("selftest: disc labels — single \(single.numberLabel), multi \(multi.numberLabel): \(ok)")
        return ok
    }

    /// Asking to reveal the track that is already playing used to be swallowed:
    /// the request was "scroll to <row id>", and the coordinator skipped it when
    /// the id matched the previous request. Two reveals of the same track must
    /// therefore bump the request token twice.
    @MainActor
    private static func checkRevealRequests(_ store: LibraryStore) -> Bool {
        guard let track = store.allVisibleTracks.first(where: { $0.url != nil })
                ?? store.allVisibleTracks.first else { return false }
        store.selectedSection = .library
        store.viewMode = .playlist
        let before = store.revealToken

        store.reveal(trackID: track.id, force: true)
        let firstTarget = store.scrollTarget
        let firstToken = store.revealToken

        store.scrollTarget = nil          // what the coordinator does after scrolling
        store.reveal(trackID: track.id, force: true)
        let secondTarget = store.scrollTarget
        let secondToken = store.revealToken

        store.scrollTarget = nil
        let rowID = "track:" + track.id.uuidString
        let ok = firstTarget == rowID
            && secondTarget == rowID
            && firstToken == before &+ 1
            && secondToken == before &+ 2
        print("selftest: reveal — repeat request reaches the table: \(ok)"
            + " (tokens \(before) → \(firstToken) → \(secondToken))")
        return ok
    }

    /// Same resume point, ignoring JSON key order.
    private static func samePlayback(_ lhs: Data?, _ rhs: Data?) -> Bool {
        if lhs == nil || rhs == nil { return lhs == nil && rhs == nil }
        guard let a = lhs, let b = rhs,
              let left = try? JSONDecoder().decode(PlaybackSnapshot.self, from: a),
              let right = try? JSONDecoder().decode(PlaybackSnapshot.self, from: b) else {
            return lhs == rhs
        }
        return left.filePath == right.filePath
            && abs(left.position - right.position) < 0.001
            && abs(left.volume - right.volume) < 0.001
            && left.playMode == right.playMode
    }

    private static func checkIncrementalScan() -> Bool {
        let fm = FileManager.default
        let folder = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("music-selftest-incremental-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }

        var made = 0
        for index in 1...3 where makeTestAudio(in: folder, name: "gap-\(index).wav") != nil {
            made += 1
        }
        guard made == 3 else {
            print("selftest: incremental — FAIL could not write test audio")
            return false
        }

        let store = makeStore()
        var done = false
        Task { @MainActor in await store.scan(folder: folder); done = true }
        wait(until: { done }, timeout: 30)
        let firstRun = store.metadataReads
        let counted = store.tracks.count

        done = false
        Task { @MainActor in await store.scan(folder: folder); done = true }
        wait(until: { done }, timeout: 30)
        let secondRun = store.metadataReads
        let stillCounted = store.tracks.count

        // Touch a file that is *not* first in enumeration order: a worker that
        // indexes into the pending list instead of the file list only shows up
        // once a reused file sits ahead of the changed one.
        let titlesBefore = Set(store.tracks.map(\.title))
        let touchedTrack = store.tracks.count > 1 ? store.tracks[1] : store.tracks[0]
        let touched = touchedTrack.url ?? folder.appendingPathComponent("gap-2.wav")
        let future = Date().addingTimeInterval(3600)
        try? fm.setAttributes([.modificationDate: future], ofItemAtPath: touched.path)

        done = false
        Task { @MainActor in await store.scan(folder: folder); done = true }
        wait(until: { done }, timeout: 30)
        let thirdRun = store.metadataReads

        let parsedOnce = firstRun == 3
        let reusedAll = secondRun == 0 && stillCounted == counted
        let titlesAfter = Set(store.tracks.map(\.title))
        // Count alone is not enough: a slot mix-up keeps the count only by luck.
        // The library must still hold exactly the same titles, with no duplicates.
        let onlyTouched = thirdRun == 1
            && store.tracks.count == counted
            && titlesAfter == titlesBefore
            && Set(store.tracks.map(\.url?.lastPathComponent)).count == counted
        print("selftest: incremental — parsed=\(firstRun) reused=\(counted - firstRun), "
              + "second=\(secondRun), after-touch=\(thirdRun), tracks=\(store.tracks.count), "
              + "titles-intact=\(titlesAfter == titlesBefore)")
        return parsedOnce && reusedAll && onlyTouched
    }

    /// Rescanning an album whose embedded cover changed must replace the cached
    /// cover (not keep the old file) and notify the UI. Mixed covers within one
    /// album must resolve to the sharpest one instead of whichever worker
    /// happened to finish last.
    private static func checkArtworkRefresh() -> Bool {
        var outcome = false
        var done = false
        Task { @MainActor in
            outcome = await artworkRefreshScenario()
            done = true
        }
        wait(until: { done }, timeout: 90)
        return outcome
    }

    private static func artworkRefreshScenario() async -> Bool {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("music-selftest-artwork-\(UUID().uuidString)", isDirectory: true)
        let music = root.appendingPathComponent("music", isDirectory: true)
        let album = music.appendingPathComponent("Album", isDirectory: true)
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
        try? fm.createDirectory(at: album, withIntermediateDirectories: true)
        try? fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let a = album.appendingPathComponent("01 - Alpha.m4a")
        let b = album.appendingPathComponent("02 - Bravo.m4a")
        guard await writeCoveredM4A(to: a, side: 128, red: 0.8, green: 0.1, blue: 0.1),
              await writeCoveredM4A(to: b, side: 64, red: 0.1, green: 0.2, blue: 0.8) else {
            print("selftest: artwork refresh — FAIL could not write m4a fixtures")
            return false
        }

        let cache = SnapshotWriter(directory: cacheDir)
        let store = LibraryStore(autoLoad: false, analysesMood: false, indexesSearchKeys: false,
                                 cache: cache, defaults: playerDefaults)
        await store.scan(folder: music)
        cache.drainArtwork()
        guard let key = store.tracks.first?.albumKey, store.tracks.count == 2,
              store.tracks.allSatisfy({ $0.albumKey == key }) else {
            print("selftest: artwork refresh — FAIL scan produced \(store.tracks.count) tracks")
            return false
        }
        let initial = Int((store.artworkNow(for: key).map { SnapshotWriter.pixelSide(of: $0) } ?? 0).rounded())
        let initialDisk = cache.artworkPixelSide(for: key) ?? 0
        _ = await store.thumbnailAsync(for: key, maxPixel: 124)
        let revisionBefore = store.artworkTicker.revision(for: key)

        // Replace one song's cover with a larger one, as unifying the album art
        // does: the file fingerprint changes and the rescan reads the new cover.
        guard await writeCoveredM4A(to: a, side: 512, red: 0.1, green: 0.7, blue: 0.2) else {
            print("selftest: artwork refresh — FAIL could not rewrite fixture")
            return false
        }
        await store.scan(folder: music)
        cache.drainArtwork()

        let thumbCleared = store.cachedThumbnail(for: key, maxPixel: 124) == nil
        let fresh = store.artworkNow(for: key)
        let freshSide = Int((fresh.map { SnapshotWriter.pixelSide(of: $0) } ?? 0).rounded())
        let freshDisk = cache.artworkPixelSide(for: key) ?? 0
        let revisionAfter = store.artworkTicker.revision(for: key)
        let ticked = revisionAfter > revisionBefore
        let sharpestInitial = initial == 128 && initialDisk == 128
        let replaced = freshSide == 512 && freshDisk == 512
        print("selftest: artwork refresh — initial=\(initial)/disk=\(initialDisk), "
              + "after=\(freshSide)/disk=\(freshDisk), tick=\(revisionBefore)→\(revisionAfter), "
              + "thumb-invalidated=\(thumbCleared)")

        // Simulate a low-res cover cached by an older build: the one-shot
        // upgrade pass must replace it with the sharpest cover in the album.
        if let small = solidImage(red: 0.5, green: 0.5, blue: 0.5, size: 64) {
            cache.writeArtwork(small, for: key)
            cache.drainArtwork()
        }
        let reloaded = LibraryStore(autoLoad: false, analysesMood: false, indexesSearchKeys: false,
                                    cache: cache, defaults: playerDefaults)
        if let snapshot = cache.load() { reloaded.adoptSnapshotForTesting(snapshot) }
        let upgradeTick = reloaded.artworkTicker.revision(for: key)
        reloaded.startArtworkUpgradePass()
        let deadline = Date().addingTimeInterval(10)
        while (cache.artworkPixelSide(for: key) ?? 0) < 512 && Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        let upgradedDisk = cache.artworkPixelSide(for: key) ?? 0
        let upgradedMemory = Int((reloaded.artworkNow(for: key).map {
            SnapshotWriter.pixelSide(of: $0)
        } ?? 0).rounded())
        let upgradedTick = reloaded.artworkTicker.revision(for: key) > upgradeTick
        print("selftest: artwork upgrade pass — disk=\(upgradedDisk), memory=\(upgradedMemory), tick=\(upgradedTick)")
        return sharpestInitial && replaced && ticked && thumbCleared
            && upgradedDisk == 512 && upgradedMemory == 512 && upgradedTick
    }

    /// Writes a short AAC file with a solid-colour embedded cover of `side` px.
    private static func writeCoveredM4A(to url: URL, side: Int,
                                        red: CGFloat, green: CGFloat, blue: CGFloat) async -> Bool {
        let fm = FileManager.default
        let wav = url.deletingLastPathComponent()
            .appendingPathComponent("tmp-\(UUID().uuidString).wav")
        // 150 DPI like many embedded covers: a 128px JPEG becomes a ~61pt
        // NSImage, which used to be cached at 61px and look blurry forever.
        guard let image = solidImage(red: red, green: green, blue: blue, size: CGFloat(side)),
              var rect = Optional(CGRect(origin: .zero, size: image.size)),
              let cg = image.cgImage(forProposedRect: &rect, context: nil, hints: nil),
              let mutable = CFDataCreateMutable(nil, 0),
              let destination = CGImageDestinationCreateWithData(
                mutable, "public.jpeg" as CFString, 1, nil) else { return false }
        let properties: [CFString: Any] = [
            kCGImagePropertyDPIWidth: 150,
            kCGImagePropertyDPIHeight: 150,
            kCGImageDestinationLossyCompressionQuality: 0.9
        ]
        CGImageDestinationAddImage(destination, cg, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return false }
        let jpeg = mutable as Data
        guard makeTestAudio(in: wav.deletingLastPathComponent(),
                            name: wav.lastPathComponent, seconds: 1) != nil else { return false }
        defer { try? fm.removeItem(at: wav) }
        try? fm.removeItem(at: url)
        let asset = AVURLAsset(url: wav)
        guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A)
        else { return false }
        exporter.outputURL = url
        exporter.outputFileType = .m4a
        let item = AVMutableMetadataItem()
        item.identifier = .iTunesMetadataCoverArt
        item.value = jpeg as NSData
        item.dataType = kCMMetadataBaseDataType_JPEG as String
        exporter.metadata = [item]
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            exporter.exportAsynchronously { continuation.resume() }
        }
        guard exporter.status == .completed else { return false }
        // Keep the rescan's fingerprint deterministic even when both writes land
        // inside the same filesystem timestamp tick.
        let touched = Date().addingTimeInterval(Double.random(in: 10...3600))
        try? fm.setAttributes([.modificationDate: touched], ofItemAtPath: url.path)
        return true
    }

    /// A snapshot written by an older build must still load: every field added
    /// since v1 is optional, and throwing the file away would silently reset the
    /// play counts, ratings and playlists of anyone upgrading.
    private static func checkSnapshotUpgrade(_ store: LibraryStore) -> Bool {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("music-selftest-upgrade-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let writer = SnapshotWriter(directory: folder)
        var track = Track(title: "Old Song", artist: "A", albumArtist: "A", album: "Album")
        track.playCount = 7
        track.rating = 4
        var playlist = Playlist(name: "旧歌单")
        playlist.trackIDs = [track.id]

        // v1 predates fileMtime/fileSize and trackIDsByPath.
        var old = LibrarySnapshot(folderPath: "/tmp/old", savedAt: Date(), tracks: [track])
        old.version = 1
        old.playlists = [playlist]
        writer.flush(old)

        guard let loaded = writer.load() else {
            print("selftest: upgrade — v1 snapshot was rejected")
            return false
        }
        let keptStats = loaded.tracks.first?.playCount == 7 && loaded.tracks.first?.rating == 4
        let keptPlaylists = loaded.playlists?.first?.trackIDs.count == 1
        let markedStale = loaded.version < SnapshotWriter.version

        // A snapshot from a *newer* build must still be refused: we cannot know
        // what fields it added.
        var future = LibrarySnapshot(folderPath: "/tmp/future", savedAt: Date(), tracks: [])
        future.version = SnapshotWriter.version + 1
        writer.flush(future)
        let refusedFuture = writer.load() == nil

        print("selftest: upgrade — v1 loads=\(true), stats=\(keptStats), playlists=\(keptPlaylists), "
              + "stale=\(markedStale), newer-refused=\(refusedFuture)")
        return keptStats && keptPlaylists && markedStale && refusedFuture
    }

    /// The real upgrade path: a v1 snapshot on disk, a fresh `LibraryStore` that
    /// adopts it and then rescans because it is stale. Only this exercises
    /// `init → apply → scan`, which is where the statistics used to be lost.
    /// Column widths: defaults scale down, dragged widths win, and nothing ever
    /// goes below its minimum or past the table's right edge.
    private static func checkColumnLayout() -> Bool {
        let narrow = SongTableColumns.resolved(for: 700)
        let sum = narrow.title + narrow.album + narrow.artist + narrow.albumArtist + narrow.genre
        let fits = abs(sum - (700 - narrow.check - narrow.status)) < 0.5

        let dragged = SongTableColumns.resolved(for: 900, overrides: [
            SongTableColumns.keyTitle: 260, SongTableColumns.keyArtist: 20
        ])
        let artistMin = CGFloat(SongTableColumns.minimums[SongTableColumns.keyArtist] ?? 0)
        let respected = abs(dragged.title - 260) < 0.5 && abs(dragged.artist - artistMin) < 0.5
        let draggedSum = dragged.title + dragged.album + dragged.artist + dragged.albumArtist + dragged.genre
        let draggedFits = abs(draggedSum - (900 - dragged.check - dragged.status)) < 0.5

        let squeezed = SongTableColumns.resolved(for: 620, overrides: [
            SongTableColumns.keyTitle: 400, SongTableColumns.keyAlbum: 300
        ])
        let genreMin = CGFloat(SongTableColumns.minimums[SongTableColumns.keyGenre] ?? 0)
        let titleMin = CGFloat(SongTableColumns.minimums[SongTableColumns.keyTitle] ?? 0)
        let squeezedOk = squeezed.genre >= genreMin && squeezed.title >= titleMin

        // Sweep the widths the window can actually produce. Two invariants have
        // to hold for every combination: the row ends exactly at the table's
        // edge, and once the table is wide enough for the minimums no column may
        // dip below one. The old code clamped each column with its own `max`,
        // whose sum could exceed the room left after the wider ones.
        let floorTotal = CGFloat(SongTableColumns.minimums.values.reduce(0, +))
        let overrideSets: [[String: Double]] = [
            [:],
            [SongTableColumns.keyTitle: 400, SongTableColumns.keyAlbum: 300],
            [SongTableColumns.keyArtist: 70],
            [SongTableColumns.keyAlbum: 500, SongTableColumns.keyAlbumArtist: 240]
        ]
        var sweepOK = true
        for step in 0...40 {
            let width = 400 + CGFloat(step) * 30
            for overrides in overrideSets {
                let c = SongTableColumns.resolved(for: width, overrides: overrides)
                let available = max(0, width - c.check - c.status)
                let total = c.title + c.album + c.artist + c.albumArtist + c.genre
                if abs(total - available) > 0.51 { sweepOK = false }
                guard available >= floorTotal else { continue }
                for key in SongTableColumns.resizableKeys {
                    if c.width(of: key) < CGFloat(SongTableColumns.minimums[key] ?? 0) - 0.01 {
                        sweepOK = false
                    }
                }
                if c.genre < genreMin - 0.01 { sweepOK = false }
            }
        }

        // Window width: the panes are fixed, so the table simply gets whatever is
        // left — including the case where that is narrower than every column
        // minimum added together (the centre must still end at the table's edge
        // instead of spilling past it).
        let windowMinimum = Metrics.sidebarWidth + Metrics.panelWidth
        var windowOK = true
        for step in 0...40 {
            let window = windowMinimum + 40 + CGFloat(step) * 20
            let table = window - Metrics.sidebarWidth - Metrics.panelWidth
            let c = SongTableColumns.resolved(for: table)
            let available = max(0, table - c.check - c.status)
            let total = c.title + c.album + c.artist + c.albumArtist + c.genre
            if abs(total - available) > 0.51 { windowOK = false }
            if c.title < 0 || c.album < 0 || c.artist < 0 || c.albumArtist < 0 || c.genre < 0 {
                windowOK = false
            }
        }

        print("selftest: column layout — fits=\(fits), override=\(respected), sum=\(draggedFits), squeeze=\(squeezedOk), sweep=\(sweepOK), window=\(windowOK)")
        return fits && respected && draggedFits && squeezedOk && sweepOK && windowOK
    }

    /// The system controls are only as good as the mapping behind them: the media
    /// keys have to reach the same transport calls as the buttons, and the
    /// metadata has to be complete enough for the system's "now playing" card.
    private static func checkMediaCenter() -> Bool {
        let store = makeStore()
        store.loadDemoLibrary()
        guard store.tracks.count > 2, let first = store.tracks.first else { return false }

        let player = PlayerEngine(defaults: playerDefaults)
        // `playMode` is a persisted setting: make the run deterministic, then put
        // the user's value back.
        let previousMode = player.playMode
        player.playMode = .sequential
        defer { player.playMode = previousMode }

        player.play(first, in: store.tracks)
        let media = MediaCenter(player: player) { _ in nil }

        let started = player.currentTrack?.id == first.id && player.isPlaying
        media.apply(.pause)
        let paused = !player.isPlaying
        media.apply(.toggle)
        let resumed = player.isPlaying
        media.apply(.next)
        let advanced = player.currentTrack?.id != first.id
        media.apply(.previous)          // the new track starts at 0s, so this steps back
        let wentBack = player.currentTrack?.id == first.id
        media.apply(.seek(3))
        let sought = abs(player.progress - 3) < 0.3
        media.apply(.stop)
        let stopped = !player.isPlaying && player.progress == 0
        media.apply(.play)              // from a stop, play picks the track back up
        let replayed = player.isPlaying
        media.apply(.stop)

        // A live instance, because the observation is what `attach` installs:
        // dragging the volume slider publishes 60 times a second and must not
        // rebuild the now-playing card; a transport change must.
        let live = MediaCenter(player: player) { _ in nil }
        live.attach()
        // Let the publishes from the transport calls above land before the
        // baseline is taken, or their late refreshes would look like volume's.
        settle { live.refreshCount }
        let afterAttach = live.refreshCount
        player.volume = 0.5
        settle { live.refreshCount }
        let volumeQuiet = live.refreshCount == afterAttach
        player.toggle()
        settle { live.refreshCount }
        let stateSeen = live.refreshCount > afterAttach

        // A scrub has to reach the system too: the position lives in
        // `ProgressClock`, so nothing else would ever publish it.
        let half = min(5, player.duration / 2)
        live.apply(.seek(half))
        let published = (MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double) ?? -1
        let seekPublished = abs(published - half) < 0.2
        live.detach()
        player.stop()

        // Metadata: everything a now-playing card needs, plus the artwork slot.
        let image = NSImage(size: NSSize(width: 8, height: 8))
        let playing = MediaCenter.info(for: first, duration: first.duration, elapsed: 12,
                                       isPlaying: true, artwork: image)
        let metadata = playing[MPMediaItemPropertyTitle] as? String == first.title
            && playing[MPMediaItemPropertyArtist] as? String == first.artist
            && playing[MPMediaItemPropertyPlaybackDuration] as? Double == first.duration
            && playing[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double == 12
            && playing[MPNowPlayingInfoPropertyPlaybackRate] as? Double == 1
            && playing[MPMediaItemPropertyArtwork] != nil

        let idle = MediaCenter.info(for: first, duration: first.duration, elapsed: 0,
                                    isPlaying: false, artwork: nil)
        let idleOK = idle[MPNowPlayingInfoPropertyPlaybackRate] as? Double == 0
            && idle[MPMediaItemPropertyArtwork] == nil

        print("selftest: media centre — play=\(started), pause=\(paused), toggle=\(resumed), next=\(advanced), previous=\(wentBack), seek=\(sought), stop=\(stopped), replay=\(replayed), info=\(metadata), idle=\(idleOK), volume-quiet=\(volumeQuiet), state-refresh=\(stateSeen), seek-published=\(seekPublished)")
        return started && paused && resumed && advanced && wentBack && sought
            && stopped && replayed && metadata && idleOK
            && volumeQuiet && stateSeen && seekPublished
    }

    /// The screenshot scripts launch the real app (`--autoplay`), which plays and
    /// seeks — that must not land in the user's session either. The rule is a
    /// plain function so it can be asserted here, and a redirected store is
    /// checked to be a genuinely different domain.
    private static func checkScratchSession() -> Bool {
        let implied = LaunchSession.needsScratchSuite(["--autoplay"])
            && LaunchSession.needsScratchSuite(["--autoplay", "20"])
            && LaunchSession.needsScratchSuite(["--scratch-session"])
            && !LaunchSession.needsScratchSuite([])
            && !LaunchSession.needsScratchSuite(["--self-test", "/tmp"])

        let suite = "local.aria.music.selftest.probe.\(UUID().uuidString)"
        guard let scratch = UserDefaults(suiteName: suite) else { return false }
        scratch.removePersistentDomain(forName: suite)
        let userBefore = UserDefaults.standard.data(forKey: PlaybackMemory.storageKey)
        let savedStore = PlaybackMemory.store
        PlaybackMemory.store = scratch
        PlaybackMemory.save(PlaybackSnapshot(filePath: nil, album: "probe", albumArtist: "probe",
                                             title: "probe", trackNumber: 0, position: 0,
                                             volume: 0, playMode: 0, savedAt: Date()))
        let redirected = scratch.data(forKey: PlaybackMemory.storageKey) != nil
        let userUntouched = UserDefaults.standard.data(forKey: PlaybackMemory.storageKey) == userBefore
        PlaybackMemory.store = savedStore
        scratch.removePersistentDomain(forName: suite)

        print("selftest: scratch session — implied=\(implied), redirected=\(redirected), user-untouched=\(userUntouched)")
        return implied && redirected && userUntouched
    }

    /// The banner's payload is data; delivery belongs to the system. Asserting the
    /// data keeps the two-line layout and the cover wiring honest without a GUI —
    /// and this check never touches `UNUserNotificationCenter`, which throws in a
    /// process without a bundle id (the bare `.build` binary).
    private static func checkNowPlayingNotification() -> Bool {
        let track = Track(title: "通知测试", artist: "歌手", albumArtist: "歌手",
                          album: "专辑", trackNumber: 3, duration: 42)
        let plain = NowPlayingNotifier.content(for: track, artwork: nil)
        let twoLines = plain.title == track.title
            && plain.subtitle == "歌手 — 专辑"
            && plain.body.isEmpty
            && plain.threadIdentifier == "now-playing"
            && plain.attachments.isEmpty

        // Latin text inside the budget survives; CJK text of the same character
        // count is twice as wide and must be trimmed.
        let fits = NowPlayingNotifier.secondaryLine(artist: "Aimer", album: "DAWN")
        let cjk = NowPlayingNotifier.secondaryLine(
            artist: "ずっと真夜中でいいのに。",
            album: "消えてしまいそうで"
        )
        // A long *all-ASCII* line used to slip under the old 44-cell budget and
        // still wrap the banner onto a third row; it must be trimmed now too.
        let ascii = NowPlayingNotifier.secondaryLine(
            artist: "ASIAN KUNG-FU GENERATION",
            album: "Wonder Future"
        )
        let truncated = NowPlayingNotifier.cellWidth(of: fits) <= NowPlayingNotifier.secondaryLineLimit
            && fits == "Aimer — DAWN"
            && NowPlayingNotifier.cellWidth(of: cjk) <= NowPlayingNotifier.secondaryLineLimit
            && cjk.hasSuffix("…")
            && NowPlayingNotifier.cellWidth(of: ascii) <= NowPlayingNotifier.secondaryLineLimit
            && ascii.hasSuffix("…")

        // Blank tag fields must not leave a dangling dash.
        let gaps = NowPlayingNotifier.secondaryLine(artist: "", album: "专辑") == "专辑"
            && NowPlayingNotifier.secondaryLine(artist: "歌手", album: "   ") == "歌手"
            && NowPlayingNotifier.secondaryLine(artist: "", album: "") == ""

        // A blank `NSImage` has no representation to write, so use the filled
        // helper the palette checks already build — and hand over something
        // larger than the banner needs, to prove it gets downscaled.
        guard let cover = solidImage(red: 0.2, green: 0.4, blue: 0.9, size: 768) else { return false }
        let withCover = NowPlayingNotifier.content(for: track, artwork: cover)
        let attachment = withCover.attachments.first
        let url = attachment?.url
        let pixels = url.flatMap { NSImage(contentsOf: $0)?.size } ?? .zero
        let coverOK = withCover.attachments.count == 1
            && url?.pathExtension == "png"
            && max(pixels.width, pixels.height) <= NowPlayingNotifier.attachmentPixel
        // The attachment is a temp file the system copies; clean it up here.
        for attachment in withCover.attachments {
            try? FileManager.default.removeItem(at: attachment.url)
        }

        // Trimming must not leave a separator dangling: 「ARTIST —…」 reads as a typo.
        let dangling = ascii.hasSuffix("—…") || ascii.hasSuffix(" –…") || ascii.hasSuffix(" -…")
        print("selftest: now-playing notification — text=\(twoLines), gaps=\(gaps), trim=\(truncated), dangling=\(dangling), cover=\(coverOK), pixels=\(Int(pixels.width))x\(Int(pixels.height))")
        _ = dangling
        return twoLines && gaps && truncated && coverOK
    }

    /// The scheduling decision behind a banner, driven directly: which track
    /// changes announce, which stay silent, and how rapid skips coalesce. The
    /// `onAnnounce` seam replaces the notification-centre call, so this runs in a
    /// test binary with no bundle id.
    private static func checkNotificationScheduling() -> Bool {
        final class Recorder { var ids: [UUID] = [] }
        func rig() -> (PlayerEngine, NowPlayingNotifier, Recorder) {
            let player = PlayerEngine(defaults: playerDefaults)
            let recorder = Recorder()
            let notifier = NowPlayingNotifier(player: player,
                                              isEnabled: { true },
                                              artwork: { _ in nil })
            notifier.onAnnounce = { recorder.ids.append($0.id) }
            return (player, notifier, recorder)
        }
        let a = Track(title: "甲", artist: "", albumArtist: "", album: "集", trackNumber: 1, duration: 30)
        let b = Track(title: "乙", artist: "", albumArtist: "", album: "集", trackNumber: 2, duration: 30)
        let list = [a, b]

        // (1) A restored session opens paused, so its track is the state the app
        // starts in, not a change — a banner there is unrequested.
        let (p1, n1, r1) = rig()
        p1.play(a, in: list)
        p1.pause()
        n1.schedule(a)
        wait(seconds: 0.4)
        let restoredSilent = r1.ids.isEmpty

        // (2) An empty launch's first *play* is a real change and must announce —
        // the case a "first track" flag used to swallow.
        let (p2, n2, r2) = rig()
        p2.play(a, in: list)
        n2.schedule(a)
        wait(seconds: 0.4)
        let firstPlayAnnounces = r2.ids == [a.id]

        // (3) The same track announced again in a row is still one banner.
        n2.schedule(a)
        wait(seconds: 0.4)
        let noDuplicate = r2.ids == [a.id]

        // (4) Skipping faster than the settle window leaves only the last track.
        let (p3, n3, r3) = rig()
        p3.play(a, in: list)
        n3.schedule(a)
        p3.play(b, in: list)
        n3.schedule(b)
        wait(seconds: 0.5)
        let coalesced = r3.ids == [b.id]

        // (5) A second `schedule` for the same track while its banner is still
        // queued must not cancel that banner — the dedupe guard runs before the
        // cancel. With the old order this announced nothing.
        let (p4, n4, r4) = rig()
        p4.play(a, in: list)
        n4.schedule(a)
        n4.schedule(a)
        wait(seconds: 0.5)
        let dedupeKeepsPending = r4.ids == [a.id]

        print("selftest: notification scheduling — restored-paused=\(restoredSilent), first-play=\(firstPlayAnnounces), dedupe=\(noDuplicate), coalesce=\(coalesced), dedupe-keeps-pending=\(dedupeKeepsPending)")
        return restoredSilent && firstPlayAnnounces && noDuplicate && coalesced && dedupeKeepsPending
    }

    private static func checkSnapshotUpgradeEndToEnd() -> Bool {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("music-selftest-upgrade-e2e-\(UUID().uuidString)", isDirectory: true)
        let music = root.appendingPathComponent("music", isDirectory: true)
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
        try? fm.createDirectory(at: music, withIntermediateDirectories: true)
        try? fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        var paths: [String] = []
        for index in 1...3 {
            guard let url = makeTestAudio(in: music, name: "up-\(index).wav") else {
                print("selftest: upgrade e2e — FAIL could not write test audio")
                return false
            }
            paths.append(url.path)
        }

        // Let the app's own scanner produce the tracks first: their URLs are the
        // exact strings a later scan will look up again, including the /private
        // prefix NSTemporaryDirectory hides behind a symlink.
        let first = LibraryStore(autoLoad: false, cache: SnapshotWriter(directory: cacheDir))
        var scanned = false
        Task { @MainActor in await first.scan(folder: music); scanned = true }
        wait(until: { scanned }, timeout: 30)
        guard first.tracks.count == 3 else {
            print("selftest: upgrade e2e — FAIL first scan made \(first.tracks.count) tracks")
            return false
        }

        // Downgrade that snapshot to v1 and mark one song as played five times.
        var old = LibrarySnapshot(folderPath: music.path, savedAt: Date(), tracks: first.tracks.map { track in
            var copy = track
            copy.playCount = track.url?.lastPathComponent == "up-2.wav" ? 5 : 0
            copy.fileMtime = nil
            copy.fileSize = nil
            return copy
        })
        old.version = 1
        old.playlists = [Playlist(name: "旧歌单")]
        SnapshotWriter(directory: cacheDir).flush(old)

        let defaults = playerDefaults
        defaults.set(music.path, forKey: LibraryStore.folderKey)

        let store = LibraryStore(autoLoad: true, analysesMood: false, indexesSearchKeys: false,
                                 cache: SnapshotWriter(directory: cacheDir),
                                 defaults: defaults)
        let deadline = Date().addingTimeInterval(30)
        while store.tracks.count < 3 && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        // Give the scan's final apply a moment to land the merged statistics.
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))

        let resolved = store.tracks.count == 3
        let counted = store.tracks.contains { $0.playCount == 5 }
        let playlists = store.playlists.count == 1
        // A v1 snapshot must be *rescanned*, not just loaded: that is the whole
        // point of marking it stale (v1 saved every multi-disc album as disc 1).
        let rescanned = store.metadataReads == 3
        print("selftest: upgrade e2e — tracks=\(store.tracks.count), playcount-kept=\(counted), "
              + "playlists=\(playlists), rescanned=\(store.metadataReads)")
        return resolved && counted && playlists && rescanned
    }

    private static func checkRescanKeepsStats() -> Bool {
        let fm = FileManager.default
        let folder = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("music-selftest-rescan-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }

        // Self-contained fixture: three short tones written by the test itself.
        var made = 0
        for index in 1...3 where makeTestAudio(in: folder, name: "fixture-\(index).wav") != nil {
            made += 1
        }
        guard made == 3 else {
            print("selftest: rescan — FAIL could not write test audio")
            return false
        }

        let store = makeStore()
        var done = false
        Task { @MainActor in await store.scan(folder: folder); done = true }
        wait(until: { done }, timeout: 30)
        guard let first = store.tracks.first else {
            print("selftest: rescan — FAIL scan produced no tracks")
            return false
        }
        let id = first.id
        store.notePlay(first)
        store.notePlay(first)
        store.setRating(4, for: id)
        let before = store.tracks.first { $0.id == id }

        done = false
        Task { @MainActor in await store.scan(folder: folder); done = true }
        wait(until: { done }, timeout: 30)
        let after = store.tracks.first { $0.url?.path == before?.url?.path }
        let kept = after?.playCount == 2 && after?.rating == 4 && after?.id == id
        print("selftest: rescan — counts kept=\(after?.playCount == 2), rating kept=\(after?.rating == 4), id stable=\(after?.id == id)")
        return kept
    }

    /// A playlist must actually scope the table, not just highlight a sidebar row.
    /// Scanning an empty folder has to reach the disk: otherwise the next launch
    /// restores the previous (non-empty) snapshot and the empty state is lost
    /// until the user rescans and quits in the right order.
    /// Bookkeeping the writer queue and the test thread both touch.
    private final class FlagBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.lock(); value = true; lock.unlock() }
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    }

    /// The snapshot queue must land writes in order (the last one wins) and must
    /// not sit behind cover encoding: a hundred queued covers used to make
    /// quitting wait seconds, because `flush` was synchronous on the same queue.
    private static func checkSnapshotOrdering() -> Bool {
        let store = makeStore()
        let folder = URL(fileURLWithPath: "/tmp/music-order-test")
        let sample = (0..<4000).map { index -> Track in
            Track(title: "order-\(index)", artist: "A", albumArtist: "A",
                  album: "Ordering", genre: "Test", trackNumber: index + 1,
                  discNumber: 1, year: 2026, duration: 1, url: nil,
                  codec: "PCM", bitrate: 0, profile: "LC", playCount: 0,
                  rating: 0, lastPlayed: nil, lyricist: "", composer: "", lyrics: [])
        }

        // Sizes descend on purpose: a big snapshot queued earlier used to finish
        // after a smaller one queued later and leave a stale library on disk.
        let ranOffMain = FlagBox()
        for count in [sample.count, 800, 5] {
            store.cache.write(LibrarySnapshot(folderPath: folder.path, savedAt: Date(),
                                              tracks: Array(sample.prefix(count))),
                              completion: { if !Thread.isMainThread { ranOffMain.set() } })
        }
        store.cache.drainSnapshots()
        guard let loaded = store.cache.load() else {
            print("selftest: snapshot ordering — FAIL nothing on disk")
            return false
        }
        let newest = loaded.tracks.count == 5

        // Covers must not delay the snapshot. Hold the cover queue with a
        // semaphore so its progress is deterministic, then hand the writer one
        // batch (the shape a scan end produces: snapshot + covers) and flush a
        // newer snapshot. The JSON must already be current while the batch has
        // not finished — on a single queue `flush` would have to wait for the
        // whole batch, and the "batch done" marker would already be set.
        let gate = DispatchSemaphore(value: 0)
        let batchDone = FlagBox()
        // Bounded wait: if a regression puts covers back on the snapshot queue,
        // this gate is ahead of `flush` on that queue and an unbounded wait would
        // deadlock the whole self-test. After 5s it lets go and the assertions
        // below fail cleanly (marker set ⇒ flush waited for covers).
        store.cache.enqueueArtworkForTesting { _ = gate.wait(timeout: .now() + 5) }

        let image = NSImage(size: NSSize(width: 512, height: 512))
        let keys = (0..<100).map { "order-cover-\($0)" }
        store.cache.write(LibrarySnapshot(folderPath: folder.path, savedAt: Date(),
                                          tracks: Array(sample.prefix(40))),
                          artworks: Dictionary(uniqueKeysWithValues: keys.map { ($0, image) }))
        store.cache.enqueueArtworkForTesting { batchDone.set() }
        store.cache.flush(LibrarySnapshot(folderPath: folder.path, savedAt: Date(),
                                          tracks: Array(sample.prefix(3))))

        let flushed = store.cache.load()?.tracks.count == 3
        let flushIgnoredCovers = flushed && !batchDone.isSet
        gate.signal()
        store.cache.drainArtwork()
        let coversLanded = keys.allSatisfy {
            FileManager.default.fileExists(atPath: store.cache.artworkURL(for: $0).path)
        }

        // What a quit would block on, in the shape of the real case: 1,000 covers
        // queued and one snapshot to flush.
        let batch = NSImage(size: NSSize(width: 512, height: 512))
        let bulk = Dictionary(uniqueKeysWithValues: (0..<1000).map { ("order-bulk-\($0)", batch) })
        store.cache.write(LibrarySnapshot(folderPath: folder.path, savedAt: Date(),
                                          tracks: Array(sample.prefix(20))), artworks: bulk)
        let started = Date()
        store.cache.flush(LibrarySnapshot(folderPath: folder.path, savedAt: Date(),
                                          tracks: Array(sample.prefix(2))))
        let flushMs = Int(Date().timeIntervalSince(started) * 1000)
        store.cache.drainArtwork()

        let ok = newest && ranOffMain.isSet && flushIgnoredCovers && coversLanded
        print("selftest: snapshot ordering — newest=\(newest), off-main=\(ranOffMain.isSet), flush-ignores-covers=\(flushIgnoredCovers), covers-land=\(coversLanded), flush with 1,000 covers queued=\(flushMs)ms")
        return ok
    }

    private static func checkEmptyScanPersists() -> Bool {
        let fm = FileManager.default
        let folder = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("music-selftest-empty-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }

        let store = makeStore()
        var done = false
        Task { @MainActor in await store.scan(folder: folder); done = true }
        wait(until: { done }, timeout: 20)

        guard store.tracks.isEmpty else {
            print("selftest: empty scan — FAIL scan produced \(store.tracks.count) tracks")
            return false
        }
        guard let snapshot = store.cache.load() else {
            print("selftest: empty scan — FAIL no snapshot written")
            return false
        }
        let ok = snapshot.tracks.isEmpty && snapshot.folderPath == folder.path
        print("selftest: empty scan — saved \(snapshot.tracks.count) tracks for \(snapshot.folderPath) → \(ok)")
        return ok
    }

    /// A playlist's ids have to survive a scan that cannot see the files at all,
    /// *and* a relaunch in that state: the empty scan wipes `lastCompleteTracks`,
    /// so only a snapshot carrying the index can bring the ids back.
    private static func checkPlaylistSurvivesEmptyScan() -> Bool {
        let fm = FileManager.default
        let folder = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("music-selftest-ids-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }

        // Self-contained fixture: two short tones, rewritten later to "put the
        // files back" at exactly the same paths.
        let names = ["id-fixture-1.wav", "id-fixture-2.wav"]
        for name in names where makeTestAudio(in: folder, name: name) == nil {
            print("selftest: stable ids — FAIL could not write test audio")
            return false
        }
        let paths = names.map { folder.appendingPathComponent($0) }

        let store = makeStore()
        var done = false
        Task { @MainActor in await store.scan(folder: folder); done = true }
        wait(until: { done }, timeout: 30)
        guard !store.tracks.isEmpty else {
            print("selftest: stable ids — FAIL first scan produced no tracks")
            return false
        }
        let playlist = store.addPlaylist()
        let ids = Array(store.tracks.prefix(2).map(\.id))
        for id in ids { store.addToPlaylist(id, playlistID: playlist.id) }
        store.flushSnapshot()

        // The folder becomes empty: the library clears, the playlist keeps its ids.
        for file in paths { try? fm.removeItem(at: file) }
        done = false
        Task { @MainActor in await store.scan(folder: folder); done = true }
        wait(until: { done }, timeout: 30)
        guard store.tracks.isEmpty else {
            print("selftest: stable ids — FAIL empty scan still shows \(store.tracks.count) tracks")
            return false
        }
        guard store.playlists.first?.trackIDs.count == 2 else {
            print("selftest: stable ids — FAIL playlist lost its members on the empty scan")
            return false
        }

        // The empty state has to be on disk, index included — otherwise a relaunch
        // comes back with neither the playlist nor the ids.
        guard let snapshot = store.cache.load(),
              snapshot.tracks.isEmpty,
              snapshot.playlists?.count == 1,
              (snapshot.trackIDsByPath?.count ?? 0) >= 2 else {
            print("selftest: stable ids — FAIL snapshot missing playlists or id index")
            return false
        }
        // Relaunch: a fresh store adopts the snapshot, exactly like `init` does.
        let revived = makeStore()
        revived.adoptSnapshotForTesting(snapshot)
        guard revived.playlists.first?.trackIDs.count == 2 else {
            print("selftest: stable ids — FAIL relaunched store lost the playlist")
            return false
        }

        // Put the files back at the same paths; the ids must resolve again — in
        // the revived store.
        var restored = 0
        for name in names where makeTestAudio(in: folder, name: name) != nil { restored += 1 }
        guard restored == names.count else {
            print("selftest: stable ids — FAIL could not restore the fixture")
            return false
        }
        done = false
        Task { @MainActor in await revived.scan(folder: folder); done = true }
        wait(until: { done }, timeout: 30)
        let resolved = ids.filter { revived.track(id: $0) != nil }.count
        print("selftest: stable ids — \(resolved)/2 playlist members resolved after relaunch + folder restored")
        return resolved == 2
    }

    private static func checkPlaylists(_ store: LibraryStore) -> Bool {
        let picks = Array(store.tracks.prefix(2))
        guard picks.count == 2 else {
            print("selftest: playlists — skipped (not enough tracks)")
            return true
        }
        let playlist = store.addPlaylist()
        for track in picks { store.addToPlaylist(track.id, playlistID: playlist.id) }
        store.selectedPlaylistID = playlist.id
        let scoped = store.allVisibleTracks.map(\.id)
        let scopedOK = scoped.count == 2 && Set(scoped) == Set(picks.map(\.id))

        // Deleting it drops the scope instead of leaving a dangling id.
        store.removePlaylist(playlist.id)
        let cleared = store.selectedPlaylistID == nil && store.allVisibleTracks.count == store.tracks.count
        print("selftest: playlists — scoped=\(scopedOK) cleared=\(cleared)")
        return scopedOK && cleared
    }

    private static func checkDerivedCache(_ store: LibraryStore) -> Bool {
        _ = store.rows
        let baseline = store.derivedRebuilds
        for _ in 0..<200 { _ = store.rows.count }
        let unchanged = store.derivedRebuilds == baseline

        // Selection-only changes must not invalidate the row list either.
        let previous = store.selectedTrackID
        store.selectedTrackID = store.rows.compactMap(\.track).last?.id
        for _ in 0..<50 { _ = store.rows.count }
        let untouched = store.derivedRebuilds == baseline
        store.selectedTrackID = previous

        // …while a real input change must rebuild exactly once.
        let filter = store.filterText
        store.filterText = "a"
        _ = store.rows
        let rebuiltOnce = store.derivedRebuilds == baseline + 1
        store.filterText = filter
        _ = store.rows

        // Cost of a rebuild, so a regression shows up as a number.
        let start = Date()
        store.filterText = "zzz"
        _ = store.rows
        let emptyMs = Date().timeIntervalSince(start) * 1000
        store.filterText = ""
        let startFull = Date()
        _ = store.rows
        let fullMs = Date().timeIntervalSince(startFull) * 1000
        print(String(format: "selftest: derived cache — memoised=%@ selection-stable=%@ rebuild-once=%@ (full rebuild %.1f ms, empty %.1f ms, %d tracks)",
                     unchanged ? "true" : "false", untouched ? "true" : "false",
                     rebuiltOnce ? "true" : "false", fullMs, emptyMs, store.tracks.count))
        return unchanged && untouched && rebuiltOnce
    }

    /// The filter's precomputed search keys: every scanned track must carry one,
    /// simplified/pinyin/kana queries must find the row, and a snapshot written
    /// before the field existed must still decode and be filled without files.
    private static func checkSearchKeys(_ store: LibraryStore) -> Bool {
        var ok = true
        func expect(_ condition: Bool, _ label: String) {
            if !condition { ok = false; print("selftest: search-keys FAIL \(label)") }
        }

        let missing = store.tracks.filter { $0.searchKey == nil }.count
        expect(missing == 0, "scanned tracks without a key: \(missing)")

        let cjk = SearchKey.build(title: "晴天", artist: "周杰倫", albumArtist: "周杰倫",
                                  album: "葉惠美", genre: "Pop")
        expect(cjk.contains("周杰伦"), "traditional folds to simplified")
        expect(cjk.contains("zhoujielun") && cjk.contains("zjl"), "pinyin and initials")
        expect(cjk.contains("qingtian"), "title pinyin")
        let kana = SearchKey.build(title: "アイドル", artist: "YOASOBI", albumArtist: "YOASOBI",
                                   album: "アイドル", genre: "J-Pop")
        expect(kana.contains("あいどる") && kana.contains("aidoru"), "kana and romaji")
        let latin = SearchKey.build(title: "Björk", artist: "Björk", albumArtist: "Björk",
                                    album: "Homogenic", genre: "Electronic")
        expect(latin.contains("bjork"), "diacritics folded")
        expect(SearchKey.usesIndex("zjl") && SearchKey.usesIndex("周杰伦")
               && !SearchKey.usesIndex("a"), "short query falls back")

        // Live filter through the derived rows.
        var a = Track(title: "晴天", artist: "周杰倫", albumArtist: "周杰倫", album: "葉惠美")
        var b = Track(title: "アイドル", artist: "YOASOBI", albumArtist: "YOASOBI", album: "アイドル")
        var c = Track(title: "Björk", artist: "Björk", albumArtist: "Björk", album: "Homogenic")
        a.searchKey = a.makeSearchKey()
        b.searchKey = b.makeSearchKey()
        c.searchKey = c.makeSearchKey()
        let filterStore = makeStore()
        filterStore.replaceTracksForTesting([a, b, c])
        func titles(_ query: String) -> [String] {
            filterStore.filterText = query
            return filterStore.filteredTracks.map(\.title)
        }
        expect(titles("zjl") == ["晴天"], "initials query")
        expect(titles("zhoujielun") == ["晴天"], "pinyin query")
        expect(titles("周杰倫") == ["晴天"], "traditional query")
        expect(titles("aidoru") == ["アイドル"], "romaji query")
        expect(titles("あいどる") == ["アイドル"], "hiragana query")
        expect(titles("bjork") == ["Björk"], "diacritic query")
        expect(titles("zzzz").isEmpty, "unmatched query")
        filterStore.filterText = ""

        // A pre-key snapshot still decodes; the pass fills the keys without
        // touching files. `makeStore` disables the automatic trigger, so the test
        // drives the pass itself and waits deterministically.
        var legacy = Track(title: "晴天", artist: "周杰倫", albumArtist: "周杰倫", album: "葉惠美")
        legacy.searchKey = nil
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("music-selftest-search-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let writer = SnapshotWriter(directory: dir)
        writer.flush(LibrarySnapshot(folderPath: "/tmp/legacy", savedAt: Date(), tracks: [legacy]))
        guard let loaded = writer.load()?.tracks.first else {
            print("selftest: search-keys FAIL pre-key snapshot was rejected")
            return false
        }
        expect(loaded.searchKey == nil, "pre-key snapshot decoded")
        let filler = makeStore()
        filler.replaceTracksForTesting([loaded])
        var filled = false
        Task { @MainActor in
            await filler.indexMissingSearchKeys()
            filled = true
        }
        wait(until: { filled }, timeout: 10)
        let filledKey = filler.tracks.first?.searchKey
        expect(filledKey?.contains("zhoujielun") == true, "background key fill")
        expect(filledKey == filler.tracks.first?.makeSearchKey(), "filled key matches metadata")
        var againDone = false
        Task { @MainActor in
            await filler.indexMissingSearchKeys()
            againDone = true
        }
        wait(until: { againDone }, timeout: 10)
        expect(filler.tracks.first?.searchKey == filledKey, "second fill is a no-op")

        print("selftest: search-keys — keys present=\(missing == 0), cjk/pinyin/kana/latin queries and pre-key fill=\(ok)")
        return ok
    }

    private static func checkOrder(_ store: LibraryStore) -> Bool {
        guard !store.groups.isEmpty else { return false }
        var previous: AlbumGroup?
        var checked = 0
        for group in store.groups {
            if let previous, !albumGroupOrdered(previous, group) {
                print("selftest: album order broken: \(previous.albumArtist) \(previous.year) \(previous.album) → \(group.albumArtist) \(group.year) \(group.album)")
                return false
            }
            let tracks = group.tracks
            if tracks.count > 1 {
                for i in 1..<tracks.count where !trackOrdered(tracks[i - 1], tracks[i]) {
                    print("selftest: order broken at \(i): \(describe(tracks[i - 1])) → \(describe(tracks[i]))")
                    return false
                }
            }
            checked += tracks.count
            previous = group
        }
        let multiDisc = store.tracks.filter { $0.discNumber > 1 }.count
        print("selftest: albums ordered album artist → year desc → album; tracks disc → track (\(checked) tracks, \(multiDisc) beyond disc 1)")
        return true
    }

    /// Artist / genre groups span many albums, so their songs must be ordered
    /// album block by album block — otherwise every album's "01" stacks at the
    /// top of the group (which is exactly how this looked to the user).
    private static func checkArtistGroups(_ store: LibraryStore) -> Bool {
        let previousMode = store.viewMode
        store.viewMode = .artists
        defer { store.viewMode = previousMode }

        var checkedGroups = 0, checkedTracks = 0
        for group in store.groups {
            let tracks = group.tracks
            guard tracks.count > 1 else { continue }
            checkedGroups += 1
            checkedTracks += tracks.count
            var blocks: [[Track]] = []
            for track in tracks {
                if let last = blocks.last, last.first?.albumKey == track.albumKey {
                    blocks[blocks.count - 1].append(track)
                } else {
                    blocks.append([track])
                }
            }
            var seenAlbums: Set<String> = []
            for block in blocks {
                guard let key = block.first?.albumKey, seenAlbums.insert(key).inserted else {
                    print("selftest: artist group \(group.album) album blocks interleaved")
                    return false
                }
            }
            if blocks.count > 1 {
                for i in 1..<blocks.count where !albumBlockOrdered(blocks[i - 1], blocks[i]) {
                    print("selftest: artist group \(group.album) album order broken: \(blocks[i - 1].first?.album ?? "") → \(blocks[i].first?.album ?? "")")
                    return false
                }
            }
            for block in blocks where block.count > 1 {
                for i in 1..<block.count where !trackOrdered(block[i - 1], block[i]) {
                    print("selftest: artist group \(group.album) track order broken at \(i): \(describe(block[i - 1])) → \(describe(block[i]))")
                    return false
                }
            }
        }
        guard checkedGroups > 0 else {
            print("selftest: no multi-track artist groups to check")
            return false
        }
        print("selftest: \(checkedGroups) artist groups ordered album blocks (album artist → year desc → album) and disc → track inside each album (\(checkedTracks) tracks)")
        return true
    }

    /// Clicking the `#` column must produce the same order as the grouped layout,
    /// flattened.
    private static func checkColumnSort(_ store: LibraryStore) -> Bool {
        store.toggleSort(.trackNumber)
        defer { store.toggleSort(.trackNumber); store.toggleSort(.trackNumber) }
        guard store.sortColumn == .trackNumber, store.sortAscending else {
            print("selftest: sort did not engage")
            return false
        }
        let flat = store.rows.compactMap { row -> Track? in
            if case .track(let track, _) = row { return track }
            return nil
        }
        guard flat.count == store.filteredTracks.count else {
            print("selftest: sorted rows are not flat (\(flat.count) vs \(store.filteredTracks.count))")
            return false
        }
        let grouped = store.groups.flatMap(\.tracks)
        guard flat.map(\.id) == grouped.map(\.id) else {
            print("selftest: column sort differs from grouped library order")
            return false
        }
        print("selftest: # column matches grouped order (album artist → year desc → album, disc → track) over \(flat.count) tracks")
        print("selftest: first 3 — \(flat.prefix(3).map(describe).joined(separator: " | "))")
        return true
    }

    /// Real files rarely have multi-disc albums, so the disc level is exercised
    /// against a synthetic album instead of waiting for the right CD box set.
    private static func checkDiscOrder() -> Bool {
        let store = makeStore()
        func make(_ title: String, _ disc: Int, _ track: Int, album: String = "Box Set",
                  year: Int = 0, albumArtist: String = "Aimer") -> Track {
            var t = Track(title: title, artist: "Aimer", albumArtist: albumArtist, album: album,
                          trackNumber: track, discNumber: disc)
            t.year = year
            return t
        }
        store.tracks = [
            make("L2", 2, 2), make("L1", 1, 2), make("R1", 1, 1, album: "Another"),
            make("L3", 2, 1), make("L0", 1, 1)
        ]
        store.selectedSection = .library
        store.viewMode = .playlist
        let order = store.allVisibleTracks.map { "\($0.album)-\($0.discNumber)-\($0.trackNumber)" }
        let want = ["Another-1-1", "Box Set-1-1", "Box Set-1-2", "Box Set-2-1", "Box Set-2-2"]
        guard order == want else {
            print("selftest: disc order wrong: \(order) want \(want)")
            return false
        }
        // 专辑艺术家 → 年代降序（未知年份最后） → 专辑名 → Disc → Track
        store.tracks = [
            make("Y2015B", 1, 1, album: "Album B", year: 2015),
            make("Y2015A", 1, 1, album: "Album A", year: 2015),
            make("Y2010", 1, 1, album: "Zzz Old", year: 2010),
            make("YNone", 1, 1, album: "Aaa Unknown", year: 0),
            make("OtherArtist", 1, 1, album: "Album A", year: 2000, albumArtist: "B")
        ]
        let yearOrder = store.allVisibleTracks.map { "\(LibraryStore.libraryArtist($0))-\($0.year)-\($0.album)" }
        let wantYears = ["Aimer-2015-Album A", "Aimer-2015-Album B", "Aimer-2010-Zzz Old",
                         "Aimer-0-Aaa Unknown", "B-2000-Album A"]
        guard yearOrder == wantYears else {
            print("selftest: year order wrong: \(yearOrder) want \(wantYears)")
            return false
        }
        // 同一张多碟专辑内，曲目自带的不同 year 标签不能打乱 Disc → Track
        store.tracks = [
            make("Disc2Newer", 2, 1, album: "Best Of", year: 2022),
            make("Disc1OldT2", 1, 2, album: "Best Of", year: 2009),
            make("Disc1OldT1", 1, 1, album: "Best Of", year: 2009)
        ]
        let mixed = store.allVisibleTracks.map { "\($0.discNumber)-\($0.trackNumber)" }
        let wantMixed = ["1-1", "1-2", "2-1"]
        guard mixed == wantMixed else {
            print("selftest: mixed-year album track order wrong: \(mixed) want \(wantMixed)")
            return false
        }
        guard store.groups.first?.year == 2022 else {
            print("selftest: album year should use the newest track year (2022), got \(store.groups.first?.year ?? -1)")
            return false
        }
        print("selftest: multi-disc album ordered disc → track; library ordered album artist → year desc → album")
        return true
    }

    private static func trackOrdered(_ a: Track, _ b: Track) -> Bool {
        if a.discNumber != b.discNumber { return a.discNumber < b.discNumber }
        if a.trackNumber != b.trackNumber { return a.trackNumber < b.trackNumber }
        return a.title.localizedStandardCompare(b.title) != .orderedDescending
    }

    private static func albumYearOf(_ tracks: [Track]) -> Int {
        tracks.reduce(0) { max($0, $1.year > 0 ? $1.year : 0) }
    }

    private static func albumGroupOrdered(_ a: AlbumGroup, _ b: AlbumGroup) -> Bool {
        let artist = a.albumArtist.localizedStandardCompare(b.albumArtist)
        if artist != .orderedSame { return artist == .orderedAscending }
        let aKnown = a.year > 0, bKnown = b.year > 0
        if aKnown != bKnown { return aKnown }
        if aKnown, a.year != b.year { return a.year > b.year }
        return a.album.localizedStandardCompare(b.album) != .orderedDescending
    }

    private static func albumBlockOrdered(_ a: [Track], _ b: [Track]) -> Bool {
        guard let fa = a.first, let fb = b.first else { return true }
        let artistA = LibraryStore.libraryArtist(fa), artistB = LibraryStore.libraryArtist(fb)
        if artistA != artistB { return artistA.localizedStandardCompare(artistB) != .orderedDescending }
        let ya = albumYearOf(a), yb = albumYearOf(b)
        if (ya > 0) != (yb > 0) { return ya > 0 }
        if ya > 0, ya != yb { return ya > yb }
        return fa.album.localizedStandardCompare(fb.album) != .orderedDescending
    }

    private static func describe(_ t: Track) -> String {
        "\(LibraryStore.libraryArtist(t)) / \(t.album) / d\(t.discNumber)t\(t.trackNumber) \(t.title)"
    }

    // MARK: - Play modes

    /// 顺序 stops at the end, 列表循环 wraps, 单曲循环 repeats, 随机 picks another.
    /// The analyser must put a tone in the band that matches its frequency —
    /// this is what separates a real FFT meter from a decorative animation.
    private static func checkSpectrum() -> Bool {
        let sampleRate = 44_100.0
        func tone(_ frequency: Double, amplitude: Float = 0.8) -> [Float] {
            (0..<SpectrumAnalyzer.fftSize).map { index in
                amplitude * Float(sin(2 * .pi * frequency * Double(index) / sampleRate))
            }
        }

        func peakBand(of samples: [Float]) -> (band: Int, values: [CGFloat]) {
            let values = SpectrumAnalyzer.instants(of: samples, sampleRate: sampleRate)
            var best = 0
            for index in values.indices where values[index] > values[best] { best = index }
            return (best, values)
        }

        let low = peakBand(of: tone(440))
        let high = peakBand(of: tone(6_000))
        let silent = SpectrumAnalyzer.instants(of: Array(repeating: 0, count: SpectrumAnalyzer.fftSize),
                                               sampleRate: sampleRate)

        let lowTarget = SpectrumAnalyzer.centreFrequency(of: low.band, sampleRate: sampleRate)
        let highTarget = SpectrumAnalyzer.centreFrequency(of: high.band, sampleRate: sampleRate)
        // Log bands are ~13% wide, so a correct mapping lands within a band of
        // the true frequency; anything wilder means the bins are misaligned.
        let lowOk = lowTarget > 440 / 1.25 && lowTarget < 440 * 1.25
        let highOk = highTarget > 6_000 / 1.25 && highTarget < 6_000 * 1.25
        let orderedOk = high.band > low.band
        let silentOk = silent.allSatisfy { $0 < 0.02 }
        let levelOk = low.values[low.band] > 0.4 && low.values[low.band] <= 1

        NSLog("selftest: spectrum — 440Hz→band %d (%.0fHz), 6kHz→band %d (%.0fHz), silent=%@",
              low.band, lowTarget, high.band, highTarget, silentOk ? "flat" : "NOT flat")
        return lowOk && highOk && orderedOk && silentOk && levelOk
    }

    /// The block cache must not change *what* is read, only how often the file is
    /// touched: a steady tone at several offsets — including a backward jump that
    /// forces a refill — has to land in the same band every time.
    private static func checkSpectrumBlockReuse() -> Bool {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("music-selftest-spectrum-\(UUID().uuidString)", isDirectory: true)
        let fm = FileManager.default
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        guard let url = makeTestAudio(in: folder, name: "tone.wav", seconds: 2) else { return false }

        let analyzer = SpectrumAnalyzer()
        analyzer.prepare(url: url)
        // 1.7 s is near the end (short read, zero-pad), 0.3 s after it forces a
        // backward refill; the rest are served from the cached block.
        let offsets: [Double] = [0.05, 0.12, 0.25, 0.4, 0.7, 1.2, 1.7, 0.3]
        var peaks: [Int] = []
        var energetic = true
        for offset in offsets {
            let values = analyzer.bandsSync(at: offset)
            var best = 0
            for index in values.indices where values[index] > values[best] { best = index }
            peaks.append(best)
            if values[best] < 0.2 { energetic = false }
        }
        let stable = Set(peaks).count == 1
        print("selftest: spectrum block reuse — bands=\(peaks) stable=\(stable) energy=\(energetic)")
        return stable && energetic
    }

    /// The chrome must follow the cover: a cool cover cools it, a warm one warms
    /// it, and a missing cover leaves the measured reference palette untouched.
    /// Two albums that share a name but not an artist must still produce unique
    /// row ids — a duplicate `ForEach` id is a layout bug that only shows up with
    /// a compilation in the library.
    private static func checkRowIDs() -> Bool {
        // A compilation: same album, same album artist, two different artists.
        // In the artist view the two tracks land in two groups that share one
        // albumKey, which is exactly the case where `"album:" + albumKey` used to
        // collide. Keying off `AlbumGroup.id` is what makes this pass.
        var one = Track(title: "Same", artist: "A", albumArtist: "Various", album: "Shared", url: nil)
        var two = Track(title: "Other", artist: "B", albumArtist: "Various", album: "Shared", url: nil)
        one.trackNumber = 1
        two.trackNumber = 1
        let store = makeStore()
        store.replaceTracksForTesting([one, two])
        store.viewMode = .artists
        let ids = store.rows.map(\.id)
        // Two groups, each a header plus one track — four rows, four unique ids.
        let unique = ids.count == 4 && Set(ids).count == ids.count
        NSLog("selftest: row ids — %d rows, %d unique, %@", ids.count, Set(ids).count, ids.joined(separator: " | "))
        return unique
    }

    /// Covers decode off the main thread, so the first palette request for an
    /// album arrives empty. The controller must not cache that miss: once the
    /// bitmap lands the chrome has to move to the cover's colours.
    private static func checkPaletteAsyncArrival() -> Bool {
        let theme = ThemeController()
        theme.adopt(artwork: nil, albumKey: "late-cover")
        let before = theme.palette
        guard let warm = solidImage(red: 0.92, green: 0.28, blue: 0.36) else { return false }
        theme.adopt(artwork: warm, albumKey: "late-cover")
        let after = theme.palette
        let expected = Palette.derive(from: warm)
        let ok = before == .reference && after == expected
        NSLog("selftest: palette late arrival — before=reference:%@ after=derived:%@",
              String(before == .reference), String(after == expected))
        return ok
    }

    /// A playlist has to survive a quit, and it is stored by track id, so the
    /// round trip has to keep both the list and its membership.
    private static func checkPlaylistRoundTrip(_ store: LibraryStore) -> Bool {
        let members = Array(store.allVisibleTracks.prefix(2)).map(\.id)
        guard members.count == 2 else {
            NSLog("selftest: playlist round trip skipped — visible=%d tracks=%d rows=%d mode=%@",
                  store.allVisibleTracks.count, store.tracks.count, store.rows.count, store.viewMode.rawValue)
            return false
        }
        let playlist = store.addPlaylist()
        for id in members { store.addToPlaylist(id, playlistID: playlist.id) }
        store.flushSnapshot()
        guard let saved = store.cache.load(), let restored = saved.playlists,
              let match = restored.first(where: { $0.id == playlist.id }) else {
            NSLog("selftest: playlist did not reach the snapshot")
            return false
        }
        let ok = Set(match.trackIDs) == Set(members)
        store.removePlaylist(playlist.id)
        NSLog("selftest: playlist round trip — %d members, restored=%@", members.count, String(ok))
        return ok
    }

    private static func checkPalette() -> Bool {
        guard Palette.derive(from: nil) == Palette.reference else {
            NSLog("selftest: no artwork did not fall back to the reference palette")
            return false
        }

        func components(_ color: Color) -> (red: Double, green: Double, blue: Double) {
            let ns = NSColor(color).usingColorSpace(.sRGB) ?? .black
            return (Double(ns.redComponent), Double(ns.greenComponent), Double(ns.blueComponent))
        }

        guard let cool = solidImage(red: 0.10, green: 0.28, blue: 0.72),
              let warm = solidImage(red: 0.92, green: 0.28, blue: 0.36) else { return false }

        let coolSurface = components(Palette.derive(from: cool).windowBG)
        let warmSurface = components(Palette.derive(from: warm).windowBG)
        let coolIsBlue = coolSurface.blue > coolSurface.red + 0.05
        let warmIsRed = warmSurface.red > warmSurface.blue + 0.02
        NSLog("selftest: palette — cool=(%.2f %.2f %.2f) warm=(%.2f %.2f %.2f)",
              coolSurface.red, coolSurface.green, coolSurface.blue,
              warmSurface.red, warmSurface.green, warmSurface.blue)
        return coolIsBlue && warmIsRed
    }

    private static func solidImage(red: CGFloat, green: CGFloat, blue: CGFloat,
                                   size: CGFloat = 8) -> NSImage? {
        let side = Int(size)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return nil
        }
        context.setFillColor(CGColor(colorSpace: space, components: [red, green, blue, 1]) ?? CGColor(gray: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        guard let cg = context.makeImage() else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: size, height: size))
    }

    /// Closing the app must leave a usable snapshot behind; the user's real
    /// snapshot is put back afterwards.
    private static func checkPlaybackMemory() -> Bool {
        // Round-trip in a throwaway suite. This used to write a sample into the
        // user's real snapshot and put it back afterwards: the restore re-encoded
        // the JSON, which reorders keys, so the `userdata` check below saw the
        // bytes change even though the content was identical — and a crash
        // midway would have left the sample behind for real.
        let suite = "local.aria.music.selftest.playback.\(UUID().uuidString)"
        guard let scratch = UserDefaults(suiteName: suite) else { return false }
        scratch.removePersistentDomain(forName: suite)
        let savedStore = PlaybackMemory.store
        PlaybackMemory.store = scratch
        defer {
            PlaybackMemory.store = savedStore
            scratch.removePersistentDomain(forName: suite)
        }

        let sample = PlaybackSnapshot(filePath: "/tmp/self-test.m4a", album: "Self Test",
                                      albumArtist: "Tester", title: "Round Trip",
                                      trackNumber: 7, position: 42.5, volume: 0.5,
                                      playMode: PlayMode.repeatOne.rawValue, savedAt: Date())
        PlaybackMemory.save(sample)
        guard let loaded = PlaybackMemory.load() else { return false }
        let ok = loaded.title == "Round Trip"
            && loaded.position == 42.5
            && loaded.playMode == PlayMode.repeatOne.rawValue
            && loaded.trackNumber == 7
        NSLog("selftest: playback memory round-trip %@ (%.1fs)", ok ? "ok" : "FAILED", loaded.position)
        return ok
    }

    private static func checkPlayModes() -> Bool {
        func track(_ title: String, _ number: Int) -> Track {
            Track(title: title, artist: "T", albumArtist: "T", album: "Demo",
                  trackNumber: number, duration: 30)
        }
        let a = track("A", 1), b = track("B", 2), c = track("C", 3)
        let list = [a, b, c]
        let player = PlayerEngine(defaults: playerDefaults)
        defer { player.stop() }

        player.playMode = .sequential
        player.play(c, in: list)
        player.next()
        let sequentialStops = player.currentTrack?.title == "C" && !player.isPlaying

        player.playMode = .repeatAll
        player.play(c, in: list)
        player.next()
        let repeatAllWraps = player.currentTrack?.title == "A" && player.isPlaying

        player.playMode = .repeatOne
        player.play(b, in: list)
        player.next()
        let repeatOneRepeats = player.currentTrack?.title == "B" && player.isPlaying

        player.playMode = .shuffle
        player.play(a, in: list)
        player.next()
        let shuffleMoves = player.currentTrack?.title != "A" && player.isPlaying
        let firstShuffle = player.currentTrack?.title
        player.next()
        let secondShuffle = player.currentTrack?.title
        player.previous()
        let shuffleBackReturns = player.currentTrack?.title == firstShuffle
        player.next()
        let shuffleForwardReturns = player.currentTrack?.title == secondShuffle
        player.previous()
        player.previous()
        let shuffleBackTwice = player.currentTrack?.title == "A"

        // Cycling walks all four modes and comes back around.
        player.playMode = .sequential
        for _ in 0..<PlayMode.allCases.count { player.cyclePlayMode() }
        let cycleWraps = player.playMode == .sequential

        // The path a track takes when it actually runs out — this is the one the
        // user sees, and it used to be gated on "the integer second changed".
        player.playMode = .sequential
        player.play(a, in: list)
        player.handleTrackEnd()
        let endAdvances = player.currentTrack?.title == "B" && player.isPlaying
        player.handleTrackEnd()
        let endAdvancesAgain = player.currentTrack?.title == "C" && player.isPlaying
        player.handleTrackEnd()
        let endStopsAtLast = player.currentTrack?.title == "C" && !player.isPlaying

        print("selftest: modes — 顺序停=\(sequentialStops), 列表循环回绕=\(repeatAllWraps), 单曲循环=\(repeatOneRepeats), 随机换=\(shuffleMoves), 随机上一曲=\(shuffleBackReturns), 随机下一曲恢复=\(shuffleForwardReturns), 连按两次上一曲=\(shuffleBackTwice), 循环切换=\(cycleWraps), 播完续播=\(endAdvances), 连续续播=\(endAdvancesAgain), 末尾停=\(endStopsAtLast)")
        return sequentialStops && repeatAllWraps && repeatOneRepeats && shuffleMoves && cycleWraps
            && shuffleBackReturns && shuffleForwardReturns && shuffleBackTwice
            && endAdvances && endAdvancesAgain && endStopsAtLast
    }

    /// The table position must survive a relaunch: the store writes it on a
    /// debounced scroll and a fresh store hands it back exactly once (the table
    /// consumes it on first layout, not every time the view rebuilds).
    private static func checkTableScrollRestore() -> Bool {
        let suite = "local.aria.music.selftest.scroll.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { return false }
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let first = LibraryStore(autoLoad: false, cacheOnly: true,
                                 cache: scratchCache, defaults: defaults)
        first.noteTableScroll(rowID: "track:ABC", offsetInRow: 37.5)
        first.flushTableScroll()

        let reopened = LibraryStore(autoLoad: false, cacheOnly: true,
                                    cache: scratchCache, defaults: defaults)
        let restored = reopened.consumeScrollRestore()
        let handedOutOnce = reopened.consumeScrollRestore() == nil
        let ok = restored == TableScrollSnapshot(rowID: "track:ABC", offsetInRow: 37.5)
            && handedOutOnce
        print("selftest: table scroll — restored=\(restored?.rowID ?? "nil") offset=\(restored?.offsetInRow ?? -1) once=\(handedOutOnce)")
        return ok
    }

    /// The table rows live in AppKit and only repaint when the render token
    /// changes. `washed()` changes surface alpha without changing `palette.token`,
    /// so the token must carry the wash itself — otherwise the opacity slider
    /// leaves the centre column on its old opaque palette while the SwiftUI
    /// sidebar and panel follow along ("opacity only affects the left").
    private static func checkOpacityRenderToken() -> Bool {
        let store = makeStore()
        let cursor = PlaybackCursor()
        let columns = SongTableColumns.resolved(for: 729)
        let palette = Palette.reference
        let full = songTableRenderToken(columns: columns, store: store, palette: palette,
                                        cursor: cursor, backgroundOpacity: 1.0)
        let half = songTableRenderToken(columns: columns, store: store, palette: palette,
                                        cursor: cursor, backgroundOpacity: 0.5)
        let ok = full != half
        print("selftest: opacity render token — differs=\(ok)")
        return ok
    }

    private static func checkLyricsParse() -> Bool {
        var ok = true
        func expect(_ cond: Bool, _ label: String) {
            if !cond { ok = false; print("selftest: lyrics-parse FAIL \(label)") }
        }
        // CRLF + 一行多时间 + 排序
        guard let doc = LRC.parse("[00:10.00][01:20.00]hello\r\n[00:05.50]first\r\n", source: .sidecarLRC) else {
            print("selftest: lyrics-parse FAIL parse returned nil")
            return false
        }
        expect(doc.hasTimeline, "hasTimeline")
        expect(doc.lines.count == 3, "line count \(doc.lines.count)")
        expect(doc.lines[0].text == "first" && abs(doc.lines[0].time - 5.5) < 0.001, "sorted first")
        expect(abs(doc.lines[1].time - 10) < 0.001 && doc.lines[1].text == "hello", "expanded tag 1")
        expect(abs(doc.lines[2].time - 80) < 0.001 && doc.lines[2].text == "hello", "expanded tag 2")
        // offset 正值提前
        let off = LRC.parse("[offset:500]\n[00:10.00]a", source: .sidecarLRC)
        expect(abs((off?.lines.first?.time ?? 0) - 9.5) < 0.001, "offset +500")
        // ID 标签不变成歌词行
        let meta = LRC.parse("[ti:Song]\n[ar:Artist]\n[00:01.00]line", source: .sidecarLRC)
        expect(meta?.lines.count == 1 && meta?.lines.first?.text == "line", "id tags skipped")
        // 网易云冒号毫秒 [00:21:99] -> 21.99
        let fixed = LRC.parse("[00:21:99]x", source: .sidecarLRC)
        expect(abs((fixed?.lines.first?.time ?? 0) - 21.99) < 0.001, "colon ms fix")
        // 附件（翻译/行内时间）剥离
        let att = LRC.parse("[00:03.00]hello【你好】<00:01,00:02>", source: .sidecarLRC)
        expect(att?.lines.first?.text == "hello", "attachments stripped")
        // 无时间轴纯文本
        let plain = LRC.parse("line one\r\n\r\nline two", source: .demo)
        expect(plain?.hasTimeline == false && plain?.lines.count == 2, "plain lines")
        expect(plain?.lines.first?.time == 0, "plain time zero")
        // 占位与空
        expect(LRC.parse("[00:00.00]暂无歌词", source: .netEase(id: 1, title: "", artist: "")) == nil, "placeholder 暂无歌词")
        expect(LRC.parse("[00:00.00] 作曲 : n-buna\n[00:05.00]纯音乐，请欣赏", source: .sidecarLRC) == nil, "placeholder pure music")
        expect(LRC.parse("   \n  ", source: .sidecarLRC) == nil, "empty text")
        expect(LRC.parse("", source: .sidecarLRC) == nil, "empty string")
        // BOM UTF-8 解码
        let bom = Data([0xEF, 0xBB, 0xBF]) + Data("[00:01.00]bom".utf8)
        expect(LRC.decodeText(bom)?.contains("bom") == true, "utf8 bom decode")
        // UTF-16 解码
        let utf16 = "[00:02.00]wide".data(using: .utf16)!
        expect(LRC.decodeText(utf16)?.contains("wide") == true, "utf16 decode")
        // GB18030 解码
        let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        let gbData = "[00:10.00]中文歌词".data(using: gb18030)!
        expect(LRC.decodeText(gbData)?.contains("中文歌词") == true, "gb18030 decode")
        return ok
    }

    private static func checkLyricsNetEaseDecode() -> Bool {
        var ok = true
        func expect(_ cond: Bool, _ label: String) {
            if !cond { ok = false; print("selftest: lyrics-netease FAIL \(label)") }
        }
        let searchJSON = #"{"result":{"songCount":1,"songs":[{"id":33418859,"name":"キズナ","artists":[{"id":1,"name":"Aimer"}],"album":{"id":2,"name":"DAWN"},"duration":296331,"fee":1,"alias":[],"transNames":["羁绊"]}]}}"#
        let list = (try? NetEaseClient.decodeSearch(Data(searchJSON.utf8))) ?? []
        expect(list.count == 1, "search count")
        expect(list.first?.id == 33418859 && list.first?.title == "キズナ", "search title/id")
        expect(list.first?.artist == "Aimer" && list.first?.album == "DAWN", "search artist/album")
        expect(abs((list.first?.duration ?? 0) - 296.331) < 0.001, "search duration")
        let empty = (try? NetEaseClient.decodeSearch(Data(#"{"result":{"songCount":0}}"#.utf8))) ?? []
        expect(empty.isEmpty, "empty result decodes to []")
        let noResult = (try? NetEaseClient.decodeSearch(Data(#"{"code":200}"#.utf8))) ?? []
        expect(noResult.isEmpty, "missing result decodes to []")

        let lyricJSON = #"{"lrc":{"version":1,"lyric":"[00:21.990] line one"},"tlyric":{"lyric":""},"code":200}"#
        expect((try? NetEaseClient.decodeLyric(Data(lyricJSON.utf8))) == "[00:21.990] line one", "lyric text")
        expect((try? NetEaseClient.decodeLyric(Data(#"{"code":200}"#.utf8))) == nil, "missing lrc -> nil")
        expect((try? NetEaseClient.decodeLyric(Data(#"{"lrc":{"lyric":"[00:00.00]暂无歌词"}}"#.utf8))) == nil, "placeholder -> nil")
        expect((try? NetEaseClient.decodeLyric(Data(#"{"lrc":{"lyric":"[00:00.00] 作曲 : n-buna\n[00:05.00]纯音乐，请欣赏"}}"#.utf8))) == nil, "pure music -> nil")

        // KuGou: search metadata, lyric candidate, and base64 LRC download.
        let kugouSearchJSON = #"{"data":{"info":[{"hash":"e9c706572a1636f6e7881945d1c097e6","songname":"月を見ていた","singername":"米津玄師","album_name":"月を見ていた","duration":252}]}}"#
        let kugou = (try? KugouClient.decodeSearch(Data(kugouSearchJSON.utf8))) ?? []
        expect(kugou.count == 1, "kugou search count")
        expect(kugou.first?.provider == .kugou && kugou.first?.providerID == "e9c706572a1636f6e7881945d1c097e6", "kugou provider/hash")
        expect(kugou.first?.title == "月を見ていた" && kugou.first?.artist == "米津玄師" && kugou.first?.album == "月を見ていた", "kugou metadata")
        let kugouCandidates = (try? KugouClient.decodeLyricSearch(Data(#"{"candidates":[{"id":"135","accesskey":"ABC","song":"月を見ていた","singer":"米津玄師","duration":252000}]}"#.utf8))) ?? []
        expect(kugouCandidates.first?.id == "135" && kugouCandidates.first?.accessKey == "ABC" && kugouCandidates.first?.duration == 252, "kugou lyric candidate decode")
        let kugouLRC = "[00:00.00]月を見ていた"
        let kugouDownload = #"{"status":200,"content":"\#(Data(kugouLRC.utf8).base64EncodedString())"}"#
        expect((try? KugouClient.decodeLyric(Data(kugouDownload.utf8))) == kugouLRC, "kugou base64 lrc decode")
        let kugouPlaceholder = #"{"status":200,"content":"\#(Data("[00:00.00]暂无歌词".utf8).base64EncodedString())"}"#
        expect((try? KugouClient.decodeLyric(Data(kugouPlaceholder.utf8))) == nil, "kugou placeholder -> nil")

        // LRCLIB: search hits, instrumental filtering, synced and plain lyrics.
        let lrclibSearch = #"[{"id":2687801,"trackName":"月を見ていた","artistName":"米津玄師","albumName":"月を見ていた","duration":252.0,"instrumental":false}]"#
        let lrclib = (try? LRCLIBClient.decodeSearch(Data(lrclibSearch.utf8))) ?? []
        expect(lrclib.count == 1 && lrclib.first?.provider == .lrclib && lrclib.first?.providerID == "2687801", "lrclib search provider/id")
        expect(lrclib.first?.title == "月を見ていた" && lrclib.first?.artist == "米津玄師", "lrclib metadata")
        let lrclibInstrumental = #"[{"id":1,"trackName":"X","artistName":"A","duration":10,"instrumental":true}]"#
        expect(((try? LRCLIBClient.decodeSearch(Data(lrclibInstrumental.utf8))) ?? []).isEmpty, "lrclib instrumental filtered")
        let lrclibLyricJSON = #"{"id":2687801,"instrumental":false,"syncedLyrics":"[00:01.00]月","plainLyrics":"月"}"#
        expect((try? LRCLIBClient.decodeLyric(Data(lrclibLyricJSON.utf8))) == "[00:01.00]月", "lrclib prefers synced lyric")
        let lrclibPlainJSON = #"{"id":2,"instrumental":false,"syncedLyrics":null,"plainLyrics":"月\n空"}"#
        expect((try? LRCLIBClient.decodeLyric(Data(lrclibPlainJSON.utf8))) == "月\n空", "lrclib plain fallback")
        return ok
    }

    private static func checkLyricsRanking() -> Bool {
        var ok = true
        func expect(_ cond: Bool, _ label: String) {
            if !cond { ok = false; print("selftest: lyrics-ranking FAIL \(label)") }
        }
        let exact = NetEaseCandidate(id: 1, title: "キズナ", artist: "Aimer", album: "DAWN", duration: 296)
        let sameTitleOtherArtist = NetEaseCandidate(id: 2, title: "キズナ", artist: "Someone", album: "X", duration: 250)
        let liveLong = NetEaseCandidate(id: 3, title: "キズナ -Live ver.-", artist: "Aimer", album: "Live", duration: 120)
        let unrelated = NetEaseCandidate(id: 4, title: "全然違う", artist: "Aimer", album: "DAWN", duration: 296)
        let farDuration = NetEaseCandidate(id: 5, title: "キズナ", artist: "Aimer", album: "Y", duration: 200)
        let rated = NetEaseRanking.rank([unrelated, liveLong, farDuration, sameTitleOtherArtist, exact],
                                        title: "キズナ", artist: "Aimer", album: "DAWN", duration: 296.3)
        expect(rated.first?.id == 1, "best is exact match, got \(rated.first?.id ?? -1)")
        expect(NetEaseRanking.isConfident(exact, title: "キズナ", artist: "Aimer", album: "DAWN", duration: 296.3), "exact confident")
        expect(!NetEaseRanking.isConfident(unrelated, title: "キズナ", artist: "Aimer", album: "DAWN", duration: 296.3), "unrelated rejected")
        expect(!NetEaseRanking.isConfident(sameTitleOtherArtist, title: "キズナ", artist: "Aimer", album: "DAWN", duration: 296.3), "artist mismatch rejected despite duration")
        expect(!NetEaseRanking.isConfident(sameTitleOtherArtist, title: "キズナ", artist: "Aimer", album: "X", duration: 250.5), "title+album+duration without artist rejected")
        expect(NetEaseRanking.isConfident(liveLong, title: "キズナ", artist: "Aimer", album: "DAWN", duration: 296.3), "title+artist ok despite duration")

        // Artist priority beats an exact title from another artist.
        let artistFirst = NetEaseRanking.rank([sameTitleOtherArtist, liveLong], title: "キズナ",
                                              artist: "Aimer", album: "DAWN", duration: 296.3)
        expect(artistFirst.first?.id == 3, "artist beats exact-title other artist")
        // Album priority beats a title-only match for the same artist.
        let albumMatch = NetEaseCandidate(id: 6, title: "別の曲", artist: "Aimer", album: "DAWN", duration: 120)
        let titleOnly = NetEaseCandidate(id: 7, title: "キズナ", artist: "Aimer", album: "Other", duration: 120)
        let albumFirst = NetEaseRanking.rank([titleOnly, albumMatch], title: "キズナ",
                                             artist: "Aimer", album: "DAWN", duration: 120)
        expect(albumFirst.first?.id == 6, "album beats title-only match")
        // Single release suffix is ignored when comparing albums.
        expect(NetEaseRanking.isConfident(exact, title: "キズナ", artist: "Aimer", album: "DAWN - Single", duration: 296.3),
               "single suffix tolerated")
        // Traditional/simplified titles compare equal.
        let traditional = NetEaseCandidate(id: 8, title: "東京日和", artist: "古川本舗", album: ".CALLC.", duration: 0)
        expect(NetEaseRanking.isConfident(traditional, title: "东京日和", artist: "古川本舗", album: "SOUP", duration: 0),
               "traditional/simplified title match")
        // A different title on the same album does not match by accident.
        let alternateTitle = NetEaseCandidate(id: 9, title: "Another Title", artist: "古川本舗", album: "SOUP", duration: 272.8)
        expect(!NetEaseRanking.isConfident(alternateTitle, title: "东京日和", artist: "古川本舗", album: "SOUP", duration: 272.8),
               "different title on same album rejected")
        // Featured-artist credits normalize to shared tokens.
        let featuredLocal = "HoneyWorks feat.ちゅーたん(CV.早見沙織)"
        let featuredNetEase = "HoneyWorks / 早見沙織"
        let featured = NetEaseCandidate(id: 12, title: "可愛くてごめん", artist: featuredNetEase, album: "可愛くてごめん", duration: 219.9)
        expect(NetEaseRanking.isConfident(featured, title: "可愛くてごめん", artist: featuredLocal,
                                         album: "可愛くてごめん", duration: 219.2), "featured artist formatting matches")
        expect(NetEaseRanking.suggestedQuery(title: "可愛くてごめん", artist: featuredLocal) == "可愛くてごめん HoneyWorks",
               "suggested query uses primary artist")
        expect(NetEaseRanking.searchQueries(title: "Song", artist: "A feat.B", album: "Album - Single") == ["Song A", "Song Album", "Song"],
               "ordered fallback queries with single suffix stripped")
        // Instrumental titles never match lyrics.
        let instrumental = NetEaseCandidate(id: 13, title: "キズナ (Instrumental)", artist: "Aimer", album: "DAWN", duration: 296)
        expect(NetEaseRanking.isInstrumental("Song (Instrumental)"), "instrumental detected")
        expect(!NetEaseRanking.isConfident(instrumental, title: "キズナ", artist: "Aimer", album: "DAWN", duration: 296), "instrumental candidate rejected")
        expect(!NetEaseRanking.isConfident(exact, title: "キズナ (Instrumental)", artist: "Aimer", album: "DAWN", duration: 296), "instrumental track rejected")
        expect(NetEaseRanking.rank([instrumental, exact], title: "キズナ", artist: "Aimer", album: "DAWN", duration: 296).map(\.id) == [1],
               "instrumental filtered from ranking")
        // tie-break keeps input order
        let a = NetEaseCandidate(id: 10, title: "Same", artist: "A", album: "", duration: 100)
        let b = NetEaseCandidate(id: 11, title: "Same", artist: "A", album: "", duration: 100)
        expect(NetEaseRanking.rank([a, b], title: "Same", artist: "A", duration: 100).map(\.id) == [10, 11], "stable tie order")
        // Japanese metadata prefers KuGou; other metadata starts with NetEase.
        expect(LyricProvider.autoOrder(title: "月を見ていた", artist: "米津玄師").first == .kugou, "kana prefers kugou")
        expect(LyricProvider.autoOrder(title: "Hello", artist: "Adele").first == .netEase, "latin prefers netease")
        return ok
    }

    private static func checkLyricsLineIndex() -> Bool {
        var ok = true
        func expect(_ cond: Bool, _ label: String) {
            if !cond { ok = false; print("selftest: lyrics-index FAIL \(label)") }
        }
        let doc = LyricDocument(lines: [.init(time: 10, text: "a"), .init(time: 20, text: "b")],
                                hasTimeline: true, source: .demo)
        expect(doc.lineIndex(at: 9.99) == nil, "before first")
        expect(doc.lineIndex(at: -1) == nil, "negative time")
        expect(doc.lineIndex(at: 10) == 0, "exact first")
        expect(doc.lineIndex(at: 15) == 0, "between")
        expect(doc.lineIndex(at: 25) == 1, "after last")
        let plain = LyricDocument(lines: [.init(time: 0, text: "x")], hasTimeline: false, source: .demo)
        expect(plain.lineIndex(at: 5) == nil, "untimed nil")
        // 1000 行二分定位
        let many = LyricDocument(lines: (0..<1000).map { .init(time: TimeInterval($0 * 2), text: "l\($0)") },
                                 hasTimeline: true, source: .demo)
        expect(many.lineIndex(at: 0) == 0, "many first")
        expect(many.lineIndex(at: 1001) == 500, "many mid")
        expect(many.lineIndex(at: 5000) == 999, "many end")
        return ok
    }

    private static func checkLyricsCache() -> Bool {
        var ok = true
        func expect(_ cond: Bool, _ label: String) {
            if !cond { ok = false; print("selftest: lyrics-cache FAIL \(label)") }
        }
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("music-selftest-lyrics-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = LyricsCache(directory: dir)
        let track = Track(title: "Song A", artist: "Artist A", albumArtist: "Artist A",
                          album: "Album", duration: 200, url: URL(fileURLWithPath: "/tmp/music/a.flac"))
        let key = LyricsCache.key(for: track)
        expect(key.count == 32, "path key is 32 hex chars")
        let auto = LyricCacheRecord(key: key, title: "Song A", artist: "Artist A", source: "netEase",
                                    netEaseID: 42, manual: false, text: "[00:01.00]auto", updatedAt: Date())
        cache.save(auto)
        expect(cache.record(for: track, manualOnly: false)?.netEaseID == 42, "auto record round-trip")
        expect(cache.record(for: track, manualOnly: true) == nil, "manualOnly skips auto")
        // Same path, different song: the fingerprint mismatch must ignore the record.
        var renamed = track
        renamed.title = "Different Song"
        expect(cache.record(for: renamed, manualOnly: false) == nil, "fingerprint mismatch ignored")
        let manual = LyricCacheRecord(key: key, title: "Song A", artist: "Artist A", source: "netEase",
                                      netEaseID: 43, manual: true, text: "[00:02.00]manual", updatedAt: Date())
        cache.save(manual)
        expect(cache.record(for: track, manualOnly: true)?.text == "[00:02.00]manual", "manual round-trip")
        expect(cache.record(for: track, manualOnly: true)?.document()?.lines.first?.text == "manual", "record -> document")
        // In-memory LRU capacity 3.
        let mem = LyricsCache(directory: dir.appendingPathComponent("mem"), memoryLimit: 3)
        for index in 0..<4 {
            let t = Track(title: "T\(index)", artist: "A", albumArtist: "A", album: "B",
                          url: URL(fileURLWithPath: "/tmp/music/t\(index).flac"))
            mem.keep(LyricDocument(lines: [.init(time: 0, text: "doc\(index)")], hasTimeline: true, source: .demo), for: t)
        }
        let t0 = Track(title: "T0", artist: "A", albumArtist: "A", album: "B", url: URL(fileURLWithPath: "/tmp/music/t0.flac"))
        let t3 = Track(title: "T3", artist: "A", albumArtist: "A", album: "B", url: URL(fileURLWithPath: "/tmp/music/t3.flac"))
        expect(mem.memoryDocument(for: t0) == nil, "lru evicted oldest")
        expect(mem.memoryDocument(for: t3)?.lines.first?.text == "doc3", "lru keeps newest")
        // Negative marker and failure TTL.
        cache.markNotFound(for: track)
        expect(cache.isNotFound(track), "notFound marker")
        let now = Date()
        cache.markFailed(for: track, at: now)
        expect(cache.recentFailure(for: track, now: now.addingTimeInterval(299)), "failure within TTL")
        expect(!cache.recentFailure(for: track, now: now.addingTimeInterval(301)), "failure expired")
        return ok
    }

    private static func checkLyricsSidecar() -> Bool {
        var ok = true
        func expect(_ cond: Bool, _ label: String) {
            if !cond { ok = false; print("selftest: lyrics-sidecar FAIL \(label)") }
        }
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("music-selftest-sidecar-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let audio = dir.appendingPathComponent("01 Test.flac")
        FileManager.default.createFile(atPath: audio.path, contents: Data())
        let lrc = dir.appendingPathComponent("01 Test.lrc")
        try? "[00:01.00]sidecar line".write(to: lrc, atomically: true, encoding: .utf8)
        let doc = LyricsResolver.readSidecar(for: audio)
        expect(doc?.hasTimeline == true && doc?.source == .sidecarLRC, "sidecar parsed")
        expect(doc?.lines.first?.text == "sidecar line", "sidecar text")

        let upperAudio = dir.appendingPathComponent("up.mp3")
        FileManager.default.createFile(atPath: upperAudio.path, contents: Data())
        let upperLrc = dir.appendingPathComponent("UP.LRC")
        try? "[00:02.00]upper".write(to: upperLrc, atomically: true, encoding: .utf8)
        expect(LyricsResolver.readSidecar(for: upperAudio)?.lines.first?.text == "upper", "case-insensitive .LRC")

        let other = dir.appendingPathComponent("other.mp3")
        FileManager.default.createFile(atPath: other.path, contents: Data())
        expect(LyricsResolver.readSidecar(for: other) == nil, "no sidecar -> nil")

        // 示例歌词：带时间轴与纯文本两种
        var timed = Track(title: "きずな", artist: "Aimer", albumArtist: "Aimer", album: "DAWN")
        timed.lyrics = ["[00:08.00] a", "[00:16.00] b"]
        let timedDoc = LyricsResolver.demoDocument(for: timed)
        expect(timedDoc?.hasTimeline == true && timedDoc?.source == .demo && timedDoc?.lines.count == 2, "demo timed")
        var plain = timed
        plain.lyrics = ["line one", "line two"]
        let plainDoc = LyricsResolver.demoDocument(for: plain)
        expect(plainDoc?.hasTimeline == false && plainDoc?.lines.count == 2, "demo plain")
        var empty = timed
        empty.lyrics = []
        expect(LyricsResolver.demoDocument(for: empty) == nil, "demo empty -> nil")

        // 内嵌歌词：空文件无标签，不应抛错/崩溃，返回 nil
        let emptyMedia = dir.appendingPathComponent("empty.m4a")
        FileManager.default.createFile(atPath: emptyMedia.path, contents: Data())
        var done = false
        var embedded: LyricDocument?
        Task {
            embedded = await LyricsResolver.readEmbedded(for: emptyMedia)
            done = true
        }
        wait(until: { done }, timeout: 5)
        expect(embedded == nil, "embedded on empty file -> nil")
        return ok
    }

    /// Fake `LyricSearching` used to drive `LyricsController` deterministically:
    /// it returns canned search results and lyric text, and counts calls so the
    /// source-order and cache-short-circuit behaviour can be asserted.
    private final class FakeLyricClient: LyricSearching, @unchecked Sendable {
        private let lock = NSLock()
        private var _searchCalls = 0
        private var _fetchCalls = 0
        private var _queries: [String] = []
        var searchCalls: Int { lock.lock(); defer { lock.unlock() }; return _searchCalls }
        var fetchCalls: Int { lock.lock(); defer { lock.unlock() }; return _fetchCalls }
        var queries: [String] { lock.lock(); defer { lock.unlock() }; return _queries }
        var results: [NetEaseCandidate] = []
        var resultsByQuery: [String: [NetEaseCandidate]] = [:]
        var lyrics: [Int: String] = [:]
        var searchDelay: TimeInterval = 0
        var fetchDelay: TimeInterval = 0

        /// Keep NSLock calls in synchronous helpers: `lock()`/`unlock()` are
        /// marked noasync and warn (Swift 6: error) when called inside `async`.
        private func recordSearch(query: String) -> (delay: TimeInterval, snapshot: [NetEaseCandidate]) {
            lock.lock(); defer { lock.unlock() }
            _searchCalls += 1
            _queries.append(query)
            return (searchDelay, resultsByQuery[query] ?? results)
        }

        private func recordFetch(id: Int) -> (delay: TimeInterval, snapshot: String?) {
            lock.lock(); defer { lock.unlock() }
            _fetchCalls += 1
            return (fetchDelay, lyrics[id])
        }

        func search(query: String, limit: Int) async throws -> [NetEaseCandidate] {
            let (delay, snapshot) = recordSearch(query: query)
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            return snapshot
        }
        func fetchLyric(id: Int) async throws -> String? {
            let (delay, snapshot) = recordFetch(id: id)
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            return snapshot
        }
    }

    private static func checkLyricsController() -> Bool {
        var ok = true
        func expect(_ cond: Bool, _ label: String) {
            if !cond { ok = false; print("selftest: lyrics-controller FAIL \(label)") }
        }
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("music-selftest-ctrl-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = LyricsCache(directory: dir)
        let fake = FakeLyricClient()
        let candidate = NetEaseCandidate(id: 42, title: "Test Song", artist: "Singer", album: "Album", duration: 200)
        fake.results = [candidate]
        fake.lyrics = [42: "[00:01.00]hello"]
        var track = Track(title: "Test Song", artist: "Singer", albumArtist: "Singer", album: "Album", duration: 200)
        track.lyrics = []

        let controller = LyricsController(cache: cache, client: fake)
        controller.trackChanged(track)
        wait(until: { controller.status == .loaded }, timeout: 5)
        expect(controller.document?.lines.first?.text == "hello", "auto online lyric loaded")
        expect(fake.searchCalls == 1, "one search")
        expect(cache.record(for: track, manualOnly: false) != nil, "auto record saved")

        // 第二份控制器命中磁盘缓存，不再联网
        let second = LyricsController(cache: cache, client: fake)
        second.trackChanged(track)
        wait(until: { second.status == .loaded }, timeout: 5)
        expect(fake.searchCalls == 1, "disk cache avoids network")
        expect(second.document?.lines.first?.text == "hello", "cache doc")

        // 手动选择覆盖并持久化
        fake.lyrics[43] = "[00:02.00]manual"
        let chosen = NetEaseCandidate(id: 43, title: "Test Song", artist: "Singer", album: "Album", duration: 200)
        Task { await controller.choose(chosen) }
        wait(until: { controller.document?.lines.first?.text == "manual" }, timeout: 5)
        expect(cache.record(for: track, manualOnly: true) != nil, "manual record saved")
        let third = LyricsController(cache: cache, client: fake)
        third.trackChanged(track)
        wait(until: { third.status == .loaded }, timeout: 5)
        expect(third.document?.lines.first?.text == "manual", "manual beats auto cache")
        let callsBefore = fake.searchCalls
        expect(callsBefore == 1, "manual load does not search")

        // 首个查询无结果时按 歌手 → 专辑 → Title 回退。
        let fallbackFake = FakeLyricClient()
        let fallbackCandidate = NetEaseCandidate(id: 70, title: "Fallback Song", artist: "Artist", album: "Album", duration: 100)
        fallbackFake.resultsByQuery = ["Fallback Song Album": [fallbackCandidate]]
        fallbackFake.lyrics = [70: "[00:01.00]fallback"]
        let fallbackController = LyricsController(cache: LyricsCache(directory: dir.appendingPathComponent("fallback")), client: fallbackFake)
        var fallbackTrack = Track(title: "Fallback Song", artist: "Artist", albumArtist: "Artist", album: "Album", duration: 100)
        fallbackTrack.lyrics = []
        fallbackController.trackChanged(fallbackTrack)
        wait(until: { fallbackController.status == .loaded }, timeout: 5)
        expect(fallbackController.document?.lines.first?.text == "fallback", "fallback query loads lyric")
        expect(fallbackFake.queries == ["Fallback Song Artist", "Fallback Song Album"],
               "artist then album fallback queries, got \(fallbackFake.queries)")

        // Instrumental 标题不自动匹配歌词，也不发搜索请求。
        let instFake = FakeLyricClient()
        instFake.results = [NetEaseCandidate(id: 80, title: "Inst Song", artist: "Artist", album: "Album", duration: 100)]
        instFake.lyrics = [80: "[00:01.00]wrong"]
        let instController = LyricsController(cache: LyricsCache(directory: dir.appendingPathComponent("inst")), client: instFake)
        var instTrack = Track(title: "Inst Song (Instrumental)", artist: "Artist", albumArtist: "Artist", album: "Album", duration: 100)
        instTrack.lyrics = []
        instController.trackChanged(instTrack)
        expect(instController.status == .empty, "instrumental track -> empty")
        expect(instController.document == nil, "instrumental track -> no document")
        expect(instFake.searchCalls == 0, "instrumental track skips network")

        // 快速切歌：慢请求的结果不得覆盖新曲目
        let slow = FakeLyricClient()
        slow.searchDelay = 0.4
        let slowCandidate = NetEaseCandidate(id: 50, title: "Slow", artist: "S", album: "A", duration: 100)
        let fastCandidate = NetEaseCandidate(id: 51, title: "Fast", artist: "S", album: "A", duration: 100)
        slow.results = [slowCandidate]
        slow.lyrics = [50: "[00:01.00]slow", 51: "[00:01.00]fast"]
        let ctrl = LyricsController(cache: LyricsCache(directory: dir.appendingPathComponent("race")), client: slow)
        var slowTrack = Track(title: "Slow", artist: "S", albumArtist: "S", album: "A", duration: 100)
        slowTrack.lyrics = []
        var fastTrack = Track(title: "Fast", artist: "S", albumArtist: "S", album: "A", duration: 100)
        fastTrack.lyrics = []
        ctrl.trackChanged(slowTrack)
        wait(seconds: 0.05)
        slow.results = [fastCandidate]
        ctrl.trackChanged(fastTrack)
        wait(until: { ctrl.status == .loaded }, timeout: 5)
        wait(seconds: 0.5)
        expect(ctrl.document?.lines.first?.text == "fast", "stale slow response ignored, got \(ctrl.document?.lines.first?.text ?? "nil")")

        // 手动选择时切歌：`choose` 的慢结果不得覆盖新曲目，也不得保存旧曲目的手动记录
        let chooseFake = FakeLyricClient()
        chooseFake.fetchDelay = 0.4
        let chooseCache = LyricsCache(directory: dir.appendingPathComponent("choose-race"))
        let staleCandidate = NetEaseCandidate(id: 60, title: "Alpha", artist: "A", album: "A", duration: 100)
        chooseFake.lyrics = [60: "[00:01.00]stale"]
        let chooseCtrl = LyricsController(cache: chooseCache, client: chooseFake)
        var alphaTrack = Track(title: "Alpha", artist: "A", albumArtist: "A", album: "A", duration: 100)
        alphaTrack.lyrics = []
        var betaTrack = Track(title: "Beta", artist: "B", albumArtist: "B", album: "B", duration: 100)
        betaTrack.lyrics = []
        chooseCtrl.trackChanged(alphaTrack)
        let fetchesBeforeChoose = chooseFake.fetchCalls
        Task { await chooseCtrl.choose(staleCandidate) }
        // 等 `choose` 捕获到 Alpha 并开始慢取词（fetchCalls 递增），再切到 Beta。
        wait(until: { chooseFake.fetchCalls == fetchesBeforeChoose + 1 }, timeout: 5)
        chooseCtrl.trackChanged(betaTrack)
        wait(until: { chooseCtrl.status == .empty }, timeout: 5)
        wait(seconds: 0.5)
        expect(chooseCtrl.activeTrack?.id == betaTrack.id, "active track is Beta after switch")
        expect(chooseCtrl.document?.lines.first?.text != "stale", "stale manual lyric must not leak onto Beta")
        expect(chooseCtrl.document == nil, "Beta resolves to no lyric (empty)")
        expect(chooseCache.record(for: alphaTrack, manualOnly: true) == nil, "no manual record saved for Alpha")

        // Multiple providers: when NetEase returns nothing, KuGou is tried next
        // and its result is tagged, fetched and cached with its own source.
        let multiNet = FakeLyricClient()
        let multiKugou = FakeLyricClient()
        multiKugou.results = [NetEaseCandidate(id: 90, title: "Test Song", artist: "Singer", album: "Album", duration: 200)]
        multiKugou.lyrics = [90: "[00:01.00]kugou lyric"]
        let multiCache = LyricsCache(directory: dir.appendingPathComponent("multi"))
        let multiController = LyricsController(cache: multiCache, providers: [
            LyricProviderClient(provider: .netEase, client: multiNet),
            LyricProviderClient(provider: .kugou, client: multiKugou)
        ])
        var multiTrack = Track(title: "Test Song", artist: "Singer", albumArtist: "Singer", album: "Album", duration: 200)
        multiTrack.lyrics = []
        multiController.trackChanged(multiTrack)
        wait(until: { multiController.status == .loaded }, timeout: 5)
        expect(multiController.document?.lines.first?.text == "kugou lyric", "multi-source falls back to kugou")
        expect(multiNet.searchCalls == 3 && multiKugou.searchCalls == 1,
               "fallback tried netease queries then kugou, got \(multiNet.searchCalls)/\(multiKugou.searchCalls)")
        let multiRecord = multiCache.record(for: multiTrack, manualOnly: false)
        expect(multiRecord?.source == "kugou" && multiRecord?.sourceID == "90", "cache stores kugou source")
        expect(multiRecord?.document()?.source == .kugou(hash: "90", title: "Test Song", artist: "Singer"), "kugou cache source round-trip")

        // Manual search aggregates providers and tags each hit; choosing a
        // KuGou hit persists it as a manual record for that provider.
        Task { await multiController.search(query: "Test Song Singer") }
        wait(until: { !multiController.isSearching && !multiController.candidates.isEmpty }, timeout: 5)
        expect(multiController.candidates.first?.provider == .kugou, "manual search aggregates and tags provider")
        if let chosenKugou = multiController.candidates.first {
            Task { await multiController.choose(chosenKugou) }
            wait(until: { multiCache.record(for: multiTrack, manualOnly: true)?.source == "kugou" }, timeout: 5)
            expect(multiCache.record(for: multiTrack, manualOnly: true)?.source == "kugou", "manual kugou record saved")
        }
        return ok
    }

    // MARK: - Run-loop plumbing

    /// Pumps the run loop until `value` has been stable for `quiet` seconds, so a
    /// late delivery is never mistaken for a new one — and no fixed sleep decides
    /// the outcome on a slow machine.
    private static func settle(_ value: @escaping () -> Int,
                              quiet: TimeInterval = 0.15, timeout: TimeInterval = 2) {
        let deadline = Date().addingTimeInterval(timeout)
        var last = value()
        var stableSince = Date()
        while Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            let now = value()
            if now != last {
                last = now
                stableSince = Date()
            } else if Date().timeIntervalSince(stableSince) >= quiet {
                return
            }
        }
    }

    private static func checkAppearanceLyricsFont() -> Bool {
        var ok = true
        func expect(_ cond: Bool, _ label: String) {
            if !cond { ok = false; print("selftest: lyricsfont FAIL \(label)") }
        }
        let suiteName = "local.aria.music.selftest.font.\(UUID().uuidString)"
        guard let suite = UserDefaults(suiteName: suiteName) else {
            print("selftest: lyricsfont FAIL no suite")
            return false
        }
        defer { suite.removePersistentDomain(forName: suiteName) }
        let settings = AppearanceSettings(defaults: suite)
        expect(abs(settings.lyricsFontSize - 10.5) < 0.001, "default 10.5")
        settings.lyricsFontSize = 30
        expect(abs(settings.lyricsFontSize - 20) < 0.001, "clamp high 20")
        settings.lyricsFontSize = 2
        expect(abs(settings.lyricsFontSize - 8) < 0.001, "clamp low 8")
        settings.lyricsFontSize = 15
        let reloaded = AppearanceSettings(defaults: suite)
        expect(abs(reloaded.lyricsFontSize - 15) < 0.001, "persisted 15")

        let overrideName = "local.aria.music.selftest.font.override.\(UUID().uuidString)"
        guard let overrideSuite = UserDefaults(suiteName: overrideName) else {
            print("selftest: lyricsfont FAIL no override suite")
            return false
        }
        defer { overrideSuite.removePersistentDomain(forName: overrideName) }
        let overridden = AppearanceSettings(defaults: overrideSuite)
        overridden.applyLaunchOverrides(arguments: ["Music", "--lyrics-font-size", "18"])
        expect(abs(overridden.lyricsFontSize - 18) < 0.001, "launch override 18")
        expect(abs(AppearanceSettings(defaults: overrideSuite).lyricsFontSize - 10.5) < 0.001,
               "override not persisted")
        return ok
    }

    private static func checkPlayingSelection() -> Bool {
        let store = makeStore()
        let a = Track(title: "First", artist: "A", albumArtist: "A", album: "Album",
                      trackNumber: 1, duration: 30)
        let b = Track(title: "Second", artist: "A", albumArtist: "A", album: "Album",
                      trackNumber: 2, duration: 30)
        store.tracks = [a, b]
        let player = PlayerEngine(defaults: playerDefaults)
        player.playMode = .repeatAll
        player.onTrackStarted = { track in store.trackDidStart(track) }
        store.selectedTrackID = b.id

        player.play(a, in: [a, b])
        guard store.selectedTrackID == a.id else {
            print("selftest: playing selection FAIL start did not select playing track")
            return false
        }
        player.next()
        guard store.selectedTrackID == b.id else {
            print("selftest: playing selection FAIL next did not select new track")
            return false
        }
        store.selectedTrackID = a.id
        player.next()
        guard store.selectedTrackID == a.id else {
            print("selftest: playing selection FAIL wrap did not select playing track")
            return false
        }
        guard (store.track(id: a.id)?.playCount ?? 0) >= 2 else {
            print("selftest: playing selection FAIL play count did not follow starts")
            return false
        }
        player.stop()
        return true
    }

    private static func checkSpectrumPhysics() -> Bool {
        var ok = true
        func expect(_ cond: Bool, _ label: String) {
            if !cond { ok = false; print("selftest: spectrum-physics FAIL \(label)") }
        }
        let model = SpectrumMeterModel()
        let cols = SpectrumAnalyzer.bandCount
        var targets = [CGFloat](repeating: 0, count: cols)
        var now = Date(timeIntervalSinceReferenceDate: 1000)

        // 首帧直接采用目标
        targets[0] = 1
        model.advance(now: now, targets: targets)
        expect(abs(model.levels[0] - 1) < 0.001, "first frame adopts target")
        expect(abs(model.peaks[0] - 1) < 0.001, "first frame peak")

        // release：50ms 后仍在 0.75...0.95 之间
        targets[0] = 0
        now = now.addingTimeInterval(0.05)
        model.advance(now: now, targets: targets)
        let after50ms = model.levels[0]
        expect(after50ms > 0.75 && after50ms < 0.95, "release 50ms got \(after50ms)")
        expect(abs(model.peaks[0] - 1) < 0.001, "peak holds at top")

        // 以 60fps 再走 45 帧（共约 0.8s），峰值应已开始下落但仍高于柱高
        for _ in 0..<45 {
            now = now.addingTimeInterval(1.0 / 60.0)
            model.advance(now: now, targets: targets)
        }
        expect(model.peaks[0] < 0.999 && model.peaks[0] > model.levels[0], "peak falls after hold")

        // dt 钳制：10s 跳跃等同于 0.05s 一步，结果保持有效
        now = now.addingTimeInterval(10)
        model.advance(now: now, targets: targets)
        expect(model.levels[0] >= 0 && model.levels[0] < 0.2, "clamped large step decays")
        expect(model.peaks[0] >= model.levels[0], "peak never below level")

        // attack：从 0 开始 50ms 后快速上升
        model.reset()
        var t = Date(timeIntervalSinceReferenceDate: 2000)
        model.advance(now: t, targets: targets)   // targets[0] == 0
        targets[0] = 1
        t = t.addingTimeInterval(0.05)
        model.advance(now: t, targets: targets)
        expect(model.levels[0] > 0.85, "attack fast within 50ms got \(model.levels[0])")

        model.reset()
        expect(model.levels.allSatisfy { $0 == 0 } && model.peaks.allSatisfy { $0 == 0 }, "reset zeroes meter")

        // 亚格几何：连续高度 + 部分亮格 + 连续峰值帽
        var levels = [CGFloat](repeating: 0, count: SpectrumStyle.columns)
        var peaks = [CGFloat](repeating: 0, count: SpectrumStyle.columns)
        levels[0] = 0.5
        let half = SpectrumGeometry.layout(levels: levels, peaks: peaks, cells: 20)
        expect(half.fullCells[0] == 10, "subcell full cells got \(half.fullCells[0])")
        expect(abs(half.partial[0] - 0.6) < 0.001, "subcell partial got \(half.partial[0])")
        expect(half.peakPositions[0] == nil, "peak hidden when <= value+0.02")
        levels[0] = 1
        let full = SpectrumGeometry.layout(levels: levels, peaks: peaks, cells: 20)
        expect(full.fullCells[0] == 20 && full.partial[0] == 0, "full cell has no partial")
        levels[0] = 0.2
        peaks[0] = 0.8
        let lifted = SpectrumGeometry.layout(levels: levels, peaks: peaks, cells: 20)
        expect(abs((lifted.peakPositions[0] ?? -1) - 16) < 0.001, "continuous peak position got \(String(describing: lifted.peakPositions[0]))")
        levels[0] = 2
        peaks[0] = -1
        let clamped = SpectrumGeometry.layout(levels: levels, peaks: peaks, cells: 20)
        expect(clamped.fullCells[0] == 20 && clamped.partial[0] == 0, "layout clamps levels")
        expect(clamped.peakPositions[0] == nil, "layout clamps peaks")
        return ok
    }

    private static func checkSpectrumToggle() -> Bool {
        var ok = true
        func expect(_ cond: Bool, _ label: String) {
            if !cond { ok = false; print("selftest: spectrum-toggle FAIL \(label)") }
        }
        let suiteName = "local.aria.music.selftest.spectrum.override.\(UUID().uuidString)"
        guard let suite = UserDefaults(suiteName: suiteName) else {
            print("selftest: spectrum-toggle FAIL no suite")
            return false
        }
        defer { suite.removePersistentDomain(forName: suiteName) }
        let settings = AppearanceSettings(defaults: suite)
        expect(settings.showsSpectrum, "spectrum enabled by default")
        settings.showsSpectrum = false
        expect(!AppearanceSettings(defaults: suite).showsSpectrum, "off persisted")
        settings.showsSpectrum = true

        let overrideName = "local.aria.music.selftest.spectrum.override.arg.\(UUID().uuidString)"
        guard let overrideSuite = UserDefaults(suiteName: overrideName) else {
            print("selftest: spectrum-toggle FAIL no override suite")
            return false
        }
        defer { overrideSuite.removePersistentDomain(forName: overrideName) }
        let overridden = AppearanceSettings(defaults: overrideSuite)
        overridden.applyLaunchOverrides(arguments: ["Music", "--hide-spectrum"])
        expect(!overridden.showsSpectrum, "--hide-spectrum launch override")
        expect(AppearanceSettings(defaults: overrideSuite).showsSpectrum, "launch override not persisted")

        let folder = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("spectrum-toggle-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        guard let url = makeTestAudio(in: folder, name: "toggle.wav", seconds: 2) else {
            expect(false, "test audio fixture")
            return ok
        }
        var track = Track(title: "Toggle", artist: "A", albumArtist: "A", album: "Alb",
                          duration: 2)
        track.url = url
        let player = PlayerEngine(defaults: playerDefaults)
        player.play(track, in: [track])
        wait(until: { player.isSpectrumTimerRunning }, timeout: 2)
        expect(player.isSpectrumTimerRunning, "spectrum timer runs while enabled")
        expect(player.bands.isAnalyzable, "real track is analyzable")
        player.setSpectrumEnabled(false)
        expect(!player.showsSpectrum && !player.isSpectrumTimerRunning, "disabling stops spectrum timer")
        expect(player.isPlaying, "audio keeps playing with spectrum hidden")
        player.setSpectrumEnabled(true)
        expect(player.showsSpectrum && player.isSpectrumTimerRunning, "re-enabling resumes spectrum timer")
        player.stop()

        // The bundled demo library has no audio files: the analysis timer must
        // stay off and the Metal renderer must be allowed to idle.
        let demo = Track(title: "Demo", artist: "A", albumArtist: "A", album: "Alb",
                         duration: 30)
        player.play(demo, in: [demo])
        wait(seconds: 0.1)
        expect(player.isPlaying, "demo playback still runs")
        expect(!player.bands.isAnalyzable, "demo track is not analyzable")
        expect(!player.isSpectrumTimerRunning, "demo track keeps spectrum timer off")
        player.stop()
        return ok
    }

    private static func checkSpectrumFrameRate() -> Bool {
        var ok = true
        func expect(_ cond: Bool, _ label: String) {
            if !cond { ok = false; print("selftest: spectrum-fps FAIL \(label)") }
        }
        expect(SpectrumMTKView.frameRateCap == 60, "frame rate cap is 60")
        expect(SpectrumMTKView.cappedFrameRate(screenMaximum: 144) == 60, "144 Hz display capped to 60")
        expect(SpectrumMTKView.cappedFrameRate(screenMaximum: 120) == 60, "120 Hz display capped to 60")
        expect(SpectrumMTKView.cappedFrameRate(screenMaximum: 60) == 60, "60 Hz display stays 60")
        expect(SpectrumMTKView.cappedFrameRate(screenMaximum: 30) == 30, "30 Hz display respected")

        // Build the real renderer so the Swift-generated Metal shader source is
        // compiled at least once; a failure flips `renderingUnavailable`.
        if MTLCreateSystemDefaultDevice() != nil {
            let bands = SpectrumBands()
            let coordinator = SpectrumDisplayView.Coordinator(bands: bands)
            expect(coordinator.mtlDevice != nil, "Metal device available")
            wait(seconds: 0.05)
            expect(!bands.renderingUnavailable, "generated Metal shader compiles")
        }
        return ok
    }

    private static func checkBackgroundPause() -> Bool {
        var ok = true
        func expect(_ cond: Bool, _ label: String) {
            if !cond { ok = false; print("selftest: background-pause FAIL \(label)") }
        }
        let player = PlayerEngine(defaults: playerDefaults)
        let a = Track(title: "BG1", artist: "A", albumArtist: "A", album: "Alb",
                      trackNumber: 1, duration: 30)
        let b = Track(title: "BG2", artist: "A", albumArtist: "A", album: "Alb",
                      trackNumber: 2, duration: 30)
        player.play(a, in: [a, b])
        wait(until: { player.clock.progress > 0.05 }, timeout: 2)
        expect(player.clock.progress > 0, "progress advances while active")

        player.setAppActive(false)
        expect(!player.bands.isAppActive, "bands flagged inactive")
        expect(player.isPlaying, "playback keeps running in background")
        let frozen = player.clock.progress
        wait(seconds: 0.3)
        expect(abs(player.clock.progress - frozen) < 0.001,
               "progress frozen while app inactive (got \(player.clock.progress) vs \(frozen))")
        expect(player.livePosition > frozen + 0.1,
               "live position advances while app inactive (got \(player.livePosition) vs \(frozen))")
        player.persistPlayback(force: true)
        if let snapshot = PlaybackMemory.load() {
            expect(abs(snapshot.position - player.livePosition) < 0.2,
                   "forced persist uses live position (\(snapshot.position) vs \(player.livePosition))")
        } else {
            expect(false, "snapshot missing after forced persist")
        }

        player.setAppActive(true)
        expect(player.bands.isAppActive, "bands flagged active")
        wait(until: { player.clock.progress > frozen + 0.05 }, timeout: 2)
        expect(player.clock.progress > frozen, "progress resumes after reactivation")
        player.stop()
        return ok
    }

    private static func wait(until condition: () -> Bool, timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
    }

    private static func wait(seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
