import Foundation

// MARK: - Features

/// What we measure about a track to place it on the mood map.
///
/// Sony's "12 TONE ANALYSIS" is closed, so this is our own reading of the same
/// idea: a rhythm feature (tempo), an emotional/modal feature (valence) and a
/// loudness feature (energy), computed offline from a few 20 second windows of
/// the file.
struct MoodFeatures: Codable, Hashable {
    /// Beats per minute, 60…200 after half/double disambiguation.
    var tempo: Double
    /// -1 = dark / minor / dull … +1 = bright / major / shiny.
    var valence: Double
    /// 0…1, loudness on a dB scale.
    var energy: Double
    /// Dominant key as "C", "Am" … — shown in the tooltip, not used for channels.
    var key: String
    /// Analysis algorithm version; nil for snapshots written by the old
    /// Krumhansl-only build so a launch can re-analyse them in the background.
    var version: Int? = nil

    /// 0…1 on a log scale from 60 to 200 BPM: the horizontal axis of the map.
    /// No detectable beat (0) sits in the middle rather than at "slowest".
    var tempoPosition: Double {
        guard tempo > 0 else { return 0.5 }
        let low = 60.0, high = 200.0
        let clamped = min(max(tempo, low), high)
        return log(clamped / low) / log(high / low)
    }

    /// Where the point lands on the vertical axis, -1…+1.
    ///
    /// The new mode evidence is bimodal (minor below 0, major above), so 0.48
    /// puts the p05/p95 band near ±0.8 without hard-clamping most tracks.
    var valencePosition: Double {
        let stretched = valence / 0.48
        return min(max(stretched, -1), 1)
    }
}

// MARK: - Channels

/// The eight "channels" of the mood map. The names follow the Walkman's SensMe
/// channels; each is an anchor in (tempo, valence, energy) and a track goes to
/// the nearest one, so every track lands in exactly one channel.
enum MoodChannel: String, CaseIterable, Identifiable, Codable {
    case morning, daytime, evening, night, workout, relax, emotional, upbeat

    var id: String { rawValue }

    var title: String {
        switch self {
        case .morning:   return "清晨"
        case .daytime:   return "白天"
        case .evening:   return "傍晚"
        case .night:     return "深夜"
        case .workout:   return "运动"
        case .relax:     return "放松"
        case .emotional: return "抒情"
        case .upbeat:    return "欢快"
        }
    }

    var systemImage: String {
        switch self {
        case .morning:   return "sunrise"
        case .daytime:   return "sun.max"
        case .evening:   return "sunset"
        case .night:     return "moon.stars"
        case .workout:   return "figure.run"
        case .relax:     return "leaf"
        case .emotional: return "heart"
        case .upbeat:    return "party.popper"
        }
    }

    /// Where the channel's region sits on the (tempo, valence) map. Classification
    /// below also uses energy, so these are the 2-D centres of the clusters.
    var anchor: (x: Double, y: Double) {
        switch self {
        case .morning:   return (0.43,  0.67)
        case .daytime:   return (0.64,  0.62)
        case .evening:   return (0.66, -0.63)
        case .night:     return (0.41, -0.50)
        case .workout:   return (0.79, -0.33)
        case .relax:     return (0.55,  0.58)
        case .emotional: return (0.52, -0.62)
        case .upbeat:    return (0.82,  0.67)
        }
    }

    /// Region rules on the same three features. Nearest-anchor Voronoi left
    /// relax/emotional/night almost empty because the valence distribution is
    /// bimodal and loudness separates quiet ballads from energetic ones:
    /// - slow + dark: night, or emotional when loud enough to belt
    /// - fast: workout unless very bright and not at maximum energy (upbeat)
    /// - quiet non-fast: relax
    /// - other dark: evening; slow bright: morning; medium bright: daytime
    static func classify(_ features: MoodFeatures) -> MoodChannel {
        let tempo = features.tempoPosition
        let valence = features.valencePosition
        let energy = features.energy

        if tempo >= 0.72 {
            if energy >= 0.80, valence < 0.55 { return .workout }
            if valence >= 0.05 { return .upbeat }
            return energy >= 0.75 ? .workout : .evening
        }
        if energy < 0.66, tempo < 0.66 { return .relax }
        if tempo < 0.54, valence < 0.05 {
            return energy >= 0.82 ? .emotional : .night
        }
        if valence < 0.05 {
            return energy >= 0.84 ? .emotional : .evening
        }
        return tempo < 0.56 ? .morning : .daytime
    }
}
