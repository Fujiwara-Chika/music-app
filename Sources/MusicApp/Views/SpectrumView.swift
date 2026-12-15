import SwiftUI

/// The 56-bar LED spectrum strip along the bottom of the now-playing panel.
///
/// Live rendering is a CADisplayLink-driven NSView (display refresh rate,
/// highest available) drawing with CoreGraphics; the offscreen ImageRenderer
/// path keeps a static SwiftUI Canvas because ImageRenderer cannot host AppKit
/// views.
struct SpectrumView: View {
    @EnvironmentObject private var bands: SpectrumBands
    @EnvironmentObject private var cursor: PlaybackCursor

    var body: some View {
        if RenderMode.isOffscreen {
            Canvas { context, size in
                let levels = (0..<SpectrumStyle.columns).map { index in
                    index < bands.values.count ? min(1, max(0, bands.values[index])) : 0
                }
                let cells = max(1, Int(size.height / SpectrumStyle.cellPitch))
                let layout = SpectrumGeometry.layout(
                    levels: levels,
                    peaks: Array(repeating: 0, count: SpectrumStyle.columns),
                    cells: cells
                )
                Self.drawOffscreen(&context, size: size, layout: layout, cells: cells)
            }
        } else {
            SpectrumDisplayView(bands: bands,
                                playing: cursor.isPlaying,
                                animating: cursor.isPlaying && bands.isVisible && bands.isAppActive)
        }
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
