import XCTest
@testable import Voice

private final class FakeAudioCapture: AudioFrameCapturing, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncStream<[Float]>.Continuation?
    private(set) var startCount = 0
    private(set) var stopCount = 0
    var startError: Error?

    func start() throws -> AsyncStream<[Float]> {
        lock.lock()
        defer { lock.unlock() }
        if let startError { throw startError }
        startCount += 1
        let (stream, cont) = AsyncStream<[Float]>.makeStream()
        continuation = cont
        return stream
    }

    func emit(_ samples: [Float]) {
        lock.lock()
        let cont = continuation
        lock.unlock()
        cont?.yield(samples)
    }

    func stop() {
        lock.lock()
        stopCount += 1
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.finish()
    }
}

private actor FakeSpeechTranscriber: SpeechTranscribing {
    private var continuation: AsyncStream<TranscriptionChunk>.Continuation?
    private(set) var startCount = 0
    private(set) var appendedSampleCount = 0
    private(set) var finishCount = 0
    private(set) var utteranceEndedCount = 0
    private(set) var stopCount = 0
    var startError: Error?

    func setStartError(_ error: Error?) {
        startError = error
    }

    func start(locale: Locale) async throws -> AsyncStream<TranscriptionChunk> {
        if let startError { throw startError }
        startCount += 1
        let (stream, cont) = AsyncStream<TranscriptionChunk>.makeStream()
        continuation = cont
        return stream
    }

    func appendAudio(_ samples: [Float]) async {
        appendedSampleCount += samples.count
    }

    func finishAudio() async {
        finishCount += 1
    }

    func utteranceEnded() async {
        utteranceEndedCount += 1
    }

    func stop() async {
        stopCount += 1
        continuation?.finish()
        continuation = nil
    }

    func emit(_ chunk: TranscriptionChunk) {
        continuation?.yield(chunk)
    }

    /// Ends the current stream as if the recognizer gave up on its own (isFinal / ~60 s limit).
    func endStream() {
        continuation?.finish()
        continuation = nil
    }

    var hasLiveStream: Bool { continuation != nil }
}

/// Fake Apple recognition segment: yields pushed chunks, ends when finished or told to end.
private final class FakeSegment: SpeechRecognitionSegment, @unchecked Sendable {
    let rotatesPerUtterance: Bool
    private let lock = NSLock()
    private var continuation: AsyncStream<TranscriptionChunk>.Continuation?
    private(set) var finishCount = 0
    private(set) var stopCount = 0
    private(set) var appended = 0

    init(rotatesPerUtterance: Bool) { self.rotatesPerUtterance = rotatesPerUtterance }

    func start(locale: Locale) async throws -> AsyncStream<TranscriptionChunk> {
        let (stream, cont) = AsyncStream<TranscriptionChunk>.makeStream()
        lock.withLock { continuation = cont }
        return stream
    }

    func append(_ samples: [Float]) async { lock.withLock { appended += samples.count } }

    func finish() async {
        let cont = lock.withLock { () -> AsyncStream<TranscriptionChunk>.Continuation? in
            finishCount += 1
            defer { continuation = nil }
            return continuation
        }
        cont?.yield(TranscriptionChunk(text: "flushed", isFinal: true))
        cont?.finish()
    }

    func stop() async {
        let cont = lock.withLock { () -> AsyncStream<TranscriptionChunk>.Continuation? in
            stopCount += 1
            defer { continuation = nil }
            return continuation
        }
        cont?.finish()
    }

    func emit(_ chunk: TranscriptionChunk) { _ = lock.withLock { continuation?.yield(chunk) } }
    func end() {
        let cont = lock.withLock { () -> AsyncStream<TranscriptionChunk>.Continuation? in
            defer { continuation = nil }
            return continuation
        }
        cont?.finish()
    }
}

private final class SegmentFactory: @unchecked Sendable {
    private let lock = NSLock()
    private var made: [FakeSegment] = []
    let rotatesPerUtterance: Bool
    init(rotatesPerUtterance: Bool) { self.rotatesPerUtterance = rotatesPerUtterance }
    func make() -> FakeSegment {
        let seg = FakeSegment(rotatesPerUtterance: rotatesPerUtterance)
        lock.withLock { made.append(seg) }
        return seg
    }
    var segments: [FakeSegment] { lock.withLock { made } }
}

private final class ChunkCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [TranscriptionChunk] = []
    private var ended = false
    func append(_ c: TranscriptionChunk) { lock.withLock { items.append(c) } }
    func markEnded() { lock.withLock { ended = true } }
    var snapshot: [TranscriptionChunk] { lock.withLock { items } }
    var didEnd: Bool { lock.withLock { ended } }
}

private final class LockedEventCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [VoiceEvent] = []

    func append(_ event: VoiceEvent) {
        lock.lock()
        items.append(event)
        lock.unlock()
    }

    var snapshot: [VoiceEvent] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

final class VoiceSessionControllerTests: XCTestCase {
    private static let frameSize = 320

    private func sineFrame(frameIndex: Int, amplitude: Float = 0.2) -> [Float] {
        let offset = frameIndex * Self.frameSize
        return (0..<Self.frameSize).map { i in
            let t = Double(offset + i) / 16_000.0
            return amplitude * Float(sin(2 * Double.pi * 440 * t))
        }
    }

    private func silenceFrame() -> [Float] {
        [Float](repeating: 0, count: Self.frameSize)
    }

    private func waitUntil(timeoutMs: Int = 2000, condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    func testFullVoicePipelineEventsAndCleanStop() async throws {
        let capture = FakeAudioCapture()
        let transcriber = FakeSpeechTranscriber()
        let vad = VoiceActivityDetector(onsetFrames: 2, hangoverFrames: 2)
        let stabilizer = PartialTranscriptStabilizer(stabilityWindowMs: 50, minWords: 3)

        let controller = VoiceSessionController(
            capture: capture,
            transcriber: transcriber,
            vad: vad,
            stabilizer: stabilizer,
            frameSize: Self.frameSize
        )

        let collector = LockedEventCollector()
        let consumer = Task {
            for await event in controller.events {
                collector.append(event)
            }
        }
        defer { consumer.cancel() }

        try await controller.start()
        let activeAfterStart = await controller.isActive
        XCTAssertTrue(activeAfterStart)

        // Starting while already active throws .alreadyActive
        do {
            try await controller.start()
            XCTFail("Expected VoiceError.alreadyActive")
        } catch let error as VoiceError {
            XCTAssertEqual(error, .alreadyActive)
        }

        // Feed 2 speech frames -> triggers audioLevel + speechStarted (barge-in)
        capture.emit(sineFrame(frameIndex: 0))
        capture.emit(sineFrame(frameIndex: 1))

        let sawSpeechStart = await waitUntil {
            collector.snapshot.contains(.speechStarted)
        }
        XCTAssertTrue(sawSpeechStart)

        // Emit partial transcript -> unstable first, then stable after 50ms window
        await transcriber.emit(TranscriptionChunk(text: "open safari and search", isFinal: false))

        let sawStablePartial = await waitUntil {
            collector.snapshot.contains(.partialTranscript(text: "open safari and search", isStable: true))
        }
        XCTAssertTrue(sawStablePartial)
        XCTAssertTrue(collector.snapshot.contains(.partialTranscript(text: "open safari and search", isStable: false)))

        // Emit final transcript
        await transcriber.emit(TranscriptionChunk(text: "open safari and search news", isFinal: true))

        let sawFinal = await waitUntil {
            collector.snapshot.contains(.finalTranscript(text: "open safari and search news"))
        }
        XCTAssertTrue(sawFinal)

        // Feed trailing silence > hangoverFrames -> triggers speechEnded & utteranceEnded
        for _ in 0..<3 {
            capture.emit(silenceFrame())
        }
        let sawSpeechEnd = await waitUntil {
            collector.snapshot.contains(.speechEnded)
        }
        XCTAssertTrue(sawSpeechEnd)

        // Verify audio levels are within 0...1
        let levels = collector.snapshot.compactMap { event -> Float? in
            if case .audioLevel(let l) = event { return l }
            return nil
        }
        XCTAssertGreaterThanOrEqual(levels.count, 5)
        for level in levels {
            XCTAssertGreaterThanOrEqual(level, 0)
            XCTAssertLessThanOrEqual(level, 1)
        }

        // Clean stop tears down capture & transcriber
        await controller.stop()
        let activeAfterStop = await controller.isActive
        XCTAssertFalse(activeAfterStop)
        XCTAssertEqual(capture.stopCount, 1)

        let finishCount = await transcriber.finishCount
        let stopCount = await transcriber.stopCount
        let utteranceEndedCount = await transcriber.utteranceEndedCount
        let appendedSamples = await transcriber.appendedSampleCount
        XCTAssertEqual(finishCount, 1)
        XCTAssertEqual(stopCount, 1)
        XCTAssertEqual(utteranceEndedCount, 1)
        XCTAssertGreaterThanOrEqual(appendedSamples, Self.frameSize * 5)
    }

    func testTranscriberStartFailureStopsCaptureAndEmitsError() async {
        let capture = FakeAudioCapture()
        let transcriber = FakeSpeechTranscriber()
        await transcriber.setStartError(VoiceError.transcriberUnavailable("offline"))

        let controller = VoiceSessionController(capture: capture, transcriber: transcriber)
        let collector = LockedEventCollector()
        let consumer = Task {
            for await event in controller.events {
                collector.append(event)
            }
        }
        defer { consumer.cancel() }

        do {
            try await controller.start()
            XCTFail("Expected start() to throw")
        } catch let error as VoiceError {
            XCTAssertEqual(error, .transcriberUnavailable("offline"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let isActive = await controller.isActive
        XCTAssertFalse(isActive)
        XCTAssertEqual(capture.stopCount, 1)

        let sawError = await waitUntil {
            collector.snapshot.contains { event in
                if case .error = event { return true }
                return false
            }
        }
        XCTAssertTrue(sawError)
    }

    func testConfirmationMatcher() {
        // Approvals
        XCTAssertEqual(VoiceConfirmationMatcher.match("yes"), .approve)
        XCTAssertEqual(VoiceConfirmationMatcher.match("Confirm!"), .approve)
        XCTAssertEqual(VoiceConfirmationMatcher.match("go ahead please"), .approve)
        XCTAssertEqual(VoiceConfirmationMatcher.match("do it"), .approve)
        XCTAssertEqual(VoiceConfirmationMatcher.match("okay proceed"), .approve)

        // Denials
        XCTAssertEqual(VoiceConfirmationMatcher.match("no"), .deny)
        XCTAssertEqual(VoiceConfirmationMatcher.match("Cancel"), .deny)
        XCTAssertEqual(VoiceConfirmationMatcher.match("stop right now"), .deny)
        XCTAssertEqual(VoiceConfirmationMatcher.match("abort"), .deny)
        XCTAssertEqual(VoiceConfirmationMatcher.match("don't"), .deny)

        // Deny takes precedence over approve
        XCTAssertEqual(VoiceConfirmationMatcher.match("don't do it"), .deny)
        XCTAssertEqual(VoiceConfirmationMatcher.match("don\u{2019}t do it"), .deny)
        XCTAssertEqual(VoiceConfirmationMatcher.match("no, don't go ahead"), .deny)
        XCTAssertEqual(VoiceConfirmationMatcher.match("do not confirm"), .deny)

        // Unmatched
        XCTAssertNil(VoiceConfirmationMatcher.match(""))
        XCTAssertNil(VoiceConfirmationMatcher.match("   "))
        XCTAssertNil(VoiceConfirmationMatcher.match("open safari and check mail"))
        // Substring safety: "nothing" should not match "no", "yesterday" should not match "yes"
        XCTAssertNil(VoiceConfirmationMatcher.match("nothing happened yesterday"))
    }
    // MARK: - Self-healing voice

    func testTranscriberStreamEndingAfterUtteranceOneIsRestartedAndUtteranceTwoTranscribes() async throws {
        let capture = FakeAudioCapture()
        let transcriber = FakeSpeechTranscriber()
        let controller = VoiceSessionController(capture: capture, transcriber: transcriber, frameSize: Self.frameSize)
        let collector = LockedEventCollector()
        let consumer = Task {
            for await event in controller.events { collector.append(event) }
        }
        defer { consumer.cancel() }

        try await controller.start()
        await transcriber.emit(TranscriptionChunk(text: "open safari", isFinal: true))
        let sawFirst = await waitUntil { collector.snapshot.contains(.finalTranscript(text: "open safari")) }
        XCTAssertTrue(sawFirst)

        // Recognizer gives up on its own after utterance 1 (isFinal / Apple's ~60 s limit).
        await transcriber.endStream()

        var restarted = false
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            let starts = await transcriber.startCount
            let live = await transcriber.hasLiveStream
            if starts == 2 && live { restarted = true; break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(restarted, "controller must restart the transcriber instead of going deaf")
        let stillActive = await controller.isActive
        XCTAssertTrue(stillActive)
        let restarts = await controller.transcriberRestartCount
        XCTAssertEqual(restarts, 1)
        XCTAssertEqual(capture.stopCount, 0, "capture must keep running across a transcriber restart")

        await transcriber.emit(TranscriptionChunk(text: "now search for news", isFinal: true))
        let sawSecond = await waitUntil { collector.snapshot.contains(.finalTranscript(text: "now search for news")) }
        XCTAssertTrue(sawSecond)
        XCTAssertFalse(collector.snapshot.contains { if case .error = $0 { return true }; return false })

        await controller.stop()
        let activeAfterStop = await controller.isActive
        XCTAssertFalse(activeAfterStop)
        let startsAfterStop = await transcriber.startCount
        XCTAssertEqual(startsAfterStop, 2, "a deliberate stop must not trigger a restart")
    }

    func testTranscriberThatKeepsDyingSurfacesErrorAndStops() async throws {
        let capture = FakeAudioCapture()
        let transcriber = FakeSpeechTranscriber()
        let controller = VoiceSessionController(capture: capture, transcriber: transcriber, frameSize: Self.frameSize)
        let collector = LockedEventCollector()
        let consumer = Task {
            for await event in controller.events { collector.append(event) }
        }
        defer { consumer.cancel() }

        try await controller.start()
        for _ in 0...VoiceSessionController.maxRestartsWithoutTranscript {
            let before = await transcriber.startCount
            await transcriber.endStream()
            let deadline = Date().addingTimeInterval(1)
            while Date() < deadline {
                let now = await transcriber.startCount
                let active = await controller.isActive
                if now > before || !active { break }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        let sawError = await waitUntil {
            collector.snapshot.contains { if case .error = $0 { return true }; return false }
        }
        XCTAssertTrue(sawError, "a transcriber that never recovers must surface an error, not go silently deaf")
        let active = await controller.isActive
        XCTAssertFalse(active)
    }

    func testAppleEngineRotatesFinishedSegmentsIntoSameOuterStream() async throws {
        let factory = SegmentFactory(rotatesPerUtterance: false)
        let engine = AppleSpeechTranscriberEngine(segmentFactory: { factory.make() })
        let stream = try await engine.start(locale: Locale(identifier: "en-US"))
        let collector = ChunkCollector()
        let reader = Task {
            for await chunk in stream { collector.append(chunk) }
            collector.markEnded()
        }
        defer { reader.cancel() }

        factory.segments[0].emit(TranscriptionChunk(text: "first", isFinal: true))
        factory.segments[0].end()   // task ends after isFinal / timeout
        let rotated = await waitUntil { factory.segments.count == 2 }
        XCTAssertTrue(rotated)
        let running = await engine.isRunning
        XCTAssertTrue(running)

        factory.segments[1].emit(TranscriptionChunk(text: "second", isFinal: true))
        let gotBoth = await waitUntil { collector.snapshot.map(\.text) == ["first", "second"] }
        XCTAssertTrue(gotBoth, "chunks: \(collector.snapshot)")
        XCTAssertFalse(collector.didEnd, "outer stream must stay open across segment rotation")

        await engine.appendAudio([Float](repeating: 0.1, count: 160))
        XCTAssertEqual(factory.segments[1].appended, 160, "audio goes to the fresh segment")

        await engine.stop()
        let ended = await waitUntil { collector.didEnd }
        XCTAssertTrue(ended)
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(factory.segments.count, 2, "stop must not spawn another segment")
    }

    func testAppleEngineUtteranceEndedFlushesAndRotatesLegacyStyleSegments() async throws {
        let factory = SegmentFactory(rotatesPerUtterance: true)
        let engine = AppleSpeechTranscriberEngine(segmentFactory: { factory.make() })
        let stream = try await engine.start(locale: Locale(identifier: "en-US"))
        let collector = ChunkCollector()
        let reader = Task {
            for await chunk in stream { collector.append(chunk) }
            collector.markEnded()
        }
        defer { reader.cancel() }

        await engine.utteranceEnded()
        XCTAssertEqual(factory.segments.count, 2, "a fresh request must take over immediately")
        XCTAssertEqual(factory.segments[0].finishCount, 1, "the finished utterance is flushed via endAudio")
        let flushed = await waitUntil { collector.snapshot.contains(TranscriptionChunk(text: "flushed", isFinal: true)) }
        XCTAssertTrue(flushed)

        // The drained old segment ending must not trigger a second rotation.
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(factory.segments.count, 2)
        factory.segments[1].emit(TranscriptionChunk(text: "next utterance", isFinal: false))
        let gotNext = await waitUntil { collector.snapshot.contains(TranscriptionChunk(text: "next utterance", isFinal: false)) }
        XCTAssertTrue(gotNext)
        XCTAssertFalse(collector.didEnd)
        await engine.stop()
    }

    func testAppleEngineGivesUpAfterRepeatedInstantFailures() async throws {
        let factory = SegmentFactory(rotatesPerUtterance: false)
        let engine = AppleSpeechTranscriberEngine(segmentFactory: {
            let seg = factory.make()
            Task { try? await Task.sleep(nanoseconds: 5_000_000); seg.end() }
            return seg
        })
        let stream = try await engine.start(locale: Locale(identifier: "en-US"))
        let collector = ChunkCollector()
        let reader = Task {
            for await chunk in stream { collector.append(chunk) }
            collector.markEnded()
        }
        defer { reader.cancel() }
        let ended = await waitUntil(timeoutMs: 5000) { collector.didEnd }
        XCTAssertTrue(ended, "outer stream must end after the consecutive-error guard trips")
        XCTAssertEqual(factory.segments.count, AppleSpeechTranscriberEngine.maxConsecutiveErrors)
        let running = await engine.isRunning
        XCTAssertFalse(running)
    }
}
