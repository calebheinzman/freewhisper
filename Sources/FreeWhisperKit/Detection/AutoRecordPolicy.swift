import Foundation

/// What happens to a recording that detection started on its own, with no
/// prompt, because the user turned on automatic recording.
///
/// Pure, like `MeetingPromptPolicy`: the coordinator owns the session and the
/// store, and the one rule that decides whether audio survives lives here,
/// where a test can reach it.
public enum AutoRecordPolicy {
    /// Shorter than this and it was almost certainly not a meeting — a mic
    /// check, a voice memo, a quick "can you hear me?" — so it is thrown away
    /// rather than left to pile up in the meetings list.
    public static let minimumKeptDuration: TimeInterval = 120

    /// Whether an automatically started recording of this length is kept.
    ///
    /// A duration that isn't a real number, or is negative, is kept: it means
    /// the clock or the metadata is broken, and deleting audio on the strength
    /// of a broken clock is the one mistake here that can't be undone.
    public static func keeps(duration: TimeInterval) -> Bool {
        guard duration.isFinite, duration >= 0 else { return true }
        return duration >= minimumKeptDuration
    }
}
