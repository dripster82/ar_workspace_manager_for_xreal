import AppKit
import AVFoundation
import CapturePipeline
import Compositor
import CoreGraphics
import DisplayManager
import GlassesDriver
import Speech
import SwiftUI
import UniformTypeIdentifiers
import simd

/// High-frequency telemetry readouts (head orientation, IMU temp/accel, sample + render rates),
/// split out of `AppCoordinator` into their own lightweight `ObservableObject`. Only the small
/// dashboard/diagnostics tiles observe this, so updating it — including while AR runs — re-renders
/// just those tiles instead of the entire control panel (a ~45 ms whole-panel re-evaluation that
/// starved the renderer and caused head-tracking judder, which is why these used to freeze in AR).
@MainActor
final class LiveStats: ObservableObject {
    @Published var imuRate: Double = 0
    @Published var renderFPS: Double = 0
    @Published var euler: (yaw: Double, pitch: Double, roll: Double) = (0, 0, 0)
    @Published var imuTemperature: Double = 0   // °C
    @Published var linearAccel: (x: Double, y: Double, z: Double) = (0, 0, 0)  // g, gravity removed
}

@MainActor
final class AppCoordinator: ObservableObject {
    @Published var glassesState: GlassesState = .disconnected
    /// Short model name of the connected glasses for display — e.g. "One Pro", "Air 2", "Air 2 Pro".
    /// Derived from the driver's product name (which already maps the USB product id to the exact
    /// model); strips the "XREAL " brand prefix and the "(PID …)" suffix. nil when disconnected or
    /// when the model is unknown (generic "XREAL glasses").
    var glassesModelName: String? {
        guard case .connected(let product) = glassesState else { return nil }
        var name = product
        if let r = name.range(of: " (PID") { name = String(name[..<r.lowerBound]) }
        if name.hasPrefix("XREAL ") { name = String(name.dropFirst("XREAL ".count)) }
        name = name.trimmingCharacters(in: .whitespaces)
        return (name.isEmpty || name.caseInsensitiveCompare("glasses") == .orderedSame) ? nil : name
    }
    /// Live telemetry tiles observe this directly (see `LiveStats`) so they refresh during AR
    /// without re-rendering the whole panel.
    let live = LiveStats()
    @Published var arActive = false {
        didSet { if arActive != oldValue { applyVoiceMode() } }   // voice runs only while AR is active
    }
    /// True while the user is dragging a window around the desktop (see `WindowDragMonitor`).
    @Published private(set) var isDraggingWindow = false
    private let windowDragMonitor = WindowDragMonitor()
    @Published var outputWindowInfo: String = "—"
    @Published var screenList: [String] = []
    @Published var outputScreenName: String?
    @Published var statusMessage = ""

    // Tracking-feel tuning (One-Euro filter; live, persisted in UserDefaults).
    @Published var minCutoffHz: Double = 1.0 {            // lower = calmer at rest
        didSet { IMUService.shared.minCutoff = Float(minCutoffHz)
                 UserDefaults.standard.set(minCutoffHz, forKey: "minCutoffHz") }
    }
    @Published var betaResponsiveness: Double = 0.5 {     // higher = less lag when turning
        didSet { IMUService.shared.beta = Float(betaResponsiveness)
                 UserDefaults.standard.set(betaResponsiveness, forKey: "beta") }
    }
    @Published var predictionLeadMs: Double = 21 {
        didSet { renderer?.predictionLead = Float(predictionLeadMs / 1000)
                 UserDefaults.standard.set(predictionLeadMs, forKey: "predictionLeadMs") }
    }
    /// Freeze yaw while the head is still to cancel heading drift (default on).
    @Published var driftCorrection: Bool = UserDefaults.standard.object(forKey: "driftCorrection") == nil
        ? true : UserDefaults.standard.bool(forKey: "driftCorrection") {
        didSet { IMUService.shared.driftCorrectionEnabled = driftCorrection
                 UserDefaults.standard.set(driftCorrection, forKey: "driftCorrection") }
    }
    /// Apply the calibrated constant-bias subtraction (separate from the stillness freeze above).
    @Published var biasDriftCorrection: Bool = UserDefaults.standard.object(forKey: "biasDriftCorrection") == nil
        ? true : UserDefaults.standard.bool(forKey: "biasDriftCorrection") {
        didSet { IMUService.shared.biasCorrectionEnabled = biasDriftCorrection
                 UserDefaults.standard.set(biasDriftCorrection, forKey: "biasDriftCorrection") }
    }

    // Image quality.
    @Published var antialiasLevel: Int = 4 {   // 1 (off), 2, 4, 8
        didSet {
            renderer?.setSampleCount(antialiasLevel)
            // Reflect any GPU clamp (e.g. 8× unsupported → 4×) back into the control.
            if let applied = renderer?.sampleCount, applied != antialiasLevel {
                antialiasLevel = applied
                return
            }
            UserDefaults.standard.set(antialiasLevel, forKey: "antialiasLevel")
        }
    }
    var supportedAALevels: [Int] { renderer?.supportedSampleCounts() ?? [1, 2, 4] }
    @Published var sharpenLevel: Int = 1 {   // 1 (off), 2, 4, 8, 16
        didSet { renderer?.setSharpenAnisotropy(sharpenLevel)
                 UserDefaults.standard.set(sharpenLevel, forKey: "sharpenLevel") }
    }
    @Published var renderScalePercent: Int = 100 {   // 100 = off, 125, 150, 200 (supersample)
        didSet { renderer?.setRenderScale(Double(renderScalePercent) / 100)
                 UserDefaults.standard.set(renderScalePercent, forKey: "renderScalePercent") }
    }
    /// Screen-capture frame rate (CaptureSource reads it when a capture starts). Restarts AR so the
    /// new rate takes effect immediately.
    @Published var captureFPS: Int = UserDefaults.standard.object(forKey: "captureFPS") as? Int ?? 60 {
        didSet {
            UserDefaults.standard.set(captureFPS, forKey: "captureFPS")
            if captureFPS != oldValue, arActive { restartARIfActive(preserveLayout: true) }
        }
    }

    // Fake pose for glasses-free testing.
    @Published var useFakePose = false { didSet { applyFakePose() } }
    @Published var fakeYawDegrees: Double = 0 { didSet { applyFakePose() } }
    @Published var fakePitchDegrees: Double = 0 { didSet { applyFakePose() } }

    let workspaceStore = WorkspaceStore()
    /// What the panel is EDITING — independent of the displayed/active workspace+HUD, so changing
    /// the selector on the Workspace/HUD page doesn't disturb the live AR. nil = follow active.
    @Published var editingWorkspaceID: UUID?
    let virtualDisplays = VirtualDisplayService()

    /// One app session's virtual-display churn, for Diagnostics: creates/destroys are the CGDisplay
    /// reconfigurations that make colorsync.displayservices re-scan (the runaway trigger); reuses
    /// are free. History keeps the current session plus the two before it, persisted so the numbers
    /// survive the crash they help diagnose.
    struct DisplayChurnRecord: Codable {
        var start: Date
        var created = 0
        var destroyed = 0
        var reused = 0
    }
    /// [0] = current session, [1] = previous, [2] = the one before.
    @Published private(set) var displayChurnHistory: [DisplayChurnRecord] = []
    /// How the previous app session ended (crash forensics), shown on Diagnostics.
    @Published private(set) var previousSessionExit: String = ""

    private func startChurnSession() {
        let d = UserDefaults.standard
        if let data = d.data(forKey: "displayChurnHistory"),
           let saved = try? JSONDecoder().decode([DisplayChurnRecord].self, from: data) {
            displayChurnHistory = saved
        }
        displayChurnHistory.insert(DisplayChurnRecord(start: Date()), at: 0)
        displayChurnHistory = Array(displayChurnHistory.prefix(3))
        saveChurnHistory()
        virtualDisplays.onChurn = { [weak self] in self?.recordChurn() }

        // The append-only big-picture log (+ crash forensics): how did the LAST session end, and
        // which boot session is this run part of? (The ColorSync self-loop is boot-scoped.)
        let prev = ChurnLog.detectPreviousExit()
        previousSessionExit = prev.label
        ChurnLog.append("session-start boot=\(ChurnLog.bootSessionUUID()) ws-pid=\(ChurnLog.windowServerPID()) "
                        + "build=\(BuildInfo.commit) prev-session=\(prev.label)")
        if case .windowServerCrash = prev {
            DebugLog.shared.log("Previous session ended in a WindowServer crash (session reset)")
        }
    }

    private func recordChurn() {
        guard !displayChurnHistory.isEmpty else { return }
        displayChurnHistory[0].created = virtualDisplays.sessionCreated
        displayChurnHistory[0].destroyed = virtualDisplays.sessionDestroyed
        displayChurnHistory[0].reused = virtualDisplays.sessionReused
        saveChurnHistory()
        ChurnLog.append("churn created=\(virtualDisplays.sessionCreated) "
                        + "destroyed=\(virtualDisplays.sessionDestroyed) reused=\(virtualDisplays.sessionReused)")
    }

    /// Called from applicationWillTerminate: close out the churn log + mark the clean exit.
    func endChurnSession() {
        ChurnLog.append("session-end created=\(virtualDisplays.sessionCreated) "
                        + "destroyed=\(virtualDisplays.sessionDestroyed) reused=\(virtualDisplays.sessionReused)")
        ChurnLog.markCleanExit()
    }

    private func saveChurnHistory() {
        if let data = try? JSONEncoder().encode(displayChurnHistory) {
            UserDefaults.standard.set(data, forKey: "displayChurnHistory")
        }
    }
    private let windowLayout = WindowLayoutStore()
    private let windowRestorePrompt = WindowRestorePromptController()

    /// What to do with a saved window layout when AR starts (ask / always / never).
    @Published var windowRestoreMode: WindowRestoreMode =
        WindowRestoreMode(rawValue: UserDefaults.standard.string(forKey: "windowRestoreMode") ?? "") ?? .ask {
        didSet { UserDefaults.standard.set(windowRestoreMode.rawValue, forKey: "windowRestoreMode") }
    }
    private(set) var renderer: GlassesRenderer?
    let slack = SlackService()
    let announcer = SpeechAnnouncer()
    let github = GitHubService()
    let calendar = GoogleCalendarService()
    let appleCalendar = AppleCalendarService()
    let reminders = RemindersService()
    private var widgetManager: WidgetManager?
    /// Head-locked video player (4 FOV corners + full-FOV). Created once the renderer's device exists.
    private(set) var mediaPlayer: MediaPlayerManager?
    private var captures: [UUID: CaptureSource] = [:]
    private var statsTimer: Timer?
    private var lastSampleCount: UInt64 = 0
    private let cursorConfiner = CursorConfiner()
    /// The screen currently focused (⌃⌥F): rendered alone, head-locked, filling the FOV. Render-only
    /// — no virtual displays are created/destroyed and the OS display arrangement is untouched.
    /// Entering/leaving focus (by any path — toggle, Esc, session stop, screen removed) fires
    /// `onFocusChanged` so the Esc escape-hatch is armed exactly while the cursor is confined.
    @Published var focusedScreenID: UUID? {
        didSet {
            guard (oldValue == nil) != (focusedScreenID == nil) else { return }
            onFocusChanged?(focusedScreenID != nil)
        }
    }
    /// How Esc behaves for leaving Focus mode (⌃⌥F always toggles regardless). Read by the app
    /// delegate when focus is entered. `.fnFOnly` leaves Esc untouched; `.singleEsc` exits on one Esc
    /// (but swallows Esc from the focused app); `.doubleEsc` watches Esc observe-only so single Esc
    /// still reaches the app and only a quick double-press exits.
    enum FocusEscape: String, CaseIterable, Identifiable {
        case fnFOnly, singleEsc, doubleEsc
        var id: String { rawValue }
        var label: String {
            switch self {
            case .fnFOnly: return "⌃⌥F only"
            case .singleEsc: return "Esc"
            case .doubleEsc: return "Double-tap Esc"
            }
        }
    }
    @Published var focusEscape: FocusEscape =
        FocusEscape(rawValue: UserDefaults.standard.string(forKey: "focusEscape") ?? "") ?? .fnFOnly {
        didSet {
            UserDefaults.standard.set(focusEscape.rawValue, forKey: "focusEscape")
            onFocusChanged?(focusedScreenID != nil)   // re-arm for the new mode if focus is active
        }
    }

    // MARK: Voice control

    enum VoiceMode: String, CaseIterable, Identifiable {
        case pushToTalk, wakeWord
        var id: String { rawValue }
        var label: String {
            switch self {
            case .pushToTalk: return "Push-to-talk (⌃⌥A)"
            case .wakeWord:   return "Wake word"
            }
        }
    }
    @Published var voiceEnabled: Bool = UserDefaults.standard.bool(forKey: "voiceEnabled") {
        didSet { UserDefaults.standard.set(voiceEnabled, forKey: "voiceEnabled"); applyVoiceMode() }
    }
    @Published var voiceMode: VoiceMode =
        VoiceMode(rawValue: UserDefaults.standard.string(forKey: "voiceMode") ?? "") ?? .pushToTalk {
        didSet { UserDefaults.standard.set(voiceMode.rawValue, forKey: "voiceMode"); applyVoiceMode() }
    }
    @Published var wakeWord: String = UserDefaults.standard.string(forKey: "wakeWord") ?? "computer" {
        didSet {
            UserDefaults.standard.set(wakeWord, forKey: "wakeWord")
            voice.wakeWord = wakeWord
            if voiceEnabled, voiceMode == .wakeWord { applyVoiceMode() }   // restart with the new word
        }
    }
    @Published var hasSpeechPermission = SFSpeechRecognizer.authorizationStatus() == .authorized
    /// Push-to-talk: seconds to wait for speech to begin after ⌃⌥A.
    @Published var voiceStartTimeout: Double = UserDefaults.standard.object(forKey: "voiceStartTimeout") as? Double ?? 4.0 {
        didSet { UserDefaults.standard.set(voiceStartTimeout, forKey: "voiceStartTimeout"); voice.pttStartTimeout = voiceStartTimeout }
    }
    /// Push-to-talk: seconds of silence after the last word that ends the command.
    @Published var voiceSilenceTimeout: Double = UserDefaults.standard.object(forKey: "voiceSilenceTimeout") as? Double ?? 2.0 {
        didSet { UserDefaults.standard.set(voiceSilenceTimeout, forKey: "voiceSilenceTimeout"); voice.pttSilenceTimeout = voiceSilenceTimeout }
    }
    /// Allow Apple's server (cloud) recognition for better accuracy (audio leaves the Mac).
    @Published var voiceAllowRemote: Bool = UserDefaults.standard.bool(forKey: "voiceAllowRemote") {
        didSet { UserDefaults.standard.set(voiceAllowRemote, forKey: "voiceAllowRemote"); voice.allowRemote = voiceAllowRemote; applyVoiceMode() }
    }

    /// Read new Slack messages aloud ("Slack message from <name>") via text-to-speech as they arrive.
    @Published var slackAnnounce: Bool = UserDefaults.standard.bool(forKey: "slackAnnounce") {
        didSet { UserDefaults.standard.set(slackAnnounce, forKey: "slackAnnounce") }
    }
    /// Chosen TTS voice for spoken announcements (empty = system default en-US).
    @Published var announceVoiceID: String = UserDefaults.standard.string(forKey: "announceVoiceID") ?? "" {
        didSet {
            UserDefaults.standard.set(announceVoiceID, forKey: "announceVoiceID")
            announcer.voiceIdentifier = announceVoiceID.isEmpty ? nil : announceVoiceID
        }
    }

    let voiceStore = VoiceCommandStore()
    let voice = VoiceController()
    private var lastVoiceIntent: VoiceIntent?
    private var lastVoiceFireTime: CFTimeInterval = 0
    /// Live mic input level (0…1) for the meter, and whether the standalone "test mic" meter is running.
    @Published var micLevel: Float = 0
    @Published private(set) var micTesting = false
    private var voiceTranscript = ""
    private var lastVoiceRender: CFTimeInterval = 0
    private var voiceOverlayVisible = false

    /// Global cursor position captured on entering focus, restored on exit.
    private var preFocusCursor: CGPoint?
    /// Distance (m) of the focused screen; its angular size depends only on width/distance.
    private let focusDistanceMeters: Float = 1.0
    /// Passthrough (⌃⌥V): hide only the screens so you see the real world; HUD widgets stay
    /// (they're controlled separately by ⌃⌥I). Render-only — virtual displays are left untouched.
    @Published var screensHidden = false
    // Held while AR runs: prevents App Nap / timer coalescing from throttling the render
    // display link (the glasses window is never frontmost, so the app looks "idle" to macOS).
    private var arActivity: NSObjectProtocol?

    /// Wide curved canvas (mono only): lay all anchored screens onto one continuous
    /// auto-curved surface at a single shared distance and scale, in their picked positions.
    @Published var wideCanvas: Bool = UserDefaults.standard.bool(forKey: "wideCanvas") {
        didSet {
            UserDefaults.standard.set(wideCanvas, forKey: "wideCanvas")
            liveUpdateScreens()
        }
    }

    /// Wide-canvas-only shared placement controls. Distance affects the composed anchored
    /// canvas as a whole; scale acts as a post-stitch multiplier on the merged canvas.
    @Published var wideCanvasDistanceMeters: Double = UserDefaults.standard.object(forKey: "wideCanvasDistanceMeters") == nil
        ? 2.0 : UserDefaults.standard.double(forKey: "wideCanvasDistanceMeters") {
        didSet {
            UserDefaults.standard.set(wideCanvasDistanceMeters, forKey: "wideCanvasDistanceMeters")
            liveUpdateScreens()
        }
    }
    @Published var wideCanvasScale: Double = UserDefaults.standard.object(forKey: "wideCanvasScale") == nil
        ? 1.0 : UserDefaults.standard.double(forKey: "wideCanvasScale") {
        didSet {
            UserDefaults.standard.set(wideCanvasScale, forKey: "wideCanvasScale")
            liveUpdateScreens()
        }
    }

    /// Keep the cursor off the AR output display while AR runs.
    @Published var confineCursor: Bool = UserDefaults.standard.object(forKey: "confineCursor") == nil
        ? true : UserDefaults.standard.bool(forKey: "confineCursor") {
        didSet {
            UserDefaults.standard.set(confineCursor, forKey: "confineCursor")
            updateCursorConfinement()
        }
    }

    /// When moving a window to a screen (⌃⌥W), also resize it to fill that screen. Default on.
    @Published var fillScreenOnMove: Bool = UserDefaults.standard.object(forKey: "fillScreenOnMove") == nil
        ? true : UserDefaults.standard.bool(forKey: "fillScreenOnMove") {
        didSet { UserDefaults.standard.set(fillScreenOnMove, forKey: "fillScreenOnMove") }
    }

    /// Write detailed troubleshooting info to debug.log.
    @Published var debugLogging: Bool = UserDefaults.standard.bool(forKey: "debugLogging") {
        didSet {
            UserDefaults.standard.set(debugLogging, forKey: "debugLogging")
            DebugLog.shared.setEnabled(debugLogging)
        }
    }
    /// Login-item state, shared by the control panel and the menu bar.
    @Published var launchAtLogin: Bool = LaunchAtLogin.isEnabled {
        didSet { LaunchAtLogin.set(launchAtLogin) }
    }

    /// Periodically log system load (load avg, thermal, top CPU procs incl. Sophos) to correlate
    /// render stalls with machine load. Samples off-main every ~3s. Writes to the debug log.
    @Published var systemLoadLogging: Bool = UserDefaults.standard.bool(forKey: "systemLoadLogging") {
        didSet {
            UserDefaults.standard.set(systemLoadLogging, forKey: "systemLoadLogging")
            if systemLoadLogging { DebugLog.shared.setEnabled(true) }
            updateSystemLoadTimer()
        }
    }
    private var systemLoadTimer: Timer?

    private func updateSystemLoadTimer() {
        systemLoadTimer?.invalidate()
        systemLoadTimer = nil
        guard systemLoadLogging else { return }
        DebugLog.shared.log("=== system-load logging on ===")
        systemLoadTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { _ in
            DispatchQueue.global(qos: .utility).async {
                DebugLog.shared.log("sysload \(SystemLoad.sample())")
            }
        }
    }

    /// Live raw-vs-filtered IMU logging (~60 Hz) for head-movement / calibration testing.
    @Published var rawIMULogging = false {
        didSet {
            if rawIMULogging { DebugLog.shared.setEnabled(true) }
            IMUService.shared.rawLog = { DebugLog.shared.log($0) }
            IMUService.shared.rawLoggingEnabled = rawIMULogging
            renderer?.frameLog = { DebugLog.shared.log($0) }
            renderer?.frameLoggingEnabled = rawIMULogging
            let msg = rawIMULogging ? "=== raw IMU logging on ===" : "=== raw IMU logging off ==="
            DebugLog.shared.log(msg)
        }
    }

    /// One-shot hex dump of the One-series IMU network stream into the debug log — for users whose
    /// glasses' frame layout differs from what the driver expects (a screenshotless bug report).
    func dumpIMUStream() {
        DebugLog.shared.setEnabled(true)
        IMUService.shared.netDumpSink = { DebugLog.shared.log($0) }
        IMUService.shared.requestNetworkDump()
        let note = IMUService.shared.usingNetworkIMU
            ? "" : " (waiting for a One-series stream — Air/HID glasses have no network stream)"
        DebugLog.shared.log("=== imu raw dump armed: next 1024 bytes ===\(note)")
    }

    var debugLogURL: URL { DebugLog.shared.fileURL }
    func revealDebugLog() { NSWorkspace.shared.activateFileViewerSelecting([DebugLog.shared.fileURL]) }
    func revealChurnLog() { NSWorkspace.shared.activateFileViewerSelecting([ChurnLog.fileURL]) }
    func clearDebugLog() { DebugLog.shared.clear() }
    private var lastLogSnapshot: TimeInterval = 0
    /// Last time we persisted the window layout while AR runs (every ~10s), so positions survive
    /// a quit/crash without an explicit Stop.
    private var lastWindowSnapshot: TimeInterval = 0
    /// Last time the stall watchdog escalated to a full AR rebuild — debounced so it can't loop.
    private var lastFullRecovery: TimeInterval = 0
    private var lastPermissionCheck: TimeInterval = 0
    /// Cache of display localized names keyed by display ID. NSScreen.localizedName does an
    /// IOKit/CoreDisplay lookup (tens of ms) — too expensive to call every 0.5s stats tick on
    /// the main thread, where it starves the render display link. Invalidated on screen changes.
    private var screenNameCache: [CGDirectDisplayID: String] = [:]

    /// The screen the user is currently looking at (gaze nearest its centre), if any.
    @Published var lookedAtScreenID: UUID?
    @Published var lookedAtScreenName: String?

    init() {
        if UserDefaults.standard.bool(forKey: "debugLogging") { DebugLog.shared.setEnabled(true) }
        DebugLog.shared.log("App launched — build \(BuildInfo.version)")
        renderer = GlassesRenderer(poseStore: IMUService.shared.poseStore)
        renderer?.useDedicatedRenderThread = useDedicatedRenderThread
        if let device = renderer?.device {
            let mp = MediaPlayerManager(device: device)
            mp.onChange = { [weak self] in self?.applyRenderedScene() }
            mp.onError = { [weak self] msg in self?.statusMessage = msg }
            // Loading feedback in AR: network files can take seconds to open, and the screen stays
            // black until the first frame — show a "Loading…" card in the overlay slot meanwhile.
            mp.onLoading = { [weak self] name in
                guard let self, self.arActive, let renderer = self.renderer else { return }
                if let name {
                    let r = ImageRenderer(content: MediaLoadingView(name: name))
                    r.scale = 2; r.isOpaque = false
                    if let img = r.cgImage { renderer.setMediaProgressImage(img) }
                } else {
                    renderer.clearMediaProgress()
                }
            }
            mediaPlayer = mp
        }
        widgetManager = WidgetManager(renderer: renderer)
        widgetManager?.slack = slack
        announcer.voiceIdentifier = announceVoiceID.isEmpty ? nil : announceVoiceID
        // Speak new Slack messages as they arrive, when enabled. DMs → "Slack message from <name>";
        // channels/groups → "New Slack message in <name>". Batches of >3 collapse to a count.
        slack.onNewMessages = { [weak self] fresh in
            guard let self else { return }
            DebugLog.shared.log("slack: \(fresh.count) new message(s) \(fresh.map { $0.name }) — announce=\(self.slackAnnounce)")
            guard self.slackAnnounce, !fresh.isEmpty else { return }
            if fresh.count > 3 {
                self.announcer.speak("\(fresh.count) new Slack messages")
            } else {
                for u in fresh {
                    let isDM = u.symbol == "person.fill"
                    self.announcer.speak(isDM ? "Slack message from \(u.name)"
                                              : "New Slack message in \(u.name)")
                }
            }
        }
        widgetManager?.github = github
        widgetManager?.calendar = calendar
        widgetManager?.appleCalendar = appleCalendar
        widgetManager?.reminders = reminders
        // Apple Calendar events also feed the meeting-alarm loop owned by GoogleCalendarService.
        calendar.extraEventsProvider = { [weak appleCalendar] in appleCalendar?.events ?? [] }
        recorder.preferredMicID = selectedMicID.isEmpty ? nil : selectedMicID
        IMUService.shared.stateChanged = { [weak self] state in
            Task { @MainActor in
                self?.glassesState = state
                DebugLog.shared.log("Glasses state: \(state)")
                if case .connected = state {
                    self?.refreshBrightness()
                } else {
                    self?.brightnessAvailable = false
                    MCUService.shared.disconnect()
                }
            }
        }
        IMUService.shared.start()

        let defaults = UserDefaults.standard
        if defaults.object(forKey: "minCutoffHz") != nil {
            minCutoffHz = defaults.double(forKey: "minCutoffHz")
        }
        if defaults.object(forKey: "beta") != nil {
            betaResponsiveness = defaults.double(forKey: "beta")
        }
        if defaults.object(forKey: "predictionLeadMs") != nil {
            predictionLeadMs = defaults.double(forKey: "predictionLeadMs")
        }
        // Push initial values into the filter.
        IMUService.shared.minCutoff = Float(minCutoffHz)
        IMUService.shared.beta = Float(betaResponsiveness)
        IMUService.shared.driftCorrectionEnabled = driftCorrection
        IMUService.shared.biasCorrectionEnabled = biasDriftCorrection
        if defaults.object(forKey: "gyroYawBiasRate") != nil {
            IMUService.shared.gyroYawBiasRate = Float(defaults.double(forKey: "gyroYawBiasRate"))
        }

        if defaults.object(forKey: "antialiasLevel") != nil {
            antialiasLevel = defaults.integer(forKey: "antialiasLevel")
        }
        if defaults.object(forKey: "sharpenLevel") != nil {
            sharpenLevel = defaults.integer(forKey: "sharpenLevel")
        }
        if defaults.object(forKey: "renderScalePercent") != nil {
            renderScalePercent = defaults.integer(forKey: "renderScalePercent")
        }
        renderer?.setSampleCount(antialiasLevel)
        renderer?.setSharpenAnisotropy(sharpenLevel)
        renderer?.setRenderScale(Double(renderScalePercent) / 100)

        refreshMirroringState()
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.screenNameCache.removeAll() // display set changed — names may differ
                self?.refreshMirroringState()
                self?.syncPhysicalMonitors() // pick up newly connected monitors for the layout
                self?.handleScreenChange()
            }
        }

        // Capture a fresh window-layout snapshot just before sleep, while everything is still on
        // its display — so the post-wake restore has accurate positions to put windows back to.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.arActive else { return }
                self.snapshotWindowLayout()
                DebugLog.shared.log("Will sleep — snapshotted window layout")
            }
        }

        // Recover the AR session across sleep/wake (captures and displays drop out).
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleSystemWake() }
        }

        statsTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateStats() }
        }
        updateSystemLoadTimer() // resume if the toggle was persisted on
        updateHealthTimer() // resume the process/health monitor if persisted on

        // Clear any ColorSync profiles orphaned by a previous quit/crash before they bloat the
        // registry, then arm the watchdog that auto-clears the runaway if it recurs while running.
        let sweptAtLaunch = SystemHealth.sweepOrphanProfiles()
        if sweptAtLaunch > 0 { DebugLog.shared.log("Launch: swept \(sweptAtLaunch) orphaned ColorSync profile(s)") }
        restoreSavedInputDevice()
        startInputDeviceGuard()
        colorSyncHistory.start()   // 3h rolling CPU graph on the Diagnostics page
        colorSyncWatchdog.onRunawayDetected = { [weak self] cpu in
            self?.presentColorSyncRunawayAlert(cpu: cpu)
        }
        colorSyncWatchdog.onRecovered = { [weak self] in
            self?.colorSyncRunawayWarning = false
            self?.statusMessage = "ColorSync recovered."
        }
        colorSyncWatchdog.setEnabled(colorSyncAlertEnabled)

        // IMU stream-loss watchdog (issue #3): auto-restart a silently dead head-tracking stream,
        // and warn (banner + speech) if the restarts don't revive it.
        imuWatchdog.enabled = imuWatchdogEnabled
        imuWatchdog.onRestartRequested = { attempt in
            DebugLog.shared.log("IMU watchdog: stream stalled — restart attempt \(attempt)")
            IMUService.shared.restart()
        }
        imuWatchdog.onStallAlert = { [weak self] in
            self?.presentIMUStallAlert()
        }
        imuWatchdog.onRecovered = { [weak self] in
            self?.imuStallWarning = false
            self?.statusMessage = "Head tracking recovered."
            self?.announcer.speak("Head tracking recovered.")
            DebugLog.shared.log("IMU watchdog: stream recovered")
        }
        startChurnSession()   // begin this session's display-churn record (Diagnostics)
        // Populate the layout with the currently-connected monitors (positioning-only/green).
        syncPhysicalMonitors()

        // Detect when the user is dragging a window around. While dragging, the renderer overlays a
        // faint dot grid on transparent screens (a boundary reference) — an instant, GPU-side toggle.
        windowDragMonitor.onChange = { [weak self] dragging in
            guard let self else { return }
            self.isDraggingWindow = dragging
            self.renderer?.showDotGrid = dragging
            DebugLog.shared.log("window drag: \(dragging ? "started" : "ended")")
        }
        // NOT started here: the dot grid only exists in AR, and the monitor's per-drag AX work
        // shouldn't run while the app is just sitting in the background. start/stop live in the
        // AR lifecycle below.

        // Voice control: wire the recognizer callbacks, then start it if it was left enabled.
        voice.wakeWord = wakeWord
        voice.pttStartTimeout = voiceStartTimeout
        voice.pttSilenceTimeout = voiceSilenceTimeout
        voice.allowRemote = voiceAllowRemote
        voice.onListeningChanged = { [weak self] visible in
            guard let self else { return }
            self.voiceOverlayVisible = visible
            if visible { self.voiceTranscript = ""; self.renderVoiceOverlay(force: true) }
            else { self.renderer?.clearVoice(); self.micLevel = 0; self.micTesting = false }
            self.statusMessage = visible ? "Listening…" : ""
        }
        voice.onPartial = { [weak self] text in
            guard let self else { return }
            self.voiceTranscript = text
            if self.voiceOverlayVisible { self.renderVoiceOverlay(force: true) }
        }
        voice.onCommand = { [weak self] phrase in self?.handleVoiceCommand(phrase) }
        voice.onError = { [weak self] msg in self?.statusMessage = msg }
        voice.onLevel = { [weak self] lvl in
            guard let self else { return }
            self.micLevel = lvl
            // Only animate the overlay's level bar while the popup is actually showing.
            if self.voiceOverlayVisible, self.voice.mode != .metering { self.renderVoiceOverlay(force: false) }
        }
        applyVoiceMode()
    }

    // MARK: Voice control wiring

    /// Start/stop continuous listening to match the current mode + enabled state.
    func applyVoiceMode() {
        voice.wakeWord = wakeWord
        voice.contextualPhrases = voiceContextPhrases()
        voice.inputDeviceUID = selectedMicID.isEmpty ? nil : selectedMicID
        // Voice only runs while AR is active.
        if voiceEnabled, voiceMode == .wakeWord, hasSpeechPermission, arActive {
            voice.startWakeWord()
            warnIfBluetoothMic()
        } else {
            voice.stop()   // push-to-talk only listens on the hotkey
        }
    }

    /// One-time-per-session nudge: continuous listening on a Bluetooth headset's mic drops the whole
    /// headset into low-quality HFP call mode, wrecking any audio playing through it. Steer to the
    /// built-in mic (the settings page shows the full explanation).
    private var warnedBluetoothMic = false
    private func warnIfBluetoothMic() {
        guard !warnedBluetoothMic,
              VoiceController.inputDeviceIsBluetooth(uid: selectedMicID.isEmpty ? nil : selectedMicID)
        else { return }
        warnedBluetoothMic = true
        statusMessage = "Voice is listening on a Bluetooth headset mic — its audio drops to call "
            + "quality while listening. Pick the built-in mic in Voice Commands ▸ Microphone."
    }

    /// Push-to-talk: begin a single listen window (called from the ⌃⌥A hotkey).
    func startPushToTalk() {
        guard arActive else { statusMessage = "Start AR first to use voice"; return }
        guard voiceEnabled else { statusMessage = "Enable Voice Control in the Voice Commands page"; return }
        guard hasSpeechPermission else { statusMessage = "Grant Speech Recognition for voice control"; return }
        voice.contextualPhrases = voiceContextPhrases()   // fresh bias each listen
        voice.inputDeviceUID = selectedMicID.isEmpty ? nil : selectedMicID
        voice.startPushToTalk()
    }

    /// "Test & learn": listen once and hand the raw transcript back so the user can add it as a
    /// trigger phrase for a specific command (tuning recognition to their voice/mic).
    func startVoiceTest(_ completion: @escaping (String) -> Void) {
        guard hasSpeechPermission else {
            statusMessage = "Grant Speech Recognition first"; completion(""); return
        }
        guard !voice.isListening else {
            statusMessage = "Already listening — finish that first"; completion(""); return
        }
        voice.contextualPhrases = voiceContextPhrases()
        voice.inputDeviceUID = selectedMicID.isEmpty ? nil : selectedMicID
        voice.startTest(completion)
    }

    /// Phrases fed to the recognizer to bias it toward our known commands + workspaces.
    private func voiceContextPhrases() -> [String] {
        var out: [String] = []
        for b in voiceStore.bindings where b.enabled { out.append(contentsOf: b.phrases) }
        let names = workspaceStore.workspaces.map(\.name)
        out.append(contentsOf: names)
        for n in names { out.append("switch to \(n)") }
        out.append(wakeWord)
        return Array(Set(out)).filter { !$0.isEmpty }
    }

    var voiceBindings: [VoiceBinding] { voiceStore.bindings }
    func updateVoiceBinding(_ binding: VoiceBinding) {
        voiceStore.update(binding); voice.contextualPhrases = voiceContextPhrases(); objectWillChange.send()
    }
    func resetVoiceCommands() {
        voiceStore.resetToDefaults(); voice.contextualPhrases = voiceContextPhrases(); objectWillChange.send()
    }

    func requestSpeechPermission() {
        requestMicrophonePermission()
        voice.requestAuthorization { [weak self] granted in
            guard let self else { return }
            self.hasSpeechPermission = granted
            if granted { self.applyVoiceMode() }
            else { self.statusMessage = "Allow Speech Recognition in the prompt (or Privacy settings)" }
        }
    }

    /// Resolve a recognized phrase to a command and run it (respecting the AR gate), with debounce.
    private func handleVoiceCommand(_ phrase: String) {
        guard let match = voiceStore.match(phrase, workspaceNames: workspaceStore.workspaces.map(\.name)) else {
            statusMessage = "Didn't catch a command: \"\(phrase)\""
            return
        }
        if case .intent(let intent) = match {
            let now = CACurrentMediaTime()
            if intent == lastVoiceIntent, now - lastVoiceFireTime < 0.8 { return }  // debounce repeats
            lastVoiceIntent = intent; lastVoiceFireTime = now
            guard arActive || !intent.arGated else { statusMessage = "Start AR first to: \(intent.title)"; return }
            runVoiceIntent(intent)
        } else if case .switchWorkspace(let name) = match {
            if let ws = workspaceStore.workspaces.first(where: { $0.name == name }) {
                setDisplayedWorkspace(ws.id)
                statusMessage = "Voice: switched to \(name)"
            }
        }
    }

    private func runVoiceIntent(_ intent: VoiceIntent) {
        statusMessage = "Voice: \(intent.title)"
        switch intent {
        case .recenter:        recenter()
        case .recalibrate:     requestCalibration()
        case .toggleStereo:    setStereo(!stereoEnabled)
        case .toggleFocus:     toggleFocus()
        case .togglePassthrough: togglePassthrough()
        case .toggleHUD:       toggleHUD()
        case .toggleLabels:    toggleLabels()
        case .cursorToGaze:    moveCursorToGaze()
        case .findCursor:      onToggleCursorInfo?()
        case .screenshot:      takeGlassesScreenshot()
        case .toggleRecording: toggleRecording()
        case .toggleMicMute:   toggleMicMute()
        case .windowPicker:    onToggleWindowPicker?()
        case .help:            onToggleHelp?()
        case .brightnessUp:    adjustBrightness(up: true)
        case .brightnessDown:  adjustBrightness(up: false)
        }
    }

    /// Re-rasterize the in-AR "Listening…" overlay (transcript + live mic-level bar). Throttled so
    /// the level updates don't re-render too often; transcript changes pass `force: true`.
    private func renderVoiceOverlay(force: Bool) {
        guard let renderer else { return }
        let now = CACurrentMediaTime()
        if !force, now - lastVoiceRender < 0.09 { return }
        lastVoiceRender = now
        let r = ImageRenderer(content: VoiceListeningView(transcript: voiceTranscript, level: CGFloat(micLevel)))
        r.scale = 2; r.isOpaque = false
        if let img = r.cgImage { renderer.setVoiceImage(img) }
    }

    // MARK: Mic test + listening device

    /// Toggle the standalone mic-level meter (no recognition) for the "test mic" control.
    func toggleMicTest() {
        if micTesting || voice.mode == .metering {
            voice.stop(); micTesting = false; micLevel = 0
            return
        }
        guard voice.mode == .idle else { statusMessage = "Finish the current listen first"; return }
        guard hasMicrophonePermission else { requestMicrophonePermission(); return }
        voice.startMetering()
        micTesting = (voice.mode == .metering)
        if !micTesting { micLevel = 0 }
    }

    /// The system default input device's UID (what the voice mic picker shows/selects).
    var voiceInputDeviceUID: String { VoiceController.defaultInputDeviceUID() ?? "" }

    /// Set the system default input device — voice (and the meter) follow it. Restarts listening.
    func setVoiceInputDevice(_ uid: String) {
        // Remember the choice ("" = follow the system default): macOS reassigns the default input
        // whenever devices come and go (glasses/headsets), so without persistence the pick was
        // silently lost between app launches.
        UserDefaults.standard.set(uid, forKey: "voice.inputDeviceUID")
        guard !uid.isEmpty else { return }
        _ = VoiceController.setDefaultInputDevice(uid: uid)
        objectWillChange.send()
        if micTesting { voice.stop(); voice.startMetering() }   // re-meter on the new device
        else { applyVoiceMode() }
    }

    /// While a specific mic is chosen in the app, it OWNS the system input: macOS reassigns the
    /// default whenever audio devices come and go (connecting Bluetooth earbuds steals it), so we
    /// listen for default-input changes and re-assert the saved pick. Choosing "System default"
    /// in the picker hands control back to macOS.
    private var inputDeviceGuardInstalled = false
    private func startInputDeviceGuard() {
        guard !inputDeviceGuardInstalled else { return }
        inputDeviceGuardInstalled = true
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, .main) { [weak self] _, _ in
            // Let the routing settle (BT connects fire several changes in a burst), then restore.
            // No loop: re-asserting fires this listener once more, finds default == saved, stops.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                MainActor.assumeIsolated { self?.reassertSavedInputDevice() }
            }
        }
    }

    private func reassertSavedInputDevice() {
        let saved = UserDefaults.standard.string(forKey: "voice.inputDeviceUID") ?? ""
        guard !saved.isEmpty,
              VoiceController.defaultInputDeviceUID() != saved,
              availableMicrophones().contains(where: { $0.id == saved }) else { return }
        if VoiceController.setDefaultInputDevice(uid: saved) {
            DebugLog.shared.log("voice: macOS switched the system input — restored the saved mic")
            objectWillChange.send()
        }
    }

    /// Re-assert the remembered mic as the system input at launch (macOS or a reconnecting audio
    /// device usually stole the default in between). Retries briefly — Bluetooth/USB inputs can
    /// enumerate a few seconds after login/launch.
    func restoreSavedInputDevice(attempt: Int = 0) {
        let saved = UserDefaults.standard.string(forKey: "voice.inputDeviceUID") ?? ""
        guard !saved.isEmpty else { return }
        if VoiceController.defaultInputDeviceUID() == saved { return }   // already right
        let present = availableMicrophones().contains { $0.id == saved }
        if present {
            if VoiceController.setDefaultInputDevice(uid: saved) {
                DebugLog.shared.log("voice: restored saved input device as system default")
                objectWillChange.send()
            }
        } else if attempt < 3 {
            // Device not enumerated yet — retry at 3s/8s/15s, then give up quietly (it may
            // simply not be connected today; don't fight the user's actual setup).
            let delays: [TimeInterval] = [3, 5, 7]
            DispatchQueue.main.asyncAfter(deadline: .now() + delays[attempt]) { [weak self] in
                self?.restoreSavedInputDevice(attempt: attempt + 1)
            }
        }
    }

    /// Localized name for a display, cached (see `screenNameCache`) — only hits the expensive
    /// IOKit lookup on a cache miss, so the 0.5s stats tick stays cheap on the main thread.
    private func cachedScreenName(displayID: CGDirectDisplayID, screen: NSScreen?) -> String {
        if displayID != 0, let cached = screenNameCache[displayID] { return cached }
        let name = screen?.localizedName ?? "Display \(displayID)"
        if displayID != 0 { screenNameCache[displayID] = name }
        return name
    }

    private func updateStats() {
        let now = CACurrentMediaTime()
        let count = IMUService.shared.poseStore.sampleCount
        let rate = Double(count &- lastSampleCount) * 2
        lastSampleCount = count
        let fps = renderer?.framesPerSecond ?? 0

        let pose = IMUService.shared.poseStore.latest()
        let q = pose.orientation
        let toDeg = 180.0 / Double.pi
        let e = (
            yaw: Double(atan2f(2 * (q.real * q.imag.y + q.imag.x * q.imag.z),
                               1 - 2 * (q.imag.y * q.imag.y + q.imag.x * q.imag.x))) * toDeg,
            pitch: Double(asinf(max(-1, min(1, 2 * (q.real * q.imag.x - q.imag.y * q.imag.z))))) * toDeg,
            roll: Double(atan2f(2 * (q.real * q.imag.z + q.imag.x * q.imag.y),
                                1 - 2 * (q.imag.x * q.imag.x + q.imag.z * q.imag.z))) * toDeg
        )

        // Keep the saved window layout fresh while AR runs (every ~10s).
        if arActive, now - lastWindowSnapshot >= 10.0 {
            lastWindowSnapshot = now
            snapshotWindowLayout()
        }

        // Perf snapshot for diagnostics (reads locals, no @Published needed).
        if debugLogging, now - lastLogSnapshot >= 2.0 {
            lastLogSnapshot = now
            let arState = arActive ? "on" : "off"
            let stereoState = stereoEnabled ? "on" : "off"
            let look = lookedAtScreenName ?? "-"
            let disp = renderer?.displayRefreshHz ?? 0
            let path = renderer?.presentPath ?? "—"
            DebugLog.shared.log(String(
                format: "snapshot imu=%.0fHz fps=%.0f disp=%.0fHz present=%@ yaw=%+.1f pitch=%+.1f roll=%+.1f ar=%@ stereo=%@ look=%@",
                rate, fps, disp, path, e.yaw, e.pitch, e.roll, arState, stereoState, look))
        }

        // Capture stall watchdog: SCStream can freeze after sleep / display reconfiguration — the
        // last frame stays on screen looking like the capture died. If a stream hasn't delivered a
        // sample for a while during AR, restart it.
        //
        // Threshold history: 5 s caused a RESTART STORM (up to ~1,800/day) — on this macOS, SCK
        // simply stops delivering for fully STATIC content (honest logging showed every "stall" at
        // 5.0–5.5 s, i.e. the threshold itself, recurring every ~20 s while e.g. watching a video
        // with the desktop screens idle). Each needless restart is a stream teardown — the exact
        // freed-IOSurface window behind the recurring prepareSharpTextures heap-corruption crash
        // (2026-06-30, 07-03 ×2). 30 s keeps real recovery (sleep/wake, reconfig) while cutting the
        // teardown churn ~10×; genuinely dead streams also surface via didStopWithError.
        if arActive {
            // Skip captures with a restart already in flight: re-calling restartCapture() is a no-op
            // that does NOT reset the stall clock, so polling it every tick produced a 0.5 s log
            // storm (02:59 2026-07-04) while a slow stop/start Task was still awaiting SCK.
            for capture in captures.values where capture.secondsSinceLastSample > 30 && !capture.isRestarting {
                // Snapshot the duration NOW: DebugLog.log's message is an @autoclosure evaluated
                // later on the log queue, by which time restartCapture() has reset the timer — so
                // the log used to claim "stalled 0.0s" for every real stall.
                let stalledFor = capture.secondsSinceLastSample
                let id = capture.displayID
                DebugLog.shared.log(String(format: "capture %u stalled %.1fs — restarting", id, stalledFor))
                capture.restartCapture()
            }
            // Escalation: rebuild the whole AR session ONLY on real evidence of breakage — restarts
            // that keep THROWING, or a captured display that no longer exists (stale after a
            // glasses-only sleep/wake). Mere frame silence is not evidence: SCK legitimately stops
            // delivering for static content on this macOS, so the old "stalled 45 s despite
            // restarts" rule false-positived on an idle overnight machine and rebuilt every
            // display — the exact reconfiguration that re-agitates colorsync.displayservices.
            let broken = captures.values.first { c in
                c.secondsSinceLastSample > 45 &&
                (c.consecutiveRestartFailures >= 3 || CGDisplayIsActive(c.displayID) == 0)
            }
            if let broken, now - lastFullRecovery > 60 {
                lastFullRecovery = now
                DebugLog.shared.log("capture \(broken.displayID) genuinely broken (restart failures=\(broken.consecutiveRestartFailures), displayActive=\(CGDisplayIsActive(broken.displayID))) — full AR recovery")
                // No toast: auto-recovery is background housekeeping the user usually never
                // notices — only user-initiated actions (AR start, workspace switch) justify one.
                withColorSyncSettle("capture recovery", maxWait: 30) { [weak self] in
                    self?.restartARIfActive(preserveLayout: true)
                }
            }
        }

        // Live telemetry tiles (orientation, temp, accel, rates) observe the lightweight `LiveStats`
        // object, so these writes re-render only those few tiles — cheap enough to keep updating
        // during AR. (Previously everything lived on the coordinator and a write re-evaluated the
        // entire panel — a ~45 ms hitch that starved the renderer — so the readouts were frozen in AR.)
        live.imuRate = rate
        live.renderFPS = fps

        // IMU stream-loss watchdog: only meaningful while AR runs with glasses nominally connected
        // and not mid display-mode switch (SBS renegotiation stalls rates benignly). A real unplug
        // sets glassesState = .disconnected and is surfaced elsewhere.
        var connected = false
        if case .connected = glassesState { connected = true }
        imuWatchdog.evaluate(rate: simulateIMUStall ? 0 : rate,
                             gatesOpen: arActive && connected && !switchingDisplayMode,
                             now: now)
        live.euler = e
        live.imuTemperature = Double(pose.temperature)
        live.linearAccel = (Double(pose.acceleration.x), Double(pose.acceleration.y), Double(pose.acceleration.z))

        // The heavier, panel-wide @Published writes below still re-render the whole control panel, so
        // keep skipping them in AR (they'd reintroduce the judder, and the panel is behind the glasses).
        guard !arActive else { return }

        refreshDisplayDiagnostics()
        updateLookedAtScreen()

        // Reflect brightness changed via the glasses' own buttons (unless mid-drag).
        if brightnessAvailable, !editingBrightness {
            MCUService.shared.pollBrightness { value in
                guard let value else { return }
                Task { @MainActor in
                    if !self.editingBrightness, Int(self.glassesBrightness) != value {
                        self.glassesBrightness = Double(value)
                        self.onBrightnessChanged?()
                    }
                }
            }
        }

        // Permissions almost never change at runtime; the check is an expensive off-main
        // round-trip, so refresh at most every ~5s (and only here, outside AR).
        if now - lastPermissionCheck >= 5.0 {
            lastPermissionCheck = now
            refreshPermissions()
        }
    }

    private func applyFakePose() {
        guard let renderer else { return }
        if useFakePose {
            let yaw = simd_quatf(angle: Float(fakeYawDegrees * .pi / 180), axis: SIMD3(0, 1, 0))
            let pitch = simd_quatf(angle: Float(fakePitchDegrees * .pi / 180), axis: SIMD3(1, 0, 0))
            renderer.fakePose = yaw * pitch
        } else {
            renderer.fakePose = nil
        }
    }

    @Published var recenterRoll: Bool = UserDefaults.standard.object(forKey: "recenterRoll") == nil
        ? true : UserDefaults.standard.bool(forKey: "recenterRoll") {
        didSet { UserDefaults.standard.set(recenterRoll, forKey: "recenterRoll") }
    }

    func recenter() { IMUService.shared.recenter(includeRoll: recenterRoll) }

    // MARK: Drift calibration

    /// Calibration progress for the UI: nil = idle, otherwise a short status line.
    @Published var driftCalibrationStatus: String?
    @Published var driftCalibrating = false
    /// Measurement window (seconds); the calibration popup counts down for this long.
    let driftCalibrationSeconds: TimeInterval = 15

    /// Set by the app delegate to present the calibration popup. Triggered by the ⌃⌥B hotkey, the
    /// menu, and the Settings button via `requestCalibration()`. `firstUse` switches the popup to the
    /// "required on first use of a new device" wording; `onSuccess` (if set) runs after a successful
    /// calibration is dismissed — used to resume starting AR once a One-series device is calibrated.
    var onCalibrationRequested: ((_ firstUse: Bool, _ onSuccess: (() -> Void)?) -> Void)?
    func requestCalibration(firstUse: Bool = false, onSuccess: (() -> Void)? = nil) {
        onCalibrationRequested?(firstUse, onSuccess)
    }

    /// App-delegate-owned overlays, exposed so the Dashboard quick actions can trigger them too
    /// (normally driven by the global ⌃⌥H / ⌃⌥C / ⌃⌥W hotkeys).
    var onToggleHelp: (() -> Void)?
    var onToggleCursorInfo: (() -> Void)?
    var onToggleWindowPicker: (() -> Void)?

    /// Measure the residual yaw drift over `duration` seconds and subtract it. Reports `(ok, message)`
    /// via `completion` (also mirrored to `driftCalibrationStatus`). The popup drives the countdown.
    func calibrateDrift(duration: TimeInterval, completion: @escaping (Bool, String) -> Void) {
        guard !driftCalibrating else { return }
        guard case .connected = glassesState else {
            let m = "Connect the glasses first."; driftCalibrationStatus = m; completion(false, m); return
        }
        driftCalibrating = true
        driftCalibrationStatus = "Measuring…"
        IMUService.shared.calibrateDrift(duration: duration) { [weak self] result in
            // completion arrives on the main queue; hop to the main actor for the @Published writes
            Task { @MainActor in
                guard let self else { return }
                self.driftCalibrating = false
                let ok: Bool
                let msg: String
                switch result {
                case .success(let degPerMin):
                    UserDefaults.standard.set(Double(IMUService.shared.gyroYawBiasRate), forKey: "gyroYawBiasRate")
                    ok = true
                    msg = String(format: "Calibrated — corrected %.1f°/min of drift.", abs(degPerMin))
                    DebugLog.shared.log(String(format: "drift calibration: %.2f°/min", degPerMin))
                case .movedTooMuch:
                    ok = false; msg = "Glasses moved — keep them still and try again."
                case .noData:
                    ok = false; msg = "Calibration failed — are the glasses connected?"
                }
                self.driftCalibrationStatus = msg
                completion(ok, msg)
            }
        }
    }

    // MARK: Update check (GitHub releases)

    /// When set, the control panel switches to this page / settings sub-tab (e.g. the menu-bar
    /// "Update available" item opens Settings → About). Cleared by the view once consumed.
    @Published var pendingRoute: PanelRoute?
    @Published var pendingSettingsTab: SettingsTab?

    /// Set when a newer release than this build is published on GitHub.
    @Published var updateAvailableVersion: String?
    @Published var updateURL: URL?              // the release page (for "Release notes")
    @Published var updateDownloadAssetURL: URL? // the .dmg asset (for in-app install)
    @Published var checkingForUpdate = false
    /// Human-readable result of the last check (shown on the About page).
    @Published var updateCheckMessage: String?
    /// In-app install (download → verify → swap → relaunch) progress.
    @Published var updateInstalling = false
    @Published var updateInstallStatus: String?

    private static let updateRepo = "dripster82/ar_workspace_manager_for_xreal"

    /// The real bundled version (CFBundleShortVersionString), e.g. "0.4".
    var bundleVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.0.0"
    }

#if DEBUG
    /// Dev-only: pretend to be this version to exercise the updater — set "0.2" to see an update
    /// offered, or the latest tag to see "you're on the latest". Seeded from the `ARWM_FORCE_VERSION`
    /// env var or the last value you typed; blank = the real bundled version. Release builds ignore it.
    @Published var forcedVersionOverride: String =
        ProcessInfo.processInfo.environment["ARWM_FORCE_VERSION"]
        ?? UserDefaults.standard.string(forKey: "devForcedVersion") ?? ""

    /// Persist the override and re-run the update check against the new "current" version.
    func applyForcedVersion() {
        UserDefaults.standard.set(forcedVersionOverride, forKey: "devForcedVersion")
        checkForUpdates()
    }
#endif

    /// The version the app reports for update comparisons and display. Honours the dev override.
    var appVersion: String {
#if DEBUG
        if !forcedVersionOverride.isEmpty { return forcedVersionOverride }
#endif
        return bundleVersion
    }

    /// Which releases the user opts into: Stable (default), RC (stable + release candidates), or
    /// Beta (everything). Switching channels re-checks — and can offer a DOWNGRADE (e.g. on
    /// 0.8.0-RC2 with the channel set to Stable, the latest stable 0.7.3 is offered as a switch).
    @Published var updateChannel: UpdateChannel =
        UpdateChannel(rawValue: UserDefaults.standard.string(forKey: "updateChannel") ?? "") ?? .stable {
        didSet {
            UserDefaults.standard.set(updateChannel.rawValue, forKey: "updateChannel")
            checkForUpdates()
        }
    }
    /// True when the offered version is a channel *switch* below the current version (downgrade) —
    /// shown on the About page but deliberately NOT nagged via the sidebar/menu badge.
    @Published var updateIsDowngrade = false

    /// Query the repo's releases and offer the best match for the chosen channel. Unauthenticated
    /// (public endpoint, 60 req/hr) — runs silently on launch and on demand from the About page.
    func checkForUpdates() {
        guard !checkingForUpdate else { return }
        checkingForUpdate = true
        updateCheckMessage = nil
        Task { @MainActor in
            defer { checkingForUpdate = false }
            guard let url = URL(string: "https://api.github.com/repos/\(Self.updateRepo)/releases?per_page=30") else { return }
            var req = URLRequest(url: url)
            req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            req.timeoutInterval = 10
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                guard let http = resp as? HTTPURLResponse else { updateCheckMessage = "Update check failed."; return }
                guard http.statusCode == 200 else {
                    updateCheckMessage = http.statusCode == 404 ? "No releases published yet." : "Update check failed (\(http.statusCode))."
                    return
                }
                struct GHAsset: Decodable { let name: String; let browser_download_url: String }
                struct GHRelease: Decodable { let tag_name: String; let html_url: String; let draft: Bool; let assets: [GHAsset] }
                let releases = try JSONDecoder().decode([GHRelease].self, from: data)

                // Best release for the channel: version-tagged (skips e.g. "intel-test"), not a
                // draft, channel-eligible, highest precedence (beta < RC < stable within a version).
                let candidates: [(version: AppVersion, release: GHRelease)] = releases.compactMap { rel in
                    guard !rel.draft, let v = AppVersion(rel.tag_name),
                          self.updateChannel.includes(v.channel) else { return nil }
                    return (v, rel)
                }
                guard let best = candidates.max(by: { $0.version < $1.version }),
                      let current = AppVersion(appVersion) else {
                    clearUpdateOffer(message: "No releases found for the \(updateChannel.label) channel.")
                    return
                }

                if best.version == current {
                    clearUpdateOffer(message: "You're on the latest \(updateChannel.label.lowercased()) version (v\(appVersion)).")
                } else {
                    updateAvailableVersion = best.version.raw
                    updateURL = URL(string: best.release.html_url)
                    updateDownloadAssetURL = Self.pickDMGAsset(
                        best.release.assets.map { ($0.name, $0.browser_download_url) })
                    updateIsDowngrade = best.version < current
                    updateCheckMessage = updateIsDowngrade
                        ? "Latest \(updateChannel.label.lowercased()) is v\(best.version.raw) — below your v\(appVersion) pre-release; switching will downgrade."
                        : "Update available: v\(best.version.raw)."
                }
            } catch {
                updateCheckMessage = "Update check failed: \(error.localizedDescription)"
            }
        }
    }

    private func clearUpdateOffer(message: String) {
        updateAvailableVersion = nil
        updateURL = nil
        updateDownloadAssetURL = nil
        updateIsDowngrade = false
        updateCheckMessage = message
    }

    /// True when this Mac's HARDWARE is Apple Silicon — detected at runtime, not compile time, so an
    /// Intel build running under Rosetta still updates to the native Apple Silicon DMG instead of
    /// keeping itself on Intel forever. arm64 builds only run on Apple Silicon; an x86_64 build
    /// checks sysctl.proc_translated (1 = Rosetta ⇒ the hardware is really Apple Silicon).
    static var hardwareIsAppleSilicon: Bool {
        #if arch(arm64)
        return true
        #else
        var translated: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("sysctl.proc_translated", &translated, &size, nil, 0) == 0 {
            return translated == 1
        }
        return false
        #endif
    }

    /// Choose the right .dmg for this Mac's hardware. Releases ship per-arch assets named with
    /// friendly labels (…-Apple-Silicon.dmg / …-Intel.dmg, from 0.7.x) — earlier dual-arch cuts used
    /// -arm64/-x86_64, so both spellings match; fall back to any .dmg (older single-asset releases).
    static func pickDMGAsset(_ assets: [(name: String, url: String)]) -> URL? {
        let dmgs = assets.filter { $0.name.lowercased().hasSuffix(".dmg") }
        let markers = hardwareIsAppleSilicon
            ? ["apple-silicon", "applesilicon", "arm64"]
            : ["intel", "x86_64", "x86-64"]
        let match = dmgs.first { d in markers.contains { d.name.lowercased().contains($0) } } ?? dmgs.first
        return match.flatMap { URL(string: $0.url) }
    }

    /// Download the latest release's .dmg, verify it's our genuine notarised build, swap the running
    /// bundle, and relaunch (see `SelfUpdater`). On success the app quits so the swap helper can finish.
    func installUpdate() {
        guard !updateInstalling else { return }
        guard let dmg = updateDownloadAssetURL else {
            updateInstallStatus = "This release has no .dmg attached — use Release notes to download it."
            return
        }
        updateInstalling = true
        updateInstallStatus = "Starting…"
        Task { @MainActor in
            do {
                try await SelfUpdater.installUpdate(from: dmg) { [weak self] status in
                    self?.updateInstallStatus = status
                }
                // The swap helper is now armed and waiting for us to exit. Quit to let it finish.
                NSApp.terminate(nil)
            } catch {
                updateInstalling = false
                updateInstallStatus = "Update failed: \(error.localizedDescription)"
                NSLog("SelfUpdater: \(error.localizedDescription)")
            }
        }
    }

    // MARK: Glasses brightness (0–7)

    @Published var glassesBrightness: Double = 4 // device value 0–8
    @Published var brightnessAvailable = false
    var editingBrightness = false // suppress polling while the user drags the slider
    static let brightnessMaxLevel = 8 // device range is 0…8 (shown to the user as 1…9)
    /// Called on the main actor whenever the brightness changes via the hotkey or the glasses'
    /// own buttons, so the UI can flash the brightness HUD. Set by the app delegate.
    var onBrightnessChanged: (@MainActor () -> Void)?

    func refreshBrightness() {
        MCUService.shared.brightness { value in
            Task { @MainActor in
                if let value {
                    self.glassesBrightness = Double(value)
                    self.brightnessAvailable = true
                } else {
                    self.brightnessAvailable = false
                }
            }
        }
    }

    func applyBrightness() {
        MCUService.shared.setBrightness(Int(glassesBrightness.rounded())) { ok in
            if !ok {
                Task { @MainActor in self.statusMessage = "Setting brightness failed — glasses connected?" }
            }
        }
    }

    /// Step glasses brightness up/down by one (0–7), used by the ⌃⌥+brightness hotkey.
    func adjustBrightness(up: Bool) {
        guard brightnessAvailable else { return }
        glassesBrightness = min(Double(Self.brightnessMaxLevel), max(0, glassesBrightness + (up ? 1 : -1)))
        applyBrightness()
        onBrightnessChanged?()
    }

    // MARK: Stereo / SBS (experimental)

    @Published var stereoEnabled = false
    @Published var ipdMillimeters: Double = 63 {
        didSet { renderer?.ipd = Float(ipdMillimeters / 1000) }
    }
    private var glassesDisplayID: CGDirectDisplayID = 0
    private var lastOutputScreenID: CGDirectDisplayID = 0
    /// Display id order from the last OS-arrangement sync, to skip re-applying when unchanged.
    private var lastArrangementSignature: [String] = []
    /// Atlas mapping from the last wide-canvas build, used to place debug marker crosshairs.
    private var lastCanvasMapping: (aMin: Double, bMin: Double, pxH: Double, pxV: Double, w: Int, h: Int)?
    /// The user's OS display origins captured at AR start, restored on Stop so arranging the
    /// desktops to match the GUI doesn't permanently rearrange their physical setup.
    private var savedDisplayOrigins: [CGDirectDisplayID: CGPoint] = [:]

    var sbsModeAvailable: Bool {
        glassesDisplayID != 0 &&
        DisplayModeSwitcher.hasMode(displayID: glassesDisplayID, width: 3840, height: 1080)
    }

    /// Chosen glasses output refresh rate in Hz; 0 = Auto (the display's native max). Persisted.
    /// Defaults to 90: a sustainable rate under load (11.1ms budget vs 8.3ms at 120) so fewer
    /// frames miss their deadline, and the target the reprojection present loop is built around.
    @Published var glassesRefreshRate: Double =
        UserDefaults.standard.object(forKey: "glassesRefreshRate") as? Double ?? 90

    /// Render on a dedicated high-QoS thread (vs the main run loop) so rendering keeps scheduler
    /// priority over background processes on a busy machine. Persisted; rebuilds output on change.
    @Published var useDedicatedRenderThread: Bool =
        UserDefaults.standard.object(forKey: "useDedicatedRenderThread") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(useDedicatedRenderThread, forKey: "useDedicatedRenderThread")
            renderer?.useDedicatedRenderThread = useDedicatedRenderThread
            rebuildOutputIfActive()
        }
    }

    /// Tear down and rebuild the glasses output so a renderer flag change takes effect mid-AR.
    private func rebuildOutputIfActive() {
        guard arActive, let renderer else { return }
        switchingDisplayMode = true
        renderer.stopOutput()
        restartOutputOnGlasses(after: 0.4)
    }

    /// Glasses display id, resolving via the connected screen if AR hasn't set it yet.
    private var resolvedGlassesDisplayID: CGDirectDisplayID {
        glassesDisplayID != 0 ? glassesDisplayID : (glassesScreenID() ?? 0)
    }

    /// Refresh rates the glasses advertise at 1920×1080 (descending) — for the picker.
    func availableGlassesRefreshRates() -> [Double] {
        let id = resolvedGlassesDisplayID
        guard id != 0 else { return [] }
        return DisplayModeSwitcher.availableRefreshRates(id, width: 1920, height: 1080)
    }

    /// Set the glasses output refresh rate. Switches the *actual* macOS display mode so the panel
    /// genuinely runs at that rate (the render link then paces to it). 0 = Auto (native max). When
    /// AR is live the display link is torn down before the switch (a live link across a mode change
    /// crashes QuartzCore) and rebuilt after.
    func setGlassesRefreshRate(_ rate: Double) {
        glassesRefreshRate = rate
        UserDefaults.standard.set(rate, forKey: "glassesRefreshRate")
        let id = resolvedGlassesDisplayID
        guard id != 0 else { return }
        let target = rate > 0 ? rate : (availableGlassesRefreshRates().first ?? 120)
        let arState = arActive
        DebugLog.shared.log("setGlassesRefreshRate ask=\(rate) target=\(target)Hz id=\(id) ar=\(arState)")
        if arActive, let renderer {
            switchingDisplayMode = true
            renderer.stopOutput()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self else { return }
                DisplayModeSwitcher.switchTo(displayID: id, width: 1920, height: 1080, refresh: target)
                self.restartOutputOnGlasses(after: 0.6)
            }
        } else {
            DisplayModeSwitcher.switchTo(displayID: id, width: 1920, height: 1080, refresh: target)
        }
    }

    func setStereo(_ on: Bool) {
        let stereoLog = "setStereo(\(on)) arActive=\(arActive) sbsModeAvailable=\(sbsModeAvailable)"
        DebugLog.shared.log(stereoLog)
        guard let renderer, arActive, glassesDisplayID != 0 else {
            stereoEnabled = false
            return
        }
        // Tear the output (CAMetalDisplayLink) down BEFORE reconfiguring the display — a live
        // display link against a display whose mode changes underneath it crashes QuartzCore.
        switchingDisplayMode = true
        renderer.stopOutput()
        renderer.stereoEnabled = on
        stereoEnabled = on

        if on {
            MCUService.shared.setDisplayMode(.sbs3840x1080_60) { ok in
                Task { @MainActor in
                    if !ok { self.statusMessage = "Glasses didn't accept SBS mode" }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self else { return }
                let switched = DisplayModeSwitcher.switchTo(displayID: self.glassesDisplayID,
                                                            width: 3840, height: 1080)
                self.statusMessage = switched
                    ? "SBS stereo on (3840×1080)"
                    : "SBS rendering on, but no 3840×1080 macOS mode — image may be squished"
                DebugLog.shared.log("SBS on: macOS 3840x1080 switch=\(switched)")
                self.restartOutputOnGlasses(after: 1.0)
            }
        } else {
            DisplayModeSwitcher.switchTo(displayID: glassesDisplayID, width: 1920, height: 1080)
            MCUService.shared.setDisplayMode(.mono1080p60)
            statusMessage = "SBS stereo off"
            restartOutputOnGlasses(after: 1.0)
        }
    }

    /// Rebuild the AR output (and its display link) on the glasses once the display mode
    /// has settled after an SBS switch.
    private func restartOutputOnGlasses(after delay: Double, attempt: Int = 0) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.arActive, let renderer = self.renderer else {
                self?.switchingDisplayMode = false; return
            }
            // After a display-mode switch the screen list can stay stale for a while; retry
            // until the glasses reappear at the new mode instead of dropping the AR window.
            guard let screen = NSScreen.screens.first(where: {
                Self.screenDisplayID($0) == self.glassesDisplayID
            }) else {
                if attempt < 12 {
                    self.restartOutputOnGlasses(after: 0.3, attempt: attempt + 1)
                } else {
                    DebugLog.shared.log("restartOutput: glasses screen not found after retries")
                    self.switchingDisplayMode = false
                }
                return
            }
            renderer.startOutput(on: screen)
            self.applyConfiguredMirrors()
            self.updateCursorConfinement()
            DebugLog.shared.log("restartOutput: started on '\(screen.localizedName)' \(NSStringFromRect(screen.frame))")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.switchingDisplayMode = false }
        }
    }

    // MARK: Display mirroring

    /// True when any online display is mirroring another (e.g. the glasses arrived
    /// in macOS's default mirror mode instead of extending the desktop).
    @Published var mirroringActive = false
    @Published var hasScreenRecordingPermission = CGPreflightScreenCaptureAccess()
    @Published var hasAccessibilityPermission = BrightnessHotKey.accessibilityTrusted(prompt: false)
    @Published var hasMicrophonePermission = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized

    /// Selected mic, shared by recording AND voice: "" = system default, else an AVCaptureDevice
    /// uniqueID (the same string CoreAudio uses as the device UID).
    @Published var selectedMicID: String = UserDefaults.standard.string(forKey: "micDeviceID") ?? "" {
        didSet {
            UserDefaults.standard.set(selectedMicID, forKey: "micDeviceID")
            recorder.preferredMicID = selectedMicID.isEmpty ? nil : selectedMicID
            voice.inputDeviceUID = selectedMicID.isEmpty ? nil : selectedMicID
            if voiceEnabled, voiceMode == .wakeWord { applyVoiceMode() }   // restart on the new mic
        }
    }

    /// Include the Mac's system output audio (meeting voices, music, app SFX) in recordings, mixed
    /// with the mic. Uses ScreenCaptureKit (the Screen Recording permission we already hold).
    @Published var recordSystemAudio: Bool = UserDefaults.standard.bool(forKey: "recordSystemAudio") {
        didSet { UserDefaults.standard.set(recordSystemAudio, forKey: "recordSystemAudio")
                 recorder.recordSystemAudio = recordSystemAudio }
    }

    /// Available audio input devices, plus the implicit "System default" first.
    func availableMicrophones() -> [(id: String, name: String)] {
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
        return [("", "System default")] + session.devices.map { ($0.uniqueID, $0.localizedName) }
    }

    func requestMicrophonePermission() {
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            Task { @MainActor in self?.hasMicrophonePermission = granted }
        }
        statusMessage = "Allow Microphone in the prompt (or Privacy settings)"
    }

    /// Refresh cached permission flags off the main thread. CGPreflightScreenCaptureAccess does
    /// synchronous XPC (tens of ms) — calling it inline on the 0.5s stats tick starved the render
    /// display link. Runs the checks on a background queue and publishes the results back.
    func refreshPermissions() {
        DispatchQueue.global(qos: .utility).async {
            let screen = CGPreflightScreenCaptureAccess()
            let ax = BrightnessHotKey.accessibilityTrusted(prompt: false)
            let mic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            let speech = SFSpeechRecognizer.authorizationStatus() == .authorized
            Task { @MainActor [weak self] in
                self?.hasScreenRecordingPermission = screen
                self?.hasAccessibilityPermission = ax
                self?.hasMicrophonePermission = mic
                self?.hasSpeechPermission = speech
            }
        }
    }

    /// Trigger the Screen Recording system prompt (allow/deny). On a first request the OS shows its
    /// dialog; once the user has answered once it never reappears, so the only way back is the
    /// Settings pane — open it for them in that case rather than leaving a dead "Grant…" button.
    func requestScreenRecordingPermission() {
        if !CGRequestScreenCaptureAccess() {
            statusMessage = "Allow Screen Recording in the prompt (or System Settings), then relaunch"
            openScreenRecordingSettings()
        }
        refreshPermissions()
    }

    /// Open System Settings ▸ Privacy & Security ▸ Screen Recording.
    private func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Open System Settings ▸ Accessibility ▸ Spoken Content, where TTS voices are downloaded (via
    /// "Manage Voices…"). Voices can't be fetched programmatically — this is the only path. Falls back
    /// to the Accessibility pane root if the specific anchor isn't recognised on this macOS version.
    func openSpokenContentSettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.preference.universalaccess?SpokenContent",
            "x-apple.systempreferences:com.apple.preference.universalaccess",
        ]
        for s in candidates where URL(string: s).map({ NSWorkspace.shared.open($0) }) == true { return }
    }

    /// AR capture (ScreenCaptureKit) hard-requires Screen Recording. Without it, capture delivers no
    /// frames and the user is dropped into a black, frozen "space" they can only force-quit. So AR
    /// start is gated on the permission up front: if it's missing we surface the prompt, jump to the
    /// in-app Permissions page, open the Settings pane, and leave actionable guidance — rather than
    /// starting a session that can never render.
    @discardableResult
    func ensureScreenRecordingPermission() -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        _ = CGRequestScreenCaptureAccess() // first run shows the OS dialog and registers the app
        refreshPermissions()
        pendingSettingsTab = .permissions
        statusMessage = "Screen Recording is required for AR. Turn on “AR Workspace Manager” under "
            + "System Settings ▸ Privacy & Security ▸ Screen Recording, then relaunch and Start AR."
        openScreenRecordingSettings()
        return false
    }

    /// Ask for Screen Recording up front, at launch, so it's sorted before the user ever reaches
    /// Start AR (AR can't capture without it). On first launch this shows the OS dialog immediately;
    /// once the choice is made it's a no-op. Unlike the Start-AR gate it does NOT force System
    /// Settings open, so it isn't intrusive on every launch while still surfacing the requirement.
    func requestScreenRecordingAtLaunch() {
        guard !CGPreflightScreenCaptureAccess() else { return }
        _ = CGRequestScreenCaptureAccess()
        refreshPermissions()
        pendingSettingsTab = .permissions
        statusMessage = "AR needs Screen Recording. Allow “AR Workspace Manager” (System Settings ▸ "
            + "Privacy & Security ▸ Screen Recording), then relaunch — grant it now so Start AR just works."
    }

    /// One-series glasses (One / One Pro / One S) have onboard spatial display modes (Anchor, Wide,
    /// Side-view) driven by the X1 chip. Those anchor/track the image themselves, which collides with
    /// this app's own head-tracked rendering — two trackers fight and the screen drifts opposite your
    /// head. The glasses must be in the plain flat "Follow" mode. Warn before entering AR (calling out
    /// the 3840×1080 Wide mode when we can see it). Returns true to proceed, false to cancel.
    private func confirmOneSeriesFlatMode(on screen: NSScreen) -> Bool {
        guard IMUService.shared.usingNetworkIMU else { return true } // not a One-series device
        if UserDefaults.standard.bool(forKey: "suppressOneSpatialWarning") { return true }

        let bounds = CGDisplayBounds(Self.screenDisplayID(screen))
        // The onboard Wide/anchored mode is the 32:9 ultrawide (3840×1080 ≈ 3.56:1) — key off the
        // aspect ratio, not width, so a 16:9 4K (3840×2160) flat mode isn't mistaken for it.
        let aspect = bounds.height > 0 ? bounds.width / bounds.height : 0
        let wideMode = aspect >= 3.0

        let alert = NSAlert()
        // We can't read the One series' onboard display mode from the host, so we can't confirm
        // Follow mode positively — only flag the Wide/Anchor case when we can see its ultrawide
        // resolution. When nothing looks wrong, keep this informational rather than alarming.
        alert.alertStyle = wideMode ? .warning : .informational
        alert.messageText = wideMode
            ? "Turn off the glasses' Wide / Anchor mode first"
            : "If your glasses are already in flat “Follow” mode, you're good to go"
        alert.informativeText = wideMode
            ? "Your XREAL One is showing a \(Int(bounds.width))×\(Int(bounds.height)) ultrawide — that's its "
              + "onboard Wide (anchored) mode. The One series can anchor the screen in space with its own X1 "
              + "chip, and this app does its own head-tracked anchoring, so with Anchor/Wide on the two "
              + "trackers fight and the screen drifts opposite your head.\n\nOn the glasses, switch to the "
              + "plain flat 1920×1080 “Follow” display mode (their button menu), then start AR."
            : "The One series can also anchor the screen in space with its own X1 chip, which would fight "
              + "this app's head-tracked anchoring. This app can't read the glasses' current mode, so it "
              + "can't check for you.\n\nIf the screen drifts opposite your head after starting, switch the "
              + "glasses to their plain flat “Follow” display mode (their button menu)."
        alert.addButton(withTitle: "Start anyway")
        alert.addButton(withTitle: "Cancel")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Don't warn me again"

        let response = alert.runModal()
        if alert.suppressionButton?.state == .on {
            UserDefaults.standard.set(true, forKey: "suppressOneSpatialWarning")
        }
        return response == .alertFirstButtonReturn // "Start anyway"
    }

    /// AR expects the glasses to be an EXTENDED display next to your Mac screen — the cursor, menu
    /// bar and windows live on the Mac, the glasses show the AR scene. If the glasses are your main
    /// or only display (e.g. MacBook lid closed), the pointer has nowhere to go and can lock up.
    /// Warn and point the user at Display settings. Returns true to proceed, false to cancel.
    private func confirmGlassesExtendedDisplay(on screen: NSScreen) -> Bool {
        let id = Self.screenDisplayID(screen)
        let virtualIDs = Set(virtualDisplays.active.values.map { $0.displayID })
        let physicalCount = Self.onlineDisplayIDs().filter { !virtualIDs.contains($0) }.count
        let glassesAreMain = CGDisplayIsMain(id) != 0
        guard glassesAreMain || physicalCount <= 1 else { return true } // already extended — fine
        if UserDefaults.standard.bool(forKey: "suppressGlassesMainWarning") { return true }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Set the glasses as an extended display"
        alert.informativeText = (physicalCount <= 1
            ? "The glasses are your only display (headless Mac like a Mac mini, or a closed MacBook "
              + "lid). AR will keep the cursor on the virtual screens, but the menu bar and Dock live "
              + "on the glasses' base desktop and can be hard to reach. For the smoothest setup add a "
              + "second screen and set the glasses as Extended — otherwise you can carry on."
            : "The glasses are set as your main display, so the cursor and menu bar live on them "
              + "rather than your Mac screen. In System Settings ▸ Displays, make your Mac's screen "
              + "the main display and arrange the glasses as Extended.")
        alert.addButton(withTitle: "Open Display Settings")
        alert.addButton(withTitle: "Start anyway")
        alert.addButton(withTitle: "Cancel")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Don't warn me again"

        let r = alert.runModal()
        if alert.suppressionButton?.state == .on {
            UserDefaults.standard.set(true, forKey: "suppressGlassesMainWarning")
        }
        if r == .alertFirstButtonReturn {
            if let u = URL(string: "x-apple.systempreferences:com.apple.preference.displays") {
                NSWorkspace.shared.open(u)
            }
            return false // let them fix the arrangement first
        }
        return r == .alertSecondButtonReturn // "Start anyway"
    }

    /// Trigger the Accessibility system prompt (needed for the ⌃⌥+brightness keys).
    func requestAccessibilityPermission() {
        _ = BrightnessHotKey.accessibilityTrusted(prompt: true) // shows the allow/deny dialog
        statusMessage = "Allow Accessibility in the prompt, then relaunch for ⌃⌥+brightness"
        refreshPermissions()
    }

    /// Physical displays we deliberately mirror onto a virtual screen — excluded from the
    /// "a display is mirroring" warning, which is only about the glasses arriving mirrored.
    private var intentionalMirrors: Set<CGDirectDisplayID> = []

    func refreshMirroringState() {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &count)
        mirroringActive = ids.prefix(Int(count)).contains {
            CGDisplayMirrorsDisplay($0) != kCGNullDirectDisplay && !intentionalMirrors.contains($0)
        }
    }

    // MARK: Virtual → virtual mirroring (AR-only: a screen shows another screen's content)

    /// The capture a screen should render: its mirror source's capture if it mirrors another
    /// virtual screen, otherwise its own.
    private func captureForConfig(_ config: VirtualScreenConfig) -> CaptureSource? {
        captures[config.mirrorOfVirtual ?? config.id]
    }

    /// Virtual screens `screenID` may mirror: other virtual screens that aren't themselves
    /// mirrors (no chains) and aren't this screen.
    func virtualMirrorTargets(for screenID: UUID) -> [(id: UUID, name: String)] {
        guard let ws = workspaceStore.activeWorkspace else { return [] }
        return ws.virtualScreens
            .filter { $0.id != screenID && $0.mirrorOfVirtual == nil }
            .map { ($0.id, $0.name) }
    }

    /// Set (or clear) which virtual screen this one mirrors. Applies live without a full restart:
    /// turning mirroring on drops the screen's own virtual display; turning it off recreates one.
    func setVirtualMirror(screenID: UUID, sourceID: UUID?) {
        guard var ws = workspaceStore.activeWorkspace,
              let i = ws.virtualScreens.firstIndex(where: { $0.id == screenID }) else { return }
        // Guard against chains: only non-mirror screens are valid sources.
        if let sourceID, ws.virtualScreens.first(where: { $0.id == sourceID })?.mirrorOfVirtual != nil {
            return
        }
        ws.virtualScreens[i].mirrorOfVirtual = sourceID
        if sourceID != nil {
            ws.virtualScreens[i].mirrorToPhysical = nil      // a mirror has no display to mirror out
            // Clear any screens that were mirroring this one — it can no longer be a source.
            for j in ws.virtualScreens.indices where ws.virtualScreens[j].mirrorOfVirtual == screenID {
                ws.virtualScreens[j].mirrorOfVirtual = nil
            }
        }
        workspaceStore.activeWorkspace = ws
        workspaceStore.save()
        objectWillChange.send()

        guard arActive else { return }
        let cfg = ws.virtualScreens[i]
        if sourceID != nil {
            // Became a mirror: tear down its own display + capture.
            if let cap = captures[cfg.id] {
                captures.removeValue(forKey: cfg.id)
                Task { await cap.stop() }
            }
            virtualDisplays.destroy(cfg.id)
        } else if captures[cfg.id] == nil {
            // Became a normal screen: give it back its own display + capture.
            if let displayID = virtualDisplays.create(cfg) ?? nil, displayID != glassesDisplayID {
                _ = makeCapture(config: cfg, captureDisplayID: displayID)
            }
        }
        liveUpdateScreens()
    }

    // MARK: Virtual → physical mirroring

    /// Physical displays a virtual screen can be mirrored onto (excludes glasses + virtuals).
    func mirrorTargets() -> [(uuid: String, name: String)] {
        let virtualIDs = Set(virtualDisplays.active.values.map { $0.displayID })
        return NSScreen.screens.compactMap { screen in
            let id = Self.screenDisplayID(screen)
            guard id != glassesDisplayID, !virtualIDs.contains(id),
                  let uuid = Self.displayUUIDString(id) else { return nil }
            return (uuid, screen.localizedName)
        }
    }

    /// Persist the mirror choice on the screen config and apply it live if AR is running.
    func setMirrorTarget(screenID: UUID, physicalUUID: String?) {
        guard var ws = workspaceStore.activeWorkspace,
              let i = ws.virtualScreens.firstIndex(where: { $0.id == screenID }) else { return }
        ws.virtualScreens[i].mirrorToPhysical = physicalUUID
        workspaceStore.activeWorkspace = ws
        workspaceStore.save()
        objectWillChange.send()
        applyMirror(for: ws.virtualScreens[i])
    }

    /// All currently-online display IDs (mirror slaves included — these collapse into a
    /// single NSScreen, so NSScreen.screens can't be used to find/break mirrors).
    private static func onlineDisplayIDs() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        CGGetOnlineDisplayList(32, &ids, &count)
        return Array(ids.prefix(Int(count)))
    }

    /// Make the configured physical display mirror this virtual screen (or clear it).
    private func applyMirror(for config: VirtualScreenConfig) {
        guard arActive, let vid = virtualDisplays.displayID(for: config.id) else { return }
        var configRef: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configRef) == .success, let configRef else { return }
        // Clear any display currently mirroring this virtual one (iterate real display IDs).
        for id in Self.onlineDisplayIDs() where CGDisplayMirrorsDisplay(id) == vid {
            CGConfigureDisplayMirrorOfDisplay(configRef, id, kCGNullDirectDisplay)
            intentionalMirrors.remove(id)
        }
        if let uuid = config.mirrorToPhysical,
           let physicalID = Self.resolvePhysicalDisplay(uuidString: uuid),
           physicalID != glassesDisplayID {
            CGConfigureDisplayMirrorOfDisplay(configRef, physicalID, vid)
            intentionalMirrors.insert(physicalID)
        }
        CGCompleteDisplayConfiguration(configRef, .permanently)
        refreshMirroringState()
    }

    /// Reconcile mirroring at session start: macOS persists and auto-restores mirrors for
    /// our (stable-identity) virtual displays, so first break *every* mirror onto a virtual
    /// display, then apply only the ones the workspace says should be on.
    private func applyConfiguredMirrors() {
        let virtualIDs = Set(virtualDisplays.active.values.map { $0.displayID })
        guard !virtualIDs.isEmpty else { return }

        var configRef: CGDisplayConfigRef?
        if CGBeginDisplayConfiguration(&configRef) == .success, let configRef {
            var changed = false
            for id in Self.onlineDisplayIDs() where virtualIDs.contains(CGDisplayMirrorsDisplay(id)) {
                CGConfigureDisplayMirrorOfDisplay(configRef, id, kCGNullDirectDisplay)
                intentionalMirrors.remove(id)
                changed = true
            }
            if changed { CGCompleteDisplayConfiguration(configRef, .permanently) }
            else { CGCancelDisplayConfiguration(configRef) }
        }

        if let ws = workspaceStore.activeWorkspace {
            for config in ws.virtualScreens where config.mirrorToPhysical != nil {
                applyMirror(for: config)
            }
        }
        // macOS may also restore a remembered glasses→physical mirror when our virtual displays
        // appear; the glasses must stay an extended display for AR output.
        unmirrorGlassesIfNeeded()
        refreshMirroringState()
    }

    /// If the AR output display is online but mirroring another display (or being mirrored onto),
    /// break that mirror so it's an extended desktop again. Saved `.permanently` so macOS stops
    /// restoring the mirrored arrangement for this display set. Returns true if it changed anything.
    @discardableResult
    func unmirrorGlassesIfNeeded() -> Bool {
        let gid = glassesDisplayID
        guard gid != 0 else { return false }
        let online = Self.onlineDisplayIDs()
        guard online.contains(gid) else { return false }
        // Glasses as the mirror slave, or another (non-intentional) display mirroring the glasses.
        let toBreak = online.filter { id in
            (id == gid && CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay)
                || (id != gid && CGDisplayMirrorsDisplay(id) == gid && !intentionalMirrors.contains(id))
        }
        guard !toBreak.isEmpty else { return false }
        var configRef: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configRef) == .success, let configRef else { return false }
        for id in toBreak { CGConfigureDisplayMirrorOfDisplay(configRef, id, kCGNullDirectDisplay) }
        CGCompleteDisplayConfiguration(configRef, .permanently)
        refreshMirroringState()
        return true
    }

    /// Break all mirroring so every display (glasses included) is an extended desktop.
    /// Returns true if the configuration was changed (the screen list will rebuild async).
    @discardableResult
    func stopMirroring() -> Bool {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &count)
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return false }
        var changed = false
        for id in ids.prefix(Int(count)) where CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay {
            CGConfigureDisplayMirrorOfDisplay(config, id, kCGNullDirectDisplay)
            changed = true
        }
        if changed {
            CGCompleteDisplayConfiguration(config, .permanently)
            statusMessage = "Mirroring disabled — displays are now extended"
        } else {
            CGCancelDisplayConfiguration(config)
        }
        refreshMirroringState()
        return changed
    }

    // MARK: Output screen selection

    /// The glasses show up as an external display named like "Air"; otherwise any
    /// non-main external screen works as a stand-in for testing.
    var candidateOutputScreens: [NSScreen] {
        NSScreen.screens.filter { $0 != NSScreen.main || NSScreen.screens.count == 1 }
    }

    static func screenDisplayID(_ screen: NSScreen) -> CGDirectDisplayID {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) ?? 0
    }

    /// The display AR is currently rendering to (the glasses), if a session is active.
    var arOutputDisplayID: CGDirectDisplayID? { arActive ? glassesDisplayID : nil }

    /// True when the glasses are the main display or the only physical display (e.g. MacBook lid
    /// closed) — there's no separate Mac screen to hold the cursor. Confining the pointer "off the
    /// glasses" then has nowhere to send it and HARD-LOCKS it, so we must not confine in that case.
    private func glassesAreMainOrOnlyDisplay() -> Bool {
        guard glassesDisplayID != 0 else { return false }
        if CGDisplayIsMain(glassesDisplayID) != 0 { return true }
        let virtualIDs = Set(virtualDisplays.active.values.map { $0.displayID })
        let physical = Self.onlineDisplayIDs().filter { !virtualIDs.contains($0) }
        return physical.count <= 1
    }

    private func updateCursorConfinement() {
        guard arActive, confineCursor else { cursorConfiner.stop(); return }
        // Focused: confine the cursor INSIDE the focused display. Otherwise keep it OFF the glasses —
        // but never when the glasses are the main/only display (nowhere to send the cursor → lock).
        if let id = focusedScreenID, let displayID = displayID(forScreenID: id), displayID != 0 {
            cursorConfiner.start(mode: .confineTo(displayID))
        } else if glassesAreMainOrOnlyDisplay() {
            // Headless / glasses-only (e.g. Mac mini, or a closed-lid MacBook): there's no separate
            // Mac screen, so keep the cursor on the virtual AR screens instead of "off the glasses"
            // (which would have nowhere to go and lock). If no virtual screens exist yet, leave the
            // cursor free rather than trap it.
            let virtualIDs = Set(virtualDisplays.active.values.map { $0.displayID })
            if !virtualIDs.isEmpty {
                cursorConfiner.start(mode: .confineToDisplays(virtualIDs))
            } else {
                cursorConfiner.stop()
            }
        } else if glassesDisplayID != 0 {
            cursorConfiner.start(mode: .offDisplay(glassesDisplayID))
        } else {
            cursorConfiner.stop()
        }
    }

    /// The macOS display ID an AR screen (by config id) currently maps to — virtual or physical.
    private func displayID(forScreenID id: UUID) -> CGDirectDisplayID? {
        if let d = virtualDisplays.displayID(for: id) { return d }
        if let ws = workspaceStore.activeWorkspace,
           let entry = ws.physicalInAR.first(where: { $0.value.id == id }) {
            return Self.resolvePhysicalDisplay(uuidString: entry.key)
        }
        return nil
    }

    /// Pick the screen whose centre is closest to the head's forward direction.
    private func updateLookedAtScreen() {
        let best = lookedAtConfig()
        let id = best?.id, name = best?.name
        if id != lookedAtScreenID { lookedAtScreenID = id; lookedAtScreenName = name }
    }

    /// The screen config the gaze (head forward) is nearest the centre of, within ~30°.
    /// Shared by the live "looking at" readout and the on-demand gaze-coordinate snapshot.
    private func lookedAtConfig() -> VirtualScreenConfig? {
        guard arActive, let ws = workspaceStore.activeWorkspace else { return nil }
        let head = IMUService.shared.poseStore.latest().orientation
        let worldForward = simd_normalize(head.act(SIMD3<Float>(0, 0, -1)))
        let viewForward = SIMD3<Float>(0, 0, -1) // floating screens live in view space

        let screens = ws.virtualScreens.filter { $0.showInAR } + ws.physicalInAR.values.filter { $0.showInAR }
        var best: VirtualScreenConfig?
        var bestDot: Float = -1
        for s in screens {
            let qYaw = simd_quatf(angle: Float(s.yawDegrees * .pi / 180), axis: SIMD3(0, 1, 0))
            let qPitch = simd_quatf(angle: Float(s.pitchDegrees * .pi / 180), axis: SIMD3(1, 0, 0))
            let dir = simd_normalize((qYaw * qPitch).act(SIMD3<Float>(0, 0, -1)))
            // Floating screens are fixed in view space; compare to the view forward instead.
            let d = simd_dot(s.placement == .floating ? viewForward : worldForward, dir)
            if d > bestDot { bestDot = d; best = s }
        }
        // Only count it as "looking at" within ~30° of the screen centre.
        return bestDot < cosf(30 * .pi / 180) ? nil : best
    }

    /// Where on the looked-at screen the gaze lands, computed on demand (e.g. when the cursor-info
    /// popup opens). Intentionally NOT a live @Published value — writing one every IMU tick would
    /// re-render the Control Panel each frame and bring back the head-tracking judder. The hit is
    /// the head-forward ray (no eye tracking) intersected with the screen's surface, in pixels.
    func currentGaze() -> GazeReadout? {
        guard let s = lookedAtConfig() else { return nil }
        let gaze: SIMD3<Float>
        if s.placement == .floating {
            gaze = SIMD3<Float>(0, 0, -1)
        } else {
            let head = IMUService.shared.poseStore.latest().orientation
            gaze = simd_normalize(head.act(SIMD3<Float>(0, 0, -1)))
        }
        // Rotate the gaze into the screen's local frame (undo its yaw/pitch placement).
        let qYaw = simd_quatf(angle: Float(s.yawDegrees * .pi / 180), axis: SIMD3(0, 1, 0))
        let qPitch = simd_quatf(angle: Float(s.pitchDegrees * .pi / 180), axis: SIMD3(1, 0, 0))
        let localDir = simd_normalize((qYaw * qPitch).inverse.act(gaze))
        guard localDir.z < -1e-4 else { return nil } // gaze pointing away from the surface

        // Geometry must match sceneScreen(config:capture:): ~1.6m per 1920px at scale 1.
        let widthMeters = Float(s.width) / 1920.0 * 1.6 * Float(s.scale)
        let aspect = Float(s.width) / Float(max(1, s.height))
        let heightMeters = widthMeters / max(0.0001, aspect)
        let distance = Float(s.distanceMeters)

        // Horizontal: angular mapping when curved (matches the mesh's arc), exact flat-plane
        // intersection otherwise. Vertical surface is always flat, so intersect the z=-distance plane.
        let arcPerUnit: Float = 30 * .pi / 180
        let thetaX = (s.autoCurveH ? widthMeters / distance : Float(s.curvatureRadius) * arcPerUnit)
        let azimuth = atan2(localDir.x, -localDir.z)
        let u: Float = thetaX > 0.001 ? (0.5 + azimuth / thetaX)
                                      : (0.5 + distance * tanf(azimuth) / widthMeters)
        let t = distance / (-localDir.z)
        let v = 0.5 - (localDir.y * t) / heightMeters

        let offScreen = u < 0 || u > 1 || v < 0 || v > 1
        let px = CGFloat(min(1, max(0, u))) * CGFloat(s.width)
        let py = CGFloat(min(1, max(0, v))) * CGFloat(s.height)
        return GazeReadout(screenName: s.name,
                           displayID: displayID(forConfig: s),
                           pixel: CGPoint(x: px.rounded(), y: py.rounded()),
                           screenSize: CGSize(width: s.width, height: s.height),
                           offScreen: offScreen)
    }

    /// Warp the mouse cursor to where the user is looking — the gaze point on the looked-at AR
    /// screen (⌃⌥X). No-op if AR is off or the gaze isn't on a screen. The looked-at screens are
    /// virtual/physical displays the OS knows as monitors (not the glasses output), so the cursor
    /// lives there normally and the confiner won't yank it back.
    @discardableResult
    func moveCursorToGaze() -> Bool {
        guard let gaze = currentGaze(), gaze.displayID != 0,
              gaze.screenSize.width > 0, gaze.screenSize.height > 0 else {
            DebugLog.shared.log("moveCursorToGaze: no gaze target")
            return false
        }
        // gaze.pixel is top-left pixels on that screen; CGDisplayBounds is top-left global points.
        let bounds = CGDisplayBounds(gaze.displayID)
        let u = gaze.pixel.x / gaze.screenSize.width
        let v = gaze.pixel.y / gaze.screenSize.height
        let target = CGPoint(x: bounds.origin.x + u * bounds.width,
                             y: bounds.origin.y + v * bounds.height)
        CGWarpMouseCursorPosition(target)
        CGAssociateMouseAndMouseCursorPosition(1) // resync hardware delta after the warp
        let name = gaze.screenName
        DebugLog.shared.log(String(format: "moveCursorToGaze: '%@' px(%.0f,%.0f) -> global(%.0f,%.0f)",
                                   name, gaze.pixel.x, gaze.pixel.y, target.x, target.y))
        return true
    }

    /// The app-level (possibly renamed) screen name for a display, if it maps to an AR screen
    /// config. The OS display name only picks up a rename on the next AR start, so the cursor-info
    /// popup uses this to show the current name for the screen the cursor is on.
    func configName(forDisplayID displayID: CGDirectDisplayID) -> String? {
        guard displayID != 0, let ws = workspaceStore.activeWorkspace else { return nil }
        if let entry = virtualDisplays.active.first(where: { $0.value.displayID == displayID }) {
            return ws.virtualScreens.first { $0.id == entry.key }?.name
        }
        for (uuid, cfg) in ws.physicalInAR {
            if Self.resolvePhysicalDisplay(uuidString: uuid) == displayID { return cfg.name }
        }
        return nil
    }

    /// The macOS display ID a screen config currently maps to (virtual or physical), or 0.
    private func displayID(forConfig s: VirtualScreenConfig) -> CGDirectDisplayID {
        if let d = virtualDisplays.displayID(for: s.id) { return d }
        if let entry = workspaceStore.activeWorkspace?.physicalInAR.first(where: { $0.value.id == s.id }) {
            return Self.resolvePhysicalDisplay(uuidString: entry.key) ?? 0
        }
        return 0
    }

    /// Direction from the eye to the mouse cursor in AR space, relative to where the head is
    /// pointing now (so a popup arrow can show which way to turn to find the cursor). `u`/`v` are
    /// the cursor's fractional position on its display (top-left origin). On-demand, like the gaze
    /// readout — no live @Published writes. Returns nil if AR is off or the cursor isn't on an AR
    /// screen.
    func cursorDirection(onDisplayID displayID: CGDirectDisplayID, u: Double, v: Double) -> CursorDirection? {
        guard arActive, displayID != 0, let ws = workspaceStore.activeWorkspace else { return nil }

        // Map the display under the cursor to its AR screen config.
        var config: VirtualScreenConfig?
        if let entry = virtualDisplays.active.first(where: { $0.value.displayID == displayID }) {
            config = ws.virtualScreens.first { $0.id == entry.key }
        }
        if config == nil {
            for (uuid, cfg) in ws.physicalInAR where cfg.showInAR {
                if Self.resolvePhysicalDisplay(uuidString: uuid) == displayID { config = cfg; break }
            }
        }
        guard let s = config else { return nil }

        // Cursor's 3D position on that screen — the inverse of currentGaze()'s pixel mapping.
        let widthMeters = Float(s.width) / 1920.0 * 1.6 * Float(s.scale)
        let aspect = Float(s.width) / Float(max(1, s.height))
        let heightMeters = widthMeters / max(0.0001, aspect)
        let distance = Float(s.distanceMeters)
        let arcPerUnit: Float = 30 * .pi / 180
        let thetaX = (s.autoCurveH ? widthMeters / distance : Float(s.curvatureRadius) * arcPerUnit)
        let uu = Float(u), vv = Float(v)
        var localX: Float
        var zDev: Float = 0
        if thetaX > 0.001 {
            let ax = (uu - 0.5) * thetaX
            let rX = widthMeters / thetaX
            localX = sinf(ax) * rX
            zDev = rX * (1 - cosf(ax))
        } else {
            localX = (uu - 0.5) * widthMeters
        }
        let localY = (0.5 - vv) * heightMeters
        let local = SIMD3<Float>(localX, localY, -distance + zDev)
        let qYaw = simd_quatf(angle: Float(s.yawDegrees * .pi / 180), axis: SIMD3(0, 1, 0))
        let qPitch = simd_quatf(angle: Float(s.pitchDegrees * .pi / 180), axis: SIMD3(1, 0, 0))
        let world = (qYaw * qPitch).act(local)

        // Direction in head/view space (floating screens already live in view space).
        let viewDir: SIMD3<Float>
        if s.placement == .floating {
            viewDir = simd_normalize(world)
        } else {
            let head = IMUService.shared.poseStore.latest().orientation
            viewDir = simd_normalize(head.inverse.act(world))
        }
        let azimuth = atan2(viewDir.x, -viewDir.z)        // + = right
        let elevation = asin(max(-1, min(1, viewDir.y)))  // + = up
        let centered = abs(azimuth) < (2 * .pi / 180) && abs(elevation) < (2 * .pi / 180)
        return CursorDirection(azimuthDeg: Double(azimuth) * 180 / .pi,
                               elevationDeg: Double(elevation) * 180 / .pi,
                               angleRadians: atan2(Double(azimuth), Double(elevation)),
                               centered: centered)
    }

    /// The display that looks like the XREAL glasses, if currently connected.
    func glassesScreenID() -> CGDirectDisplayID? {
        for screen in NSScreen.screens {
            let name = screen.localizedName.lowercased()
            if name.contains("air") || name.contains("xreal") || name.contains("nreal") {
                return Self.screenDisplayID(screen)
            }
        }
        return nil
    }

    // MARK: AR session

    /// UI-friendly AR toggle: stop if running, else start on the glasses (or the first non-main
    /// display as a stand-in). Used by the control-panel top bar / sidebar.
    /// Name of the active workspace, for the panel's top bar / sidebar.
    var activeWorkspaceName: String { workspaceStore.activeWorkspace?.name ?? "—" }

    func toggleAR() {
        if arActive { stopAR(); return }
        let id = glassesScreenID()
            ?? NSScreen.screens.first(where: { $0 != NSScreen.main }).map { Self.screenDisplayID($0) }
        if let id, let screen = NSScreen.screens.first(where: { Self.screenDisplayID($0) == id }) {
            startAR(on: screen)
        } else {
            statusMessage = "No glasses / output display found"
        }
    }

    func startAR(on screen: NSScreen) {
        guard !arActive else { return }
        // Screen Recording is mandatory for capture — gate here so we never reconfigure displays or
        // open a black, un-quittable AR session when the permission is missing.
        guard ensureScreenRecordingPermission() else { return }
        // One-series: the IMU's physical mount tilt varies per model, so head-turns couple into roll
        // until it's measured. Require a (worn, level) calibration on first use of an uncalibrated
        // device, then resume starting AR on the same screen. Air glasses need no mount correction.
        // Done before the flat-mode/extended-display prompts so those only appear once (on re-entry).
        if IMUService.shared.usingNetworkIMU, !IMUService.shared.hasMountCalibration {
            requestCalibration(firstUse: true) { [weak self] in self?.startAR(on: screen) }
            return
        }
        // XREAL One series: the glasses' own X1 spatial modes (Anchor / Wide) double-track against
        // this app. Warn before entering AR so the user can switch to flat "Follow" mode first.
        guard confirmOneSeriesFlatMode(on: screen) else { return }
        // The glasses must be an EXTENDED display (cursor/menubar/windows live on the Mac screen).
        // If they're the main/only display, warn — the pointer can get stuck with nowhere to go.
        guard confirmGlassesExtendedDisplay(on: screen) else { return }
        let targetID = Self.screenDisplayID(screen)
        let targetName = screen.localizedName

        // Glasses must be an extended display. If we just broke mirroring, the screen
        // list rebuilds asynchronously and `screen` is stale — wait, then re-resolve.
        if stopMirroring() {
            statusMessage = "Reconfiguring displays…"
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                guard let self else { return }
                let resolved = NSScreen.screens.first { Self.screenDisplayID($0) == targetID }
                    ?? NSScreen.screens.first { $0.localizedName == targetName }
                    ?? NSScreen.screens.first { $0 != NSScreen.main }
                if let resolved {
                    self.beginAR(on: resolved)
                } else {
                    self.statusMessage = "Couldn't find output screen after un-mirroring — pick it again"
                }
            }
            return
        }
        beginAR(on: screen)
    }

    private func beginAR(on screen: NSScreen, settled: Bool = false) {
        guard let renderer, !arActive else { return }
        // Display creation on a busy ColorSync daemon is the wedge trigger — wait for a valley
        // first (bounded; instant when the daemon is idle, which is the common case).
        if !settled {
            withColorSyncSettle("AR start",
                                toast: "Starting AR — waiting for the display service to settle…",
                                onWait: { [weak self] in
                self?.statusMessage = "Waiting for the display service to settle…"
            }) { [weak self] in self?.beginAR(on: screen, settled: true) }
            return
        }

        let outputDisplayID = Self.screenDisplayID(screen)
        glassesDisplayID = outputDisplayID
        lastOutputScreenID = outputDisplayID
        // Snapshot the user's current OS display arrangement so we can restore it on Stop —
        // we're about to move real monitors to match the GUI ("move everything").
        snapshotDisplayArrangement()
        // Make sure every connected monitor is in the layout (the main display anchors the OS
        // arrangement). (Re-reads the workspace below in case this adds entries.)
        syncPhysicalMonitors()
        guard let workspace = workspaceStore.activeWorkspace else { return }
        let dsNow = SystemHealth.processCPU(matching: ["colorsync.displayservices"]).first?.cpu ?? 0
        DebugLog.shared.log("beginAR on '\(screen.localizedName)' id=\(outputDisplayID) frame=\(NSStringFromRect(screen.frame)) colorsync=\(Int(dsNow))%")

        // 1. Create virtual displays for the workspace. Mirror screens get no display of their
        //    own — they reuse their source screen's capture (added after sources exist).
        var pairs: [(config: VirtualScreenConfig, capture: CaptureSource)] = []
        for config in workspace.virtualScreens where config.showInAR && config.mirrorOfVirtual == nil {
            guard let displayID = virtualDisplays.create(config) ?? nil else {
                statusMessage = "CGVirtualDisplay unavailable — \(config.name) skipped"
                continue
            }
            guard displayID != outputDisplayID else { continue } // never capture the glasses display
            pairs.append((config, makeCapture(config: config, captureDisplayID: displayID)))
        }
        for config in workspace.virtualScreens where config.showInAR && config.mirrorOfVirtual != nil {
            if let capture = captureForConfig(config) { pairs.append((config, capture)) }
        }

        // 2. Physical displays mirrored into AR.
        for (uuidString, config) in workspace.physicalInAR where config.showInAR {
            guard let displayID = Self.resolvePhysicalDisplay(uuidString: uuidString),
                  displayID != outputDisplayID else { continue }
            pairs.append((config, makeCapture(config: config, captureDisplayID: displayID)))
        }

        renderer.showLabels = labelsVisible
        mediaPlayer?.setAR(active: true)   // media only plays while AR runs
        renderer.setFullscreenMedia(mediaPlayer?.fullscreenProvider(), stretch: mediaStretchFullView)
        var initialScreens = assembleScene(pairs)
        if let media = mediaPlayer?.sceneScreen() { initialScreens.append(media) }
        renderer.setScreens(initialScreens)
        arActive = true
        windowDragMonitor.start()
        imuWatchdog.deferChecks(for: 5, now: CACurrentMediaTime()) // device may still be settling
        let hud = displayedHUDProfile
        widgetManager?.setLayout(widgets: hud?.widgets ?? [], stacks: hud?.stacks ?? [])
        widgetManager?.start()
        if reminders.isConnected { reminders.refreshAll() }
        if appleCalendar.isConnected { appleCalendar.refresh() }
        refreshBrightness() // sync the slider to the glasses' actual brightness as AR starts
        lastWindowSnapshot = CACurrentMediaTime() // defer the first periodic snapshot ~10s

        // Keep macOS from throttling our scheduling while head-tracking (App Nap / timer
        // coalescing causes the irregular ~50ms render-delivery stalls).
        if arActivity == nil {
            arActivity = ProcessInfo.processInfo.beginActivity(
                options: [.latencyCritical, .userInitiated, .idleSystemSleepDisabled],
                reason: "AR head-tracked rendering")
        }
        statusMessage = "Waiting for displays to settle…"

        // Adding the virtual displays just re-arranged the global screen layout
        // (they get inserted into the arrangement, shifting the glasses' origin).
        // Re-resolve the output screen by ID once things settle, then open the window.
        let screenCount = pairs.count
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self, self.arActive else { return }
            // Lay the OS displays out to match the GUI before opening the output window.
            self.arrangeDisplaysToMatchGUI(force: true)
            let target = NSScreen.screens.first { Self.screenDisplayID($0) == outputDisplayID } ?? screen
            renderer.startOutput(on: target)
            self.outputScreenName = target.localizedName
            self.applyConfiguredMirrors() // restore any virtual→physical mirrors
            self.applyAllScreenBackgrounds() // set each virtual display's desktop wallpaper
            self.updateCursorConfinement()
            self.statusMessage = "AR active on \(target.localizedName) \(Int(target.frame.width))×\(Int(target.frame.height)) at (\(Int(target.frame.origin.x)),\(Int(target.frame.origin.y))) with \(screenCount) screen(s)"
            // Let the OS arrangement settle, then offer to put windows back on their screens.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self, self.arActive else { return }
                self.maybeRestoreWindowLayout()
            }
        }
    }

    /// Apply each virtual screen's configured desktop background to its macOS display. Called once
    /// displays have settled after AR starts (the NSScreens must exist for the wallpaper to take).
    private func applyAllScreenBackgrounds() {
        guard let workspace = workspaceStore.activeWorkspace else { return }
        for config in workspace.virtualScreens where config.background.kind != .default {
            if let displayID = virtualDisplays.displayID(for: config.id) {
                ScreenBackgroundApplier.apply(config.background, toDisplayID: displayID)
            }
        }
    }

    /// Create and start a capture for a screen, registering it in `captures`.
    private func makeCapture(config: VirtualScreenConfig, captureDisplayID: CGDirectDisplayID) -> CaptureSource {
        let capture = CaptureSource(displayID: captureDisplayID, device: renderer!.device)
        captures[config.id] = capture
        Task {
            do { try await capture.start() }
            catch { await MainActor.run { self.statusMessage = "Capture failed for \(config.name): \(error.localizedDescription)" } }
        }
        return capture
    }

    /// Build the placement geometry for a single screen (its own distance/scale/curve), reusing
    /// an existing capture. Wide-canvas merging is handled separately in `makeCanvasSceneScreen`.
    /// FOV-fit width (metres) for a screen of `contentAspect` placed head-locked at
    /// `focusDistanceMeters`, sized so its edges land on the glasses' FOV edges. fovY 23°, eye
    /// aspect 16:9 (true for every supported glasses mode) → fovX ≈ 39.8°. A flat quad then maps
    /// exactly to the FOV edges. `fill` leaves a hair of margin so rounding never clips an edge.
    private func focusFitWidthMeters(contentAspect: Float) -> Float {
        let fovY: Float = 23.0 * .pi / 180
        let fovX: Float = 2 * atan(tan(fovY / 2) * (16.0 / 9.0))
        let d = focusDistanceMeters
        let maxHalfW = d * tan(fovX / 2)
        let maxHalfH = d * tan(fovY / 2)
        let fill: Float = 0.98
        // Width-limited when the content is wider than the FOV box, else height-limited.
        let halfW = contentAspect >= maxHalfW / maxHalfH
            ? maxHalfW * fill
            : maxHalfH * fill * contentAspect
        return 2 * halfW
    }

    /// The focused screen: head-locked, centred, flat, sized to fill the FOV. Render-only — the
    /// underlying virtual display and its capture are untouched.
    private func focusedSceneScreen(config: VirtualScreenConfig, capture: CaptureSource) -> SceneScreen {
        let aspect = Float(config.width) / Float(max(1, config.height))
        var screen = SceneScreen(
            id: config.id,
            yaw: 0, pitch: 0,
            distance: focusDistanceMeters,
            widthMeters: focusFitWidthMeters(contentAspect: aspect),
            aspect: aspect,
            curveH: 0, autoCurveH: false,
            headLocked: true,
            textureProvider: { [weak capture] in capture?.latestTexture })
        screen.labelText = config.name
        screen.labelImage = labelCGImage(for: config.name)
        return screen
    }

    private func sceneScreen(config: VirtualScreenConfig, capture: CaptureSource) -> SceneScreen {
        // Apparent width: ~1.6m per 1920px at scale 1, 2m away.
        let baseWidth = Float(config.width) / 1920.0 * 1.6 * Float(config.scale)
        var screen = SceneScreen(
            id: config.id,
            yaw: Float(config.yawDegrees * .pi / 180),
            pitch: Float(config.pitchDegrees * .pi / 180),
            distance: Float(config.distanceMeters),
            widthMeters: baseWidth,
            aspect: Float(config.width) / Float(config.height),
            curveH: Float(config.curvatureRadius),
            autoCurveH: config.autoCurveH,
            headLocked: config.placement == .floating,
            textureProvider: { [weak capture] in capture?.latestTexture }
        )
        screen.labelText = config.name
        screen.labelImage = labelCGImage(for: config.name)
        // Transparent (black/see-through) screens get a dot-grid boundary reference while dragging.
        if config.background.kind == .transparent {
            screen.dotGridCells = SIMD2(Float(config.width) / 100, Float(config.height) / 100)
        }
        return screen
    }

    /// Cache of rasterised name labels (keyed by name) so dragging sliders doesn't re-render text.
    private var labelImageCache: [String: CGImage] = [:]

    /// Rasterise a screen's name into a rounded pill label for the in-AR corner label (⌃⌥L).
    private func labelCGImage(for name: String) -> CGImage? {
        if let cached = labelImageCache[name] { return cached }
        let view = Text(name)
            .font(.system(size: 30, weight: .semibold, design: .rounded))
            .foregroundStyle(.white)
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background(Color.black.opacity(0.55), in: Capsule())
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        renderer.isOpaque = false
        let image = renderer.cgImage
        if let image { labelImageCache[name] = image }
        return image
    }

    /// Stable id for the single merged wide-canvas surface (so its atlas/vertex caches persist
    /// across live rebuilds).
    private static let wideCanvasID = UUID(uuidString: "CA9A5000-0000-0000-0000-000000000001")!

    /// Build one merged wide-canvas surface from the anchored screens. Each screen is placed on
    /// a single flat atlas at its **true GUI position** (yaw → horizontal, pitch → vertical) and
    /// its true angular size — reproducing the Layout map exactly — then the whole atlas, cropped
    /// to the screens' bounding box, is wrapped onto one horizontally-curved mesh. The atlas is
    /// sized to the glasses' native density (≈48 px/°) so a FOV-sized patch maps ~1:1. The shared
    /// canvas distance only sets how far the merged surface floats; canvas scale resizes the whole
    /// surface. Both leave the relative layout untouched. Returns nil if no screens.
    private func makeCanvasSceneScreen(_ anchored: [(config: VirtualScreenConfig, capture: CaptureSource)]) -> SceneScreen? {
        guard !anchored.isEmpty else { return nil }

        // FOV-matched density (pixels per degree), matching the renderer's projection: each eye
        // is 1920×1080 over a 23° vertical FOV at 16:9.
        let fovYDeg = 23.0
        let fovXDeg = 2.0 * atan(tan(fovYDeg / 2.0 * .pi / 180.0) * (16.0 / 9.0)) * 180.0 / .pi
        var pxPerDegH = 1920.0 / fovXDeg
        var pxPerDegV = 1080.0 / fovYDeg

        // Per-screen placement on the flat atlas. Atlas axes are screen-space: a = −yaw grows to
        // the right, b = −pitch grows downward (matching the Layout editor's mapping). Size uses
        // each screen's own scale + distance, exactly like the Layout box, so the atlas mirrors
        // the GUI (including any gaps the user left).
        struct Tile { let provider: () -> MTLTexture?; let name: String
                      let aLeft: Double; let bTop: Double; let wDeg: Double; let hDeg: Double }
        let tiles: [Tile] = anchored.map { (config, capture) in
            let widthMeters = Double(config.width) / 1920.0 * 1.6 * config.scale
            let aspect = Double(config.width) / Double(config.height)
            let heightMeters = widthMeters / aspect
            let dist = max(0.1, config.distanceMeters)
            let wDeg = 2.0 * atan((widthMeters / 2.0) / dist) * 180.0 / .pi
            let hDeg = 2.0 * atan((heightMeters / 2.0) / dist) * 180.0 / .pi
            return Tile(provider: { [weak capture] in capture?.latestTexture }, name: config.name,
                        aLeft: -config.yawDegrees - wDeg / 2.0,
                        bTop: -config.pitchDegrees - hDeg / 2.0,
                        wDeg: wDeg, hDeg: hDeg)
        }

        // Bounding box of all screens (degrees), cropping away the surrounding blank space.
        let aMin = tiles.map(\.aLeft).min()!
        let aMax = tiles.map { $0.aLeft + $0.wDeg }.max()!
        let bMin = tiles.map(\.bTop).min()!
        let bMax = tiles.map { $0.bTop + $0.hDeg }.max()!
        let arcWDeg = max(0.001, aMax - aMin)
        let arcHDeg = max(0.001, bMax - bMin)

        // Clamp density so the atlas stays within Metal's 16384px limit.
        let maxDim = max(arcWDeg * pxPerDegH, arcHDeg * pxPerDegV)
        if maxDim > 16384 {
            let k = 16384.0 / maxDim
            pxPerDegH *= k; pxPerDegV *= k
            DebugLog.shared.log("wide canvas: clamped density ×\(String(format: "%.2f", k))")
        }

        let canvasW = max(1, Int((arcWDeg * pxPerDegH).rounded()))
        let canvasH = max(1, Int((arcHDeg * pxPerDegV).rounded()))
        // Remember the atlas mapping so the debug capture can place its marker crosshairs.
        lastCanvasMapping = (aMin: aMin, bMin: bMin, pxH: pxPerDegH, pxV: pxPerDegV, w: canvasW, h: canvasH)
        let canvasTiles: [CanvasTile] = tiles.map { t in
            CanvasTile(sourceProvider: t.provider,
                       destX: Int(((t.aLeft - aMin) * pxPerDegH).rounded()),
                       destY: Int(((t.bTop - bMin) * pxPerDegV).rounded()),
                       destWidth: max(1, Int((t.wDeg * pxPerDegH).rounded())),
                       destHeight: max(1, Int((t.hDeg * pxPerDegV).rounded())))
        }

        // Curve the whole canvas as one surface, positioned at the GUI layout's centre (the
        // middle of the bounding box) — not snapped to straight ahead. Atlas axes are a = −yaw,
        // b = −pitch, so the centre direction is yaw = −centreA, pitch = −centreB. Canvas scale
        // resizes it; the shared distance sets how far it floats.
        let centreA = (aMin + aMax) / 2.0
        let centreB = (bMin + bMax) / 2.0
        let distance = Float(wideCanvasDistanceMeters)
        let arcWRad = arcWDeg * .pi / 180.0
        // Physical width is fixed at the 2 m reference the layout is authored at — NOT scaled by
        // `distance`. (It used to be arc × distance, which cancels exactly: the canvas subtended
        // the same angles at every distance, so the distance slider visibly did nothing in mono.)
        // Held constant, farther = smaller, matching every screen's own distance slider.
        var canvas = SceneScreen(
            canvasID: Self.wideCanvasID,
            yaw: Float(-centreA * .pi / 180.0),
            pitch: Float(-centreB * .pi / 180.0),
            distance: distance,
            widthMeters: Float(arcWRad) * 2.0 * Float(wideCanvasScale),
            aspect: Float(arcWDeg / arcHDeg),
            canvasPixelWidth: canvasW, canvasPixelHeight: canvasH,
            tiles: canvasTiles
        )
        // One corner label per merged tile, at the tile's top-left in atlas UV.
        canvas.tileLabels = tiles.compactMap { t in
            guard let image = labelCGImage(for: t.name) else { return nil }
            let u = Float((t.aLeft - aMin) * pxPerDegH / Double(canvasW))
            let v = Float((t.bTop - bMin) * pxPerDegV / Double(canvasH))
            return SceneScreen.TileLabel(u: u, v: v, text: t.name, image: image)
        }
        return canvas
    }

    /// Assemble the renderer's scene from (config, capture) pairs. In wide-canvas mono mode the
    /// anchored screens are merged into one curved canvas; floating screens stay separate.
    private func assembleScene(_ pairs: [(config: VirtualScreenConfig, capture: CaptureSource)]) -> [SceneScreen] {
        // Focus mode: render only the focused screen, head-locked and filling the FOV. Pure render
        // change — the other displays still exist, we just don't draw them.
        if let id = focusedScreenID {
            if let p = pairs.first(where: { $0.config.id == id }) {
                return [focusedSceneScreen(config: p.config, capture: p.capture)]
            }
            focusedScreenID = nil // focused screen no longer present (removed / toggled off-AR)
        }
        guard wideCanvas, !stereoEnabled else {
            return pairs.map { sceneScreen(config: $0.config, capture: $0.capture) }
        }
        let anchored = pairs.filter { $0.config.placement != .floating }
        let floating = pairs.filter { $0.config.placement == .floating }
        var result: [SceneScreen] = []
        if let canvas = makeCanvasSceneScreen(anchored) { result.append(canvas) }
        result += floating.map { sceneScreen(config: $0.config, capture: $0.capture) }
        return result
    }

    /// Rebuild the live scene from the active workspace's current placement values,
    /// reusing existing captures so a slider drag updates the AR view in real time.
    /// (Adding/removing screens or toggling "show in AR" still needs a Start/Stop.)
    func liveUpdateScreens() {
        applyRenderedScene()
        // Re-sync the OS arrangement if the screens' left→right / row order changed.
        arrangeDisplaysToMatchGUI(force: false)
    }

    /// Rebuild ONLY what the compositor renders, from the current captures. Deliberately does NOT
    /// touch virtual displays or the OS display arrangement, so it's safe to call for focus
    /// toggling — no display reconfiguration, no flicker, no ColorSync churn.
    private func applyRenderedScene() {
        guard let renderer, arActive,
              let workspace = workspaceStore.activeWorkspace else { return }
        // The head-locked media player (if pinned) renders over everything else, and stays even in
        // passthrough mode (workspace screens hidden). Full view goes through the fullscreen blit.
        renderer.setFullscreenMedia(mediaPlayer?.fullscreenProvider(), stretch: mediaStretchFullView)
        updateFullscreenCaptureIdle()
        let media = mediaPlayer?.sceneScreen()
        if screensHidden {
            renderer.setScreens([media].compactMap { $0 })
            return
        }
        var pairs: [(config: VirtualScreenConfig, capture: CaptureSource)] = []
        for config in workspace.virtualScreens where config.showInAR {
            if let capture = captureForConfig(config) { pairs.append((config, capture)) }
        }
        for (_, config) in workspace.physicalInAR where config.showInAR {
            if let capture = captures[config.id] { pairs.append((config, capture)) }
        }
        var screens = assembleScene(pairs)
        if let media { screens.append(media) }
        renderer.setScreens(screens)
    }

    // MARK: Media player (head-locked video)

    /// Add video file(s) to the playlist (local disk or a mounted network drive). No
    /// `allowedContentTypes` filter: matching a UTType per file makes the panel crawl (it resolves
    /// every item's type, brutal over the network). Shown async via `begin` so it never blocks the
    /// main thread / render loop.
    func openMediaFile() {
        guard let mediaPlayer else { statusMessage = "Media player unavailable"; return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canDownloadUbiquitousContents = false
        panel.prompt = "Add"
        panel.message = "Choose video file(s) — on this Mac or a mounted network drive."
        panel.begin { [weak self] response in
            guard response == .OK, !panel.urls.isEmpty, let self else { return }
            mediaPlayer.addFiles(panel.urls)
            self.statusMessage = self.arActive ? "Added \(panel.urls.count) to the playlist"
                                               : "Added \(panel.urls.count) — start AR to watch"
        }
    }

    // Full-view video covers the whole FOV, so the captured screens behind it aren't visible — after a
    // short grace period we stop the capture streams (saves CPU/battery and drops the screen-recording
    // indicator while watching). Restarted the moment full view is left or AR stops.
    private var fullscreenCaptureTimer: Timer?
    private var capturesThrottledForMedia = false

    private func updateFullscreenCaptureIdle() {
        let fullVideo = arActive && mediaPlayer?.position == .fullFOV && (mediaPlayer?.hasMedia ?? false)
        if fullVideo {
            if capturesThrottledForMedia || fullscreenCaptureTimer != nil { return }
            fullscreenCaptureTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.arActive, self.mediaPlayer?.position == .fullFOV else { return }
                    self.fullscreenCaptureTimer = nil
                    self.capturesThrottledForMedia = true
                    // Throttle to ~1 fps — NOT stop. updateConfiguration is seamless (no stream
                    // teardown = no blip); the video keeps playing at full rate via AVPlayer.
                    for c in self.captures.values { c.setFrameRate(1) }
                    DebugLog.shared.log("media: throttled \(self.captures.count) capture(s) to 1fps for full-view video")
                }
            }
        } else {
            endFullscreenCaptureIdle()
        }
    }

    /// Cancel the pending idle timer and restore the normal capture frame rate.
    private func endFullscreenCaptureIdle() {
        fullscreenCaptureTimer?.invalidate(); fullscreenCaptureTimer = nil
        guard capturesThrottledForMedia else { return }
        capturesThrottledForMedia = false
        for c in captures.values { c.restoreFrameRate() }
        DebugLog.shared.log("media: restored capture frame rate after full-view video")
    }

    /// 3-hour rolling colorsync.displayservices CPU history (Diagnostics graph).
    let colorSyncHistory = ColorSyncHistory()

    /// Cursor size stepping (⌃⌥+ / ⌃⌥−): the accessibility cursor scale, 1.0 (normal) to 4.0,
    /// in 0.25 steps. The HUD shows the offset in steps from normal ("+3", "0").
    var onCursorSizeChanged: ((Int) -> Void)?
    func adjustCursorSize(by steps: Int) {
        let stepSize: Float = 0.25
        let target = min(4, max(1, CursorScale.current + Float(steps) * stepSize))
        CursorScale.set(target)
        let offset = Int(((target - 1) / stepSize).rounded())
        onCursorSizeChanged?(offset)
    }

    /// Mount-tilt calibration passthroughs for the Settings → Glasses manual editor.
    var mountCalibrationDegrees: (pitch: Double, roll: Double) { IMUService.shared.mountCalibrationDegrees }
    var isOneSeriesConnected: Bool { IMUService.shared.usingNetworkIMU }
    func setMountCalibration(pitchDeg: Double, rollDeg: Double) {
        IMUService.shared.setMountCalibration(pitchDeg: pitchDeg, rollDeg: rollDeg)
    }
    var driftCompensationDegPerMin: Double { IMUService.shared.driftCompensationDegPerMin }
    func setDriftCompensation(degPerMin: Double) {
        IMUService.shared.setDriftCompensation(degPerMin: degPerMin)
    }

    /// Layout-map geometry for widgets/stacks — TRUE natural sizes + anchor offsets, straight
    /// from the same rasterization the AR path uses, so the map matches what you see.
    func widgetNaturalSize(_ w: HUDWidget) -> CGSize {
        widgetManager?.naturalSize(for: w) ?? CGSize(width: 240, height: 92)
    }
    func stackMapGeometry(_ s: HUDStack) -> (natural: CGSize, offsetMeters: (x: Double, y: Double)) {
        let members = widgets.filter { $0.stackID == s.id }
        let natural = widgetManager?.naturalSize(for: s, members: members) ?? CGSize(width: 120, height: 160)
        let wm = Float(natural.width) * WidgetManager.metersPerPoint * Float(s.scale)
        let hm = natural.height > 0 ? wm * Float(natural.height / natural.width) : wm
        let off = widgetManager?.stackAnchorOffset(s, widthMeters: wm, heightMeters: hm) ?? (0, 0)
        return (natural, (Double(off.0), Double(off.1)))
    }

    /// Layout-editor snapping (both default off — opt-in). ⌘ held while dragging bypasses.
    @Published var layoutSnapAngle: Bool = UserDefaults.standard.bool(forKey: "layoutSnapAngle") {
        didSet { UserDefaults.standard.set(layoutSnapAngle, forKey: "layoutSnapAngle") }
    }
    @Published var layoutSnapEdges: Bool = UserDefaults.standard.bool(forKey: "layoutSnapEdges") {
        didSet { UserDefaults.standard.set(layoutSnapEdges, forKey: "layoutSnapEdges") }
    }

    /// Full-view scaling: false (default) = keep the video's aspect with black bars; true = stretch
    /// to fill the FOV. Applied live via the renderer's fullscreen pass.
    @Published var mediaStretchFullView: Bool = UserDefaults.standard.bool(forKey: "mediaStretchFullView") {
        didSet {
            UserDefaults.standard.set(mediaStretchFullView, forKey: "mediaStretchFullView")
            applyRenderedScene()
        }
    }

    func setMediaPosition(_ p: MediaPlayerManager.Position) { mediaPlayer?.setPosition(p) }
    func toggleMediaPlay() { mediaPlayer?.togglePlay(); flashMediaProgress() }
    func mediaSkip(_ seconds: Double) { mediaPlayer?.skip(seconds); flashMediaProgress() }
    func mediaSeek(to seconds: Double) { mediaPlayer?.seek(to: seconds); flashMediaProgress() }
    func mediaNext() { mediaPlayer?.next(); flashMediaProgress() }
    func mediaPrevious() { mediaPlayer?.previous(); flashMediaProgress() }
    func stopMedia() { mediaPlayer?.stop(); flashMediaProgress() }   // stop + hide, keeps the playlist
    func clearMediaPlaylist() { mediaPlayer?.clearPlaylist() }

    /// Flash the in-AR progress bar for ~2s (on skip / play-pause / stop). No-op outside AR. Rendered
    /// on the next runloop tick so a just-issued seek's new position is reflected.
    private var mediaProgressHideTimer: Timer?
    private func flashMediaProgress() {
        // Not while loading: the flash shares the overlay slot with the "Loading…" card, and its
        // hide-timer would blank the card mid-load (hotkeys can still fire while the panel's
        // transport buttons are disabled).
        guard arActive, let mp = mediaPlayer, mp.hasMedia, !mp.loading else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let renderer = self.renderer, let mp = self.mediaPlayer else { return }
            let p = mp.progress
            let r = ImageRenderer(content: MediaProgressView(current: p.current, duration: p.duration,
                                                             playing: mp.playing))
            r.scale = 2; r.isOpaque = false
            if let image = r.cgImage { renderer.setMediaProgressImage(image) }
        }
        mediaProgressHideTimer?.invalidate()
        let t = Timer(timeInterval: 2.0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.renderer?.clearMediaProgress() }
        }
        RunLoop.main.add(t, forMode: .common)
        mediaProgressHideTimer = t
    }

    /// Result of a window-move attempt (⌃⌥W picker).
    enum WindowMoveResult { case moved(String), noTarget, failed(String) }

    /// Name of the screen the user is currently looking at (the ⌃⌥W move destination), or nil.
    func lookedAtTargetName() -> String? { lookedAtConfig()?.name }

    /// Move `item`'s window to the screen the user is looking at (filling it when `fillScreenOnMove`).
    func moveWindowToLookedAtScreen(_ item: WinItem) -> WindowMoveResult {
        guard let cfg = lookedAtConfig(), let displayID = displayID(forScreenID: cfg.id), displayID != 0 else {
            return .noTarget
        }
        if WindowMover.move(item, toDisplay: displayID, fill: fillScreenOnMove) {
            statusMessage = "Moved \(item.displayName) → \(cfg.name)"
            return .moved(cfg.name)
        }
        statusMessage = "Couldn't move \(item.appName) (it may resist being moved)"
        return .failed(item.appName)
    }

    /// Whether per-screen corner name labels are shown (⌃⌥L).
    @Published var labelsVisible = false

    /// Toggle the top-left screen-name labels in AR (⌃⌥L).
    func toggleLabels() {
        labelsVisible.toggle()
        renderer?.showLabels = labelsVisible
        statusMessage = labelsVisible ? "Screen labels on" : "Screen labels off"
    }

    /// Passthrough (⌃⌥V): hide / show the screens only. HUD widgets are unaffected (⌃⌥I toggles
    /// those). Render-only — no virtual displays or OS display config change.
    func togglePassthrough() {
        guard arActive else { statusMessage = "Start AR to use passthrough"; return }
        screensHidden.toggle()
        applyRenderedScene()
        statusMessage = screensHidden ? "Passthrough — screens hidden (HUD stays)" : "Screens shown"
    }

    // MARK: Focus mode (⌃⌥F)

    /// Toggle focus on the screen you're looking at: render it alone, head-locked, filling the FOV,
    /// and confine the cursor to it. Render-only — no virtual displays or OS display config change.
    func toggleFocus() {
        guard arActive else { statusMessage = "Start AR to use focus"; return }
        if focusedScreenID != nil { dropFocus(); return }
        guard let cfg = lookedAtConfig() else {
            statusMessage = "Look at a screen to focus it"
            return
        }
        preFocusCursor = CGEvent(source: nil)?.location
        focusedScreenID = cfg.id
        applyRenderedScene()        // draw the focused screen alone (no display reconfig)
        moveCursorToGaze()          // drop the cursor onto it
        updateCursorConfinement()   // confine the cursor inside the focused display
        let exitHint: String
        switch focusEscape {
        case .fnFOnly: exitHint = "⌃⌥F to exit"
        case .singleEsc: exitHint = "⌃⌥F or Esc to exit"
        case .doubleEsc: exitHint = "⌃⌥F or double-tap Esc to exit"
        }
        statusMessage = "Focused on \(cfg.name) — \(exitHint)"
    }

    /// Called when entering/leaving Focus mode, so the app can arm/disarm the Esc escape hatch.
    var onFocusChanged: ((Bool) -> Void)?
    /// Called at the very end of stopAR, so overlays rendered into AR slots can be dismissed and
    /// their controllers' visible flags can't go stale across sessions.
    var onARStopped: (() -> Void)?

    /// Public entry point for the Esc escape hatch (Focus confines the cursor; Esc must free it).
    func exitFocus() { dropFocus() }

    /// Exit focus: restore the full layout, free the cursor, and put it back where it was.
    private func dropFocus() {
        guard focusedScreenID != nil else { return }
        focusedScreenID = nil
        applyRenderedScene()
        updateCursorConfinement()
        if let p = preFocusCursor {
            CGWarpMouseCursorPosition(p)
            CGAssociateMouseAndMouseCursorPosition(1)
            preFocusCursor = nil
        }
        statusMessage = "Focus off"
    }

    // MARK: OS display arrangement

    /// The glasses display id, whether or not AR is running (falls back to the name heuristic
    /// when there's no active session so we never treat the glasses as a desktop monitor).
    private var effectiveGlassesID: CGDirectDisplayID {
        glassesDisplayID != 0 ? glassesDisplayID : (glassesScreenID() ?? 0)
    }

    /// Physical display UUIDs currently used as a mirror target of a virtual screen. These are
    /// represented in the layout by the virtual screen mirrored onto them, so we don't show a
    /// separate box for them (and they're excluded from the OS arrangement).
    private func physicalMirrorTargetUUIDs() -> Set<String> {
        guard let ws = workspaceStore.activeWorkspace else { return [] }
        return Set(ws.virtualScreens.compactMap { $0.mirrorToPhysical })
    }

    /// True if the display behind `uuid` is connected and isn't a virtual display or a mirror
    /// target — i.e. it should appear in the Layout map as a real monitor.
    func isLayoutPhysical(uuid: String) -> Bool {
        guard let id = Self.resolvePhysicalDisplay(uuidString: uuid), id != effectiveGlassesID else { return false }
        let virtualIDs = Set(virtualDisplays.active.values.map { $0.displayID })
        return !virtualIDs.contains(id) && !physicalMirrorTargetUUIDs().contains(uuid)
    }

    /// Ensure every connected physical display (except the glasses output, our own virtual
    /// displays, and mirror targets) has a placement config in the active workspace, so it
    /// appears in the Layout map as a positioning reference. New monitors default to
    /// positioning-only (`showInAR = false`, green) — visible in the GUI and the OS arrangement
    /// but never captured or rendered into the glasses. The Mac's main display anchors the
    /// arrangement. No-op when nothing new is found.
    func syncPhysicalMonitors() {
        let glasses = effectiveGlassesID
        let virtualIDs = Set(virtualDisplays.active.values.map { $0.displayID })
        let mirrorTargets = physicalMirrorTargetUUIDs()

        // Snapshot the currently-connected physical monitors that should appear in a layout as a
        // positioning reference: everything except the glasses output, our own virtual displays,
        // and mirror targets.
        var connected: [(uuid: String, name: String, w: Int, h: Int)] = []
        for screen in NSScreen.screens {
            let id = Self.screenDisplayID(screen)
            guard id != glasses, id != 0, !virtualIDs.contains(id),
                  let uuid = Self.displayUUIDString(id), !mirrorTargets.contains(uuid) else { continue }
            let size = screen.frame.size
            connected.append((uuid, screen.localizedName, Int(size.width), Int(size.height)))
        }

        // Apply to EVERY workspace, not just the active one — a workspace should always include the
        // physical monitors as positioning references, so the layout editor knows where the real
        // screens sit even for a freshly-created or not-yet-displayed workspace. The Mac's main
        // display anchors the arrangement. New monitors default to positioning-only (showInAR=false,
        // green) — visible in the GUI and the OS arrangement but never captured/rendered.
        var anyChanged = false
        for original in workspaceStore.workspaces {
            var ws = original
            var changed = false

            // Purge phantom physicalInAR entries that actually resolve to one of our virtual displays
            // (named after a virtual screen, e.g. "Code Screen" — they pollute the OS arrangement).
            for uuid in Array(ws.physicalInAR.keys) {
                if let id = Self.resolvePhysicalDisplay(uuidString: uuid), virtualIDs.contains(id) {
                    ws.physicalInAR.removeValue(forKey: uuid)
                    changed = true
                    DebugLog.shared.log("layout: pruned phantom physical entry \(uuid.prefix(8)) (a virtual display) from '\(ws.name)'")
                }
            }

            for m in connected where ws.physicalInAR[m.uuid] == nil {
                ws.physicalInAR[m.uuid] = VirtualScreenConfig(
                    name: m.name, width: m.w, height: m.h,
                    showInAR: false) // positioning-only (green) until the user opts it into AR
                changed = true
                DebugLog.shared.log("layout: added physical monitor '\(m.name)' (positioning-only) to '\(ws.name)'")
            }

            if changed {
                workspaceStore.updateWorkspace(ws)
                anyChanged = true
            }
        }
        if anyChanged {
            workspaceStore.save()
            objectWillChange.send()
        }
    }

    /// Arrange a workspace's physical monitors as a single row centred horizontally **under** the
    /// virtual screens, so a template lays out as e.g. `V1-V2-V3` over a centred `P1` (or `P1-P2`).
    /// Physical monitors are positioning references, so they sit just below the lowest virtual tile.
    /// Ordered left→right by their real desktop arrangement (+yaw is to the left) so the layout map
    /// mirrors reality. Only entries that resolve to a connected display are placed.
    private func arrangePhysicalBelowVirtual(_ ws: inout Workspace) {
        let virtuals = ws.virtualScreens
        guard !virtuals.isEmpty, !ws.physicalInAR.isEmpty else { return }
        let yaws = virtuals.map(\.yawDegrees)
        let centerYaw = (yaws.min()! + yaws.max()!) / 2
        let belowPitch = max(-80, (virtuals.map(\.pitchDegrees).min()!) - 24)

        // Order the physical monitors left→right by their real desktop x origin.
        let ordered = ws.physicalInAR.keys.compactMap { uuid -> (uuid: String, x: CGFloat)? in
            guard let id = Self.resolvePhysicalDisplay(uuidString: uuid) else { return nil }
            return (uuid, CGDisplayBounds(id).origin.x)
        }.sorted { $0.x < $1.x }
        guard !ordered.isEmpty else { return }

        let stepYaw = 26.0
        let mid = Double(ordered.count - 1) / 2
        for (i, item) in ordered.enumerated() {
            // i = 0 is the leftmost real monitor → most positive yaw (left side of the map).
            let offset = (Double(i) - mid) * stepYaw
            ws.physicalInAR[item.uuid]?.yawDegrees = centerYaw - offset
            ws.physicalInAR[item.uuid]?.pitchDegrees = belowPitch
        }
    }

    private struct ArrangedDisplay { let id: CGDirectDisplayID; let w: Int; let h: Int }

    /// One display to arrange: pixel size plus its angular rectangle in "arrangement axes"
    /// (a = −yaw so it grows rightward like pixels; b = −pitch so it grows downward).
    private struct ArrangeEntry {
        let id: CGDirectDisplayID
        let w: Int, h: Int
        let aLeft: Double, aRight: Double, bTop: Double, bBottom: Double
        var pxPerDegH: Double { Double(w) / max(0.001, aRight - aLeft) }
        var pxPerDegV: Double { Double(h) / max(0.001, bBottom - bTop) }
    }

    private func arrangementEntries() -> [ArrangeEntry] {
        guard let ws = workspaceStore.activeWorkspace else { return [] }
        var entries: [ArrangeEntry] = []
        func add(_ cfg: VirtualScreenConfig, _ id: CGDirectDisplayID) {
            guard id != glassesDisplayID else { return }
            let b = CGDisplayBounds(id)
            let ang = LayoutGeometry.angularSize(cfg)
            let aLeft = -cfg.yawDegrees - ang.w / 2
            let bTop = -cfg.pitchDegrees - ang.h / 2
            entries.append(ArrangeEntry(id: id, w: Int(b.width), h: Int(b.height),
                                        aLeft: aLeft, aRight: aLeft + ang.w,
                                        bTop: bTop, bBottom: bTop + ang.h))
        }
        for cfg in ws.virtualScreens where cfg.showInAR && cfg.placement == .anchored {
            if let id = virtualDisplays.displayID(for: cfg.id) { add(cfg, id) }
        }
        // Physical monitors anchor the layout whether or not they're shown in the glasses:
        // positioning-only (green) monitors still define where the virtual screens sit relative
        // to the main display. Mirror targets are excluded (represented by their virtual screen),
        // and so are any stale physicalInAR entries that actually resolve to one of our virtual
        // displays.
        let mirrorTargets = physicalMirrorTargetUUIDs()
        let virtualIDs = Set(virtualDisplays.active.values.map { $0.displayID })
        for (uuid, cfg) in ws.physicalInAR where !mirrorTargets.contains(uuid) {
            if let id = Self.resolvePhysicalDisplay(uuidString: uuid), !virtualIDs.contains(id) {
                add(cfg, id)
            }
        }
        return entries
    }

    /// Compute OS pixel positions from the map's angular layout, adjacency-first:
    ///
    /// 1. **Touching edges trump degree positions.** Screens whose edges touch in the map (within
    ///    ~0.75°, with ≥0.5° of perpendicular overlap) are placed exactly edge-to-edge in pixels,
    ///    BFS-propagated from a root — so a stacked pair beside a tall screen keeps that exact
    ///    topology (the old row model could only stack or tile, never both; 2026-07-07).
    /// 2. **Along the touching edge, the map's relative offset carries over**: a side-by-side
    ///    neighbour's vertical position (and a stacked neighbour's horizontal position) comes from
    ///    the angular offset converted at the pair's average pixels-per-degree.
    /// 3. Screens with no touching edges (and later components) fall back to pure degree-
    ///    proportional placement; a nudge pass then resolves any pixel overlaps.
    private func computeArrangement(_ entries: [ArrangeEntry])
        -> (positions: [CGDirectDisplayID: (x: Int, y: Int)], signature: [String]) {
        guard !entries.isEmpty else { return ([:], []) }
        // Screens within `tol` degrees of touching in the map are laid out edge-to-edge. Templates
        // leave ~1–2° visual gaps between tiles; any pixel gap in the OS layout would strand the
        // cursor (it can't cross empty space), so near-touching counts as touching.
        let tol = 4.0, minOverlap = 0.5

        // Adjacency per pair, kinds from A's perspective: B is to A's Right/Left, or Down/Up.
        var adj: [[(to: Int, kind: Character)]] = Array(repeating: [], count: entries.count)
        for i in entries.indices {
            for j in entries.indices where i != j {
                let A = entries[i], B = entries[j]
                let vOv = min(A.bBottom, B.bBottom) - max(A.bTop, B.bTop)
                let hOv = min(A.aRight, B.aRight) - max(A.aLeft, B.aLeft)
                if abs(A.aRight - B.aLeft) <= tol, vOv >= minOverlap { adj[i].append((j, "R")) }
                if abs(A.aLeft - B.aRight) <= tol, vOv >= minOverlap { adj[i].append((j, "L")) }
                if abs(A.bBottom - B.bTop) <= tol, hOv >= minOverlap { adj[i].append((j, "D")) }
                if abs(A.bTop - B.bBottom) <= tol, hOv >= minOverlap { adj[i].append((j, "U")) }
            }
        }
        for i in adj.indices {   // deterministic propagation order
            adj[i].sort { (entries[$0.to].bTop, entries[$0.to].aLeft, String($0.kind))
                        < (entries[$1.to].bTop, entries[$1.to].aLeft, String($1.kind)) }
        }

        // Global mean densities, for roots of later components / disconnected screens.
        let gH = entries.map(\.pxPerDegH).reduce(0, +) / Double(entries.count)
        let gV = entries.map(\.pxPerDegV).reduce(0, +) / Double(entries.count)

        var pos: [Int: (x: Int, y: Int)] = [:]
        var comp: [Int: Int] = [:]   // connected-component index per entry
        var compCount = 0
        var placedOrder: [Int] = []
        let roots = entries.indices.sorted { (entries[$0].bTop, entries[$0].aLeft)
                                           < (entries[$1].bTop, entries[$1].aLeft) }
        var firstRoot: Int?
        for root in roots where pos[root] == nil {
            if let f = firstRoot {
                // Disconnected from everything placed so far: degree-proportional offset from the
                // first root (the overlap nudge below cleans up density mismatches).
                pos[root] = (pos[f]!.x + Int(((entries[root].aLeft - entries[f].aLeft) * gH).rounded()),
                             pos[f]!.y + Int(((entries[root].bTop - entries[f].bTop) * gV).rounded()))
            } else {
                firstRoot = root
                pos[root] = (0, 0)
            }
            comp[root] = compCount
            placedOrder.append(root)
            var queue = [root]
            while !queue.isEmpty {
                let i = queue.removeFirst()
                let A = entries[i]
                guard let at = pos[i] else { continue }
                for (j, kind) in adj[i] where pos[j] == nil {
                    let B = entries[j]
                    let pxH = (A.pxPerDegH + B.pxPerDegH) / 2
                    let pxV = (A.pxPerDegV + B.pxPerDegV) / 2
                    switch kind {
                    case "R": pos[j] = (at.x + A.w, at.y + Int(((B.bTop - A.bTop) * pxV).rounded()))
                    case "L": pos[j] = (at.x - B.w, at.y + Int(((B.bTop - A.bTop) * pxV).rounded()))
                    case "D": pos[j] = (at.x + Int(((B.aLeft - A.aLeft) * pxH).rounded()), at.y + A.h)
                    default:  pos[j] = (at.x + Int(((B.aLeft - A.aLeft) * pxH).rounded()), at.y - B.h)
                    }
                    comp[j] = comp[i]
                    placedOrder.append(j)
                    queue.append(j)
                }
            }
            compCount += 1
        }

        // Overlap nudge: adjacency placements are exact, but density mismatches can make
        // non-adjacent pairs collide. Push the later-placed screen out along the axis of least
        // penetration.
        for _ in 0..<4 {
            var moved = false
            for (oi, i) in placedOrder.enumerated() {
                for j in placedOrder.dropFirst(oi + 1) {
                    let (a, b) = (entries[i], entries[j])
                    guard var pj = pos[j], let pi = pos[i] else { continue }
                    let ox = min(pi.x + a.w, pj.x + b.w) - max(pi.x, pj.x)
                    let oy = min(pi.y + a.h, pj.y + b.h) - max(pi.y, pj.y)
                    guard ox > 0, oy > 0 else { continue }
                    if ox <= oy { pj.x += (pj.x + b.w / 2 >= pi.x + a.w / 2) ? ox : -ox }
                    else        { pj.y += (pj.y + b.h / 2 >= pi.y + a.h / 2) ? oy : -oy }
                    pos[j] = pj
                    moved = true
                }
            }
            if !moved { break }
        }

        // Gap close: a component that touches nothing (e.g. the physical monitor placed well
        // below a grid of virtual screens) would leave a pixel gap the cursor can't cross. Slide
        // each later component, as a unit, the shortest distance that makes it share an edge with
        // the components already fixed — without overlapping them.
        if compCount > 1 {
            var fixed = Set(entries.indices.filter { comp[$0] == 0 })
            for c in 1..<compCount {
                let members = entries.indices.filter { comp[$0] == c }
                func touchesOrOverlaps(_ dx: Int, _ dy: Int) -> (touch: Bool, overlap: Bool) {
                    var touch = false
                    for i in members {
                        guard let pi = pos[i] else { continue }
                        let ix = pi.x + dx, iy = pi.y + dy, a = entries[i]
                        for k in fixed {
                            guard let pk = pos[k] else { continue }
                            let b = entries[k]
                            let ox = min(ix + a.w, pk.x + b.w) - max(ix, pk.x)
                            let oy = min(iy + a.h, pk.y + b.h) - max(iy, pk.y)
                            if ox > 0 && oy > 0 { return (touch, true) }
                            if (ox > 0 && oy == 0) || (oy > 0 && ox == 0) { touch = true }
                        }
                    }
                    return (touch, false)
                }
                if !touchesOrOverlaps(0, 0).touch {
                    // Candidate shifts: close the vertical gap to any fixed display it overlaps
                    // horizontally, or the horizontal gap to any it overlaps vertically.
                    var shifts: [(dx: Int, dy: Int)] = []
                    for i in members {
                        guard let pi = pos[i] else { continue }
                        let a = entries[i]
                        for k in fixed {
                            guard let pk = pos[k] else { continue }
                            let b = entries[k]
                            if min(pi.x + a.w, pk.x + b.w) > max(pi.x, pk.x) {
                                shifts.append((0, pi.y >= pk.y + b.h ? (pk.y + b.h) - pi.y : pk.y - (pi.y + a.h)))
                            }
                            if min(pi.y + a.h, pk.y + b.h) > max(pi.y, pk.y) {
                                shifts.append((pi.x >= pk.x + b.w ? (pk.x + b.w) - pi.x : pk.x - (pi.x + a.w), 0))
                            }
                        }
                    }
                    shifts.sort { abs($0.dx) + abs($0.dy) < abs($1.dx) + abs($1.dy) }
                    if let s = shifts.first(where: { let r = touchesOrOverlaps($0.dx, $0.dy); return r.touch && !r.overlap }) {
                        for i in members { if let p = pos[i] { pos[i] = (p.x + s.dx, p.y + s.dy) } }
                    }
                }
                fixed.formUnion(members)
            }
        }

        var positions: [CGDirectDisplayID: (x: Int, y: Int)] = [:]
        for (i, p) in pos { positions[entries[i].id] = p }
        // Signature: topology + coarse (256px-quantized) offsets, so live drags only trigger the
        // (heavy, flicker-prone, ColorSync-churning) OS reconfigure on meaningful layout changes.
        let signature = entries.indices.sorted { entries[$0].id < entries[$1].id }.map { i -> String in
            let p = pos[i] ?? (0, 0)
            let edges = adj[i].map { "\(entries[$0.to].id)\($0.kind)" }.sorted().joined(separator: ",")
            return "\(entries[i].id):\(p.x >> 8),\(p.y >> 8):[\(edges)]"
        }
        return (positions, signature)
    }

    /// Lay the OS displays out edge-to-edge to match the GUI order, anchored so the Mac's main
    /// display stays at the origin. Parks the glasses output beyond the right edge so it doesn't
    /// overlap. When `force` is false, skips the (heavy, flicker-prone) reconfigure unless the
    /// left→right / row order actually changed since the last sync.
    private func arrangeDisplaysToMatchGUI(force: Bool) {
        guard arActive else { return }
        let entries = arrangementEntries()
        guard !entries.isEmpty else { return }
        let (positions, signature) = computeArrangement(entries)
        let all = entries.map { ArrangedDisplay(id: $0.id, w: $0.w, h: $0.h) }
        if !force && signature == lastArrangementSignature { return }

        // Anchor the arrangement on the main display (kept at the origin by macOS). HEADLESS
        // (glasses are the only physical display, e.g. Mac mini / closed lid): anchor on a virtual
        // screen instead, so IT lands at the origin and becomes the macOS main display — then the
        // menu bar, Dock and cursor live on a virtual screen that's rendered in AR, rather than
        // being stranded on the glasses' base desktop behind the AR output.
        let virtualIDsForAnchor = Set(virtualDisplays.active.values.map { $0.displayID })
        let physicalCount = Self.onlineDisplayIDs().filter { !virtualIDsForAnchor.contains($0) }.count
        let anchorID: CGDirectDisplayID = (physicalCount <= 1 ? virtualIDsForAnchor.min() : nil)
            ?? CGMainDisplayID()
        let origin = positions[anchorID] ?? (x: 0, y: 0)
        var ref: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&ref) == .success, let ref else { return }
        for d in all {
            let p = positions[d.id] ?? (0, 0)
            CGConfigureDisplayOrigin(ref, d.id, Int32(p.x - origin.x), Int32(p.y - origin.y))
        }
        // Park the glasses display just past the right edge so it doesn't overlap the desktops.
        if glassesDisplayID != 0 {
            let rightEdge = (all.map { (positions[$0.id]?.x ?? 0) + $0.w }.max() ?? 0) - origin.x
            CGConfigureDisplayOrigin(ref, glassesDisplayID, Int32(rightEdge), 0)
        }
        if CGCompleteDisplayConfiguration(ref, .forSession) == .success {
            lastArrangementSignature = signature
            DebugLog.shared.log("arrange: applied OS layout for \(all.count) display(s); "
                + "main=\(CGMainDisplayID()) anchor=(\(origin.x),\(origin.y))")
            for d in all.sorted(by: { (positions[$0.id]?.y ?? 0, positions[$0.id]?.x ?? 0)
                                    < (positions[$1.id]?.y ?? 0, positions[$1.id]?.x ?? 0) }) {
                let p = positions[d.id] ?? (0, 0)
                let x = p.x - origin.x, y = p.y - origin.y
                let name = cachedScreenName(displayID: d.id, screen: nil)
                DebugLog.shared.log(String(format: "  '%@' id=%u x=%d..%d y=%d..%d w=%d h=%d",
                    name, d.id, x, x + d.w, y, y + d.h, d.w, d.h))
            }
        } else {
            CGCancelDisplayConfiguration(ref)
            DebugLog.shared.log("arrange: CGCompleteDisplayConfiguration failed")
        }
    }

    // MARK: Window layout persistence

    /// Live display id → stable screen key for every screen whose windows we track: virtual
    /// screens shown in AR, plus all connected physical monitors (green or orange). Excludes the
    /// glasses output. Used to snapshot/restore which screen each app window sits on.
    private func trackedDisplays() -> [(id: CGDirectDisplayID, key: String)] {
        guard let ws = workspaceStore.activeWorkspace else { return [] }
        var out: [(CGDirectDisplayID, String)] = []
        for cfg in ws.virtualScreens where cfg.showInAR {
            if let id = virtualDisplays.displayID(for: cfg.id) {
                out.append((id, "v:\(cfg.id.uuidString)"))
            }
        }
        let virtualIDs = Set(virtualDisplays.active.values.map { $0.displayID })
        for (uuid, _) in ws.physicalInAR {
            if let id = Self.resolvePhysicalDisplay(uuidString: uuid),
               id != effectiveGlassesID, !virtualIDs.contains(id) {
                out.append((id, "p:\(uuid)"))
            }
        }
        return out
    }

    /// Turn a stored screen key back into the current display id (nil if absent this session).
    private func resolveScreenKey(_ key: String) -> CGDirectDisplayID? {
        if key.hasPrefix("v:"), let uuid = UUID(uuidString: String(key.dropFirst(2))) {
            return virtualDisplays.displayID(for: uuid)
        } else if key.hasPrefix("p:") {
            return Self.resolvePhysicalDisplay(uuidString: String(key.dropFirst(2)))
        }
        return nil
    }

    /// Record where each app's windows currently sit. Call at the top of `stopAR`, before the
    /// virtual displays are destroyed (which would scatter their windows).
    private func snapshotWindowLayout() {
        guard let id = workspaceStore.activeWorkspaceID else { return }
        windowLayout.snapshot(workspaceID: id, displays: trackedDisplays())
    }

    /// After AR starts and the displays settle, restore the saved window layout per the user's
    /// preference (ask / always / never). Needs Accessibility permission to move other apps' windows.
    private func maybeRestoreWindowLayout() {
        guard let id = workspaceStore.activeWorkspaceID, windowLayout.hasLayout(for: id),
              windowRestoreMode != .never else { return }
        guard hasAccessibilityPermission else {
            statusMessage = "Grant Accessibility to restore window layouts (Permissions)"
            return
        }
        switch windowRestoreMode {
        case .always:
            restoreWindowLayoutNow()
        case .ask:
            windowRestorePrompt.present(count: windowLayout.count(for: id),
                                        excluding: arOutputDisplayID) { [weak self] restore in
                if restore { self?.restoreWindowLayoutNow() }
            }
        case .never:
            break
        }
    }

    private func restoreWindowLayoutNow() {
        guard let id = workspaceStore.activeWorkspaceID else { return }
        let n = windowLayout.restore(workspaceID: id) { [weak self] key in
            self?.resolveScreenKey(key)
        }
        statusMessage = "Restored \(n) window\(n == 1 ? "" : "s") to their screens"
        DebugLog.shared.log("window layout: restored \(n) window(s)")
    }

    /// Record every online display's current global origin, so Stop can put the user's real
    /// desktop arrangement back the way they had it before AR rearranged things.
    private func snapshotDisplayArrangement() {
        var origins: [CGDirectDisplayID: CGPoint] = [:]
        for id in Self.onlineDisplayIDs() {
            origins[id] = CGDisplayBounds(id).origin
        }
        savedDisplayOrigins = origins
    }

    /// Restore the display origins captured at AR start (for displays still connected). Called
    /// on Stop. No-op if nothing was captured.
    private func restoreDisplayArrangement() {
        guard !savedDisplayOrigins.isEmpty else { return }
        let online = Set(Self.onlineDisplayIDs())
        var ref: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&ref) == .success, let ref else { return }
        for (id, origin) in savedDisplayOrigins where online.contains(id) {
            CGConfigureDisplayOrigin(ref, id, Int32(origin.x), Int32(origin.y))
        }
        if CGCompleteDisplayConfiguration(ref, .permanently) == .success {
            DebugLog.shared.log("arrange: restored pre-AR display layout")
        } else {
            CGCancelDisplayConfiguration(ref)
        }
        savedDisplayOrigins = [:]
    }

    /// Debug: write the wide-canvas pipeline stages to ~/Desktop/VRDesktop-debug so the merge can
    /// be inspected — stage1_*.jpg = each raw screen capture (pre-merge), stage2.jpg = the single
    /// merged flat atlas (before curve), stage3.jpg = the final curved frame sent to the glasses.
    /// Save a PNG of what the glasses are showing (left eye when stereo) to the Desktop. ⌃⌥P.
    func takeGlassesScreenshot() {
        guard let renderer, arActive else {
            statusMessage = "Start AR first to screenshot the glasses view"; return
        }
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop/Glasses \(f.string(from: Date())).png")
        renderer.onScreenshotComplete = { [weak self] ok, savedURL in
            Task { @MainActor in
                guard let self else { return }
                if ok {
                    NSSound(named: NSSound.Name("Pop"))?.play()
                    NSWorkspace.shared.activateFileViewerSelecting([savedURL])
                    self.statusMessage = "Screenshot saved to Desktop"
                } else {
                    self.statusMessage = "Screenshot failed"
                }
            }
        }
        renderer.screenshotRequest = url
    }

    // MARK: Recording the glasses view (⌃⌥R), mic mute (⌃⌥M)

    let recorder = GlassesRecorder()
    private let systemAudioCapture = SystemAudioCapture()
    private var recordingStartTime: CFTimeInterval = 0
    private var recordingTimer: Timer?
    @Published private(set) var isRecording = false
    @Published var micMuted = false {
        didSet { recorder.micMuted = micMuted; if isRecording { updateRecordingIndicator() } }
    }

    func toggleRecording() {
        guard let renderer, arActive else {
            statusMessage = "Start AR first to record the glasses view"; return
        }
        if isRecording {
            renderer.recordingSink = nil
            renderer.clearRecording()
            isRecording = false
            recordingTimer?.invalidate(); recordingTimer = nil
            if recordSystemAudio {
                let cap = systemAudioCapture
                Task { await cap.stop() }
            }
            recorder.stop { [weak self] url in
                NSSound(named: NSSound.Name("Pop"))?.play()
                if let url {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                    self?.statusMessage = "Recording saved to Movies/VRDesktop"
                } else {
                    self?.statusMessage = "Recording failed"
                }
            }
        } else {
            guard recorder.start() != nil else { statusMessage = "Couldn't start recording"; return }
            recorder.micMuted = micMuted
            recorder.recordSystemAudio = recordSystemAudio
            let rec = recorder
            renderer.recordingSink = { pb, t in rec.appendVideo(pb, time: t) }
            if recordSystemAudio {
                let cap = systemAudioCapture
                Task {
                    do { try await cap.start { sb in rec.appendSystemAudio(sb) } }
                    catch { await MainActor.run { self.statusMessage = "System audio capture failed: \(error.localizedDescription)" } }
                }
            }
            recordingStartTime = CACurrentMediaTime()
            updateRecordingIndicator()
            isRecording = true
            // Tick the in-AR indicator's elapsed timer once a second.
            recordingTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.updateRecordingIndicator() }
            }
            NSSound(named: NSSound.Name("Pop"))?.play()
            statusMessage = "Recording the glasses view…"
        }
    }

    func toggleMicMute() { micMuted.toggle() }

    private func updateRecordingIndicator() {
        let elapsed = CACurrentMediaTime() - recordingStartTime
        let view = RecordingIndicatorView(muted: micMuted, systemAudio: recordSystemAudio, elapsed: elapsed)
        let r = ImageRenderer(content: view)
        r.scale = 2; r.isOpaque = false
        if let img = r.cgImage { renderer?.setRecordingImage(img) }
    }

    func captureDebugStages() {
        guard let renderer, arActive else {
            statusMessage = "Start AR first to capture debug stages"; return
        }
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop/VRDesktop-debug")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // Stage 1: each raw source capture (the flat images, before any merge/curve).
        var stage1: [String] = []
        if let ws = workspaceStore.activeWorkspace {
            let anchored = ws.virtualScreens.filter { $0.showInAR && $0.placement != .floating }
            for (i, cfg) in anchored.enumerated() {
                guard let tex = captures[cfg.id]?.latestTexture else { continue }
                let safe = cfg.name.replacingOccurrences(of: "/", with: "-")
                let url = dir.appendingPathComponent("stage1_\(i)_\(safe).jpg")
                if renderer.dumpTexture(tex, to: url) { stage1.append(url.lastPathComponent) }
            }
        }

        // Stage 2 marker crosshairs (atlas pixels, top-left origin):
        //   red  = sphere wrap centre (the atlas/bounding-box centre the canvas curves around)
        //   green = GUI FOV centre (yaw 0, pitch 0 — straight ahead)
        //   blue = current glasses centre (where the head is pointing right now)
        var markers: [(x: Int, y: Int, color: CGColor)] = []
        if wideCanvas, let m = lastCanvasMapping {
            func clamp(_ v: Double, _ hi: Int) -> Int { Int(min(Double(hi - 1), max(0, v))) }
            // Atlas axes: x = (azimuth − aMin)·pxH, y = (−elevation − bMin)·pxV.
            markers.append((clamp((0 - m.aMin) * m.pxH, m.w), clamp((0 - m.bMin) * m.pxV, m.h),
                           NSColor.systemGreen.cgColor))
            markers.append((m.w / 2, m.h / 2, NSColor.systemRed.cgColor))
            let f = simd_normalize(IMUService.shared.poseStore.latest().orientation.act(SIMD3<Float>(0, 0, -1)))
            let azDeg = Double(atan2(f.x, -f.z)) * 180 / .pi
            let elDeg = Double(asin(max(-1, min(1, f.y)))) * 180 / .pi
            markers.append((clamp((azDeg - m.aMin) * m.pxH, m.w), clamp((-elDeg - m.bMin) * m.pxV, m.h),
                           NSColor.systemBlue.cgColor))
        }
        renderer.debugStage2Markers = markers

        // Stages 2 & 3 are captured by the renderer on its next frame (needs the GPU).
        renderer.onDebugDumpComplete = { [weak self] later in
            DispatchQueue.main.async {
                let all = stage1 + later
                self?.statusMessage = "Debug stages → ~/Desktop/VRDesktop-debug: " + all.joined(separator: ", ")
                DebugLog.shared.log("debug stages written: \(all.joined(separator: ", "))")
            }
        }
        renderer.debugDumpDir = dir
        statusMessage = "Capturing debug stages…"
    }

    static func resolvePhysicalDisplay(uuidString: String) -> CGDirectDisplayID? {
        for screen in NSScreen.screens {
            let id = screenDisplayID(screen)
            if let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(),
               CFUUIDCreateString(nil, uuid) as String == uuidString {
                return id
            }
        }
        return nil
    }

    static func displayUUIDString(_ id: CGDirectDisplayID) -> String? {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuid) as String
    }

    // MARK: Workspace editing

    // The workspace being EDITED (falls back to the displayed/active one).
    private var effectiveEditingWorkspaceID: UUID? { editingWorkspaceID ?? workspaceStore.activeWorkspaceID }
    var editingWorkspace: Workspace? { workspaceStore.workspace(effectiveEditingWorkspaceID) }
    private var editingIsActiveWorkspace: Bool { effectiveEditingWorkspaceID == workspaceStore.activeWorkspaceID }
    /// Name of the workspace being edited (for the Workspace page); top bar uses activeWorkspaceName.
    var displayedWorkspaceName: String { workspaceStore.activeWorkspace?.name ?? "—" }
    var displayedWorkspaceID: UUID? { workspaceStore.activeWorkspaceID }

    /// Editor selection — change which workspace you're editing (does NOT touch the live AR).
    func selectWorkspace(_ id: UUID?) {
        editingWorkspaceID = id
        objectWillChange.send()
    }

    /// Top bar — choose the workspace AR displays (rebuilds the live session if running).
    func setDisplayedWorkspace(_ id: UUID?) {
        guard id != workspaceStore.activeWorkspaceID else { return }
        workspaceStore.activeWorkspaceID = id
        workspaceStore.save()
        syncPhysicalMonitors()
        objectWillChange.send()
        // SPIKE: switch incrementally (reuse live virtual displays of matching size) instead of a full
        // stopAR/startAR rebuild, to avoid the colorsync.displayservices re-scan that every display
        // create/destroy triggers. Falls back to the old restart if AR isn't running.
        if arActive, let ws = workspaceStore.activeWorkspace {
            switchWorkspaceIncremental(to: ws)
        }
    }

    /// SPIKE — incremental workspace switch. Keeps the AR session (and the glasses output window) up,
    /// reuses any live CGVirtualDisplay whose backing size matches a screen in the new workspace, and
    /// only creates/destroys the genuine delta. This removes the per-switch display add/remove churn
    /// that drives the ColorSync runaway. Compare to `restartARIfActive` (full teardown + rebuild).
    ///
    /// Known spike limitations: captures are stopped and rebuilt every switch (cheap, no ColorSync
    /// cost, but a brief reacquire); window-layout restore is best-effort.
    private func switchWorkspaceIncremental(to workspace: Workspace, settled: Bool = false) {
        guard arActive, let renderer else { return }
        // Settle guard, but only when this switch will actually create/destroy displays — a pure
        // same-mode reuse is zero reconfiguration and can proceed regardless of daemon state.
        if !settled {
            let targets = workspace.virtualScreens.filter { $0.showInAR && $0.mirrorOfVirtual == nil }
            if virtualDisplays.wouldChurn(targets) {
                withColorSyncSettle("workspace switch",
                                    toast: "Switching workspace — waiting for the display service to settle…",
                                    onWait: { [weak self] in
                    self?.statusMessage = "Waiting for the display service to settle…"
                }) { [weak self] in self?.switchWorkspaceIncremental(to: workspace, settled: true) }
                return
            }
        }
        let t0 = CACurrentMediaTime()
        snapshotWindowLayout()   // record current apps→screens before the displays move

        // UUIDs of every current virtual display, so we can clean ColorSync profiles for any we destroy
        // (must read them now — they're gone after reconcile).
        let beforeUUIDByDisplayID: [CGDirectDisplayID: String] = Dictionary(
            uniqueKeysWithValues: virtualDisplays.active.values.compactMap { v in
                SystemHealth.displayUUID(v.displayID).map { (v.displayID, $0) }
            })

        // Stop the current captures; displays themselves are reused via reconcile().
        let oldCaptures = captures.values
        captures.removeAll()
        Task { for c in oldCaptures { await c.stop() } }

        // Reconcile the OS virtual displays to the new workspace's own-display screens.
        let targets = workspace.virtualScreens.filter { $0.showInAR && $0.mirrorOfVirtual == nil }
        let recon = virtualDisplays.reconcile(targets)

        // Delete ColorSync profiles only for displays that were actually destroyed.
        let survivingIDs = Set(recon.displayIDs.values)
        let destroyedUUIDs = beforeUUIDByDisplayID.filter { !survivingIDs.contains($0.key) }.map { $0.value }
        if !destroyedUUIDs.isEmpty { SystemHealth.removeDisplayProfiles(uuids: destroyedUUIDs) }

        // Rebuild captures + the rendered scene (mirrors beginAR's assembly).
        var pairs: [(config: VirtualScreenConfig, capture: CaptureSource)] = []
        for config in targets {
            guard let displayID = recon.displayIDs[config.id], displayID != glassesDisplayID else { continue }
            pairs.append((config, makeCapture(config: config, captureDisplayID: displayID)))
        }
        for config in workspace.virtualScreens where config.showInAR && config.mirrorOfVirtual != nil {
            if let capture = captureForConfig(config) { pairs.append((config, capture)) }
        }
        for (uuidString, config) in workspace.physicalInAR where config.showInAR {
            guard let displayID = Self.resolvePhysicalDisplay(uuidString: uuidString),
                  displayID != glassesDisplayID else { continue }
            pairs.append((config, makeCapture(config: config, captureDisplayID: displayID)))
        }
        renderer.setScreens(assembleScene(pairs))

        // HUD follows the displayed workspace.
        let hud = displayedHUDProfile
        widgetManager?.setLayout(widgets: hud?.widgets ?? [], stacks: hud?.stacks ?? [])

        DebugLog.shared.log("workspace switch (incremental): reused \(recon.reused), created \(recon.created), destroyed \(recon.destroyed) display(s) in \(Int((CACurrentMediaTime() - t0) * 1000))ms")

        // Let the new displays settle, then realign the OS arrangement and put windows back.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, self.arActive else { return }
            self.arrangeDisplaysToMatchGUI(force: false)   // only reconfigures if the order changed
            self.applyConfiguredMirrors()
            self.applyAllScreenBackgrounds()
            self.updateCursorConfinement()
            self.maybeRestoreWindowLayout()
        }
    }

    func addWorkspace() {
        let ws = Workspace(name: "Workspace \(workspaceStore.workspaces.count + 1)")
        workspaceStore.append(ws)
        editingWorkspaceID = ws.id     // edit the new one; displayed workspace is unchanged
        syncPhysicalMonitors()
        workspaceStore.save()
        objectWillChange.send()
    }

    /// Duplicate the workspace being edited — a deep copy with a new workspace id and fresh screen ids
    /// but the SAME screen geometry. Handy for testing incremental-switch display reuse: switching
    /// between the original and its copy presents identically-sized screens, so the reconcile can reuse
    /// the live virtual displays instead of recreating them.
    @discardableResult
    func duplicateActiveWorkspace() -> UUID? {
        guard let id = effectiveEditingWorkspaceID, var copy = workspaceStore.workspace(id) else { return nil }
        copy.id = UUID()
        copy.name = copy.name + " Copy"
        copy.virtualScreens = copy.virtualScreens.map { var c = $0; c.id = UUID(); return c }
        workspaceStore.append(copy)
        editingWorkspaceID = copy.id
        syncPhysicalMonitors()
        workspaceStore.save()
        objectWillChange.send()
        return copy.id
    }

    /// Create a new workspace from a curated template (screens pre-placed for readable text on the
    /// glasses) and switch the editor to it. Same flow as `addWorkspace`; the displayed workspace is
    /// unchanged until the user picks it in the top bar.
    func addWorkspaceFromTemplate(_ template: WorkspaceTemplate) {
        let ws = template.makeWorkspace()
        workspaceStore.append(ws)
        editingWorkspaceID = ws.id
        syncPhysicalMonitors() // inject the physical monitors (positioning-only) into every workspace
        // Then place this template's physical monitors centred under its virtual screens.
        if var created = workspaceStore.workspace(ws.id) {
            arrangePhysicalBelowVirtual(&created)
            workspaceStore.updateWorkspace(created)
        }
        workspaceStore.save()
        objectWillChange.send()
    }

    func renameActiveWorkspace(_ name: String) {
        guard var ws = editingWorkspace else { return }
        ws.name = name
        workspaceStore.updateWorkspace(ws)
        workspaceStore.save()
        objectWillChange.send()
    }

    func deleteActiveWorkspace() {
        guard workspaceStore.workspaces.count > 1, let id = effectiveEditingWorkspaceID else { return }
        let wasDisplayed = (id == workspaceStore.activeWorkspaceID)
        workspaceStore.remove(id: id)
        if editingWorkspaceID == id { editingWorkspaceID = workspaceStore.workspaces.first?.id }
        if workspaceStore.activeWorkspaceID == id {
            workspaceStore.activeWorkspaceID = workspaceStore.workspaces.first?.id
        }
        workspaceStore.save()
        objectWillChange.send()
        if wasDisplayed { restartARIfActive() }
    }

    /// Set while we deliberately change the glasses' display mode (e.g. enabling SBS), so a
    /// transient disconnect during renegotiation isn't mistaken for an unplug.
    var switchingDisplayMode = false

    /// If the glasses display vanishes while AR is running (unplugged), tear down cleanly.
    /// Debounced + mode-switch-aware: a momentary drop during SBS renegotiation or a glitch
    /// shouldn't kill the session, only a display that's still gone a moment later.
    private func handleScreenChange() {
        guard arActive, glassesDisplayID != 0, !switchingDisplayMode else { return }
        guard !NSScreen.screens.contains(where: { Self.screenDisplayID($0) == glassesDisplayID }) else { return }
        // Still plugged in but folded into a mirror set: macOS restored a remembered arrangement
        // (e.g. glasses mirroring the main monitor) when our virtual displays appeared. A mirror
        // slave has no NSScreen of its own, so this looks like an unplug — break the mirror instead.
        if unmirrorGlassesIfNeeded() {
            let gid = glassesDisplayID
            DebugLog.shared.log("Output display \(gid) was re-mirrored by macOS — unmirrored")
            return
        }
        let missingID = glassesDisplayID
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.arActive, self.glassesDisplayID == missingID, !self.switchingDisplayMode else { return }
            if !NSScreen.screens.contains(where: { Self.screenDisplayID($0) == missingID }) {
                if self.unmirrorGlassesIfNeeded() { return }
                DebugLog.shared.log("Output display \(missingID) gone — stopping AR")
                self.stopAR()
                self.statusMessage = "Glasses disconnected — AR stopped"
            }
        }
    }

    /// After the Mac wakes, capture streams and the output window are usually dead.
    /// Rebuild the session on the same display if it's still there.
    private func handleSystemWake() {
        guard arActive else { return }
        DebugLog.shared.log("System woke — restarting AR")
        statusMessage = "Woke from sleep — restarting AR…"
        // Preserve the layout snapshot captured before sleep; the windows are currently scattered
        // onto whatever displays survived, so re-snapshotting now would record the wrong layout.
        restartARIfActive(preserveLayout: true)
    }

    /// ColorSync settle guard. Creating/destroying virtual displays while colorsync.displayservices
    /// is mid-burst is what escalates it toward the pinned-CPU wedge (every observed wedge onset in
    /// the July 2026 investigation followed a reconfiguration on a warm daemon; a quiet daemon
    /// never wedged). The daemon's burst cycle has multi-minute idle valleys, so before any display
    /// reconfiguration we sample its CPU and, if it's busy, wait for a valley — bounded by `maxWait`
    /// so the UX can never hang: after that we proceed anyway and log it.
    private func withColorSyncSettle(_ label: String, maxWait: TimeInterval = 12,
                                     toast: String? = nil,
                                     onWait: (() -> Void)? = nil,
                                     then action: @escaping () -> Void) {
        let start = CACurrentMediaTime()
        var waiting = false
        // ps's %cpu is a short-window decaying average and FLUTTERS hard mid-burst (observed
        // 54% → 13% → 48% across 2 s samples while the daemon was continuously busy) — a single
        // low reading proves nothing. Require two consecutive samples < 25% before proceeding;
        // the idle case pays one extra 0.6 s confirm, invisible next to display creation.
        var lowStreak = 0
        var finished = false
        var keyMonitors: [Any] = []
        func removeMonitors() {
            keyMonitors.forEach { NSEvent.removeMonitor($0) }
            keyMonitors = []
        }
        // outcome: .settled (or never waited), .skipped (user pressed ⏎), .timedOut (maxWait hit hot)
        enum SettleOutcome { case settled, skipped, timedOut }
        func proceed(_ outcome: SettleOutcome, cpu: Double) {
            guard !finished else { return }
            finished = true
            removeMonitors()
            let waited = CACurrentMediaTime() - start
            switch outcome {
            case .settled:
                if waiting {
                    self.hideSettleToast()
                    DebugLog.shared.log(String(format: "colorsync settle: %@ proceeding after %.0fs (daemon %.0f%%)", label, waited, cpu))
                } else {
                    // Log the no-wait case too, so "guard passed instantly" is
                    // distinguishable from "guard never ran" when reading the log.
                    DebugLog.shared.log(String(format: "colorsync settle: %@ clear (daemon %.0f%%)", label, cpu))
                }
            case .skipped:
                DebugLog.shared.log(String(format: "colorsync settle: %@ — user skipped the wait after %.0fs (daemon %.0f%%)", label, waited, cpu))
                if toast != nil {
                    self.showSettleWarning("Started without waiting — if things stay sluggish, unplug the glasses for a minute or two.")
                } else {
                    self.hideSettleToast()
                }
            case .timedOut:
                DebugLog.shared.log(String(format: "colorsync settle: %@ did NOT settle after %.0fs (daemon %.0f%%) — proceeding", label, waited, cpu))
                if toast != nil {
                    self.showSettleWarning("Display service didn't settle — continuing anyway. If things stay sluggish, unplug the glasses for a minute or two.")
                } else {
                    self.hideSettleToast()
                }
            }
            action()
        }
        func attempt() {
            DispatchQueue.global(qos: .userInitiated).async {
                let cpu = SystemHealth.processCPU(matching: ["colorsync.displayservices"]).first?.cpu ?? 0
                DispatchQueue.main.async { [weak self] in
                    guard let self, !finished else { return }
                    let waited = CACurrentMediaTime() - start
                    lowStreak = cpu < 25 ? lowStreak + 1 : 0
                    if lowStreak >= 2 {
                        proceed(.settled, cpu: cpu)
                    } else if waited >= maxWait {
                        proceed(waiting ? .timedOut : .settled, cpu: cpu)
                    } else {
                        if cpu >= 25, !waiting {
                            waiting = true
                            onWait?()
                            if let toast {
                                self.showSettleToast(toast + "  (⏎ to continue now)")
                                // ⏎ skips the wait: local monitor when our panel is key, global
                                // monitor for the hotkey-start case (observe-only; needs the AX
                                // permission the app already holds).
                                let isSkipKey: (NSEvent) -> Bool = { $0.keyCode == 36 || $0.keyCode == 76 }
                                if let m = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { ev in
                                    if isSkipKey(ev) { proceed(.skipped, cpu: cpu); return nil }
                                    return ev
                                }) { keyMonitors.append(m) }
                                if let m = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { ev in
                                    if isSkipKey(ev) { proceed(.skipped, cpu: cpu) }
                                }) { keyMonitors.append(m) }
                            }
                            DebugLog.shared.log(String(format: "colorsync settle: daemon busy (%.0f%%) — delaying %@ up to %.0fs", cpu, label, maxWait))
                        }
                        // Fast confirm cadence until a high sample is seen; relaxed while waiting out a burst.
                        DispatchQueue.main.asyncAfter(deadline: .now() + (waiting ? 2 : 0.6)) { attempt() }
                    }
                }
            }
        }
        attempt()
    }

    /// Post-timeout warning: the guard gave up waiting and the action is going ahead on a hot
    /// daemon. Shown for 10 s or until Esc (via the AppDelegate dismissable-overlay registry — no
    /// ad-hoc key monitors here); mirrored into AR (with retries, since an AR start's renderer
    /// isn't live at the moment the timeout fires).
    private var settleWarningDismissAction: (() -> Void)?
    var isSettleWarningVisible: Bool { settleWarningDismissAction != nil }
    func dismissSettleWarning() { settleWarningDismissAction?() }
    /// Fired when a coordinator-owned dismissable overlay (settle warning) shows/hides, so the
    /// AppDelegate can re-evaluate Esc arming.
    var onOverlayVisibilityChanged: (() -> Void)?

    private func showSettleWarning(_ text: String) {
        showSettleToast(text, warning: true)
        for delay: TimeInterval in [2, 4] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.settleToast != nil, self.arActive, let renderer = self.renderer else { return }
                let ir = ImageRenderer(content: SettleToastView(text: text, warning: true))
                ir.scale = 2
                ir.isOpaque = false
                if let cg = ir.cgImage { renderer.setStatusToastImage(cg) }
            }
        }
        settleWarningDismissAction = { [weak self] in
            guard let self else { return }
            self.settleWarningDismissAction = nil
            self.hideSettleToast()
            self.onOverlayVisibilityChanged?()
        }
        onOverlayVisibilityChanged?()
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            self?.settleWarningDismissAction?()   // idempotent: nil after the first call
        }
    }

    /// Small floating "waiting…" toast shown while the settle guard delays a display action, so a
    /// hotkey-triggered AR start doesn't look like the app hung when the control panel is closed.
    /// Non-activating, click-through, auto-hidden the moment the guarded action proceeds.
    private var settleToast: NSPanel?
    private func showSettleToast(_ text: String, warning: Bool = false) {
        hideSettleToast()
        // Mid-session (workspace switch / capture recovery) the user is looking through the
        // glasses, where a desktop panel is invisible — mirror the toast into the AR overlay too.
        if arActive, let renderer {
            let ir = ImageRenderer(content: SettleToastView(text: text, warning: warning))
            ir.scale = 2
            ir.isOpaque = false
            if let cg = ir.cgImage { renderer.setStatusToastImage(cg) }
        }
        let view = NSHostingView(rootView: SettleToastView(text: text, warning: warning))
        view.frame.size = view.fittingSize
        let panel = NSPanel(contentRect: view.frame,
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .transient]
        panel.contentView = view
        if let screen = NSScreen.main {
            let f = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: f.midX - view.frame.width / 2,
                                         y: f.minY + f.height * 0.18))
        }
        panel.orderFrontRegardless()
        settleToast = panel
    }
    private func hideSettleToast() {
        settleToast?.orderOut(nil)
        settleToast = nil
        renderer?.clearStatusToast()
    }

    /// Restart AR on the same output so a workspace change rebuilds its virtual displays.
    /// `preserveLayout` keeps the last good window snapshot instead of re-capturing — used on
    /// wake, where the windows have already scattered onto the wrong displays.
    private func restartARIfActive(preserveLayout: Bool = false) {
        guard arActive, lastOutputScreenID != 0 else { return }
        let id = lastOutputScreenID
        stopAR(snapshotLayout: !preserveLayout)
        // The display can take a few seconds to re-enumerate (after wake/replug); retry.
        retryStartAR(displayID: id, attemptsLeft: 6)
    }

    private func retryStartAR(displayID id: CGDirectDisplayID, attemptsLeft: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self, !self.arActive else { return }
            if let screen = NSScreen.screens.first(where: { Self.screenDisplayID($0) == id }) {
                self.startAR(on: screen)
            } else if attemptsLeft > 1 {
                self.retryStartAR(displayID: id, attemptsLeft: attemptsLeft - 1)
            } else {
                self.statusMessage = "Output display didn't return — pick it and Start AR again"
            }
        }
    }

    // MARK: Screen editing (live add / remove)

    func addVirtualScreen(_ config: VirtualScreenConfig) {
        guard var ws = editingWorkspace else { return }
        ws.virtualScreens.append(config)
        workspaceStore.updateWorkspace(ws)
        workspaceStore.save()
        objectWillChange.send()
        // Only touch the live AR when we're editing the workspace that's actually displayed.
        guard arActive, editingIsActiveWorkspace, config.showInAR,
              let displayID = virtualDisplays.create(config) ?? nil,
              displayID != glassesDisplayID else { return }
        _ = makeCapture(config: config, captureDisplayID: displayID)
        liveUpdateScreens()
    }

    func removeScreen(id: UUID) {
        guard var ws = editingWorkspace else { return }
        if let idx = ws.virtualScreens.firstIndex(where: { $0.id == id }) {
            ws.virtualScreens.remove(at: idx)
        } else if let key = ws.physicalInAR.first(where: { $0.value.id == id })?.key {
            ws.physicalInAR.removeValue(forKey: key)
        } else {
            return
        }
        workspaceStore.updateWorkspace(ws)
        workspaceStore.save()
        objectWillChange.send()
        guard editingIsActiveWorkspace else { return } // editing a non-displayed workspace: no live ops
        if let capture = captures[id] {
            captures.removeValue(forKey: id)
            Task { await capture.stop() }
        }
        // Grab the virtual display's UUID before tearing it down, then delete its now-orphaned
        // per-display ColorSync profile so the registry doesn't accumulate stale entries (a driver of
        // the colorsync.displayservices runaway). Physical screens have no virtual displayID here, so
        // their profiles (e.g. the glasses, built-in) are never touched.
        let removedProfileUUID = virtualDisplays.displayID(for: id).flatMap { SystemHealth.displayUUID($0) }
        virtualDisplays.destroy(id) // no-op if it was a physical screen
        if let removedProfileUUID { SystemHealth.removeDisplayProfiles(uuid: removedProfileUUID) }
        liveUpdateScreens()
    }

    // MARK: HUD widgets

    // The HUD profile is owned by the workspace (workspace.hudProfileID). "Editing" follows the
    // workspace being edited; "displayed" follows the active workspace.
    private func hudProfile(for ws: Workspace?) -> HUDProfile? {
        workspaceStore.hudProfile(ws?.hudProfileID) ?? workspaceStore.hudProfiles.first
    }
    var editingHUDProfile: HUDProfile? { hudProfile(for: editingWorkspace) }
    private var displayedHUDProfile: HUDProfile? { hudProfile(for: workspaceStore.activeWorkspace) }
    private var editingIsActiveHUD: Bool { editingHUDProfile?.id == displayedHUDProfile?.id }

    var widgets: [HUDWidget] { editingHUDProfile?.widgets ?? [] }

    func addWidget(kind: WidgetKind) {
        guard var p = editingHUDProfile else { return }
        // Fan new widgets out a little so they don't stack exactly.
        let n = p.widgets.count
        p.widgets.append(HUDWidget(kind: kind,
                                   yawDegrees: -14 + Double(n % 3) * 14,
                                   pitchDegrees: 8 - Double(n / 3) * 10))
        commitHUD(p)
    }

    func updateWidget(_ widget: HUDWidget) {
        guard var p = editingHUDProfile,
              let i = p.widgets.firstIndex(where: { $0.id == widget.id }) else { return }
        p.widgets[i] = widget
        commitHUD(p)
    }

    /// Drag-and-drop move: put `id` into `stackID` (nil = standalone), inserted just before
    /// `beforeID` in the widget array (which drives stack order), or at the end if `beforeID` is nil.
    func moveWidget(_ id: UUID, toStack stackID: UUID?, before beforeID: UUID?) {
        guard var p = editingHUDProfile,
              let idx = p.widgets.firstIndex(where: { $0.id == id }), id != beforeID else { return }
        var w = p.widgets.remove(at: idx)
        w.stackID = stackID
        if let beforeID, let bi = p.widgets.firstIndex(where: { $0.id == beforeID }) {
            p.widgets.insert(w, at: bi)
        } else {
            p.widgets.append(w)
        }
        commitHUD(p)
    }

    func removeWidget(id: UUID) {
        guard var p = editingHUDProfile,
              let i = p.widgets.firstIndex(where: { $0.id == id }) else { return }
        p.widgets.remove(at: i)
        commitHUD(p)
    }

    // MARK: HUD stacks

    var stacks: [HUDStack] { editingHUDProfile?.stacks ?? [] }

    func addStack() {
        guard var p = editingHUDProfile else { return }
        let n = p.stacks.count
        p.stacks.append(HUDStack(name: "Stack \(n + 1)",
                                 yawDegrees: -14 + Double(n % 3) * 16, pitchDegrees: 8))
        commitHUD(p)
    }

    func updateStack(_ stack: HUDStack) {
        guard var p = editingHUDProfile,
              let i = p.stacks.firstIndex(where: { $0.id == stack.id }) else { return }
        p.stacks[i] = stack
        commitHUD(p)
    }

    func removeStack(id: UUID) {
        guard var p = editingHUDProfile,
              let i = p.stacks.firstIndex(where: { $0.id == id }) else { return }
        p.stacks.remove(at: i)
        // Release its members back to standalone.
        for j in p.widgets.indices where p.widgets[j].stackID == id { p.widgets[j].stackID = nil }
        commitHUD(p)
    }

    /// Hide / show the head-locked HUD widgets in the AR scene (⌃⌥I).
    func toggleHUD() { widgetManager?.toggleHidden() }

    // MARK: System health (Diagnostics page)

    @Published var processMonitorEnabled: Bool = UserDefaults.standard.bool(forKey: "processMonitorEnabled") {
        didSet {
            UserDefaults.standard.set(processMonitorEnabled, forKey: "processMonitorEnabled")
            updateHealthTimer()
        }
    }
    @Published var processSamples: [ProcessSample] = []
    @Published var displayProfileCount = 0
    @Published var displayConfigCount = 0
    /// Live CPU% of colorsync.displayservices — the runaway metric. Sampled even without full process
    /// monitoring so the pinned state is visible at a glance.
    @Published var colorSyncDaemonCPU: Double = 0
    private var healthTimer: Timer?

    /// Detection-only ColorSync runaway monitor. Auto-remediation (sweep + daemon bounce) was
    /// removed: the 2026-07-02 WindowServer crash proved bouncing doesn't cure the Air-2 self-loop
    /// (it re-pegged within ~2 min of every bounce, then WindowServer was watchdog-killed). Only
    /// replugging the glasses / a reboot fixes it, so all we can usefully do is warn loudly.
    let colorSyncWatchdog = ColorSyncWatchdog()
    /// Show an alert when colorsync.displayservices stays pinned (the state that has twice ended in
    /// a WindowServer watchdog kill = full session reset). Off by default; persisted.
    @Published var colorSyncAlertEnabled: Bool =
        UserDefaults.standard.object(forKey: "colorSyncAlertEnabled") as? Bool ?? false {
        didSet {
            UserDefaults.standard.set(colorSyncAlertEnabled, forKey: "colorSyncAlertEnabled")
            colorSyncWatchdog.setEnabled(colorSyncAlertEnabled)
        }
    }
    /// Set when a pinned runaway has been detected (the OS-side Air-2 self-loop). Surfaced on the
    /// Diagnostics page; cleared on the next manual clean.
    @Published var colorSyncRunawayWarning = false

    /// Heads-up that the runaway has been pinned for 6+ min (the wedge, not a benign burst).
    /// Deliberately gentle — informational style, calm wording — since there's ~25–40 min of
    /// runway before the session is actually at risk; the point is awareness, not panic.
    private func presentColorSyncRunawayAlert(cpu: Double) {
        colorSyncRunawayWarning = true
        statusMessage = "ColorSync has been busy at \(Int(cpu))% for a while — replug the glasses when convenient."
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "The display colour service is running high"
        alert.informativeText =
            "macOS's colour service has been stuck at \(Int(cpu))% CPU for several minutes — a known "
            + "macOS quirk with the glasses connected (it happens under XREAL's own app too), and not "
            + "something this app can clear.\n\nNo rush, but if it stays stuck the Mac gets sluggish "
            + "and the display session can eventually reset. When convenient, unplug the glasses "
            + "and leave them unplugged until it clears — usually under a minute, though deep "
            + "episodes can take a few minutes to drain. Then plug them back in."
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    /// Detector + auto-restart for a silently dead IMU stream (issue #3): anchored screens freeze
    /// and behave like follow mode with no error anywhere. Fed from updateStats()'s 0.5s tick.
    let imuWatchdog = IMUStreamWatchdog()
    /// Auto-restart head tracking when the stream stalls, and warn if restarts don't revive it.
    /// On by default — unlike the ColorSync monitor this is a silent correctness loss (anchor mode
    /// quietly becomes follow mode) and the auto-restart is harmless. Persisted.
    @Published var imuWatchdogEnabled: Bool =
        UserDefaults.standard.object(forKey: "imuWatchdogEnabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(imuWatchdogEnabled, forKey: "imuWatchdogEnabled")
            imuWatchdog.enabled = imuWatchdogEnabled
        }
    }
    /// Set when the IMU stream stayed dead through all automatic restarts. Surfaced on the
    /// Diagnostics page; cleared automatically when samples flow again.
    @Published var imuStallWarning = false
    /// Debug hook: launch with ARWM_SIMULATE_IMU_STALL=1 to feed the watchdog a zero rate (the
    /// real rate is untouched), exercising detect → restart → alert without hardware.
    private let simulateIMUStall = ProcessInfo.processInfo.environment["ARWM_SIMULATE_IMU_STALL"] == "1"

    /// All IMU restarts failed — the stream is dead but the display link is fine, so the user sees
    /// screens that follow their head. No modal (they're wearing the glasses and a dialog on a
    /// follow-behaving screen is hostile): banner + status + a spoken heads-up, auto-cleared on
    /// recovery. Wording covers the known non-bug cause — the glasses' own follow mode (issue #3).
    private func presentIMUStallAlert() {
        imuStallWarning = true
        statusMessage = "No head-tracking data from the glasses — anchored screens will follow your "
            + "head. If the glasses are in their own follow/smoothing mode, switch them to anchor "
            + "(native) mode; otherwise unplug and replug the USB cable."
        announcer.speak("Head tracking lost. Check the glasses are in anchor mode, or replug them.")
        DebugLog.shared.log("IMU watchdog: stream still dead after restarts — user alerted")
    }

    /// Diagnostics "Preview" button: show the stuck alert with a sample value so its tone/wording
    /// can be checked without waiting for a real wedge. Resets the sticky warning banner after.
    func previewColorSyncAlert() {
        presentColorSyncRunawayAlert(cpu: 73)
        colorSyncRunawayWarning = false
        statusMessage = "That was a preview — ColorSync is fine."
    }

    // "Clean ColorSync now" was removed 2026-07-02: its daemon bounce is proven futile against the
    // self-loop (see ColorSyncWatchdog), and the orphan-profile sweep it also did already runs
    // automatically at launch and on Stop AR — the button was a false affordance.

    /// Clear the WindowServer saved-arrangement registry in BOTH locations: the user-level ByHost
    /// plist (plain delete) and the SYSTEM-level /Library/Preferences copy (root-owned — asks for an
    /// admin password via the standard macOS prompt). Clearing only the user copy didn't stick
    /// across a logout (2026-07-02), most likely because the system copy re-seeds it — so the full
    /// clear removes both, after which a log out should be enough to apply.
    func clearSavedDisplayConfigs() {
        let userCleared = SystemHealth.clearSavedDisplayConfigs()
        var parts: [String] = userCleared > 0 ? ["cleared \(userCleared) user config file(s)"] : []

        if SystemHealth.systemDisplayConfigExists {
            // Root-owned: run the delete with admin rights via the standard macOS auth prompt. The
            // path is a fixed constant — never user input.
            let src = "do shell script \"rm -f \(SystemHealth.systemDisplayConfigPath)\" with administrator privileges"
            var error: NSDictionary?
            NSAppleScript(source: src)?.executeAndReturnError(&error)
            if let error {
                let code = (error[NSAppleScript.errorNumber] as? Int) ?? 0
                DebugLog.shared.log("system display-config clear failed: \(error)")
                parts.append(code == -128 ? "system copy skipped (cancelled)"
                                          : "system copy NOT cleared (admin rights needed)")
            } else {
                parts.append("cleared the system copy")
                DebugLog.shared.log("cleared system display-config plist")
            }
        }

        statusMessage = parts.isEmpty
            ? "No saved display-arrangement files to clear."
            : parts.joined(separator: "; ").capitalized + ". Log out and back in to apply."
        refreshHealthNow()
    }

    /// Ask macOS to log out, so the just-cleared display registry is rebuilt fresh at next login.
    /// This does NOT happen on its own — only when the user explicitly chooses it. loginwindow shows
    /// its own confirmation, so it's never silent. Best-effort: if the Apple-events automation
    /// prompt is denied, we tell the user to log out manually.
    func logOutNow() {
        let script = NSAppleScript(source: "tell application \"loginwindow\" to «event aevtlogo»")
        var error: NSDictionary?
        script?.executeAndReturnError(&error)
        if let error {
            DebugLog.shared.log("logout request failed: \(error)")
            statusMessage = "Couldn't start the logout automatically — log out manually to apply (allow Automation if prompted)."
        }
    }

    private func updateHealthTimer() {
        healthTimer?.invalidate(); healthTimer = nil
        guard processMonitorEnabled else { return }
        refreshHealthNow()
        let t = Timer(timeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshHealthNow() }
        }
        RunLoop.main.add(t, forMode: .common)
        healthTimer = t
    }

    /// Recompute the live display list + output-window info (used by the Diagnostics page; called
    /// from updateStats while AR is off, and on demand while the Diagnostics page is visible so it
    /// stays current during AR without the continuous @Published writes that cause head-tracking judder).
    func refreshDisplayDiagnostics() {
        if let info = renderer?.outputWindowInfo {
            let name = info.displayID != 0 ? cachedScreenName(displayID: info.displayID, screen: nil) : "none"
            outputWindowInfo = "window \(Int(info.frame.width))×\(Int(info.frame.height)) at (\(Int(info.frame.origin.x)),\(Int(info.frame.origin.y))) on \(name)"
        } else {
            outputWindowInfo = "—"
        }
        screenList = NSScreen.screens.map { screen in
            let name = cachedScreenName(displayID: Self.screenDisplayID(screen), screen: screen)
            return "\(name): \(Int(screen.frame.width))×\(Int(screen.frame.height)) at (\(Int(screen.frame.origin.x)),\(Int(screen.frame.origin.y))) scale \(screen.backingScaleFactor)"
        }
    }

    /// Refresh the health readouts off the main thread (cheap, runs `ps` + counts files).
    func refreshHealthNow() {
        refreshDisplayDiagnostics()
        let wantProcesses = processMonitorEnabled
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let samples = wantProcesses ? SystemHealth.processCPU(matching: SystemHealth.watchedProcesses) : []
            // Always sample the colour daemon's CPU (the live runaway metric), even without full
            // process monitoring — it's a single cheap `ps` for one process.
            let cds = SystemHealth.processCPU(matching: ["colorsync.displayservices"]).first?.cpu ?? 0
            let profiles = SystemHealth.colorSyncDisplayProfileCount()
            let configs = SystemHealth.displayConfigCount()
            DispatchQueue.main.async {
                guard let self else { return }
                self.processSamples = samples
                self.colorSyncDaemonCPU = cds
                self.displayProfileCount = profiles
                self.displayConfigCount = configs
            }
        }
    }

    // MARK: HUD profiles

    var hudProfiles: [HUDProfile] { workspaceStore.hudProfiles }
    /// The HUD profile the edited workspace uses (drives the HUD page + the Workspace-page picker).
    var activeHUDProfileID: UUID? { editingHUDProfile?.id }
    var activeHUDProfileName: String { editingHUDProfile?.name ?? "—" }

    /// Assign a HUD profile to the workspace being edited (the workspace owns its HUD). Applies
    /// live only if that workspace is the one being displayed.
    func selectHUDProfile(_ id: UUID?) {
        guard var ws = editingWorkspace else { return }
        ws.hudProfileID = id
        workspaceStore.updateWorkspace(ws)
        workspaceStore.save()
        objectWillChange.send()
        pushDisplayedHUDIfNeeded()
    }

    func addHUDProfile(name: String = "") {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        let p = HUDProfile(name: trimmed.isEmpty ? "HUD \(hudProfiles.count + 1)" : trimmed)
        workspaceStore.appendHUDProfile(p)
        selectHUDProfile(p.id)   // assign the new profile to the edited workspace
    }

    func renameHUDProfile(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, var p = editingHUDProfile else { return }
        p.name = trimmed
        workspaceStore.updateHUDProfile(p)
        workspaceStore.save()
        objectWillChange.send()
    }

    func deleteHUDProfile(id: UUID) {
        workspaceStore.removeHUDProfile(id: id)
        if workspaceStore.hudProfiles.isEmpty { workspaceStore.appendHUDProfile(HUDProfile(name: "Default")) }
        let fallback = workspaceStore.hudProfiles.first?.id
        for ws in workspaceStore.workspaces where ws.hudProfileID == id {
            var w = ws; w.hudProfileID = fallback; workspaceStore.updateWorkspace(w)
        }
        workspaceStore.save()
        objectWillChange.send()
        pushDisplayedHUDIfNeeded()
    }

    /// Push the displayed workspace's HUD profile to the renderer when AR is running.
    private func pushDisplayedHUDIfNeeded() {
        guard arActive else { return }
        let p = displayedHUDProfile
        widgetManager?.setLayout(widgets: p?.widgets ?? [], stacks: p?.stacks ?? [])
    }

    /// Commit edits to the edited workspace's HUD profile. Pushes to AR only when that profile is
    /// the one currently displayed (so editing a different workspace's HUD doesn't disturb the live one).
    private func commitHUD(_ profile: HUDProfile) {
        workspaceStore.updateHUDProfile(profile)
        workspaceStore.save()
        objectWillChange.send()
        if arActive && editingIsActiveHUD {
            widgetManager?.setLayout(widgets: profile.widgets, stacks: profile.stacks)
        }
    }

    /// All editable screens in the active workspace, for the UI list and Layout map: virtual
    /// screens plus connected physical monitors (excluding mirror targets, which are shown via
    /// the virtual screen mirrored onto them).
    func editableScreens() -> [VirtualScreenConfig] {
        guard let ws = editingWorkspace else { return [] }
        let physical = ws.physicalInAR
            .filter { isLayoutPhysical(uuid: $0.key) }
            .values.sorted { $0.name < $1.name }
        return ws.virtualScreens + physical
    }

    /// True if the screen is a real (physical) monitor mirrored into AR rather than a virtual one.
    func isPhysicalScreen(_ id: UUID) -> Bool {
        editingWorkspace?.physicalInAR.values.contains { $0.id == id } ?? false
    }

    func bindingForScreen(id: UUID) -> VirtualScreenConfig? {
        guard let ws = editingWorkspace else { return nil }
        return ws.virtualScreens.first { $0.id == id }
            ?? ws.physicalInAR.values.first { $0.id == id }
    }

    func updateScreen(_ config: VirtualScreenConfig) {
        guard var ws = editingWorkspace else { return }
        // Live display ops only when editing the workspace that's actually displayed.
        let live = arActive && editingIsActiveWorkspace
        let existing = ws.virtualScreens.first(where: { $0.id == config.id })
        var physicalKey: String?
        let priorShowInAR: Bool?
        if let i = ws.virtualScreens.firstIndex(where: { $0.id == config.id }) {
            priorShowInAR = existing?.showInAR
            ws.virtualScreens[i] = config
        } else if let entry = ws.physicalInAR.first(where: { $0.value.id == config.id }) {
            physicalKey = entry.key
            priorShowInAR = entry.value.showInAR
            ws.physicalInAR[entry.key] = config
        } else {
            return
        }
        workspaceStore.updateWorkspace(ws)
        workspaceStore.save()
        objectWillChange.send()
        guard live else { return } // editing a non-displayed workspace: persist only, don't touch AR

        let resolutionChanged = existing.map { $0.width != config.width || $0.height != config.height || $0.hiDPI != config.hiDPI } ?? false
        if resolutionChanged {
            if let capture = captures.removeValue(forKey: config.id) {
                Task { await capture.stop() }
            }
            virtualDisplays.destroy(config.id)
            if config.showInAR,
               let displayID = virtualDisplays.create(config),
               displayID != glassesDisplayID {
                _ = makeCapture(config: config, captureDisplayID: displayID)
            }
        }

        // Physical monitor toggled between positioning-only (green) and mirrored-into-AR
        // (orange) live: start or stop its capture so the change takes effect without a restart.
        if let uuid = physicalKey, priorShowInAR != config.showInAR {
            if config.showInAR, captures[config.id] == nil,
               let displayID = Self.resolvePhysicalDisplay(uuidString: uuid),
               displayID != glassesDisplayID {
                _ = makeCapture(config: config, captureDisplayID: displayID)
            } else if !config.showInAR, let capture = captures.removeValue(forKey: config.id) {
                Task { await capture.stop() }
            }
        }

        // Apply the desktop background live when it (or the resolution, which recreates the
        // display and drops the wallpaper) changed.
        let backgroundChanged = existing?.background != config.background
        if physicalKey == nil, backgroundChanged || resolutionChanged,
           let displayID = virtualDisplays.displayID(for: config.id) {
            ScreenBackgroundApplier.apply(config.background, toDisplayID: displayID)
        }

        liveUpdateScreens()
    }

    /// Path of the static test image rendered by the dumb-AR experiment.
    static let staticImageURL = URL(fileURLWithPath:
        "/Users/paulketelle/Desktop/VRDesktop-debug/stage2.jpg")

    /// EXPERIMENT (branch: static-image-ar): render ONE static image to the spatial scene with
    /// no capture and no virtual displays. Everything else (display link, output window, head
    /// tracking) is identical to real AR — so if this still jitters, the cause is the AR
    /// presentation path itself, not the capture / virtual-display machinery.
    func startStaticImageAR(on screen: NSScreen) {
        guard let renderer, !arActive else { return }
        guard let tex = renderer.loadTexture(contentsOf: Self.staticImageURL) else {
            statusMessage = "Static AR: couldn't load \(Self.staticImageURL.lastPathComponent)"
            return
        }
        let aspect = Float(tex.width) / Float(max(1, tex.height))
        // A single anchored, auto-curved screen filling the view — mirrors how the real merged
        // canvas is placed, minus all the live machinery.
        let imageScreen = SceneScreen(
            id: UUID(),
            yaw: 0, pitch: 0,
            distance: 2.0,
            widthMeters: 3.2,
            aspect: aspect,
            curveH: 0, autoCurveH: true,
            headLocked: false,
            textureProvider: { tex })
        renderer.setScreens([imageScreen])
        glassesDisplayID = Self.screenDisplayID(screen)
        // Apply the chosen output rate before opening the window (no live link yet → safe).
        if glassesRefreshRate > 0 {
            DisplayModeSwitcher.switchTo(displayID: glassesDisplayID, width: 1920, height: 1080,
                                         refresh: glassesRefreshRate)
        }
        arActive = true
        windowDragMonitor.start()
        imuWatchdog.deferChecks(for: 5, now: CACurrentMediaTime())
        lastWindowSnapshot = CACurrentMediaTime()
        if arActivity == nil {
            arActivity = ProcessInfo.processInfo.beginActivity(
                options: [.latencyCritical, .userInitiated, .idleSystemSleepDisabled],
                reason: "static image AR experiment")
        }
        renderer.startOutput(on: screen)
        outputScreenName = screen.localizedName
        statusMessage = "Static-image AR on \(screen.localizedName) (\(tex.width)×\(tex.height)) — no capture/virtual displays"
        DebugLog.shared.log("startStaticImageAR on '\(screen.localizedName)' tex=\(tex.width)x\(tex.height)")
    }

    /// Stop AR. `snapshotLayout` records where each app window currently sits so it can be
    /// restored next time — pass false when the windows have ALREADY been scattered (e.g. the
    /// displays dropped out during sleep), so we don't overwrite the good pre-sleep snapshot.
    func stopAR(snapshotLayout: Bool = true) {
        guard arActive else { return }
        DebugLog.shared.log("stopAR(snapshotLayout: \(snapshotLayout))")
        mediaPlayer?.setAR(active: false)              // pause the video when AR stops
        endFullscreenCaptureIdle()                     // undo any fullscreen capture pause
        if isRecording { toggleRecording() } // finalise any in-progress recording
        // Record which apps are on which screen BEFORE the virtual displays are destroyed
        // (destroying them makes macOS scatter their windows onto other displays).
        if snapshotLayout { snapshotWindowLayout() }
        if let arActivity { ProcessInfo.processInfo.endActivity(arActivity); self.arActivity = nil }
        let wasStereo = stereoEnabled
        cursorConfiner.stop()
        windowDragMonitor.stop()   // dot-grid drag detection is AR-only (and clears the grid)
        // Tear the display link down BEFORE reverting the SBS display mode (reconfiguring a
        // display under a live CAMetalDisplayLink crashes QuartzCore).
        renderer?.stopOutput()
        if wasStereo {
            renderer?.stereoEnabled = false
            stereoEnabled = false
            if glassesDisplayID != 0 {
                DisplayModeSwitcher.switchTo(displayID: glassesDisplayID, width: 1920, height: 1080)
            }
            MCUService.shared.setDisplayMode(.mono1080p60)
        }
        renderer?.setScreens([])
        let activeCaptures = captures.values
        captures.removeAll()
        Task { for c in activeCaptures { await c.stop() } }
        // Grab the virtual displays' UUIDs before tearing them down so we can delete their now-orphaned
        // per-display ColorSync profiles — otherwise every AR session leaves them behind to accumulate
        // and bloat the registry (the colorsync.displayservices runaway). removeScreen already does this
        // for one-off removals; this covers the whole-session teardown / quit path.
        let teardownUUIDs = virtualDisplays.active.values.compactMap { SystemHealth.displayUUID($0.displayID) }
        virtualDisplays.destroyAll() // destroying virtual displays auto-breaks their mirrors
        if !teardownUUIDs.isEmpty { SystemHealth.removeDisplayProfiles(uuids: teardownUUIDs) }
        intentionalMirrors.removeAll()
        // Put the user's real desktop arrangement back the way it was before AR moved things.
        restoreDisplayArrangement()
        widgetManager?.stop()
        focusedScreenID = nil // never let a session restart focused
        preFocusCursor = nil
        screensHidden = false
        glassesDisplayID = 0
        arActive = false
        imuWatchdog.reset()   // a stall episode shouldn't outlive the session it happened in
        imuStallWarning = false
        lastArrangementSignature = []
        outputScreenName = nil
        statusMessage = "AR stopped"
        onARStopped?()   // AppDelegate dismisses any AR-rendered overlays (help/find-cursor/…)
    }

    func saveWorkspaces() { workspaceStore.save() }

    func moveOutputWindow(x: Double, y: Double) {
        renderer?.moveOutput(to: CGPoint(x: x, y: y))
    }
}


/// Content of the settle-guard toast: spinner + one line, capsule dark background.
private struct SettleToastView: View {
    let text: String
    var warning: Bool = false
    var body: some View {
        HStack(spacing: 10) {
            if warning {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
            } else {
                ProgressView().controlSize(.small)
            }
            Text(text).font(.callout)
        }
        // NSHostingView.fittingSize (used to size the desktop panel) returns the COMPRESSED
        // minimum, which let the Text truncate long warnings with an ellipsis ("…or tw…").
        // fixedSize makes the ideal single-line width non-negotiable.
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(warning ? Color.yellow.opacity(0.5) : Color.white.opacity(0.15)))
    }
}
