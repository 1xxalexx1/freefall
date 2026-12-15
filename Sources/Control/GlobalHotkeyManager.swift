import Carbon.HIToolbox
import Foundation
import FreefallCore

/// OS boundary for global hotkey registration.
public protocol HotkeyRegistering: Sendable {
    /// Registers `config` and calls `handler` on each press. Replaces any prior registration.
    func register(_ config: HotkeyConfig, handler: @escaping @Sendable () -> Void) throws
    func unregister()
}

public final class GlobalHotkeyManager: @unchecked Sendable {
    public let presses: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    private let registrar: any HotkeyRegistering
    private let lock = NSLock()
    private var config: HotkeyConfig
    private var registered = false

    public init(config: HotkeyConfig = .defaultHotkey,
                registrar: any HotkeyRegistering = CarbonHotkeyRegistrar()) {
        self.config = config
        self.registrar = registrar
        var c: AsyncStream<Void>.Continuation!
        self.presses = AsyncStream(bufferingPolicy: .bufferingNewest(8)) { c = $0 }
        self.continuation = c
    }

    deinit {
        registrar.unregister()
        continuation.finish()
    }

    public var currentConfig: HotkeyConfig { lock.withLock { config } }
    public var isRegistered: Bool { lock.withLock { registered } }

    public func register() throws {
        lock.lock()
        defer { lock.unlock() }
        try registerLocked()
    }

    public func unregister() {
        lock.lock()
        defer { lock.unlock() }
        guard registered else { return }
        registrar.unregister()
        registered = false
    }

    /// Stores the new config; if currently registered, re-registers with it. On failure the old
    /// registration is gone, `isRegistered` is false, and the error is thrown.
    public func update(config newConfig: HotkeyConfig) throws {
        lock.lock()
        defer { lock.unlock() }
        guard newConfig != config else { return }
        config = newConfig
        if registered { try registerLocked() }
    }

    private func registerLocked() throws {
        registered = false
        let cont = continuation
        try registrar.register(config) { cont.yield() }
        registered = true
    }
}

// MARK: - Carbon

public enum CarbonModifiers {
    /// Converts the NSEvent-style mask used by `HotkeyConfig` into Carbon modifier bits.
    public static func carbon(from mask: UInt64) -> UInt32 {
        var out: UInt32 = 0
        if mask & HotkeyConfig.commandMask != 0 { out |= UInt32(cmdKey) }
        if mask & HotkeyConfig.shiftMask != 0 { out |= UInt32(shiftKey) }
        if mask & HotkeyConfig.optionMask != 0 { out |= UInt32(optionKey) }
        if mask & HotkeyConfig.controlMask != 0 { out |= UInt32(controlKey) }
        return out
    }
}

private final class HotkeyContext: @unchecked Sendable {
    let handler: @Sendable () -> Void
    init(handler: @escaping @Sendable () -> Void) { self.handler = handler }
}

private let hotkeySignature: OSType = 0x46465048 // 'FFPH'

private func hotkeyEventCallback(next: EventHandlerCallRef?, event: EventRef?,
                                 userData: UnsafeMutableRawPointer?) -> OSStatus {
    guard let userData, let event else { return OSStatus(eventNotHandledErr) }
    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(0x686B6964) /* typeEventHotKey 'hkid' */,
                                   nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
    guard status == noErr, hotKeyID.signature == hotkeySignature else { return OSStatus(eventNotHandledErr) }
    Unmanaged<HotkeyContext>.fromOpaque(userData).takeUnretainedValue().handler()
    return noErr
}

public final class CarbonHotkeyRegistrar: HotkeyRegistering, @unchecked Sendable {
    private let lock = NSLock()
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private var context: Unmanaged<HotkeyContext>?

    public init() {}

    deinit { unregister() }

    public func register(_ config: HotkeyConfig, handler: @escaping @Sendable () -> Void) throws {
        unregister()
        lock.lock()
        defer { lock.unlock() }

        let ctx = Unmanaged.passRetained(HotkeyContext(handler: handler))
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        var handlerRef: EventHandlerRef?
        var status = InstallEventHandler(GetApplicationEventTarget(), hotkeyEventCallback, 1, &spec,
                                         ctx.toOpaque(), &handlerRef)
        guard status == noErr else {
            ctx.release()
            throw ControlError.hotkeyRegistrationFailed(status: status)
        }
        var ref: EventHotKeyRef?
        status = RegisterEventHotKey(UInt32(config.keyCode), CarbonModifiers.carbon(from: config.modifiers),
                                     EventHotKeyID(signature: hotkeySignature, id: 1),
                                     GetApplicationEventTarget(), 0, &ref)
        guard status == noErr else {
            if let handlerRef { RemoveEventHandler(handlerRef) }
            ctx.release()
            throw ControlError.hotkeyRegistrationFailed(status: status)
        }
        self.handlerRef = handlerRef
        self.hotKeyRef = ref
        self.context = ctx
    }

    public func unregister() {
        lock.lock()
        defer { lock.unlock() }
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
        context?.release()
        hotKeyRef = nil
        handlerRef = nil
        context = nil
    }
}
