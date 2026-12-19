import Foundation
import Combine
import UIKit
import MWDATCore
import MWDATCamera
import MWDATInputs
import MWDATSpeech
import CallKit

/// Glasses gestures the app understands (translated from `MWDATInputs.InputEvent`)
enum GlassesGesture: Equatable {
    /// Double tap on the touchpad (or action button): listen immediately, without a wake word
    case listen
    /// Capture button pressed briefly: take a photo and ask “What do you see?”
    case photo
    /// Back gesture: cancel the answer or listening (real glasses don't deliver it yet, according to Meta)
    case cancel
}

/// Camera and gestures of the Ray-Ban Meta (Gen 1 and Gen 2) via the Meta Wearables DAT SDK 1.x.
///
/// As with Meta AI, the glasses do NOT film constantly: they are only “ready”. The device session stays
/// open so that touchpad and capture button events arrive (experimental module `MWDATInputs`) – the
/// camera, however, only starts for a photo (camera → stream → photo) and switches off again after a short
/// grace period. If gestures are turned off, the session ends together with the camera.
///
/// v8.2: a started session costs the glasses about 12 % battery per hour, so the session is only kept
/// started while Claude is in use. See "Idle connection policy" below: the app pauses ("parks") the
/// session when idle, and the touchpad tap that resumes it is taken as "listen".
///
/// Flow according to the SDK: registration → camera permission → start DeviceSession →
/// wait for `.started` → attach inputs · per photo: add camera → audio (HFP) → stream.
@MainActor
final class RayBanManager: NSObject, ObservableObject, FrameSource {

    // MARK: FrameSource

    @Published private(set) var latestFrame: Data?
    @Published private(set) var latestImage: UIImage?
    @Published private(set) var isRunning: Bool = false
    @Published private(set) var connectionStatus: FrameSourceStatus = .disconnected
    @Published private(set) var frameCount: Int = 0
    let sourceType: FrameSourceType = .rayBan

    // MARK: Device status

    @Published private(set) var glassesName: String = "Not connected"
    @Published private(set) var deviceModel: String?
    @Published private(set) var batteryLevel: Int?
    @Published private(set) var hingesOpen: Bool?
    @Published private(set) var hasActiveDevice: Bool = false
    @Published private(set) var isRegistered: Bool = false
    @Published private(set) var registrationLabel: String = "Not registered"
    @Published private(set) var updateHint: String?

    // MARK: Gestures

    /// Touchpad and capture button events are currently reaching the app
    @Published private(set) var gesturesActive: Bool = false
    /// Why gestures don't work (e.g. not enabled)
    @Published private(set) var gestureHint: String?
    /// Recent gesture diagnostics, newest first (shown in Settings)
    @Published private(set) var gestureLog: [String] = []
    /// A capture short press waits briefly: a double press arrives as short press + double press
    private var pendingCaptureShortPress: Task<Void, Never>?
    /// Last time any gesture event arrived from the glasses
    @Published private(set) var lastGestureAt: Date?

    private static let logTimeFormat: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f
    }()

    func logGesture(_ line: String) {
        print("[Glasses] \(line)")
        DiagLog.shared.log(line)
        gestureLog.insert("\(Self.logTimeFormat.string(from: Date()))  \(line)", at: 0)
        if gestureLog.count > 150 { gestureLog.removeLast(gestureLog.count - 150) }
    }

    /// Input events received since the app started (0 with "Inputs state: active" = the glasses send nothing)
    @Published private(set) var gestureEventCount = 0
    /// Single tap pauses the session (system gesture) → resume at once and treat it as "listen"
    var tapToTalk = true
    /// Switch the glasses to call audio (HFP) before the camera stream starts. Off with the battery saver.
    var audioWithCamera = true
    /// Test: keep the camera stream running while gestures are on (Meta's sample only uses inputs next to a running camera)
    var keepCameraForGestures = false {
        didSet {
            guard keepCameraForGestures != oldValue else { return }
            logGesture("Keep camera for gestures: \(keepCameraForGestures ? "on" : "off")")
            if keepCameraForGestures {
                if gesturesEnabled, deviceSession != nil { prepareCapture() }
            } else if camera != nil {
                scheduleIdleStop()
            }
        }
    }
    private var resumeTask: Task<Void, Never>?
    private var lastTapTalkAt: Date = .distantPast
    private var lastDonChangeAt: Date = .distantPast
    private var recentResumes: [Date] = []
    private var keepCameraRestarts = 0
    private var inputsAfterStream = false
    private var inputsActiveSince: Date?
    private var eventsAtAttach = 0

    /// One line that says in which setup the app runs – needed to read the gesture log
    private func logEnvironment(_ session: DeviceSession) {
        let mwdat = Bundle.main.object(forInfoDictionaryKey: "MWDAT") as? [String: Any]
        let appID = (mwdat?["MetaAppID"] as? String) ?? ""
        let devMode = appID.isEmpty || appID == "0" || appID.hasPrefix("$(")
        let sdkBundle = Bundle.allFrameworks.first { $0.bundleURL.lastPathComponent == "MWDATCore.framework" }
        let sdk = (sdkBundle?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "?"
        let device = session.device
        let type = device.map { Self.modelName($0.deviceType()) } ?? "?"
        let compat = device.map { "\($0.compatibility())" } ?? "?"
        logGesture("Env: SDK \(sdk) · \(devMode ? "Developer Mode (no MetaAppID)" : "MetaAppID set (attestation)") · bundle \(Bundle.main.bundleIdentifier ?? "?") · \(type) · compat \(compat)")
    }

    private var contextLabel: String {
        "camera \(camera == nil ? "off" : (isRunning ? "streaming" : "starting")) · audio \(AudioSessionManager.shared.currentRouteLabel) · wear \(lastDonState ?? "?")"
    }

    // MARK: SDK log file (the SDK writes its own log – shows what the glasses really answer)

    /// Last lines of the SDK's own log that concern inputs, capabilities and the session.
    /// Runs off the main thread; returns a note if the SDK wrote no file.
    nonisolated static func sdkLogTail(maxLines: Int = 60) async -> [String] {
        await Task.detached(priority: .utility) { readSDKLogTail(maxLines: maxLines) }.value
    }

    private nonisolated static func readSDKLogTail(maxLines: Int) -> [String] {
        let fm = FileManager.default
        let home = URL(fileURLWithPath: NSHomeDirectory())
        var found: [URL] = []
        for sub in ["Library", "Documents", "tmp"] {
            guard let walker = fm.enumerator(at: home.appendingPathComponent(sub), includingPropertiesForKeys: nil) else { continue }
            while let url = walker.nextObject() as? URL {
                if url.lastPathComponent.hasPrefix("MetaWearablesDAT") { found.append(url) }
            }
        }
        guard !found.isEmpty else { return ["SDK log file (MetaWearablesDAT*.log) not found in the app sandbox"] }
        func modified(_ url: URL) -> Date {
            let attributes = try? fm.attributesOfItem(atPath: url.path)
            return (attributes?[.modificationDate] as? Date) ?? .distantPast
        }
        let newest = found.max { modified($0) < modified($1) } ?? found[0]
        guard let handle = try? FileHandle(forReadingFrom: newest) else {
            return ["SDK log not readable: \(newest.lastPathComponent)"]
        }
        defer { try? handle.close() }
        let size: UInt64 = (try? handle.seekToEnd()) ?? 0
        let window: UInt64 = 400_000
        try? handle.seek(toOffset: size > window ? size - window : 0)
        let data: Data = (try? handle.readToEnd()) ?? Data()
        let text = String(decoding: data, as: UTF8.self)
        let keys = ["input", "capabilit", "session", "dwa", "denied", "permission", "unauthor", "captouch"]
        let lines = text.split(separator: "\n").filter { line in
            let lower = line.lowercased()
            return keys.contains { lower.contains($0) }
        }
        let tail = lines.suffix(maxLines).map { String($0.prefix(300)) }
        return ["SDK log \(newest.lastPathComponent) (\(size) bytes), \(tail.count) matching lines:"] + tail
    }

    /// Manually or automatically rebuild the gesture link (inputs only, session stays)
    func reattachGestures(reason: String, manual: Bool = false) {
        logGesture("Reattach: \(reason)")
        inputsBlocked = false
        inputsRetries = 0
        // Only the button in Settings tries again after the glasses refused the inputs in this run
        if manual {
            inputsDeniedThisRun = false
            inputsAttachCount = 0
        }
        guard gesturesEnabled else { return }
        if let session = deviceSession, session.state == .started {
            inputsAttachTask?.cancel()
            inputsAttachTask = nil
            scheduleInputsAttach(to: session, waitForDevice: false)
        } else {
            ensureGestureSession(resetRetries: true)
        }
    }
    /// Recognized gesture – the flow controller decides what happens
    var onGesture: ((GlassesGesture) -> Void)?
    /// Gestures on: session stays open. Off (default): session only for the photo (as before gestures).
    var gesturesEnabled = false {
        didSet {
            guard gesturesEnabled != oldValue else { return }
            gesturesEnabledChanged()
        }
    }
    /// Double tap and capture button (MWDATInputs). Off = tap-only: the inputs are never attached – the
    /// single tap (session pause) needs none, and nothing has to be re-attached after every tap.
    var buttonInputsEnabled = true {
        didSet {
            guard buttonInputsEnabled != oldValue else { return }
            logGesture("Buttons (capture/action button): \(buttonInputsEnabled ? "on" : "off")")
            inputsSettingChanged()
        }
    }
    /// Double tap on the touchpad (`InputEvent.select`) = listen. Needs the inputs capability; with the
    /// buttons off only the touchpad is attached, so the capture button stays with Meta AI.
    var doubleTapListens = true {
        didSet {
            guard doubleTapListens != oldValue else { return }
            logGesture("Double tap = talk: \(doubleTapListens ? "on" : "off")")
            inputsSettingChanged()
        }
    }
    /// Inputs are attached for the buttons, or only for the double tap. Neither = tap-only: the single
    /// tap (session pause/resume) needs no inputs.
    private var inputsWanted: Bool { buttonInputsEnabled || doubleTapListens }
    /// The glasses refused the inputs for this app (permission, not offered) – not asked again in this run
    private var inputsDeniedThisRun = false
    /// Double tap only: inputs that never became active are given up after this many attaches (one log line)
    private var inputsEverActive = false
    private var inputsAttachCount = 0
    private let maxSilentInputsAttaches = 5

    /// The sources changed: drop the capability and attach it anew with the new configuration
    private func inputsSettingChanged() {
        inputsAttachTask?.cancel()
        inputsAttachTask = nil
        detachInputs(from: deviceSession)
        gestureHint = nil
        inputsBlocked = false
        guard inputsWanted, gesturesEnabled, let session = deviceSession, session.state == .started else { return }
        scheduleInputsAttach(to: session, waitForDevice: false)
    }

    // MARK: Glasses speech (MWDATSpeech, experimental)

    /// Beta: after a tap the glasses themselves recognize the speech and send the text – no iPhone mic
    var glassesSpeechEnabled = false {
        didSet {
            guard glassesSpeechEnabled != oldValue else { return }
            logGesture("Glasses speech: \(glassesSpeechEnabled ? "on" : "off")")
            if !glassesSpeechEnabled {
                cancelGlassesListen()
                detachSpeech(from: deviceSession)
            }
        }
    }
    /// Text so far (for the display)
    var onGlassesSpeechPartial: ((String) -> Void)?
    /// The finished sentence – goes the same way as a sentence from the iPhone mic
    var onGlassesSpeechFinal: ((String) -> Void)?
    /// Ended without a sentence (error, nothing heard) – the flow controller falls back to the iPhone mic
    /// `recognizerRan`: the glasses did listen and just heard nothing (then the iPhone mic would not help either)
    var onGlassesSpeechEnded: ((_ reason: String, _ recognizerRan: Bool) -> Void)?
    /// A sentence is currently expected from the glasses
    private(set) var isListeningOnGlasses = false
    /// Test: stay paused while the glasses listen and resume when the sentence is in, so only Meta's own
    /// two beeps are heard (pause = "talk", resume = "got it"). Meta's docs say a paused session delivers
    /// nothing, so this may not work – then the first tap shows it and the app resumes at once as before.
    var pausedListenTest = false {
        didSet {
            guard pausedListenTest != oldValue else { return }
            pausedListenFailed = false
            logGesture("Glasses speech: listen while paused (test) \(pausedListenTest ? "on" : "off")")
        }
    }
    /// The session is deliberately left paused for the sentence that is being spoken
    private var holdingPause = false
    /// Tried once and the glasses did not listen while paused – not tried again until the switch changes
    private var pausedListenFailed = false
    /// The resume beep of the glasses was the "got it" signal for the sentence just delivered
    private var resumeBeepWasGotIt = false
    private var pausedListenCheck: Task<Void, Never>?
    /// The recognizer must report `started` this soon on a paused session, otherwise resume as usual
    private let pausedListenStartTimeout: UInt64 = 1_200_000_000 // 1.2 s

    private var speech: MWDATSpeech.Speech?
    private let speechTokens = ListenerTokenBag()
    /// Every attached recognizer gets a number – callbacks from old ones are ignored
    private var speechAttachID = 0
    /// Every listen request gets a number – timers from old ones are ignored
    private var speechListenID = 0
    /// removeSpeech() failed (session already paused) – remove it again before the next attach (as with inputs)
    private var speechRemovalPending = false
    /// The recognizer on the glasses reported `started` for this request
    private var speechStarted = false
    private var speechHeard = ""
    /// Text the glasses already marked as final in this request (he may go on talking after a pause)
    private var speechCommitted = ""
    /// The recognizer on the glasses ran at some point in this request (then silence is just silence)
    private var speechRan = false
    /// How long to wait for more after the glasses marked a text as final. He pauses to think – a final
    /// text is not the end of the question. Set from the pause slider.
    var speechPauseTolerance: TimeInterval = 1.0
    private var speechAttachError: String?
    private var speechMicGranted = false
    private var speechWatchdog: Task<Void, Never>?
    private var speechFinalTask: Task<Void, Never>?
    /// No `final` after the last partial text for this long → take the partial text
    private let speechFinalWait: UInt64 = 2_000_000_000        // 2 s
    /// Longest sentence – well below the ~60 s after which the capability goes silent (Meta known issue)
    private let speechMaxDuration: TimeInterval = 30
    private let speechAttachRetryDelay: UInt64 = 500_000_000   // 0.5 s
    /// Watchdog: the recognizer goes silent after about a minute without saying so (Meta known issue).
    /// While listening, no text for `speechStaleAfter` → stop() + start(), once per question.
    var speechWatchdogEnabled = true
    /// When the recognizer last reported `started` or delivered a text
    private var speechFreshAt: Date = .distantPast
    /// The watchdog asked for stop() and waits for `stopped` to call start()
    private var speechRestarting = false
    /// The watchdog already restarted the recognizer for this question
    private var speechKicked = false
    private var speechStaleTask: Task<Void, Never>?
    private let speechStaleAfter: TimeInterval = 50

    // MARK: SDK objects

    private var deviceSession: DeviceSession?
    private var camera: Camera?
    private var inputs: Inputs?
    private let sessionTokens = ListenerTokenBag()
    private let streamTokens = ListenerTokenBag()
    private let inputsTokens = ListenerTokenBag()
    private let deviceTokens = ListenerTokenBag()
    private var registrationTask: Task<Void, Never>?
    /// Camera start for a photo
    private var startTask: Task<Void, Never>?
    /// Session setup – concurrent callers wait for the same setup
    private var sessionTask: Task<DeviceSession?, Never>?
    private var sessionAttempt = 0
    private var sessionRetryTask: Task<Void, Never>?
    private var inputsDrain: Task<Void, Never>?
    private var inputsAttachTask: Task<Void, Never>?
    private nonisolated let gate = FrameGate()
    private var photoWaiter: CheckedContinuation<Data?, Never>?
    private var photoRequestID = 0
    /// Phone calls: the glasses pause the session on their own then – that is not a tap
    private let callWatcher = CXCallObserver()
    /// When this app first saw each call the system lists
    private var callFirstSeen: [UUID: Date] = [:]
    private var lastCallEndedAt: Date = .distantPast
    /// A listed call that never connects cannot ring longer than this – after it, it is a false call
    private let unconnectedCallLimit: TimeInterval = 90

    override init() {
        super.init()
        // With a delegate the observer follows every call change (and the log shows it)
        callWatcher.setDelegate(self, queue: nil)
    }

    /// A phone call that is really going on (ringing, dialling or connected), as one line for the log.
    /// `CXCallObserver.calls` alone can list an entry that never connects and never ends: that is no call.
    private func activePhoneCall(logFalse: Bool = true) -> String? {
        let now = Date()
        let open = callWatcher.calls.filter { !$0.hasEnded }
        callFirstSeen = callFirstSeen.filter { entry in open.contains { $0.uuid == entry.key } }
        guard !open.isEmpty else { return nil }
        var real: [String] = []
        var unreal: [String] = []
        for call in open {
            let firstSeen = callFirstSeen[call.uuid] ?? now
            callFirstSeen[call.uuid] = firstSeen
            let age = now.timeIntervalSince(firstSeen)
            let label = "\(call.isOutgoing ? "outgoing" : "incoming") · \(call.hasConnected ? "connected" : "not connected")"
                + "\(call.isOnHold ? " · on hold" : "") · seen \(Int(age)) s ago"
            if call.hasConnected || age < unconnectedCallLimit { real.append(label) } else { unreal.append(label) }
        }
        if real.isEmpty {
            if logFalse {
                logGesture("False call: the system lists \(open.count) call(s) that never connected (\(unreal.joined(separator: "; "))) – treated as no call")
            }
            return nil
        }
        return real.joined(separator: "; ")
    }

    fileprivate func callChanged(id: UUID, outgoing: Bool, connected: Bool, ended: Bool, onHold: Bool) {
        if ended {
            callFirstSeen[id] = nil
            lastCallEndedAt = Date()
        } else if callFirstSeen[id] == nil {
            callFirstSeen[id] = Date()
        }
        logGesture("Phone call \(ended ? "ended" : (connected ? "connected" : (outgoing ? "dialling" : "ringing")))\(onHold ? " (on hold)" : "")")
    }
    /// Glasses are selected as the image source and ready (camera only starts on demand)
    private var isArmed = false
    /// Released before the app is suspended – don't reopen a session on its own
    private var isSuspended = false
    private var idleStopTask: Task<Void, Never>?
    /// Audio (HFP) has been set up once and had time to settle
    private var audioSettled = false

    // MARK: Session and gesture state

    private var sessionStartedAt: Date = .distantPast
    /// Tapped the touchpad once → session paused (system gesture)
    private var sessionPaused = false
    /// A camera has already run on this session – a restart can fail according to Meta issue #260
    private var sessionHadCamera = false
    /// Consecutive failed session rebuilds
    private var sessionFailures = 0
    /// Inputs have already left the initial `.inactive` state once
    private var inputsLeftInactive = false
    private var inputsRetries = 0
    /// Gestures not available for this app/glasses – stop trying
    private var inputsBlocked = false
    /// removeInputs() failed (e.g. the session had already paused) – the SDK still holds the old
    /// capability, and addInputs() is refused with "already active" until it is removed.
    private var inputsRemovalPending = false

    // MARK: Idle connection policy (v8.2)

    /// What the session does while nobody talks to Claude: park (pause), off after some minutes, or always on
    var idlePolicy: IdleConnection = .offUntilTrigger {
        didSet {
            guard idlePolicy != oldValue else { return }
            idlePolicyChanged(from: oldValue)
        }
    }
    /// v8.3 "Off until tap": no session while idle. Nothing in this class opens one by itself – only
    /// `openForTrigger()` (tap as media key, Siri, mic button) and a photo or listen the app asks for.
    private var offMode: Bool { idlePolicy == .offUntilTrigger }
    /// `offUntilTrigger`: stop the session this long after the app went to rest (answer spoken, nothing heard)
    private let offCloseDelay: TimeInterval = 10
    /// A trigger is opening the session right now (`openForTrigger`)
    private var triggerOpening = false
    /// The glasses' recognizer reported `started` for a listen request – "speak now" (for the trigger timing log)
    var onGlassesSpeechStarted: (() -> Void)?
    /// `offWhenIdle`: stop the session after this many minutes without activity
    var idleOffMinutes = 3
    /// Asked before the session is parked: is the app still busy (thinking, speaking, listening)?
    var isAppBusy: (() -> Bool)?
    /// "started since 14:02" / "parked since 14:03" / "off since 14:10" – for Settings and the battery log
    @Published private(set) var connectionSummary = "off"

    /// The session is paused because this app asked for it (parked). A resume it did not ask for is the tap.
    private var idleParked = false
    /// `pause()` was sent for the idle park and the glasses have not confirmed it yet
    private var idlePauseRequestedAt: Date?
    private var idleParkAttempts = 0
    /// When this app last sent `resume()` – the `started` that follows is ours, not a tap
    private var lastResumeRequestAt: Date?
    /// `offWhenIdle` closed the session – it opens again on a don event or when the app is opened
    private var closedIdle = false
    private var idleTask: Task<Void, Never>?
    private var lastActivityAt = Date()
    /// Idle time after which the session is parked – shorter right after a background start
    private var idleParkAfter: TimeInterval = 10
    private var idleBackgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var recentUnparks: [Date] = []
    /// When a tap last woke the parked session – a pause right after it is the second tap of a double tap
    private var lastUnparkTapAt: Date?
    private let doubleTapWindow: TimeInterval = 1.0
    /// Safety net: a parked session the glasses stopped is reopened once, not in a loop
    private var lastParkedReopenAt: Date = .distantPast
    private var parkSoonAfterOpen = false
    private var connState = "off"
    private var connSince = Date()
    private var lastLoggedBattery: Int?

    private let idleParkDelay: TimeInterval = 10
    /// Session opened with nobody asking for it (iOS woke the app, reopen after a loss): park at once
    private let idleParkQuickDelay: TimeInterval = 4
    private let idleBusyPoll: TimeInterval = 3
    /// The `paused` state must arrive this soon after `pause()` to count as ours
    private let idlePauseConfirmWindow: TimeInterval = 3
    /// The `started` state must arrive this soon after `resume()` to count as ours
    private let resumeConfirmWindow: TimeInterval = 4
    private let maxIdleParkAttempts = 3
    private let parkedReopenMinGap: TimeInterval = 180
    /// A resume right after a phone call is the glasses giving the session back, not a tap
    private let callEndQuiet: TimeInterval = 8

    private static let clockFormat: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm"; return f
    }()

    /// For photos only: according to Meta, `hvc1` also delivers with the iPhone locked (background) – `raw` only in the foreground.
    /// Medium resolution spares Bluetooth and battery; the photos themselves still arrive at 1440×1080.
    private let streamConfig = StreamConfiguration(videoCodec: .hvc1, resolution: .medium, frameRate: 15)
    /// As in Meta's BirdSpotter example: touchpad and both buttons. The capture button alone
    /// reported “active” there but delivered nothing. “Back” belongs to the app – otherwise it ends the session.
    /// Double tap only (buttons off): the touchpad alone, so Meta AI keeps the capture button (photo/video).
    private var inputsConfig: InputsConfiguration {
        buttonInputsEnabled
            ? InputsConfiguration(sources: [.captouch, .captureButton, .actionButton], consumeBack: true)
            : InputsConfiguration(sources: [.captouch], consumeBack: true)
    }
    /// Meta: at least a 2 s pause between two sessions, otherwise the glasses can hang
    private let sessionGap: TimeInterval = 2
    private var lastTeardown: Date = .distantPast
    private let sessionStartTimeout: TimeInterval = 20
    private let hfpSettleDelay: UInt64 = 2_000_000_000       // 2 s according to the Meta docs
    private let photoTimeout: UInt64 = 12_000_000_000         // 12 s
    /// How long the camera stays on after a photo (for quick follow-up questions), then it switches off
    private let cameraKeepAlive: UInt64 = 6_000_000_000       // 6 s (was 15 s: the stream is the biggest load on the glasses)
    /// Wait at most this long for a running stream
    private let streamReadyTimeout: TimeInterval = 15
    /// Camera restart on the running session – then fall back: rebuild the session
    private let cameraRestartTimeout: TimeInterval = 8
    /// Let the exposure settle briefly after the camera starts
    private let exposureSettleDelay: UInt64 = 400_000_000      // 0.4 s
    /// A photo that is nearly black is retried this many times, after `blackRetryDelay`
    private let blackPhotoRetries = 2
    private let blackRetryDelay: UInt64 = 1_000_000_000        // 1 s
    /// Average brightness (0–255) below which an image counts as black
    private static let blackLuminanceThreshold = 6
    private static let luminanceProbeSize = 8
    private let pollInterval: UInt64 = 100_000_000             // 0.1 s
    /// Wait at most this long for the SDK to list the paired glasses
    private let deviceListTimeout: TimeInterval = 3
    /// Only attach inputs once the glasses are really connected (wait at most this long)
    private let deviceArrivalTimeout: TimeInterval = 10
    /// Pause before (re)attaching the inputs – value from Meta's BirdSpotter example
    private let inputsAttachDelay: UInt64 = 750_000_000        // 0.75 s
    private let maxInputsRetries = 5
    /// Rebuild an aborted session (tap and hold, temple closed) after this pause
    private let sessionRetryDelay: UInt64 = 5_000_000_000      // 5 s
    private let maxSessionRetries = 3
    /// If a session ran this long, earlier failed attempts no longer count
    private let stableSessionDuration: TimeInterval = 60

    private static let pausedMessage = "Paused – tap the glasses' touchpad to resume"

    private var wearables: any WearablesInterface { Wearables.shared }

    /// Session stays open after the photo (for gestures) – otherwise it ends with the camera
    private var keepsSession: Bool { (gesturesEnabled || offMode) && deviceSession != nil }

    /// Status without a running camera
    private var restingStatus: FrameSourceStatus { sessionPaused && !idleParked ? .error(Self.pausedMessage) : .standby }

    func configure(frameInterval: TimeInterval = 1.0, jpegQuality: CGFloat = 0.85) {
        gate.update(frameInterval: frameInterval, jpegQuality: jpegQuality)
    }

    // MARK: - Registration (one-time, via the Meta AI app)

    func startMonitoringRegistration() {
        guard WearablesSupport.isConfigured else {
            registrationLabel = "Meta SDK not available"
            return
        }
        updateRegistration(wearables.registrationState)
        registrationTask?.cancel()
        registrationTask = Task { [weak self] in
            guard let stream = self?.wearables.registrationStateStream() else { return }
            for await state in stream {
                self?.updateRegistration(state)
            }
        }
    }

    private func updateRegistration(_ state: RegistrationState) {
        switch state {
        case .registered:
            isRegistered = true
            registrationLabel = "Registered"
        case .registering:
            isRegistered = false
            registrationLabel = "Registering …"
        case .available:
            isRegistered = false
            registrationLabel = "Not registered"
        case .unavailable:
            isRegistered = false
            registrationLabel = "Meta AI app missing"
        @unknown default:
            isRegistered = false
            registrationLabel = "Unknown"
        }
    }

    func register() async {
        guard !isRegistered, WearablesSupport.isConfigured else { return }
        do {
            connectionStatus = .connecting
            try await wearables.startRegistration()
        } catch {
            connectionStatus = .error("Registration failed: \(error.localizedDescription)")
        }
    }

    func unregister() async {
        stop()
        do {
            try await wearables.startUnregistration()
        } catch {
            connectionStatus = .error("Unregistering failed: \(error.localizedDescription)")
        }
    }

    // MARK: - FrameSource

    /// Select the glasses as the image source: checks registration and camera permission and opens (with gestures)
    /// the session – but doesn't film yet.
    func start() throws {
        isArmed = true
        isSuspended = false
        guard startTask == nil, sessionTask == nil, deviceSession == nil else { return } // already running / starting
        if offMode {
            // Off until tap: nothing is opened or asked here – the trigger opens the session (and checks access)
            if WearablesSupport.isConfigured, wearables.registrationState == .registered { connectionStatus = .standby }
            return
        }
        Task { [weak self] in
            guard let self, await self.ensureAccess(), self.isArmed, self.deviceSession == nil else { return }
            self.connectionStatus = .standby
            self.ensureGestureSession(resetRetries: true)
        }
    }

    func stop() {
        isArmed = false
        cancelPendingWork()
        cancelGlassesListen()
        teardown(status: .disconnected)
    }

    /// Only a fresh frame from a currently running capture – never an old one
    func consumeFrame() -> Data? {
        isRunning ? latestFrame : nil
    }

    /// Start the camera early (e.g. while the user is still saying “What does it say on …”)
    func prepareCapture() {
        guard isArmed else { return }
        scheduleIdleStop()
        // Already running, starting (stream not yet “streaming”) or session being set up
        guard camera == nil, startTask == nil else { return }
        startTask = Task { [weak self] in
            await self?.startStreaming()
            self?.startTask = nil
        }
    }

    /// Trigger a photo directly on the glasses (sharper than a video frame). Starts the camera on
    /// demand and switches it off again after a short grace period.
    func capturePhoto() async -> Data? {
        guard isArmed else { return nil }
        lastActivityAt = Date()
        capturesInProgress += 1
        defer { capturesInProgress -= 1 }
        if !isRunning {
            guard await bringUpCamera() else {
                scheduleIdleStop()
                return nil
            }
            try? await Task.sleep(nanoseconds: exposureSettleDelay)
        }
        idleStopTask?.cancel()
        var photo = await takePhoto()
        var attempt = 0
        while let data = photo, Self.isNearlyBlack(data), attempt < blackPhotoRetries {
            attempt += 1
            print("[Glasses] Photo is black (\(data.count) bytes) – retry \(attempt)/\(blackPhotoRetries)")
            try? await Task.sleep(nanoseconds: blackRetryDelay)
            photo = await takePhoto()
        }
        scheduleIdleStop()
        return photo
    }

    /// True if the JPEG is (almost) completely black. Undecodable data counts as not black.
    private static func isNearlyBlack(_ data: Data) -> Bool {
        guard let cgImage = UIImage(data: data)?.cgImage else { return false }
        let side = luminanceProbeSize
        var pixels = [UInt8](repeating: 0, count: side * side)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8,
                bytesPerRow: side, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }
            context.interpolationQuality = .medium
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return false }
        let average = pixels.reduce(0) { $0 + Int($1) } / pixels.count
        return average < blackLuminanceThreshold
    }

    /// Start the camera and wait for the stream. If it doesn't restart on the continuing session
    /// (Meta issue #260), the whole session is rebuilt once (with at least a 2 s pause).
    private func bringUpCamera() async -> Bool {
        let reused = sessionHadCamera && deviceSession != nil
        prepareCapture()
        idleStopTask?.cancel() // don't switch off during startup
        if await waitForStreaming(timeout: reused ? cameraRestartTimeout : streamReadyTimeout) { return true }
        guard reused, isArmed, !isRunning, !sessionPaused else { return false }
        print("[Glasses] Camera does not restart on the running session – rebuilding session")
        startTask?.cancel()
        startTask = nil
        teardown(status: .connecting)
        prepareCapture()
        idleStopTask?.cancel()
        return await waitForStreaming(timeout: streamReadyTimeout)
    }

    private func waitForStreaming(timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if isRunning { return true }
            // Startup is done, but without a camera or with an error → stop waiting
            if startTask == nil {
                if camera == nil { return false }
                if case .error = connectionStatus { return false }
            }
            try? await Task.sleep(nanoseconds: pollInterval)
        }
        return isRunning
    }

    /// After the grace period without another photo: release the camera (and the session too, without gestures)
    private func scheduleIdleStop() {
        idleStopTask?.cancel()
        // Test mode: the camera stays on next to the gestures
        if keepCameraForGestures, gesturesEnabled { return }
        idleStopTask = Task { [weak self, cameraKeepAlive] in
            try? await Task.sleep(nanoseconds: cameraKeepAlive)
            guard !Task.isCancelled, let self, self.isArmed else { return }
            self.startTask?.cancel()
            self.startTask = nil
            if self.keepsSession {
                self.stopCamera(status: self.restingStatus)
            } else {
                self.teardown(status: .standby)
            }
        }
    }

    private func takePhoto() async -> Data? {
        guard let stream = camera?.stream, stream.state == .streaming else { return latestFrame }
        photoWaiter?.resume(returning: nil)
        photoRequestID += 1
        let request = photoRequestID
        let photo: Data? = await withCheckedContinuation { continuation in
            photoWaiter = continuation
            if !stream.capturePhoto(format: .jpeg) {
                resolvePhoto(nil)
                return
            }
            Task { [weak self, photoTimeout] in
                try? await Task.sleep(nanoseconds: photoTimeout)
                // Only this photo's own timeout may end the wait – an old one used to cancel the next photo
                guard let self, self.photoRequestID == request else { return }
                self.resolvePhoto(nil)
            }
        }
        // A photo from the glasses wins; the video frame is only the fallback
        return photo ?? latestFrame
    }

    private func resolvePhoto(_ data: Data?) {
        photoWaiter?.resume(returning: data)
        photoWaiter = nil
    }

    // MARK: - Flow

    /// SDK ready, glasses registered, camera permission granted? (Granting may open the Meta AI app once)
    private func ensureAccess() async -> Bool {
        guard WearablesSupport.isConfigured else {
            connectionStatus = .error("Meta SDK not available – restart the app")
            return false
        }
        guard wearables.registrationState == .registered else {
            connectionStatus = .error("Connect the glasses first: Settings → “Connect glasses via Meta AI”")
            await register()
            return false
        }
        do {
            if try await wearables.checkPermissionStatus(.camera) != .granted {
                guard try await wearables.requestPermission(.camera) == .granted else {
                    connectionStatus = .error("Camera permission denied – allow it in the Meta AI app")
                    return false
                }
            }
        } catch {
            connectionStatus = .error("Camera permission not possible: \(error.localizedDescription)")
            return false
        }
        return true
    }

    /// Get the started session – builds it if needed. Concurrent callers (photo and gestures)
    /// wait for the same setup so that two sessions never arise.
    private func startedSession() async -> DeviceSession? {
        if let session = deviceSession, sessionTask == nil {
            switch session.state {
            case .started:
                return session
            case .paused:
                // Parked (or left paused) and a photo needs the session: resume it and wait for `started`
                if await unparkForWork(session), deviceSession === session, sessionTask == nil { return session }
                if deviceSession === session, session.state == .paused { connectionStatus = .error(Self.pausedMessage) }
                return nil
            default:
                // Stuck or already ended → tear down cleanly and rebuild
                teardown(status: .connecting)
            }
        }
        if let pending = sessionTask { return await pending.value }
        sessionAttempt += 1
        let attempt = sessionAttempt
        let task = Task { [weak self] () -> DeviceSession? in
            let session = await self?.openSession()
            if self?.sessionAttempt == attempt { self?.sessionTask = nil }
            return session
        }
        sessionTask = task
        return await task.value
    }

    /// The paired glasses to run the session on: a connected one first, then a compatible one.
    /// The list can arrive a moment after start-up, so wait briefly for it.
    private func pairedDeviceIdentifier() async -> DeviceIdentifier? {
        let deadline = Date().addingTimeInterval(deviceListTimeout)
        var devices: [Device] = []
        repeat {
            devices = Wearables.shared.devices.compactMap { Wearables.shared.deviceForIdentifier($0) }
            if !devices.isEmpty { break }
            try? await Task.sleep(nanoseconds: pollInterval)
        } while Date() < deadline && !Task.isCancelled
        let rank: (Device) -> Int = { device in
            if device.linkState == .connected { return 0 }
            return device.compatibility() == .compatible ? 1 : 2
        }
        return devices.min { rank($0) < rank($1) }?.identifier
    }

    /// Create and start the session and (with gestures) attach the inputs
    private func openSession() async -> DeviceSession? {
        connectionStatus = .connecting

        // 1. Registration and camera permission
        guard await ensureAccess(), !Task.isCancelled else { return nil }
        let sinceLast = Date().timeIntervalSince(lastTeardown)
        if sinceLast < sessionGap {
            try? await Task.sleep(nanoseconds: UInt64((sessionGap - sinceLast) * 1_000_000_000))
        }
        guard !Task.isCancelled, isArmed else { return nil }

        // 2. Device session
        let session: DeviceSession
        do {
            // Named device, not AutoDeviceSelector: that one fills in asynchronously and is still
            // empty right after the tap, which fails with noEligibleDevice (see Meta's BirdSpotter sample)
            guard let identifier = await pairedDeviceIdentifier() else {
                connectionStatus = .error("No paired glasses found. Connect them in the Meta AI app, then \"Connect glasses via Meta AI\".")
                return nil
            }
            session = try wearables.createSession(deviceSelector: SpecificDeviceSelector(device: identifier))
        } catch {
            connectionStatus = .error(describe(error))
            return nil
        }
        deviceSession = session
        // Subscribe before start() – publishers don't replay anything
        session.statePublisher.listen { [weak self] state in
            Task { @MainActor [weak self] in self?.handle(sessionState: state, of: session) }
        }.store(in: sessionTokens)
        // Session errors were never observed before – a refused capability would have been invisible
        session.errorPublisher.listen { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, self.deviceSession === session else { return }
                self.logGesture("Session error: \(error) – \(self.describe(error))")
            }
        }.store(in: sessionTokens)
        do {
            try session.start()
        } catch {
            logGesture("Session start failed: \(error) – \(error.localizedDescription)")
            teardown(status: .error(describe(error)))
            await handleUpdateRequirement(error)
            return nil
        }
        guard await waitUntilStarted(session), deviceSession === session else {
            if deviceSession === session {
                teardown(status: .error("Glasses not responding. Switched on, temples open, within Bluetooth range?"))
            }
            return nil
        }
        sessionStartedAt = Date()
        keepCameraRestarts = 0
        closedIdle = false
        // Idle policy: nobody asked for this session (iOS woke the app in the background, or it is the one
        // reopen after the glasses stopped a parked session) → park almost at once, no long started time
        let unattended = parkSoonAfterOpen || UIApplication.shared.applicationState != .active
        let keepIdleClock = parkSoonAfterOpen // the reopen is no activity: the off timer runs on
        parkSoonAfterOpen = false
        if !keepIdleClock { lastActivityAt = Date() }
        refreshConnectionState()
        observeDevice(session.device)
        logGesture("Session started (state \(session.state))")
        logEnvironment(session)
        startIdleWatch(parkAfter: offMode ? offCloseDelay : (unattended ? idleParkQuickDelay : idleParkDelay), keepActivity: true)

        // 3. Gestures – independent of the photo, which may already be waiting
        if gesturesEnabled { scheduleInputsAttach(to: session, waitForDevice: true) }
        // A tap is already waiting for the glasses' speech recognition
        startGlassesSpeechIfWanted(on: session)
        return session
    }

    private func waitUntilStarted(_ session: DeviceSession) async -> Bool {
        let deadline = Date().addingTimeInterval(sessionStartTimeout)
        while Date() < deadline, !Task.isCancelled {
            switch session.state {
            case .started, .paused: return true
            case .stopping, .stopped: return false
            case .idle, .starting: try? await Task.sleep(nanoseconds: pollInterval)
            }
        }
        return false
    }

    private func startStreaming() async {
        connectionStatus = .connecting

        // 1.–2. Registration, permission and session (usually already running for gestures)
        guard let session = await startedSession(), !Task.isCancelled, camera == nil else { return }

        // 3. Camera + stream – a stopped camera is invalid, so add it anew for every photo
        let cam: Camera
        do {
            guard let created = try session.addCamera(config: streamConfig) else {
                failCamera("Glasses camera not available")
                return
            }
            cam = created
        } catch {
            failCamera(describe(error))
            return
        }
        camera = cam
        cameraOnSince = Date()
        logGesture("Camera ON (stream starting)")
        sessionHadCamera = true
        subscribe(to: cam)

        // 4. Set up audio over the glasses (HFP) BEFORE starting the stream and let it settle briefly the first time.
        //    Battery saver: a photo needs no audio – no call mode, no 2 s wait. The stream is stopped before the
        //    answer is spoken (stopCameraForSpeech), so the audio route never changes under a running stream.
        if audioWithCamera {
            try? AudioSessionManager.shared.configureForVoiceChat()
            if !audioSettled {
                try? await Task.sleep(nanoseconds: hfpSettleDelay)
                audioSettled = true
            }
        }
        guard !Task.isCancelled, camera === cam else { return }
        cam.stream.start()
    }

    private func subscribe(to cam: Camera) {
        let stream = cam.stream
        // Ignore old callbacks from an already stopped camera – the camera comes and goes
        stream.statePublisher.listen { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, self.camera === cam else { return }
                self.handle(state: state)
            }
        }.store(in: streamTokens)

        stream.videoFramePublisher.listen { [weak self, gate] frame in
            // Conversion off the main thread, only the result goes to the UI
            guard let image = frame.makeUIImage() else { return }
            let jpeg = gate.jpegIfDue(image)
            Task { @MainActor [weak self] in
                guard let self, self.camera === cam else { return }
                self.latestImage = image
                self.frameCount += 1
                if let jpeg { self.latestFrame = jpeg }
            }
        }.store(in: streamTokens)

        stream.photoDataPublisher.listen { [weak self] photo in
            let data = photo.data
            Task { @MainActor [weak self] in
                guard let self, self.camera === cam else { return }
                self.resolvePhoto(data)
            }
        }.store(in: streamTokens)

        stream.errorPublisher.listen { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, self.camera === cam else { return }
                self.handle(error: error)
            }
        }.store(in: streamTokens)
    }

    private func handle(state: StreamState) {
        switch state {
        case .streaming:
            isRunning = true
            connectionStatus = .connected
            if gesturesEnabled, keepCameraForGestures, !inputsAfterStream {
                inputsAfterStream = true
                reattachGestures(reason: "camera is streaming")
            }
        case .paused:
            // Tapped the touchpad once → stream paused; don't restart
            connectionStatus = .error(Self.pausedMessage)
        case .waitingForDevice, .starting, .stopping:
            connectionStatus = .connecting
        case .stopped:
            isRunning = false
            if isArmed {
                // Ended externally (e.g. temple closed) → tear down the camera, the next photo restarts it
                let status = connectionStatus.isReady || connectionStatus == .connecting ? restingStatus : connectionStatus
                if keepsSession { stopCamera(status: status) } else { teardown(status: status) }
                restartKeptCamera()
            } else if connectionStatus == .connecting || connectionStatus == .connected {
                connectionStatus = .disconnected
            }
        @unknown default:
            break
        }
    }

    private func handle(error: StreamError) {
        if error == .photoCaptureFailed {
            resolvePhoto(nil)
            return // Stream keeps running
        }
        let message = describe(error)
        print("[Glasses] Error: \(message)")
        failCamera(message)
    }

    /// Camera failed: tear down only it (session stays for gestures) – without gestures, everything
    private func failCamera(_ message: String) {
        if keepsSession {
            stopCamera(status: .error(message))
        } else {
            teardown(status: .error(message))
        }
    }

    /// Release camera and session immediately (e.g. before iOS suspends the app), but stay ready.
    /// Back in the foreground, `restoreGestureSession()` brings the gestures back.
    /// Battery saver: the answer is about to be spoken – stop the stream first (the photo is taken long ago),
    /// so that switching the glasses to audio does not happen under a running stream.
    func stopCameraForSpeech() {
        guard !audioWithCamera, camera != nil, photoWaiter == nil, capturesInProgress == 0, keepsSession,
              !(keepCameraForGestures && gesturesEnabled) else { return }
        idleStopTask?.cancel()
        idleStopTask = nil
        startTask?.cancel()
        startTask = nil
        stopCamera(status: restingStatus)
        logGesture("Camera stopped before speaking")
    }

    /// Battery saver: nothing is listening – give the speech recognizer of the glasses back (it stayed
    /// attached after every question). The next tap attaches it again anyway (a pause removes it).
    func releaseIdleSpeech() {
        guard speech != nil, !isListeningOnGlasses, !sessionPaused, !holdingPause else { return }
        detachSpeech(from: deviceSession)
        logGesture("Glasses speech: released while idle")
    }

    func releaseCamera() {
        isSuspended = true
        cancelPendingWork()
        guard deviceSession != nil else { return }
        teardown(status: isArmed ? .standby : .disconnected)
    }

    /// Rebuild the gesture session (e.g. when the app comes to the foreground)
    func restoreGestureSession() {
        isSuspended = false
        // Off until tap: opening the app opens no session
        guard !offMode else { return }
        // Opening the app always brings the session back, also if it was closed for "not worn"
        parkTask?.cancel()
        parkTask = nil
        parkedNotWorn = false
        armFromIdle(reason: "app")
        ensureGestureSession(resetRetries: true)
    }

    private func cancelPendingWork() {
        idleStopTask?.cancel()
        idleStopTask = nil
        startTask?.cancel()
        startTask = nil
        sessionRetryTask?.cancel()
        sessionRetryTask = nil
        sessionTask?.cancel()
        sessionTask = nil
        sessionAttempt += 1
    }

    /// Test mode: the stream ended on its own – bring it back a few times, not forever
    private func restartKeptCamera() {
        guard keepCameraForGestures, gesturesEnabled, isArmed, !isSuspended, !sessionPaused,
              deviceSession != nil, keepCameraRestarts < 3 else { return }
        keepCameraRestarts += 1
        logGesture("Kept camera stopped – restart \(keepCameraRestarts)/3")
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, self.keepCameraForGestures, self.camera == nil, !self.sessionPaused else { return }
            self.prepareCapture()
        }
    }

    /// Release only the camera – the session (and with it the gestures) stays open
    private func stopCamera(status: FrameSourceStatus) {
        if camera != nil {
            let seconds = cameraOnSince.map { Date().timeIntervalSince($0) } ?? 0
            logGesture("Camera OFF after \(String(format: "%.1f", seconds)) s (now \(status))")
            cameraOnSince = nil
        }
        inputsAfterStream = false
        resolvePhoto(nil)
        streamTokens.clear()
        camera?.stop()
        camera = nil
        isRunning = false
        latestFrame = nil
        latestImage = nil
        connectionStatus = status
    }

    /// Tear everything down, top to bottom: inputs → camera → session
    private func teardown(status: FrameSourceStatus) {
        if deviceSession != nil { lastTeardown = Date() }
        inputsAttachTask?.cancel()
        inputsAttachTask = nil
        detachInputs(from: deviceSession)
        detachSpeech(from: deviceSession)
        holdingPause = false
        pausedListenCheck?.cancel()
        pausedListenCheck = nil
        inputsRetries = 0
        inputsBlocked = false
        resumeTask?.cancel()
        resumeTask = nil
        stopCamera(status: status)
        sessionTokens.clear()
        deviceSession?.stop()
        deviceSession = nil
        sessionHadCamera = false
        sessionPaused = false
        idleTask?.cancel()
        idleTask = nil
        idleParked = false
        idlePauseRequestedAt = nil
        lastResumeRequestAt = nil
        endIdleBackgroundTime()
        refreshConnectionState()
    }

    // MARK: - Persistent session for gestures

    /// Set up the session for gestures if none is running (idempotent)
    private func ensureGestureSession(resetRetries: Bool = false) {
        if resetRetries { sessionFailures = 0 }
        // Off until tap: no session for gestures – it would cost the glasses battery all day
        guard !offMode else { return }
        guard isArmed, !isSuspended, !parkedNotWorn, !closedIdle, gesturesEnabled, deviceSession == nil, sessionTask == nil, startTask == nil else { return }
        Task { [weak self] in
            guard let self else { return }
            guard await self.startedSession() != nil else {
                self.scheduleSessionRetry()
                return
            }
            if self.camera == nil, self.startTask == nil { self.connectionStatus = self.restingStatus }
            if self.keepCameraForGestures, self.gesturesEnabled { self.prepareCapture() }
        }
    }

    /// Rebuild an aborted or failed session after a pause – limited so the
    /// app doesn't wrestle endlessly with another app (e.g. Meta AI) over the glasses
    private func scheduleSessionRetry() {
        // Temples closed: don't try – when they open, `apply` rebuilds the session
        guard !offMode else { return } // off until tap: a lost session stays off until the next trigger
        guard isArmed, !isSuspended, gesturesEnabled, hingesOpen != false, sessionFailures < maxSessionRetries else { return }
        // Already scheduled (e.g. a startup error reports via the status and the return value) → count only once
        guard sessionRetryTask == nil else { return }
        sessionFailures += 1
        sessionRetryTask = Task { [weak self, sessionRetryDelay] in
            try? await Task.sleep(nanoseconds: sessionRetryDelay)
            guard !Task.isCancelled, let self else { return }
            self.sessionRetryTask = nil
            self.ensureGestureSession()
        }
    }

    private func handle(sessionState state: DeviceSessionState, of session: DeviceSession) {
        guard deviceSession === session else { return } // old session
        if state != .paused, state != .started { logGesture("Session state: \(state)") }
        defer { refreshConnectionState() }
        switch state {
        case .paused:
            guard !sessionPaused else { return }
            sessionPaused = true
            // Our own pause (idle park) is never a tap: the app asked for it a moment ago
            let pausedByApp = idlePauseRequestedAt.map { Date().timeIntervalSince($0) < idlePauseConfirmWindow } ?? false
            idlePauseRequestedAt = nil
            if pausedByApp {
                idleParked = true
                idleParkAttempts = 0
                connectionStatus = .standby
                logGesture("PARK – session paused by the app (idle). A tap on the touchpad wakes it")
                // Speech and inputs were removed before the pause – this only clears what came back in between
                detachInputs(from: session)
                if let busy = idleBusyReason {
                    // A question or photo began while the pause was on its way: take it back at once
                    logGesture("UNPARK app – \(busy) began while parking")
                    requestResume(of: session)
                    return
                }
                detachSpeech(from: session)
                endIdleBackgroundTime()
                return
            }
            connectionStatus = .error(Self.pausedMessage)
            // Beta capabilities don't survive a pause (Meta known issue) – drop them now, re-add on resume
            logGesture("Session paused (\(contextLabel))")
            detachInputs(from: session)
            detachSpeech(from: session)
            handleDevicePause(of: session)
        case .started:
            guard sessionPaused else { return }
            sessionPaused = false
            let wasParked = idleParked
            idleParked = false
            idlePauseRequestedAt = nil
            // Our own resume (tap flow, photo, app) is never a tap: the app asked for it a moment ago
            let resumedByApp = lastResumeRequestAt.map { Date().timeIntervalSince($0) < resumeConfirmWindow } ?? false
            lastResumeRequestAt = nil
            // Already listening (held pause, or a question that waited for the session): nothing new to start
            let alreadyListening = isListeningOnGlasses || holdingPause
            resumeTask?.cancel()
            resumeTask = nil
            connectionStatus = isRunning ? .connected : .standby
            logGesture("Session resumed (\(resumedByApp ? "by the app" : "by the glasses")\(wasParked ? ", was parked" : ""))")
            if holdingPause {
                // Resumed by the glasses themselves (second tap) while they listened paused – the recognizer
                // is gone with the resume; start it again the normal way
                holdingPause = false
                pausedListenCheck?.cancel()
                pausedListenCheck = nil
                detachSpeech(from: session)
            }
            // The tap asked for the glasses' speech recognition – it can only start now
            startGlassesSpeechIfWanted(on: session)
            if gesturesEnabled {
                inputsAttachTask?.cancel()
                inputsAttachTask = nil
                inputsRetries = 0
                scheduleInputsAttach(to: session, waitForDevice: true)
            }
            // Idle policy: a resume of a session THIS APP parked, that nobody here asked for, is the tap on
            // the touchpad. A session the glasses paused themselves (Meta AI, cancel tap, phone call) resumes
            // without listening, as before – the Meta AI rules stay as they were.
            if !resumedByApp, !alreadyListening, wasParked, idlePolicy != .alwaysOn {
                handleGlassesResume(of: session, wasParked: wasParked)
            }
            startIdleWatch(parkAfter: offMode ? offCloseDelay : idleParkDelay)
        case .stopped:
            // Ended externally: tap and hold on the touchpad, temples closed, glasses off
            sessionEnded()
        case .idle, .starting, .stopping:
            break
        }
    }

    /// The glasses paused the session. Without a display that is the single touchpad tap (Meta:
    /// "Pauses or resumes the device session", never delivered as an input event). The app has no use
    /// for a paused session, so it resumes it itself (`DeviceSession.resume()`, SDK 1.1) and – with
    /// tap-to-talk – takes the tap as "listen". The state does not say why it paused, so pauses right
    /// after putting the glasses on, or with the glasses off, are not taken as a tap.
    private func handleDevicePause(of session: DeviceSession) {
        guard gesturesEnabled else { return }
        if let call = activePhoneCall() {
            // Never listen in on a call and never fight the glasses over it – a tap after the call works again
            logGesture("Pause during a phone call (\(call)) – not taken as a tap, no resume")
            return
        }
        let now = Date()
        let worn = !(lastDonState?.hasSuffix("doffed") ?? false)
        let settled = now.timeIntervalSince(sessionStartedAt) > 3 && now.timeIntervalSince(lastDonChangeAt) > 3
        if doubleTapListens, let woke = lastUnparkTapAt, now.timeIntervalSince(woke) < doubleTapWindow {
            // Double tap on a parked session: the first tap woke it (already listening), the second paused it
            // again. Not a cancel and not Meta AI – resume and go on listening.
            lastUnparkTapAt = nil
            logGesture(String(format: "Pause %.1f s after the wake-up tap – second tap of a double tap, resuming, still listening", now.timeIntervalSince(woke)))
            recentResumes.append(now)
            lastAutoResumeAt = now
            requestResume(of: session)
            return
        }
        // No fights with Meta AI. The state does not say why the glasses paused, so these are guesses:
        if now < metaQuietUntil {
            logGesture("Pause while yielding to Meta AI – left alone (no resume, no listening)")
            holdingPause = false
            return
        }
        if glassesSpeechEnabled, let last = lastAutoResumeAt, now.timeIntervalSince(last) < yieldWindow, speechHeard.isEmpty {
            // Paused again right after our own resume and nothing was said: Meta AI took the glasses
            // ("Hey Meta", capture button) or he tapped again to cancel. Either way: back off.
            lastAutoResumeAt = nil
            holdingPause = false
            logGesture(String(format: "Pause %.1f s after our resume, nothing said – guess: Meta AI or cancel tap. Backing off: no resume, no listening (the next tap resumes)", now.timeIntervalSince(last)))
            onGesture?(.cancel)
            return
        }
        if tapToTalk, worn, settled, now.timeIntervalSince(lastTapTalkAt) > 1.5 {
            lastTapTalkAt = now
            lastGestureAt = now
            lastActivityAt = now
            // Test "Meta beeps only": do not resume now – the glasses listen while paused
            holdingPause = pausedListenTest && glassesSpeechEnabled && !pausedListenFailed
            logGesture(holdingPause ? "Tap (pause) → listen while paused (test)" : "Tap (pause) → listen")
            onGesture?(.listen)
        } else if tapToTalk {
            logGesture("Pause not taken as tap (worn \(worn), settled \(settled))")
        }
        // Not more than 6 resumes a minute – if the glasses pause for a reason of their own, don't fight them
        recentResumes.removeAll { now.timeIntervalSince($0) > 60 }
        guard worn, recentResumes.count < 6 else {
            logGesture("No auto-resume (worn \(worn), \(recentResumes.count) resumes in the last minute)")
            holdingPause = false
            return
        }
        recentResumes.append(now)
        if holdingPause {
            // Nobody listening on the glasses after all (iPhone mic, not started in time) → resume as usual
            pausedListenCheck?.cancel()
            pausedListenCheck = Task { [weak self, pausedListenStartTimeout] in
                try? await Task.sleep(nanoseconds: pausedListenStartTimeout)
                guard !Task.isCancelled, let self, self.holdingPause, self.deviceSession === session else { return }
                if !self.isListeningOnGlasses {
                    // Nobody asked the glasses to listen (not connected, iPhone mic) – says nothing about the test
                    self.giveUpPausedListen(on: session, reason: "no glasses listen was requested", failed: false)
                } else if !self.speechStarted {
                    self.giveUpPausedListen(on: session, reason: "recognizer did not start while paused")
                }
            }
            return
        }
        lastAutoResumeAt = now
        requestResume(of: session)
    }

    /// Ask the glasses to resume – at once: the pause is already confirmed when its state arrives here
    /// (it used to wait 0.4 s first). If the first request is lost, the second follows quickly.
    private func requestResume(of session: DeviceSession) {
        resumeTask?.cancel()
        resumeTask = Task { [weak self] in
            // Two requests only (was four): glasses that stay paused are in use by something else
            for attempt in 1...2 {
                guard !Task.isCancelled, let self, self.deviceSession === session, session.state == .paused else { return }
                self.logGesture("Resume requested (\(attempt)/2)")
                self.lastResumeRequestAt = Date()
                session.resume()
                try? await Task.sleep(nanoseconds: attempt == 1 ? 350_000_000 : 1_500_000_000)
            }
            guard !Task.isCancelled, let self, self.deviceSession === session, session.state == .paused else { return }
            self.logGesture("Still paused after 2 resume requests – guess: Meta AI is using the glasses. Not asking again; tap the touchpad once")
            self.cancelGlassesListen()
        }
    }

    /// Test "Meta beeps only" did not work on these glasses: resume now and listen the normal way
    private func giveUpPausedListen(on session: DeviceSession, reason: String, failed: Bool = true) {
        guard holdingPause else { return }
        holdingPause = false
        pausedListenCheck?.cancel()
        pausedListenCheck = nil
        if failed {
            pausedListenFailed = true
            logGesture("Glasses speech: listen while paused does NOT work (\(reason)) – resuming, normal way from now on")
        } else {
            logGesture("Glasses speech: not listening while paused (\(reason)) – resuming")
        }
        detachSpeech(from: session)
        requestResume(of: session)
    }

    /// The sentence is in (or listening ended) while the session was held paused → resume now; the
    /// glasses' resume beep is the "got it" signal.
    private func endHeldPause(gotIt: Bool) {
        guard holdingPause else { return }
        holdingPause = false
        pausedListenCheck?.cancel()
        pausedListenCheck = nil
        resumeBeepWasGotIt = gotIt
        guard let session = deviceSession else { return }
        // The recognizer does not survive the resume either – drop it, the next tap attaches a new one
        detachSpeech(from: session)
        requestResume(of: session)
    }

    /// True once after a sentence whose "got it" was the glasses' resume beep (then no app tone)
    func takeResumeBeepAsGotIt() -> Bool {
        let was = resumeBeepWasGotIt
        resumeBeepWasGotIt = false
        return was
    }

    private func sessionEnded() {
        if Date().timeIntervalSince(sessionStartedAt) > stableSessionDuration { sessionFailures = 0 }
        // Idle policy: the glasses stopped a session that was paused (parked)
        let lostWhilePaused = idlePolicy != .alwaysOn && sessionPaused
        idleStopTask?.cancel()
        idleStopTask = nil
        startTask?.cancel()
        startTask = nil
        let status: FrameSourceStatus = isArmed
            ? (connectionStatus.isReady || connectionStatus == .connecting ? .standby : connectionStatus)
            : .disconnected
        teardown(status: status)
        if offMode {
            // Off until tap: a session the glasses ended stays off – the next trigger opens a new one
            logGesture("OFF trigger – the glasses ended the session. The next tap, Siri or the mic button opens it again")
            onSessionClosedIdle?()
            return
        }
        if lostWhilePaused { scheduleParkedReopen() } else { scheduleSessionRetry() }
    }

    /// Safety net: the glasses stopped a parked session. Do not reopen a started session in a loop –
    /// reopen once, park it at once, and do that at most every `parkedReopenMinGap`.
    private func scheduleParkedReopen() {
        guard !offMode else { return }
        guard isArmed, !isSuspended, gesturesEnabled, !closedIdle, !parkedNotWorn, hingesOpen != false else { return }
        guard sessionRetryTask == nil else { return }
        let sinceLast = Date().timeIntervalSince(lastParkedReopenAt)
        let wait = max(Double(sessionRetryDelay) / 1_000_000_000, parkedReopenMinGap - sinceLast)
        logGesture("PARK lost – the glasses stopped the parked session. One reopen in \(Int(wait)) s, parked again at once (at most every \(Int(parkedReopenMinGap / 60)) min, no loop)")
        sessionRetryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.sessionRetryTask = nil
            guard self.idlePolicy != .alwaysOn, self.deviceSession == nil else {
                self.ensureGestureSession()
                return
            }
            self.lastParkedReopenAt = Date()
            self.parkSoonAfterOpen = true
            self.ensureGestureSession()
        }
    }

    private func gesturesEnabledChanged() {
        if gesturesEnabled {
            ensureGestureSession(resetRetries: true)
            if let session = deviceSession, inputs == nil { scheduleInputsAttach(to: session, waitForDevice: false) }
            return
        }
        inputsAttachTask?.cancel()
        inputsAttachTask = nil
        sessionRetryTask?.cancel()
        sessionRetryTask = nil
        detachInputs(from: deviceSession)
        gestureHint = nil
        // Without gestures as before: session only while the camera runs
        if camera == nil, startTask == nil, deviceSession != nil {
            teardown(status: isArmed ? .standby : .disconnected)
        }
    }

    // MARK: - Idle connection policy (v8.2)
    //
    // A started session costs the glasses about 12 %/h. `park`: about 10 s after the app went to rest the
    // app removes speech and inputs and calls `pause()`. The glasses keep the link, and a single tap on the
    // touchpad resumes the session by itself ("pauses or resumes the device session") – a `started` this app
    // did not ask for is therefore the tap. `offWhenIdle` parks the same way and stops the session after
    // `idleOffMinutes`. Everything here runs on the phone: nothing asks the glasses for anything.

    private func idlePolicyChanged(from old: IdleConnection) {
        logGesture("Idle connection: \(idlePolicy.rawValue)")
        idleTask?.cancel()
        idleTask = nil
        if offMode {
            // Off until tap: pending reopens are dropped; an open session is stopped by the idle watch
            closedIdle = false
            sessionRetryTask?.cancel()
            sessionRetryTask = nil
            if deviceSession != nil { startIdleWatch(parkAfter: offCloseDelay) }
            return
        }
        if idlePolicy != .offWhenIdle, closedIdle {
            closedIdle = false
            ensureGestureSession(resetRetries: true)
        }
        // Coming from "off until tap" there is no session: the other policies hold one for the gestures
        if old == .offUntilTrigger, deviceSession == nil { ensureGestureSession(resetRetries: true) }
        guard let session = deviceSession else { return }
        if idlePolicy == .alwaysOn {
            endIdleBackgroundTime()
            if idleParked, session.state == .paused {
                logGesture("UNPARK app – \"Always on\" was chosen")
                requestResume(of: session)
            }
        } else {
            startIdleWatch(parkAfter: idleParkDelay)
        }
    }

    /// The flow controller went to rest (answer finished, nothing heard, …): the idle clock starts now.
    /// Takes a little background time so iOS does not suspend the app before the session is parked.
    func appMayBeIdle() {
        lastActivityAt = Date()
        if offMode {
            // Off until tap: the stop clock starts now, whatever state the session is in
            guard deviceSession != nil else { return }
            beginIdleBackgroundTime()
            if idleTask == nil { startIdleWatch(parkAfter: offCloseDelay, keepActivity: true) }
            return
        }
        guard idlePolicy != .alwaysOn, gesturesEnabled, let session = deviceSession, session.state == .started else { return }
        beginIdleBackgroundTime()
        if idleTask == nil { startIdleWatch(parkAfter: idleParkDelay, keepActivity: true) }
    }

    /// Why the session must stay started right now (nil = idle)
    private var idleBusyReason: String? {
        if isListeningOnGlasses || holdingPause { return "listening" }
        if camera != nil || startTask != nil || capturesInProgress > 0 || photoWaiter != nil { return "camera" }
        if sessionTask != nil || triggerOpening { return "session starting" }
        if keepCameraForGestures, !offMode { return "camera kept on (test)" }
        if isAppBusy?() == true { return "app busy" }
        return nil
    }

    /// Watch the idle time of the current session until it is parked (and, with `offWhenIdle`, closed)
    private func startIdleWatch(parkAfter: TimeInterval, keepActivity: Bool = false) {
        idleTask?.cancel()
        idleTask = nil
        guard idlePolicy != .alwaysOn, gesturesEnabled || offMode, deviceSession != nil else { return }
        if !keepActivity { lastActivityAt = Date() }
        idleParkAfter = parkAfter
        idleParkAttempts = 0
        beginIdleBackgroundTime()
        idleTask = Task { [weak self] in
            var wait = parkAfter
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(max(0.5, wait) * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                guard let next = self.idleTick() else {
                    // A tick that tore the session down has already replaced or cleared the task
                    if !Task.isCancelled { self.idleTask = nil }
                    return
                }
                wait = next
            }
        }
    }

    /// One look at the idle state. Returns the seconds until the next look, nil when there is nothing left to do.
    private func idleTick() -> TimeInterval? {
        guard idlePolicy != .alwaysOn, gesturesEnabled || offMode, isArmed, let session = deviceSession else {
            endIdleBackgroundTime()
            return nil
        }
        let now = Date()
        if idleBusyReason != nil {
            lastActivityAt = now
            idleParkAfter = offMode ? offCloseDelay : idleParkDelay
            return idleBusyPoll
        }
        let idleFor = now.timeIntervalSince(lastActivityAt)
        if offMode {
            // Off until tap: no park – stop the session (started or paused) once the app has rested long enough
            guard idleFor >= offCloseDelay else { return offCloseDelay - idleFor }
            // Never touch the glasses during a phone call or while Meta AI has them – look again later
            if activePhoneCall(logFalse: false) != nil || now < metaQuietUntil { return idleBusyPoll }
            closeAfterTrigger(idleFor: idleFor)
            return nil
        }
        let offAfter = TimeInterval(max(1, idleOffMinutes) * 60)
        if idlePolicy == .offWhenIdle, idleFor >= offAfter {
            closeForIdle(idleFor: idleFor)
            return nil
        }
        switch session.state {
        case .started:
            guard idleFor >= idleParkAfter else { return idleParkAfter - idleFor }
            // Never touch the glasses during a phone call or while Meta AI has them – look again later
            if activePhoneCall(logFalse: false) != nil || now < metaQuietUntil { return idleBusyPoll }
            if let asked = idlePauseRequestedAt, now.timeIntervalSince(asked) < idlePauseConfirmWindow { return 1 }
            guard idleParkAttempts < maxIdleParkAttempts else {
                idlePauseRequestedAt = nil
                logGesture("PARK failed – the glasses did not confirm the pause after \(maxIdleParkAttempts) tries. The session stays started until the next question")
                endIdleBackgroundTime()
                return idlePolicy == .offWhenIdle ? max(1, offAfter - idleFor) : nil
            }
            requestIdlePark(of: session, idleFor: idleFor)
            return idlePauseConfirmWindow
        case .paused:
            // Parked (or paused by the glasses): nothing to do but, with `offWhenIdle`, wait for the off time
            endIdleBackgroundTime()
            return idlePolicy == .offWhenIdle ? max(1, offAfter - idleFor) : nil
        case .idle, .starting:
            return idleBusyPoll
        case .stopping, .stopped:
            endIdleBackgroundTime()
            return nil
        }
    }

    /// Park: remove the beta capabilities, then pause. The order matters – removing them after the pause
    /// fails (`sessionAlreadyStopped`), and they do not survive a pause anyway.
    private func requestIdlePark(of session: DeviceSession, idleFor: TimeInterval) {
        inputsAttachTask?.cancel()
        inputsAttachTask = nil
        detachInputs(from: session)
        detachSpeech(from: session)
        idleParkAttempts += 1
        idlePauseRequestedAt = Date()
        logGesture("PARK requested – idle \(Int(idleFor)) s, speech and inputs removed, pausing the session (try \(idleParkAttempts)/\(maxIdleParkAttempts))")
        session.pause()
    }

    /// `offUntilTrigger`: stop the session (stop, not pause). The next trigger opens a new one.
    private func closeAfterTrigger(idleFor: TimeInterval) {
        let open = Date().timeIntervalSince(sessionStartedAt)
        logGesture("OFF trigger – idle \(Int(idleFor)) s, session stopped after \(Int(open)) s open. The next tap, Siri or the mic button opens it again")
        cancelPendingWork()
        teardown(status: isArmed ? .standby : .disconnected)
        onSessionClosedIdle?()
    }

    /// `offWhenIdle`: stop the session fully. It opens again on a don event or when the app is opened.
    private func closeForIdle(idleFor: TimeInterval) {
        closedIdle = true
        logGesture("OFF idle – nothing for \(Int(idleFor / 60)) min, session closed. Put the glasses on again (off and on) or open the app to arm it")
        cancelPendingWork()
        teardown(status: isArmed ? .standby : .disconnected)
    }

    /// Catch up on the off time when the app was suspended while its timer should have fired
    private func closeIfIdleTooLong() {
        if offMode {
            // Off until tap: a session must never outlive its question, also if the timer could not run
            guard deviceSession != nil, sessionTask == nil, idleBusyReason == nil,
                  activePhoneCall(logFalse: false) == nil, Date() >= metaQuietUntil else { return }
            let idleFor = Date().timeIntervalSince(lastActivityAt)
            if idleFor >= offCloseDelay + 20 { closeAfterTrigger(idleFor: idleFor) }
            return
        }
        guard idlePolicy == .offWhenIdle, gesturesEnabled, deviceSession != nil, sessionTask == nil,
              idleBusyReason == nil else { return }
        let idleFor = Date().timeIntervalSince(lastActivityAt)
        guard idleFor >= TimeInterval(max(1, idleOffMinutes) * 60) else { return }
        closeForIdle(idleFor: idleFor)
    }

    /// Something asks for the session again (glasses put on, app opened): the idle clock restarts, and a
    /// session that `offWhenIdle` closed opens again.
    private func armFromIdle(reason: String) {
        guard !offMode else { return } // off until tap: only a trigger opens the session
        lastActivityAt = Date()
        guard closedIdle else { return }
        closedIdle = false
        logGesture("ARM \(reason) – session opens\(idlePolicy == .offWhenIdle ? " for \(idleOffMinutes) min" : "")")
        ensureGestureSession(resetRetries: true)
    }

    /// The glasses resumed the session and this app did not ask for it. With the idle policy that is the
    /// single tap on the touchpad → listen. The state does not say why, so the same guards as for a pause
    /// apply (phone call, Meta AI, not worn, rate limit). If it was not a tap and nothing is said, the idle
    /// watch simply parks the session again.
    private func handleGlassesResume(of session: DeviceSession, wasParked: Bool) {
        guard gesturesEnabled, tapToTalk else { return }
        let now = Date()
        if let call = activePhoneCall() {
            logGesture("UNPARK glasses – during a phone call (\(call)), not taken as a tap")
            return
        }
        if now.timeIntervalSince(lastCallEndedAt) < callEndQuiet {
            logGesture("UNPARK glasses – right after a phone call, not taken as a tap")
            return
        }
        if now < metaQuietUntil {
            logGesture("UNPARK glasses – while yielding to Meta AI, not taken as a tap")
            return
        }
        let worn = !(lastDonState?.hasSuffix("doffed") ?? false)
        let settled = now.timeIntervalSince(lastDonChangeAt) > 3
        recentUnparks.removeAll { now.timeIntervalSince($0) > 60 }
        guard worn, settled, now.timeIntervalSince(lastTapTalkAt) > 1.5, recentUnparks.count < 6 else {
            logGesture("UNPARK glasses – not taken as a tap (worn \(worn), settled \(settled), \(recentUnparks.count) in the last minute)")
            return
        }
        recentUnparks.append(now)
        lastTapTalkAt = now
        lastGestureAt = now
        lastActivityAt = now
        // A second pause right after this, with nothing said, is Meta AI or a cancel tap (see handleDevicePause)
        lastAutoResumeAt = now
        lastUnparkTapAt = now
        logGesture("UNPARK tap – the glasses resumed the \(wasParked ? "parked" : "paused") session → listen")
        onGesture?(.listen)
    }

    /// A photo (or anything else that needs a started session) while the session is parked: resume and wait
    private func unparkForWork(_ session: DeviceSession) async -> Bool {
        guard idleParked || idlePolicy != .alwaysOn, !holdingPause else { return false }
        // Meta AI has the glasses, or a phone call runs: leave them alone
        guard Date() >= metaQuietUntil, activePhoneCall(logFalse: false) == nil else { return false }
        lastActivityAt = Date()
        logGesture("UNPARK app – the session is needed (photo or question)")
        requestResume(of: session)
        let deadline = Date().addingTimeInterval(4)
        while Date() < deadline, !Task.isCancelled, deviceSession === session {
            // `sessionPaused` clears when our own state handler has seen the resume
            if session.state == .started, !sessionPaused { return true }
            if session.state == .stopping || session.state == .stopped { return false }
            try? await Task.sleep(nanoseconds: pollInterval)
        }
        return deviceSession === session && session.state == .started && !sessionPaused
    }

    private func beginIdleBackgroundTime() {
        guard idleBackgroundTask == .invalid else { return }
        idleBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "glasses-idle-park") { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // iOS is about to suspend the app: park now rather than leave a started session behind
                if self.offMode, self.deviceSession != nil, self.idleBusyReason == nil {
                    // Off until tap: never leave a session behind in a suspended app
                    self.closeAfterTrigger(idleFor: Date().timeIntervalSince(self.lastActivityAt))
                } else if self.idlePolicy != .alwaysOn, self.gesturesEnabled, let session = self.deviceSession,
                   session.state == .started, self.idlePauseRequestedAt == nil, self.idleBusyReason == nil,
                   Date() >= self.metaQuietUntil, self.activePhoneCall(logFalse: false) == nil {
                    self.requestIdlePark(of: session, idleFor: Date().timeIntervalSince(self.lastActivityAt))
                }
                self.endIdleBackgroundTime()
            }
        }
    }

    private func endIdleBackgroundTime() {
        guard idleBackgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(idleBackgroundTask)
        idleBackgroundTask = .invalid
    }

    /// "started" / "parked" / "off" with the time it began – for the battery proof line and Settings
    private func refreshConnectionState() {
        let label: String
        switch deviceSession?.state {
        case .started?: label = "started"
        case .paused?: label = "parked"
        default: label = "off"
        }
        guard label != connState else { return }
        connState = label
        connSince = Date()
        connectionSummary = "\(label) since \(Self.clockFormat.string(from: connSince))"
    }

    // MARK: - Trigger from outside (v8.3)

    /// `offUntilTrigger` stopped the session after the answer – the flow controller takes "Now Playing" back
    var onSessionClosedIdle: (() -> Void)?

    /// A session is open or being opened (for the trigger log)
    var sessionLabel: String { deviceSession.map { "\($0.state)" } ?? "none" }
    /// A phone call is going on (ringing, dialling or connected) – triggers are ignored then
    var phoneCallActive: Bool { activePhoneCall(logFalse: false) != nil }
    /// When the wear sensor last changed (put on / taken off) – a "play" right after it is the glasses' auto-play
    var lastWearChangeAt: Date { lastDonChangeAt }
    /// Battery level the glasses pushed last – never asks the glasses (for the log while no session is open)
    var lastKnownBatteryLevel: Int? { batteryLevel }
    var hasOpenSession: Bool { deviceSession != nil }

    /// Open the glasses session for one question and wait until it is started. Used by the triggers that
    /// work with no session (media key tap, Siri, mic button). Idempotent: a started session returns at once,
    /// a second caller waits for the same setup.
    /// - Returns: started or not, the time it took, and why not
    func openForTrigger(source: String, timeout: TimeInterval = 8) async -> (ok: Bool, ms: Int, reason: String?) {
        let begun = Date()
        func ms() -> Int { Int(Date().timeIntervalSince(begun) * 1000) }
        isArmed = true
        isSuspended = false
        lastActivityAt = Date()
        if let session = deviceSession, session.state == .started, !sessionPaused, sessionTask == nil {
            return (true, 0, nil)
        }
        guard WearablesSupport.isConfigured else { return (false, ms(), "Meta SDK not available") }
        if let call = activePhoneCall(logFalse: false) { return (false, ms(), "phone call (\(call))") }
        // The glasses were closed as "not worn": a trigger is a clear wish, open anyway
        parkTask?.cancel()
        parkTask = nil
        parkedNotWorn = false
        sessionFailures = 0
        triggerOpening = true
        defer { triggerOpening = false }
        logGesture("TRIGGER \(source) – opening the glasses session (was \(sessionLabel))")
        let work = Task { [weak self] () -> Bool in await self?.startedSession() != nil }
        let deadline = begun.addingTimeInterval(timeout)
        // Same actor as this function: the flag is only read and written on the main actor
        var finished: Bool?
        let watcher = Task { @MainActor in finished = await work.value }
        while finished == nil, Date() < deadline {
            if let session = deviceSession, session.state == .started, !sessionPaused, sessionTask == nil { break }
            try? await Task.sleep(nanoseconds: pollInterval)
        }
        watcher.cancel()
        if let session = deviceSession, session.state == .started, !sessionPaused {
            lastActivityAt = Date()
            return (true, ms(), nil)
        }
        // Not started in time (or refused): leave nothing half-open behind
        var reason = "not started within \(Int(timeout)) s"
        if finished == false, case .error(let message) = connectionStatus { reason = message }
        work.cancel()
        cancelPendingWork()
        if deviceSession != nil { teardown(status: .standby) }
        return (false, ms(), reason)
    }

    // MARK: - Gestures (MWDATInputs, experimental)

    /// Attach inputs (again) – after a short pause, when the glasses are really there and no photo
    /// is being transferred. Attached too early, they fail silently once (`deviceDisconnected`).
    private func scheduleInputsAttach(to session: DeviceSession, waitForDevice: Bool) {
        // Tap-only mode: no inputs at all. Refused once in this run: not asked again (no log noise on every tap)
        guard gesturesEnabled, inputsWanted, !inputsBlocked, !inputsDeniedThisRun, inputsAttachTask == nil else { return }
        if !buttonInputsEnabled, !inputsEverActive, inputsAttachCount >= maxSilentInputsAttaches {
            inputsDeniedThisRun = true
            logGesture("Inputs never became active in \(inputsAttachCount) attaches – double tap is off for this run. The single tap still works")
            return
        }
        inputsAttachTask = Task { [weak self, inputsAttachDelay, pollInterval, deviceArrivalTimeout] in
            try? await Task.sleep(nanoseconds: inputsAttachDelay)
            if waitForDevice {
                let deadline = Date().addingTimeInterval(deviceArrivalTimeout)
                while session.device?.linkState != .connected, Date() < deadline, !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: pollInterval)
                }
            }
            // Don't touch anything while a photo is coming over Bluetooth – otherwise it drops out again
            while self?.photoWaiter != nil, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: pollInterval)
            }
            guard !Task.isCancelled, let self else { return }
            self.inputsAttachTask = nil
            guard self.isArmed, self.gesturesEnabled, self.inputsWanted, self.deviceSession === session, session.state == .started else { return }
            self.detachInputs(from: session)
            self.attachInputs(to: session)
        }
    }

    private func attachInputs(to session: DeviceSession) {
        guard inputs == nil, inputsWanted else { return }
        let inputsConfig = self.inputsConfig
        if inputsRemovalPending {
            // Leftover capability from before the pause – release it now that the session runs again
            do {
                try session.removeInputs()
                logGesture("Leftover inputs removed")
            } catch {
                logGesture("Leftover removeInputs failed: \(error)")
            }
            inputsRemovalPending = false
        }
        var attached: Inputs?
        do {
            attached = try session.addInputs(configuration: inputsConfig)
        } catch {
            logGesture("Attach failed: \(error) – \(error.localizedDescription)")
            // Most likely "a capability of this kind is already active": remove it and add once more
            do {
                try session.removeInputs()
                logGesture("Removed existing inputs, attaching again")
                attached = try session.addInputs(configuration: inputsConfig)
            } catch {
                logGesture("Attach after remove failed: \(error)")
                retryInputs(on: session)
                return
            }
        }
        guard let attached else {
            // Session is running, but the glasses offer no gestures – a fact, not an error
            gestureHint = "These glasses report no gestures"
            logGesture("Attach: glasses returned no inputs")
            return
        }
        let sources = inputsConfig.sources.map { "\($0)" }.sorted().joined(separator: ",")
        logGesture("Inputs attached [\(sources)] state \(attached.state) · session \(session.state) · \(contextLabel)")
        inputs = attached
        inputsAttachCount += 1
        inputsLeftInactive = false
        inputsActiveSince = nil
        eventsAtAttach = gestureEventCount
        // Subscribe right away – these publishers don't replay anything either
        attached.statePublisher.listen { [weak self] state in
            Task { @MainActor [weak self] in self?.handle(inputsState: state, of: attached) }
        }.store(in: inputsTokens)
        attached.errorPublisher.listen { [weak self] error in
            Task { @MainActor [weak self] in self?.handle(inputsError: error, of: attached) }
        }.store(in: inputsTokens)
        let events = attached.events
        inputsDrain = Task { [weak self] in
            for await event in events {
                self?.handle(inputEvent: event)
            }
            // Stream ended (e.g. after an error) – the capability stays attached, so reattach
            guard !Task.isCancelled, let self, self.inputs === attached, let session = self.deviceSession else { return }
            self.logGesture("Inputs event stream ended (state \(attached.state))")
            self.retryInputs(on: session)
        }
    }

    /// Reattach inputs, at most `maxInputsRetries` times in a row (reset as soon as they are active)
    private func retryInputs(on session: DeviceSession) {
        guard !inputsBlocked, inputsAttachTask == nil else { return }
        guard inputsRetries < maxInputsRetries else {
            // Double tap only: no warning in Settings – the single tap works without the inputs
            if buttonInputsEnabled { gestureHint = "Glasses gestures are not responding – switch the glasses off and on" }
            logGesture("Inputs: gave up after \(maxInputsRetries) reattach tries")
            return
        }
        inputsRetries += 1
        logGesture("Inputs reattach \(inputsRetries)/\(maxInputsRetries)")
        scheduleInputsAttach(to: session, waitForDevice: false)
    }

    private func detachInputs(from session: DeviceSession?) {
        inputsDrain?.cancel()
        inputsDrain = nil
        inputsTokens.clear()
        if inputs != nil {
            if let since = inputsActiveSince {
                logGesture("Inputs removed: was active \(Int(Date().timeIntervalSince(since))) s, \(gestureEventCount - eventsAtAttach) events")
            }
            do {
                try session?.removeInputs()
                inputsRemovalPending = false
            } catch {
                inputsRemovalPending = true
                logGesture("removeInputs failed: \(error) – will remove again before the next attach")
            }
        }
        inputsActiveSince = nil
        inputs = nil
        inputsLeftInactive = false
        gesturesActive = false
    }

    private func handle(inputsState state: InputsState, of capability: Inputs) {
        guard inputs === capability, let session = deviceSession else { return }
        logGesture("Inputs state: \(state)")
        switch state {
        case .active:
            inputsEverActive = true
            inputsActiveSince = Date()
            logGesture("Inputs ACTIVE – double-tap or press capture now (\(contextLabel))")
            inputsLeftInactive = true
            inputsRetries = 0
            gesturesActive = true
            gestureHint = nil
        case .activating, .deactivating:
            inputsLeftInactive = true
        case .inactive:
            gesturesActive = false
            // “inactive” is also the initial state – only a relapse counts (e.g. after a photo
            // or an activation that timed out after 10 s)
            guard inputsLeftInactive else { return }
            retryInputs(on: session)
        @unknown default:
            break
        }
    }

    private func handle(inputsError error: InputsError, of capability: Inputs) {
        guard inputs === capability else { return }
        logGesture("Inputs error: \(error) – \(error.description)")
        switch error {
        case .permissionDenied:
            // Not approved for this app (Wearables Developer Center) – cannot be requested at runtime
            inputsBlocked = true
            inputsDeniedThisRun = true
            gesturesActive = false
            if buttonInputsEnabled { gestureHint = "Gestures not enabled – is developer mode on in the Meta AI app?" }
            logGesture("Inputs not permitted for this app – double tap and buttons are off for this run. The single tap still works")
        case .capabilityUnavailable:
            inputsBlocked = true
            inputsDeniedThisRun = true
            gesturesActive = false
            if buttonInputsEnabled { gestureHint = "These glasses offer no gestures to apps" }
            logGesture("Inputs not offered by these glasses – double tap and buttons are off for this run. The single tap still works")
        default:
            // Reattaching handles everything else (errors leave the capability attached)
            if let session = deviceSession { retryInputs(on: session) }
        }
    }

    /// Translate a glasses gesture into the app's language. Everything is logged – how the real
    /// glasses split double press and swipe has not yet been measured on hardware.
    private func handle(inputEvent event: InputEvent) {
        lastGestureAt = Date()
        gestureEventCount += 1
        UserDefaults.standard.set(true, forKey: "rb.inputEventSeen") // the buttons do send something on these glasses
        logGesture("Event #\(gestureEventCount): \(event) · source \(event.source)")
        switch event {
        case .select:
            // Double tap on the touchpad (single tap and hold stay with the system)
            guard doubleTapListens else {
                logGesture("Double tap ignored (\"Double tap = talk\" is off)")
                break
            }
            lastTapTalkAt = Date() // a pause that follows the same tap must not start listening twice
            lastActivityAt = Date()
            onGesture?(.listen)
        case .capture(let pressType, _, _):
            // Short press = talk to Claude (Claude asks for a photo itself when needed).
            // Double press = "What do you see?". Hold stays with the system.
            if pressType == .shortPress {
                pendingCaptureShortPress?.cancel()
                pendingCaptureShortPress = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 450_000_000)
                    guard !Task.isCancelled else { return }
                    self?.onGesture?(.listen)
                }
            } else if "\(pressType)".lowercased().contains("double") {
                pendingCaptureShortPress?.cancel()
                pendingCaptureShortPress = nil
                onGesture?(.photo)
            }
        case .button:
            // Action button (Oakley Meta Vanguard) like double tap
            onGesture?(.listen)
        case .back:
            onGesture?(.cancel)
        case .nav, .drag:
            // Swipe (otherwise the glasses' volume) – deliberately no action
            break
        @unknown default:
            break
        }
    }

    // MARK: - Glasses speech (MWDATSpeech, experimental)

    /// Ask for the glasses' microphone permission (opens the Meta AI app once) – only after the user
    /// switched the setting on, never on its own.
    func requestGlassesMicrophone() async {
        guard WearablesSupport.isConfigured else { return }
        do {
            var granted = try await wearables.checkPermissionStatus(.microphone) == .granted
            if !granted { granted = try await wearables.requestPermission(.microphone) == .granted }
            speechMicGranted = granted
            logGesture("Glasses speech: microphone permission \(granted ? "granted" : "NOT granted – allow it in the Meta AI app")")
        } catch {
            logGesture("Glasses speech: microphone permission failed: \(error) – \(error.localizedDescription)")
        }
    }

    /// Listen for one sentence with the glasses' own speech recognition. If the session is paused
    /// (the tap) or not there yet, it starts as soon as the session reports `started`.
    /// - Parameter noResultTimeout: no text at all within this time → `onGlassesSpeechEnded`
    func listenOnGlasses(noResultTimeout: TimeInterval) {
        cancelGlassesSpeechTimers()
        speechListenID += 1
        let id = speechListenID
        isListeningOnGlasses = true
        speechStarted = false
        speechRan = false
        speechHeard = ""
        speechCommitted = ""
        speechAttachError = nil
        speechKicked = false
        speechRestarting = false
        lastActivityAt = Date()
        let sessionLabel = deviceSession.map { "\($0.state)" } ?? "none"
        logGesture("Glasses speech: requested (session \(sessionLabel))")
        // Watchdog: a recognizer that runs but delivers nothing for ~50 s is restarted once
        speechStaleTask = Task { [weak self, speechStaleAfter] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard !Task.isCancelled, let self, self.speechListenID == id, self.isListeningOnGlasses else { return }
                guard self.speechWatchdogEnabled, self.speechStarted, !self.speechKicked,
                      Date().timeIntervalSince(self.speechFreshAt) >= speechStaleAfter else { continue }
                self.restartGlassesRecognizer(reason: "no text for \(Int(speechStaleAfter)) s")
            }
        }
        speechWatchdog = Task { [weak self, speechMaxDuration] in
            try? await Task.sleep(nanoseconds: UInt64(noResultTimeout * 1_000_000_000))
            guard !Task.isCancelled, let self, self.speechListenID == id, self.isListeningOnGlasses else { return }
            if self.speechHeard.isEmpty {
                self.endGlassesSpeech(reason: "no text within \(Int(noResultTimeout)) s (recognizer \(self.speechStarted ? "started" : "never started"))")
                return
            }
            try? await Task.sleep(nanoseconds: UInt64(max(1, speechMaxDuration - noResultTimeout) * 1_000_000_000))
            guard !Task.isCancelled, self.speechListenID == id, self.isListeningOnGlasses else { return }
            self.logGesture("Glasses speech: \(Int(speechMaxDuration)) s limit – taking the text so far")
            self.deliverGlassesSpeech(self.speechHeard)
        }
        guard let session = deviceSession else {
            if offMode {
                // Off until tap: the app asked to listen (mic button, follow-up) – open the session for it.
                // Speech starts when the session reports `started` (openSession → startGlassesSpeechIfWanted).
                guard !triggerOpening, sessionTask == nil else { return }
                Task { [weak self] in
                    guard let self else { return }
                    let opened = await self.openForTrigger(source: "listen")
                    if !opened.ok, self.isListeningOnGlasses, self.speechListenID == id {
                        self.endGlassesSpeech(reason: "glasses session did not start (\(opened.reason ?? "?"))")
                    }
                }
                return
            }
            armFromIdle(reason: "app")
            ensureGestureSession(resetRetries: true)
            return
        }
        if idleParked, session.state == .paused {
            // Asked from the app (mic button, follow-up) while parked: resume – speech starts with `started`
            logGesture("UNPARK app – listening was requested")
            requestResume(of: session)
            return
        }
        startGlassesSpeechIfWanted(on: session)
    }

    /// Stop waiting for a sentence without telling anyone (answer starts, cancel, disconnect)
    func cancelGlassesListen() {
        guard isListeningOnGlasses else { return }
        isListeningOnGlasses = false
        cancelGlassesSpeechTimers()
        speech?.stop()
        logGesture("Glasses speech: cancelled")
        endHeldPause(gotIt: false)
    }

    private func cancelGlassesSpeechTimers() {
        speechWatchdog?.cancel()
        speechWatchdog = nil
        speechFinalTask?.cancel()
        speechFinalTask = nil
        speechStaleTask?.cancel()
        speechStaleTask = nil
        speechRestarting = false
    }

    /// Watchdog: stop() and, when the glasses confirm `stopped` (or after 0.7 s), start() again
    private func restartGlassesRecognizer(reason: String) {
        guard let speech, !speechRestarting else { return }
        speechKicked = true
        speechRestarting = true
        speechFreshAt = Date()
        logGesture("Glasses speech: watchdog – \(reason), stop() + start() once")
        speech.stop()
        let attachID = speechAttachID
        let listenID = speechListenID
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard let self, self.speechRestarting, self.speechAttachID == attachID, self.speechListenID == listenID,
                  self.isListeningOnGlasses else { return }
            self.speechRestarting = false
            self.speechStarted = false
            self.speech?.start()
        }
    }

    private func startGlassesSpeechIfWanted(on session: DeviceSession) {
        guard glassesSpeechEnabled, isListeningOnGlasses,
              session.state == .started || (holdingPause && session.state == .paused) else { return }
        let id = speechListenID
        Task { [weak self] in await self?.startGlassesSpeech(on: session, id: id) }
    }

    private func startGlassesSpeech(on session: DeviceSession, id: Int) async {
        guard isListeningOnGlasses, speechListenID == id else { return }
        if !speechMicGranted {
            // Silent check only – the request (Meta AI app) happens when the setting is switched on
            let granted = ((try? await wearables.checkPermissionStatus(.microphone) == .granted) ?? false)
            speechMicGranted = granted
            guard isListeningOnGlasses, speechListenID == id else { return }
            guard granted else {
                endGlassesSpeech(reason: "glasses microphone permission not granted – switch the setting off and on with the app open")
                return
            }
        }
        for attempt in 1...2 {
            // Paused again in the meantime → the next `started` comes back here
            guard deviceSession === session,
                  session.state == .started || (holdingPause && session.state == .paused) else { return }
            if speech == nil { attachSpeech(to: session) }
            if let speech {
                if speech.state == .started {
                    speechStarted = true
                    let silentFor = Date().timeIntervalSince(speechFreshAt)
                    if speechWatchdogEnabled, !speechKicked, silentFor >= speechStaleAfter {
                        // Left running from an earlier question and silent since: presumed dead
                        restartGlassesRecognizer(reason: "recognizer has run silent for \(Int(silentFor)) s")
                    } else {
                        logGesture("Glasses speech: already listening")
                    }
                } else {
                    logGesture("Glasses speech: start requested (state \(speech.state), try \(attempt))")
                    speech.start()
                }
                return
            }
            guard attempt == 1, !holdingPause else { break }
            try? await Task.sleep(nanoseconds: speechAttachRetryDelay)
            guard isListeningOnGlasses, speechListenID == id else { return }
        }
        if holdingPause {
            // Test: no recognizer on a paused session → resume; the `started` that follows attaches it normally
            giveUpPausedListen(on: session, reason: speechAttachError ?? "could not attach")
            return
        }
        endGlassesSpeech(reason: speechAttachError ?? "could not attach")
    }

    /// Attach the recognizer. Like the inputs it does not survive a session pause, so it is added
    /// anew after every resume.
    private func attachSpeech(to session: DeviceSession) {
        guard speech == nil else { return }
        if speechRemovalPending {
            // Leftover capability from before the pause
            do {
                try session.removeSpeech()
                logGesture("Glasses speech: leftover capability removed")
            } catch {
                logGesture("Glasses speech: leftover removeSpeech failed: \(error)")
            }
            speechRemovalPending = false
        }
        var attached: MWDATSpeech.Speech?
        do {
            attached = try session.addSpeech()
        } catch {
            logGesture("Glasses speech: attach failed: \(error) – \(error.localizedDescription)")
            // Most likely "a capability of this kind is already active": remove it and add once more
            do {
                try session.removeSpeech()
                attached = try session.addSpeech()
            } catch {
                speechAttachError = "attach failed: \(error)"
                return
            }
        }
        guard let attached else {
            speechAttachError = "these glasses report no on-device speech recognition"
            return
        }
        speechAttachID += 1
        let attachID = speechAttachID
        speech = attached
        logGesture("Glasses speech: attached (state \(attached.state))")
        // Subscribe before start() – these publishers don't replay anything either
        attached.transcriptionPublisher.listen { [weak self] result in
            let text = result.text
            let isFinal = result.isFinal
            Task { @MainActor [weak self] in self?.handleGlassesTranscript(text, isFinal: isFinal, attachID: attachID) }
        }.store(in: speechTokens)
        attached.statePublisher.listen { [weak self] state in
            let started = state == .started
            let stopped = state == .stopped
            let label = "\(state)"
            Task { @MainActor [weak self] in self?.handleGlassesSpeechState(label, started: started, stopped: stopped, attachID: attachID) }
        }.store(in: speechTokens)
        attached.errorPublisher.listen { [weak self] error in
            let label = "\(error)"
            Task { @MainActor [weak self] in self?.handleGlassesSpeechError(label, attachID: attachID) }
        }.store(in: speechTokens)
    }

    private func detachSpeech(from session: DeviceSession?) {
        speechTokens.clear()
        speechAttachID += 1
        guard speech != nil else { return }
        speech = nil
        speechStarted = false
        logGesture("Glasses speech: detached")
        do {
            try session?.removeSpeech()
            speechRemovalPending = false
        } catch {
            speechRemovalPending = true
            logGesture("Glasses speech: removeSpeech failed: \(error) – will remove again before the next attach")
        }
    }

    private func handleGlassesSpeechState(_ label: String, started: Bool, stopped: Bool, attachID: Int) {
        guard attachID == speechAttachID else { return }
        logGesture("Glasses speech: state \(label)")
        if stopped, speechRestarting {
            // The watchdog's own stop – start again at once, the question goes on
            speechRestarting = false
            speechStarted = false
            speech?.start()
            return
        }
        if started {
            speechStarted = true
            speechFreshAt = Date()
            if isListeningOnGlasses {
                speechRan = true
                logGesture("Glasses speech: started – speak now")
                onGlassesSpeechStarted?()
            }
        } else if stopped {
            // `stopped` is also the initial state – only a recognizer that was listening counts
            guard speechStarted else { return }
            speechStarted = false
            guard isListeningOnGlasses else { return }
            if speechHeard.isEmpty {
                endGlassesSpeech(reason: "the glasses stopped the recognizer without any text")
            } else {
                // The glasses ended their sentence. He may only be thinking: keep the text, listen again,
                // and send it when the pause is over (no early cut-off).
                speechCommitted = speechHeard
                logGesture("Glasses speech: recognizer stopped – listening on for \(String(format: "%.1f", speechPauseTolerance)) s")
                speech?.start()
                scheduleGlassesDelivery(after: speechPauseTolerance, why: "pause is over")
            }
        }
    }

    private func handleGlassesSpeechError(_ label: String, attachID: Int) {
        guard attachID == speechAttachID else { return }
        logGesture("Glasses speech: error \(label)")
        guard isListeningOnGlasses else { return }
        if speechHeard.isEmpty {
            endGlassesSpeech(reason: "error \(label)")
        } else {
            deliverGlassesSpeech(speechHeard)
        }
    }

    private func handleGlassesTranscript(_ text: String, isFinal: Bool, attachID: Int) {
        guard attachID == speechAttachID else { return }
        speechFreshAt = Date() // the recognizer is alive
        guard isListeningOnGlasses else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        // Earlier final parts stay: either the glasses send the whole text again, or only the new part
        let full = Self.joinSpeech(speechCommitted, trimmed)
        speechHeard = full
        lastGestureAt = Date()
        onGlassesSpeechPartial?(full)
        if isFinal {
            // Final for the glasses is not final for him – he pauses to think. Wait for more first.
            speechCommitted = full
            logGesture("Glasses speech: final part \"\(trimmed.prefix(80))\" – waiting \(String(format: "%.1f", speechPauseTolerance)) s for more")
            scheduleGlassesDelivery(after: speechPauseTolerance, why: "pause is over")
        } else {
            logGesture("Glasses speech: partial \"\(trimmed.prefix(80))\"")
            // If the glasses never mark a text as final, the last partial text counts after a longer pause
            scheduleGlassesDelivery(after: max(Double(speechFinalWait) / 1_000_000_000, speechPauseTolerance + 1), why: "no final text")
        }
    }

    /// Send the text so far when nothing new arrives for `delay` (every new text starts the wait again)
    private func scheduleGlassesDelivery(after delay: TimeInterval, why: String) {
        speechFinalTask?.cancel()
        let id = speechListenID
        speechFinalTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self, self.speechListenID == id, self.isListeningOnGlasses else { return }
            self.logGesture("Glasses speech: \(why) – sending")
            self.deliverGlassesSpeech(self.speechHeard)
        }
    }

    /// "what is the weather" + "in Agra tomorrow" → one sentence; a text that already starts with the
    /// earlier part (the glasses sent everything again) is taken as it is.
    private static func joinSpeech(_ earlier: String, _ new: String) -> String {
        guard !earlier.isEmpty else { return new }
        if new.lowercased().hasPrefix(earlier.lowercased()) { return new }
        if earlier.lowercased().hasSuffix(new.lowercased()) { return earlier }
        return earlier + " " + new
    }

    private func deliverGlassesSpeech(_ text: String) {
        guard isListeningOnGlasses else { return }
        isListeningOnGlasses = false
        cancelGlassesSpeechTimers()
        speech?.stop() // stays attached; the next request starts it again
        logGesture("Glasses speech: final \"\(text.prefix(120))\"")
        endHeldPause(gotIt: true)
        onGlassesSpeechFinal?(text)
    }

    private func endGlassesSpeech(reason: String) {
        guard isListeningOnGlasses else { return }
        isListeningOnGlasses = false
        cancelGlassesSpeechTimers()
        speech?.stop()
        logGesture("Glasses speech: \(speechRan ? "nothing heard" : "failed") – \(reason)")
        endHeldPause(gotIt: false)
        onGlassesSpeechEnded?(reason, speechRan)
    }

    // MARK: - Device state (name, battery, temples)

    private func observeDevice(_ device: Device?) {
        deviceTokens.clear()
        guard let device else { return }
        hasActiveDevice = true
        glassesName = device.name.isEmpty ? device.nameOrId() : device.name
        deviceModel = Self.modelName(device.deviceType())
        apply(DeviceState(linkState: device.linkState, batteryLevel: device.batteryLevel, hingeState: device.hingeState))
        switch device.compatibility() {
        case .deviceUpdateRequired: updateHint = "Glasses update required: open the Meta AI app and update the firmware."
        case .sdkUpdateRequired: updateHint = "This app version is too old for the glasses firmware – please update RayBan Claude."
        default: updateHint = nil
        }
        device.addDeviceStateListener { [weak self] state in
            Task { @MainActor [weak self] in self?.apply(state) }
        }.store(in: deviceTokens)
    }

    private var loggedMissingBattery = false

    /// Battery of the glasses in percent, asked fresh: the state listener and the SDK's device list can
    /// each know it – the battery log showed "?" with the listener value alone.
    func currentBatteryLevel() -> Int? {
        var levels: [Int] = []
        if let level = batteryLevel { levels.append(level) }
        if WearablesSupport.isConfigured {
            for identifier in Wearables.shared.devices {
                guard let device = Wearables.shared.deviceForIdentifier(identifier) else { continue }
                let level: Int? = device.batteryLevel
                if let level { levels.append(level) }
            }
        }
        let known = levels.first { $0 > 0 } ?? levels.first { $0 >= 0 }
        if let known, batteryLevel == nil { batteryLevel = known }
        return known
    }

    /// Last seen wear state ("donned"/"doffed"), read reflectively so it also builds on SDKs without it
    private var lastDonState: String?
    /// Glasses are on the face: connected, temples not closed, wear state donned
    @Published private(set) var glassesWorn = false
    /// Called when `glassesWorn` changes (mic is held open only while worn)
    var onWornChanged: ((Bool) -> Void)?

    private func updateWorn() {
        let donned = lastDonState.map { $0.hasSuffix("donned") && !$0.hasSuffix("undonned") } ?? false
        let worn = hasActiveDevice && hingesOpen != false && donned
        guard worn != glassesWorn else { return }
        glassesWorn = worn
        logGesture(worn ? "Glasses worn" : "Glasses not worn")
        onWornChanged?(worn)
        updateParking()
    }

    // MARK: Session closed while the glasses are not worn (battery)

    /// Glasses taken off (temples still open, e.g. on the table): close the session after a short wait and
    /// open it again when they are put on. Nobody can tap glasses that are not on the head.
    var closeSessionWhenNotWorn = true {
        didSet {
            guard closeSessionWhenNotWorn != oldValue, !closeSessionWhenNotWorn else { return }
            parkTask?.cancel()
            parkTask = nil
            if parkedNotWorn {
                parkedNotWorn = false
                ensureGestureSession(resetRetries: true)
            }
        }
    }
    private var parkedNotWorn = false
    private var cameraOnSince: Date?
    /// When the app last resumed the session by itself after a tap
    private var lastAutoResumeAt: Date?
    /// A second pause this soon after our own resume, with nothing said, is not a new question
    private let yieldWindow: TimeInterval = 6
    /// Until then pauses are left alone (Meta AI is using the glasses)
    private var metaQuietUntil: Date = .distantPast

    /// He spoke to Meta AI ("Hey Meta …"): stop listening and leave the glasses alone for a while –
    /// no resume, no listening, no camera from this app.
    func yieldToMeta(seconds: TimeInterval = 30) {
        metaQuietUntil = Date().addingTimeInterval(seconds)
        logGesture("Yield to Meta AI for \(Int(seconds)) s – pauses are not resumed, nothing listens")
        cancelGlassesListen()
        resumeTask?.cancel()
        resumeTask = nil
        if capturesInProgress == 0, camera != nil, !(keepCameraForGestures && gesturesEnabled) {
            idleStopTask?.cancel()
            idleStopTask = nil
            stopCamera(status: restingStatus)
        }
    }

    /// One line for the diagnostics snapshot
    var diagState: String {
        let session = deviceSession.map { "\($0.state)" } ?? "none"
        return "session \(session)\(sessionPaused ? " (paused)" : "")\(parkedNotWorn ? " (closed: not worn)" : "")"
            + " · worn \(glassesWorn) · wear \(lastDonState ?? "?") · hinges \(hingesOpen.map { $0 ? "open" : "closed" } ?? "?")"
            + " · camera \(camera != nil ? "ON" : "off") · speech \(speech != nil ? "attached" : "no")"
            + " · inputs \(inputs != nil ? "attached" : "no") · listening \(isListeningOnGlasses)"
            + " · idle \(idlePolicy.rawValue)\(idleParked ? " (parked)" : "")\(closedIdle ? " (off: idle)" : "")\(offMode && deviceSession == nil ? " (off until trigger)" : "") · conn \(connectionSummary)"
    }
    /// Photos being taken right now (camera start, exposure wait, retries) – the stream must stay on
    private var capturesInProgress = 0
    private var parkTask: Task<Void, Never>?
    private let parkDelay: UInt64 = 30_000_000_000 // 30 s – taking them off for a moment changes nothing

    private func updateParking() {
        parkTask?.cancel()
        parkTask = nil
        if glassesWorn {
            guard parkedNotWorn else { return }
            parkedNotWorn = false
            logGesture("Glasses worn again – session opens (was closed while not worn)")
            armFromIdle(reason: "don")
            ensureGestureSession(resetRetries: true)
            return
        }
        // Only for a clear "taken off" from the wear sensor – a lost link or closed temples end the session themselves
        guard closeSessionWhenNotWorn, gesturesEnabled, deviceSession != nil,
              lastDonState?.hasSuffix("doffed") == true else { return }
        parkTask = Task { [weak self, parkDelay] in
            try? await Task.sleep(nanoseconds: parkDelay)
            guard !Task.isCancelled, let self else { return }
            self.parkTask = nil
            guard self.closeSessionWhenNotWorn, !self.glassesWorn, self.deviceSession != nil, self.camera == nil,
                  self.startTask == nil, self.capturesInProgress == 0, self.photoWaiter == nil, !self.isListeningOnGlasses else { return }
            self.parkedNotWorn = true
            self.logGesture("Glasses not worn for 30 s – session closed (battery). Opens when worn or when the app is opened")
            self.cancelPendingWork()
            self.teardown(status: self.isArmed ? .standby : .disconnected)
        }
    }

    private func apply(_ state: DeviceState) {
        // Glasses put on again → inputs stop working until re-added (Meta known issue)
        if let don = Mirror(reflecting: state).children
            .first(where: { $0.label?.lowercased().contains("don") == true })
            .map({ "\($0.value)".lowercased() }) {
            if don != lastDonState {
                let wasSet = lastDonState != nil
                lastDonState = don
                lastDonChangeAt = Date()
                logGesture("Wear state: \(don)")
                if wasSet, don.hasSuffix("donned"), !don.hasSuffix("undonned"), gesturesEnabled {
                    // `offWhenIdle`: putting the glasses on arms the session again – no phone needed
                    armFromIdle(reason: "don")
                    reattachGestures(reason: "glasses put on")
                }
            }
        }
        // Temples open again or glasses reconnected → rebuild the gesture session
        let returned = (state.hingeState == .open && hingesOpen == false)
            || (state.linkState == .connected && !hasActiveDevice)
        // Keep the last known level: a later state without a level must not wipe it
        let level: Int? = state.batteryLevel
        if let level, level >= 0 {
            batteryLevel = level
            // Battery proof: one line per level the glasses push (never asked for – no cost for the glasses)
            // Off until tap: only while a session is open anyway – the log never keeps or opens the link
            if level != lastLoggedBattery, !offMode || deviceSession != nil {
                lastLoggedBattery = level
                logGesture("BATT \(level)% · conn \(connState) · since \(Self.clockFormat.string(from: connSince))"
                    + " · speech \(speech != nil ? "y" : "n") · audio \(AudioSessionManager.shared.isActive ? "y" : "n")")
            }
        }
        if level == nil, !loggedMissingBattery {
            // Battery log showed "?": write once what the glasses really report
            loggedMissingBattery = true
            logGesture("Device state without battery level: \(String(describing: state).prefix(300))")
        }
        hasActiveDevice = state.linkState == .connected
        switch state.hingeState {
        case .open: hingesOpen = true
        case .closed: hingesOpen = false
        default: hingesOpen = nil
        }
        // The camera restarts at the next photo anyway – only the session for gestures comes back
        if returned { ensureGestureSession(resetRetries: true) }
        updateWorn()
        // The off timer cannot run while iOS has the app suspended – every pushed state is a chance to catch up
        closeIfIdleTooLong()
    }

    static func modelName(_ type: DeviceType) -> String {
        switch type {
        case .rayBanMeta: return "Ray-Ban Meta"
        case .rayBanMetaOptics: return "Ray-Ban Meta Optics"
        case .metaRayBanDisplay: return "Meta Ray-Ban Display"
        case .oakleyMetaHSTN: return "Oakley Meta HSTN"
        case .oakleyMetaVanguard: return "Oakley Meta Vanguard"
        case .metaGlasses: return "Meta glasses"
        default: return "Unknown glasses"
        }
    }

    // MARK: - Error texts

    private func handleUpdateRequirement(_ error: DeviceSessionError) async {
        guard error == .datAppOnTheGlassesUpdateRequired else { return }
        try? await wearables.openDATGlassesAppUpdate()
    }

    private func describe(_ error: DeviceSessionError) -> String {
        switch error {
        case .noEligibleDevice: return "No glasses found. Switch them on, open the temples, connected in the Meta AI app?"
        case .sessionAlreadyExists: return "The glasses are already in use by another app."
        case .thermalCritical, .thermalEmergency: return "Glasses too warm – let them cool down briefly."
        case .batteryCritical: return "Glasses battery almost empty – please charge."
        case .peakPowerShutdown: return "Glasses shut down due to a power spike – wait a moment."
        case .datAppOnTheGlassesUpdateRequired: return "Update needed on the glasses – the Meta AI app will open."
        case .insufficientSDKVersion: return "This app version is too old for the glasses – please update RayBan Claude."
        case .dwaUnavailable: return "Meta's app on the glasses isn't reachable"
        case .dwaOutOfStuRange: return "Glasses software reports a problem – open the Meta AI app and update the glasses."
        default: return "Glasses session failed: \(error.localizedDescription)"
        }
    }

    private func describe(_ error: StreamError) -> String {
        switch error {
        case .deviceNotFound: return "Glasses not found. Switch them on and open the temples."
        case .deviceNotConnected: return "Glasses disconnected – check Bluetooth."
        case .permissionDenied: return "Camera permission missing – allow it in the Meta AI app."
        case .hingesClosed: return "Temples closed – open them to continue."
        case .thermalHot: return "Glasses too warm – stream paused."
        case .batteryLow: return "Glasses battery low – please charge."
        case .peakPowerLimit: return "Power limit reached – wait a moment."
        case .timeout: return "Timed out – try again."
        case .videoStreamingError, .audioStreamingError: return "Video stream interrupted – reconnect."
        case .internalError: return "Internal SDK error – restart the app."
        default: return "Glasses error: \(error.localizedDescription)"
        }
    }
}

// MARK: - Phone calls (CallKit)

extension RayBanManager: CXCallObserverDelegate {
    nonisolated func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        let id = call.uuid
        let outgoing = call.isOutgoing
        let connected = call.hasConnected
        let ended = call.hasEnded
        let onHold = call.isOnHold
        Task { @MainActor [weak self] in
            self?.callChanged(id: id, outgoing: outgoing, connected: connected, ended: ended, onHold: onHold)
        }
    }
}

/// Throttles JPEG generation (thread-safe, runs in the glasses listener).
final class FrameGate: @unchecked Sendable {
    private let lock = NSLock()
    private var frameInterval: TimeInterval = 1.0
    private var jpegQuality: CGFloat = 0.85
    private var lastCapture: Date = .distantPast

    func update(frameInterval: TimeInterval, jpegQuality: CGFloat) {
        lock.lock(); defer { lock.unlock() }
        self.frameInterval = frameInterval
        self.jpegQuality = jpegQuality
    }

    func jpegIfDue(_ image: UIImage) -> Data? {
        lock.lock()
        let now = Date()
        guard now.timeIntervalSince(lastCapture) >= frameInterval else {
            lock.unlock()
            return nil
        }
        lastCapture = now
        let quality = jpegQuality
        lock.unlock()
        return image.jpegData(compressionQuality: quality)
    }
}
