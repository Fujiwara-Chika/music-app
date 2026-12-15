import SwiftUI

/// The 56-bar LED spectrum strip along the bottom of the now-playing panel.
///
/// Live rendering uses `SpectrumDisplayView` (MTKView + Metal fragment shader,
/// capped at 60 fps). Offscreen ImageRenderer renders, and machines where Metal
/// setup fails, use the SwiftUI Canvas fallback instead.
struct SpectrumView: View {
    @EnvironmentObject private var bands: SpectrumBands
    @EnvironmentObject private var cursor: PlaybackCursor

    private var isAnimating: Bool {
        cursor.isPlaying && bands.isVisible && bands.isAppActive && bands.isAnalyzable
    }

    var body: some View {
        if RenderMode.isOffscreen {
            Canvas { context, size in
                Self.drawLevels(&context, size: size, values: bands.values)
            }
        } else if bands.renderingUnavailable {
            TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !isAnimating)) { _ in
                Canvas { context, size in
                    Self.drawLevels(&context, size: size, values: bands.values)
                }
            }
        } else {
            SpectrumDisplayView(bands: bands,
                                playing: cursor.isPlaying,
                                animating: isAnimating)
        }
    }

    private static func drawLevels(_ context: inout GraphicsContext, size: CGSize,
                                   values: [CGFloat]) {
        let levels = (0..<SpectrumStyle.columns).map { index in
            index < values.count ? min(1, max(0, values[index])) : 0
        }
        let cells = max(1, Int(size.height / SpectrumStyle.cellPitch))
        let layout = SpectrumGeometry.layout(
            levels: levels,
            peaks: Array(repeating: 0, count: SpectrumStyle.columns),
            cells: cells
        )
        drawOffscreen(&context, size: size, layout: layout, cells: cells)
    }

    private static func drawOffscreen(_ context: inout GraphicsContext, size: CGSize,
                                      layout: SpectrumBarLayout, cells: Int) {
        let height = size.height
        guard height > 4, size.width > 4 else { return }
        let pitch = size.width / CGFloat(SpectrumStyle.columns)
        var cellColors: [Color] = []
        cellColors.reserveCapacity(cells)
        for cell in 0..<cells {
            cellColors.append(SpectrumStyle.color(at: (CGFloat(cell) + 0.5) / CGFloat(cells)))
        }
        for cell in 0..<cells {
            let y = height - CGFloat(cell + 1) * SpectrumStyle.cellPitch
            var path = Path()
            var partialPath = Path()
            for column in 0..<SpectrumStyle.columns {
                let x = CGFloat(column) * pitch + (pitch - SpectrumStyle.barWidth) / 2
                let rect = CGRect(x: x, y: y, width: SpectrumStyle.barWidth,
                                  height: SpectrumStyle.cellHeight)
                if cell < layout.fullCells[column] {
                    path.addRect(rect)
                } else if cell == layout.fullCells[column] && layout.partial[column] > 0.001 {
                    partialPath.addRect(rect)
                }
            }
            if !path.isEmpty {
                context.fill(path, with: .color(cellColors[cell]))
            }
            if !partialPath.isEmpty {
                context.fill(partialPath, with: .color(cellColors[cell].opacity(0.6)))
            }
        }
    }
}
