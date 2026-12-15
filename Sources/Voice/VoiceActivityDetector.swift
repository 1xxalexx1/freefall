import Foundation

public enum VADTransition: Sendable, Equatable {
    case speechStarted
    case speechEnded
}

public struct VADFrameResult: Sendable, Equatable {
    /// Normalized loudness, 0...1.
    public var level: Float
    public var isSpeech: Bool
    public var transition: VADTransition?
    public init(level: Float, isSpeech: Bool, transition: VADTransition?) {
        self.level = level
        self.isSpeech = isSpeech
        self.transition = transition
    }
}

/// Energy + zero-crossing-rate voice activity detector for 16 kHz mono Float32 PCM.
/// Call `process(samples:)` once per frame (typically 20 ms = 320 samples).
public struct VoiceActivityDetector: Sendable {
    public var onsetFrames: Int
    public var hangoverFrames: Int
    public var energyThresholdMultiplier: Float
    public var minRMSThreshold: Float
    /// Speech-band ZCR limits (fraction of sample pairs that cross zero).
    public var zcrRange: ClosedRange<Float>
    /// EMA coefficient for the noise-floor tracker.
    public var noiseFloorAlpha: Float
    /// Upper cap on the adaptive noise floor so loud clicks/speech outside the
    /// speech ZCR band can never poison the threshold and blind the detector.
    public var maxNoiseFloor: Float
    /// RMS that maps to level 1.0.
    public var levelFullScaleRMS: Float

    public private(set) var noiseFloor: Float
    public private(set) var isSpeaking = false
    private var onsetCount = 0
    private var silenceCount = 0

    public init(onsetFrames: Int = 3,
                hangoverFrames: Int = 10,
                energyThresholdMultiplier: Float = 3.0,
                minRMSThreshold: Float = 0.01,
                zcrRange: ClosedRange<Float> = 0.01...0.45,
                noiseFloorAlpha: Float = 0.05,
                maxNoiseFloor: Float = 0.03,
                levelFullScaleRMS: Float = 0.25) {
        self.onsetFrames = max(1, onsetFrames)
        self.hangoverFrames = max(0, hangoverFrames)
        self.energyThresholdMultiplier = energyThresholdMultiplier
        self.minRMSThreshold = minRMSThreshold
        self.zcrRange = zcrRange
        self.noiseFloorAlpha = noiseFloorAlpha
        self.maxNoiseFloor = max(0.001, maxNoiseFloor)
        self.levelFullScaleRMS = levelFullScaleRMS
        self.noiseFloor = 0
    }

    public mutating func reset() {
        noiseFloor = 0
        isSpeaking = false
        onsetCount = 0
        silenceCount = 0
    }

    public mutating func process(samples: [Float]) -> VADFrameResult {
        guard !samples.isEmpty else {
            return VADFrameResult(level: 0, isSpeech: isSpeaking, transition: nil)
        }
        var sumSquares: Float = 0
        var crossings = 0
        var prev = samples[0]
        for s in samples {
            sumSquares += s * s
            if (s >= 0) != (prev >= 0) { crossings += 1 }
            prev = s
        }
        let rms = (sumSquares / Float(samples.count)).squareRoot()
        let zcr = samples.count > 1 ? Float(crossings) / Float(samples.count - 1) : 0
        let level = min(1, max(0, rms / levelFullScaleRMS))

        let threshold = max(minRMSThreshold, noiseFloor * energyThresholdMultiplier)
        let candidate = rms > threshold && zcrRange.contains(zcr)

        var transition: VADTransition?
        if isSpeaking {
            if candidate {
                silenceCount = 0
            } else {
                silenceCount += 1
                if silenceCount > hangoverFrames {
                    isSpeaking = false
                    silenceCount = 0
                    onsetCount = 0
                    transition = .speechEnded
                }
            }
        } else if candidate {
            onsetCount += 1
            if onsetCount >= onsetFrames {
                isSpeaking = true
                onsetCount = 0
                silenceCount = 0
                transition = .speechStarted
            }
        } else {
            onsetCount = 0
            // Adapt the noise floor only on quiet background frames; never let loud
            // speech/sibilants/clicks outside `zcrRange` poison the floor upward.
            let clamped = min(rms, maxNoiseFloor)
            if noiseFloor == 0 {
                noiseFloor = clamped
            } else if clamped < noiseFloor {
                // Decay downward faster when room quiets back down.
                noiseFloor += (noiseFloorAlpha * 2.0) * (clamped - noiseFloor)
            } else if rms <= maxNoiseFloor {
                noiseFloor = min(maxNoiseFloor, noiseFloor + noiseFloorAlpha * (clamped - noiseFloor))
            }
        }
        return VADFrameResult(level: level, isSpeech: isSpeaking, transition: transition)
    }
}
