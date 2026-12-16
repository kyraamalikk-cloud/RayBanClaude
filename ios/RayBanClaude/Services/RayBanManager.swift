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
    func reattachGestures(reason: String) {
        logGesture("Reattach: \(reason)")
        inputsBlocked = false
        inputsRetries = 0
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
            logGesture("Buttons (double-tap/capture): \(buttonInputsEnabled ? "on" : "off – tap-only, inputs are not attached")")
            if buttonInputsEnabled {
                if gesturesEnabled, let session = deviceSession, session.state == .started, inputs == nil {
                    scheduleInputsAttach(to: session, waitForDevice: false)
                }
            } else {
                inputsAttachTask?.cancel()
                inputsAttachTask = nil
                detachInputs(from: deviceSession)
                gestureHint = nil
            }
        }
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
    private let callObserver = CXCallObserver()
    private var phoneCallActive: Bool { callObserver.calls.contains { !$0.hasEnded } }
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

    /// For photos only: according to Meta, `hvc1` also delivers with the iPhone locked (background) – `raw` only in the foreground.
    /// Medium resolution spares Bluetooth and battery; the photos themselves still arrive at 1440×1080.
    private let streamConfig = StreamConfiguration(videoCodec: .hvc1, resolution: .medium, frameRate: 15)
    /// As in Meta's BirdSpotter example: touchpad and both buttons. The capture button alone
    /// reported “active” there but delivered nothing. “Back” belongs to the app – otherwise it ends the session.
    private let inputsConfig = InputsConfiguration(sources: [.captouch, .captureButton, .actionButton], consumeBack: true)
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
    private var keepsSession: Bool { gesturesEnabled && deviceSession != nil }

    /// Status without a running camera
    private var restingStatus: FrameSourceStatus { sessionPaused ? .error(Self.pausedMessage) : .standby }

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
                connectionStatus = .error(Self.pausedMessage)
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
                self.logGesture("Session error: \(error) – \(error.localizedDescription)")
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
        observeDevice(session.device)
        logGesture("Session started (state \(session.state))")
        logEnvironment(session)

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
        // Opening the app always brings the session back, also if it was closed for "not worn"
        parkTask?.cancel()
        parkTask = nil
        parkedNotWorn = false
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
    }

    // MARK: - Persistent session for gestures

    /// Set up the session for gestures if none is running (idempotent)
    private func ensureGestureSession(resetRetries: Bool = false) {
        if resetRetries { sessionFailures = 0 }
        guard isArmed, !isSuspended, !parkedNotWorn, gesturesEnabled, deviceSession == nil, sessionTask == nil, startTask == nil else { return }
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
        switch state {
        case .paused:
            guard !sessionPaused else { return }
            sessionPaused = true
            connectionStatus = .error(Self.pausedMessage)
            // Beta capabilities don't survive a pause (Meta known issue) – drop them now, re-add on resume
            logGesture("Session paused (\(contextLabel))")
            detachInputs(from: session)
            detachSpeech(from: session)
            handleDevicePause(of: session)
        case .started:
            guard sessionPaused else { return }
            sessionPaused = false
            resumeTask?.cancel()
            resumeTask = nil
            connectionStatus = isRunning ? .connected : .standby
            logGesture("Session resumed")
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
        guard !phoneCallActive else {
            // Never listen in on a call and never fight the glasses over it – a tap after the call works again
            logGesture("Pause during a phone call – not taken as a tap, no resume")
            return
        }
        let now = Date()
        let worn = !(lastDonState?.hasSuffix("doffed") ?? false)
        let settled = now.timeIntervalSince(sessionStartedAt) > 3 && now.timeIntervalSince(lastDonChangeAt) > 3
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
        idleStopTask?.cancel()
        idleStopTask = nil
        startTask?.cancel()
        startTask = nil
        let status: FrameSourceStatus = isArmed
            ? (connectionStatus.isReady || connectionStatus == .connecting ? .standby : connectionStatus)
            : .disconnected
        teardown(status: status)
        scheduleSessionRetry()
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

    // MARK: - Gestures (MWDATInputs, experimental)

    /// Attach inputs (again) – after a short pause, when the glasses are really there and no photo
    /// is being transferred. Attached too early, they fail silently once (`deviceDisconnected`).
    private func scheduleInputsAttach(to session: DeviceSession, waitForDevice: Bool) {
        // Tap-only mode: no inputs at all
        guard gesturesEnabled, buttonInputsEnabled, !inputsBlocked, inputsAttachTask == nil else { return }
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
            guard self.isArmed, self.gesturesEnabled, self.buttonInputsEnabled, self.deviceSession === session, session.state == .started else { return }
            self.detachInputs(from: session)
            self.attachInputs(to: session)
        }
    }

    private func attachInputs(to session: DeviceSession) {
        guard inputs == nil, buttonInputsEnabled else { return }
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
            gestureHint = "Glasses gestures are not responding – switch the glasses off and on"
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
            inputsBlocked = true
            gesturesActive = false
            gestureHint = "Gestures not enabled – is developer mode on in the Meta AI app?"
        case .capabilityUnavailable:
            inputsBlocked = true
            gesturesActive = false
            gestureHint = "These glasses offer no gestures to apps"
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
            lastTapTalkAt = Date() // a pause that follows the same tap must not start listening twice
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
        let sessionLabel = deviceSession.map { "\($0.state)" } ?? "none"
        logGesture("Glasses speech: requested (session \(sessionLabel))")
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
            ensureGestureSession(resetRetries: true)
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
                    logGesture("Glasses speech: already listening")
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
        if started {
            speechStarted = true
            if isListeningOnGlasses {
                speechRan = true
                logGesture("Glasses speech: started – speak now")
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
        guard attachID == speechAttachID, isListeningOnGlasses else { return }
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
                    reattachGestures(reason: "glasses put on")
                }
            }
        }
        // Temples open again or glasses reconnected → rebuild the gesture session
        let returned = (state.hingeState == .open && hingesOpen == false)
            || (state.linkState == .connected && !hasActiveDevice)
        // Keep the last known level: a later state without a level must not wipe it
        let level: Int? = state.batteryLevel
        if let level, level >= 0 { batteryLevel = level }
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
        case .dwaUnavailable, .dwaOutOfStuRange: return "Glasses software reports a problem – open the Meta AI app and update the glasses."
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
