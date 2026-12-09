import Foundation

// MARK: - Automated verification of BleedDetector.
//
// BleedDetector is pure (Set<String> over text, plus interval arithmetic), so it is exhaustively
// testable in-process. The cases below pin the behaviors that decide whether removing device-wide
// voice processing was safe: a real bleed duplicate IS caught even when the two streams' VAD
// segmented it differently, and legitimate conversation - overlap, interruption, the user
// paraphrasing what was just said - is NOT.
//
// Run via: swift run bionic --selftest-bleed   (hidden subcommand, see main.swift)
func runSelfTestBleed() async throws {
    func fail(_ caseName: String, _ reason: String) -> Never {
        err("SELFTEST-BLEED: FAIL [\(caseName)] - \(reason)")
        exit(1)
    }
    func pass(_ caseName: String, _ detail: String) {
        err("SELFTEST-BLEED: PASS [\(caseName)] - \(detail)")
    }
    func turn(_ speaker: String, _ start: Double, _ end: Double, _ text: String) -> FinalizedTurn {
        FinalizedTurn(speaker: speaker, start: start, end: end, text: text)
    }

    // ---- Case 1: verbatim duplicate at the same moment -> bleed. ----
    do {
        let other = turn("other", 100, 104, "So the dashboards config went into the observability stack.")
        let me = turn("me", 100.1, 104.2, "so the dashboards config went into the observability stack")
        guard BleedDetector.isBleed(me: me, others: [other]) else {
            fail("verbatim-duplicate", "identical concurrent text was not flagged")
        }
        pass("verbatim-duplicate", "same text, overlapping interval -> bleed")
    }

    // ---- Case 2: punctuation and case must not defeat the match. ----
    do {
        let other = turn("other", 10, 13, "Right, so -- that's the whole thing!")
        let me = turn("me", 10.2, 13.1, "right so thats the whole thing")
        // "thats" != "that's" -> normalization drops the apostrophe, joining them.
        guard BleedDetector.isBleed(me: me, others: [other]) else {
            fail("punctuation-insensitive", "match defeated by punctuation/case")
        }
        pass("punctuation-insensitive", "normalization survives punctuation and case")
    }

    // ---- Case 3: THE REGRESSION THIS EXISTS FOR. The streams' VADs segment differently, so the
    // mic's copy is a short fragment of one long "other" turn. Jaccard scores this near zero
    // (the long turn's tokens flood the union); the containment measure is what catches it. ----
    do {
        let long = "that the dashboards like config and i took that config and i uploaded it to " +
                   "our control plane platform so there is an observability stack and so i moved " +
                   "that entire thing into that stack which then deployed it to stage and prod"
        let other = turn("other", 200, 228, long)
        let me = turn("me", 214, 217, "so i moved that entire thing into that stack")
        let jaccard = { () -> Double in
            let a = BleedDetector.tokens(me.text), b = BleedDetector.tokens(other.text)
            return Double(a.intersection(b).count) / Double(a.union(b).count)
        }()
        guard jaccard < 0.5 else {
            fail("fragment-of-long-turn", "case is not exercising containment - Jaccard already \(jaccard)")
        }
        guard BleedDetector.isBleed(me: me, others: [other]) else {
            fail("fragment-of-long-turn", "fragment of a long concurrent turn was not flagged (Jaccard \(jaccard))")
        }
        pass("fragment-of-long-turn", "containment catches what Jaccard misses (Jaccard \(String(format: "%.2f", jaccard)))")
    }

    // ---- Case 4: the user paraphrasing what was just said is NOT bleed. Drawn from the real
    // session that prompted this work: overlapping in time, sharing several words, different
    // speech. Flagging this would mark ordinary conversation suspect. ----
    do {
        let other = turn("other", 1.59, 30.10,
            "that the dashboards like config and i took that config and i uploaded it to our " +
            "control plane platform so there is an observability stack thats how i was able to " +
            "build in dev copy that config")
        let me = turn("me", 26.32, 32.41, "right build in dev push it into the iac")
        guard !BleedDetector.isBleed(me: me, others: [other]) else {
            fail("paraphrase-not-bleed", "user paraphrasing the other party was flagged as bleed")
        }
        pass("paraphrase-not-bleed", "shared vocabulary during overlap is not a duplicate")
    }

    // ---- Case 5: a short generic reply concurrent with a long turn. Containment would score 1.0
    // ("yeah" and "right" both appear in the long turn), so the short-turn Jaccard fallback is
    // what keeps ordinary backchannel from being flagged. ----
    do {
        let other = turn("other", 50, 70, "yeah right so i think we should just ship it and see what happens")
        let me = turn("me", 60, 60.6, "yeah right")
        guard !BleedDetector.isBleed(me: me, others: [other]) else {
            fail("short-backchannel", "two-word backchannel inside a long turn was flagged")
        }
        pass("short-backchannel", "short turns fall back to Jaccard, so containment can't fire")
    }

    // ---- Case 6: identical text far apart in time is NOT bleed - someone repeating themselves
    // ten minutes later is not the same audio on two channels. ----
    do {
        let other = turn("other", 100, 104, "lets take that one offline and come back to it")
        let me = turn("me", 700, 704, "lets take that one offline and come back to it")
        guard !BleedDetector.isBleed(me: me, others: [other]) else {
            fail("non-concurrent", "identical text 10 minutes apart was flagged")
        }
        pass("non-concurrent", "time is a precondition - distant repeats are not bleed")
    }

    // ---- Case 7: empty text is no evidence. Two blank turns must not score 1.0. ----
    do {
        let other = turn("other", 10, 11, "")
        let me = turn("me", 10, 11, "")
        guard !BleedDetector.isBleed(me: me, others: [other]) else {
            fail("empty-text", "two empty concurrent turns were flagged as duplicates")
        }
        pass("empty-text", "no text is no evidence of duplication")
    }

    // ---- Case 8: the merger marks bleed but never drops or relabels - flag-never-drop, and the
    // structural mic claim keeps "me". Exercised through the real TurnMerger + TurnWriter. ----
    do {
        let dir = NSTemporaryDirectory() + "bionic-selftest-bleed-\(getpid())"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/out.jsonl"
        FileManager.default.createFile(atPath: path, contents: Data())
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        let writer = TurnWriter(path: path, handle: handle, startSeq: 0)
        let merger = TurnMerger(writer: writer, watermark: 0)

        await merger.submit(turn("other", 100, 104, "the config went into the observability stack"))
        await merger.submit(turn("me", 100.1, 104.1, "the config went into the observability stack"))
        await merger.submit(turn("me", 110, 113, "sounds good lets do that then"))
        await merger.flushAll()
        writer.close()

        let lines = (try String(contentsOfFile: path, encoding: .utf8))
            .split(separator: "\n").map(String.init)
        guard lines.count == 3 else { fail("merger-marks-not-drops", "expected 3 lines, got \(lines.count)") }
        let decoded = try lines.map { try JSONDecoder().decode(Turn.self, from: Data($0.utf8)) }
        guard decoded[1].speaker == "me" else {
            fail("merger-marks-not-drops", "bleed turn was relabeled to \(decoded[1].speaker)")
        }
        guard decoded[1].bleed == true else {
            fail("merger-marks-not-drops", "concurrent duplicate was not marked bleed")
        }
        guard decoded[0].bleed == nil, decoded[2].bleed == nil else {
            fail("merger-marks-not-drops", "bleed marked on a turn that is not a duplicate")
        }
        guard decoded.map(\.seq) == [0, 1, 2] else {
            fail("merger-marks-not-drops", "seq is not gapless: \(decoded.map(\.seq))")
        }
        pass("merger-marks-not-drops", "duplicate kept, seq gapless, speaker still 'me', bleed:true set")
    }

    // ---- Case 9: THE ORDERING CASE, and the typical one in practice. The bleed copy is quieter
    // and noisier than the digital original, so the mic's VAD cuts on marginal pauses while the
    // system-audio VAD rides through clean audio. The "other" turn is therefore systematically
    // LONGER and finalizes LATER than the "me" copy it contains - measured at 5.41s on a
    // reproduced bleed session. A detector that only compares against already-seen "other" turns
    // misses the common case, not an edge case.
    //
    // Replays the real signal sequence: far side starts talking, the mic's copy finalizes first,
    // the far side's own turn lands only later. Asserts the mic turn is genuinely HELD in the
    // meantime - not merely that the final file looks right, which a lucky ordering could fake.
    do {
        let dir = NSTemporaryDirectory() + "bionic-selftest-bleed-order-\(getpid())"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/out.jsonl"
        FileManager.default.createFile(atPath: path, contents: Data())
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        let writer = TurnWriter(path: path, handle: handle, startSeq: 0)
        let merger = TurnMerger(writer: writer, watermark: 0.3)

        let sentence = "the quarterly revenue dashboard was migrated into the observability stack"
        await merger.noteOtherSpeech(active: true, startEpoch: 1000.04)
        // Mic hears two repetitions and cuts; system audio rides through all three.
        await merger.submit(turn("me", 1000.0, 1011.5, sentence + " " + sentence))
        // Well past the 0.3s watermark: without the hold this turn would already be on disk.
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        let sizeWhileOtherSpeaking = (try? String(contentsOfFile: path, encoding: .utf8))?.count ?? -1
        guard sizeWhileOtherSpeaking == 0 else {
            fail("me-finalizes-first",
                 "the mic turn was written while the far side was still mid-utterance - it cannot " +
                 "have been compared against a turn that had not been transcribed yet")
        }
        await merger.submit(turn("other", 1000.04, 1016.9, sentence + " " + sentence + " " + sentence))
        await merger.noteOtherSpeech(active: false, startEpoch: 1000.04)
        await merger.flushAll()
        writer.close()

        let lines = (try String(contentsOfFile: path, encoding: .utf8))
            .split(separator: "\n").map(String.init)
        guard lines.count == 2 else { fail("me-finalizes-first", "expected 2 lines, got \(lines.count)") }
        let decoded = try lines.map { try JSONDecoder().decode(Turn.self, from: Data($0.utf8)) }
        guard let meTurn = decoded.first(where: { $0.speaker == "me" }) else {
            fail("me-finalizes-first", "the 'me' turn was dropped")
        }
        guard meTurn.bleed == true else {
            fail("me-finalizes-first",
                 "bleed missed when the mic copy finalized BEFORE the longer 'other' turn - " +
                 "this is the common ordering, so the detector would miss most real bleed")
        }
        guard decoded.map(\.seq) == [0, 1] else {
            fail("me-finalizes-first", "seq is not gapless: \(decoded.map(\.seq))")
        }
        pass("me-finalizes-first", "mic turn held while the far side spoke, then flagged against the later 'other' turn")
    }

    // ---- Case 10: the hold must cost NOTHING when the far side is silent - which is exactly when
    // the user is the one talking. This is the whole reason the merger waits on a reported speech
    // state instead of just buffering every "me" turn for the cap: without the signal, every turn
    // in a one-sided stretch would sit for the full bleedHoldCap before reaching the live feed. ----
    do {
        let dir = NSTemporaryDirectory() + "bionic-selftest-bleed-quiet-\(getpid())"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/out.jsonl"
        FileManager.default.createFile(atPath: path, contents: Data())
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        let writer = TurnWriter(path: path, handle: handle, startSeq: 0)
        let merger = TurnMerger(writer: writer, watermark: 0.3)

        let began = Date()
        await merger.submit(turn("me", 2000, 2004, "so what i would do is roll it back and try again"))
        // Poll rather than sleep a fixed span, so the measured latency is the merger's, not ours.
        var written = 0
        while Date().timeIntervalSince(began) < 3.0 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            written = (try? String(contentsOfFile: path, encoding: .utf8))?.count ?? 0
            if written > 0 { break }
        }
        let latency = Date().timeIntervalSince(began)
        writer.close()
        guard written > 0 else {
            fail("quiet-far-side-no-delay", "a 'me' turn was still unwritten after 3s of far-side silence")
        }
        guard latency < 2.0 else {
            fail("quiet-far-side-no-delay", "turn took \(String(format: "%.2f", latency))s - the hold is being paid when the far side is silent")
        }
        pass("quiet-far-side-no-delay", String(format: "flushed in %.2fs on a quiet far side (watermark only, no bleed hold)", latency))
    }

    err("SELFTEST-BLEED: ALL PASS")
}
