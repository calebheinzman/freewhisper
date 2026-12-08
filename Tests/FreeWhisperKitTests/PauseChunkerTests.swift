import Foundation
import Testing

@testable import FreeWhisperKit

@Suite("Pause chunker")
struct PauseChunkerTests {
    /// A tone at full level with silent gaps at the given seconds.
    private func speech(seconds: Double, gapsAt gaps: [Double], rate: Int = 1_000) -> [Float] {
        var samples = [Float](repeating: 0.5, count: Int(seconds * Double(rate)))
        for gap in gaps {
            let start = Int(gap * Double(rate))
            for i in start..<min(samples.count, start + rate / 5) { samples[i] = 0 }
        }
        return samples
    }

    private func covers(_ ranges: [Range<Int>], count: Int) -> Bool {
        guard ranges.first?.lowerBound == 0, ranges.last?.upperBound == count else { return false }
        return zip(ranges, ranges.dropFirst()).allSatisfy { $0.upperBound == $1.lowerBound }
    }

    @Test("audio under the limit is one piece")
    func shortIsOnePiece() {
        let samples = speech(seconds: 8, gapsAt: [4])
        let ranges = PauseChunker.ranges(of: samples, sampleRate: 1_000, maxSeconds: 10, searchSeconds: 3)
        #expect(ranges == [0..<samples.count])
    }

    @Test("empty audio has no pieces")
    func emptyHasNone() {
        #expect(PauseChunker.ranges(of: [], maxSeconds: 10, searchSeconds: 3).isEmpty)
    }

    @Test("the cut lands in the pause, not at the limit")
    func cutsAtPause() {
        // Pause at 8.0–8.2 s, inside the 7–10 s search window before the limit.
        let samples = speech(seconds: 15, gapsAt: [8])
        let ranges = PauseChunker.ranges(of: samples, sampleRate: 1_000, maxSeconds: 10, searchSeconds: 3)
        #expect(ranges.count == 2)
        let cut = ranges[0].upperBound
        #expect(cut >= 8_000 && cut <= 8_200)
        #expect(covers(ranges, count: samples.count))
    }

    @Test("pieces never exceed the limit and cover every sample")
    func boundedAndContiguous() {
        let samples = speech(seconds: 95, gapsAt: [9, 17.5, 33, 41, 70])
        let ranges = PauseChunker.ranges(of: samples, sampleRate: 1_000, maxSeconds: 10, searchSeconds: 4)
        #expect(covers(ranges, count: samples.count))
        #expect(ranges.allSatisfy { $0.count <= 10_000 })
    }

    /// Silence everywhere means every block ties. Without the half-limit floor
    /// on the search window, a run of silence could cut pieces down to slivers.
    @Test("silence does not shred the audio into slivers")
    func silenceKeepsPiecesLong() {
        let samples = [Float](repeating: 0, count: 60_000)
        let ranges = PauseChunker.ranges(of: samples, sampleRate: 1_000, maxSeconds: 10, searchSeconds: 30)
        #expect(covers(ranges, count: samples.count))
        #expect(ranges.dropLast().allSatisfy { $0.count >= 5_000 })
    }
}
