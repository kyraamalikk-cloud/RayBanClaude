import Foundation
import AVFoundation
import MediaPlayer
import UIKit

/// v8.3 "Tap = Claude (media key)".
///
/// With no glasses session open, a tap on the touchpad of the Ray-Ban Meta is a plain Bluetooth media key
/// (play/pause; double tap = next track). iOS hands media keys to the "Now Playing" app. So this class makes
/// the app the Now Playing app – in the PAUSED state, with no sound and no audio session held:
///
///   claim: one short silent clip on a non-mixable playback session → Now Playing info with rate 0 and
///   `playbackState = .paused` → audio session off again.
///
/// The next tap then arrives here as "play" (also when iOS had the app suspended) and starts Claude. The
/// glasses are not involved while idle: nothing is streamed, nothing is asked, no session is open.
///
/// Rules (the owner's music comes first):
/// - While another app plays audio, the claim is NOT taken – the tap keeps controlling the music.
/// - After music played, the tap belongs to that player until this app claims again (after an answer, when
///   the app is opened, when the glasses connect or are put on).
/// - The claim is only taken while no glasses session is open (the flow controller sees to that): Meta
///   advises against changing the audio session under an open session.
/// - Every command is logged with what was done and why (`TRIGGER media …`).
///
/// The re-claim rules follow straff2002/OpenGlasses (MediaTriggerService: look at the claim again after every
/// action, once the audio has settled; stand down for the user's playback; cooldown between claims) – but with a
/// paused claim instead of a silent loop, because a running loop keeps an audio stream to the glasses open.
@MainActor
final class MediaTapTrigger {
    static let shared = MediaTapTrigger()

    enum Command: String {
        case play, toggle, pause, next
    }

    // MARK: Switches (set from the settings)

    /// "Tap = Claude (media key)"
    var isEnabled = false {
        didSet {
            guard isEnabled != oldValue else { return }
            if isEnabled {
                registerHandlers()
            } else {
                release(reason: "switched off")
            }
        }
    }
    /// Double tap (next track) = photo + "What do you see?"
    var nextIsPhoto = true {
        didSet { if nextIsPhoto != oldValue, isEnabled { updateNextCommand() } }
    }
    /// Ignore a play within `autoPlayQuiet` after a route change or after the glasses were put on
    var ignoreAutoPlay = true

    // MARK: Hooks (set by the flow controller)

    /// Start Claude (listen). The trigger has already set "playing".
    var onStart: ((Command) -> Void)?
    /// Photo + question (next track)
    var onPhoto: (() -> Void)?
    /// Claude is speaking right now
    var isSpeaking: () -> Bool = { false }
    /// Stop the answer that is being spoken
    var onStopAnswer: (() -> Void)?
    /// Why a new start is not possible right now ("listening", "thinking", "starting") – nil = idle
    var busyReason: () -> String? = { nil }
    /// A phone call is going on
    var callActive: () -> Bool = { false }
    /// When the glasses were last put on or taken off
    var lastWearChange: () -> Date = { .distantPast }
    /// The claim may be taken now (right idle mode, glasses are the source, nothing going on)
    var mayClaim: () -> Bool = { false }
    var log: (String) -> Void = { DiagLog.shared.log($0) }

    // MARK: State

    private var targets: [(MPRemoteCommand, Any)] = []
    private var player: AVAudioPlayer?
    private var claimTask: Task<Void, Never>?
    private var claimID = 0
    /// The app showed "playing" for a question (set when a command was accepted)
    private(set) var showsPlaying = false
    private(set) var lastClaimAt: Date = .distantPast
    private(set) var lastClaimResult = "never"
    private var lastCommandAt: Date = .distantPast
    private var accepted: [Date] = []
    private var observers: [NSObjectProtocol] = []

    private let debounce: TimeInterval = 0.8
    private let autoPlayQuiet: TimeInterval = 4
    private let maxPerMinute = 6
    /// Not more than one claim in this time (route changes come in bursts)
    private let claimCooldown: TimeInterval = 3
    /// Wait this long before a claim: the audio world settles, an interrupted music player resumes first
    private let claimDelay: TimeInterval = 1.5
    private let clipSeconds = 0.5

    private init() {}

    /// For Settings: "claimed 14:02" / "not claimed (other audio is playing)"
    var summary: String {
        guard isEnabled else { return "off" }
        return lastClaimResult
    }

    // MARK: - Handlers

    /// Register the media key handlers. Done at app start (also at a background launch – iOS delivers the
    /// command that woke the app to these handlers).
    private func registerHandlers() {
        guard targets.isEmpty else { return }
        let center = MPRemoteCommandCenter.shared()
        func register(_ command: MPRemoteCommand, as mapped: Command) {
            command.isEnabled = true
            let target = command.addTarget { [weak self] _ in
                // Answer iOS at once; the work happens on the main actor right after
                Task { @MainActor [weak self] in self?.handle(mapped) }
                return .success
            }
            targets.append((command, target))
        }
        register(center.playCommand, as: .play)
        register(center.togglePlayPauseCommand, as: .toggle)
        register(center.pauseCommand, as: .pause)
        register(center.nextTrackCommand, as: .next)
        updateNextCommand()
        // Keys this app has no use for stay off, so the lock screen shows no dead buttons
        [center.previousTrackCommand, center.skipForwardCommand, center.skipBackwardCommand,
         center.seekForwardCommand, center.seekBackwardCommand, center.changePlaybackPositionCommand].forEach { $0.isEnabled = false }
        let notes = NotificationCenter.default
        observers.append(notes.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.claim(reason: "app active") }
        })
        observers.append(notes.addObserver(forName: .audioOutputDeviceChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, AudioSessionManager.shared.outputKind == .glasses else { return }
                self.claim(reason: "glasses connected")
            }
        })
        log("TRIGGER media handlers registered (play, toggle, pause, next\(nextIsPhoto ? " = photo" : " off"))")
    }

    private func updateNextCommand() {
        MPRemoteCommandCenter.shared().nextTrackCommand.isEnabled = nextIsPhoto
    }

    /// Drop the handlers and the Now Playing entry (the switch was turned off)
    func release(reason: String) {
        cancelClaim()
        for (command, target) in targets { command.removeTarget(target) }
        targets = []
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        showsPlaying = false
        lastClaimResult = "released (\(reason))"
        log("TRIGGER media released – \(reason)")
    }

    // MARK: - Commands

    private var appStateLabel: String {
        switch UIApplication.shared.applicationState {
        case .active: return "foreground"
        case .inactive: return "inactive"
        case .background: return "background"
        @unknown default: return "?"
        }
    }

    private func handle(_ command: Command) {
        let now = Date()
        let head = "TRIGGER media \(command.rawValue) · app \(appStateLabel)"
        func ignored(_ reason: String) { log("\(head) · ignored \(reason)") }
        guard isEnabled else { return ignored("switch off") }
        let sinceLast = now.timeIntervalSince(lastCommandAt)
        lastCommandAt = now
        guard sinceLast >= debounce else { return ignored(String(format: "debounce (%.2f s after the last command)", sinceLast)) }

        // 1. Claude is speaking: any of the three keys stops the answer (pause is what the key means then)
        if isSpeaking() {
            if command == .next { return ignored("speaking (next does nothing while Claude speaks)") }
            log("\(head) · accepted stop answer")
            onStopAnswer?()
            return
        }
        // 2. Nothing is playing here: a pause has nothing to stop. Never start Claude on a pause – the
        //    glasses send one by themselves when they are taken off.
        if command == .pause {
            setPlaying(false)
            return ignored("pause while idle (nothing to stop)")
        }
        if command == .next, !nextIsPhoto { return ignored("next = photo is switched off") }
        // 3. Guards
        if callActive() { return ignored("phone call") }
        if AudioSessionManager.shared.isOtherAudioPlaying {
            // Should not happen (iOS gives the key to the app that plays) – never take the tap from music
            return ignored("other audio is playing (tap belongs to the music)")
        }
        if ignoreAutoPlay {
            let sinceRoute = now.timeIntervalSince(AudioSessionManager.shared.lastRouteChangeAt)
            if sinceRoute < autoPlayQuiet { return ignored(String(format: "auto-play guard (%.1f s after a route change)", sinceRoute)) }
            let sinceWear = now.timeIntervalSince(lastWearChange())
            if sinceWear < autoPlayQuiet { return ignored(String(format: "auto-play guard (%.1f s after put-on/take-off)", sinceWear)) }
        }
        if AudioSessionManager.shared.outputKind == .otherDevice {
            // Car radio, other headphones: their play key is not a tap on the glasses
            return ignored("sound goes to another device, not the glasses (\(AudioSessionManager.shared.routeSummary))")
        }
        accepted.removeAll { now.timeIntervalSince($0) > 60 }
        guard accepted.count < maxPerMinute else { return ignored("rate limit (\(accepted.count) in the last minute)") }
        if let busy = busyReason() { return ignored("busy (\(busy))") }

        // 4. Accepted. "Playing" BEFORE the session and the audio start: iOS lets a background app start
        //    audio only from the Now Playing "playing" state (Apple DTS, forum thread 850343). The state
        //    change is asynchronous, so the work starts in a new task, a moment later.
        accepted.append(now)
        cancelClaim()
        setPlaying(true)
        log("\(head) · accepted \(command == .next ? "photo + question" : "start Claude")")
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 60_000_000)
            guard let self else { return }
            if command == .next { self.onPhoto?() } else { self.onStart?(command) }
        }
    }

    // MARK: - Now Playing state

    private func nowPlayingInfo(playing: Bool) -> [String: Any] {
        [
            MPMediaItemPropertyTitle: playing ? "Claude is listening" : "Tap the glasses to ask Claude",
            MPMediaItemPropertyArtist: "RayBan Claude",
            MPNowPlayingInfoPropertyIsLiveStream: true,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0,
        ]
    }

    /// Show "playing" (a question runs) or "paused" (idle – the next tap is a play). Only the Now Playing
    /// state: this does not start or stop any audio.
    func setPlaying(_ playing: Bool) {
        guard isEnabled, !targets.isEmpty else { return }
        showsPlaying = playing
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo(playing: playing)
        MPNowPlayingInfoCenter.default().playbackState = playing ? .playing : .paused
    }

    // MARK: - Claim

    private func cancelClaim() {
        guard claimTask != nil || player != nil else { return }
        claimID += 1
        claimTask?.cancel()
        claimTask = nil
        player?.stop()
        player = nil
    }

    /// Take "Now Playing" in the paused state. Safe to call often: it waits `claimDelay` first (a player
    /// this app interrupted for an answer gets the time to resume – then the tap stays with the music),
    /// and does nothing while a question runs, while other audio plays, or right after the last claim.
    func claim(reason: String) {
        guard isEnabled else { return }
        guard claimTask == nil else { return } // one is on its way
        claimID += 1
        let id = claimID
        claimTask = Task { @MainActor [weak self, claimDelay] in
            try? await Task.sleep(nanoseconds: UInt64(claimDelay * 1_000_000_000))
            guard !Task.isCancelled, let self, self.claimID == id else { return }
            self.claimTask = nil
            self.performClaim(reason: reason)
        }
    }

    private func performClaim(reason: String) {
        guard isEnabled else { return }
        if isSpeaking() || busyReason() != nil || AudioSessionManager.shared.isActive {
            // A question runs: the claim is taken again when it is over. The state stays as it is.
            return
        }
        /// At rest and no claim: the entry must at least say "paused", never "playing"
        func skipped(_ why: String, quiet: Bool = false) {
            if showsPlaying { setPlaying(false) }
            guard !quiet else { return }
            let result = "not claimed (\(why))"
            if result != lastClaimResult { log("TRIGGER media claim skipped (\(reason)) – \(why)") }
            lastClaimResult = result
        }
        guard mayClaim() else { return skipped("not in \"Off until tap\" with the glasses", quiet: true) }
        if callActive() { return skipped("phone call") }
        if AudioSessionManager.shared.isOtherAudioPlaying {
            // The owner's music: never interrupt it, and leave the tap with it
            return skipped("other audio is playing – the tap stays with the music")
        }
        guard Date().timeIntervalSince(lastClaimAt) >= claimCooldown else { return skipped("claimed a moment ago", quiet: true) }
        claimID += 1
        let id = claimID
        lastClaimAt = Date()
        do {
            try AudioSessionManager.shared.beginNowPlayingClaim()
            let clip = try AVAudioPlayer(data: Self.silentWAV(seconds: clipSeconds))
            clip.volume = 0
            guard clip.play() else { throw ClaimError.playRefused }
            player = clip
        } catch {
            player = nil
            AudioSessionManager.shared.endNowPlayingClaim()
            // Still show the paused entry: if this app was the last to play (an answer) or the tap just
            // came here, iOS keeps it as the Now Playing app and the next tap arrives all the same
            setPlaying(false)
            lastClaimResult = "claim failed \(Self.clock.string(from: Date()))"
            log("TRIGGER media claim failed (\(reason)) · app \(appStateLabel) – \(error.localizedDescription). Paused entry set anyway")
            return
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo(playing: true)
        MPNowPlayingInfoCenter.default().playbackState = .playing
        claimTask = Task { @MainActor [weak self, clipSeconds] in
            try? await Task.sleep(nanoseconds: UInt64((clipSeconds + 0.1) * 1_000_000_000))
            guard !Task.isCancelled, let self, self.claimID == id else { return }
            self.claimTask = nil
            self.player?.stop()
            self.player = nil
            // Paused: the next play/pause key from the glasses arrives here as "play"
            self.setPlaying(false)
            let off = AudioSessionManager.shared.endNowPlayingClaim()
            self.lastClaimResult = "claimed \(Self.clock.string(from: Date()))"
            self.log("TRIGGER media claimed (\(reason)) · app \(self.appStateLabel) · paused · audio \(off ? "off" : "STILL ON") · route \(AudioSessionManager.shared.routeSummary)")
        }
    }

    private enum ClaimError: LocalizedError {
        case playRefused
        var errorDescription: String? { "iOS refused to play the silent clip" }
    }

    private static let clock: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f
    }()

    /// Silence as a complete WAV file (16-bit mono, 8 kHz) – no audio asset needed
    private static func silentWAV(seconds: Double) -> Data {
        let sampleRate: UInt32 = 8000
        let byteCount = UInt32(Double(sampleRate) * seconds) * 2
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36) + byteCount)
        data.append(contentsOf: Array("WAVEfmt ".utf8)); append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(sampleRate); append(sampleRate * 2); append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); append(byteCount)
        data.append(Data(count: Int(byteCount)))
        return data
    }
}
