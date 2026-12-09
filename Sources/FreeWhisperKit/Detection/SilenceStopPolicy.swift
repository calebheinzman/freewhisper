import Foundation

/// Ends a recording once nobody has said anything for a while.
///
/// The backstop for every way a call can end that detection does not see: a
/// browser tab left open on the "you left the meeting" page still holding the
/// mic, an app that keeps its input device after hanging up, a recording the
/// user started by hand, or detection being off altogether. Two minutes in
/// which neither side makes a sound is not a call any more.
///
/// Pure, with an injected clock: the coordinator feeds it the levels it is
/// already polling for the meters, and a test can walk it through an hour of
/// silence in a millisecond.
public struct SilenceStopPolicy: Sendable {
    /// RMS above which a stream counts as someone talking, about -46 dBFS.
    ///
    /// Speech sits around 0.01–0.1; a laptop mic in a quiet room idles well
    /// under 0.003. Between the two on purpose: a noisy room that never drops
    /// below this keeps the recording going, which is the failure that loses
    /// nothing — the call ending or the user pressing Stop still ends it.
    public static let speechThreshold: Float = 0.005

    /// Seconds of silence on both streams before the recording stops. Zero or
    /// less turns the policy off.
    public let timeout: TimeInterval
    private var lastSound: Date

    public init(timeout: TimeInterval, startedAt: Date = Date()) {
        self.timeout = timeout
        self.lastSound = startedAt
    }

    public var isEnabled: Bool { timeout > 0 }

    /// Feed one reading of both streams' RMS. Returns true once the recording
    /// has been silent for `timeout`.
    public mutating func observe(micRMS: Float, systemRMS: Float, now: Date = Date()) -> Bool {
        if max(micRMS, systemRMS) >= Self.speechThreshold {
            lastSound = now
            return false
        }
        guard isEnabled else { return false }
        return now.timeIntervalSince(lastSound) >= timeout
    }

    /// How long it has been quiet, for the menu bar's countdown.
    public func silentFor(now: Date = Date()) -> TimeInterval {
        max(0, now.timeIntervalSince(lastSound))
    }
}
