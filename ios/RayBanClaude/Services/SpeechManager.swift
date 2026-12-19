import Foundation
import Speech
import AVFoundation

// MARK: - ElevenLabs voices (optional, paid)

struct ElevenLabsVoice: Identifiable, Hashable {
    let id: String
    let name: String
    let description: String

    /// With the eleven_flash_v2_5 model, all voices also speak German.
    static let allVoices: [ElevenLabsVoice] = [
        ElevenLabsVoice(id: "XB0fDUnXU5powFXDhCwa", name: "Charlotte", description: "Warm, female"),
        ElevenLabsVoice(id: "21m00Tcm4TlvDq8ikWAM", name: "Rachel", description: "Calm, female"),
        ElevenLabsVoice(id: "EXAVITQu4vr4xnSDxMaL", name: "Sarah", description: "Soft, female"),
        ElevenLabsVoice(id: "MF3mGyEYCl7XYWbV9V6O", name: "Elli", description: "Young, female"),
        ElevenLabsVoice(id: "29vD33N1CtxCmqQRPOHJ", name: "Drew", description: "Balanced, male"),
        ElevenLabsVoice(id: "2EiwWnXFnvU5JabPnv8n", name: "Clyde", description: "Deep, male"),
        ElevenLabsVoice(id: "TxGEqnHWrfWFTfGW9XjX", name: "Josh", description: "Young, male"),
        ElevenLabsVoice(id: "pNInz6obpgDQGcFmaJgB", name: "Adam", description: "Clear, male"),
    ]

    static func voice(for id: String) -> ElevenLabsVoice {
        allVoices.first { $0.id == id } ?? allVoices[0]
    }
}

/// Direct ElevenLabs call from the iPhone (gateway mode only; in channel mode the PC generates the audio)
struct ElevenLabsTTSClient {
    let apiKey: String

    func synthesize(text: String, voiceId: String) async throws -> Data {
        guard let url = URL(string: "https://api.elevenlabs.io/v1/text-to-speech/\(voiceId)/stream") else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("audio/mpeg", forHTTPHeaderField: "Accept")
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        request.timeoutInterval = 15
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "text": String(text.prefix(2500)),
            "model_id": "eleven_flash_v2_5",
            "voice_settings": ["stability": 0.5, "similarity_boost": 0.75],
        ])
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            // Provider error text only goes to the log, not the UI
            print("[Speech] ElevenLabs error: \(String(data: data, encoding: .utf8) ?? "-")")
            throw URLError(.badServerResponse)
        }
        return data
    }
}

// MARK: - MP3 playback

@MainActor
final class AudioDataPlayer: NSObject, AVAudioPlayerDelegate {
    static let shared = AudioDataPlayer()
    private var player: AVAudioPlayer?
    private var completion: (() -> Void)?

    /// Plays in the existing voice chat session – no switching to `.playback`
    /// (that broke the Bluetooth route on the glasses).
    /// - Parameter onFailure: the audio could not be started (e.g. iOS refused the audio session in the
    ///   background). Without it, `completion` is called as if the audio had been played.
    func play(data: Data, onFailure: ((String) -> Void)? = nil, completion: @escaping () -> Void) {
        stop()
        do {
            try AudioSessionManager.shared.configureForVoiceChat()
            let player = try AVAudioPlayer(data: data)
            player.delegate = self
            self.player = player
            self.completion = completion
            if !player.play() {
                // Started nothing – say so instead of ending silently
                self.completion = nil
                self.player = nil
                if let onFailure { onFailure("player did not start") } else { completion() }
            }
        } catch {
            print("[Audio] Playback failed: \(error)")
            if let onFailure { onFailure(error.localizedDescription) } else { completion() }
        }
    }

    /// Nothing is being played right now
    var isIdle: Bool { player == nil }

    /// Cancels without triggering the completion callback (otherwise listening would start twice).
    func stop() {
        completion = nil
        player?.stop()
        player = nil
    }

    private func finish() {
        let done = completion
        completion = nil
        player = nil
        done?()
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.finish() }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor in self.finish() }
    }
}

// MARK: - Speech input and output

/// Listening mode: standby (waits for “Hey Claude”/“Claudi”) or command (records the sentence).
enum ListenMode: Equatable {
    case standby
    case command
}

@MainActor
final class SpeechManager: NSObject, ObservableObject {
    @Published private(set) var transcribedText: String = ""
    @Published private(set) var listenMode: ListenMode?
    @Published private(set) var isSpeaking: Bool = false

    var isListening: Bool { listenMode != nil }

    /// Recognized command after a speech pause
    var onSpeechPause: ((String) -> Void)?
    /// Wake word recognized – the command is now being recorded
    var onWakeWord: (() -> Void)?
    /// Speech output finished naturally (not on cancellation)
    var onSpeechFinished: (() -> Void)?
    /// The voice audio of an answer really started to play (v8.4, for the timing line)
    var onAudioStarted: (() -> Void)?

    /// Called right after `AudioDataPlayer.play`: it starts at once or reports a failure
    private func noteAudioStarted() {
        if isSpeaking, !AudioDataPlayer.shared.isIdle { onAudioStarted?() }
    }
    /// Short diagnostic note when the PC's voice audio could not be used (shown in the transcript)
    var onVoiceNote: ((String) -> Void)?
    /// Command listening ended without a command (error, timeout, nothing said)
    var onListeningStopped: ((String?) -> Void)?

    /// Wake word active? Then it returns to standby after every command.
    var wakeWordEnabled = false

    private var speechRecognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    /// Recording runs continuously (also with the iPhone locked) – only the recognition switches.
    /// It used to be stopped after every sentence; in the background iOS then won't let it restart.
    private let audioEngine = AVAudioEngine()
    private let sink = RecognitionSink()
    private var tapInstalled = false
    /// Mic held open while idle (glasses worn, no wake word): audio is dropped, nothing is recognized
    private(set) var holdingIdle = false
    private var languageCode: String = ClaudeConfig.defaultLanguage

    private var elevenLabsClient: ElevenLabsTTSClient?
    private var elevenLabsVoiceId: String = ElevenLabsVoice.allVoices[0].id
    private let appleSynthesizer = AVSpeechSynthesizer()
    /// Every answer gets a number – a slower, older audio must not talk over a newer one
    private var speakGeneration = 0

    private var silenceTimer: Timer?
    private var noSpeechTimer: Timer?
    private var standbyRefreshTimer: Timer?
    private var pauseThreshold: TimeInterval = 1.5
    /// Shorter pause when the text already looks like a finished sentence (3+ words, ends with ? . !)
    private let finishedPauseThreshold: TimeInterval = 0.6
    /// The mic still hears a voice although no new text arrived: wait at most this much longer
    private let maxVoiceExtension: TimeInterval = 0.8
    /// When the text last changed (for the limit above)
    private var lastTranscriptAt = Date()
    private var pauseHandled = false
    /// Command came via the wake word → only the part after it counts
    private var viaWakeWord = false
    /// Every recognition session gets a number – callbacks from old sessions are ignored
    private var generation = 0
    private var standbyRetries = 0

    /// Restart standby regularly: recognition via Apple's servers is limited to about a minute;
    /// on-device the limit doesn't apply – then less often (otherwise the text grows endlessly, and in the
    /// background every restart is more likely to fail)
    private let standbyRefreshInterval: TimeInterval = 50
    private let onDeviceStandbyRefreshInterval: TimeInterval = 240
    /// How long to wait for the command after the wake word
    private let wakeCommandTimeout: TimeInterval = 7

    override init() {
        super.init()
        appleSynthesizer.delegate = self
        setLanguage(languageCode)
        // Glasses connected/disconnected, phone call, etc.: the input format changes, the recording must be set up again
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: audioEngine, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.engineConfigurationChanged() }
        }
    }

    // MARK: Settings

    /// Language for recognition and voice (used to be fixed to English – German was not understood).
    func setLanguage(_ code: String) {
        languageCode = code
        speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: code))
    }

    func configureElevenLabs(apiKey: String, voiceId: String) {
        elevenLabsClient = apiKey.isEmpty ? nil : ElevenLabsTTSClient(apiKey: apiKey)
        elevenLabsVoiceId = voiceId
    }

    func setPauseThreshold(_ threshold: TimeInterval) {
        pauseThreshold = threshold
    }

    func requestAuthorization() async -> Bool {
        let speech = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        let mic = await AVAudioApplication.requestRecordPermission()
        return speech == .authorized && mic
    }

    // MARK: Listening (Apple speech recognition, on-device when possible)

    /// Waits for the wake word. Without the wake word setting, it just stops.
    func enterStandby() {
        guard wakeWordEnabled, !isSpeaking else {
            stopListening()
            return
        }
        do {
            try startListening(mode: .standby)
        } catch {
            scheduleStandbyRestart()
        }
    }

    /// - Parameter noSpeechTimeout: If no word comes within this time, listening ends (e.g. after an answer).
    func startListening(mode: ListenMode = .command, noSpeechTimeout: TimeInterval? = nil) throws {
        if isSpeaking { stopSpeaking() }
        stopListening()

        guard let recognizer = speechRecognizer, recognizer.isAvailable else {
            throw SpeechError.recognizerUnavailable(languageCode)
        }
        try ensureEngineRunning()

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.contextualStrings = WakeWord.contextualStrings
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true // Privacy: speech does not leave the iPhone
        }
        recognitionRequest = request
        sink.set(request)

        generation += 1
        let session = generation
        pauseHandled = false
        viaWakeWord = false
        transcribedText = ""
        listenMode = mode

        if mode == .standby {
            let interval = request.requiresOnDeviceRecognition ? onDeviceStandbyRefreshInterval : standbyRefreshInterval
            standbyRefreshTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.generation == session, self.listenMode == .standby else { return }
                    self.enterStandby()
                }
            }
        } else if let noSpeechTimeout {
            startNoSpeechTimer(noSpeechTimeout, session: session)
        }

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let failed = error != nil
            Task { @MainActor [weak self] in
                guard let self, self.generation == session, self.listenMode != nil else { return }
                if let text { self.handleTranscript(text, isFinal: isFinal) }
                if failed && !self.pauseHandled { self.handleRecognitionEnd() }
            }
        }
    }

    func stopListening() {
        generation += 1 // discard in-flight callbacks
        silenceTimer?.invalidate()
        silenceTimer = nil
        noSpeechTimer?.invalidate()
        noSpeechTimer = nil
        standbyRefreshTimer?.invalidate()
        standbyRefreshTimer = nil
        sink.set(nil) // recording continues but no longer goes to any recognition
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        listenMode = nil
        transcribedText = ""
    }

    // MARK: Recording (runs continuously while listening)

    /// Start recording if it isn't running yet – with the format of the active route
    /// (iPhone 48 kHz, glasses/HFP 8–16 kHz).
    private func ensureEngineRunning() throws {
        try AudioSessionManager.shared.configureForVoiceChat()
        if !tapInstalled {
            let inputNode = audioEngine.inputNode
            let format = inputNode.outputFormat(forBus: 0)
            guard format.channelCount > 0, format.sampleRate > 0 else {
                throw SpeechError.inputNotReady
            }
            // 2048 frames (about 0.13 s on the glasses' 16 kHz) – fine enough to measure the silence after a sentence
            inputNode.installTap(onBus: 0, bufferSize: 2048, format: format) { [sink] buffer, _ in
                sink.append(buffer)
            }
            tapInstalled = true
        }
        if !audioEngine.isRunning {
            audioEngine.prepare()
            try audioEngine.start()
        }
    }

    /// Keep the microphone open without any recognition, so a tap can start listening even with
    /// the iPhone locked (iOS does not let a background app switch the mic on, only keep it on).
    /// The audio goes to no recognition request: every buffer is dropped at once – nothing is
    /// recorded, stored or sent.
    func holdMicrophoneIdle() throws {
        stopListening()
        try ensureEngineRunning()
        holdingIdle = true
    }

    /// Release the microphone completely (no wake word, app disconnected) – the orange dot disappears too
    func releaseMicrophone() {
        holdingIdle = false
        stopListening()
        if audioEngine.isRunning { audioEngine.stop() }
        if tapInstalled {
            audioEngine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
    }

    /// Route or format changed – set up recording again and continue where we left off
    private func engineConfigurationChanged() {
        let mode = listenMode
        if tapInstalled {
            audioEngine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if audioEngine.isRunning { audioEngine.stop() }
        switch mode {
        case .standby: enterStandby()
        case .command: handleRecognitionEnd()
        case nil:
            // Holding the mic idle: open it again on the new route (a moment later, when the route is ready)
            guard holdingIdle else { break }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, self.holdingIdle, self.listenMode == nil else { return }
                try? self.ensureEngineRunning()
            }
        }
    }

    private func handleTranscript(_ text: String, isFinal: Bool) {
        switch listenMode {
        case .standby:
            standbyRetries = 0
            // Nothing is shown in standby – only listening for the wake word
            guard let command = WakeWord.command(in: text) else { return }
            listenMode = .command
            viaWakeWord = true
            standbyRefreshTimer?.invalidate()
            standbyRefreshTimer = nil
            Chime.shared.play()
            onWakeWord?()
            transcribedText = command
            if command.isEmpty {
                startNoSpeechTimer(wakeCommandTimeout, session: generation)
            } else {
                lastTranscriptAt = Date()
                resetSilenceTimer()
            }
        case .command:
            noSpeechTimer?.invalidate()
            noSpeechTimer = nil
            transcribedText = viaWakeWord ? (WakeWord.command(in: text) ?? text) : text
            guard !transcribedText.isEmpty else { return }
            lastTranscriptAt = Date()
            resetSilenceTimer()
            if isFinal { handlePause() }
        case nil:
            break
        }
    }

    /// Recognition ended (error, silence, Apple's time limit)
    private func handleRecognitionEnd() {
        if listenMode == .standby {
            scheduleStandbyRestart()
            return
        }
        let heard = transcribedText
        stopListening()
        onListeningStopped?(heard.isEmpty ? nil : heard)
    }

    /// Restart standby with a growing pause if recognition fails repeatedly
    private func scheduleStandbyRestart() {
        stopListening()
        standbyRetries += 1
        let delay = min(0.3 * Double(standbyRetries), 5.0)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.listenMode == nil, !self.isSpeaking, self.wakeWordEnabled else { return }
            self.enterStandby()
        }
    }

    private func startNoSpeechTimer(_ timeout: TimeInterval, session: Int) {
        noSpeechTimer?.invalidate()
        noSpeechTimer = Timer.scheduledTimer(withTimeInterval: timeout, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.generation == session, self.transcribedText.isEmpty else { return }
                self.stopListening()
                self.onListeningStopped?(nil)
            }
        }
    }

    /// End of speech: the pause from the slider – or about 0.6 s when the text looks finished. The
    /// loudness of the mic (measured in the recording tap) counts too: the pause runs from the last
    /// voiced buffer, not from the last text (the text lags behind the voice), and while a voice is
    /// still heard the sentence is not cut off.
    private func resetSilenceTimer() {
        // Always the slider value: a "finished-looking" sentence (Apple adds a full stop early) cut people off while thinking
        let threshold = pauseThreshold
        let activity = sink.voiceActivity()
        // Only trust the loudness once it has reacted to this voice; otherwise count from the text as before
        let wait = activity.heardVoice ? max(0.25, threshold - activity.sinceVoice) : threshold
        scheduleSilenceCheck(after: wait, threshold: threshold)
    }

    private func scheduleSilenceCheck(after delay: TimeInterval, threshold: TimeInterval) {
        silenceTimer?.invalidate()
        let session = generation
        silenceTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.generation == session else { return }
                let activity = self.sink.voiceActivity()
                let remaining = threshold - activity.sinceVoice
                let overdue = Date().timeIntervalSince(self.lastTranscriptAt) > threshold + self.maxVoiceExtension
                if activity.heardVoice, remaining > 0.05, !overdue {
                    // Still talking (the text is late) – look again when the pause would be over
                    self.scheduleSilenceCheck(after: remaining, threshold: threshold)
                } else {
                    self.handlePause()
                }
            }
        }
    }

    /// Words a sentence does not end on – after one of these the speaker is most likely not done
    private static let openEndWords: Set<String> = [
        "and", "or", "but", "the", "a", "an", "to", "of", "in", "on", "at", "for", "with", "from", "is", "are", "my", "your", "that", "this", "because", "so", "if",
        "und", "oder", "aber", "der", "die", "das", "ein", "eine", "zu", "von", "mit", "für", "weil", "dass", "wenn",
        "y", "o", "pero", "el", "la", "los", "las", "un", "una", "de", "en", "con", "para", "porque", "que", "si",
    ]

    /// "What is the weather in Agra?" → finished. "What is the" or "Call" → not yet.
    static func looksFinished(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last, "?.!".contains(last) else { return false }
        let words = trimmed.lowercased()
            .components(separatedBy: CharacterSet.letters.union(.decimalDigits).inverted)
            .filter { !$0.isEmpty }
        guard words.count >= 3, let lastWord = words.last else { return false }
        return !openEndWords.contains(lastWord)
    }

    /// Pause or final result – passed on only ONCE per utterance (used to be doubled at times).
    private func handlePause() {
        guard !pauseHandled, listenMode == .command else { return }
        let text = transcribedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        pauseHandled = true
        stopListening()
        onSpeechPause?(text)
    }

    // MARK: Speaking

    /// Local speech output: ElevenLabs (if key set), otherwise the free iPhone voice.
    func speak(_ text: String) {
        stopSpeaking()
        isSpeaking = true
        speakGeneration += 1
        let generation = speakGeneration
        if let client = elevenLabsClient {
            Task {
                do {
                    let audio = try await client.synthesize(text: text, voiceId: elevenLabsVoiceId)
                    // A newer answer started in the meantime → this one stays silent
                    guard isSpeaking, speakGeneration == generation else { return }
                    AudioDataPlayer.shared.play(data: audio, onFailure: { [weak self] reason in
                        self?.audioFailed(reason, fallbackText: text, generation: generation)
                    }, completion: { [weak self] in self?.finishSpeaking() })
                    noteAudioStarted()
                } catch {
                    guard isSpeaking, speakGeneration == generation else { return }
                    speakWithApple(text)
                }
            }
        } else {
            speakWithApple(text)
        }
    }

    /// Play voice audio (MP3) that arrived inside the PC's reply.
    /// - Parameter fallbackText: spoken with the iPhone voice if the audio cannot be played
    func playAudioData(_ data: Data, fallbackText: String? = nil) {
        stopSpeaking()
        isSpeaking = true
        speakGeneration += 1
        let generation = speakGeneration
        AudioDataPlayer.shared.play(data: data, onFailure: { [weak self] reason in
            self?.audioFailed(reason, fallbackText: fallbackText, generation: generation)
        }, completion: { [weak self] in self?.finishSpeaking() })
        noteAudioStarted()
    }

    /// The voice audio could not be started: note it (visible in the transcript) and try the iPhone voice
    private func audioFailed(_ reason: String, fallbackText: String?, generation: Int) {
        guard isSpeaking, speakGeneration == generation else { return }
        onVoiceNote?("Voice audio could not be played (\(reason)) – using the iPhone voice")
        if let fallbackText, !fallbackText.isEmpty {
            speakWithApple(fallbackText)
        } else {
            finishSpeaking()
        }
    }

    // MARK: Keep-alive while Claude is thinking

    /// iOS suspends an app in the background within seconds unless it plays or records audio. With the
    /// iPhone locked and no mic open (glasses speech), a slow answer would then arrive at a sleeping app
    /// and never be spoken. So while Claude is thinking, the app plays silence – only for those seconds.
    private var keepAlivePlayer: AVAudioPlayer?

    /// - Returns: false if iOS refused the audio (then the answer may only be spoken after the next tap)
    @discardableResult
    func startThinkingKeepAlive() -> Bool {
        if keepAlivePlayer?.isPlaying == true { return true }
        do {
            try AudioSessionManager.shared.configureForVoiceChat()
            let player = try AVAudioPlayer(data: Self.silenceWAV)
            player.numberOfLoops = -1
            player.volume = 0
            guard player.play() else { return false }
            keepAlivePlayer = player
            return true
        } catch {
            print("[Audio] Keep-alive not possible: \(error)")
            return false
        }
    }

    func stopThinkingKeepAlive() {
        keepAlivePlayer?.stop()
        keepAlivePlayer = nil
    }

    /// One second of silence (16-bit mono, 8 kHz)
    private static let silenceWAV: Data = {
        let sampleRate: UInt32 = 8000
        let byteCount = sampleRate * 2
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36) + byteCount)
        data.append(contentsOf: Array("WAVEfmt ".utf8)); append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(sampleRate); append(sampleRate * 2); append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); append(byteCount)
        data.append(Data(count: Int(byteCount)))
        return data
    }()

    /// Play audio generated by the PC (channel mode, with token header).
    func playRemoteAudio(request: URLRequest, fallbackText: String) {
        stopSpeaking()
        isSpeaking = true
        speakGeneration += 1
        let generation = speakGeneration
        Task {
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
                guard isSpeaking, speakGeneration == generation else { return }
                AudioDataPlayer.shared.play(data: data, onFailure: { [weak self] reason in
                    self?.audioFailed(reason, fallbackText: fallbackText, generation: generation)
                }, completion: { [weak self] in self?.finishSpeaking() })
                noteAudioStarted()
            } catch {
                print("[Speech] Audio from the PC could not be played (\(error.localizedDescription)) – iPhone voice")
                guard isSpeaking, speakGeneration == generation else { return }
                onVoiceNote?("Voice audio from the PC failed (\(error.localizedDescription)) – using the iPhone voice")
                speakWithApple(fallbackText)
            }
        }
    }

    func stopSpeaking() {
        AudioDataPlayer.shared.stop()
        if appleSynthesizer.isSpeaking { appleSynthesizer.stopSpeaking(at: .immediate) }
        isSpeaking = false
    }

    private func finishSpeaking() {
        guard isSpeaking else { return }
        isSpeaking = false
        onSpeechFinished?()
    }

    private func speakWithApple(_ text: String) {
        try? AudioSessionManager.shared.configureForVoiceChat()
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = Self.bestVoice(for: languageCode)
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        appleSynthesizer.speak(utterance)
        // If iOS never starts the voice (no audio in the background), "Speaking" must not stay forever
        let generation = speakGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self, self.isSpeaking, self.speakGeneration == generation, !self.appleSynthesizer.isSpeaking,
                  AudioDataPlayer.shared.isIdle else { return }
            self.finishSpeaking()
        }
    }

    /// Best installed voice for the language (Premium > Enhanced > Standard)
    private static func bestVoice(for code: String) -> AVSpeechSynthesisVoice? {
        let voices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language == code }
        return voices.first { $0.quality == .premium }
            ?? voices.first { $0.quality == .enhanced }
            ?? AVSpeechSynthesisVoice(language: code)
    }
}

extension SpeechManager: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        Task { @MainActor in self.onAudioStarted?() }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.finishSpeaking() }
    }
}

/// Passes the audio buffers of the continuous recording on to the currently active recognition.
/// Called from the audio thread – hence a lock instead of the main actor.
///
/// While a recognition runs it also measures the loudness (RMS) of every buffer, so the end of a
/// sentence is found from real silence. Idle (no request) nothing is measured – buffers are dropped at once.
final class RecognitionSink: @unchecked Sendable {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    /// Uptime of the last buffer with a voice in it
    private var lastVoiceAt: TimeInterval = 0
    /// Slowly following background level – a voice is clearly above it
    private var noiseFloor: Float = 0.002
    /// The loudness has reacted to a voice in this recognition (only then it is trusted)
    private var heardVoice = false

    /// Below this level nothing counts as a voice, however quiet the room
    private static let minVoiceRMS: Float = 0.01
    private static let voiceOverNoise: Float = 3

    func set(_ request: SFSpeechAudioBufferRecognitionRequest?) {
        lock.lock()
        self.request = request
        heardVoice = false
        lastVoiceAt = ProcessInfo.processInfo.systemUptime
        lock.unlock()
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let current = request
        lock.unlock()
        guard let current else { return }
        current.append(buffer)
        let level = Self.rms(buffer)
        lock.lock()
        if level > max(Self.minVoiceRMS, noiseFloor * Self.voiceOverNoise) {
            lastVoiceAt = ProcessInfo.processInfo.systemUptime
            heardVoice = true
            // Constant loud surroundings (street, car) must not count as a voice forever
            noiseFloor = noiseFloor * 0.99 + level * 0.01
        } else {
            noiseFloor = noiseFloor * 0.9 + level * 0.1
        }
        lock.unlock()
    }

    /// Seconds since the last voiced buffer, and whether a voice was measured at all in this recognition
    func voiceActivity() -> (sinceVoice: TimeInterval, heardVoice: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (max(0, ProcessInfo.processInfo.systemUptime - lastVoiceAt), heardVoice)
    }

    /// Loudness of the first channel, 0…1 (every second sample is enough)
    private static func rms(_ buffer: AVAudioPCMBuffer) -> Float {
        let frames = Int(buffer.frameLength)
        guard frames > 1 else { return 0 }
        var sum: Float = 0
        var count: Float = 0
        if let channels = buffer.floatChannelData {
            let samples = channels[0]
            for i in stride(from: 0, to: frames, by: 2) {
                sum += samples[i] * samples[i]
                count += 1
            }
        } else if let channels = buffer.int16ChannelData {
            let samples = channels[0]
            for i in stride(from: 0, to: frames, by: 2) {
                let value = Float(samples[i]) / 32768
                sum += value * value
                count += 1
            }
        } else {
            return 0
        }
        return (sum / count).squareRoot()
    }
}

enum SpeechError: LocalizedError {
    case recognizerUnavailable(String)
    case inputNotReady

    var errorDescription: String? {
        switch self {
        case .recognizerUnavailable(let code):
            return "Speech recognition for \(code) is not available – check the language in Settings"
        case .inputNotReady:
            return "Microphone not ready yet – please tap again"
        }
    }
}
