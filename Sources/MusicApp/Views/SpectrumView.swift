import SwiftUI

/// The 56-bar spectrum strip along the bottom of the now-playing panel.
///
/// The reference draws a segmented LED meter: every bar is a stack of 1pt-tall
/// cells with a sub-pixel gap between them, coloured by their absolute height in
/// the strip (teal at the bottom, green in the middle, amber at the top), plus a
/// detached peak-hold cell floating above the bar. The bars are smoothed in the
/// display loop (`SpectrumMeterModel`, ~60 fps) and drawn in one `Canvas` pass
/// batched per row so the cell grid stays pixel crisp without a thousand fills.
struct SpectrumView: View {
    @EnvironmentObject private var bands: SpectrumBands
    @EnvironmentObject private var cursor: PlaybackCursor
    @StateObject private var meter = SpectrumMeterModel()

    private var paused: Bool { !cursor.isPlaying || !bands.isVisible }

    var body: some View {
        Group {
            if RenderMode.isOffscreen {
                Canvas { context, size in
                    let levels = Self.clamped(bands.values)
                    Self.draw(context: &context, size: size, levels: levels,
                              peaks: Array(repeating: 0, count: Spectrum.columns))
                }
            } else {
                TimelineView(.animation(minimumInterval: nil, paused: paused)) { timeline in
                    Canvas { context, size in
                        meter.advance(now: timeline.date, targets: bands.values)
                        Self.draw(context: &context, size: size,
                                  levels: meter.levels, peaks: meter.peaks)
                    }
                }
            }
        }
        .onChange(of: cursor.isPlaying) { _, playing in
            if !playing { meter.reset() }
        }
    }

    // MARK: - Geometry

    private enum Spectrum {
        static let columns = 56
        static let barWidth: CGFloat = 2.6
        static let cellHeight: CGFloat = 1.25
        static let cellPitch: CGFloat = 1.6

        /// Bottom → top colour ramp, sampled from the reference.
        static let ramp: [(stop: CGFloat, color: (CGFloat, CGFloat, CGFloat))] = [
            (0.00, (0.18, 0.55, 0.53)),
            (0.40, (0.34, 0.64, 0.37)),
            (0.62, (0.60, 0.72, 0.26)),
            (0.82, (0.86, 0.69, 0.20))
        ]

        static func color(at fraction: CGFloat) -> Color {
            let f = min(1, max(0, fraction))
            for index in 1..<ramp.count where f <= ramp[index].stop {
                let lower = ramp[index - 1]
                let upper = ramp[index]
                let span = upper.stop - lower.stop
                let t = span > 0 ? (f - lower.stop) / span : 0
                return Color(
                    red: lower.color.0 + (upper.color.0 - lower.color.0) * t,
                    green: lower.color.1 + (upper.color.1 - lower.color.1) * t,
                    blue: lower.color.2 + (upper.color.2 - lower.color.2) * t
                )
            }
            let last = ramp[ramp.count - 1].color
            return Color(red: last.0, green: last.1, blue: last.2)
        }
    }

    private static func clamped(_ values: [CGFloat]) -> [CGFloat] {
        (0..<Spectrum.columns).map { index in
            index < values.count ? min(1, max(0, values[index])) : 0
        }
    }

    /// Draws the LED grid in row batches: one filled `Path` per cell row for the
    /// lit cells and one for the detached peak cells, so a frame costs ~22 fills
    /// instead of one path per cell per bar.
    private static func draw(context: inout GraphicsContext, size: CGSize,
                             levels: [CGFloat], peaks: [CGFloat]) {
        let height = size.height
        guard height > 4, size.width > 4 else { return }
        let pitch = size.width / CGFloat(Spectrum.columns)
        let cells = max(1, Int(height / Spectrum.cellPitch))

        var cellColors: [Color] = []
        cellColors.reserveCapacity(cells)
        for cell in 0..<cells {
            let fraction = (CGFloat(cell) + 0.5) / CGFloat(cells)
            cellColors.append(Spectrum.color(at: fraction))
        }

        var lit = [Int](repeating: 0, count: Spectrum.columns)
        var peakCells = [Int](repeating: -1, count: Spectrum.columns)
        for column in 0..<Spectrum.columns {
            let value = column < levels.count ? min(1, max(0, levels[column])) : 0
            let count = Int((min(1, value * 1.06) * CGFloat(cells)).rounded())
            lit[column] = min(cells, max(0, count))

            let peak = column < peaks.count ? min(1, max(0, peaks[column])) : 0
            if peak > value + 0.02 {
                peakCells[column] = min(cells - 1, Int((peak * CGFloat(cells)).rounded()))
            }
        }

        let corner = CGSize(width: 0.35, height: 0.35)
        for cell in 0..<cells {
            let y = height - CGFloat(cell + 1) * Spectrum.cellPitch

            var litPath = Path()
            var peakPath = Path()
            for column in 0..<Spectrum.columns {
                let x = CGFloat(column) * pitch + (pitch - Spectrum.barWidth) / 2
                let rect = CGRect(x: x, y: y, width: Spectrum.barWidth, height: Spectrum.cellHeight)
                if cell < lit[column] {
                    litPath.addRoundedRect(in: rect, cornerSize: corner)
                }
                if peakCells[column] == cell {
                    peakPath.addRoundedRect(in: rect, cornerSize: corner)
                }
            }
            if !litPath.isEmpty {
                context.fill(litPath, with: .color(cellColors[cell]))
            }
            if !peakPath.isEmpty {
                context.fill(peakPath, with: .color(cellColors[cell].opacity(0.55)))
            }
        }
    }
}
