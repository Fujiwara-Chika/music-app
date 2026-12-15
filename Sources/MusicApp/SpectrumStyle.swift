import SwiftUI
import CoreGraphics

/// Shared geometry and colour ramp for the LED spectrum, used by the Metal
/// renderer (its shader source interpolates these values), the offscreen
/// SwiftUI Canvas, and the Metal-unavailable Canvas fallback.
enum SpectrumStyle {
    static let columns = 56
    static let barWidth: CGFloat = 2.6
    static let cellHeight: CGFloat = 1.25
    static let cellPitch: CGFloat = 1.6

    /// Bottom -> top colour ramp, sampled from the reference.
    static let ramp: [(stop: CGFloat, color: (CGFloat, CGFloat, CGFloat))] = [
        (0.00, (0.18, 0.55, 0.53)),
        (0.40, (0.34, 0.64, 0.37)),
        (0.62, (0.60, 0.72, 0.26)),
        (0.82, (0.86, 0.69, 0.20))
    ]

    static func colorComponents(at fraction: CGFloat) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
        let f = min(1, max(0, fraction))
        for index in 1..<ramp.count where f <= ramp[index].stop {
            let lower = ramp[index - 1]
            let upper = ramp[index]
            let span = upper.stop - lower.stop
            let t = span > 0 ? (f - lower.stop) / span : 0
            return (
                lower.color.0 + (upper.color.0 - lower.color.0) * t,
                lower.color.1 + (upper.color.1 - lower.color.1) * t,
                lower.color.2 + (upper.color.2 - lower.color.2) * t
            )
        }
        let last = ramp[ramp.count - 1].color
        return (last.0, last.1, last.2)
    }

    static func color(at fraction: CGFloat) -> Color {
        let c = colorComponents(at: fraction)
        return Color(red: c.r, green: c.g, blue: c.b)
    }
}

struct SpectrumBarLayout: Equatable {
    let fullCells: [Int]
    let partial: [CGFloat]
    let peakPositions: [CGFloat?]
}

/// Sub-cell layout for the LED bars: the fractional part of the height becomes
/// an opacity on the next cell, and the peak cap carries a continuous vertical
/// position so it glides between cells instead of snapping.
enum SpectrumGeometry {
    static func layout(levels: [CGFloat], peaks: [CGFloat], cells: Int) -> SpectrumBarLayout {
        let columns = SpectrumStyle.columns
        let cellCount = max(1, cells)
        var full = [Int](repeating: 0, count: columns)
        var partial = [CGFloat](repeating: 0, count: columns)
        var peakPositions = [CGFloat?](repeating: nil, count: columns)
        for column in 0..<columns {
            let value = column < levels.count ? min(1, max(0, levels[column])) : 0
            let levelCells = min(1, value * 1.06) * CGFloat(cellCount)
            let fullCells = min(cellCount, Int(levelCells.rounded(.down)))
            full[column] = fullCells
            partial[column] = levelCells - CGFloat(fullCells)
            let peak = column < peaks.count ? min(1, max(0, peaks[column])) : 0
            if peak > value + 0.02 {
                peakPositions[column] = peak * CGFloat(cellCount)
            }
        }
        return SpectrumBarLayout(fullCells: full, partial: partial, peakPositions: peakPositions)
    }
}
