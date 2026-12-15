import Foundation
import AVFoundation

/// Source of 16 kHz mono Float32 PCM frames. Implementations capture only between `start()` and `stop()`.
public protocol AudioFrameCapturing: Sendable {
    func start() throws -> AsyncStream<[Float]>
    func stop()
}

/// Microphone capture through an `AVAudioEngine` input tap, resampled to 16 kHz mono Float32.
/// Audio only lives in memory; tap buffers are zeroed once copied out.
///
/// Survives audio hardware changes: on `AVAudioEngineConfigurationChange` (e.g. AirPods
/// connecting or disconnecting) the engine and tap are rebuilt for the new input format while
/// the same frame stream keeps flowing.
public final class AVAudioCaptureEngine: AudioFrameCapturing, @unchecked Sendable {
    public static let sampleRate: Double = 16_000
    static let maxRestartAttempts = 3
    static let restartRetryDelay: TimeInterval = 0.25

    private let lock = NSLock()
    private var engine: AVAudioEngine?
    private var continuation: AsyncStream<[Float]>.Continuation?
    private var configObserver: NSObjectProtocol?
    private var engineGeneration = 0
    private let restartQueue = DispatchQueue(label: "freefall.audio-capture.restart")

    public init() {}

    public func start() throws -> AsyncStream<[Float]> {
        lock.lock()
        defer { lock.unlock() }
        guard engine == nil, continuation == nil else { throw VoiceError.alreadyActive }

        let (stream, continuation) = AsyncStream<[Float]>.makeStream(bufferingPolicy: .bufferingNewest(64))
        let engine: AVAudioEngine
        do {
            engine = try Self.makeRunningEngine(continuation: continuation)
        } catch {
            continuation.finish()
            throw error
        }
        self.engine = engine
        self.continuation = continuation
        engineGeneration += 1
        observeConfigurationChanges(of: engine, generation: engineGeneration)
        continuation.onTermination = { [weak self] _ in self?.stop() }
        return stream
    }

    public func stop() {
        lock.lock()
        let engine = self.engine
        let continuation = self.continuation
        let observer = configObserver
        self.engine = nil
        self.continuation = nil
        self.configObserver = nil
        engineGeneration += 1
        lock.unlock()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        continuation?.finish()
    }

    // MARK: - Hardware change recovery

    private func observeConfigurationChanges(of engine: AVAudioEngine, generation: Int) {
        // Caller holds `lock`.
        if let old = configObserver { NotificationCenter.default.removeObserver(old) }
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.restartQueue.async { self.restartAfterConfigurationChange(generation: generation, attempt: 1) }
        }
    }

    private func restartAfterConfigurationChange(generation: Int, attempt: Int) {
        lock.lock()
        guard generation == engineGeneration, let continuation, let old = engine else {
            lock.unlock()
            return
        }
        old.inputNode.removeTap(onBus: 0)
        old.stop()
        do {
            let fresh = try Self.makeRunningEngine(continuation: continuation)
            engine = fresh
            engineGeneration += 1
            observeConfigurationChanges(of: fresh, generation: engineGeneration)
            lock.unlock()
        } catch {
            lock.unlock()
            guard attempt < Self.maxRestartAttempts else {
                // Device is gone for good: end the stream so the session notices instead of going deaf.
                stop()
                return
            }
            restartQueue.asyncAfter(deadline: .now() + Self.restartRetryDelay) { [weak self] in
                self?.restartAfterConfigurationChange(generation: generation, attempt: attempt + 1)
            }
        }
    }

    // MARK: - Engine construction

    /// Builds an engine with a resampling input tap feeding `continuation`, and starts it.
    private static func makeRunningEngine(continuation: AsyncStream<[Float]>.Continuation) throws -> AVAudioEngine {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw VoiceError.captureUnavailable("no input device")
        }
        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Self.sampleRate,
                                         channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: inputFormat, to: target) else {
            throw VoiceError.captureUnavailable("cannot create 16 kHz converter")
        }

        let box = ConverterBox(converter)
        input.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { buffer, _ in
            defer { Self.zero(buffer) }
            let ratio = Self.sampleRate / inputFormat.sampleRate
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 16
            guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
            var supplied = false
            var error: NSError?
            box.converter.convert(to: out, error: &error) { _, status in
                if supplied { status.pointee = .noDataNow; return nil }
                supplied = true
                status.pointee = .haveData
                return buffer
            }
            guard error == nil, out.frameLength > 0, let data = out.floatChannelData?[0] else {
                Self.zero(out)
                return
            }
            let samples = Array(UnsafeBufferPointer(start: data, count: Int(out.frameLength)))
            Self.zero(out)
            continuation.yield(samples)
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw VoiceError.captureUnavailable(error.localizedDescription)
        }
        return engine
    }

    private static func zero(_ buffer: AVAudioPCMBuffer) {
        guard let channels = buffer.floatChannelData else { return }
        for c in 0..<Int(buffer.format.channelCount) {
            memset(channels[c], 0, Int(buffer.frameCapacity) * MemoryLayout<Float>.size)
        }
    }
}

private final class ConverterBox: @unchecked Sendable {
    let converter: AVAudioConverter
    init(_ c: AVAudioConverter) { converter = c }
}
