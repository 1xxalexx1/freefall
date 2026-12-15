import AppKit
import SwiftUI
import FreefallCore
import Safety
import Perception
import Control
import Overlay
import MCP
import Backends
import Voice
import Orchestrator
import HUD

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static let demoDuration: TimeInterval = 6

    private let launch: LaunchArguments
    private let settingsStore = SettingsStore()
    private var settings = FreefallSettings.defaults

    private let hudState = HUDState()
    private var hudController: HUDPanelController!
    private var commsController: HUDCommsPanelController!
    private var bubbleController: HUDBubblePanelController!
    private var lastBubbleID: UUID?
    private var lastCommsMessageCount = 0
    private let overlayStore = OverlayStore()
    private var overlayController: OverlayWindowController!
    private var settingsController: SettingsWindowController?
    private var onboardingWindow: NSWindow?
    private var statusItem: NSStatusItem?

    private var hotkey: GlobalHotkeyManager?
    private let interruptMonitor = InterruptMonitor()
    private let elementIndex = LiveElementIndex()
    private var auditLogger: AuditLogger!
    private var dispatcher: DesktopToolDispatcher!
    private var orchestrator: SessionOrchestrator!
    private var voiceController: VoiceSessionController!
    private var mcpHTTPServer: LocalMCPHTTPServer?
    private var mcpAttachment: ACPMCPAttachment?

    private var useHybridSplit = false
    private var sessionStarted = false
    private var backendNeedsRecreate = true

    private var telemetryTask: Task<Void, Never>?
    private var interruptTask: Task<Void, Never>?
    private var voiceTask: Task<Void, Never>?
    private var hotkeyTask: Task<Void, Never>?
    private var sessionTransitionTask: Task<Void, Never>?
    private var permissionMonitorTask: Task<Void, Never>?
    private var transcriptLingerTask: Task<Void, Never>?
    private var demoEnd: Task<Void, Never>?

    private static let transcriptLingerDuration: Duration = .seconds(3)

    init(launch: LaunchArguments) {
        self.launch = launch
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Screenshot mode is strictly offscreen: never draw over the user's live desktop.
        if launch.demoOverlay, launch.screenshotOut != nil {
            runOverlayDemo()
            return
        }

        loadSettings()
        wireEngine()
        configureHUD()
        overlayController = OverlayWindowController(store: overlayStore)
        hudController = HUDPanelController(state: hudState)
        commsController = HUDCommsPanelController(state: hudState)
        bubbleController = HUDBubblePanelController(state: hudState)
        hudController.onFrameChange = { [weak self] frame in
            self?.commsController.updateFrame(anchoredBelow: frame)
            self?.bubbleController.updateFrame(anchoredBelow: frame)
        }
        installStatusItem()
        registerHotkey()
        startTelemetryStream()
        startAccessibilityMonitor()
        if launch.demoOverlay {
            runOverlayDemo()
        } else {
            schedulePrewarmIfAppropriate()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        demoEnd?.cancel()
        sessionTransitionTask?.cancel()
        telemetryTask?.cancel()
        interruptTask?.cancel()
        voiceTask?.cancel()
        hotkeyTask?.cancel()
        permissionMonitorTask?.cancel()
        transcriptLingerTask?.cancel()

        interruptMonitor.stop()
        hotkey?.unregister()
        mcpHTTPServer?.stop()
        mcpHTTPServer = nil
        mcpAttachment = nil

        let voice = voiceController
        let orch = orchestrator
        Task {
            await voice?.stop()
            await orch?.closeSession()
        }
    }

    // MARK: - Setup & Wiring

    private func loadSettings() {
        do {
            settings = try settingsStore.load()
        } catch {
            settings = .defaults
            hudState.statusText = "Settings unreadable, using defaults"
            FileHandle.standardError.write(Data("freefall: could not load settings: \(error)\n".utf8))
        }
        useHybridSplit = settings.hybridSplit.enabled
    }

    private func makePerceptionPipeline(for settings: FreefallSettings) -> HybridPerceptionPipeline {
        let redaction = RedactionPolicy(settings: settings)
        var perceptionConfig = HybridPerceptionPipeline.Configuration()
        perceptionConfig.richInteractiveCount = 5
        return HybridPerceptionPipeline(
            appProvider: WorkspaceFrontmostApp(),
            axExtractor: AXTreeExtractor(redaction: redaction),
            capturer: ScreenCaptureProvider(),
            ocr: VisionOCRRecognizer(),
            blockedRegions: CGWindowBlockedRegionProvider(),
            redaction: redaction,
            masker: PrivacyFrameMasker(maxDimension: settings.maxCaptureDimension),
            elementIndex: elementIndex,
            configuration: perceptionConfig
        )
    }

    private func wireEngine() {
        auditLogger = AuditLogger(enabled: settings.auditLogEnabled)
        let pipeline = makePerceptionPipeline(for: settings)
        let inputExecutor = InputExecutor(
            poster: CGEventPoster(),
            focuser: WorkspaceAppFocuser(),
            resolver: LiveElementIndexAdapter(index: elementIndex)
        )
        dispatcher = DesktopToolDispatcher(
            perception: pipeline,
            inputExecutor: inputExecutor,
            overlayStore: overlayStore,
            safetyEngine: SafetyPolicyEngine(settings: settings),
            confirmationGate: ConfirmationGate(),
            mode: settings.mode,
            speedProfile: settings.speedProfile,
            cursorSpeedOverride: settings.cursorSpeed
        )
        orchestrator = SessionOrchestrator(
            dispatcher: dispatcher,
            auditLogger: auditLogger,
            pricing: .standard
        )
        voiceController = VoiceSessionController(
            capture: AVAudioCaptureEngine(),
            transcriber: AppleSpeechTranscriberEngine()
        )
    }

    private func configureHUD() {
        syncHUDFromSettings()

        hudState.onSubmit = { [weak self] text in
            guard let self else { return }
            self.transcriptLingerTask?.cancel()
            self.transcriptLingerTask = nil
            self.hudState.partialTranscript = ""
            self.hudState.isTranscriptLingering = false
            self.hudState.markTypedSubmit()
            // Return keyboard focus to the user's app immediately so synthetic
            // hotkeys/typing never land back inside Freefall's own input box.
            self.hudController.resignFocus()
            switch self.hudState.phase {
            case .observing, .thinking, .acting, .guiding, .awaitingConfirmation, .pausedByHuman:
                self.cancelInFlightTurn()
            case .idle, .listening, .completed, .error:
                break
            }
            self.enqueueSessionTransition { [weak self] in
                await self?.submitInstruction(text)
            }
        }

        hudState.onStop = { [weak self] in
            guard let self else { return }
            self.cancelInFlightTurn()
            self.enqueueSessionTransition { [weak self] in
                await self?.stopActiveSession(status: "Stopped")
            }
        }

        hudState.onResume = { [weak self] in
            guard let self else { return }
            self.interruptMonitor.reset()
            self.hudState.pausedBanner = nil
            Task { [weak self] in
                await self?.orchestrator.resume()
            }
        }

        hudState.onModeChange = { [weak self] mode in
            guard let self else { return }
            self.settings.mode = mode
            self.persistSettings()
            Task { [weak self] in
                await self?.orchestrator.setMode(mode)
            }
        }

        hudState.onSpeedProfileChange = { [weak self] profile in
            guard let self else { return }
            self.settings.speedProfile = profile
            self.persistSettings()
            Task { [weak self] in
                await self?.orchestrator.setSpeedProfile(profile)
            }
        }

        hudState.onBackendSelect = { [weak self] id in
            guard let self else { return }
            if id == HUDState.hybridSplitID {
                self.useHybridSplit = true
                self.settings.hybridSplit.enabled = true
            } else {
                self.useHybridSplit = false
                self.settings.activeBackendID = id
            }
            self.backendNeedsRecreate = true
            self.persistSettings()
            self.cancelInFlightTurn()
            self.enqueueSessionTransition { [weak self] in
                await self?.switchBackendSession()
            }
        }

        hudState.onConfirm = { [weak self] approved in
            guard let self else { return }
            Task { [weak self] in
                await self?.orchestrator.resolveConfirmation(approved: approved)
            }
        }

        hudState.onToggleMic = { [weak self] in
            guard let self else { return }
            self.enqueueSessionTransition { [weak self] in
                await self?.toggleMicrophone()
            }
        }

        hudState.onOpenSettings = { [weak self] in
            self?.showSettings()
        }

        hudState.onOpenPermissions = {
            NSWorkspace.shared.open(PermissionKind.accessibility.settingsURL)
        }

        hudState.onToggleComms = { [weak self] in
            guard let self else { return }
            if !self.commsController.isVisible {
                self.bubbleController.hide()
            }
            self.commsController.toggle(anchoredBelow: self.hudController.panelFrame)
        }

        hudState.onClearComms = { [weak self] in
            guard let self else { return }
            self.lastCommsMessageCount = 0
            self.commsController.hide()
            Task { [weak self] in
                await self?.orchestrator.clearConversation()
            }
        }

        hudState.onDismissBubble = { [weak self] in
            self?.bubbleController.hide()
        }
    }

    private func syncHUDFromSettings() {
        hudState.backendChoices = HUDBackendChoice.choices(from: settings)
        let hybridValid = SettingsViewModel.hybridIssues(
            planner: settings.hybridSplit.plannerBackendID,
            executor: settings.hybridSplit.executorBackendID
        ).isEmpty
        hudState.setHybridSplitAvailable(settings.hybridSplit.enabled && hybridValid)
        if useHybridSplit && settings.hybridSplit.enabled && hybridValid {
            hudState.syncHybridSplit(active: true)
            hudState.activeBackendName = HUDState.hybridSplitName
        } else {
            useHybridSplit = false
            hudState.syncHybridSplit(active: false)
            hudState.setActiveBackend(id: settings.activeBackendID)
        }
        hudState.syncMode(settings.mode)
        hudState.syncSpeedProfile(settings.speedProfile)
    }

    private func persistSettings() {
        do {
            try settingsStore.save(settings)
        } catch {
            hudState.setPhase(.error, status: "Could not save settings: \(error.localizedDescription)")
        }
    }

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            if let image = NSImage(systemSymbolName: "arrow.down.circle", accessibilityDescription: "Freefall") {
                button.image = image
            } else {
                button.title = "FF"
            }
            button.setAccessibilityIdentifier("freefall.statusItem")
        }
        let menu = NSMenu()
        menu.addItem(menuItem("Toggle HUD", id: "menu.toggleHUD", action: #selector(toggleHUD)))
        menu.addItem(menuItem("Settings…", id: "menu.settings", action: #selector(showSettings), key: ","))
        menu.addItem(menuItem("Permissions…", id: "menu.onboarding", action: #selector(showOnboarding)))
        menu.addItem(.separator())
        menu.addItem(menuItem("Quit Freefall", id: "menu.quit", action: #selector(quit), key: "q"))
        item.menu = menu
        statusItem = item
    }

    private func menuItem(_ title: String, id: String, action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        item.identifier = NSUserInterfaceItemIdentifier(id)
        return item
    }

    private func registerHotkey() {
        hotkeyTask?.cancel()
        hotkey?.unregister()
        let manager = GlobalHotkeyManager(config: settings.hotkey)
        do {
            try manager.register()
        } catch {
            hudState.setPhase(.error, status: "Hotkey unavailable — use the menu bar icon")
            FileHandle.standardError.write(Data("freefall: hotkey registration failed: \(error)\n".utf8))
        }
        hotkey = manager
        hotkeyTask = Task { [weak self] in
            for await _ in manager.presses { self?.hudController.toggle() }
        }
    }

    // MARK: - Actions & Windows

    @objc private func toggleHUD() { hudController.toggle() }

    @objc private func quit() { NSApp.terminate(nil) }

    @objc private func showSettings() {
        if settingsController == nil {
            let vm = SettingsViewModel(settings: settings)
            vm.onSettingsChange = { [weak self] updated in
                self?.applyUpdatedSettings(updated)
            }
            settingsController = SettingsWindowController(
                viewModel: vm,
                permissionProvider: SystemPermissionChecker()
            )
        }
        NSApp.activate()
        settingsController?.show()
    }

    private func applyUpdatedSettings(_ updated: FreefallSettings) {
        let hotkeyChanged = updated.hotkey != settings.hotkey
        let auditChanged = updated.auditLogEnabled != settings.auditLogEnabled
        let modeChanged = updated.mode != settings.mode
        let speedChanged = updated.speedProfile != settings.speedProfile
        let cursorSpeedChanged = updated.cursorSpeed != settings.cursorSpeed
        let privacyChanged = updated.privacyBlocklist != settings.privacyBlocklist
        let captureDimChanged = updated.maxCaptureDimension != settings.maxCaptureDimension
        let backendChanged = updated.activeBackendID != settings.activeBackendID
            || updated.backends != settings.backends
            || updated.hybridSplit != settings.hybridSplit

        settings = updated
        if updated.hybridSplit.enabled {
            useHybridSplit = SettingsViewModel.hybridIssues(
                planner: updated.hybridSplit.plannerBackendID,
                executor: updated.hybridSplit.executorBackendID
            ).isEmpty
        } else {
            useHybridSplit = false
        }

        persistSettings()
        syncHUDFromSettings()

        if hotkeyChanged { registerHotkey() }
        if auditChanged {
            let enabled = updated.auditLogEnabled
            Task { [weak self] in await self?.auditLogger.setEnabled(enabled) }
        }
        if modeChanged {
            Task { [weak self] in await self?.orchestrator.setMode(updated.mode) }
        }
        if speedChanged {
            Task { [weak self] in await self?.orchestrator.setSpeedProfile(updated.speedProfile) }
        }
        if cursorSpeedChanged {
            let speed = updated.cursorSpeed
            Task { [weak self] in await self?.orchestrator.setCursorSpeed(speed) }
        }
        if privacyChanged || captureDimChanged {
            let newPipeline = makePerceptionPipeline(for: updated)
            let newSafety = privacyChanged ? SafetyPolicyEngine(settings: updated) : nil
            Task { [weak self] in
                await self?.dispatcher.updatePerception(newPipeline)
                if let newSafety {
                    await self?.dispatcher.updateSafetyEngine(newSafety)
                }
            }
        }
        if backendChanged {
            backendNeedsRecreate = true
            cancelInFlightTurn()
            enqueueSessionTransition { [weak self] in
                await self?.switchBackendSession()
            }
        }
    }

    @objc private func showOnboarding() {
        if onboardingWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: OnboardingView.width, height: 360),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "Freefall Permissions"
            window.contentView = NSHostingView(rootView: OnboardingView(provider: SystemPermissionChecker()))
            window.isReleasedWhenClosed = false
            window.setAccessibilityIdentifier("onboarding.window")
            window.center()
            onboardingWindow = window
        }
        if let window = onboardingWindow, let hosting = window.contentView {
            window.setContentSize(hosting.fittingSize)
        }
        NSApp.activate()
        onboardingWindow?.makeKeyAndOrderFront(nil)
    }

    // MARK: - Telemetry & Orchestrator Session

    private func startAccessibilityMonitor() {
        let checker = SystemPermissionChecker()
        let missing = checker.status(for: .accessibility) != .granted
        hudState.needsAccessibilityPermission = missing
        guard missing else { return }

        permissionMonitorTask?.cancel()
        permissionMonitorTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self else { break }
                let stillMissing = checker.status(for: .accessibility) != .granted
                if self.hudState.needsAccessibilityPermission != stillMissing {
                    self.hudState.needsAccessibilityPermission = stillMissing
                }
                if !stillMissing { break }
            }
        }
    }

    private func startTelemetryStream() {
        telemetryTask?.cancel()
        telemetryTask = Task { @MainActor [weak self, orch = orchestrator!] in
            for await snap in orch.telemetryStream {
                guard !Task.isCancelled, let self else { break }
                self.applyTelemetry(snap)
            }
        }
    }

    private func applyTelemetry(_ snap: TelemetrySnapshot) {
        hudState.updateUsage(
            costUSD: snap.costUSD,
            latencyMs: snap.latencyMs,
            tokensIn: snap.tokensIn,
            tokensOut: snap.tokensOut
        )
        hudState.syncHybridSplit(active: snap.hybridSplitActive)

        let mappedMessages = snap.messages.map { msg in
            HUDMessage(
                id: msg.id,
                role: Self.mapMessageRole(msg.role),
                text: msg.text,
                steps: msg.steps,
                isStreaming: msg.isStreaming,
                timestamp: msg.timestamp
            )
        }
        hudState.syncMessages(mappedMessages)
        lastCommsMessageCount = mappedMessages.count
        // Transcript panel opens ONLY on explicit user click; if already open, keep it sized.
        if commsController.isVisible {
            commsController.updateFrame(anchoredBelow: hudController.panelFrame)
        }

        // Skydive-style agent speech bubble: shown only when the agent explicitly emits one.
        if let bubble = snap.activeBubble, bubble.id != lastBubbleID {
            lastBubbleID = bubble.id
            if !commsController.isVisible {
                let hudBubble = HUDBubble(id: bubble.id, text: bubble.text, durationMs: bubble.durationMs)
                bubbleController.show(hudBubble, anchoredBelow: hudController.panelFrame)
            }
        }

        if let pending = snap.activeConfirmation {
            let countdown: Int? = pending.countdown > 0 ? Int(pending.countdown.rounded()) : nil
            hudState.requestConfirmation(HUDConfirmation(
                summary: pending.summary,
                risk: pending.risk,
                details: pending.details,
                countdown: countdown
            ))
            if !hudController.isVisible { hudController.show() }
        } else if snap.phase == .pausedByHuman {
            hudState.pauseForHuman()
            if !hudController.isVisible { hudController.show() }
        } else {
            hudState.setPhase(Self.mapPhase(snap.phase), status: snap.statusText)
            if (snap.phase == .idle || snap.phase == .completed || snap.phase == .error),
               !hudState.micActive, !launch.demoOverlay {
                stopInterruptMonitor()
            }
        }

        if !overlayStore.items.isEmpty && !overlayController.isShowing {
            overlayController.show()
        }
    }

    private static func mapMessageRole(_ role: ConversationMessage.Role) -> HUDMessageRole {
        switch role {
        case .user: return .user
        case .assistant: return .assistant
        case .system: return .system
        }
    }

    private static func mapPhase(_ phase: OrchestratorPhase) -> HUDPhase {
        switch phase {
        case .idle: return .idle
        case .listening: return .listening
        case .observing: return .observing
        case .thinking: return .thinking
        case .acting: return .acting
        case .awaitingConfirmation: return .awaitingConfirmation
        case .pausedByHuman: return .pausedByHuman
        case .guiding: return .guiding
        case .completed: return .completed
        case .error: return .error
        }
    }

    private func ensureLocalMCPServerIfNeeded() async throws -> ACPMCPAttachment? {
        guard BackendFactory.requiresLocalMCPServer(settings: settings, useHybridSplit: useHybridSplit) else {
            return nil
        }
        if let existing = mcpAttachment, mcpHTTPServer != nil {
            return existing
        }
        let server = LocalMCPHTTPServer(executor: dispatcher)
        let (port, token) = try await server.start()
        let attachment = ACPMCPAttachment(
            port: port,
            token: token,
            bridgePath: BackendFactory.locateMCPBridgePath()
        )
        mcpHTTPServer = server
        mcpAttachment = attachment
        return attachment
    }

    private func ensureSessionStarted() async throws {
        if sessionStarted && !backendNeedsRecreate {
            return
        }
        let attachment = try await ensureLocalMCPServerIfNeeded()
        let resolved = try BackendFactory.makeActiveBackend(
            settings: settings,
            useHybridSplit: useHybridSplit,
            mcpEndpoint: attachment
        )
        try await orchestrator.startSession(
            backend: resolved.backend,
            mode: settings.mode,
            speedProfile: settings.speedProfile,
            model: resolved.model,
            effort: resolved.effort,
            costTierOverride: resolved.costTierOverride
        )
        sessionStarted = true
        backendNeedsRecreate = false
    }

    private func enqueueSessionTransition(_ operation: @escaping @MainActor () async -> Void) {
        let previous = sessionTransitionTask
        sessionTransitionTask = Task { @MainActor in
            await previous?.value
            await operation()
        }
    }

    private func cancelInFlightTurn() {
        dispatcher.signalCancelImmediately()
        let orch = orchestrator!
        Task {
            await orch.cancelActiveTurn()
        }
    }

    private func schedulePrewarmIfAppropriate() {
        guard BackendFactory.requiresLocalMCPServer(settings: settings, useHybridSplit: useHybridSplit) else {
            return
        }
        enqueueSessionTransition { [weak self] in
            guard let self, !self.sessionStarted else { return }
            try? await self.ensureSessionStarted()
        }
    }

    private func switchBackendSession() async {
        if sessionStarted {
            await orchestrator.closeSession()
            sessionStarted = false
        }
        if BackendFactory.requiresLocalMCPServer(settings: settings, useHybridSplit: useHybridSplit) {
            try? await ensureSessionStarted()
        }
    }

    private func submitInstruction(_ text: String) async {
        startInterruptMonitorIfNeeded()
        defer {
            if !hudState.micActive && !launch.demoOverlay {
                stopInterruptMonitor()
            }
        }
        do {
            try await ensureSessionStarted()
        } catch {
            let raw = error.localizedDescription
            let friendly = FriendlyErrors.format(raw)
            hudState.appendMessage(HUDMessage(role: .system, text: "\(friendly.headline): \(raw)"))
            let errBubble = HUDBubble(
                text: "\(friendly.headline) — \(friendly.detail)",
                durationMs: 6_500,
                style: .error
            )
            bubbleController.show(errBubble, anchoredBelow: hudController.panelFrame)
            hudState.setPhase(.error, status: friendly.headline)
            return
        }
        _ = await orchestrator.submitUserInstruction(text)
    }

    private func stopActiveSession(status: String? = nil) async {
        demoEnd?.cancel()
        stopInterruptMonitor()
        await stopMicrophone()
        await orchestrator.closeSession(status: status ?? HUDPhase.idle.defaultStatus)
        sessionStarted = false
        backendNeedsRecreate = true
        overlayStore.clear()
        overlayController.hide()
        hudState.resetToIdle(status: status)
    }

    // MARK: - Interrupt Monitor

    private func startInterruptMonitorIfNeeded() {
        guard !interruptMonitor.isRunning else { return }
        do {
            try interruptMonitor.start()
        } catch {
            let reason = "interrupt monitor unavailable (\(error)); grant Accessibility/Input Monitoring"
            FileHandle.standardError.write(Data("freefall: \(reason)\n".utf8))
            hudState.statusText = "Mouse-move cancel unavailable — permission needed"
            return
        }
        interruptTask?.cancel()
        interruptTask = Task { @MainActor [weak self, monitor = interruptMonitor] in
            for await event in monitor.events {
                guard !Task.isCancelled, let self else { break }
                self.handleInterruptEvent(event)
            }
        }
    }

    private func stopInterruptMonitor() {
        interruptMonitor.stop()
        interruptTask?.cancel()
        interruptTask = nil
    }

    private func handleInterruptEvent(_ event: InterruptEvent) {
        switch event {
        case .humanTakeover:
            if !launch.demoOverlay {
                let isTurnActive: Bool
                switch hudState.phase {
                case .observing, .thinking, .acting, .guiding:
                    isTurnActive = true
                case .idle, .listening, .awaitingConfirmation, .pausedByHuman, .completed, .error:
                    isTurnActive = false
                }
                guard isTurnActive else { return }
            }
            overlayStore.clear()
            overlayController.hide()
            hudState.pauseForHuman()
            if !hudController.isVisible { hudController.show() }
            if launch.demoOverlay {
                finishDemo(cancelled: true)
            } else {
                Task { [weak self] in
                    await self?.orchestrator.handleInterrupt(.humanTakeover)
                }
            }

        case .hardKillSwitch:
            if launch.demoOverlay {
                finishDemo(cancelled: true)
            } else {
                dispatcher.signalCancelImmediately()
                let orch = orchestrator!
                Task {
                    await orch.handleInterrupt(.hardKillSwitch)
                }
                enqueueSessionTransition { [weak self] in
                    await self?.stopActiveSession(status: "Stopped (Esc Esc)")
                }
            }
        }
    }

    // MARK: - Voice Pipeline

    private func toggleMicrophone() async {
        if await voiceController.isActive {
            await stopMicrophone()
            return
        }

        startInterruptMonitorIfNeeded()
        do {
            try await ensureSessionStarted()
        } catch {
            hudState.setPhase(.error, status: error.localizedDescription)
            return
        }

        do {
            try await voiceController.start()
            hudState.micActive = true
            hudState.setPhase(.listening)
            startVoiceEventStream()
        } catch {
            hudState.micActive = false
            hudState.setPhase(.error, status: "Microphone unavailable: \(error.localizedDescription)")
        }
    }

    private func stopMicrophone() async {
        voiceTask?.cancel()
        voiceTask = nil
        transcriptLingerTask?.cancel()
        transcriptLingerTask = nil
        if await voiceController.isActive {
            await voiceController.stop()
        }
        hudState.micActive = false
        hudState.audioLevels = []
        hudState.partialTranscript = ""
        hudState.isTranscriptLingering = false
    }

    private func startVoiceEventStream() {
        voiceTask?.cancel()
        voiceTask = Task { @MainActor [weak self, voice = voiceController!] in
            for await event in voice.events {
                guard !Task.isCancelled, let self else { break }
                await self.handleVoiceEvent(event)
            }
        }
    }

    private func scheduleTranscriptLinger(matching text: String) {
        transcriptLingerTask?.cancel()
        hudState.isTranscriptLingering = true
        transcriptLingerTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: Self.transcriptLingerDuration)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            if self.hudState.partialTranscript == text {
                self.hudState.partialTranscript = ""
                self.hudState.isTranscriptLingering = false
            }
        }
    }

    private func handleVoiceEvent(_ event: VoiceEvent) async {
        switch event {
        case .audioLevel(let level):
            hudState.updateAudioLevel(level)
            return

        case .speechStarted:
            guard !hudState.isInTypedSubmitGraceWindow() else { return }
            transcriptLingerTask?.cancel()
            transcriptLingerTask = nil
            hudState.isTranscriptLingering = false
            if hudState.phase != .awaitingConfirmation {
                hudState.setPhase(.listening)
            }

        case .speechEnded:
            guard !hudState.isInTypedSubmitGraceWindow() else { return }
            // Keep the rolling transcript visible until finalTranscript arrives (or linger timeout).
            let current = hudState.partialTranscript
            if !current.isEmpty {
                scheduleTranscriptLinger(matching: current)
            }

        case .partialTranscript(let text, _):
            guard !hudState.isInTypedSubmitGraceWindow() else { return }
            transcriptLingerTask?.cancel()
            transcriptLingerTask = nil
            hudState.isTranscriptLingering = false
            hudState.partialTranscript = text

        case .finalTranscript(let text):
            guard !hudState.isInTypedSubmitGraceWindow() else { return }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                hudState.partialTranscript = trimmed
                scheduleTranscriptLinger(matching: trimmed)
                hudController.resignFocus()
            }

        case .error(let message):
            hudState.statusText = "Voice error: \(message)"
        }

        await orchestrator.handleVoiceEvent(event)
    }

    // MARK: - Overlay Demo

    private func runOverlayDemo() {
        if let path = launch.screenshotOut {
            var code: Int32 = 0
            do {
                try OverlaySnapshotRenderer.writePNG(
                    items: OverlayDemo.items,
                    pixelSize: OverlayDemo.screenFrame.size,
                    screenFrame: OverlayDemo.screenFrame,
                    backdropColor: Color(white: 0.12),
                    to: URL(fileURLWithPath: path))
                print(path)
            } catch {
                FileHandle.standardError.write(Data("freefall: overlay screenshot failed: \(error)\n".utf8))
                code = 1
            }
            exit(code)
        }

        overlayStore.add(OverlayDemo.items, duration: Self.demoDuration)
        overlayController.show()
        hudState.setPhase(.guiding, status: "Overlay demo — move the mouse to cancel")

        startInterruptMonitorIfNeeded()
        if !interruptMonitor.isRunning {
            FileHandle.standardError.write(Data("freefall: running demo without mouse-move cancel\n".utf8))
        }
        demoEnd = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.demoDuration))
            guard !Task.isCancelled else { return }
            self?.finishDemo(cancelled: false)
        }
    }

    private func finishDemo(cancelled: Bool) {
        demoEnd?.cancel()
        stopInterruptMonitor()
        overlayStore.clear()
        overlayController.hide()
        print(cancelled ? "demo: cancelled by user" : "demo: finished")
        Task {
            try? await Task.sleep(for: .milliseconds(cancelled ? 800 : 100))
            NSApp.terminate(nil)
        }
    }
}
