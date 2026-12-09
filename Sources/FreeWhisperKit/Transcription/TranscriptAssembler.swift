import Foundation

/// Merges the two capture channels into a single speaker-labelled timeline.
///
/// The microphone channel is the local user, so it needs no diarization at
/// all — only the system channel does. That is the payoff of splitting capture
/// in two. The one exception is the call itself leaking into the mic through
/// the speakers, which `removeBleed` takes out before anything is labelled.
public enum TranscriptAssembler {
    /// Speaker key for the local user.
    public static let localSpeakerID = "you"

    public struct Input {
        public var micSegments: [RawSegment]
        public var systemSegments: [RawSegment]
        public var systemTurns: [SpeakerTurn]
        /// Seconds the system stream started after the mic stream. Positive
        /// values shift system timestamps forward onto the mic's timeline.
        public var systemOffset: TimeInterval
        public var engine: String

        public init(
            micSegments: [RawSegment] = [],
            systemSegments: [RawSegment] = [],
            systemTurns: [SpeakerTurn] = [],
            systemOffset: TimeInterval = 0,
            engine: String
        ) {
            self.micSegments = micSegments
            self.systemSegments = systemSegments
            self.systemTurns = systemTurns
            self.systemOffset = systemOffset
            self.engine = engine
        }
    }

    public static func assemble(_ input: Input) -> Transcript {
        var segments: [TranscriptSegment] = []
        let systemSegments = input.systemSegments.filter { !$0.text.isEmpty }
        // Remote speech on the mic's clock, which is the clock bleed is judged
        // on. Attribution below still uses the unshifted segments, because the
        // speaker turns are in system-stream time.
        let heardRemotely = systemSegments.map { $0.shifted(by: input.systemOffset) }
        let micSegments = removeBleed(
            from: input.micSegments.filter { !$0.text.isEmpty },
            heardOn: heardRemotely
        )

        for segment in micSegments {
            segments.append(TranscriptSegment(
                start: segment.start,
                end: segment.end,
                text: segment.text,
                channel: .microphone,
                speakerID: localSpeakerID,
                speakerName: "You"
            ))
        }

        for segment in systemSegments {
            for piece in split(segment, by: input.systemTurns) {
                segments.append(TranscriptSegment(
                    start: piece.segment.start + input.systemOffset,
                    end: piece.segment.end + input.systemOffset,
                    text: piece.segment.text,
                    channel: .system,
                    speakerID: piece.speakerID,
                    speakerName: piece.speakerID
                ))
            }
        }

        segments.sort { ($0.start, $0.end) < ($1.start, $1.end) }

        return Transcript(
            segments: segments,
            speakerNames: defaultNames(for: segments),
            engine: input.engine
        )
    }

    /// One run of consecutive words that a single speaker said.
    struct AttributedSegment: Equatable {
        var speakerID: String
        var segment: RawSegment
    }

    /// Cut a transcript segment at its speaker changes.
    ///
    /// The assumption this replaces was that a segment rarely straddles a
    /// speaker change. It does — constantly, once more than two people are on
    /// the call — and `eval/calibrate_der.py` priced it: on the AMI headset mix
    /// the diarizer's own turns scored 0.15 DER and the transcript built from
    /// them scored 0.34. More than half the speaker accuracy was being spent
    /// here, on a vote that gave a whole segment to whoever happened to hold
    /// the longest piece of it.
    ///
    /// So attribute each word, then cut where the speaker changes. The same
    /// check now reads 0.095 and 0.152. Segments without word timings keep the
    /// old whole-segment vote, which is the best available when the engine
    /// gives us nothing finer.
    static func split(_ segment: RawSegment, by turns: [SpeakerTurn]) -> [AttributedSegment] {
        guard let words = segment.words, !words.isEmpty else {
            return [AttributedSegment(speakerID: attribute(segment, to: turns), segment: segment)]
        }

        let speakers = smooth(words.map { speaker(at: $0, in: turns) })

        var pieces: [AttributedSegment] = []
        var index = 0
        while index < words.count {
            let speakerID = speakers[index]
            var end = index
            while end + 1 < words.count, speakers[end + 1] == speakerID { end += 1 }

            let run = Array(words[index...end])
            let text = join(run)
            if text.containsSpeech, let first = run.first, let last = run.last {
                pieces.append(AttributedSegment(
                    speakerID: speakerID,
                    segment: RawSegment(
                        start: first.start,
                        end: max(last.end, first.start),
                        text: text,
                        words: run
                    )
                ))
            }
            index = end + 1
        }

        return pieces.isEmpty
            ? [AttributedSegment(speakerID: attribute(segment, to: turns), segment: segment)]
            : pieces
    }

    /// Put words back into a sentence.
    ///
    /// A plain `joined(separator: " ")` would be right for every word and wrong
    /// for the punctuation some engines time separately, which would come back
    /// as "yes , exactly ." It is rare — four segments in seven thousand — but
    /// it is the kind of wrong that makes a transcript look machine-made.
    ///
    /// An opening bracket or quote is the exception that still takes its space,
    /// because it belongs to the word after it rather than the word before. A
    /// leading apostrophe is deliberately *not* on that list: "'s" and "'re"
    /// split off a contraction are far more common than an opening single
    /// quote, and "it 's" is worse than the quote being tight.
    static func join(_ words: [TimedWord]) -> String {
        words.reduce(into: "") { text, word in
            let opensSomething = word.text.first.map { "([{\"".contains($0) } ?? false
            let isPunctuation = word.text.first.map { !$0.isLetter && !$0.isNumber } ?? false
            if !text.isEmpty, opensSomething || !isPunctuation { text += " " }
            text += word.text
        }
    }

    /// A single word between two runs of the same speaker is diarizer jitter,
    /// not a turn. Left alone it would cut one sentence into three lines and
    /// hand the middle word to somebody who never said it, so give it back to
    /// the speaker on both sides of it.
    static func smooth(_ speakers: [String]) -> [String] {
        guard speakers.count > 2 else { return speakers }

        var smoothed = speakers
        for index in 1..<(speakers.count - 1)
        where speakers[index - 1] == speakers[index + 1] && speakers[index] != speakers[index - 1] {
            smoothed[index] = speakers[index - 1]
        }
        return smoothed
    }

    /// Which speaker was talking during one word.
    static func speaker(at word: TimedWord, in turns: [SpeakerTurn]) -> String {
        attribute(RawSegment(start: word.start, end: word.end, text: word.text), to: turns)
    }

    /// Assign a span to whichever speaker turn it overlaps most.
    ///
    /// Turns may overlap each other — crosstalk is emitted as one turn per
    /// person talking — so "most" is a real choice between people who were both
    /// speaking, rather than a formality.
    static func attribute(_ segment: RawSegment, to turns: [SpeakerTurn]) -> String {
        guard !turns.isEmpty else { return "speaker_1" }

        var best: (id: String, overlap: TimeInterval)?
        for turn in turns {
            let overlap = turn.overlap(with: segment)
            guard overlap > 0 else { continue }
            if best == nil || overlap > best!.overlap {
                best = (turn.speakerID, overlap)
            }
        }

        if let best { return best.id }

        // No overlap at all — diarization missed this stretch. Fall back to the
        // nearest turn rather than inventing a speaker.
        let midpoint = (segment.start + segment.end) / 2
        let nearest = turns.min {
            abs(($0.start + $0.end) / 2 - midpoint) < abs(($1.start + $1.end) / 2 - midpoint)
        }
        return nearest?.speakerID ?? "speaker_1"
    }

    // MARK: Speaker bleed

    /// How far apart, in seconds, the mic and the system tap may place the same
    /// word. The two streams are aligned by their start times, so what is left
    /// is ASR timing jitter and the two devices' clocks drifting apart over a
    /// long call — both well under this.
    static let bleedTolerance: TimeInterval = 1.5

    /// Consecutive overheard words it takes to call a stretch of the mic
    /// channel bleed. Fewer is too easily a coincidence: "yeah, so" said over
    /// someone else's "so yeah" is the user talking, and a lone "Morning" is
    /// what you say back to "Morning, shall we start?". A stray "okay" leaking
    /// in as yours is the cheaper mistake.
    static let minimumBleedRun = 3

    /// One word somebody on the call said, on the mic's clock.
    struct HeardWord {
        var start: TimeInterval
        var end: TimeInterval
        var token: String
    }

    /// Takes the other people on the call back out of the microphone channel.
    ///
    /// Without headphones the mic hears the speakers, so every remote voice is
    /// captured twice: cleanly by the system tap, and again, quieter, by the
    /// mic — where it would be labelled "You". The two are separate sources,
    /// but they are not separate *sounds*. Nothing a person says reaches the
    /// system tap through the mic (the call app cancels our own voice before
    /// sending it, and never plays it back to us), so when both channels have
    /// the same words at the same moment, the system copy is the original and
    /// the mic copy is the leak.
    ///
    /// The test is words, not audio: overheard speech comes through the mic
    /// muffled enough to transcribe a little differently, but it is still the
    /// same words at the same time, and the user talking over someone almost
    /// never is.
    static func removeBleed(from micSegments: [RawSegment], heardOn system: [RawSegment]) -> [RawSegment] {
        let heard = system.flatMap(heardWords)
        guard !heard.isEmpty else { return micSegments }
        return micSegments.flatMap { removeBleed(from: $0, heard: heard) }
    }

    private static func removeBleed(from segment: RawSegment, heard: [HeardWord]) -> [RawSegment] {
        guard let words = segment.words, !words.isEmpty else {
            // Without word timings, the whole segment is judged at once.
            let tokens = tokenList(segment.text)
            guard !tokens.isEmpty else { return [segment] }
            let overheard = tokens.filter { wasHeard($0, from: segment.start, to: segment.end, in: heard) }.count
            let fraction = Double(overheard) / Double(tokens.count)
            return tokens.count >= minimumBleedRun && fraction >= 0.6 ? [] : [segment]
        }

        // Per word: was it said on the call at about this moment? A word with
        // no letters in it (a stray comma) goes with whatever precedes it.
        var overheard: [Bool] = []
        for word in words {
            let tokens = tokenList(word.text)
            if tokens.isEmpty {
                overheard.append(overheard.last ?? false)
            } else {
                overheard.append(tokens.allSatisfy { wasHeard($0, from: word.start, to: word.end, in: heard) })
            }
        }
        // One word between two overheard ones is the mic mishearing muffled
        // speech, not the user cutting in for a single word.
        if overheard.count > 2 {
            for index in 1..<(overheard.count - 1)
            where overheard[index - 1] && overheard[index + 1] && !overheard[index] {
                overheard[index] = true
            }
        }

        // Drop runs long enough not to be coincidence.
        var keep = [Bool](repeating: true, count: words.count)
        var index = 0
        while index < words.count {
            guard overheard[index] else { index += 1; continue }
            var end = index
            while end + 1 < words.count, overheard[end + 1] { end += 1 }
            let runTokens = words[index...end].reduce(0) { $0 + tokenList($1.text).count }
            if runTokens >= minimumBleedRun {
                for drop in index...end { keep[drop] = false }
            }
            index = end + 1
        }
        guard keep.contains(false) else { return [segment] }

        // What is left, cut where the bleed was taken out.
        var pieces: [RawSegment] = []
        var run: [TimedWord] = []
        func flush() {
            defer { run = [] }
            let text = join(run)
            guard text.containsSpeech, let first = run.first, let last = run.last else { return }
            pieces.append(RawSegment(start: first.start, end: max(last.end, first.start), text: text, words: run))
        }
        for (word, kept) in zip(words, keep) {
            if kept { run.append(word) } else { flush() }
        }
        flush()
        return pieces
    }

    private static func heardWords(in segment: RawSegment) -> [HeardWord] {
        guard let words = segment.words, !words.isEmpty else {
            // No timings: every word could be anywhere in the segment.
            return tokenList(segment.text).map {
                HeardWord(start: segment.start, end: segment.end, token: $0)
            }
        }
        return words.flatMap { word in
            tokenList(word.text).map { HeardWord(start: word.start, end: word.end, token: $0) }
        }
    }

    private static func wasHeard(
        _ token: String,
        from start: TimeInterval,
        to end: TimeInterval,
        in heard: [HeardWord]
    ) -> Bool {
        heard.contains {
            $0.token == token
                && $0.start - bleedTolerance <= end
                && $0.end + bleedTolerance >= start
        }
    }

    private static func tokenList(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    /// "Speaker 1", "Speaker 2"… numbered by when each first spoke, so the
    /// labels match reading order rather than the diarizer's cluster indices.
    static func defaultNames(for segments: [TranscriptSegment]) -> [String: String] {
        var names: [String: String] = [localSpeakerID: "You"]
        var nextNumber = 1

        for segment in segments where segment.speakerID != localSpeakerID {
            guard names[segment.speakerID] == nil else { continue }
            names[segment.speakerID] = "Speaker \(nextNumber)"
            nextNumber += 1
        }
        return names
    }
}
