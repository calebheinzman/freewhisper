import AVFoundation
import Foundation
import Testing

@testable import FreeWhisperKit

/// What a recording looks like after the process died in the middle of it, and
/// what it takes to get a transcript out of it anyway.
@Suite("Recovering a recording the app died during")
struct CrashRecoveryTests {
    private func makeDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("fw-crash-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func writeTone(seconds: Double, to url: URL) throws {
        let frames = Int(seconds * AudioFormats.sampleRate)
        let samples = (0..<frames).map { 0.5 * sin(2 * Float.pi * 440 * Float($0) / Float(AudioFormats.sampleRate)) }
        try AudioLoader.write(samples, to: url)
    }

    /// Rewinds a finished WAV to the state AVAudioFile leaves it in until it is
    /// closed: every sample on disk, and both length fields still zero.
    private func unfinalize(_ url: URL) throws {
        var data = try Data(contentsOf: url)
        let riff = data.range(of: Data("RIFF".utf8))!.lowerBound
        let chunk = data.range(of: Data("data".utf8))!.lowerBound
        data.replaceSubrange((riff + 4)..<(riff + 8), with: Data(count: 4))
        data.replaceSubrange((chunk + 4)..<(chunk + 8), with: Data(count: 4))
        try data.write(to: url)
    }

    @Test("an unclosed WAV reads as empty, and repair gets every sample back")
    func repairsUnclosedHeader() throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("system-1514.wav")

        try writeTone(seconds: 2, to: url)
        try unfinalize(url)
        #expect(AudioLoader.duration(of: url) == 0)

        #expect(WAVHeaderRepair.repairIfNeeded(at: url))
        #expect(abs(AudioLoader.duration(of: url) - 2) < 0.01)
    }

    @Test("a healthy WAV is not touched")
    func leavesHealthyFileAlone() throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("mic.wav")

        try writeTone(seconds: 1, to: url)
        let before = try Data(contentsOf: url)
        #expect(!WAVHeaderRepair.repairIfNeeded(at: url))
        #expect(try Data(contentsOf: url) == before)
    }

    @Test("something that is not a WAV is not touched")
    func leavesOtherFilesAlone() throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("mic.wav")

        let junk = Data("definitely not audio, but long enough to have a header".utf8)
        try junk.write(to: url)
        #expect(!WAVHeaderRepair.repairIfNeeded(at: url))
        #expect(try Data(contentsOf: url) == junk)
    }

    /// The meeting this was written for: a 25-minute call whose last two
    /// pieces were opened by a restart moments before the process died.
    @Test("a dead last piece no longer fails the whole stream")
    func joinSurvivesDeadPiece() throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let paths = MeetingPaths(directory: directory)

        try writeTone(seconds: 3, to: paths.micAudio)
        // Created, header written, not one sample: AVAudioFile's state between
        // opening a file and the first write.
        let dead = directory.appendingPathComponent("mic-1515.wav")
        try writeTone(seconds: 0.01, to: dead)
        try unfinalize(dead)
        let truncated = try Data(contentsOf: dead).prefix(4096)
        try truncated.write(to: dead)

        let joined = try #require(try StreamJoiner.join(paths.segments(of: .microphone)))
        defer { joined.cleanUp() }
        #expect(abs(AudioLoader.duration(of: joined.url) - 3) < 0.05)
    }

    @Test("a cut-off piece with audio in it is repaired and joined, not dropped")
    func joinRecoversCutOffPiece() throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let paths = MeetingPaths(directory: directory)

        try writeTone(seconds: 3, to: paths.systemAudio)
        let cutOff = directory.appendingPathComponent("system-1514.wav")
        try writeTone(seconds: 1, to: cutOff)
        try unfinalize(cutOff)

        let joined = try #require(try StreamJoiner.join(paths.segments(of: .system)))
        defer { joined.cleanUp() }
        #expect(abs(AudioLoader.duration(of: joined.url) - 4) < 0.05)
    }

    @Test("launch repair fixes the audio and hands back what to transcribe")
    func storeRepairReturnsRecovered() throws {
        let root = makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)

        var (meeting, paths) = try store.createMeeting(detectedApp: "Slack", meetingKind: nil)
        meeting.status = .recording
        meeting.hasMicAudio = true
        try store.save(meeting)
        try writeTone(seconds: 2, to: paths.micAudio)
        try unfinalize(paths.micAudio)

        #expect(store.repairInterruptedMeetings() == [meeting.id])
        #expect(store.load(id: meeting.id)?.status == .awaitingTranscription)
        #expect(abs(AudioLoader.duration(of: paths.micAudio) - 2) < 0.01)

        // Once only: a second launch has nothing left to recover.
        #expect(store.repairInterruptedMeetings().isEmpty)
    }
}

@Suite("Catching a stream recorded at the wrong rate")
struct DeliveredRateCheckTests {
    /// Feeds `seconds` of callbacks of 512 frames each at `actualRate`.
    private func run(_ check: inout DeliveredRateCheck, actualRate: Double, seconds: Double) -> Double? {
        let frames = 512
        var now = 100.0
        var result: Double?
        while now < 100 + seconds {
            if let measured = check.record(frames: frames, atHostSeconds: now) { result = measured }
            now += Double(frames) / actualRate
        }
        return result
    }

    @Test("AirPods in a call, labelled as 48 kHz, are caught at 24 kHz")
    func catchesHalfRate() {
        var check = DeliveredRateCheck(labelledRate: 48_000)
        #expect(run(&check, actualRate: 24_000, seconds: 5) == 24_000)
    }

    @Test("a correctly labelled stream passes")
    func passesCorrectRate() {
        var check = DeliveredRateCheck(labelledRate: 48_000)
        #expect(run(&check, actualRate: 48_000, seconds: 5) == nil)
        #expect(check.isSettled)
    }

    @Test("clock drift is not a mislabel")
    func toleratesDrift() {
        var check = DeliveredRateCheck(labelledRate: 48_000)
        #expect(run(&check, actualRate: 48_010, seconds: 5) == nil)
    }

    @Test("nothing is decided before the window fills")
    func waitsForWindow() {
        var check = DeliveredRateCheck(labelledRate: 48_000)
        #expect(run(&check, actualRate: 24_000, seconds: 1) == nil)
        #expect(!check.isSettled)
    }
}
