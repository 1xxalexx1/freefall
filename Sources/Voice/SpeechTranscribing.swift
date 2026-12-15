import Foundation
import AVFoundation
import Speech

/// Streaming speech-to-text engine fed with 16 kHz mono Float32 PCM.
public protocol SpeechTranscribing: Sendable {
    func start(locale: Locale) async throws -> AsyncStream<TranscriptionChunk>
    func appendAudio(_ samples: [Float]) async
    /// No more audio will arrive; flush remaining results.
    func finishAudio() async
    /// Called when the VAD sees an utterance end. Engines that need explicit
    /// utterance flushing (e.g. Whisper HTTP) override this; default is a no-op.
    func utteranceEnded() async
    func stop() async
}

public extension SpeechTranscribing {
    func utteranceEnded() async {}
}

func makePCMBuffer(_ samples: [Float], sampleRate: Double = 16_000) -> AVAudioPCMBuffer? {
    guard !samples.isEmpty,
          let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
          let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
          let dst = buffer.floatChannelData?[0] else { return nil }
    buffer.frameLength = AVAudioFrameCount(samples.count)
    samples.withUnsafeBufferPointer { src in
        dst.update(from: src.baseAddress!, count: samples.count)
    }
    return buffer
}

/// One recognition task's worth of Apple speech recognition. The engine rotates segments when
/// one finishes (final result, Apple's ~60 s limit, or a transient error).
protocol SpeechRecognitionSegment: Sendable {
    /// True when the segment should be closed and replaced at each VAD utterance end
    /// (`SFSpeechRecognizer` only finalizes once per request).
    var rotatesPerUtterance: Bool { get }
    func start(locale: Locale) async throws -> AsyncStream<TranscriptionChunk>
    func append(_ samples: [Float]) async
    /// Ends audio for this segment; it flushes its final result and then finishes its stream.
    func finish() async
    func stop() async
}

/// On-device Apple speech engine: `SpeechAnalyzer`/`SpeechTranscriber` on macOS 26+
/// when available, otherwise `SFSpeechRecognizer` with `requiresOnDeviceRecognition`.
///
/// Self-healing: the stream returned by `start` stays open for the whole `start()`...`stop()`
/// lifetime. Whenever the underlying recognition task ends while still running, a fresh one is
/// spun up (150 ms backoff after failures) and keeps feeding the same stream.
public actor AppleSpeechTranscriberEngine: SpeechTranscribing {
    /// Consecutive failed segments (start error or near-instant empty end) before giving up.
    static let maxConsecutiveErrors = 5
    static let errorBackoff: Duration = .milliseconds(150)
    /// A segment that ends without any chunk faster than this counts as a failure.
    static let minHealthySegmentLifetime: Duration = .seconds(2)

    private let makeSegment: @Sendable () -> any SpeechRecognitionSegment
    private var segment: (any SpeechRecognitionSegment)?
    private var segmentID = 0
    private var output: AsyncStream<TranscriptionChunk>.Continuation?
    private var pumps: [Int: Task<Void, Never>] = [:]
    private var locale = Locale(identifier: "en-US")
    private var consecutiveErrors = 0
    private var rotating = false

    public private(set) var isRunning = false
    /// Number of recognition segments started since `start` (diagnostics/tests).
    public private(set) var segmentsStarted = 0

    public init() {
        self.makeSegment = {
            if #available(macOS 26, *), SpeechTranscriber.isAvailable {
                return ModernBackend()
            }
            return LegacyBackend()
        }
    }

    init(segmentFactory: @escaping @Sendable () -> any SpeechRecognitionSegment) {
        self.makeSegment = segmentFactory
    }

    public func start(locale: Locale) async throws -> AsyncStream<TranscriptionChunk> {
        if isRunning { throw VoiceError.alreadyActive }
        self.locale = locale
        isRunning = true
        consecutiveErrors = 0
        segmentsStarted = 0
        let (stream, cont) = AsyncStream<TranscriptionChunk>.makeStream(bufferingPolicy: .unbounded)
        output = cont
        do {
            try await launchSegment()
        } catch {
            isRunning = false
            output = nil
            cont.finish()
            throw error
        }
        return stream
    }

    public func appendAudio(_ samples: [Float]) async { await segment?.append(samples) }

    public func finishAudio() async { await segment?.finish() }

    /// On VAD utterance end, a per-utterance segment (`SFSpeechRecognizer`) is told to flush its
    /// final transcript, and a fresh segment immediately takes over the following audio.
    public func utteranceEnded() async {
        guard isRunning, !rotating, let old = segment, old.rotatesPerUtterance else { return }
        rotating = true
        defer { rotating = false }
        do {
            try await launchSegment()
        } catch {
            // The old segment ends after flushing; its end triggers the normal recovery path.
            segment = old
        }
        await old.finish()
    }

    public func stop() async {
        isRunning = false
        let current = segment
        segment = nil
        segmentID += 1
        let tasks = pumps
        pumps.removeAll()
        await current?.stop()
        tasks.values.forEach { $0.cancel() }
        output?.finish()
        output = nil
    }

    // MARK: - Segment rotation

    /// Starts a new segment and makes it current. The previous current segment (if any) is left
    /// to drain; its pump keeps forwarding until it finishes.
    private func launchSegment() async throws {
        let fresh = makeSegment()
        let inner = try await fresh.start(locale: locale)
        guard isRunning else {
            await fresh.stop()
            return
        }
        segmentID += 1
        segmentsStarted += 1
        let id = segmentID
        segment = fresh
        let startedAt = ContinuousClock.now
        pumps[id] = Task { [weak self] in
            var produced = false
            for await chunk in inner {
                produced = true
                await self?.forward(chunk)
            }
            let lifetime = ContinuousClock.now - startedAt
            await self?.segmentEnded(id: id, produced: produced, lifetime: lifetime)
        }
    }

    private func forward(_ chunk: TranscriptionChunk) {
        guard isRunning else { return }
        consecutiveErrors = 0
        output?.yield(chunk)
    }

    private func segmentEnded(id: Int, produced: Bool, lifetime: Duration) async {
        pumps[id] = nil
        // Only the current segment's end triggers recovery; rotated-out segments just drain.
        guard isRunning, id == segmentID else { return }
        let failed = !produced && lifetime < Self.minHealthySegmentLifetime
        let dead = segment
        segment = nil
        await dead?.stop()
        if failed {
            consecutiveErrors += 1
        } else {
            consecutiveErrors = 0
        }
        while isRunning, segment == nil {
            if consecutiveErrors >= Self.maxConsecutiveErrors {
                isRunning = false
                output?.finish()
                output = nil
                return
            }
            if consecutiveErrors > 0 {
                try? await Task.sleep(for: Self.errorBackoff)
                guard isRunning, segment == nil else { return }
            }
            do {
                try await launchSegment()
            } catch {
                consecutiveErrors += 1
            }
        }
    }
}

@available(macOS 26, *)
private actor ModernBackend: SpeechRecognitionSegment {
    /// Rotate per utterance so `SpeechAnalyzer` flushes cleanly after each prompt
    /// and never stalls on long continuous sessions.
    nonisolated let rotatesPerUtterance = true
    private var analyzer: SpeechAnalyzer?
    private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var resultsTask: Task<Void, Never>?
    private var converter: AVAudioConverter?
    private var analyzerFormat: AVAudioFormat?

    func start(locale: Locale) async throws -> AsyncStream<TranscriptionChunk> {
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw VoiceError.transcriberUnavailable("unsupported locale \(locale.identifier)")
        }
        let transcriber = SpeechTranscriber(locale: supported, preset: .progressiveTranscription)
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
        self.analyzer = analyzer
        self.analyzerFormat = format
        if let format,
           let src = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
           src != format {
            converter = AVAudioConverter(from: src, to: format)
        }

        let (input, inputCont) = AsyncStream<AnalyzerInput>.makeStream()
        inputContinuation = inputCont
        let (out, outCont) = AsyncStream<TranscriptionChunk>.makeStream()
        resultsTask = Task {
            do {
                for try await result in transcriber.results {
                    outCont.yield(TranscriptionChunk(text: String(result.text.characters), isFinal: result.isFinal))
                }
            } catch {}
            outCont.finish()
        }
        try await analyzer.start(inputSequence: input)
        return out
    }

    func append(_ samples: [Float]) async {
        guard let inputContinuation, let buffer = makePCMBuffer(samples) else { return }
        guard let converter, let format = analyzerFormat else {
            inputContinuation.yield(AnalyzerInput(buffer: buffer))
            return
        }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * format.sampleRate / 16_000) + 16
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
        var supplied = false
        var error: NSError?
        converter.reset()
        converter.convert(to: out, error: &error) { _, status in
            if supplied { status.pointee = .noDataNow; return nil }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        if error == nil, out.frameLength > 0 { inputContinuation.yield(AnalyzerInput(buffer: out)) }
    }

    func finish() async {
        inputContinuation?.finish()
        inputContinuation = nil
        try? await analyzer?.finalizeAndFinishThroughEndOfInput()
    }

    func stop() async {
        inputContinuation?.finish()
        inputContinuation = nil
        await analyzer?.cancelAndFinishNow()
        analyzer = nil
        resultsTask?.cancel()
        resultsTask = nil
    }
}

private final class LegacyBackend: SpeechRecognitionSegment, @unchecked Sendable {
    let rotatesPerUtterance = true
    private struct State {
        var request: SFSpeechAudioBufferRecognitionRequest?
        var task: SFSpeechRecognitionTask?
    }
    private let state = NSLock()
    private var current = State()

    private func withState<T>(_ body: (inout State) -> T) -> T {
        state.lock()
        defer { state.unlock() }
        return body(&current)
    }

    func start(locale: Locale) async throws -> AsyncStream<TranscriptionChunk> {
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
            throw VoiceError.transcriberUnavailable("SFSpeechRecognizer unavailable for \(locale.identifier)")
        }
        guard recognizer.supportsOnDeviceRecognition else {
            throw VoiceError.transcriberUnavailable("on-device recognition unsupported for \(locale.identifier)")
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        let (stream, cont) = AsyncStream<TranscriptionChunk>.makeStream()
        let task = recognizer.recognitionTask(with: request) { result, error in
            if let result {
                cont.yield(TranscriptionChunk(text: result.bestTranscription.formattedString, isFinal: result.isFinal))
            }
            if error != nil || result?.isFinal == true { cont.finish() }
        }
        withState { $0 = State(request: request, task: task) }
        return stream
    }

    func append(_ samples: [Float]) async {
        let request = withState { $0.request }
        if let buffer = makePCMBuffer(samples) { request?.append(buffer) }
    }

    func finish() async {
        withState { $0.request }?.endAudio()
    }

    func stop() async {
        let old = withState { s -> State in let o = s; s = State(); return o }
        old.request?.endAudio()
        old.task?.cancel()
    }
}
