import CoreGraphics
import Foundation

/// Builds a compact, static waveform for the timeline. The audio worker
/// decodes the file; the app only scales the levels it returns.
enum WaveformSampler {
    static func samples(for url: URL, count: Int = 140, worker: AudioWorker = .shared) async -> [CGFloat] {
        guard count > 0 else { return [] }
        let levels = await worker.waveform(for: url, buckets: count)
        return scaled(levels)
    }

    /// Normalises levels to the loudest bucket, with a visible minimum.
    static func scaled(_ levels: [Float]) -> [CGFloat] {
        guard !levels.isEmpty else { return [] }
        let peak = levels.max() ?? 0
        guard peak > 0 else { return levels.map { _ in 0.12 } }
        return levels.map { max(0.08, min(1, CGFloat($0 / peak))) }
    }
}
