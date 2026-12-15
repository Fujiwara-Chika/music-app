import SwiftUI
import AppKit
import QuartzCore

/// Hosts the live spectrum NSView. The SwiftUI wrapper only forwards the
/// play/visibility state; every display frame is driven by CADisplayLink inside
/// the view at the screen's maximum refresh rate (144 Hz on the primary
/// display here), so no SwiftUI body or Canvas transaction runs per frame.
struct SpectrumDisplayView: NSViewRepresentable {
    let bands: SpectrumBands
    let playing: Bool
    let animating: Bool

    func makeNSView(context: Context) -> SpectrumDisplayNSView {
        SpectrumDisplayNSView(bands: bands)
    }

    func updateNSView(_ view: SpectrumDisplayNSView, context: Context) {
        view.update(playing: playing, animating: animating)
    }
}

@MainActor
final class SpectrumDisplayNSView: NSView {
    private let bands: SpectrumBands
    private let meter = SpectrumMeterModel()
    private var link: CADisplayLink?
    private var playing = false
    private var animating = false

    init(bands: SpectrumBands) {
        self.bands = bands
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        link?.invalidate()
    }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            setupDisplayLink()
        } else {
            teardownDisplayLink()
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        configureFrameRate()
    }

    func update(playing: Bool, animating: Bool) {
        if !playing && self.playing {
            meter.reset()
            needsDisplay = true
        }
        self.playing = playing
        self.animating = animating
        if animating && link == nil { setupDisplayLink() }
        link?.isPaused = !animating
        if !animating { needsDisplay = true }
    }

    private func setupDisplayLink() {
        guard link == nil else {
            configureFrameRate()
            return
        }
        let l = displayLink(target: self, selector: #selector(step(_:)))
        configureFrameRate(l)
        l.add(to: .main, forMode: .common)
        l.isPaused = !animating
        link = l
    }

    private func teardownDisplayLink() {
        link?.invalidate()
        link = nil
    }

    private func configureFrameRate(_ target: CADisplayLink? = nil) {
        guard let link = target ?? link else { return }
        let screenFPS = Double(window?.screen?.maximumFramesPerSecond
            ?? NSScreen.main?.maximumFramesPerSecond ?? 60)
        let maximum = Float(max(1, screenFPS))
        link.preferredFrameRateRange = CAFrameRateRange(
            minimum: min(60, maximum), maximum: maximum, preferred: maximum)
    }

    @objc private func step(_ link: CADisplayLink) {
        guard animating else { return }
        meter.advance(now: Date(), targets: bands.values)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        SpectrumCGRenderer.draw(context, size: bounds.size,
                               levels: meter.levels, peaks: meter.peaks)
    }
}

/// CoreGraphics LED renderer: row-batched plain rectangles (no rounded-corner
/// path flattening), fractional top cells and continuous peak caps.
enum SpectrumCGRenderer {
    static func draw(_ context: CGContext, size: CGSize, levels: [CGFloat], peaks: [CGFloat]) {
        let height = size.height
        let width = size.width
        guard height > 4, width > 4 else { return }
        // Crisp LED cells: antialiasing turns the rect blitter into an expensive
        // edge-coverage renderer for every small cell.
        context.setShouldAntialias(false)
        context.setAllowsAntialiasing(false)

        let columns = SpectrumStyle.columns
        let pitch = width / CGFloat(columns)
        let cells = max(1, Int(height / SpectrumStyle.cellPitch))
        let layout = SpectrumGeometry.layout(levels: levels, peaks: peaks, cells: cells)

        var xs = [CGFloat](repeating: 0, count: columns)
        for column in 0..<columns {
            xs[column] = CGFloat(column) * pitch + (pitch - SpectrumStyle.barWidth) / 2
        }
        var colors: [(r: CGFloat, g: CGFloat, b: CGFloat)] = []
        colors.reserveCapacity(cells)
        for cell in 0..<cells {
            colors.append(SpectrumStyle.colorComponents(at: (CGFloat(cell) + 0.5) / CGFloat(cells)))
        }

        var rowRects: [CGRect] = []
        rowRects.reserveCapacity(columns)
        for row in 0..<cells {
            rowRects.removeAll(keepingCapacity: true)
            let y = height - CGFloat(row + 1) * SpectrumStyle.cellPitch
            for column in 0..<columns where row < layout.fullCells[column] {
                rowRects.append(CGRect(x: xs[column], y: y, width: SpectrumStyle.barWidth,
                                       height: SpectrumStyle.cellHeight))
            }
            if !rowRects.isEmpty {
                let c = colors[row]
                context.setFillColor(red: c.r, green: c.g, blue: c.b, alpha: 1)
                context.fill(rowRects)
            }
        }

        for column in 0..<columns {
            let x = xs[column]
            let full = layout.fullCells[column]
            let frac = layout.partial[column]
            if frac > 0.001, full < cells {
                let row = full
                let y = height - CGFloat(row + 1) * SpectrumStyle.cellPitch
                let c = colors[row]
                context.setFillColor(red: c.r, green: c.g, blue: c.b, alpha: frac)
                context.fill(CGRect(x: x, y: y, width: SpectrumStyle.barWidth,
                                    height: SpectrumStyle.cellHeight))
            }
            if let peakPos = layout.peakPositions[column] {
                let y = height - peakPos * SpectrumStyle.cellPitch
                let fraction = min(1, max(0, (peakPos - 0.5) / CGFloat(cells)))
                let c = SpectrumStyle.colorComponents(at: fraction)
                context.setFillColor(red: c.r, green: c.g, blue: c.b, alpha: 0.55)
                context.fill(CGRect(x: x, y: y, width: SpectrumStyle.barWidth,
                                    height: SpectrumStyle.cellHeight))
            }
        }
    }
}
