import Foundation
import CoreGraphics
import AppKit
import FreefallCore
import Safety

/// Screen regions (CG global coordinates) occupied by blocklisted apps' windows; masked out of any display frame.
public protocol BlockedRegionProviding: Sendable {
    func blockedRegions(policy: RedactionPolicy) -> [Rect]
}

public struct NoBlockedRegions: BlockedRegionProviding {
    public init() {}
    public func blockedRegions(policy: RedactionPolicy) -> [Rect] { [] }
}

/// On-screen windows of blocklisted apps via `CGWindowListCopyWindowInfo` (names/bounds only, no pixels).
public struct CGWindowBlockedRegionProvider: BlockedRegionProviding {
    public init() {}
    public func blockedRegions(policy: RedactionPolicy) -> [Rect] {
        guard !policy.blocklist.isEmpty,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return [] }
        var verdict: [Int32: Bool] = [:]
        var out: [Rect] = []
        for w in list {
            guard let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let bd = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: bd) else { continue }
            let blocked: Bool
            if let v = verdict[pid] { blocked = v } else {
                let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
                blocked = policy.isBlocked(app: AppContext(bundleID: bundle, appName: w[kCGWindowOwnerName as String] as? String))
                verdict[pid] = blocked
            }
            if blocked { out.append(Rect(x: r.origin.x, y: r.origin.y, width: r.width, height: r.height)) }
        }
        return out
    }
}

/// Carried between observations. Holds fingerprints only, never pixels.
public struct PerceptionState: Sendable, Equatable {
    public var axFingerprint: UInt64?
    public var signature: FrameSignature?
    public var bundleID: String?
    public init(axFingerprint: UInt64? = nil, signature: FrameSignature? = nil, bundleID: String? = nil) {
        self.axFingerprint = axFingerprint; self.signature = signature; self.bundleID = bundleID
    }
}

public struct PerceptionMetrics: Sendable, Equatable {
    public var axMs: Double = 0
    public var captureMs: Double = 0
    public var ocrMs: Double = 0
    public var encodeMs: Double = 0
    public var totalMs: Double = 0
    public var axRawNodes: Int = 0
    public var axNodes: Int = 0
    /// Number of raw pixel buffers wiped before `observe` returned.
    public var buffersZeroed: Int = 0
    /// Non-zero bytes still present in pipeline-owned buffers after wiping (must be 0).
    public var residualNonZeroBytes: Int = 0
    public init() {}
}

public struct Observation: Sendable {
    public var appName: String?
    public var bundleID: String?
    public var windowTitle: String?
    /// Rendered pruned AX tree (one line per node). Empty when redacted.
    public var axText: String
    public var interactiveCount: Int
    public var axTruncated: Bool
    public var frame: MaskedFrame?
    /// Screen rectangle (CG coordinates) shown by `frame`.
    public var imageRegion: Rect?
    /// Set-of-Marks in SCREEN coordinates; `center` is directly usable with click_xy.
    public var marks: [SoMark]
    public var usedCanvasFallback: Bool
    public var imageDecision: ImageAttachDecision
    /// True when the frontmost app is blocklisted: no AX tree, no image.
    public var redacted: Bool
    public var warnings: [String]
    public var metrics: PerceptionMetrics
    public var state: PerceptionState

    public init(appName: String? = nil, bundleID: String? = nil, windowTitle: String? = nil, axText: String = "",
                interactiveCount: Int = 0, axTruncated: Bool = false, frame: MaskedFrame? = nil, imageRegion: Rect? = nil,
                marks: [SoMark] = [], usedCanvasFallback: Bool = false, imageDecision: ImageAttachDecision = .skip,
                redacted: Bool = false, warnings: [String] = [], metrics: PerceptionMetrics = PerceptionMetrics(),
                state: PerceptionState = PerceptionState()) {
        self.appName = appName; self.bundleID = bundleID; self.windowTitle = windowTitle; self.axText = axText
        self.interactiveCount = interactiveCount; self.axTruncated = axTruncated; self.frame = frame
        self.imageRegion = imageRegion; self.marks = marks; self.usedCanvasFallback = usedCanvasFallback
        self.imageDecision = imageDecision; self.redacted = redacted; self.warnings = warnings
        self.metrics = metrics; self.state = state
    }
}

/// AX pass (always) + conditional delta vision + canvas fallback, with privacy masking.
/// All OS access is injected so the whole pipeline runs against fakes.
public struct HybridPerceptionPipeline: Sendable {
    public struct Configuration: Sendable, Equatable {
        public var maxNodes = 300
        public var maxDepth = 20
        /// Fewer interactive AX nodes than this => AX tree is not "rich" => canvas/opaque fallback.
        public var richInteractiveCount = 5
        public var somGridStep: Int? = nil
        public var extraction = AXExtractionLimits()
        public init() {}
    }

    public let appProvider: any FrontmostAppProviding
    public let axExtractor: any AXTreeExtracting
    public let capturer: any FrameCapturing
    public let ocr: any OCRRecognizing
    public let blockedRegions: any BlockedRegionProviding
    public let redaction: RedactionPolicy
    public let masker: PrivacyFrameMasker
    public let diffEngine: PerceptualDiffEngine
    public let composer: SetOfMarksComposer
    public let elementIndex: LiveElementIndex
    public let configuration: Configuration

    public init(appProvider: any FrontmostAppProviding, axExtractor: any AXTreeExtracting, capturer: any FrameCapturing,
                ocr: any OCRRecognizing, blockedRegions: any BlockedRegionProviding = NoBlockedRegions(),
                redaction: RedactionPolicy, masker: PrivacyFrameMasker = PrivacyFrameMasker(),
                diffEngine: PerceptualDiffEngine = PerceptualDiffEngine(), composer: SetOfMarksComposer = SetOfMarksComposer(),
                elementIndex: LiveElementIndex = LiveElementIndex(), configuration: Configuration = Configuration()) {
        self.appProvider = appProvider; self.axExtractor = axExtractor; self.capturer = capturer; self.ocr = ocr
        self.blockedRegions = blockedRegions; self.redaction = redaction; self.masker = masker
        self.diffEngine = diffEngine; self.composer = composer; self.elementIndex = elementIndex; self.configuration = configuration
    }

    private enum Plan { case none, policy, full }

    public func observe(_ request: ObserveRequest, previous: PerceptionState?) async -> Observation {
        await observe(mode: request.mode, previous: previous, crop: request.crop)
    }

    public func observe(mode: ObserveMode, previous: PerceptionState?, crop: Rect? = nil) async -> Observation {
        let clock = ContinuousClock()
        let t0 = clock.now
        var metrics = PerceptionMetrics()
        var warnings: [String] = []

        guard let app = appProvider.frontmostApp() else {
            elementIndex.clear()
            return Observation(warnings: ["no frontmost app"], state: previous ?? PerceptionState())
        }
        if redaction.isBlocked(app: AppContext(bundleID: app.bundleID, appName: app.name)) {
            elementIndex.clear()
            metrics.totalMs = Self.ms(clock.now - t0)
            return Observation(appName: app.name, bundleID: app.bundleID, redacted: true, metrics: metrics,
                               state: PerceptionState(bundleID: app.bundleID))
        }

        // 1. AX pass (always).
        var pruned = PrunedAXTree.empty
        var windowTitle: String?
        var windowFrame: Rect?
        let tAX = clock.now
        do {
            let ex = try axExtractor.extract(app: app, limits: configuration.extraction)
            windowTitle = ex.windowTitle
            windowFrame = ex.windowFrame ?? ex.root?.frame
            metrics.axRawNodes = ex.rawNodeCount
            if let root = ex.root {
                pruned = AXNodePruner.prune(root: root, windowFrame: ex.windowFrame ?? root.frame,
                                            maxNodes: configuration.maxNodes, maxDepth: configuration.maxDepth, redaction: redaction)
                if ex.truncated { pruned.truncated = true }
            }
        } catch {
            warnings.append("ax: \(error)")
        }
        metrics.axMs = Self.ms(clock.now - tAX)
        metrics.axNodes = pruned.nodes.count
        elementIndex.replace(with: pruned.handles)

        let axBody = pruned.render()
        let fingerprint = Self.fnv1a(axBody + "|" + (app.bundleID ?? ""))
        let axText = windowFrame.map { Self.coordinateHeader($0) + "\n" + axBody } ?? axBody
        let axRich = pruned.interactiveCount >= configuration.richInteractiveCount
        let axUnchanged = previous?.axFingerprint == fingerprint && previous?.bundleID == app.bundleID
        let canvas = !axRich

        var obs = Observation(appName: app.name, bundleID: app.bundleID, windowTitle: windowTitle, axText: axText,
                              interactiveCount: pruned.interactiveCount, axTruncated: pruned.truncated,
                              usedCanvasFallback: false, warnings: warnings, metrics: metrics,
                              state: PerceptionState(axFingerprint: fingerprint, signature: previous?.signature, bundleID: app.bundleID))

        // 2. Decide whether vision is needed at all.
        let plan: Plan
        switch mode {
        case .ax: plan = canvas ? .full : .none
        case .axVision: plan = canvas ? .full : (axUnchanged && crop == nil ? .none : .policy)
        case .windowVision: plan = .full
        }

        if plan != .none {
            do {
                try await visionPass(app: app, plan: plan, canvas: canvas, crop: crop, axUnchanged: axUnchanged, axRich: axRich,
                                     pruned: pruned, windowFrame: windowFrame, previous: previous, obs: &obs)
            } catch {
                obs.warnings.append("vision: \(error)")
            }
        }
        obs.metrics.totalMs = Self.ms(clock.now - t0)
        return obs
    }

    private func visionPass(app: FrontmostAppInfo, plan: Plan, canvas: Bool, crop: Rect?, axUnchanged: Bool, axRich: Bool,
                            pruned: PrunedAXTree, windowFrame: Rect?, previous: PerceptionState?,
                            obs: inout Observation) async throws {
        let clock = ContinuousClock()
        let tCap = clock.now
        var captured = try await capturer.captureWindow(.pid(app.pid))
        obs.metrics.captureMs = Self.ms(clock.now - tCap)
        let screen = captured.frame
        let scale = captured.scale  // pixels per point; < 1 when SCK downscaled, 2 for raw Retina

        // Everything below owns `captured.pixels` (and derived buffers); wipe them on every exit path.
        var derived: PixelBuffer?
        defer {
            if derived != nil { derived!.zero(); Self.account(&obs.metrics, derived!) }
            captured.pixels.zero()
            Self.account(&obs.metrics, captured.pixels)
        }

        // Mask: secure fields + blocklisted app windows, in pixel space.
        var maskRects: [Rect] = pruned.nodes.filter(\.isSecure).map(\.bounds)
        maskRects += blockedRegions.blockedRegions(policy: redaction)
        let px = maskRects.map { Rect(x: ($0.x - screen.x) * scale, y: ($0.y - screen.y) * scale,
                                      width: $0.width * scale, height: $0.height * scale) }
        masker.applyMasks(px, to: &captured.pixels)

        // Choose region.
        var decision: ImageAttachDecision = .full
        var diff: DiffResult?
        if let crop {
            let local = Rect(x: (crop.x - screen.x) * scale, y: (crop.y - screen.y) * scale,
                             width: crop.width * scale, height: crop.height * scale)
            decision = .crop(local)
            obs.state.signature = diffEngine.signature(of: captured.pixels)
        } else if plan == .policy {
            let d = diffEngine.diff(current: captured.pixels, previous: previous?.signature)
            diff = d
            obs.state.signature = d.signature
            decision = diffEngine.shouldAttachImage(axRich: axRich, axUnchanged: axUnchanged, diff: d)
        } else {
            obs.state.signature = diffEngine.signature(of: captured.pixels)
        }
        obs.imageDecision = decision
        if decision == .skip { return }

        var regionPx = Rect(x: 0, y: 0, width: Double(captured.pixels.width), height: Double(captured.pixels.height))
        if case .crop(let r) = decision {
            guard let c = captured.pixels.cropped(to: r) else { obs.imageDecision = .skip; return }
            derived = c
            regionPx = Rect(x: max(0, r.x), y: max(0, r.y), width: Double(c.width), height: Double(c.height))
        }

        // Canvas fallback: full window frame + OCR Set-of-Marks.
        if canvas, crop == nil, case .full = decision {
            let tOCR = clock.now
            do {
                let boxes = try await ocr.recognize(in: captured.pixels)
                // Marks come back in exact global macOS points (Retina / downscaled / multi-display safe).
                let composed = composer.compose(frame: captured.pixels, ocr: boxes, gridStep: configuration.somGridStep,
                                                windowFrame: screen)
                derived = composed.annotated
                obs.marks = composed.marks
                obs.usedCanvasFallback = true
            } catch {
                obs.warnings.append("ocr: \(error)")
                obs.usedCanvasFallback = true
            }
            obs.metrics.ocrMs = Self.ms(clock.now - tOCR)
        }

        let tEnc = clock.now
        if derived != nil {
            obs.frame = try masker.consume(&derived!, masks: [])
        } else {
            obs.frame = try masker.encode(captured.pixels)
        }
        obs.metrics.encodeMs = Self.ms(clock.now - tEnc)
        obs.imageRegion = Rect(x: screen.x + regionPx.x / scale, y: screen.y + regionPx.y / scale,
                               width: regionPx.width / scale, height: regionPx.height / scale)
        _ = diff
    }

    /// One-line coordinate-space header so the model never confuses image pixels with screen points.
    public static func coordinateHeader(_ window: Rect) -> String {
        func n(_ v: Double) -> String { v == v.rounded() && abs(v) < 1e9 ? String(Int(v)) : String(format: "%.1f", v) }
        return "# coords: window=(\(n(window.x)),\(n(window.y)),\(n(window.width)),\(n(window.height))) in global macOS points; click_xy and element frames use these points"
    }

    private static func account(_ m: inout PerceptionMetrics, _ b: PixelBuffer) {
        m.buffersZeroed += 1
        m.residualNonZeroBytes += b.bytes.reduce(0) { $0 + ($1 == 0 ? 0 : 1) }
    }

    private static func ms(_ d: Duration) -> Double {
        let c = d.components
        return Double(c.seconds) * 1000 + Double(c.attoseconds) / 1e15
    }

    static func fnv1a(_ s: String) -> UInt64 {
        var h: UInt64 = 0xcbf29ce484222325
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return h
    }
}
