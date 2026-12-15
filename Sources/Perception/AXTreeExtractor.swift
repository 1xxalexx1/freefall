import Foundation
import ApplicationServices
import AppKit
import FreefallCore
import Safety

public struct FrontmostAppInfo: Sendable, Equatable {
    public var pid: Int32
    public var bundleID: String?
    public var name: String?
    public init(pid: Int32, bundleID: String? = nil, name: String? = nil) {
        self.pid = pid; self.bundleID = bundleID; self.name = name
    }
}

public protocol FrontmostAppProviding: Sendable {
    func frontmostApp() -> FrontmostAppInfo?
}

/// Frontmost app via NSWorkspace.
public struct WorkspaceFrontmostApp: FrontmostAppProviding {
    public init() {}
    public func frontmostApp() -> FrontmostAppInfo? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        return FrontmostAppInfo(pid: app.processIdentifier, bundleID: app.bundleIdentifier, name: app.localizedName)
    }
}

/// Resolves a pruned-tree id to the element's CURRENT frame (so clicks survive layout shifts).
public protocol AXElementResolving: Sendable {
    func currentFrame(of id: String) -> Rect?
}

/// Opaque reference to a live AX element. Raw `AXUIElement` never leaves this module.
///
/// Thread-safety: `AXUIElement` is an immutable, reference-counted CF object and the AX client API may be
/// called from any thread; every call through this handle is additionally serialised with a lock. The only
/// mutable state is none, so `@unchecked Sendable` is sound.
public final class ElementHandle: @unchecked Sendable, Equatable {
    private let lock = NSLock()
    private let element: AXUIElement?
    private let provider: (@Sendable () -> Rect?)?

    init(element: AXUIElement) { self.element = element; self.provider = nil }

    /// Test / synthetic constructor: the closure supplies the "live" frame.
    public init(frameProvider: @escaping @Sendable () -> Rect?) { self.element = nil; self.provider = frameProvider }

    public func currentFrame() -> Rect? {
        lock.lock(); defer { lock.unlock() }
        if let provider { return provider() }
        guard let element else { return nil }
        return AXAttributeReader.frame(of: element)
    }

    public static func == (l: ElementHandle, r: ElementHandle) -> Bool { l === r }
}

/// id -> live handle table for the most recent observation.
public final class LiveElementIndex: AXElementResolving, @unchecked Sendable {
    private let lock = NSLock()
    private var handles: [String: ElementHandle] = [:]
    public init() {}

    public func replace(with handles: [String: ElementHandle]) {
        lock.lock(); self.handles = handles; lock.unlock()
    }
    public func clear() { replace(with: [:]) }
    public var count: Int { lock.lock(); defer { lock.unlock() }; return handles.count }
    public func handle(for id: String) -> ElementHandle? { lock.lock(); defer { lock.unlock() }; return handles[id] }

    public func currentFrame(of id: String) -> Rect? { handle(for: id)?.currentFrame() }
    public func currentCenter(of id: String) -> Point? { currentFrame(of: id)?.center }
}

public struct AXExtractionLimits: Sendable, Equatable {
    public var maxNodes: Int
    public var maxDepth: Int
    /// Per-call AX messaging timeout (seconds) so a hung app cannot stall observation.
    public var messagingTimeout: Float
    /// Wall-clock budget for the whole walk (seconds).
    public var deadline: Double
    public init(maxNodes: Int = 1500, maxDepth: Int = 24, messagingTimeout: Float = 0.25, deadline: Double = 0.5) {
        self.maxNodes = maxNodes; self.maxDepth = maxDepth; self.messagingTimeout = messagingTimeout; self.deadline = deadline
    }
}

public struct AXExtraction: Sendable {
    public var app: FrontmostAppInfo
    public var windowTitle: String?
    public var windowFrame: Rect?
    public var root: AXNodeSnapshot?
    public var rawNodeCount: Int
    public var truncated: Bool
    public init(app: FrontmostAppInfo, windowTitle: String? = nil, windowFrame: Rect? = nil,
                root: AXNodeSnapshot? = nil, rawNodeCount: Int = 0, truncated: Bool = false) {
        self.app = app; self.windowTitle = windowTitle; self.windowFrame = windowFrame
        self.root = root; self.rawNodeCount = rawNodeCount; self.truncated = truncated
    }
}

public protocol AXTreeExtracting: Sendable {
    /// Synchronous walk performed on the calling actor/thread; returns value types only.
    func extract(app: FrontmostAppInfo, limits: AXExtractionLimits) throws -> AXExtraction
}

enum AXAttributeReader {
    static func frame(of element: AXUIElement) -> Rect? {
        var posRef: CFTypeRef?, sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let p = point(posRef), let s = size(sizeRef) else { return nil }
        return Rect(x: p.x, y: p.y, width: s.width, height: s.height)
    }

    static func axValue(_ ref: CFTypeRef?, type: AXValueType) -> AXValue? {
        guard let ref, CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
        let v = unsafeDowncast(ref, to: AXValue.self)
        return AXValueGetType(v) == type ? v : nil
    }
    static func point(_ ref: CFTypeRef?) -> CGPoint? {
        guard let v = axValue(ref, type: .cgPoint) else { return nil }
        var p = CGPoint.zero
        return AXValueGetValue(v, .cgPoint, &p) ? p : nil
    }
    static func size(_ ref: CFTypeRef?) -> CGSize? {
        guard let v = axValue(ref, type: .cgSize) else { return nil }
        var s = CGSize.zero
        return AXValueGetValue(v, .cgSize, &s) ? s : nil
    }
    static func string(_ ref: CFTypeRef?) -> String? {
        guard let ref else { return nil }
        if let s = ref as? String { return s }
        if let a = ref as? NSAttributedString { return a.string }
        if CFGetTypeID(ref) == CFBooleanGetTypeID() { return nil }
        if let n = ref as? NSNumber { return n.stringValue }
        return nil
    }
    static func bool(_ ref: CFTypeRef?) -> Bool? {
        guard let ref, CFGetTypeID(ref) == CFBooleanGetTypeID() else { return nil }
        return CFBooleanGetValue(unsafeDowncast(ref, to: CFBoolean.self))
    }
}

/// Real AX walker. Per node it issues ONE batched `AXUIElementCopyMultipleAttributeValues` call.
public struct AXTreeExtractor: AXTreeExtracting {
    public let redaction: RedactionPolicy
    public init(redaction: RedactionPolicy) { self.redaction = redaction }

    private static let attributes: [String] = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute,
        kAXPositionAttribute, kAXSizeAttribute, kAXEnabledAttribute, kAXFocusedAttribute, kAXChildrenAttribute
    ]
    /// Roles whose click-ability is only discoverable through the action list (extra IPC, so limited).
    private static let actionProbeRoles: Set<String> = ["AXGroup", "AXImage", "AXUnknown", "AXCell", "AXRow"]

    private struct Walk {
        var count = 0
        var truncated = false
        let maxNodes: Int
        let maxDepth: Int
        let deadline: ContinuousClock.Instant
    }

    public func extract(app: FrontmostAppInfo, limits: AXExtractionLimits) throws -> AXExtraction {
        guard AXIsProcessTrusted() else { throw PerceptionError.accessibilityNotTrusted }
        let appElement = AXUIElementCreateApplication(app.pid)
        AXUIElementSetMessagingTimeout(appElement, limits.messagingTimeout)

        var windowRef: CFTypeRef?
        var status = AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &windowRef)
        if status != .success || windowRef == nil {
            status = AXUIElementCopyAttributeValue(appElement, kAXMainWindowAttribute as CFString, &windowRef)
        }
        guard status == .success, let ref = windowRef, CFGetTypeID(ref) == AXUIElementGetTypeID() else {
            throw PerceptionError.noWindow
        }
        let window = unsafeDowncast(ref, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(window, limits.messagingTimeout)

        var walk = Walk(maxNodes: limits.maxNodes, maxDepth: limits.maxDepth,
                        deadline: ContinuousClock.now.advanced(by: .milliseconds(Int(limits.deadline * 1000))))
        let root = snapshot(of: window, depth: 0, walk: &walk)
        return AXExtraction(app: app, windowTitle: root?.title, windowFrame: root?.frame, root: root,
                            rawNodeCount: walk.count, truncated: walk.truncated)
    }

    private func snapshot(of element: AXUIElement, depth: Int, walk: inout Walk) -> AXNodeSnapshot? {
        if walk.count >= walk.maxNodes || ContinuousClock.now >= walk.deadline { walk.truncated = true; return nil }
        walk.count += 1

        var out: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(element, Self.attributes as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &out)
        guard err == .success, let arr = out as? [CFTypeRef], arr.count == Self.attributes.count else { return nil }
        // Failed attributes come back as AXValue(.axError); the typed readers below reject those.
        let role = AXAttributeReader.string(arr[0]) ?? ""
        let subrole = AXAttributeReader.string(arr[1])
        let secure = redaction.shouldRedactNode(role: role, subrole: subrole)
        let pos = AXAttributeReader.point(arr[5]) ?? .zero
        let size = AXAttributeReader.size(arr[6]) ?? .zero

        var actions: [String] = []
        if Self.actionProbeRoles.contains(role) {
            var names: CFArray?
            if AXUIElementCopyActionNames(element, &names) == .success, let n = names as? [String] { actions = n }
        }

        var children: [AXNodeSnapshot] = []
        if depth < walk.maxDepth, !secure, let kids = arr[9] as? [AXUIElement] {
            children.reserveCapacity(kids.count)
            for k in kids {
                if let c = snapshot(of: k, depth: depth + 1, walk: &walk) { children.append(c) }
            }
        } else if depth >= walk.maxDepth { walk.truncated = true }

        return AXNodeSnapshot(
            role: role, subrole: subrole,
            title: AXAttributeReader.string(arr[2]), label: AXAttributeReader.string(arr[3]),
            value: secure ? nil : AXAttributeReader.string(arr[4]),   // secure values are never read into memory beyond this call
            frame: Rect(x: pos.x, y: pos.y, width: size.width, height: size.height),
            isEnabled: AXAttributeReader.bool(arr[7]) ?? true, isFocused: AXAttributeReader.bool(arr[8]) ?? false,
            actions: actions, children: children, handle: ElementHandle(element: element))
    }
}
