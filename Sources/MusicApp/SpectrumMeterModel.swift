import Foundation
import SwiftUI

/// Per-frame display ballistics for the LED meter. Analysis produces raw
/// targets at ~30 Hz; the view calls `advance` every display refresh (~60 fps)
/// with the elapsed time so attack/release and peak-hold motion are time-based
/// and independent of the analysis cadence.
@MainActor
final class SpectrumMeterModel: ObservableObject {
    static let attackTau: TimeInterval = 0.018
    static let releaseTau: TimeInterval = 0.24
    static let peakHold: TimeInterval = 0.7
    static let peakFallAcceleration: CGFloat = 1.1
    static let maxStep: TimeInterval = 0.05

    private(set) var levels: [CGFloat]
    private(set) var peaks: [CGFloat]
    private var hold: [TimeInterval]
    private var fallSpeed: [CGFloat]
    private var lastTime: Date?
    private let columns: Int

    init(columns: Int = SpectrumAnalyzer.bandCount) {
        self.columns = columns
        levels = Array(repeating: 0, count: columns)
        peaks = Array(repeating: 0, count: columns)
        hold = Array(repeating: 0, count: columns)
        fallSpeed = Array(repeating: 0, count: columns)
    }

    func reset() {
        levels = Array(repeating: 0, count: columns)
        peaks = Array(repeating: 0, count: columns)
        hold = Array(repeating: 0, count: columns)
        fallSpeed = Array(repeating: 0, count: columns)
        lastTime = nil
        // Redraw even when the TimelineView is paused (e.g. after Stop) so the
        // meter visibly flattens instead of keeping its last lit frame.
        objectWillChange.send()
    }

    func advance(now: Date, targets: [CGFloat]) {
        guard let last = lastTime else {
            // First frame adopts the current targets so the meter does not
            // sweep up from zero when it appears.
            lastTime = now
            for index in 0..<columns {
                let target = index < targets.count ? min(1, max(0, targets[index])) : 0
                levels[index] = target
                peaks[index] = target
                hold[index] = Self.peakHold
                fallSpeed[index] = 0
            }
            return
        }
        lastTime = now
        let dt = min(max(now.timeIntervalSince(last), 0), Self.maxStep)
        guard dt > 0 else { return }
        step(dt: dt, targets: targets)
    }

    private func step(dt: TimeInterval, targets: [CGFloat]) {
        let attack = CGFloat(1 - exp(-dt / Self.attackTau))
        let release = CGFloat(1 - exp(-dt / Self.releaseTau))
        for index in 0..<columns {
            let target = index < targets.count ? min(1, max(0, targets[index])) : 0
            let current = levels[index]
            levels[index] = current + (target - current) * (target > current ? attack : release)
            if levels[index] >= peaks[index] {
                peaks[index] = levels[index]
                hold[index] = Self.peakHold
                fallSpeed[index] = 0
            } else if hold[index] > 0 {
                hold[index] = max(0, hold[index] - dt)
            } else {
                fallSpeed[index] += Self.peakFallAcceleration * CGFloat(dt)
                peaks[index] = max(levels[index], peaks[index] - fallSpeed[index] * CGFloat(dt))
            }
        }
    }
}
