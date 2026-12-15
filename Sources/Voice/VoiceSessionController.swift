import Foundation

/// Wires capture -> VAD -> transcriber -> stabilizer and publishes `VoiceEvent`s.
/// Raw audio exists only in memory and is zeroed right after it is fed to VAD/STT.
public actor VoiceSessionController {
    public nonisolated let events: AsyncStream<VoiceEvent>
    private let continuation: AsyncStream<VoiceEvent>.Continuation

    private let capture: any AudioFrameCapturing
    private let transcriber: any SpeechTranscribing
    private let locale: Locale
    private let clock: @Sendable () -> Double
    private let frameSize: Int
    private let stabilityWindowMs: Double

    private var vad: VoiceActivityDetector
    private var stabilizer: PartialTranscriptStabilizer
    private var pending: [Float] = []
    private var captureTask: Task<Void, Never>?
    private var transcriptTask: Task<Void, Never>?
    private var stabilityTask: Task<Void, Never>?
    private var generation = 0
    private var lastPartial = ""
    private var emittedStable = false
    private var transcriberEpoch = 0
    private var restartsWithoutTranscript = 0

    /// Consecutive transcriber restarts allowed without any transcript in between.
    public static let maxRestartsWithoutTranscript = 2

    public private(set) var isActive = false
    /// How many times the transcriber stream was restarted after ending unexpectedly.
    public private(set) var transcriberRestartCount = 0

    public init(capture: any AudioFrameCapturing,
                transcriber: any SpeechTranscribing,
                vad: VoiceActivityDetector = VoiceActivityDetector(),
                stabilizer: PartialTranscriptStabilizer = PartialTranscriptStabilizer(),
                locale: Locale = Locale(identifier: "en-US"),
                frameSize: Int = 320,
                clock: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime }) {
        let (stream, cont) = AsyncStream<VoiceEvent>.makeStream(bufferingPolicy: .unbounded)
        self.events = stream
        self.continuation = cont
        self.capture = capture
        self.transcriber = transcriber
        self.vad = vad
        self.stabilizer = stabilizer
        self.stabilityWindowMs = stabilizer.stabilityWindowMs
        self.locale = locale
        self.frameSize = max(1, frameSize)
        self.clock = clock
    }

    public func start() async throws {
        guard !isActive else { throw VoiceError.alreadyActive }
        let frames = try capture.start()
        let chunks: AsyncStream<TranscriptionChunk>
        do {
            chunks = try await transcriber.start(locale: locale)
        } catch {
            capture.stop()
            continuation.yield(.error(String(describing: error)))
            throw error
        }
        isActive = true
        vad.reset()
        stabilizer.reset()
        pending.removeAll()
        lastPartial = ""
        emittedStable = false
        restartsWithoutTranscript = 0
        transcriberRestartCount = 0
        captureTask = Task { [weak self] in
            for await frame in frames {
                guard let self else { return }
                await self.handle(frame: frame)
            }
        }
        consume(chunks)
    }

    /// Pumps a transcriber stream; if it ends while the session is still active, restarts it.
    private func consume(_ chunks: AsyncStream<TranscriptionChunk>) {
        transcriberEpoch += 1
        let epoch = transcriberEpoch
        transcriptTask = Task { [weak self] in
            for await chunk in chunks {
                guard let self else { return }
                await self.handle(chunk: chunk)
            }
            guard !Task.isCancelled else { return }
            await self?.transcriberStreamEnded(epoch: epoch)
        }
    }

    private func transcriberStreamEnded(epoch: Int) async {
        guard isActive, epoch == transcriberEpoch else { return }
        guard restartsWithoutTranscript < Self.maxRestartsWithoutTranscript else {
            continuation.yield(.error("Speech recognition stopped and could not be restarted"))
            await stop()
            return
        }
        restartsWithoutTranscript += 1
        transcriberRestartCount += 1
        await transcriber.stop()
        guard isActive, epoch == transcriberEpoch else { return }
        do {
            let chunks = try await transcriber.start(locale: locale)
            guard isActive, epoch == transcriberEpoch else {
                await transcriber.stop()
                return
            }
            consume(chunks)
        } catch {
            guard isActive else { return }
            continuation.yield(.error("Speech recognition restart failed: \(error)"))
            await stop()
        }
    }

    public func stop() async {
        guard isActive else { return }
        isActive = false
        transcriberEpoch += 1
        capture.stop()
        captureTask?.cancel()
        stabilityTask?.cancel()
        generation += 1
        await transcriber.finishAudio()
        await transcriber.stop()
        transcriptTask?.cancel()
        captureTask = nil
        transcriptTask = nil
        stabilityTask = nil
        wipe(&pending)
        if vad.isSpeaking { continuation.yield(.speechEnded) }
        vad.reset()
        stabilizer.reset()
    }

    // MARK: - Internals

    private func handle(frame incoming: [Float]) async {
        guard isActive else { return }
        var chunk = incoming
        pending.append(contentsOf: chunk)
        wipe(&chunk)
        while pending.count >= frameSize {
            var frame = Array(pending.prefix(frameSize))
            pending.removeFirst(frameSize)
            let result = vad.process(samples: frame)
            continuation.yield(.audioLevel(result.level))
            switch result.transition {
            case .speechStarted: continuation.yield(.speechStarted)
            case .speechEnded: continuation.yield(.speechEnded)
            case nil: break
            }
            await transcriber.appendAudio(frame)
            wipe(&frame)
            if result.transition == .speechEnded { await transcriber.utteranceEnded() }
        }
    }

    private func handle(chunk: TranscriptionChunk) {
        guard isActive else { return }
        let text = chunk.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        restartsWithoutTranscript = 0
        generation += 1
        stabilityTask?.cancel()
        stabilityTask = nil
        if chunk.isFinal {
            continuation.yield(.finalTranscript(text: text))
            stabilizer.reset()
            lastPartial = ""
            emittedStable = false
            return
        }
        if text != lastPartial { emittedStable = false }
        lastPartial = text
        let r = stabilizer.update(text: text, at: clock())
        continuation.yield(.partialTranscript(text: text, isStable: r.isStable))
        guard !r.isStable else { emittedStable = true; return }
        let gen = generation
        let nanos = UInt64(max(0, stabilityWindowMs) * 1_000_000)
        stabilityTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled else { return }
            await self?.checkStability(generation: gen)
        }
    }

    private func checkStability(generation gen: Int) {
        guard isActive, gen == generation, !emittedStable, !lastPartial.isEmpty else { return }
        let r = stabilizer.update(text: lastPartial, at: clock())
        if r.isStable {
            emittedStable = true
            continuation.yield(.partialTranscript(text: lastPartial, isStable: true))
        }
    }

    private func wipe(_ buf: inout [Float]) {
        buf.withUnsafeMutableBufferPointer { p in
            if let base = p.baseAddress { memset(base, 0, p.count * MemoryLayout<Float>.size) }
        }
        buf.removeAll(keepingCapacity: false)
    }
}
