import AVFoundation
import Accelerate
import Foundation

/// Offline mood analysis: decode a few windows of a file, take an FFT of each,
/// and reduce them to `tempo` (log-magnitude spectral flux → comb tempo),
/// `valence` (major/minor key evidence from chroma profiles + chord triads,
/// plus spectral brightness) and `energy` (short-term RMS on a dB scale).
///
/// Everything runs at ~22.05 kHz mono — enough for chroma below 2 kHz and a
/// spectral centroid, and 2× cheaper than the file's own rate. The whole library
/// is analysed once and stored in the snapshot; a rescan only touches files whose
/// mtime/size changed.
enum MoodAnalyzer {
    /// Bumped when the analysis changes meaning. Snapshots carrying an older
    /// (or missing) version are re-analysed in the background.
    static let version = 2

    /// Windows per track and their length. Three 20 s slices land inside the
    /// arrangement without spending a minute decoding a 5 minute track.
    static let windowSeconds = 20.0
    static let windowCount = 3
    static let analysisRate = 22_050.0

    private struct WindowStats {
        let tempo: Double
        let energy: Double
        let brightness: Double
        let chroma: [Double]
        let rootWeights: [Double]
        let chordBalance: Double
    }

    /// Track count the caller uses to report progress; the analyser itself is
    /// stateless so it can run on any number of tasks.
    nonisolated static func analyze(url: URL,
                                    windows: Int = windowCount,
                                    seconds: Double = windowSeconds) -> MoodFeatures? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let format = file.processingFormat
        let sampleRate = format.sampleRate
        let frameLength = format.channelCount
        guard sampleRate > 0, file.length > 0 else { return nil }

        let totalFrames = AVAudioFramePosition(file.length)

        // Simple anti-aliasing for the stride decimation below: a two tap average
        // at the source rate halves the band before we drop every other sample.
        let step = max(1, Int((sampleRate / analysisRate).rounded()))
        let effectiveRate = sampleRate / Double(step)

        var collected: [WindowStats] = []
        collected.reserveCapacity(windows)

        for index in 0..<windows {
            // Spread the windows over the middle 90%: intros and fades tell us
            // least about the song's character.
            let fraction = windows == 1 ? 0.5 : 0.05 + 0.9 * Double(index) / Double(windows - 1)
            let start = AVAudioFramePosition(Double(totalFrames) * fraction)
            let wanted = AVAudioFrameCount(min(seconds * sampleRate, Double(totalFrames - start)))
            guard wanted > 4096 else { continue }
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: wanted) else { continue }
            file.framePosition = start
            guard (try? file.read(into: buffer, frameCount: wanted)) != nil else { continue }
            guard let samples = mono(from: buffer, step: step, channels: frameLength) else { continue }
            guard let window = analyzeWindow(samples, rate: effectiveRate) else { continue }
            collected.append(window)
        }

        guard !collected.isEmpty else { return nil }

        func median(_ values: [Double]) -> Double {
            let sorted = values.sorted()
            return sorted[sorted.count / 2]
        }

        let tempo = median(collected.map(\.tempo))
        let energy = median(collected.map(\.energy))
        let brightness = median(collected.map(\.brightness))
        let chordBalance = collected.map(\.chordBalance).reduce(0, +) / Double(collected.count)

        // Merge the windows' chroma and chord-root histograms before estimating
        // the key once: picking a single window's key lost to a one-chord bridge
        // and flipped relative keys like C major ↔ A minor.
        var chroma = [Double](repeating: 0, count: 12)
        var roots = [Double](repeating: 0, count: 12)
        for window in collected {
            let total = window.chroma.reduce(0, +)
            if total > 0 {
                for value in 0..<12 { chroma[value] += window.chroma[value] / total }
            }
            for value in 0..<12 { roots[value] += window.rootWeights[value] }
        }
        let rootTotal = roots.reduce(0, +)
        let rootShare = rootTotal > 0 ? roots.map { $0 / rootTotal } : [Double](repeating: 1.0 / 12, count: 12)
        let (key, tonality) = estimateKey(chroma, chordBalance: chordBalance, rootShare: rootShare)
        // Tonality dominates (it is what "major vs minor" means), brightness
        // nudges relative to a typical pop centroid (~0.62 here): a bright
        // minor track is less gloomy than a dull one, without every track
        // drifting positive from the common bright-master baseline.
        let brightnessSignal = min(max((brightness - 0.62) / 0.30, -1), 1)
        let valence = min(max(0.80 * tonality + 0.20 * brightnessSignal, -1), 1)

        // tempo == 0 means "no usable beat" (pads, drones); the map centres those
        // instead of dropping them.
        guard tempo >= 0, tempo.isFinite, valence.isFinite, energy.isFinite else { return nil }
        return MoodFeatures(tempo: tempo,
                            valence: min(max(valence, -1), 1),
                            energy: min(max(energy, 0), 1),
                            key: key,
                            version: version)
    }

    // MARK: - One window

    private static func analyzeWindow(_ samples: [Float], rate: Double) -> WindowStats? {
        let bufferSize = 2048
        let hop = 512
        let bins = bufferSize / 2
        guard samples.count > bufferSize * 8 else { return nil }

        // Loudness in dBFS, then normalise the copy used for spectral features
        // so quiet and loud masters produce comparable onset/chroma strengths.
        var squareSum = 0.0
        for sample in samples { squareSum += Double(sample) * Double(sample) }
        let rawRms = (squareSum / Double(samples.count)).squareRoot()
        let energy = min(max((20 * log10(max(rawRms, 1e-6)) + 36) / 30, 0), 1)
        let featureGain = Float(min(max(0.1 / max(rawRms, 1e-4), 0.1), 20))

        var window = [Float](repeating: 0, count: bufferSize)
        vDSP_hann_window(&window, vDSP_Length(bufferSize), Int32(vDSP_HANN_NORM))
        // Fold the normalisation gain into the window so the inner loop keeps
        // one vector multiply.
        var gainWindow = window
        vDSP_vsmul(gainWindow, 1, [featureGain], &gainWindow, 1, vDSP_Length(bufferSize))

        var real = [Float](repeating: 0, count: bins)
        var imaginary = [Float](repeating: 0, count: bins)
        var magnitudes = [Float](repeating: 0, count: bins)
        var windowed = [Float](repeating: 0, count: bufferSize)

        let fluxBins = min(bins, max(2, Int(8_000 / (rate / Double(bufferSize)))))
        var previousLog = [Float](repeating: 0, count: fluxBins)
        var flux: [Double] = []
        flux.reserveCapacity(samples.count / hop)

        var chroma = [Double](repeating: 0, count: 12)
        var frameChroma = [Double](repeating: 0, count: 12)
        var chordBalanceSum = 0.0
        var chordFrames = 0
        var rootWeights = [Double](repeating: 0, count: 12)
        var centroidSum = 0.0
        var centroidWeight = 0.0

        let binWidth = rate / Double(bufferSize)
        let log2Size = vDSP_Length(round(log2(Double(bufferSize))))
        guard let fft = vDSP_create_fftsetup(log2Size, FFTRadix(kFFTRadix2)) else { return nil }
        defer { vDSP_destroy_fftsetup(fft) }

        var start = 0
        while start + bufferSize <= samples.count {
            samples.withUnsafeBufferPointer { pointer in
                let base = pointer.baseAddress! + start
                vDSP_vmul(base, 1, gainWindow, 1, &windowed, 1, vDSP_Length(bufferSize))
            }

            real.withUnsafeMutableBufferPointer { realPointer in
                imaginary.withUnsafeMutableBufferPointer { imaginaryPointer in
                    magnitudes.withUnsafeMutableBufferPointer { magnitudePointer in
                        guard let realBase = realPointer.baseAddress,
                              let imaginaryBase = imaginaryPointer.baseAddress,
                              let magnitudeBase = magnitudePointer.baseAddress else { return }
                        var split = DSPSplitComplex(realp: realBase, imagp: imaginaryBase)
                        windowed.withUnsafeBufferPointer { pointer in
                            guard let base = pointer.baseAddress else { return }
                            base.withMemoryRebound(to: DSPComplex.self, capacity: bins) { complex in
                                vDSP_ctoz(complex, 2, &split, 1, vDSP_Length(bins))
                            }
                        }
                        vDSP_fft_zrip(fft, &split, 1, log2Size, FFTDirection(FFT_FORWARD))
                        vDSP_zvabs(&split, 1, magnitudeBase, 1, vDSP_Length(bins))
                    }
                }
            }

            // Log-magnitude spectral flux: compress dynamic range so a loud bass
            // hit and a quiet snare both register, and keep the onset envelope
            // from following overall level changes.
            var frameFlux = 0.0
            for bin in 1..<fluxBins {
                let logMagnitude = log1p(magnitudes[bin])
                let difference = logMagnitude - previousLog[bin - 1]
                if difference > 0 { frameFlux += Double(difference) }
                previousLog[bin - 1] = logMagnitude
            }
            flux.append(frameFlux)

            // Chroma over 55 Hz…2.1 kHz with fractional semitone interpolation
            // (a sharp bin boundary loses energy for detuned/off-A440 music).
            // Values are log-compressed and frame-normalised before voting.
            for value in 0..<12 { frameChroma[value] = 0 }
            var frameMoment = 0.0
            for bin in 1..<bins {
                let frequency = Double(bin) * binWidth
                frameMoment += Double(magnitudes[bin])
                guard frequency >= 55, frequency <= 2_100, magnitudes[bin] > 0 else { continue }
                let midi = 69 + 12 * log2(frequency / 440.0)
                let lower = Int(floor(midi))
                let fraction = midi - Double(lower)
                let p0 = ((lower % 12) + 12) % 12
                let p1 = (p0 + 1) % 12
                let magnitude = log1p(Double(magnitudes[bin]))
                frameChroma[p0] += magnitude * (1 - fraction)
                frameChroma[p1] += magnitude * fraction
            }
            let chromaTotal = frameChroma.reduce(0, +)
            if chromaTotal > 1e-12 {
                for value in 0..<12 { frameChroma[value] /= chromaTotal }
                for value in 0..<12 { chroma[value] += frameChroma[value] }
                // Major/minor triad templates vote per frame on the normalised
                // chroma; the root that wins most frames becomes the tonic
                // evidence. A weak frame (noise, drums only) contributes little
                // because both qualities fit badly.
                var bestScore = 0.0
                var bestRoot = 0
                var bestMajor = 0.0
                var bestMinor = 0.0
                for root in 0..<12 {
                    let fifth = frameChroma[(root + 7) % 12]
                    let major = frameChroma[root] + 0.85 * frameChroma[(root + 4) % 12] + 0.75 * fifth
                    let minor = frameChroma[root] + 0.85 * frameChroma[(root + 3) % 12] + 0.75 * fifth
                    let score = max(major, minor)
                    if score > bestScore {
                        bestScore = score
                        bestRoot = root
                        bestMajor = major
                        bestMinor = minor
                    }
                }
                rootWeights[bestRoot] += 1
                chordBalanceSum += (bestMajor - bestMinor) / max(bestScore, 1e-9)
                chordFrames += 1
            }

            // Spectral centroid over the analysed band.
            var weightedFrequency = 0.0
            var weightedMagnitude = 0.0
            for bin in 1..<bins {
                let frequency = Double(bin) * binWidth
                guard frequency <= 8_000 else { break }
                let magnitude = Double(magnitudes[bin])
                weightedFrequency += frequency * magnitude
                weightedMagnitude += magnitude
            }
            if weightedMagnitude > 0, frameMoment > 0 {
                centroidSum += weightedFrequency / weightedMagnitude
                centroidWeight += 1
            }

            start += hop
        }

        let frameCount = flux.count
        guard frameCount > 0, chroma.reduce(0, +) > 0 else { return nil }

        // Divide by frames so the balance is in a -1…+1 range no matter the
        // window length.
        let chordBalance = chordFrames > 0 ? chordBalanceSum / Double(chordFrames) : 0
        let tempo = estimateTempo(flux: flux, hopSeconds: Double(hop) / rate)
        let centroid = centroidWeight > 0 ? centroidSum / centroidWeight : 0
        let brightness = min(max(log(max(centroid, 50) / 200) / log(8_000 / 200), 0), 1)
        return WindowStats(tempo: tempo, energy: energy, brightness: brightness,
                           chroma: chroma, rootWeights: rootWeights, chordBalance: chordBalance)
    }

    // MARK: - Tempo

    /// Tempo from the onset envelope by combing it over tempo hypotheses.
    ///
    /// Plain integer-lag autocorrelation is fragile here: the hop is 23 ms, so a
    /// 120 BPM pulse lands at 21.53 frames and an integer lag smears by half a
    /// frame per beat. Instead each hypothesis is scored by sampling the envelope
    /// at fractional multiples of its period (with linear interpolation) and
    /// averaging, which tolerates that drift.
    private static func estimateTempo(flux: [Double], hopSeconds: Double) -> Double {
        guard flux.count > 32, hopSeconds > 0 else { return 0 }
        let mean = flux.reduce(0, +) / Double(flux.count)
        let centred = flux.map { $0 - mean }
        let variance = centred.reduce(0) { $0 + $1 * $1 } / Double(centred.count)
        // A drone or a sustained pad has no onsets to lock onto.
        guard variance > 1e-12 else { return 0 }

        func sample(_ position: Double) -> Double {
            let index = Int(position)
            guard index >= 0, index + 1 < centred.count else { return 0 }
            let fraction = position - Double(index)
            return centred[index] * (1 - fraction) + centred[index + 1] * fraction
        }

        func score(bpm: Double) -> Double {
            let period = 60.0 / bpm / hopSeconds
            guard period > 1 else { return 0 }
            var total = 0.0
            var count = 0
            var harmonic = 1.0
            while harmonic <= 3, Double(harmonic) * period < Double(centred.count) / 2 {
                let offset = Double(harmonic) * period
                var sum = 0.0
                var pairs = 0
                var index = 0
                while index + Int(offset) + 1 < centred.count {
                    sum += centred[index] * sample(Double(index) + offset)
                    pairs += 1
                    index += 1
                }
                if pairs > 0 {
                    // Higher harmonics are weaker evidence: weight them down.
                    total += (sum / Double(pairs)) * (1.0 / harmonic)
                    count += 1
                }
                harmonic += 1
            }
            return count > 0 ? total / Double(count) : 0
        }

        // Half/double ambiguity: a 120 BPM pulse scores just as well at 60, so
        // multiply by a broad preference curve centred on 120 BPM (σ ≈ 1.1
        // octaves). A real 60 BPM ballad still wins, because its 120 BPM score is
        // far weaker than the halved one.
        func preference(_ bpm: Double) -> Double {
            let octaves = log2(bpm / 120.0)
            return exp(-0.5 * (octaves / 1.1) * (octaves / 1.1))
        }

        var bestBPM = 0.0
        var bestScore = -Double.greatestFiniteMagnitude
        var scores: [(bpm: Double, score: Double)] = []
        var bpm = 60.0
        while bpm <= 200.0 {
            let value = score(bpm: bpm) * preference(bpm)
            scores.append((bpm, value))
            if value > bestScore {
                bestScore = value
                bestBPM = bpm
            }
            bpm += 0.5
        }
        guard bestScore > 0 else { return 0 }

        // A 120 BPM pulse also scores at 60 BPM (its 1st harmonic is two beats),
        // so the raw winner is often the half tempo. Real music sits mostly in
        // 85–170: double anything slow when the double is nearly as good, and
        // halve anything above 180.
        func score(at bpm: Double) -> Double {
            scores.min { abs($0.bpm - bpm) < abs($1.bpm - bpm) }?.score ?? 0
        }
        if bestBPM < 90 {
            let doubled = bestBPM * 2
            if doubled <= 200, score(at: doubled) >= bestScore * 0.95 { bestBPM = doubled }
        }
        if bestBPM > 180 {
            let halved = bestBPM / 2
            if halved >= 60, score(at: halved) >= bestScore * 0.95 { bestBPM = halved }
        }
        return min(max(bestBPM, 60), 200)
    }

    // MARK: - Key

    /// Krumhansl–Kessler profiles plus tone-template votes: correlate the chroma
    /// vector with all 24 rotations, compare the best major against the best
    /// minor (not same-root only, which confused C major with A minor), then
    /// blend with the per-frame major/minor triad balance.
    /// Returns the key name and a -1…+1 tonality (major positive, minor negative).
    private static func estimateKey(_ chroma: [Double],
                                    chordBalance: Double,
                                    rootShare: [Double]) -> (String, Double) {
        let major = [6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88]
        let minor = [6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17]
        let names = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]

        let total = chroma.reduce(0, +)
        guard total > 0 else { return ("", 0) }
        let normalized = chroma.map { $0 / total }

        func correlation(_ profile: [Double], rotatedBy rotation: Int) -> Double {
            var dot = 0.0, a = 0.0, b = 0.0
            for index in 0..<12 {
                let value = normalized[(index + rotation) % 12]
                let weight = profile[index]
                dot += value * weight
                a += value * value
                b += weight * weight
            }
            guard a > 0, b > 0 else { return 0 }
            return dot / (a.squareRoot() * b.squareRoot())
        }

        var majorScores = [Double](repeating: 0, count: 12)
        var minorScores = [Double](repeating: 0, count: 12)
        var bestMajorScore = -Double.greatestFiniteMagnitude
        var bestMinorScore = -Double.greatestFiniteMagnitude
        for rotation in 0..<12 {
            let majorScore = correlation(major, rotatedBy: rotation)
            let minorScore = correlation(minor, rotatedBy: rotation)
            majorScores[rotation] = majorScore
            minorScores[rotation] = minorScore
            if majorScore > bestMajorScore { bestMajorScore = majorScore }
            if minorScore > bestMinorScore { bestMinorScore = minorScore }
        }

        // Profile separation is small (relative keys share most pitch classes);
        // triad votes are a stronger direct read of major vs minor chords.
        let profileEvidence = min(max((bestMajorScore - bestMinorScore) * 20, -1), 1)
        let chordEvidence = min(max(chordBalance * 20, -1), 1)
        let tonality = min(max(0.55 * profileEvidence + 0.45 * chordEvidence, -1), 1)
        let isMajor = tonality >= 0
        let modeScores = isMajor ? majorScores : minorScores
        // The root is the mode-consistent rotation whose triad matched most
        // frames. The old best-profile rotation confused C major with G major
        // on I–IV–V–I because the dominant chord dominates raw chroma.
        var rotation = 0
        var bestRootScore = -Double.greatestFiniteMagnitude
        for candidate in 0..<12 {
            let score = modeScores[candidate] + 0.75 * rootShare[candidate]
            if score > bestRootScore {
                bestRootScore = score
                rotation = candidate
            }
        }
        let name = names[rotation] + (isMajor ? "" : "m")
        return (name, tonality)
    }

    // MARK: - Decoding

    /// Average the channels, cheaply low-pass, then decimate to the analysis rate.
    private static func mono(from buffer: AVAudioPCMBuffer,
                             step: Int,
                             channels: AVAudioChannelCount) -> [Float]? {
        guard let data = buffer.floatChannelData else { return nil }
        let frames = Int(buffer.frameLength)
        guard frames > 0, channels > 0 else { return nil }
        let count = frames / step
        guard count > 0 else { return nil }
        var mono = [Float](repeating: 0, count: count)

        let gain = 1 / Float(channels)
        for index in 0..<count {
            let source = index * step
            var sum: Float = 0
            for channel in 0..<Int(channels) {
                let pointer = data[channel]
                if step == 1 {
                    sum += pointer[source]
                } else {
                    sum += (pointer[source] + pointer[min(source + 1, frames - 1)]) * 0.5
                }
            }
            mono[index] = sum * gain
        }
        return mono
    }
}
