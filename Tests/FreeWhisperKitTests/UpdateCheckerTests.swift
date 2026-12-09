@testable import FreeWhisperKit
import Foundation
import Testing

@Suite struct ReleaseVersionTests {
    @Test func parsesTagsAndBareVersions() {
        #expect(ReleaseVersion("v0.4.0") == ReleaseVersion(major: 0, minor: 4, patch: 0))
        #expect(ReleaseVersion("1.10.2") == ReleaseVersion(major: 1, minor: 10, patch: 2))
    }

    @Test func rejectsAnythingTheReleaseWorkflowWouldRefuse() {
        for bad in ["", "v", "1.2", "1.2.3.4", "1.2.x", "v1.2.3-beta", "1..3", "-1.2.3", "１.2.3"] {
            #expect(ReleaseVersion(bad) == nil, "\(bad)")
        }
    }

    @Test func comparesNumericallyNotLexically() {
        #expect(ReleaseVersion("0.10.0")! > ReleaseVersion("0.9.9")!)
        #expect(ReleaseVersion("1.0.0")! > ReleaseVersion("0.99.99")!)
        #expect(!(ReleaseVersion("0.4.0")! < ReleaseVersion("0.4.0")!))
    }
}

@Suite struct UpdateCheckerTests {
    private func release(tag: String, assets: [String]) -> Data {
        let list = assets.map {
            #"{"name":"\#($0)","size":41024588,"browser_download_url":"https://github.com/calebheinzman/freewhisper/releases/download/\#(tag)/\#($0)"}"#
        }.joined(separator: ",")
        return Data(#"{"tag_name":"\#(tag)","html_url":"https://github.com/calebheinzman/freewhisper/releases/tag/\#(tag)","assets":[\#(list)]}"#.utf8)
    }

    @Test func picksTheAppZipByExactName() throws {
        let r = try UpdateChecker.parse(release(tag: "v0.5.0", assets: ["FreeWhisper-0.5.0.dmg", "FreeWhisper-0.5.0.zip"]))
        #expect(r.version == ReleaseVersion("0.5.0"))
        #expect(r.zipURL.lastPathComponent == "FreeWhisper-0.5.0.zip")
        #expect(r.zipSize == 41024588)
    }

    @Test func refusesAReleaseWithoutTheMatchingZip() {
        #expect(throws: UpdateCheckError.noZip(ReleaseVersion("0.5.0")!)) {
            try UpdateChecker.parse(release(tag: "v0.5.0", assets: ["FreeWhisper-0.4.0.zip", "something.zip"]))
        }
    }

    @Test func refusesNonReleaseTags() {
        #expect(throws: UpdateCheckError.malformed) {
            try UpdateChecker.parse(release(tag: "nightly", assets: []))
        }
        #expect(throws: UpdateCheckError.malformed) {
            try UpdateChecker.parse(Data("{}".utf8))
        }
    }
}
