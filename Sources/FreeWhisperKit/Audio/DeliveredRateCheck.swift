import Foundation

/// Measures the rate a device really delivers samples at, to catch a stream
/// whose format is labelled wrong.
///
/// A mislabelled rate is silent in every other check: samples keep arriving,
/// captured seconds keep advancing, the meters move. It shows up only
/// afterwards, as a system track exactly half the length of the microphone's
/// and a transcript of chipmunk audio. Frames counted against the host clock
/// cannot be fooled by what the HAL says the format is.
struct DeliveredRateCheck {
    /// Long enough to average out IOProc scheduling jitter, short enough that a
    /// wrong rate costs seconds of a meeting rather than all of it.
    static let window: TimeInterval = 3

    /// Real devices drift by parts per million; a mislabel is off by a factor.
    static let tolerance = 0.05

    static let standardRates: [Double] = [
        8_000, 11_025, 16_000, 22_050, 24_000, 32_000, 44_100, 48_000, 88_200, 96_000,
    ]

    let labelledRate: Double
    private var firstHostSeconds: Double?
    private var frames: Double = 0
    private(set) var isSettled = false

    init(labelledRate: Double) {
        self.labelledRate = labelledRate
    }

    /// Feeds one IOProc callback. Returns the measured rate, snapped to the
    /// nearest standard one, the first time the window is full and it
    /// disagrees with the label; nil otherwise. Checks once per stream.
    mutating func record(frames count: Int, atHostSeconds now: Double) -> Double? {
        guard !isSettled, count > 0 else { return nil }
        guard let first = firstHostSeconds else {
            // The first buffer's frames were captured *before* its timestamp,
            // so counting them would inflate the rate. Start the clock here.
            firstHostSeconds = now
            return nil
        }

        frames += Double(count)
        let elapsed = now - first
        guard elapsed >= Self.window else { return nil }
        isSettled = true

        let measured = frames / elapsed
        guard abs(measured - labelledRate) / labelledRate > Self.tolerance else { return nil }
        return Self.standardRates.min { abs($0 - measured) < abs($1 - measured) } ?? measured
    }
}
