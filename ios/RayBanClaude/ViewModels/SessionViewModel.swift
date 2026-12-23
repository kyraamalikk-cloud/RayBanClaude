import Foundation
import Combine
import SwiftUI
import UIKit
import MWDATCore
import AudioToolbox

enum SessionState: String {
    case disconnected = "Disconnected"
    case idle = "Ready"
    case standby = "Say \"Hey Claude\""
    case listening = "Listening"
    case thinking = "Thinking"
    case speaking = "Speaking"
}

/// Which route a question is currently taking to Claude
enum Route: Equatable {
    /// PC: Claude Code (channel) or gateway
    case pc
    /// No PC: directly to the Claude API
    case direct
    /// Neither PC reachable nor API key available
    case none
}

/// Where a trigger that works with no glasses session came from (v8.3)
enum TriggerSource: String {
    /// Touchpad tap, delivered by iOS as the play / play-pause media key
    case mediaTap = "media tap"
    /// Double tap, delivered as the next-track media key
    case mediaNext = "media next"
    /// "Ask Claude" App Intent: Siri, Action Button, Shortcuts
    case siri
    /// raybanclaude://listen or raybanclaude://photo
    case url
}

enum TriggerOutcome: Equatable {
    case started
    case ignored(String)
    case failed(String)
}

@MainActor
final class SessionViewModel: ObservableObject {
    /// The one flow controller of the app – the App Intent ("Ask Claude") reaches it through this
    private(set) static weak var current: SessionViewModel?

    @Published private(set) var state: SessionState = .disconnected
    @Published private(set) var transcript: [TranscriptMessage] = []
    @Published private(set) var currentTranscription: String = ""
    @Published private(set) var isConnected: Bool = false
    @Published private(set) var isProcessing: Bool = false
    @Published var errorMessage: String?
    @Published var notice: String?

    @Published var config: ClaudeConfig {
        didSet {
            guard config != oldValue else { return }
            applyConfig()
            config.save()
            if config.wakeWordEnabled != oldValue.wakeWordEnabled, state == .idle || state == .standby { goIdle() }
            if config.memoryEnabled != oldValue.memoryEnabled { syncMemory() }
            if config.idleConnection != oldValue.idleConnection {
                // "Off until tap" closes the wake-word / idle microphone; the other choices open it again
                if state == .idle || state == .standby { goIdle() }
            }
            if config.mediaTapTrigger != oldValue.mediaTapTrigger || config.idleConnection != oldValue.idleConnection {
                restMediaTrigger(reason: "settings")
            }
            if config.glassesSpeech != oldValue.glassesSpeech {
                // Switched on by the user (app open): ask for the glasses' microphone once via the Meta AI app
                if config.glassesSpeech { Task { await rayBanManager.requestGlassesMicrophone() } }
                // The iPhone mic is held open without glasses speech and released with it
                if state == .idle { goIdle() }
            }
        }
    }

    /// Connected via Tailscale (away) instead of the home Wi-Fi
    @Published private(set) var viaTailscale = false

    @Published var activeFrameSource: FrameSourceType = .iPhone {
        didSet { if activeFrameSource != oldValue { switchFrameSource() } }
    }
    @Published private(set) var frameSourceStatus: FrameSourceStatus = .disconnected

    /// Pairing from QR code – waiting for confirmation
    @Published var pendingPairing: PairingRequest?
    /// Tool approval from Claude Code – waiting for Allow/Deny
    @Published private(set) var pendingPermission: PermissionRequest?

    @Published var codeToast: DetectedCode?

    let modeManager = ModeManager()
    let bridge: ClaudeBridge
    let speechManager = SpeechManager()
    let cameraManager = CameraManager()
    let rayBanManager = RayBanManager()
    let phoneActions = PhoneActionHandler()
    let directClient = DirectClaudeClient()
    /// What Claude remembers about you – in demo mode only in memory
    let memory = MemoryStore(persistent: !DemoMode.isActive)

    private var cancellables = Set<AnyCancellable>()
    private var watchdog: Task<Void, Never>?
    private var lastGatewayMode: String?
    /// Gateway conversation already knows the memory
    private var gatewayMemorySent = false
    /// The photo Claude received last (for "Take a photo" → save to the photo library)
    private var lastPhoto: (data: Data, date: Date)?
    /// For this long the last photo still counts as "the photo from just now"
    private let lastPhotoValidity: TimeInterval = 120
    /// Route of the question currently being processed
    private var processingRoute: Route = .none
    /// A question is waiting for the link to the PC (reconnect after the iPhone slept)
    private var connectingForQuestion = false
    /// What is spoken right now is only a short note ("Checking that now.", an error) – no follow-up after it
    private var speakingNote = false

    /// Without a delivery confirmation, a message counts as lost after this time
    private let ackTimeout: UInt64 = 10_000_000_000
    /// Without a reply from Claude, "Thinking" ends after this time
    private let replyTimeout: UInt64 = 180_000_000_000
    /// After a reply, wait this long for a follow-up, then go back to the wake word
    private let followUpTimeout: TimeInterval = 8
    /// After the double tap, wait this long for the question (as after "Hey Claude")
    private let gestureListenTimeout: TimeInterval = 7
    /// Glasses speech: no text from the glasses within this time after a tap → iPhone mic instead
    private let glassesSpeechTimeout: TimeInterval = 6
    /// The current glasses listen is the follow-up after an answer (silence is normal there – no fallback)
    private var glassesListenIsFollowUp = false
    /// Battery log: every 10 min glasses % and iPhone % with what was running (mic held / glasses speech / idle)
    private var batteryTimer: Timer?
    private let batteryLogInterval: TimeInterval = 600
    private var lastBatteryLogAt: Date = .distantPast
    /// Question for the capture button – `VisionIntent` recognizes from it that a photo is needed
    static let gesturePhotoQuestion = "What do you see?"
    /// v8.3: a trigger from outside is opening the glasses session right now (a second one is ignored)
    private var triggerInFlight = false
    /// When the current trigger arrived – for the "speak now" timing line
    private var triggerBeganAt: Date?
    /// v8.4: the ready beep was already played for the current glasses listen (once per listen)
    private var beepedForListen = false

    /// v8.4: the times of one question, for the `TIMING` line
    private struct QuestionTiming {
        var source: String
        /// Tap / Siri / session tap (nil for a follow-up: nobody tapped)
        var tapAt: Date?
        /// The glasses' recognizer reported `started`
        var listenAt: Date?
        /// The finished sentence arrived here
        var speechEndAt: Date?
        /// The question went out to the PC / the API
        var sentAt: Date?
        /// The answer arrived on the phone
        var replyAt: Date?
        var instant = false
    }
    private var timing: QuestionTiming?
    /// The audio that starts next is a short note ("Checking that now.", an error), not the answer
    private var timingSkipsNextAudio = false

    init(config: ClaudeConfig = ClaudeConfig.load()) {
        self.config = config
        self.bridge = ClaudeBridge(config: config)
        Self.current = self
        applyConfig()
        setupBindings()
        setupMediaTrigger()
        setupBridgeCallbacks()
        setupSpeechCallbacks()
        setupPhoneActions()
        memory.onChange = { [weak self] in self?.syncMemory() }
        if DemoMode.isActive {
            loadDemo()
        } else {
            rayBanManager.startMonitoringRegistration()
            // The glasses take priority: if paired, they are the camera (iPhone only as a fallback)
            if rayBanManager.isRegistered { activeFrameSource = .rayBan }
            startBatteryLog()
            // Once per process start: was the app opened by the user or woken by iOS in the background?
            rayBanManager.logGesture(LaunchInfo.summary ?? "LAUNCH build \(Self.buildNumber) · launch details not recorded")
            #if DEBUG
            // Instant answers: the phrase table against the matcher (Models/InstantAnswer.swift)
            let failures = InstantAnswer.selfCheckFailures()
            rayBanManager.logGesture(failures.isEmpty ? "Instant answers self-check OK (\(InstantAnswer.cases.count) phrases)"
                                     : "Instant answers self-check FAILED: \(failures.joined(separator: "; "))")
            #endif
        }
    }

    /// Sample conversation for screenshots (`-demo`): nothing is started or sent
    private func loadDemo() {
        activeFrameSource = .rayBan
        isConnected = true
        frameSourceStatus = .connected
        modeManager.setActiveMode(VisionMode.hvac)
        transcript = [
            TranscriptMessage(role: .user, text: "How old is the boiler and what does F28 mean?"),
            TranscriptMessage(role: .assistant, text: "A Thermavia CondensPro 24 from 2014, so a good twelve years old. F28 means: ignition failed – first check whether the gas valve is open."),
            TranscriptMessage(role: .user, text: "Set a timer for ten minutes for the pasta."),
            TranscriptMessage(role: .system, text: "📱 Timer \"Pasta\" set for 10 min"),
            TranscriptMessage(role: .assistant, text: "On it – I'll let you know in ten minutes."),
        ]
        var confirmation: ActionConfirmation?
        if DemoMode.showConfirmation {
            transcript.append(TranscriptMessage(role: .user, text: "Call Mom."))
            transcript.append(TranscriptMessage(role: .system, text: "📱 Follow-up on the iPhone: call Mom (mobile)"))
            confirmation = ActionConfirmation(kind: .call, title: "Call Mom?",
                                              options: [.init(label: "Mom (mobile)", value: "+490000000000")])
        }
        phoneActions.showDemo(timerLabel: "Pasta", seconds: 9 * 60 + 41, confirmation: confirmation)
        memory.loadDemo(["Daughter is named Mia, birthday on May 3", "Drinks espresso without sugar", "Works as a heating engineer"])
        state = .standby
    }

    // MARK: - Setup

    private func applyConfig() {
        bridge.updateConfig(config)
        speechManager.setLanguage(config.speechLanguage)
        speechManager.setPauseThreshold(config.speechPauseThreshold)
        speechManager.configureElevenLabs(apiKey: config.elevenLabsAPIKey, voiceId: config.elevenLabsVoiceId)
        speechManager.wakeWordEnabled = wakeWordActive
        phoneActions.memory = config.memoryEnabled ? memory : nil
        cameraManager.configure(frameInterval: config.videoFrameInterval, jpegQuality: config.videoJPEGQuality)
        rayBanManager.configure(frameInterval: config.videoFrameInterval, jpegQuality: config.videoJPEGQuality)
        rayBanManager.tapToTalk = config.glassesTapToTalk
        rayBanManager.keepCameraForGestures = config.glassesKeepCamera
        rayBanManager.buttonInputsEnabled = config.glassesButtons
        rayBanManager.glassesSpeechEnabled = config.glassesSpeech
        rayBanManager.audioWithCamera = !config.releaseGlassesAudio
        rayBanManager.closeSessionWhenNotWorn = config.closeSessionWhenNotWorn
        rayBanManager.idleOffMinutes = config.idleOffMinutes
        rayBanManager.idlePolicy = config.idleConnection
        rayBanManager.doubleTapListens = config.glassesDoubleTap
        rayBanManager.speechWatchdogEnabled = config.speechWatchdog
        // The glasses themselves need 2.0 s of silence before they call a text final (measured: 32 questions,
        // 1.7-2.6 s; he never went on talking after a final). Only the rest of the pause slider is waited on top.
        rayBanManager.speechPauseTolerance = max(0.2, config.speechPauseThreshold - 2.0)
        rayBanManager.pausedListenTest = config.glassesPausedListen
        rayBanManager.gesturesEnabled = config.glassesGestures
        // v8.3: the touchpad tap as a media key (works with no glasses session)
        let trigger = MediaTapTrigger.shared
        trigger.nextIsPhoto = config.mediaNextPhoto
        trigger.ignoreAutoPlay = config.ignoreAutoPlayAfterDon
        trigger.isEnabled = config.mediaTapTrigger && !DemoMode.isActive
    }

    // MARK: - Off until tap (v8.3)

    /// "Off until tap": while idle there is no glasses session and no audio session. Claude starts on a
    /// trigger from outside (tap as media key, Siri / Action Button, the mic button).
    private var idleOff: Bool {
        config.idleConnection == .offUntilTrigger && activeFrameSource == .rayBan
    }

    /// The wake word needs an open microphone (call mode on the glasses) all day – not with "Off until tap"
    private var wakeWordActive: Bool { config.wakeWordEnabled && !idleOff }

    private var appStateLabel: String {
        switch UIApplication.shared.applicationState {
        case .active: return "foreground"
        case .inactive: return "inactive"
        case .background: return "background"
        @unknown default: return "?"
        }
    }

    private func setupMediaTrigger() {
        let trigger = MediaTapTrigger.shared
        trigger.log = { [weak self] line in
            if let self { self.rayBanManager.logGesture(line) } else { DiagLog.shared.log(line) }
        }
        trigger.isSpeaking = { [weak self] in self?.speechManager.isSpeaking ?? false }
        trigger.busyReason = { [weak self] in self?.triggerBusyReason }
        trigger.callActive = { [weak self] in self?.rayBanManager.phoneCallActive ?? false }
        trigger.lastWearChange = { [weak self] in self?.rayBanManager.lastWearChangeAt ?? .distantPast }
        trigger.mayClaim = { [weak self] in
            guard let self else { return false }
            // Never under an open glasses session: Meta advises against changing the audio session then
            return self.idleOff && self.config.mediaTapTrigger && !DemoMode.isActive && !self.rayBanManager.hasOpenSession
        }
        trigger.onStopAnswer = { [weak self] in self?.stopAnswerFromTrigger() }
        trigger.onStart = { [weak self] _ in
            Task { await self?.triggerFromOutside(source: .mediaTap) }
        }
        trigger.onPhoto = { [weak self] in
            Task { await self?.triggerFromOutside(source: .mediaNext, photo: true) }
        }
        // The session was stopped after the answer: the tap is a media key again – take it
        rayBanManager.onSessionClosedIdle = { [weak self] in self?.restMediaTrigger(reason: "session closed") }
        // "Speak now": the glasses beep by themselves on a session tap, but not on a media key tap
        rayBanManager.onGlassesSpeechStarted = { [weak self] in
            guard let self else { return }
            let startedAt = Date()
            if self.timing?.listenAt == nil { self.timing?.listenAt = startedAt }
            if let began = self.triggerBeganAt {
                self.triggerBeganAt = nil
                self.rayBanManager.logGesture("TRIGGER listen \(Int(startedAt.timeIntervalSince(began) * 1000)) ms – the glasses listen, speak now")
            }
            // "Speak now" – once per listen (the recognizer starts again after a pause in the sentence)
            guard self.config.listenBeep, !self.beepedForListen, self.state == .listening else { return }
            self.beepedForListen = true
            ReadyBeep.shared.play(speechStartedAt: startedAt, callActive: self.rayBanManager.phoneCallActive)
        }
        ReadyBeep.shared.log = { [weak self] line in
            if let self { self.rayBanManager.logGesture(line) } else { DiagLog.shared.log(line) }
        }
        // Timing: the answer's audio really plays now
        speechManager.onAudioStarted = { [weak self] in self?.logTiming() }
    }

    /// One line per question: where the seconds went. "–" = that step did not happen or is not known.
    private func logTiming() {
        if timingSkipsNextAudio {
            timingSkipsNextAudio = false
            return
        }
        guard let t = timing, t.speechEndAt != nil || t.replyAt != nil else { return }
        timing = nil
        let now = Date()
        func ms(_ from: Date?, _ to: Date?) -> String {
            guard let from, let to else { return "–" }
            return "\(max(0, Int(to.timeIntervalSince(from) * 1000))) ms"
        }
        let total = ms(t.tapAt ?? t.speechEndAt, now)
        if t.instant {
            rayBanManager.logGesture("TIMING tap→listen \(ms(t.tapAt, t.listenAt)) · instant · speech end→audio \(ms(t.speechEndAt, now)) · total \(total) (\(t.source))")
        } else {
            rayBanManager.logGesture("TIMING tap→listen \(ms(t.tapAt, t.listenAt)) · speech end→sent \(ms(t.speechEndAt, t.sentAt))"
                + " · sent→reply \(ms(t.sentAt, t.replyAt)) · reply→audio \(ms(t.replyAt, now)) · total \(total) (\(t.source))")
        }
    }

    /// Why a trigger cannot start a new question right now (nil = idle)
    private var triggerBusyReason: String? {
        if triggerInFlight { return "starting" }
        if state == .listening || rayBanManager.isListeningOnGlasses || speechManager.listenMode == .command { return "listening" }
        if isProcessing || connectingForQuestion || state == .thinking { return "thinking" }
        return nil
    }

    private func stopAnswerFromTrigger() {
        rayBanManager.logGesture("Answer stopped (trigger)")
        speechManager.stopSpeaking()
        rayBanManager.cancelGlassesListen()
        speakingNote = false
        goIdle()
    }

    /// The app is at rest: show "paused" and take Now Playing (again), so the next tap arrives as "play".
    /// Never while other audio plays – the tap stays with the music then.
    private func restMediaTrigger(reason: String) {
        guard config.mediaTapTrigger else { return }
        let trigger = MediaTapTrigger.shared
        guard triggerBusyReason == nil, !speechManager.isSpeaking else { return }
        guard idleOff else {
            if trigger.showsPlaying { trigger.setPlaying(false) }
            return
        }
        // Not under an open glasses session (Meta: do not change the audio session then). The session is
        // stopped about 10 s after the answer and calls here again (`onSessionClosedIdle`).
        guard !rayBanManager.hasOpenSession else { return }
        // The claim sets "paused" itself, also when it cannot be taken
        trigger.claim(reason: reason)
    }

    /// One entry point for every trigger that works with no glasses session: the tap as a media key, Siri /
    /// Action Button ("Ask Claude"), the URL scheme. Opens the glasses session, waits until it is started
    /// (about 8 s at most), attaches the glasses' speech recognition and listens – or takes a photo and asks.
    @discardableResult
    func triggerFromOutside(source: TriggerSource, photo: Bool = false) async -> TriggerOutcome {
        let began = Date()
        let name = "TRIGGER \(source.rawValue)"
        rayBanManager.logGesture("\(name) – \(photo ? "photo + question" : "listen") · app \(appStateLabel) · state \(state) · session \(rayBanManager.sessionLabel) · socket \(isConnected ? "up" : "down")")
        func ignored(_ reason: String) -> TriggerOutcome {
            rayBanManager.logGesture("\(name) ignored – \(reason)")
            return .ignored(reason)
        }
        guard !DemoMode.isActive else { return ignored("demo mode") }
        // Double trigger (tap + Siri, two taps): the first one runs, the second does nothing
        if triggerInFlight { return ignored("a trigger is already starting") }
        if speechManager.isSpeaking {
            stopAnswerFromTrigger()
            return ignored("Claude was speaking – answer stopped")
        }
        if let busy = triggerBusyReason { return ignored("busy (\(busy))") }
        if rayBanManager.phoneCallActive {
            MediaTapTrigger.shared.setPlaying(false)
            return ignored("phone call")
        }
        // No link to the PC is no reason to give up: iOS put the app to sleep and the link died with it.
        // Reconnect while the session opens; the question waits for the link (handleUserSpeech).
        guard canTalk || bridge.canReconnect else {
            notice = "Not connected – pair with the PC or set up \"No PC\""
            MediaTapTrigger.shared.setPlaying(false)
            rayBanManager.logGesture("\(name) failed – not paired with a PC and no API key")
            return .failed("not connected")
        }
        if config.connectionMode == .channel, bridge.canReconnect {
            if !isConnected { rayBanManager.logGesture("PC link is down – reconnecting while the glasses session opens") }
            Task { _ = await bridge.ensureConnected() }
        }
        // "Playing" before the session and any audio start: a background app may only start audio from there
        if config.mediaTapTrigger { MediaTapTrigger.shared.setPlaying(true) }
        // The glasses take priority when they are paired. Right after a background launch the registration
        // may not be known yet – wait a moment for it.
        if activeFrameSource != .rayBan, WearablesSupport.isConfigured {
            let deadline = Date().addingTimeInterval(2)
            while !rayBanManager.isRegistered, Date() < deadline {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            if rayBanManager.isRegistered { activeFrameSource = .rayBan }
        }
        // (A second trigger may have started while this one waited)
        if triggerInFlight { return ignored("a trigger is already starting") }
        guard activeFrameSource == .rayBan else {
            // No glasses: the iPhone microphone (only works with the app open – iOS blocks it in the background)
            rayBanManager.logGesture("\(name) – no glasses paired, iPhone microphone")
            if photo {
                await sendText(Self.gesturePhotoQuestion)
            } else {
                AudioServicesPlaySystemSound(1113)
                startListening(noSpeechTimeout: gestureListenTimeout)
            }
            return .started
        }
        timing = QuestionTiming(source: source.rawValue, tapAt: began)
        // Ready beep: get the audio path up now, before the glasses session and the recognizer start
        if config.listenBeep, !photo, usesGlassesSpeech {
            ReadyBeep.shared.prewarm(callActive: rayBanManager.phoneCallActive)
        }
        triggerInFlight = true
        let opened = await rayBanManager.openForTrigger(source: source.rawValue)
        triggerInFlight = false
        rayBanManager.logGesture("TRIGGER open \(opened.ms) ms · \(opened.ok ? "session started" : "FAILED – \(opened.reason ?? "?")") · \(source.rawValue)")
        guard opened.ok else {
            let reason = opened.reason ?? "glasses session did not start"
            errorMessage = reason
            timing = nil
            // Say it: with the glasses on, a message on the screen is silence. Goes to the glasses if they
            // still play sound, otherwise to the iPhone speaker. Now Playing goes back to "paused" when the
            // note is spoken (goIdle → audio release).
            if !speechManager.isSpeaking, state != .listening {
                timingSkipsNextAudio = true
                speak("I can't reach the glasses. Please try again.", audioPath: nil)
                speakingNote = true
            } else {
                ReadyBeep.shared.finish()
                MediaTapTrigger.shared.setPlaying(false)
            }
            return .failed(reason)
        }
        logBattery(onlyIfDue: true)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        if photo {
            speechManager.stopSpeaking()
            rayBanManager.prepareCapture() // wake the camera before the question goes out
            await sendText(Self.gesturePhotoQuestion)
        } else if usesGlassesSpeech {
            triggerBeganAt = began
            startGlassesListening(followUp: false)
        } else {
            // Glasses speech is off: the iPhone microphone through the glasses (call mode)
            AudioServicesPlaySystemSound(1113)
            startListening(noSpeechTimeout: gestureListenTimeout)
        }
        return .started
    }

    private func setupBindings() {
        // Pass mode and action changes on to the UI. The glasses are deliberately
        // NOT passed on – otherwise every video frame would recompute the whole UI.
        [modeManager.objectWillChange, phoneActions.objectWillChange, memory.objectWillChange].forEach { publisher in
            publisher.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        }

        bridge.$state
            .sink { [weak self] state in self?.bridgeStateChanged(state) }
            .store(in: &cancellables)

        bridge.$isRemote
            .sink { [weak self] remote in self?.viaTailscale = remote }
            .store(in: &cancellables)

        // Glasses paired later → use the glasses from now on
        rayBanManager.$isRegistered
            .removeDuplicates()
            .dropFirst()
            .filter { $0 }
            .sink { [weak self] _ in self?.activeFrameSource = .rayBan }
            .store(in: &cancellables)

        rayBanManager.$connectionStatus
            .sink { [weak self] status in
                guard let self, self.activeFrameSource == .rayBan else { return }
                self.frameSourceStatus = status
            }
            .store(in: &cancellables)

        // Touchpad and capture button of the glasses (like Meta AI)
        rayBanManager.onGesture = { [weak self] gesture in self?.handleGlassesGesture(gesture) }
        // Idle policy: the glasses session is only parked while nothing is going on here
        rayBanManager.isAppBusy = { [weak self] in
            guard let self else { return false }
            return self.isProcessing || self.connectingForQuestion || self.speechManager.isSpeaking || self.triggerInFlight
                || self.speechManager.listenMode == .command
                || self.state == .listening || self.state == .thinking || self.state == .speaking
        }
        // Camera off (photo answer done) → the audio and speech release gets its chance again
        rayBanManager.$isRunning
            .removeDuplicates()
            .dropFirst()
            .filter { !$0 }
            .sink { [weak self] _ in self?.scheduleGlassesAudioRelease() }
            .store(in: &cancellables)
        // Glasses on → mic open (idle); glasses off / folded → mic closed, orange dot gone
        rayBanManager.onWornChanged = { [weak self] worn in
            // Put on again: the tap is wanted again – take Now Playing back (not while music plays)
            if worn { self?.restMediaTrigger(reason: "glasses worn") }
            guard let self, !self.speechManager.isSpeaking, !self.speechManager.isListening,
                  !self.rayBanManager.isListeningOnGlasses, self.state != .disconnected else { return }
            self.goIdle()
        }
        // Glasses speech (beta): the glasses send the text – it takes the same way as a sentence from the iPhone mic
        rayBanManager.onGlassesSpeechPartial = { [weak self] text in
            guard let self, self.state == .listening else { return }
            self.currentTranscription = text
            if VisionIntent.needsImage(text, partial: true) { self.rayBanManager.prepareCapture() }
        }
        rayBanManager.onGlassesSpeechFinal = { [weak self] text in
            Task { await self?.handleUserSpeech(text) }
        }
        rayBanManager.onGlassesSpeechEnded = { [weak self] reason, recognizerRan in
            ReadyBeep.shared.finish()
            guard let self, self.state == .listening else { return }
            self.currentTranscription = ""
            self.timing = nil
            if self.glassesListenIsFollowUp || recognizerRan {
                // Nothing said (after the answer, or after a tap by mistake) – back to rest. The glasses
                // did listen, so the iPhone mic would not hear more: it stays closed.
                self.goIdle()
                return
            }
            self.rayBanManager.logGesture("Glasses speech: falling back to the iPhone mic (\(reason))")
            self.startListening(noSpeechTimeout: self.gestureListenTimeout)
        }

        cameraManager.$connectionStatus
            .sink { [weak self] status in
                guard let self, self.activeFrameSource == .iPhone else { return }
                self.frameSourceStatus = status
            }
            .store(in: &cancellables)

        speechManager.$transcribedText
            .sink { [weak self] text in
                guard let self else { return }
                self.currentTranscription = text
                // Wake the camera while the question is still being spoken ("What does it say on the …") – saves waiting time
                if self.speechManager.listenMode == .command, VisionIntent.needsImage(text, partial: true) {
                    self.activeSource.prepareCapture()
                }
            }
            .store(in: &cancellables)

        cameraManager.$lastDetectedCode
            .compactMap { $0 }
            .sink { [weak self] code in self?.handleDetectedCode(code) }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .audioInterruptionBegan)
            .sink { [weak self] _ in
                self?.speechManager.stopListening()
                self?.rayBanManager.cancelGlassesListen()
                self?.speechManager.stopSpeaking()
                if self?.isConnected == true { self?.state = .idle }
            }
            .store(in: &cancellables)

        // After a call or similar, listen for the wake word again
        NotificationCenter.default.publisher(for: .audioInterruptionEnded)
            .sink { [weak self] _ in self?.goIdle() }
            .store(in: &cancellables)
    }

    private func bridgeStateChanged(_ bridgeState: ClaudeBridge.ConnectionState) {
        isConnected = bridgeState == .connected
        switch bridgeState {
        case .connected:
            errorMessage = nil
        case .failed(let message):
            if route == .direct {
                notice = "PC unreachable – asking directly"
            } else {
                errorMessage = message
            }
            fallthrough
        case .disconnected, .connecting:
            // A PC that sends unconfirmed replies again: keep waiting, the answer comes after the reconnect
            if processingRoute == .pc, !(bridge.serverRedeliversReplies && bridge.canReconnect) { finishProcessing() }
            pendingPermission = nil
            if route == .direct {
                activateDirect()
            } else if (connectingForQuestion || state == .listening), bridge.canReconnect {
                // A question is being asked right now: the link comes back while he speaks – keep listening
            } else if state != .disconnected {
                speechManager.releaseMicrophone()
                state = .disconnected
            }
        }
    }

    private func setupBridgeCallbacks() {
        // Diagnostics go to the PC over this connection – only while it is up anyway
        DiagLog.shared.sender = { [weak self] lines in
            guard let self else { return false }
            return await self.bridge.sendDiag(lines)
        }
        bridge.onConnected = { [weak self] in
            guard let self else { return }
            DiagLog.shared.flushSoon()
            // Battery saver: no call mode just for being connected – speaking/listening switch it on when needed
            if !self.config.releaseGlassesAudio, !self.idleOff { try? AudioSessionManager.shared.configureForVoiceChat() }
            self.syncMemory() // Claude on the PC gets the memory list with the first message
            if !self.activeSource.isRunning { self.startActiveFrameSource() }
            // Reconnected in the middle of a question → do not end the listening
            if self.connectingForQuestion || self.state == .listening { return }
            self.goIdle()
        }
        bridge.onMemory = { [weak self] op, items in self?.applyMemoryFromPC(op: op, items: items) }
        bridge.onReply = { [weak self] reply in self?.handleReply(reply) }
        bridge.onEdit = { [weak self] id, text in
            guard let self, let index = self.transcript.firstIndex(where: { $0.id == id }) else { return }
            self.transcript[index].text = text
        }
        bridge.onAck = { [weak self] id in
            guard let self, let index = self.transcript.firstIndex(where: { $0.id == id }) else { return }
            self.transcript[index].delivered = true
            self.armWatchdog(replyTimeout: true)
        }
        bridge.onCaptureRequest = { [weak self] id, reason in
            Task { await self?.handleCaptureRequest(id: id, reason: reason) }
        }
        bridge.onPermissionRequest = { [weak self] request in self?.handlePermissionRequest(request) }
        bridge.onPermissionResolved = { [weak self] id in
            if self?.pendingPermission?.id == id { self?.pendingPermission = nil }
        }
        bridge.onPhoneAction = { [weak self] action in
            Task { await self?.handlePhoneAction(action) }
        }
        bridge.onServerError = { [weak self] message in
            self?.errorMessage = message
            self?.finishProcessing()
        }
    }

    private func setupSpeechCallbacks() {
        speechManager.onSpeechPause = { [weak self] text in
            Task { await self?.handleUserSpeech(text) }
        }
        speechManager.onVoiceNote = { [weak self] note in
            self?.transcript.append(TranscriptMessage(role: .system, text: "🔈 [build \(Self.buildNumber)] \(note)"))
        }
        speechManager.onWakeWord = { [weak self] in
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            self?.state = .listening
        }
        speechManager.onSpeechFinished = { [weak self] in
            guard let self, self.state == .speaking else { return }
            if self.speakingNote {
                // Only a short note ("Checking that now.", an error) – no follow-up question after it
                self.speakingNote = false
                self.goIdle()
                return
            }
            // canTalk instead of isConnected – otherwise there was never a follow-up without a PC (direct)
            if self.config.autoListen && self.canTalk {
                // Wait briefly for a follow-up, then back to rest. Always with a timeout: without the
                // wake word an open-ended follow-up would send any later talk nearby to Claude.
                if self.usesGlassesSpeech {
                    self.startGlassesListening(followUp: true)
                } else {
                    self.startListening(noSpeechTimeout: self.followUpTimeout)
                }
            } else {
                self.goIdle()
            }
        }
        // Listening ended without a command (silence, error) → back to standby
        speechManager.onListeningStopped = { [weak self] _ in
            guard let self, self.state == .listening else { return }
            self.goIdle()
        }
    }

    private func setupPhoneActions() {
        phoneActions.latestPhoto = { [weak self] in
            guard let self else { return nil }
            if let recent = self.lastPhoto, Date().timeIntervalSince(recent.date) < self.lastPhotoValidity {
                return recent.data
            }
            return await self.takePhoto()
        }
        phoneActions.onTimerFired = { [weak self] timer in
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            let text = timer.isAlarm ? "Alarm: \(timer.label)." : "Your timer \(timer.label) has finished."
            self?.transcript.append(TranscriptMessage(role: .system, text: "⏱ \(text)"))
            // Same voice as Claude's answers (bundled); the name of the timer is in the transcript and the notification
            self?.speak(timer.isAlarm ? VoiceClip.alarm : VoiceClip.timer, audioPath: nil)
        }
    }

    /// PC connected → PC; otherwise (if allowed and API key present) direct; otherwise nothing
    var route: Route {
        if config.connectionMode == .direct { return config.hasDirectKey ? .direct : .none }
        if isConnected { return .pc }
        return config.directFallback && config.hasDirectKey ? .direct : .none
    }

    /// Can a question be asked right now (PC or direct)?
    var canTalk: Bool { route != .none }

    /// Resting state without active recording: with wake word "Say Hey Claude", otherwise "Ready"
    private var restingState: SessionState {
        guard canTalk else { return .disconnected }
        return wakeWordActive ? .standby : .idle
    }

    /// Glasses speech (beta) is on and the glasses are the source: the glasses recognize the speech themselves
    private var usesGlassesSpeech: Bool {
        config.glassesSpeech && (config.glassesGestures || idleOff) && activeFrameSource == .rayBan
    }

    /// Mic held open (idle) only while the glasses are on the face and a tap should start Claude.
    /// Not with glasses speech: there the iPhone mic is not needed, so no orange dot.
    private var shouldHoldMicIdle: Bool {
        canTalk && !config.wakeWordEnabled && config.glassesGestures && config.glassesTapToTalk
            && !config.glassesSpeech && activeFrameSource == .rayBan && rayBanManager.glassesWorn
            && !idleOff // off until tap: no open microphone (call mode) while idle
    }

    /// What is running right now – tag for the battery log
    private var batteryTag: String {
        if speechManager.holdingIdle { return "mic held" }
        if idleOff { return rayBanManager.hasOpenSession ? "off until trigger (session open)" : "off until trigger" }
        if config.wakeWordEnabled && canTalk { return "wake word" }
        if usesGlassesSpeech && rayBanManager.glassesWorn { return "glasses speech" }
        return "idle"
    }

    private func startBatteryLog() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        batteryTimer?.invalidate()
        batteryTimer = Timer.scheduledTimer(withTimeInterval: batteryLogInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.logBattery() }
        }
    }

    /// One line to the gesture log and to Documents/battery_log.csv (time, glasses %, iPhone %, charging, tag).
    /// The timer only runs while iOS lets the app run, so a missed slot is caught up at the next tap or app open.
    private func logBattery(onlyIfDue: Bool = false) {
        if onlyIfDue, Date().timeIntervalSince(lastBatteryLogAt) < batteryLogInterval { return }
        lastBatteryLogAt = Date()
        // Off until tap with no session open: the log must never reach for the glasses – last pushed value only
        let glassesStale = idleOff && !rayBanManager.hasOpenSession
        let glasses = glassesStale
            ? (rayBanManager.lastKnownBatteryLevel.map { "~\($0)" } ?? "?")
            : (rayBanManager.currentBatteryLevel().map { "\($0)" } ?? "?")
        let level = UIDevice.current.batteryLevel
        let phone = level < 0 ? "?" : "\(Int((level * 100).rounded()))"
        let charging = UIDevice.current.batteryState == .charging || UIDevice.current.batteryState == .full
        let tag = batteryTag
        rayBanManager.logGesture("Battery: glasses \(glasses)%\(glassesStale ? " (last known, not asked)" : "") · iPhone \(phone)%\(charging ? " (charging)" : "") · \(tag)")
        // Full snapshot for the PC diagnostics
        let appState: String
        switch UIApplication.shared.applicationState {
        case .active: appState = "foreground"
        case .inactive: appState = "inactive"
        case .background: appState = "background"
        @unknown default: appState = "?"
        }
        let thermal = ["nominal", "fair", "serious", "critical"]
        let heat = ProcessInfo.processInfo.thermalState.rawValue
        DiagLog.shared.log("SNAPSHOT build \(Self.buildNumber) · \(rayBanManager.diagState) · \(AudioSessionManager.shared.stateSummary)"
            + " · mic held \(speechManager.holdingIdle) · mic listening \(speechManager.isListening) · speaking \(speechManager.isSpeaking)"
            + " · socket \(isConnected ? "up" : "down") · state \(state) · processing \(isProcessing)"
            + " · app \(appState) · thermal \(heat < thermal.count ? thermal[heat] : "?")"
            + " · low power \(ProcessInfo.processInfo.isLowPowerModeEnabled)")
        DiagLog.shared.flushSoon()
        guard let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let file = folder.appendingPathComponent("battery_log.csv")
        let line = "\(ISO8601DateFormatter().string(from: Date())),\(glassesStale ? "" : glasses),\(phone),\(charging ? 1 : 0),\(tag)\n"
        if let handle = try? FileHandle(forWritingTo: file) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
        } else {
            try? Data(("time,glasses_pct,iphone_pct,iphone_charging,tag\n" + line).utf8).write(to: file)
        }
    }

    /// Back to the resting state – with the wake word, the app listens for "Hey Claude" again.
    func goIdle() {
        guard !speechManager.isSpeaking else { return }
        if canTalk && wakeWordActive {
            speechManager.enterStandby()
        } else if shouldHoldMicIdle {
            // Tap-to-talk with the glasses on: keep the mic open (idle, audio dropped) so a tap
            // also works with the iPhone locked
            do {
                let wasHolding = speechManager.holdingIdle
                try speechManager.holdMicrophoneIdle()
                if !wasHolding { rayBanManager.logGesture("Mic open, idle (glasses on) – nothing is recognized or sent until a tap") }
            } catch {
                rayBanManager.logGesture("Mic hold failed: \(error.localizedDescription)")
                speechManager.releaseMicrophone()
            }
        } else {
            if speechManager.holdingIdle { rayBanManager.logGesture("Mic closed") }
            speechManager.releaseMicrophone() // without the wake word nobody needs the microphone
        }
        scheduleGlassesAudioRelease()
        if isProcessing {
            state = .thinking
        } else {
            // Paired with a PC, but no link and no direct route: show it (a tap reconnects)
            state = route == .none && config.connectionMode == .channel ? .disconnected : restingState
        }
    }

    private var audioReleaseTask: Task<Void, Never>?
    /// The release keeps trying this long, then gives up with a log line
    private let audioReleaseMaxWait: TimeInterval = 600

    /// What still needs the glasses' audio or speech right now (nil = the app is really idle)
    private var audioBusyReason: String? {
        if speechManager.isSpeaking || state == .speaking { return "speaking" }
        if speechManager.listenMode == .command || rayBanManager.isListeningOnGlasses || state == .listening { return "listening" }
        if isProcessing || state == .thinking { return "thinking" }
        if rayBanManager.isRunning { return "camera on" }
        return nil
    }

    /// Battery saver: 4 s after the last activity, end the audio session so the glasses leave Bluetooth
    /// call mode (HFP), and give the glasses' speech recognizer back. Speaking, listening and the camera
    /// switch audio on again by themselves (configureForVoiceChat).
    /// v8.2: it used to look once and give up when anything was still going on (camera still on after a
    /// photo answer → speech and call mode stayed on for 42 min). Now it tries again until the app is
    /// really idle, for at most `audioReleaseMaxWait`. Not while the mic is held or the wake word listens –
    /// those keep the audio on purpose.
    private func scheduleGlassesAudioRelease() {
        audioReleaseTask?.cancel()
        // Idle policy (park / off when idle): the idle clock of the glasses session starts with the same event
        rayBanManager.appMayBeIdle()
        // Off until tap: idle means no audio session at all – released whatever the battery saver switch says
        guard config.releaseGlassesAudio || idleOff else { return }
        audioReleaseTask = Task { @MainActor [weak self] in
            let begun = Date()
            var noted = false
            var wait: UInt64 = 4_000_000_000
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: wait)
                guard let self, !Task.isCancelled, self.config.releaseGlassesAudio || self.idleOff else { return }
                if self.speechManager.holdingIdle || self.speechManager.listenMode == .standby { return }
                wait = 2_000_000_000
                let waited = Date().timeIntervalSince(begun)
                if let busy = self.audioBusyReason {
                    if waited > self.audioReleaseMaxWait {
                        self.rayBanManager.logGesture("Glasses audio NOT released – still busy after \(Int(waited / 60)) min (\(busy))")
                        return
                    }
                    if !noted {
                        noted = true
                        self.rayBanManager.logGesture("Glasses audio release waits (\(busy)) – trying again until idle")
                    }
                    continue
                }
                // Also give the speech recognizer of the glasses back (it stayed attached after every question)
                self.rayBanManager.releaseIdleSpeech()
                guard !AudioSessionManager.shared.released else { // nothing was switched on since
                    self.restMediaTrigger(reason: "idle")
                    return
                }
                if AudioSessionManager.shared.deactivate() {
                    self.rayBanManager.logGesture("Glasses audio released (battery saver)")
                    // The voice audio is off: the tap is a media key again – take Now Playing (paused)
                    self.restMediaTrigger(reason: "answer ended")
                    return
                }
                if waited > self.audioReleaseMaxWait {
                    self.rayBanManager.logGesture("Glasses audio NOT released – iOS still refuses after \(Int(waited / 60)) min")
                    return
                }
                if !noted {
                    noted = true
                    self.rayBanManager.logGesture("Glasses audio NOT released – iOS refused (audio still running), trying again")
                }
            }
        }
    }

    // MARK: - Foreground / Background

    /// Locked or in your pocket: with pocket mode the app keeps listening through the glasses
    /// (background audio), otherwise it releases the microphone. Back in the foreground it resumes.
    func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .background:
            if !config.listenWhenLocked {
                speechManager.releaseMicrophone()
                // End the glasses session cleanly before the app is suspended – otherwise the glasses can get stuck
                rayBanManager.releaseCamera()
                if state == .standby || state == .listening { state = .idle }
            }
        case .active:
            Task {
                await phoneActions.refreshTimers()
                // Asked here, with the app open: from the glasses (background) iOS cannot show the question
                await phoneActions.requestNotificationPermissionIfNeeded()
            }
            bridge.reconnectIfDropped()
            // If the glasses were released before suspending, the gestures come back now
            if activeFrameSource == .rayBan, canTalk {
                rayBanManager.restoreGestureSession()
                if config.glassesGestures { rayBanManager.reattachGestures(reason: "app opened") }
            }
            if !speechManager.isSpeaking, !speechManager.isListening, !rayBanManager.isListeningOnGlasses,
               state != .disconnected { goIdle() }
            logBattery(onlyIfDue: true)
        default:
            break
        }
    }

    // MARK: - Connection

    func connect() async {
        errorMessage = nil
        if config.connectionMode.usesPC {
            if config.baseURL != nil, !config.channelToken.isEmpty {
                await bridge.connect()
            } else if !config.hasDirectKey {
                errorMessage = "Not paired yet – scan the QR code in the PC dashboard or set up \"No PC\" in Settings"
            }
        }
        if route == .direct { activateDirect() }
        if route == .none && config.connectionMode == .direct {
            errorMessage = DirectError.missingKey.localizedDescription
        }
    }

    /// Get going without a PC: start the camera and listen for the wake word
    private func activateDirect() {
        if !activeSource.isRunning { startActiveFrameSource() }
        if state == .disconnected || state == .idle || state == .standby { goIdle() }
    }

    func disconnect() {
        speechManager.releaseMicrophone()
        speechManager.stopSpeaking()
        cameraManager.stop()
        rayBanManager.stop()
        bridge.disconnect()
        frameSourceStatus = .disconnected
        state = .disconnected
    }

    /// Links into the app: pairing (`raybanclaude://pair?…`) or callback from the Meta AI app.
    func handleIncomingURL(_ url: URL) {
        if let pairing = PairingRequest(url: url) {
            pendingPairing = pairing
            return
        }
        // Fallback without glasses gestures: iPhone Action Button / Shortcuts / Back Tap open
        // `raybanclaude://listen` (talk) or `raybanclaude://photo` ("What do you see?")
        if url.scheme?.lowercased() == "raybanclaude", let action = url.host?.lowercased(),
           action == "listen" || action == "talk" || action == "photo" {
            rayBanManager.logGesture("URL action: \(action)")
            if idleOff {
                // Off until tap: the same way as the tap and Siri – open the glasses session first
                Task { await triggerFromOutside(source: .url, photo: action == "photo") }
                return
            }
            Task { @MainActor [weak self] in
                // Cold start: give connection and audio a moment
                try? await Task.sleep(nanoseconds: 700_000_000)
                guard let self else { return }
                guard self.canTalk else {
                    self.notice = "Not connected – pair with the PC or set up \"No PC\""
                    return
                }
                self.speechManager.stopSpeaking()
                if action == "photo" {
                    if self.activeFrameSource == .rayBan { self.rayBanManager.prepareCapture() }
                    await self.sendText(Self.gesturePhotoQuestion)
                } else {
                    AudioServicesPlaySystemSound(1113)
                    self.startListening(noSpeechTimeout: self.gestureListenTimeout)
                }
            }
            return
        }
        guard URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .contains(where: { $0.name == "metaWearablesAction" }) == true else {
            if url.host == PairingRequest.urlHost {
                errorMessage = "Invalid pairing code – generate a new one in the dashboard"
            }
            return
        }
        Task {
            do {
                _ = try await Wearables.shared.handleUrl(url)
            } catch {
                errorMessage = "Meta AI callback failed: \(error.localizedDescription)"
            }
        }
    }

    func confirmPairing() {
        guard let pairing = pendingPairing else { return }
        pendingPairing = nil
        var updated = config
        updated.gatewayHost = pairing.host
        updated.remoteHost = pairing.remote ?? ""
        updated.gatewayPort = pairing.port
        updated.channelToken = pairing.token
        updated.connectionMode = .channel
        config = updated
        notice = pairing.remote == nil
            ? "Paired with \(pairing.host)"
            : "Paired – via Wi-Fi at home, via Tailscale when away"
        Task { await connect() }
    }

    func connectGlasses() async {
        await rayBanManager.register()
    }

    // MARK: - Frame source

    private func switchFrameSource() {
        cameraManager.stop()
        rayBanManager.stop()
        frameSourceStatus = .disconnected
        speechManager.wakeWordEnabled = wakeWordActive
        if canTalk { startActiveFrameSource() }
    }

    private func startActiveFrameSource() {
        do {
            switch activeFrameSource {
            case .iPhone: try cameraManager.start()
            case .rayBan: try rayBanManager.start()
            }
        } catch {
            frameSourceStatus = .error(error.localizedDescription)
            errorMessage = error.localizedDescription
        }
    }

    private var activeSource: any FrameSource {
        switch activeFrameSource {
        case .iPhone: return cameraManager
        case .rayBan: return rayBanManager
        }
    }

    // MARK: - QR codes / barcodes

    private func handleDetectedCode(_ code: DetectedCode) {
        if modeManager.activeMode.id == VisionMode.qrScanner.id {
            Task { await sendText("I scanned a \(code.typeLabel) code: \(code.value). What is this?") }
            return
        }
        codeToast = code
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            if self?.codeToast?.timestamp == code.timestamp { self?.codeToast = nil }
        }
    }

    func sendCodeToChat(_ code: DetectedCode) {
        codeToast = nil
        Task { await sendText("I scanned a \(code.typeLabel) code: \(code.value). What is this?") }
    }

    func copyCodeToClipboard(_ code: DetectedCode) {
        UIPasteboard.general.string = code.value
        codeToast = nil
        notice = "Copied"
    }

    // MARK: - Speech

    /// Microphone button: listen immediately in standby or idle, cancel while listening
    func toggleListening() {
        if speechManager.listenMode == .command || rayBanManager.isListeningOnGlasses {
            speechManager.stopListening()
            rayBanManager.cancelGlassesListen()
            goIdle()
        } else {
            startListening()
        }
    }

    func startListening(noSpeechTimeout: TimeInterval? = nil) {
        do {
            try speechManager.startListening(mode: .command, noSpeechTimeout: noSpeechTimeout)
            state = .listening
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
            rayBanManager.logGesture("Listen failed: \(error.localizedDescription)")
            goIdle()
        }
    }

    /// Glasses speech (beta): one sentence from the glasses' own recognition. The session is resumed
    /// by the glasses manager; if no text comes, `onGlassesSpeechEnded` falls back to the iPhone mic.
    private func startGlassesListening(followUp: Bool) {
        speechManager.stopSpeaking()
        speechManager.stopListening()
        glassesListenIsFollowUp = followUp
        state = .listening
        errorMessage = nil
        beepedForListen = false
        if followUp || timing == nil || timing?.speechEndAt != nil { timing = QuestionTiming(source: followUp ? "follow-up" : "app") }
        if config.listenBeep { ReadyBeep.shared.prewarm(callActive: rayBanManager.phoneCallActive) }
        rayBanManager.listenOnGlasses(noResultTimeout: followUp ? followUpTimeout : glassesSpeechTimeout)
    }

    func interruptSpeaking() {
        speechManager.stopSpeaking()
        state = restingState
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.startListening()
        }
    }

    // MARK: - Glasses gestures

    /// Like Meta AI: double tap → listen immediately (no wake word, even in the middle of an answer),
    /// capture button → photo and "What do you see?", back → cancel.
    private func handleGlassesGesture(_ gesture: GlassesGesture) {
        guard activeFrameSource == .rayBan else {
            rayBanManager.logGesture("Ignored \(gesture): camera source is not Ray-Ban")
            return
        }
        // No link to the PC is no reason to ignore the tap: iOS puts the app to sleep in the background and
        // the link dies. Reconnect while he speaks; the question waits for the link (handleUserSpeech).
        guard canTalk || bridge.canReconnect else {
            rayBanManager.logGesture("Ignored \(gesture): not connected")
            notice = "Not connected – pair with the PC or set up \"No PC\""
            return
        }
        if config.connectionMode == .channel, bridge.canReconnect {
            if !isConnected { rayBanManager.logGesture("PC link is down – reconnecting while you speak") }
            Task { _ = await bridge.ensureConnected() }
        }
        rayBanManager.logGesture("Action: \(gesture)")
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        switch gesture {
        case .listen:
            if config.tapStopsAnswer, speechManager.isSpeaking {
                // Tap while Claude speaks = stop (like Meta AI). The next tap listens.
                rayBanManager.logGesture("Tap while speaking – answer stopped")
                speechManager.stopSpeaking()
                rayBanManager.cancelGlassesListen()
                speakingNote = false
                goIdle()
                return
            }
            // No app tone here: the glasses already beep on the tap (their own pause sound) – one
            // signal for "talk now". The app plays its tone when it has the question (handleUserSpeech).
            logBattery(onlyIfDue: true)
            timing = QuestionTiming(source: "session tap", tapAt: Date())
            if usesGlassesSpeech {
                startGlassesListening(followUp: false)
            } else {
                startListening(noSpeechTimeout: gestureListenTimeout)
            }
        case .photo:
            speechManager.stopSpeaking()
            rayBanManager.prepareCapture() // Wake the camera before the question goes out
            Task { await sendText(Self.gesturePhotoQuestion) }
        case .cancel:
            speechManager.stopSpeaking()
            speechManager.stopListening()
            rayBanManager.cancelGlassesListen()
            goIdle()
        }
    }

    // MARK: - Sending

    func sendText(_ text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        await handleUserSpeech(trimmed)
    }

    private func handleUserSpeech(_ text: String) async {
        // "Hey Meta, …" was for Meta AI, not for Claude (the glasses pause the session for it, which looks
        // like a tap): drop it – no tone, nothing sent.
        let lowered = text.lowercased()
        if ["hey meta", "hey, meta", "ok meta", "okay meta"].contains(where: { lowered.hasPrefix($0) }) {
            rayBanManager.logGesture("Heard \"Hey Meta\" – left to Meta AI, not sent to Claude")
            rayBanManager.yieldToMeta()
            currentTranscription = ""
            goIdle()
            return
        }
        // "Got it" tone: the question is in, Claude is working on it (like Meta AI). Not when the glasses'
        // own resume beep already said so (test "Meta beeps only") – one signal is enough.
        if !rayBanManager.takeResumeBeepAsGotIt() { AudioServicesPlaySystemSound(1114) }
        ReadyBeep.shared.finish()
        // Timing: the sentence is in. A question with no tap before it (wake word, typed, iPhone mic) starts here.
        if timing == nil || timing?.speechEndAt != nil { timing = QuestionTiming(source: "voice") }
        timing?.speechEndAt = Date()
        // Open approval or follow-up question? Then "yes"/"no" is the answer to it.
        if let request = pendingPermission, let allow = Self.interpretYesNo(text) {
            await answerPermission(request, allow: allow)
            goIdle()
            return
        }
        if let confirmation = phoneActions.confirmation, confirmation.options.count == 1, let yes = Self.interpretYesNo(text) {
            if yes { confirmAction(confirmation.options[0]) } else { dismissAction() }
            goIdle()
            return
        }
        // Off by default since v9: the PC answers these at once in Claude's voice (the iPhone voice sounds bad)
        if config.instantAnswers, let answer = InstantAnswer.reply(to: text, language: config.speechLanguage) {
            rayBanManager.logGesture("Instant answer (local, not sent to Claude): \(answer)")
            transcript.append(TranscriptMessage(role: .user, text: text))
            transcript.append(TranscriptMessage(role: .assistant, text: answer))
            currentTranscription = ""
            timing?.instant = true
            speak(answer, audioPath: nil)
            return
        }
        guard !isProcessing, !connectingForQuestion else {
            notice = "Claude is still answering – wait a moment"
            goIdle()
            return
        }
        // This used to be "guard isConnected" – that completely blocked the no-PC (direct) route
        var currentRoute = route
        if config.connectionMode == .channel, currentRoute != .direct, bridge.canReconnect {
            // Is the link to the PC really alive? After a sleep in the background it looks connected but is
            // dead, or it is down – then reconnect now and wait a few seconds instead of losing the question.
            connectingForQuestion = true
            currentTranscription = text
            if !speechManager.isSpeaking { state = .thinking }
            let linked = await bridge.ensureConnected(timeout: 8)
            connectingForQuestion = false
            currentRoute = route
            if !linked { rayBanManager.logGesture("PC not reachable after 8 s – question not sent") }
        }
        guard currentRoute != .none else {
            errorMessage = "Not connected – pair with the PC or set up \"No PC\""
            currentTranscription = ""
            sayProblem("I can't reach the PC. Please try again in a moment.")
            return
        }

        let id = "ios-\(UUID().uuidString.prefix(8))"
        let viaChannel = currentRoute == .pc && config.connectionMode == .channel
        transcript.append(TranscriptMessage(id: id, role: .user, text: text, delivered: !viaChannel))
        currentTranscription = ""
        isProcessing = true
        processingRoute = currentRoute
        errorMessage = nil
        if config.thinkingKeepAlive, !wakeWordActive, !shouldHoldMicIdle {
            // No mic open (glasses speech): iOS would put the app to sleep before the answer is here
            if config.releaseGlassesAudio {
                // Battery saver: plain background time (about 30 s) – no sound, the glasses stay out of
                // call mode while Claude thinks. Only if that runs out, the silent sound takes over.
                beginThinkingBackgroundTime()
            } else if !speechManager.startThinkingKeepAlive() {
                rayBanManager.logGesture("Keep-awake sound refused by iOS – a slow answer may only be spoken after the next tap")
            }
        }
        goIdle() // while Claude is thinking, the app keeps responding to "Hey Claude"
        // Like Meta AI: photo only if the question needs one – otherwise the camera stays off
        let image = VisionIntent.needsImage(text) ? await photoForQuestion() : nil

        timing?.sentAt = Date()
        if currentRoute == .direct {
            await sendDirect(text: text, image: image)
        } else if viaChannel {
            do {
                armWatchdog(replyTimeout: false)
                try await bridge.send(.init(id: id, text: text, source: activeFrameSource, mode: modeManager.activeMode, image: image))
            } catch {
                // The link died between the check and the send: once more over a fresh connection.
                // (Only when the send itself failed – nothing reached the PC, so no double question.)
                rayBanManager.logGesture("Send failed (\(error.localizedDescription)) – one retry")
                do {
                    guard await bridge.ensureConnected(timeout: 6) else { throw error }
                    armWatchdog(replyTimeout: false)
                    try await bridge.send(.init(id: id, text: text, source: activeFrameSource, mode: modeManager.activeMode, image: image))
                } catch {
                    errorMessage = error.localizedDescription
                    finishProcessing()
                    sayProblem("I could not send that to the PC. Please ask again.")
                }
            }
        } else {
            await sendViaGateway(text: text, image: image)
        }
    }

    /// Photo for a question: iPhone viewfinder → current frame; glasses → briefly turn the camera on, take a photo, turn it off again
    private func photoForQuestion() async -> Data? {
        if activeFrameSource == .iPhone, let frame = activeSource.consumeFrame() {
            lastPhoto = (frame, Date())
            return frame
        }
        let photo = await takePhoto()
        if photo == nil {
            notice = activeFrameSource == .rayBan
                ? "Glasses could not take a photo – asking without an image"
                : "No camera image – asking without an image"
        }
        return photo
    }

    /// Take a fresh photo and remember it as "the photo from just now". Glasses first – if they can't right now,
    /// the iPhone camera steps in (if the app is open).
    private func takePhoto() async -> Data? {
        var captured = await activeSource.capturePhoto()
        if captured == nil, activeFrameSource == .rayBan, let fallback = await iPhoneFallbackPhoto() {
            notice = "Glasses not ready – photo with the iPhone camera"
            captured = fallback
        }
        guard let photo = captured else { return nil }
        lastPhoto = (photo, Date())
        transcript.append(TranscriptMessage(role: .system, text: "📸 Photo sent to Claude"))
        return photo
    }

    /// Fallback photo with the iPhone camera (only when the app is in the foreground – otherwise iOS blocks the camera)
    private func iPhoneFallbackPhoto() async -> Data? {
        guard UIApplication.shared.applicationState == .active else { return nil }
        let wasRunning = cameraManager.isRunning
        if !wasRunning {
            guard (try? cameraManager.start()) != nil else { return nil }
            // Let the camera start up and expose briefly (max. 2 s)
            for _ in 0..<20 where !cameraManager.isRunning {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        let photo = await cameraManager.capturePhoto()
        if !wasRunning { cameraManager.stop() }
        return photo
    }

    /// No PC: directly to the Claude API; phone actions and photos run locally
    private func sendDirect(text: String, image: Data?) async {
        do {
            let answer = try await directClient.ask(text, image: image, mode: modeManager.activeMode, config: config,
                                                    memory: config.memoryEnabled ? memory.texts : nil) { [weak self] name, input in
                await self?.executeDirectTool(name: name, input: input)
                    ?? DirectClaudeClient.ToolOutput(text: "App not available", isError: true)
            }
            transcript.append(TranscriptMessage(role: .assistant, text: answer.text, toolCalls: answer.toolsUsed))
            finishProcessing()
            timing?.replyAt = Date()
            speak(answer.text, audioPath: nil)
        } catch {
            errorMessage = error.localizedDescription
            finishProcessing()
        }
    }

    private func executeDirectTool(name: String, input: [String: Any]) async -> DirectClaudeClient.ToolOutput {
        switch name {
        case "take_photo":
            guard let photo = await takePhoto() else {
                return DirectClaudeClient.ToolOutput(text: "No camera image available (glasses not ready or iPhone camera off)", isError: true)
            }
            return DirectClaudeClient.ToolOutput(text: "Current photo", imageJPEG: photo)
        case "phone_action":
            guard let kind = (input["action"] as? String).flatMap(PhoneAction.Kind.init(rawValue:)) else {
                return DirectClaudeClient.ToolOutput(text: "Unknown action", isError: true)
            }
            let action = PhoneAction(
                id: UUID().uuidString, kind: kind,
                durationSeconds: input["duration_seconds"] as? Int,
                time: input["time"] as? String,
                date: input["date"] as? String,
                label: input["label"] as? String,
                contact: input["contact"] as? String,
                number: input["number"] as? String,
                text: input["text"] as? String,
                destination: input["destination"] as? String
            )
            let result = await phoneActions.handle(action)
            transcript.append(TranscriptMessage(role: .system, text: (result.ok ? "📱 " : "⚠️ ") + result.message))
            return DirectClaudeClient.ToolOutput(text: result.message, isError: !result.ok)
        case "remember":
            guard config.memoryEnabled, let saved = memory.add(input["fact"] as? String ?? "") else {
                return DirectClaudeClient.ToolOutput(text: "Nothing saved (empty or memory off)", isError: true)
            }
            directClient.acknowledgeMemory(memory.texts)
            transcript.append(TranscriptMessage(role: .system, text: "🧠 Remembered: \(saved)"))
            return DirectClaudeClient.ToolOutput(text: "Remembered – \(memory.items.count) entries in memory.")
        case "forget":
            let removed = memory.forget(matching: input["fact"] as? String ?? "")
            guard !removed.isEmpty else { return DirectClaudeClient.ToolOutput(text: "Nothing is saved about that.") }
            directClient.acknowledgeMemory(memory.texts)
            transcript.append(TranscriptMessage(role: .system, text: "🧠 Forgotten: \(removed.joined(separator: ", "))"))
            return DirectClaudeClient.ToolOutput(text: "Deleted: \(removed.joined(separator: " | "))")
        default:
            return DirectClaudeClient.ToolOutput(text: "Unknown tool \(name)", isError: true)
        }
    }

    private func sendViaGateway(text: String, image: Data?) async {
        let mode = modeManager.activeMode
        // Only send the mode context when it changes (the conversation remembers it)
        var prefix = lastGatewayMode == mode.id ? "" : "[Mode \"\(mode.name)\": \(mode.systemPrompt)]\n\n"
        lastGatewayMode = mode.id
        // Memory once per conversation (the gateway remembers the history); remembering only works in the app there
        if config.memoryEnabled, !gatewayMemorySent, !memory.items.isEmpty {
            prefix = MemoryStore.promptBlock(memory.texts) + "\n" + prefix
        }
        gatewayMemorySent = true
        do {
            let response = try await bridge.chatREST(text: prefix + text, images: image.map { [$0] } ?? [])
            transcript.append(TranscriptMessage(role: .assistant, text: response.text, toolCalls: response.tool_calls.map(\.name)))
            finishProcessing()
            timing?.replyAt = Date()
            speak(response.text, audioPath: nil)
        } catch {
            errorMessage = error.localizedDescription
            finishProcessing()
        }
    }

    private func handleReply(_ reply: ClaudeBridge.Reply) {
        if reply.interim {
            // "Checking that now." – Claude is still working: say it, keep waiting for the real answer
            guard isProcessing else { return } // came too late (the answer is already here)
            transcript.append(TranscriptMessage(role: .system, text: "… \(reply.text)"))
            armWatchdog(replyTimeout: true)
            guard state != .listening, !speechManager.isSpeaking else { return }
            timingSkipsNextAudio = true
            speak(reply.text, audioPath: reply.audioPath, audioData: reply.audioData)
            speakingNote = true
            return
        }
        transcript.append(TranscriptMessage(id: reply.id, role: .assistant, text: reply.text, attachments: reply.attachments))
        timing?.replyAt = Date()
        timingSkipsNextAudio = false
        finishProcessing()
        if reply.redelivered, state == .listening {
            // An answer that could not be delivered earlier arrives while he is asking something new:
            // do not talk over his question – it is in the transcript
            notice = "An earlier answer arrived – see the transcript"
            rayBanManager.logGesture("Late answer not spoken (listening right now)")
            return
        }
        if reply.audioPath == nil && reply.audioData == nil {
            transcript.append(TranscriptMessage(role: .system, text: "🔈 [build \(Self.buildNumber)] The PC sent no voice audio – using the iPhone voice"))
        }
        speak(reply.text, audioPath: reply.audioPath, audioData: reply.audioData)
    }

    private static var buildNumber: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
    }

    private func speak(_ text: String, audioPath: String?, audioData: Data? = nil) {
        speechManager.stopListening()
        rayBanManager.cancelGlassesListen()
        rayBanManager.stopCameraForSpeech()
        ReadyBeep.shared.handOver() // the voice takes the audio session now
        audioReleaseTask?.cancel()
        state = .speaking
        speakingNote = false
        if let audioData = audioData ?? (audioPath == nil ? VoiceClip.audio(for: text) : nil) {
            speechManager.playAudioData(audioData, fallbackText: text)
        } else if let audioPath, let request = bridge.fileRequest(audioPath) {
            speechManager.playRemoteAudio(request: request, fallbackText: text)
        } else {
            if let audioPath {
                transcript.append(TranscriptMessage(role: .system, text: "🔈 Could not build the voice audio address (\(audioPath)) – using the iPhone voice"))
            }
            speechManager.speak(text)
        }
    }

    private func finishProcessing() {
        watchdog?.cancel()
        watchdog = nil
        isProcessing = false
        speechManager.stopThinkingKeepAlive()
        endThinkingBackgroundTime()
        if state == .thinking { state = restingState }
        // Error paths end here without goIdle(): the release must get its chance all the same
        scheduleGlassesAudioRelease()
    }

    private var thinkingBackgroundTask: UIBackgroundTaskIdentifier = .invalid

    private func beginThinkingBackgroundTime() {
        endThinkingBackgroundTime()
        thinkingBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "claude-thinking") { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Background time is over and Claude still thinks: now the silent sound keeps the app awake
                if self.isProcessing, self.speechManager.startThinkingKeepAlive() {
                    self.rayBanManager.logGesture("Long answer – keep-awake sound on until it arrives")
                }
                self.endThinkingBackgroundTime()
            }
        }
    }

    private func endThinkingBackgroundTime() {
        guard thinkingBackgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(thinkingBackgroundTask)
        thinkingBackgroundTask = .invalid
    }

    /// Say a problem aloud (short, local voice) – with the glasses on, a message on the screen is silence.
    /// Never while he is speaking or an answer is playing.
    private func sayProblem(_ text: String) {
        guard activeFrameSource == .rayBan, config.glassesGestures || idleOff,
              state != .listening, !speechManager.isSpeaking else {
            if state != .listening, !speechManager.isSpeaking { goIdle() }
            return
        }
        timing = nil
        timingSkipsNextAudio = true
        speak(text, audioPath: nil)
        speakingNote = true
    }

    /// The app used to get stuck on "Thinking" forever without a reply.
    private func armWatchdog(replyTimeout: Bool) {
        watchdog?.cancel()
        let delay = replyTimeout ? self.replyTimeout : ackTimeout
        watchdog = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled, let self, self.isProcessing else { return }
            self.errorMessage = replyTimeout
                ? "No reply from Claude – is Claude Code still running? Check the terminal for approvals."
                : "Message did not arrive – is Claude Code running with the channel?"
            self.finishProcessing()
            self.sayProblem(replyTimeout ? "Claude did not answer. Please ask again." : "The PC did not get that. Please ask again.")
        }
    }

    // MARK: - Photo on request (tool request_photo)

    private func handleCaptureRequest(id: String, reason: String?) async {
        notice = "📸 Claude is taking a photo" + (reason.map { ": \($0)" } ?? "")
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        let photo = await takePhoto()
        if photo == nil { notice = "Photo not possible – glasses ready?" }
        do {
            // Reply even without a photo – otherwise Claude waits in vain
            try await bridge.send(.init(id: "photo-\(UUID().uuidString.prefix(8))",
                                        text: photo == nil ? "(Photo not possible – camera not ready)" : "",
                                        source: activeFrameSource, mode: modeManager.activeMode, image: photo, inReplyTo: id))
        } catch {
            errorMessage = error.localizedDescription
        }
        scheduleGlassesAudioRelease()
    }

    // MARK: - Phone actions (tool phone_action)

    private func handlePhoneAction(_ action: PhoneAction) async {
        let result = await phoneActions.handle(action)
        transcript.append(TranscriptMessage(role: .system, text: (result.ok ? "📱 " : "⚠️ ") + result.message))
        if phoneActions.confirmation != nil {
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
        }
        do {
            try await bridge.sendActionResult(id: action.id, result: result)
        } catch {
            errorMessage = error.localizedDescription
        }
        scheduleGlassesAudioRelease()
    }

    func confirmAction(_ option: ActionConfirmation.Option) {
        transcript.append(TranscriptMessage(role: .system, text: "✅ \(option.label)"))
        phoneActions.confirm(option)
    }

    func dismissAction() {
        phoneActions.dismissConfirmation()
        transcript.append(TranscriptMessage(role: .system, text: "⛔ Cancelled"))
    }

    // MARK: - Memory

    /// Send the memory list to Claude on the PC (channel only; direct and gateway get it with the question)
    private func syncMemory() {
        gatewayMemorySent = false
        Task {
            do {
                try await bridge.sendMemory(memory.texts, enabled: config.memoryEnabled)
            } catch {
                print("[Memory] Sync with the PC failed: \(error.localizedDescription)")
            }
        }
    }

    /// Claude on the PC remembered or forgot something
    private func applyMemoryFromPC(op: String, items: [String]) {
        guard config.memoryEnabled else { return }
        switch op {
        case "add":
            items.forEach { memory.add($0, notify: false) }
            transcript.append(TranscriptMessage(role: .system, text: "🧠 Remembered: \(items.joined(separator: ", "))"))
        case "remove":
            memory.remove(texts: items, notify: false)
            transcript.append(TranscriptMessage(role: .system, text: "🧠 Forgotten: \(items.joined(separator: ", "))"))
        default:
            break
        }
    }

    // MARK: - Approvals (permission relay)

    private func handlePermissionRequest(_ request: PermissionRequest) {
        pendingPermission = request
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
        // Hands-free: read the question aloud, then answer with "yes"/"no"
        let question = "Claude wants to run \(request.toolName). \(request.description). Allow?"
        speak(question, audioPath: nil)
    }

    func answerPermission(_ request: PermissionRequest, allow: Bool) async {
        pendingPermission = nil
        do {
            try await bridge.sendPermission(requestId: request.id, allow: allow)
            transcript.append(TranscriptMessage(role: .system, text: allow ? "✅ \(request.toolName) allowed" : "⛔ \(request.toolName) denied"))
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private static let yesWords = ["ja", "jawohl", "jo", "erlauben", "erlaube", "okay", "ok", "klar", "mach", "yes", "gerne", "anrufen", "senden", "los", "yeah", "yep", "sure", "allow", "approve", "go", "call", "send", "please", "sí", "si", "dale", "claro", "listo", "permitir", "permito", "aprobar", "llamar", "enviar", "manda", "mandá", "vale", "adelante", "bueno"]
    private static let noWords = ["nein", "nö", "ne", "nicht", "ablehnen", "lehne", "stopp", "stop", "no", "abbrechen", "nope", "deny", "reject", "cancel", "never", "nop", "nunca", "cancelar", "cancela", "cancelá", "rechazar", "rechaza", "detente", "basta"]

    /// Read "yes"/"no" from a spoken answer (nil = unclear)
    static func interpretYesNo(_ text: String) -> Bool? {
        let words = text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        let saysNo = words.contains { noWords.contains($0) }
        let saysYes = words.contains { yesWords.contains($0) }
        if saysNo { return false } // when in doubt, deny
        return saysYes ? true : nil
    }

    // MARK: - History

    func resetConversation() {
        transcript.removeAll()
        bridge.resetConversation()
        directClient.reset()
        lastGatewayMode = nil
        gatewayMemorySent = false
        errorMessage = nil
    }
}
