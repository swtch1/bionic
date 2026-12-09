import Foundation

// MARK: - Writers following a file replaced at its path (FollowingFile.swift).
//
// Drives the transcript writer, the WAV recorder and stderr/stdout through files replaced mid-run,
// then asserts nothing was lost, duplicated or reordered. With no argument it replaces the files
// itself (copy, then rename over the path) in a temp dir. Given a directory it replaces nothing and
// writes about once a second with idle gaps - the cadence OneDrive was seen replacing files at - so
// a sync client's own replacements are what get exercised: point it at a OneDrive folder.
//
// Run via: swift run bionic --selftest-fileswap [dir]   (hidden; spawns --selftest-fileswap-child)

private let swapRounds = 5
private let idleGapSeconds: UInt32 = 6

private func inode(_ path: String) -> ino_t? {
    var st = stat()
    return stat(path, &st) == 0 ? st.st_ino : nil
}

private func replaceWithCopy(_ path: String) {
    let tmp = path + ".swap"
    try? FileManager.default.removeItem(atPath: tmp)
    guard (try? FileManager.default.copyItem(atPath: path, toPath: tmp)) != nil,
          rename(tmp, path) == 0 else {
        err("SELFTEST-FILESWAP: FAIL - could not replace \(path)")
        exit(1)
    }
}

/// Ends a burst: replaces `path` in simulated mode, idles otherwise.
private func endBurst(_ path: String, simulate: Bool) {
    if simulate { replaceWithCopy(path) } else { sleep(idleGapSeconds) }
}

/// Spaces writes within a burst when a sync client does the replacing.
private func pace(simulate: Bool) {
    if !simulate { sleep(1) }
}

/// Counts how often the file at `path` changed identity across calls.
private final class ReplacementCounter {
    let path: String
    private var last: ino_t?
    private(set) var count = 0
    init(_ path: String) { self.path = path; last = inode(path) }
    func check() {
        let now = inode(path)
        if now != last { count += 1; last = now }
    }
}

func runSelfTestFileSwap() async throws {
    func fail(_ reason: String) -> Never {
        err("SELFTEST-FILESWAP: FAIL - \(reason)")
        exit(1)
    }
    let args = CommandLine.arguments
    let simulate = args.count < 3
    let dir: String
    if simulate {
        dir = NSTemporaryDirectory() + "bionic-selftest-fileswap-\(UUID().uuidString)"
    } else {
        dir = (args[2] as NSString).appendingPathComponent("bionic-selftest-fileswap-\(getpid())")
    }
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: dir) }

    // Transcript: every turn lands exactly once, in seq order.
    let transcript = dir + "/transcript.jsonl"
    let (handle, startSeq) = openTurnOutput(outPath: transcript, appendFlag: false)
    let writer = TurnWriter(path: transcript, handle: handle, startSeq: startSeq)
    let transcriptSwaps = ReplacementCounter(transcript)
    var turns = 0
    for _ in 0..<swapRounds {
        for _ in 0..<4 {
            writer.write(FinalizedTurn(speaker: "me", start: Double(turns), end: Double(turns) + 0.5,
                                       text: "turn \(turns)"))
            transcriptSwaps.check()
            turns += 1
            pace(simulate: simulate)
        }
        endBurst(transcript, simulate: simulate)
        transcriptSwaps.check()
    }
    writer.close()
    let lines = try (try String(contentsOfFile: transcript, encoding: .utf8))
        .split(separator: "\n").map { try JSONDecoder().decode(Turn.self, from: Data($0.utf8)) }
    guard lines.map(\.seq) == Array(0..<turns), lines.map(\.text) == (0..<turns).map({ "turn \($0)" }) else {
        fail("transcript holds seqs \(lines.map(\.seq)), expected 0..<\(turns)")
    }

    // WAV: every sample lands once, at its position, and the header covers exactly the data.
    let wavPath = dir + "/rec.wav"
    let recorder = AudioRecorder(url: URL(fileURLWithPath: wavPath), sampleRate: 16000)
    try await recorder.open()
    let wavSwaps = ReplacementCounter(wavPath)
    func sample(_ k: Int) -> Float { Float(k % 1000 - 500) / 1000 }
    var fed = 0
    for _ in 0..<swapRounds {
        for _ in 0..<3 {
            await recorder.append((fed..<fed + 16000).map(sample)) // one flush each
            wavSwaps.check()
            fed += 16000
            pace(simulate: simulate)
        }
        endBurst(wavPath, simulate: simulate)
        wavSwaps.check()
    }
    await recorder.finish()
    if await recorder.truncated { fail("recorder marked the WAV truncated") }
    let written = await recorder.samplesWritten
    let wav = try Data(contentsOf: URL(fileURLWithPath: wavPath))
    func le32(_ at: Int) -> Int { wav[at..<at + 4].reversed().reduce(0) { $0 << 8 | Int($1) } }
    guard written == fed, wav.count == 44 + 2 * fed, le32(40) == 2 * fed, le32(4) == 36 + 2 * fed else {
        fail("WAV size \(wav.count), header data \(le32(40)), samplesWritten \(written); expected \(fed) samples")
    }
    for k in 0..<fed {
        let s = Int16(max(-1, min(1, sample(k))) * 32767)
        let got = Int16(bitPattern: UInt16(wav[44 + 2 * k]) | UInt16(wav[45 + 2 * k]) << 8)
        if got != s { fail("WAV sample \(k) is \(got), expected \(s)") }
    }

    // stdout/stderr: a child logs into a file that gets replaced, the way meeting.sh runs capture.
    let logPath = dir + "/listen.log"
    FileManager.default.createFile(atPath: logPath, contents: Data())
    guard let log = FileHandle(forWritingAtPath: logPath) else { fail("could not open \(logPath)") }
    let child = Process()
    child.executableURL = URL(fileURLWithPath: args[0])
    child.arguments = ["--selftest-fileswap-child", logPath, simulate ? "simulate" : "idle"]
    child.standardOutput = log
    child.standardError = log
    try child.run()
    child.waitUntilExit()
    try? log.close()
    if child.terminationStatus != 0 { fail("log child exited with status \(child.terminationStatus)") }
    let logText = try String(contentsOfFile: logPath, encoding: .utf8)
    for i in 0..<swapRounds * 3 {
        for line in ["stderr \(i)", "stdout \(i)"] where !logText.contains(line + "\n") {
            fail("listen.log is missing \"\(line)\"")
        }
    }

    let observed = simulate ? "simulated" : "transcript \(transcriptSwaps.count), WAV \(wavSwaps.count)"
    err("SELFTEST-FILESWAP: PASS - \(turns) turns, \(fed) samples, \(swapRounds * 3) log lines each way intact (replacements: \(observed))")
}

/// The log half: writes to stderr and stdout, which the parent pointed at one file, across replacements.
func runSelfTestFileSwapChild() async throws {
    let args = CommandLine.arguments
    guard args.count >= 4 else { err("fileswap-child: usage: --selftest-fileswap-child <log> simulate|idle"); exit(2) }
    let logPath = args[2]
    for i in 0..<swapRounds * 3 {
        err("stderr \(i)")
        print("stdout \(i)")
        fflush(stdout)
        pace(simulate: args[3] == "simulate")
        if i % 3 == 2 { endBurst(logPath, simulate: args[3] == "simulate") }
    }
}
