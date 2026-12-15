import SwiftUI
import MetalKit
import QuartzCore
import Foundation

/// Live spectrum renderer. A fullscreen Metal fragment shader draws the whole
/// 56-column LED grid from a tiny value buffer, so the CPU only advances the
/// meter and copies ~112 floats per frame. MTKView's frame rate is capped at
/// 60 Hz to match the analysis cadence rather than chasing the display's
/// maximum refresh rate (144 Hz here), cutting Metal submissions and window
/// compositing. It pauses whenever the spectrum is not animating (background,
/// occluded, paused/stopped).
struct SpectrumDisplayView: NSViewRepresentable {
    let bands: SpectrumBands
    let playing: Bool
    let animating: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(bands: bands)
    }

    func makeNSView(context: Context) -> SpectrumMTKView {
        let view = SpectrumMTKView()
        view.device = context.coordinator.mtlDevice
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        view.framebufferOnly = true
        view.enableSetNeedsDisplay = false
        view.isPaused = true
        view.autoResizeDrawable = true
        view.wantsLayer = true
        view.layer?.isOpaque = false
        view.layer?.backgroundColor = NSColor.clear.cgColor
        view.delegate = context.coordinator
        return view
    }

    func updateNSView(_ view: SpectrumMTKView, context: Context) {
        context.coordinator.update(view: view, playing: playing, animating: animating)
    }

    @MainActor
    final class Coordinator: NSObject, MTKViewDelegate {
        private let bands: SpectrumBands
        private let meter = SpectrumMeterModel()
        private enum SetupError: LocalizedError {
            case missingShaderFunction

            var errorDescription: String? {
                switch self {
                case .missingShaderFunction: return "shader function missing"
                }
            }
        }

        private let device: MTLDevice?
        private let commandQueue: MTLCommandQueue?
        private let pipeline: MTLRenderPipelineState?
        private let barsBuffer: MTLBuffer?
        private let isAvailable: Bool
        private var bars = [Float](repeating: 0, count: SpectrumStyle.columns * 2)
        private var playing = false
        private var animating = false

        var mtlDevice: MTLDevice? { device }

        init(bands: SpectrumBands) {
            self.bands = bands
            let device = MTLCreateSystemDefaultDevice()
            let queue = device?.makeCommandQueue()
            var pipeline: MTLRenderPipelineState?
            var failureReason: String?

            if let device {
                do {
                    let library = try device.makeLibrary(source: Self.shaderSource, options: nil)
                    guard let vertex = library.makeFunction(name: "spectrumVertex"),
                          let fragment = library.makeFunction(name: "spectrumFragment") else {
                        throw SetupError.missingShaderFunction
                    }
                    let descriptor = MTLRenderPipelineDescriptor()
                    descriptor.vertexFunction = vertex
                    descriptor.fragmentFunction = fragment
                    descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
                    pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
                } catch {
                    failureReason = "shader pipeline failed: \(error.localizedDescription)"
                }
            } else {
                failureReason = "no default Metal device"
            }

            let buffer = device?.makeBuffer(
                length: bars.count * MemoryLayout<Float>.stride,
                options: .storageModeShared)
            if failureReason == nil, queue == nil {
                failureReason = "command queue unavailable"
            }
            if failureReason == nil, pipeline == nil {
                failureReason = "shader pipeline unavailable"
            }
            if failureReason == nil, buffer == nil {
                failureReason = "bars buffer unavailable"
            }

            self.device = device
            self.commandQueue = queue
            self.pipeline = pipeline
            self.barsBuffer = buffer
            self.isAvailable = failureReason == nil
            super.init()

            if let failureReason {
                NSLog("Nocturne: spectrum Metal unavailable — %@", failureReason)
                let target = bands
                Task { @MainActor in target.renderingUnavailable = true }
            }
        }

        func update(view: SpectrumMTKView, playing: Bool, animating: Bool) {
            guard isAvailable else { return }
            if !playing && self.playing {
                meter.reset()
            }
            self.playing = playing
            self.animating = animating
            view.configureRefreshRate()
            if animating {
                if view.isPaused { view.isPaused = false }
            } else {
                if !view.isPaused { view.isPaused = true }
                if !playing, view.window != nil { view.draw() }
            }
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            guard let commandQueue, let pipeline, let barsBuffer, device != nil else { return }
            guard view.drawableSize.width > 0, view.drawableSize.height > 0 else { return }
            let scale = Float(view.window?.backingScaleFactor ?? 2)
            let width = Float(view.bounds.width)
            let height = Float(view.bounds.height)
            guard width > 4, height > 4 else { return }

            if animating {
                meter.advance(now: Date(), targets: bands.values)
            }
            let columns = SpectrumStyle.columns
            for index in 0..<columns {
                let level = index < meter.levels.count ? meter.levels[index] : 0
                let peak = index < meter.peaks.count ? meter.peaks[index] : 0
                bars[index] = Float(min(1, max(0, level)))
                bars[columns + index] = Float(min(1, max(0, peak)))
            }
            bars.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                memcpy(barsBuffer.contents(), base, raw.count)
            }

            let cells = max(1, floor(height / Float(SpectrumStyle.cellPitch)))
            var uniforms = SpectrumUniforms(
                sizeScale: SIMD4<Float>(width, height, scale, cells),
                columns: SIMD4<Float>(Float(columns), 0, 0, 0)
            )
            guard let pass = view.currentRenderPassDescriptor,
                  let drawable = view.currentDrawable,
                  let commandBuffer = commandQueue.makeCommandBuffer(),
                  let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
            encoder.setRenderPipelineState(pipeline)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<SpectrumUniforms>.stride, index: 0)
            encoder.setFragmentBuffer(barsBuffer, offset: 0, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()
            commandBuffer.present(drawable)
            commandBuffer.commit()
        }

        private static let shaderSource: String = {
            let stops = SpectrumStyle.ramp
            func f(_ value: CGFloat) -> String { String(format: "%.4f", Double(value)) }
            func c(_ color: (CGFloat, CGFloat, CGFloat)) -> String {
                "float3(\(f(color.0)), \(f(color.1)), \(f(color.2)))"
            }
            let s1 = stops[1].stop, s2 = stops[2].stop, s3 = stops[3].stop
            let c0 = c(stops[0].color), c1 = c(stops[1].color)
            let c2 = c(stops[2].color), c3 = c(stops[3].color)
            return #"""
        #include <metal_stdlib>
        using namespace metal;

        struct SpectrumUniforms {
            float4 sizeScale;   // x = width(pt), y = height(pt), z = scale, w = cells
            float4 columns;     // x = column count
        };

        struct VertexOut {
            float4 position [[position]];
        };

        vertex VertexOut spectrumVertex(uint vertexID [[vertex_id]]) {
            float2 positions[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
            VertexOut out;
            out.position = float4(positions[vertexID], 0.0, 1.0);
            return out;
        }

        float3 rampColor(float f) {
            f = clamp(f, 0.0, 1.0);
            if (f <= \#(f(s1))) {
                return mix(\#(c0), \#(c1), f / \#(f(s1)));
            } else if (f <= \#(f(s2))) {
                return mix(\#(c1), \#(c2), (f - \#(f(s1))) / \#(f(s2 - s1)));
            } else if (f <= \#(f(s3))) {
                return mix(\#(c2), \#(c3), (f - \#(f(s2))) / \#(f(s3 - s2)));
            }
            return \#(c3);
        }

        fragment float4 spectrumFragment(VertexOut in [[stage_in]],
                                         constant SpectrumUniforms &uniforms [[buffer(0)]],
                                         constant float *bars [[buffer(1)]]) {
            float width = uniforms.sizeScale.x;
            float height = uniforms.sizeScale.y;
            float scale = uniforms.sizeScale.z;
            float cells = uniforms.sizeScale.w;
            float columns = uniforms.columns.x;

            float2 point = in.position.xy / scale;
            if (point.x < 0.0 || point.y < 0.0 || point.x > width || point.y > height) {
                return float4(0.0);
            }

            const float cellPitch = \#(f(SpectrumStyle.cellPitch));
            const float cellHeight = \#(f(SpectrumStyle.cellHeight));
            const float barWidth = \#(f(SpectrumStyle.barWidth));
            float pitch = width / columns;
            int column = int(floor(point.x / pitch));
            if (column < 0 || column >= int(columns)) {
                return float4(0.0);
            }
            float localX = point.x - float(column) * pitch;
            if (localX < (pitch - barWidth) * 0.5 || localX > (pitch + barWidth) * 0.5) {
                return float4(0.0);
            }

            float fromBottom = height - point.y;
            float cellPos = fromBottom / cellPitch;
            float rowValue = floor(cellPos);
            float within = cellPos - rowValue;
            if (rowValue < 0.0 || rowValue >= cells) {
                return float4(0.0);
            }
            int row = int(rowValue);
            float cellStart = (cellPitch - cellHeight) / cellPitch;
            if (within < cellStart) {
                return float4(0.0);
            }

            float level = clamp(bars[column], 0.0, 1.0);
            float peak = clamp(bars[int(columns) + column], 0.0, 1.0);
            float levelCells = min(1.0, level * 1.06) * cells;
            float full = floor(levelCells);
            float frac = levelCells - full;

            float litAlpha = 0.0;
            if (float(row) < full) {
                litAlpha = 1.0;
            } else if (float(row) == full && frac > 0.001) {
                litAlpha = frac;
            }

            float peakAlpha = 0.0;
            float3 peakColor = float3(0.0);
            if (peak > level + 0.02) {
                float peakPos = peak * cells;
                float topFromBottom = peakPos * cellPitch;
                float bottomFromBottom = topFromBottom - cellHeight;
                if (fromBottom >= bottomFromBottom && fromBottom <= topFromBottom) {
                    peakAlpha = 0.55;
                    peakColor = rampColor(clamp((peakPos - 0.5) / cells, 0.0, 1.0));
                }
            }

            if (litAlpha <= 0.0 && peakAlpha <= 0.0) {
                return float4(0.0);
            }

            float3 litColor = rampColor((float(row) + 0.5) / cells);
            float outA = litAlpha;
            float3 outRGB = litColor * litAlpha;
            if (peakAlpha > 0.0) {
                outRGB = peakColor * peakAlpha + outRGB * (1.0 - peakAlpha);
                outA = peakAlpha + outA * (1.0 - peakAlpha);
            }
            // Premultiplied output for Core Animation compositing.
            return float4(outRGB, outA);
        }
        """#
        }()
    }
}

/// MTKView subclass that caps preferredFramesPerSecond at 60 Hz so rendering
/// matches the spectrum analysis cadence and avoids 120/144 Hz compositing.
final class SpectrumMTKView: MTKView {
    static let frameRateCap = 60

    static func cappedFrameRate(screenMaximum: Int) -> Int {
        min(frameRateCap, max(1, screenMaximum))
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        configureRefreshRate()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        configureRefreshRate()
    }

    func configureRefreshRate() {
        let screenMax = window?.screen?.maximumFramesPerSecond
            ?? NSScreen.main?.maximumFramesPerSecond ?? 60
        let target = Self.cappedFrameRate(screenMaximum: screenMax)
        if preferredFramesPerSecond != target {
            preferredFramesPerSecond = target
        }
    }
}

/// Layout of the fragment shader's uniform block; must match MSL byte for byte.
struct SpectrumUniforms {
    var sizeScale: SIMD4<Float>
    var columns: SIMD4<Float>
}
