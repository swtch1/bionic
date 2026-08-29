import Foundation
import AVFoundation
import ScreenCaptureKit
import CoreMedia
import FluidAudio

// MARK: - Capture adapters: platform-specific glue that turns AVAudioEngine's mic tap /
// ScreenCaptureKit's system-audio tap into the same RawAudioChunk shape runStreamPipeline()
// consumes (TurnPipeline.swift). Nothing platform-specific leaks past this file - the pipeline
// itself never sees an AVAudioPCMBuffer or a CMSampleBuffer.

// MARK: - Microphone capture ("me")

/// Starts microphone capture via AVAudioEngine and returns an AsyncStream of RawAudioChunk
/// (resampled to 16kHz mono Float32 via FluidAudio's own AudioConverter, matching what VAD/ASR
/// expect).
///
/// DELIBERATELY DOES NOT ENABLE VOICE PROCESSING. `setVoiceProcessingEnabled(true)` looks like a
/// per-process echo-cancellation switch and is not: VPIO reconfigures the SHARED input device and
/// interposes its processing chain on the stream every other process on that device receives.
/// Measured on this project's hardware, starting a VPIO client alongside an existing mic client
/// either killed that client's stream outright (AVAudioEngine victims stop receiving callbacks and
/// never recover) or attenuated its audio by 22-40dB (raw CoreAudio HAL victims) - including room
/// tone with no echo relationship to system output, so this is the whole processing chain applied
/// device-wide, not echo cancellation doing its job. During a real call that means the meeting app
/// stops hearing the user, silently, while bionic's own transcript looks perfectly healthy. There
/// is no configuration in which it is safe here: if bionic is recording a meeting, a meeting app
/// always holds the mic. See thoughts/research/vpio-kills-other-mic-clients.md.
///
/// Speaker bleed (remote audio reaching the mic on speaker output) is therefore handled where it
/// costs nobody else's audio: TurnMerger flags a "me" turn that duplicates a concurrent "other"
/// turn. That is detection after the fact rather than acoustic prevention, so HEADPHONES REMAIN
/// THE SAFE FALLBACK - see the module doc in Listen.swift.
///
/// HANDLES: a mid-session input-device change (e.g. switching from the built-in mic to AirPods
/// mid-meeting). AVAudioEngine posts `.AVAudioEngineConfigurationChange` when the DEFAULT INPUT
/// DEVICE changes under a running engine, and does NOT reconfigure a running tap for the new
/// device on its own - Apple's guidance (and the well-known "format.sampleRate ==
/// hwFormat.sampleRate" crash reports) is that the app must tear the tap down and reinstall it.
/// Left unhandled, a device switch leaves the tap running against stale state with no signal to
/// the operator that anything changed.
final class MicCapture: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let converter = AudioConverter()
    private var continuation: AsyncStream<RawAudioChunk>.Continuation?
    private var configChangeObserver: NSObjectProtocol?
    private var isStopping = false

    // Serializes stop() against handleConfigurationChange(). The configuration-change
    // notification is registered with `queue: nil`, so its handler runs SYNCHRONOUSLY on whatever
    // thread posted it - an audio-system thread, not the one calling stop(). Without this lock
    // the two race on the `isStopping` flag and on the engine itself: stop() can set isStopping,
    // remove the tap and stop the engine while the handler is midway through its own teardown,
    // having already read isStopping as false - and the handler then reinstalls the tap and calls
    // engine.start() AFTER stop() finished. That leaves the microphone live past shutdown with a
    // tap yielding into a finished continuation, and `listen` reporting a clean exit while still
    // holding the mic. `isStopping` is checked and acted on inside the same critical section that
    // sets it, so the ordering is decided once, not observed twice.
    private let lock = NSLock()

    func start() throws -> AsyncStream<RawAudioChunk> {
        let (stream, continuation) = AsyncStream<RawAudioChunk>.makeStream()
        self.continuation = continuation

        try installTap()

        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            self?.handleConfigurationChange()
        }

        try engine.start()
        return stream
    }

    // MARK: Shared by start() (initial setup) and handleConfigurationChange() (re-setup after a
    // device switch), so a post-switch reconfiguration can't silently diverge from startup.
    private func installTap() throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard let continuation else { return } // set by start() before this is ever called
        let converter = self.converter

        // safeInstallTap, not installTap: AVFoundation RAISES on a format mismatch rather than
        // returning an error, and `format` was read from the hardware a few statements ago - a
        // device change in that window makes it stale. See SafeInstallTap.swift.
        try input.safeInstallTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in
            guard let samples = try? converter.resampleBuffer(buffer), !samples.isEmpty else { return }
            continuation.yield(RawAudioChunk(samples: samples, epochTime: Date().timeIntervalSince1970))
        }
    }

    // MARK: Fires on a mid-session input-device change. Tears down and reinstalls the tap
    // against the new device, per Apple's guidance - the engine does not do this itself. Also
    // surfaces a loud, visible warning (matching printBoxedWarning's existing shape elsewhere in
    // this project) so a human reading run output knows to distrust "me" turns immediately after
    // this timestamp, rather than a silent reconfiguration nobody sees.
    private func handleConfigurationChange() {
        lock.lock()
        defer { lock.unlock() }
        guard !isStopping else { return } // our own stop() can trigger this; ignore during teardown
        printBoxedWarning([
            "# NOTICE: microphone input device changed mid-session - reconfiguring capture.    ",
            "# 'me' turns right around this point carry higher bleed-through risk: a new       ",
            "# device may route the call's audio somewhere the mic can hear it.                ",
        ])
        engine.inputNode.removeTap(onBus: 0)
        if engine.isRunning { engine.stop() }
        do {
            try installTap()
            try engine.start()
        } catch {
            err("Failed to reconfigure microphone capture after a device change: \(error)")
        }
    }

    func stop() {
        // Three phases, deliberately NOT one critical section. Taking the lock across
        // removeObserver would deadlock: removeObserver can block until an in-flight handler
        // returns, while that handler is itself blocked waiting for this lock. So: publish the
        // stopping flag under the lock (any handler that has not yet entered its critical section
        // will now see it and bail), THEN detach the observer with the lock released, THEN tear
        // down under the lock. A handler already past its guard finishes its reconfiguration
        // first and the teardown below undoes it - the engine still ends up stopped.
        lock.lock()
        isStopping = true
        lock.unlock()

        if let configChangeObserver {
            NotificationCenter.default.removeObserver(configChangeObserver)
            self.configChangeObserver = nil
        }

        lock.lock()
        defer { lock.unlock() }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        continuation?.finish()
        continuation = nil
    }
}

// MARK: - System-audio capture ("other")

enum ListenError: Error, LocalizedError {
    case noDisplay
    case screenRecordingDenied
    var errorDescription: String? {
        switch self {
        case .noDisplay:
            return "ScreenCaptureKit reported no displays - cannot capture system audio " +
                "(no display attached?)."
        case .screenRecordingDenied:
            return ScreenRecordingPermission.remediation
        }
    }
}

/// SCStreamOutput/SCStreamDelegate conformer bridging ScreenCaptureKit's Objective-C callback
/// (`stream(_:didOutputSampleBuffer:ofType:)`, invoked on an arbitrary dispatch queue) into the
/// RawAudioChunk AsyncStream the pipeline consumes.
///
/// @unchecked Sendable: the mutable state it touches (the AsyncStream continuation, the
/// AudioConverter) is safe to use from ScreenCaptureKit's callback queue - AudioConverter is
/// itself `Sendable`, and `AsyncStream.Continuation.yield` is documented safe to call
/// concurrently from any queue/thread.
final class SystemAudioTap: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let continuation: AsyncStream<RawAudioChunk>.Continuation
    private let converter = AudioConverter()

    init(continuation: AsyncStream<RawAudioChunk>.Continuation) {
        self.continuation = continuation
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio else { return } // no video SCStreamOutput is ever registered, but guard anyway
        guard let samples = try? converter.resampleSampleBuffer(sampleBuffer), !samples.isEmpty else { return }
        continuation.yield(RawAudioChunk(samples: samples, epochTime: Date().timeIntervalSince1970))
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        err("System-audio capture stopped unexpectedly: \(error)")
        continuation.finish()
    }

    func finish() {
        continuation.finish()
    }
}

/// Starts system-audio (ScreenCaptureKit) capture: whatever the OS is currently playing through
/// output - the call's remote participants. Structurally "other" per the architecture decision:
/// no per-speaker diarization here, every remote voice collapses to "other" (per-name identity
/// is explicitly deferred to offline post-meeting reconciliation, per the handoff contract).
///
/// Verified working in this environment (2026-07-23): a standalone smoke test using this exact
/// SCShareableContent.current -> SCContentFilter -> SCStreamConfiguration(capturesAudio: true)
/// -> SCStream/SCStreamOutput shape received 418 real audio sample buffers over an 8s window
/// while `say` played, using the same Screen Recording TCC grant a prior spike in this project
/// established (tied to the terminal app's identity, not this ad-hoc binary - survives rebuilds).
///
/// API note: SCStream always captures SOME video surface even when only audio output is
/// registered - width/height are pinned to 2x2 and minimumFrameInterval to 1fps to make that
/// unavoidable video side as cheap as possible; no video SCStreamOutput is ever added.
final class SystemAudioCapture: @unchecked Sendable {
    private var stream: SCStream?
    private var tap: SystemAudioTap?

    func start() async throws -> AsyncStream<RawAudioChunk> {
        // Check BEFORE touching SCShareableContent: without the grant, `.current` blocks rather
        // than erroring, which is the "hangs at Starting system-audio capture" failure users hit.
        // Preflight answers instantly and never prompts. See PermissionHealth.swift.
        guard ScreenRecordingPermission.isGranted() else {
            throw ListenError.screenRecordingDenied
        }
        let content = try await SCShareableContent.current
        guard let display = content.displays.first else {
            throw ListenError.noDisplay
        }

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.sampleRate = 16000
        config.channelCount = 1
        config.excludesCurrentProcessAudio = true
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)

        let (asyncStream, continuation) = AsyncStream<RawAudioChunk>.makeStream()
        let tap = SystemAudioTap(continuation: continuation)
        self.tap = tap

        let scStream = SCStream(filter: filter, configuration: config, delegate: tap)
        try scStream.addStreamOutput(tap, type: .audio, sampleHandlerQueue: DispatchQueue(label: "bionic.systemaudio"))
        self.stream = scStream

        try await scStream.startCapture()
        return asyncStream
    }

    func stop() async {
        guard let stream else { return }
        try? await stream.stopCapture()
        tap?.finish()
        tap = nil
        self.stream = nil
    }
}
