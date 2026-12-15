import XCTest
@testable import Voice

final class VADTests: XCTestCase {
    private static let sampleRate: Double = 16_000
    private static let frameSize = 320 // 20 ms at 16 kHz

    private func silenceFrame(count: Int = frameSize) -> [Float] {
        [Float](repeating: 0, count: count)
    }

    private func sineFrame(frequency: Double = 440, amplitude: Float = 0.2, frameIndex: Int = 0, count: Int = frameSize) -> [Float] {
        let offset = frameIndex * count
        return (0..<count).map { i in
            let t = Double(offset + i) / Self.sampleRate
            return amplitude * Float(sin(2 * Double.pi * frequency * t))
        }
    }

    func testPureSilenceProducesZeroLevelAndNoSpeech() {
        var vad = VoiceActivityDetector()
        for _ in 0..<20 {
            let result = vad.process(samples: silenceFrame())
            XCTAssertEqual(result.level, 0, accuracy: 1e-6)
            XCTAssertFalse(result.isSpeech)
            XCTAssertNil(result.transition)
        }
        XCTAssertFalse(vad.isSpeaking)
    }

    func testShortOneFrameImpulseClickIsIgnored() {
        var vad = VoiceActivityDetector(onsetFrames: 3, hangoverFrames: 5)

        // Prime noise floor with silence
        for _ in 0..<5 {
            _ = vad.process(samples: silenceFrame())
        }

        // Single-frame loud impulse / click
        var click = silenceFrame()
        click[10] = 0.9
        click[11] = -0.9
        let clickResult = vad.process(samples: click)
        XCTAssertFalse(clickResult.isSpeech)
        XCTAssertNil(clickResult.transition)

        // Return to silence; onset counter resets and never triggers speech
        for _ in 0..<5 {
            let r = vad.process(samples: silenceFrame())
            XCTAssertFalse(r.isSpeech)
            XCTAssertNil(r.transition)
        }
    }

    func testSustainedSineTriggersSpeechStartedThenSpeechEndedAfterHangover() {
        let onset = 3
        let hangover = 4
        var vad = VoiceActivityDetector(onsetFrames: onset, hangoverFrames: hangover)

        // Warm up with silence
        for _ in 0..<5 {
            let r = vad.process(samples: silenceFrame())
            XCTAssertFalse(r.isSpeech)
            XCTAssertNil(r.transition)
        }

        // First onset - 1 speech frames: still not speaking
        for i in 0..<(onset - 1) {
            let r = vad.process(samples: sineFrame(frameIndex: i))
            XCTAssertFalse(r.isSpeech)
            XCTAssertNil(r.transition)
            XCTAssertGreaterThan(r.level, 0)
        }

        // Onset frame: emits .speechStarted
        let startResult = vad.process(samples: sineFrame(frameIndex: onset - 1))
        XCTAssertTrue(startResult.isSpeech)
        XCTAssertEqual(startResult.transition, .speechStarted)
        XCTAssertTrue(vad.isSpeaking)

        // Sustained speech stays active with no extra transition
        for i in onset..<(onset + 6) {
            let r = vad.process(samples: sineFrame(frameIndex: i))
            XCTAssertTrue(r.isSpeech)
            XCTAssertNil(r.transition)
        }

        // Trailing silence during hangover window: stays active
        for _ in 0..<hangover {
            let r = vad.process(samples: silenceFrame())
            XCTAssertTrue(r.isSpeech)
            XCTAssertNil(r.transition)
        }

        // Frame after hangover (> hangoverFrames): emits .speechEnded
        let endResult = vad.process(samples: silenceFrame())
        XCTAssertFalse(endResult.isSpeech)
        XCTAssertEqual(endResult.transition, .speechEnded)
        XCTAssertFalse(vad.isSpeaking)
    }

    func testWaveformLevelNormalizedWithinZeroToOne() {
        var vad = VoiceActivityDetector(levelFullScaleRMS: 0.25)

        let silent = vad.process(samples: silenceFrame())
        XCTAssertEqual(silent.level, 0, accuracy: 1e-6)

        let quiet = vad.process(samples: sineFrame(amplitude: 0.05))
        XCTAssertGreaterThan(quiet.level, 0)
        XCTAssertLessThan(quiet.level, 1)

        // Amplitude well above full-scale RMS clamps to 1.0
        let loud = vad.process(samples: sineFrame(amplitude: 1.0))
        XCTAssertEqual(loud.level, 1.0, accuracy: 1e-6)
    }

    func testResetClearsStateAndNoiseFloor() {
        var vad = VoiceActivityDetector(onsetFrames: 2, hangoverFrames: 5)

        // Adapt noise floor with low-level hum
        let lowNoise = sineFrame(frequency: 120, amplitude: 0.005)
        for _ in 0..<5 {
            _ = vad.process(samples: lowNoise)
        }
        XCTAssertGreaterThan(vad.noiseFloor, 0)

        // Enter speaking state
        _ = vad.process(samples: sineFrame(amplitude: 0.2, frameIndex: 0))
        let started = vad.process(samples: sineFrame(amplitude: 0.2, frameIndex: 1))
        XCTAssertEqual(started.transition, .speechStarted)
        XCTAssertTrue(vad.isSpeaking)

        vad.reset()
        XCTAssertFalse(vad.isSpeaking)
        XCTAssertEqual(vad.noiseFloor, 0, accuracy: 1e-6)

        // After reset, needs full onsetFrames again to trigger speechStarted
        let r1 = vad.process(samples: sineFrame(amplitude: 0.2, frameIndex: 0))
        XCTAssertFalse(r1.isSpeech)
        XCTAssertNil(r1.transition)
        let r2 = vad.process(samples: sineFrame(amplitude: 0.2, frameIndex: 1))
        XCTAssertTrue(r2.isSpeech)
        XCTAssertEqual(r2.transition, .speechStarted)
    }

    func testEmptyFrameReturnsZeroLevelWithoutTransition() {
        var vad = VoiceActivityDetector()
        let r = vad.process(samples: [])
        XCTAssertEqual(r.level, 0)
        XCTAssertFalse(r.isSpeech)
        XCTAssertNil(r.transition)
    }

    func testLoudNonSpeechSpikesDoNotPoisonNoiseFloor() {
        var vad = VoiceActivityDetector(onsetFrames: 2, hangoverFrames: 3)
        // High-frequency hiss/sibilant outside speech ZCR band (alternating +/-0.5 => ZCR ~ 1.0)
        let loudHiss = (0..<Self.frameSize).map { $0 % 2 == 0 ? Float(0.5) : Float(-0.5) }
        for _ in 0..<20 {
            _ = vad.process(samples: loudHiss)
        }
        XCTAssertLessThanOrEqual(vad.noiseFloor, vad.maxNoiseFloor)

        // Normal speaking voice (amplitude 0.14 => RMS ~ 0.10) must still trigger speechStarted.
        _ = vad.process(samples: sineFrame(amplitude: 0.14, frameIndex: 0))
        let second = vad.process(samples: sineFrame(amplitude: 0.14, frameIndex: 1))
        XCTAssertEqual(second.transition, .speechStarted)
    }
}
