import Foundation

// MARK: - Speaker-bleed detection for the live path.
//
// On speaker output (not headphones) the mic hears the call's own remote-party audio, so the same
// speech is transcribed twice: once as "other" (ScreenCaptureKit, the real source) and again as
// "me" (the mic picking it up off the air). Nothing structural distinguishes the copy - it arrived
// on the mic stream, which is exactly what makes the "me" label structural in the first place.
//
// This USED to be handled acoustically, by enabling AVAudioEngine voice processing on the input
// node. That is removed: VPIO reconfigures the shared input device and guts every other process's
// capture of it, which silently breaks the very call being recorded (Capture.swift, and
// thoughts/research/vpio-kills-other-mic-clients.md). Detection after the fact costs nobody else
// their microphone.
//
// POLICY - flag, never drop. Deliberately the same policy the feedback app's hygiene layer already
// applies to this exact artifact (feedback/feedbackapp/hygiene.py, BLEED_DUPLICATE) and that
// `diarize` applies to bleed in the other direction (Diarize.swift: a bleed cluster is labeled
// "me?" and never rewritten to a hard "me"). A false positive that silently swallows the user's
// own words is worse than a marked turn a reader can discount, and the offline stream has to stay
// fully inspectable.
//
// This lives in Swift, not only in the Python hygiene layer, because the hygiene layer is part of
// the live feedback app: `bionic meeting --no-live` (and plain `bionic listen`) never runs it, and
// those transcripts were left with unmarked bleed. The Swift check also compares against every
// concurrent "other" turn rather than only the immediately-preceding turn, which is what makes it
// work when VAD segments the two streams differently.
enum BleedDetector {
    /// Token-similarity above which a concurrent me/other pair is called a duplicate. Matches
    /// `bleed_similarity` in hygiene.py so the two layers agree on the same transcript.
    static let similarityThreshold = 0.9
    /// Starts this far apart still count as concurrent even without interval overlap. Matches
    /// `bleed_delta_t_seconds` in hygiene.py.
    static let startDeltaSeconds = 0.75
    /// Below this token count, containment is meaningless ("yeah" is contained in almost anything)
    /// and the stricter Jaccard applies instead.
    static let minTokensForContainment = 3

    /// Lowercase, drop everything but alphanumerics and whitespace. Terminal punctuation is
    /// unreliable from ASR, so it must not decide a match. Mirrors hygiene.py's `_normalize`
    /// exactly, including that punctuation is DELETED rather than replaced with a space: the
    /// common case is an apostrophe, where "that's" must normalize to the same token ASR emits as
    /// "thats". Substituting a space instead splits it into "that"+"s" and the two layers would
    /// disagree about the same transcript.
    static func tokens(_ text: String) -> Set<String> {
        let cleaned = String(text.lowercased().filter { $0.isLetter || $0.isNumber || $0.isWhitespace })
        return Set(cleaned.split(whereSeparator: { $0.isWhitespace }).map(String.init))
    }

    /// Similarity in [0,1] between two turns' texts.
    ///
    /// Two measures, because the streams are segmented independently. VAD runs separately per
    /// stream, so a bleed copy frequently appears as a short fragment of a long "other" turn (the
    /// mic's VAD breaks on a pause the system-audio VAD rode through, or vice versa). Jaccard puts
    /// the long turn's whole token set in the denominator, so a genuine fragment scores near zero
    /// and goes undetected - hence the overlap coefficient, which asks "is the smaller turn
    /// contained in the larger", the actual question for a fragment. Overlap coefficient is
    /// trivially satisfied by very short turns, so those fall back to Jaccard.
    static func similarity(_ a: String, _ b: String) -> Double {
        let ta = tokens(a), tb = tokens(b)
        // No text is no evidence of duplication - two empty turns are not a match. Same reasoning
        // (and same bug avoided) as hygiene.py's `_similarity`.
        guard !ta.isEmpty, !tb.isEmpty else { return 0 }
        let intersection = Double(ta.intersection(tb).count)
        let smaller = min(ta.count, tb.count)
        if smaller >= minTokensForContainment {
            return intersection / Double(smaller)
        }
        return intersection / Double(ta.union(tb).count)
    }

    /// True when the two turns cover the same moment: overlapping intervals, or starts within
    /// `startDeltaSeconds`. Overlap is the general case; the start-delta arm additionally catches
    /// a pair whose VAD boundaries landed just short of touching.
    static func concurrent(_ a: (start: TimeInterval, end: TimeInterval),
                           _ b: (start: TimeInterval, end: TimeInterval)) -> Bool {
        if a.start < b.end && b.start < a.end { return true }
        return abs(a.start - b.start) <= startDeltaSeconds
    }

    /// Whether `me` is a bleed duplicate of any turn in `others`. Time is only a precondition:
    /// real conversation overlaps constantly, so text is what decides. Without that ordering the
    /// check would flag every interruption as bleed and mark most of a lively meeting suspect.
    static func isBleed(me: FinalizedTurn, others: [FinalizedTurn]) -> Bool {
        for other in others {
            guard concurrent((me.start, me.end), (other.start, other.end)) else { continue }
            if similarity(me.text, other.text) >= similarityThreshold { return true }
        }
        return false
    }
}
