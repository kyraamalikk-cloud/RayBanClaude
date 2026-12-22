import Foundation

/// How the app talks to Claude.
enum ConnectionMode: String, Codable, CaseIterable, Identifiable {
    /// Claude Code + Channel on the PC – free with the Claude subscription, all MCP tools and skills
    case channel
    /// Standalone gateway server on the PC with an Anthropic API key (pay per use)
    case gateway
    /// No PC: the iPhone calls the Claude API directly (your own API key, pay per question)
    case direct

    var id: String { rawValue }

    var label: String {
        switch self {
        case .channel: return "PC: Claude Code (free)"
        case .gateway: return "PC: Gateway (API-Key)"
        case .direct: return "No PC (API key)"
        }
    }

    var usesPC: Bool { self != .direct }
}

/// What happens to the glasses session while nobody talks to Claude (v8.2, `offUntilTrigger` v8.3).
/// A started session costs the glasses about 12 % battery per hour, so it is only held while it is used.
enum IdleConnection: String, Codable, CaseIterable, Identifiable {
    /// v8.3: no glasses session and no audio while idle. A trigger from outside (the touchpad tap that
    /// arrives as a media key, Siri, the Action Button, the mic button) opens the session for one
    /// question; it is stopped about 10 s after the answer. A paused session costs as much as a started one.
    case offUntilTrigger
    /// Pause the session about 10 s after the answer. A tap on the touchpad resumes it → listen.
    case park
    /// Like `park`, and stop the session fully after some minutes. Putting the glasses on (or opening the app) arms it again.
    case offWhenIdle
    /// Keep a started session all the time (behaviour up to v8.1)
    case alwaysOn

    var id: String { rawValue }

    var label: String {
        switch self {
        case .offUntilTrigger: return "Off until tap (best battery)"
        case .park: return "Park (tap wakes it)"
        case .offWhenIdle: return "Off when idle"
        case .alwaysOn: return "Always on"
        }
    }
}

struct ClaudeConfig: Codable, Equatable {
    var gatewayHost: String = ""
    /// PC address for when you are away (Tailscale) – the app tries it when the home Wi-Fi is not available
    var remoteHost: String = ""
    var gatewayPort: Int = ClaudeConfig.defaultPort
    var connectionMode: ConnectionMode = .channel
    var videoFrameInterval: TimeInterval = 1.0
    var videoJPEGQuality: Double = 0.85
    var speechPauseThreshold: TimeInterval = 1.75
    var elevenLabsVoiceId: String = "XB0fDUnXU5powFXDhCwa" // Charlotte (multilingual)
    /// Language for speech recognition and voice, e.g. "de-DE"
    var speechLanguage: String = ClaudeConfig.defaultLanguage
    /// Automatically listen again after Claude's reply (hands-free with the glasses)
    var autoListen: Bool = true
    /// Wake word "Hey Claude" / "Claudi" – the app waits hands-free for you
    var wakeWordEnabled: Bool = true
    /// No PC: model for the direct Claude API
    var directModel: String = DirectClaudeClient.defaultModel
    /// PC unreachable → automatically ask directly (only with an API key)
    var directFallback: Bool = true
    /// Web search in direct mode (weather, opening hours …; costs extra per search)
    var webSearchEnabled: Bool = true
    /// Memory: Claude remembers what you tell it about yourself (stored only on this iPhone)
    var memoryEnabled: Bool = true
    /// Pocket mode: listen for "Hey Claude" even when the iPhone is locked (like Meta AI)
    var listenWhenLocked: Bool = true
    /// Don't auto-lock the display while the app is open (uses more battery)
    var keepScreenOn: Bool = false
    /// Glasses gestures: double tap = listen, capture button = "What do you see?" (keeps the session open).
    /// Off by default – experimental until tested on real glasses.
    var glassesGestures: Bool = false
    /// A single touchpad tap pauses the glasses session (system gesture). With this on, the app
    /// resumes the session at once and treats the tap as "listen" – works even if Meta delivers no input events.
    var glassesTapToTalk: Bool = true
    /// Test switch: keep the glasses camera stream running while gestures are on. Meta's own sample
    /// only attaches inputs to a session with a running camera. Costs battery, capture LED stays on.
    var glassesKeepCamera: Bool = false
    /// Beta: speech recognition on the glasses themselves (MWDATSpeech). After a tap the glasses send the
    /// text – the iPhone mic stays closed (no orange dot). Falls back to the iPhone mic if it fails.
    var glassesSpeech: Bool = true
    /// Double tap and capture button (MWDATInputs). Off = tap-only: the inputs are never attached,
    /// so nothing has to be re-attached after every tap.
    var glassesButtons: Bool = false
    /// Test: only Meta's own sounds. After a tap the session stays paused while the glasses listen and is
    /// resumed when the sentence is in – pause beep = "talk", resume beep = "got it". If the glasses do not
    /// recognize speech while paused, the app notices at the first tap and resumes at once as before.
    var glassesPausedListen: Bool = false
    /// A tap while Claude speaks only stops the answer (the next tap listens)
    var tapStopsAnswer: Bool = true
    /// While Claude thinks, the app plays silence so that iOS does not put it to sleep (locked iPhone,
    /// no mic open) before the answer arrives
    var thinkingKeepAlive: Bool = true
    /// Battery saver: switch the glasses out of Bluetooth call mode (HFP) when nothing is said or played.
    /// Before (15 Dec) the app held call mode from the first connect on – like a 3-hour phone call for the glasses.
    var releaseGlassesAudio: Bool = true
    /// Close the glasses session 30 s after they are taken off; open it again when they are put on
    var closeSessionWhenNotWorn: Bool = true
    /// Glasses session while idle: off until a trigger (default since v8.3), park, off after some minutes, or always on
    var idleConnection: IdleConnection = .offUntilTrigger
    /// `offWhenIdle`: stop the session after this many minutes without activity
    var idleOffMinutes: Int = 3
    /// Double tap on the touchpad (MWDATInputs `.select`) = listen. Attaches the touchpad inputs only –
    /// the capture button stays with Meta AI.
    var glassesDoubleTap: Bool = true
    /// Restart the glasses' speech recognizer once when it stays silent for about 50 s (Meta known issue)
    var speechWatchdog: Bool = true
    /// "What time is it", "what's the date", "can you hear me" are answered on the iPhone with the iPhone voice.
    /// Off since v9: the PC answers them in about 0.2 s in Claude's voice.
    var instantAnswers: Bool = false
    /// v8.3 "Tap = Claude (media key)": with no glasses session the touchpad tap is a play/pause media key.
    /// The app holds "Now Playing" (paused, silent), so iOS hands the tap to it and Claude starts.
    var mediaTapTrigger: Bool = true
    /// v8.3: double tap (next track media key) = photo and "What do you see?"
    var mediaNextPhoto: Bool = true
    /// v8.3: "Ask Claude" for Siri, the Action Button and Shortcuts (App Intent, runs in the background)
    var siriTrigger: Bool = true
    /// v8.3: ignore a play key within 4 s after the glasses were put on or the audio route changed
    /// (the glasses and car radios send "play" by themselves then)
    var ignoreAutoPlayAfterDon: Bool = true
    /// v8.4 "Beep when listening": a short soft tone when the glasses really listen (about 1.5 s after the
    /// tap) – speak after it, otherwise the first words are lost
    var listenBeep: Bool = true

    // Secrets are stored in the Keychain, not in UserDefaults
    var channelToken: String = ""
    var elevenLabsAPIKey: String = ""
    var anthropicAPIKey: String = ""

    /// Direct mode usable? (API key present)
    var hasDirectKey: Bool { anthropicAPIKey.hasPrefix("sk-ant-") && anthropicAPIKey.count >= 20 }

    static let defaultPort = 18790
    static let supportedLanguages: [(code: String, name: String)] = [
        ("de-DE", "Deutsch"), ("de-AT", "Deutsch (Österreich)"), ("de-CH", "Deutsch (Schweiz)"),
        ("en-US", "English (US)"), ("en-GB", "English (UK)"), ("fr-FR", "French"),
        ("es-MX", "Spanish (Mexico)"), ("es-US", "Spanish (US)"), ("es-ES", "Spanish (Spain)"),("it-IT", "Italian"), ("tr-TR", "Turkish"), ("pl-PL", "Polish"),
    ]

    static var defaultLanguage: String {
        let preferred = Locale.preferredLanguages.first ?? "en-US"
        return supportedLanguages.first { preferred.hasPrefix($0.code) }?.code
            ?? supportedLanguages.first { preferred.hasPrefix(String($0.code.prefix(2))) }?.code
            ?? "en-US"
    }

    private enum CodingKeys: String, CodingKey {
        case gatewayHost, remoteHost, gatewayPort, connectionMode, videoFrameInterval, videoJPEGQuality
        case speechPauseThreshold, elevenLabsVoiceId, speechLanguage, autoListen, wakeWordEnabled
        case directModel, directFallback, webSearchEnabled, memoryEnabled, listenWhenLocked, keepScreenOn
        case glassesGestures, glassesTapToTalk, glassesKeepCamera, glassesSpeech, glassesButtons, glassesPausedListen
        case tapStopsAnswer, thinkingKeepAlive, releaseGlassesAudio, closeSessionWhenNotWorn
        case idleConnection, idleOffMinutes, glassesDoubleTap, speechWatchdog
        /// New name in v9, so that the old saved "on" does not bring the iPhone voice back
        case instantAnswers = "instantAnswersOnPhone"
        case mediaTapTrigger, mediaNextPhoto, siriTrigger, ignoreAutoPlayAfterDon, listenBeep
    }

    var isConfigured: Bool { baseURL != nil && !channelToken.isEmpty }

    // MARK: - URLs (never force-unwrapped – invalid input must not crash)

    private func url(scheme: String, path: String) -> URL? {
        let host = gatewayHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, (1...65535).contains(gatewayPort) else { return nil }
        var comps = URLComponents()
        comps.scheme = scheme
        comps.host = host
        comps.port = gatewayPort
        comps.path = path
        return comps.url
    }

    var baseURL: URL? { url(scheme: "http", path: "") }
    var wsURL: URL? { url(scheme: "ws", path: "/ws") }
    var chatURL: URL? { url(scheme: "http", path: "/chat") }
    var healthURL: URL? { url(scheme: "http", path: "/health") }
    var uploadURL: URL? { url(scheme: "http", path: "/upload") }
    /// Endpoint that requires a valid token – used to test pairing
    var authCheckURL: URL? {
        url(scheme: "http", path: connectionMode == .channel ? "/api/status" : "/health/details")
    }

    func fileURL(_ path: String) -> URL? {
        guard path.hasPrefix("/files/") else { return nil }
        return url(scheme: "http", path: path)
    }

    /// The same settings, but with a different PC address (Wi-Fi or Tailscale)
    func using(host: String) -> ClaudeConfig {
        guard !host.isEmpty else { return self }
        var copy = self
        copy.gatewayHost = host
        return copy
    }

    /// Is a second address (Tailscale) stored for when you are away?
    var hasRemoteHost: Bool {
        let remote = remoteHost.trimmingCharacters(in: .whitespacesAndNewlines)
        return !remote.isEmpty && remote != gatewayHost.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Saving / Loading

    private static let storageKey = "RayBanClaudeConfig"

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
        KeychainStore.set(channelToken, for: .channelToken)
        KeychainStore.set(elevenLabsAPIKey, for: .elevenLabsAPIKey)
        KeychainStore.set(anthropicAPIKey, for: .anthropicAPIKey)
    }

    static func load() -> ClaudeConfig {
        var config = UserDefaults.standard.data(forKey: storageKey)
            .flatMap { try? JSONDecoder().decode(ClaudeConfig.self, from: $0) } ?? ClaudeConfig()
        config.channelToken = KeychainStore.get(.channelToken)
        config.elevenLabsAPIKey = KeychainStore.get(.elevenLabsAPIKey)
        config.anthropicAPIKey = KeychainStore.get(.anthropicAPIKey)
        // Once (16 Dec): the buttons never sent an event, and attached inputs may take the capture button
        // away from Meta AI – switch them off unless an event was ever seen. The camera test mode goes off too.
        let migrated = "rb.migrated.v81b"
        if !UserDefaults.standard.bool(forKey: migrated) {
            UserDefaults.standard.set(true, forKey: migrated)
            if !UserDefaults.standard.bool(forKey: "rb.inputEventSeen") { config.glassesButtons = false }
            config.glassesKeepCamera = false
            config.save()
        }
        // Once (v8.3): "Park" was the v8.2 default and saves nothing (a paused session costs the glasses
        // as much as a started one) – move it to the new default. A later choice of "Park" is kept.
        let migrated83 = "rb.migrated.v83"
        if !UserDefaults.standard.bool(forKey: migrated83) {
            UserDefaults.standard.set(true, forKey: migrated83)
            if config.idleConnection == .park {
                config.idleConnection = .offUntilTrigger
                config.save()
            }
        }
        return config
    }
}

extension ClaudeConfig {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = ClaudeConfig()
        gatewayHost = try c.decodeIfPresent(String.self, forKey: .gatewayHost) ?? defaults.gatewayHost
        remoteHost = try c.decodeIfPresent(String.self, forKey: .remoteHost) ?? defaults.remoteHost
        gatewayPort = try c.decodeIfPresent(Int.self, forKey: .gatewayPort) ?? defaults.gatewayPort
        connectionMode = try c.decodeIfPresent(ConnectionMode.self, forKey: .connectionMode) ?? defaults.connectionMode
        videoFrameInterval = try c.decodeIfPresent(TimeInterval.self, forKey: .videoFrameInterval) ?? defaults.videoFrameInterval
        videoJPEGQuality = try c.decodeIfPresent(Double.self, forKey: .videoJPEGQuality) ?? defaults.videoJPEGQuality
        speechPauseThreshold = try c.decodeIfPresent(TimeInterval.self, forKey: .speechPauseThreshold) ?? defaults.speechPauseThreshold
        elevenLabsVoiceId = try c.decodeIfPresent(String.self, forKey: .elevenLabsVoiceId) ?? defaults.elevenLabsVoiceId
        speechLanguage = try c.decodeIfPresent(String.self, forKey: .speechLanguage) ?? defaults.speechLanguage
        autoListen = try c.decodeIfPresent(Bool.self, forKey: .autoListen) ?? defaults.autoListen
        wakeWordEnabled = try c.decodeIfPresent(Bool.self, forKey: .wakeWordEnabled) ?? defaults.wakeWordEnabled
        directModel = try c.decodeIfPresent(String.self, forKey: .directModel) ?? defaults.directModel
        directFallback = try c.decodeIfPresent(Bool.self, forKey: .directFallback) ?? defaults.directFallback
        webSearchEnabled = try c.decodeIfPresent(Bool.self, forKey: .webSearchEnabled) ?? defaults.webSearchEnabled
        memoryEnabled = try c.decodeIfPresent(Bool.self, forKey: .memoryEnabled) ?? defaults.memoryEnabled
        listenWhenLocked = try c.decodeIfPresent(Bool.self, forKey: .listenWhenLocked) ?? defaults.listenWhenLocked
        keepScreenOn = try c.decodeIfPresent(Bool.self, forKey: .keepScreenOn) ?? defaults.keepScreenOn
        glassesGestures = try c.decodeIfPresent(Bool.self, forKey: .glassesGestures) ?? defaults.glassesGestures
        glassesTapToTalk = try c.decodeIfPresent(Bool.self, forKey: .glassesTapToTalk) ?? defaults.glassesTapToTalk
        glassesKeepCamera = try c.decodeIfPresent(Bool.self, forKey: .glassesKeepCamera) ?? defaults.glassesKeepCamera
        glassesSpeech = try c.decodeIfPresent(Bool.self, forKey: .glassesSpeech) ?? defaults.glassesSpeech
        glassesButtons = try c.decodeIfPresent(Bool.self, forKey: .glassesButtons) ?? defaults.glassesButtons
        glassesPausedListen = try c.decodeIfPresent(Bool.self, forKey: .glassesPausedListen) ?? defaults.glassesPausedListen
        tapStopsAnswer = try c.decodeIfPresent(Bool.self, forKey: .tapStopsAnswer) ?? defaults.tapStopsAnswer
        thinkingKeepAlive = try c.decodeIfPresent(Bool.self, forKey: .thinkingKeepAlive) ?? defaults.thinkingKeepAlive
        releaseGlassesAudio = try c.decodeIfPresent(Bool.self, forKey: .releaseGlassesAudio) ?? defaults.releaseGlassesAudio
        closeSessionWhenNotWorn = try c.decodeIfPresent(Bool.self, forKey: .closeSessionWhenNotWorn) ?? defaults.closeSessionWhenNotWorn
        // `try?`: an unknown value (from a newer build) must not throw away the whole configuration
        idleConnection = (try? c.decodeIfPresent(IdleConnection.self, forKey: .idleConnection)) ?? defaults.idleConnection
        let minutes = try c.decodeIfPresent(Int.self, forKey: .idleOffMinutes) ?? defaults.idleOffMinutes
        idleOffMinutes = min(max(minutes, 1), 30)
        glassesDoubleTap = try c.decodeIfPresent(Bool.self, forKey: .glassesDoubleTap) ?? defaults.glassesDoubleTap
        speechWatchdog = try c.decodeIfPresent(Bool.self, forKey: .speechWatchdog) ?? defaults.speechWatchdog
        instantAnswers = try c.decodeIfPresent(Bool.self, forKey: .instantAnswers) ?? defaults.instantAnswers
        mediaTapTrigger = try c.decodeIfPresent(Bool.self, forKey: .mediaTapTrigger) ?? defaults.mediaTapTrigger
        mediaNextPhoto = try c.decodeIfPresent(Bool.self, forKey: .mediaNextPhoto) ?? defaults.mediaNextPhoto
        siriTrigger = try c.decodeIfPresent(Bool.self, forKey: .siriTrigger) ?? defaults.siriTrigger
        ignoreAutoPlayAfterDon = try c.decodeIfPresent(Bool.self, forKey: .ignoreAutoPlayAfterDon) ?? defaults.ignoreAutoPlayAfterDon
        listenBeep = try c.decodeIfPresent(Bool.self, forKey: .listenBeep) ?? defaults.listenBeep
    }
}
