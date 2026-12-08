import Foundation
import Testing

@testable import FreeWhisperKit

@Suite("Auto-record policy")
struct AutoRecordPolicyTests {
    @Test("the threshold is two minutes")
    func threshold() {
        #expect(AutoRecordPolicy.minimumKeptDuration == 120)
    }

    @Test("a short recording is discarded")
    func shortIsDiscarded() {
        #expect(!AutoRecordPolicy.keeps(duration: 0))
        #expect(!AutoRecordPolicy.keeps(duration: 45))
        #expect(!AutoRecordPolicy.keeps(duration: 119.9))
    }

    @Test("two minutes or longer is kept")
    func longIsKept() {
        #expect(AutoRecordPolicy.keeps(duration: 120))
        #expect(AutoRecordPolicy.keeps(duration: 3600))
    }

    @Test("a broken duration keeps the audio rather than deleting it")
    func brokenDurationKeeps() {
        #expect(AutoRecordPolicy.keeps(duration: .nan))
        #expect(AutoRecordPolicy.keeps(duration: .infinity))
        #expect(AutoRecordPolicy.keeps(duration: -30))
    }
}
