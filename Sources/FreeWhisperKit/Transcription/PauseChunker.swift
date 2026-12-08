import Foundation

/// Splits audio into pieces that end in pauses.
///
/// For engines that return text with no timings at all. Such an engine says
/// what was said in a clip but not when, so the only timing a transcript can
/// carry is the clip's own span — and for a meeting, where speaker labels are
/// placed by time, the clips have to be short enough for a span to be worth
/// labelling. Cutting at the quietest moment near each limit, rather than at a
/// fixed stride, keeps a word from being sliced in half at the seam, which no
/// model can recover from on either side.
///
/// Pure: samples in, ranges out. No model, no file.
enum PauseChunker {
    /// The span over which loudness is compared when looking for a pause.
    /// 100 ms: shorter finds the gap between two syllables, longer misses a
    /// breath between sentences.
    static let blockSeconds: Double = 0.1

    /// - Parameters:
    ///   - maxSeconds: no piece is longer than this.
    ///   - searchSeconds: how far back from each limit to look for a pause.
    ///     Clamped to half of `maxSeconds`, so every piece but the last is at
    ///     least that long and a run of near-silence cannot shred the audio
    ///     into slivers.
    /// - Returns: contiguous, non-overlapping ranges that cover every sample.
    static func ranges(
        of samples: [Float],
        sampleRate: Int = 16_000,
        maxSeconds: Double,
        searchSeconds: Double
    ) -> [Range<Int>] {
        guard !samples.isEmpty else { return [] }
        let maxSamples = max(1, Int(maxSeconds * Double(sampleRate)))
        let searchSamples = min(
            Int(searchSeconds * Double(sampleRate)),
            maxSamples / 2
        )
        let block = max(1, Int(blockSeconds * Double(sampleRate)))

        var ranges: [Range<Int>] = []
        var start = 0
        while samples.count - start > maxSamples {
            let limit = start + maxSamples
            let cut = quietestPoint(
                in: samples,
                from: limit - searchSamples,
                to: limit,
                block: block
            )
            ranges.append(start..<cut)
            start = cut
        }
        ranges.append(start..<samples.count)
        return ranges
    }

    /// The middle of the quietest block inside `from..<to`, or `to` when the
    /// window is too small to hold a block.
    ///
    /// Energy is the mean square, compared rather than converted to decibels:
    /// only the ordering matters. Ties go to the latest block, which keeps
    /// pieces as long as the limit allows.
    static func quietestPoint(in samples: [Float], from: Int, to: Int, block: Int) -> Int {
        let lower = max(0, from)
        let upper = min(samples.count, to)
        guard upper - lower >= block else { return upper }

        var bestStart = upper - block
        var bestEnergy = Float.greatestFiniteMagnitude
        var blockStart = upper - block
        while blockStart >= lower {
            var energy: Float = 0
            for index in blockStart..<(blockStart + block) {
                energy += samples[index] * samples[index]
            }
            if energy < bestEnergy {
                bestEnergy = energy
                bestStart = blockStart
            }
            blockStart -= block
        }
        return bestStart + block / 2
    }
}
