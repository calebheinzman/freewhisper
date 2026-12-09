import Foundation
import Testing

@testable import FreeWhisperKit

@Suite("Silence stop policy")
struct SilenceStopPolicyTests {
    private let start = Date(timeIntervalSince1970: 1_000_000)
    private let quiet: Float = 0.001
    private let speech: Float = 0.05

    /// `#expect` cannot wrap a mutating call, so it goes through here.
    private func stop(_ policy: inout SilenceStopPolicy, micRMS: Float, systemRMS: Float, now: Date) -> Bool {
        policy.observe(micRMS: micRMS, systemRMS: systemRMS, now: now)
    }

    @Test("stops once both streams have been quiet for the timeout")
    func stopsAfterTimeout() {
        var policy = SilenceStopPolicy(timeout: 120, startedAt: start)
        #expect(!stop(&policy, micRMS: quiet, systemRMS: quiet, now: start.addingTimeInterval(119)))
        #expect(stop(&policy, micRMS: quiet, systemRMS: quiet, now: start.addingTimeInterval(120)))
    }

    @Test("sound on either stream restarts the clock")
    func eitherStreamCounts() {
        var policy = SilenceStopPolicy(timeout: 120, startedAt: start)
        #expect(!stop(&policy, micRMS: speech, systemRMS: quiet, now: start.addingTimeInterval(100)))
        #expect(!stop(&policy, micRMS: quiet, systemRMS: quiet, now: start.addingTimeInterval(200)))
        #expect(!stop(&policy, micRMS: quiet, systemRMS: speech, now: start.addingTimeInterval(210)))
        #expect(!stop(&policy, micRMS: quiet, systemRMS: quiet, now: start.addingTimeInterval(329)))
        #expect(stop(&policy, micRMS: quiet, systemRMS: quiet, now: start.addingTimeInterval(330)))
    }

    @Test("a room-noise floor is silence")
    func noiseFloorIsSilence() {
        var policy = SilenceStopPolicy(timeout: 60, startedAt: start)
        #expect(stop(&policy, micRMS: 0.003, systemRMS: 0, now: start.addingTimeInterval(60)))
    }

    @Test("a zero timeout never stops anything")
    func disabled() {
        var policy = SilenceStopPolicy(timeout: 0, startedAt: start)
        #expect(!policy.isEnabled)
        #expect(!stop(&policy, micRMS: 0, systemRMS: 0, now: start.addingTimeInterval(86_400)))
    }
}
