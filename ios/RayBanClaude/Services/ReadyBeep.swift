import Foundation
import AVFoundation

/// v8.4 "Beep when listening": a short soft tone at the moment the glasses really listen.
///
/// The glasses need about 1.5 s after the tap before their speech recognition runs. Without a signal the
/// first words were lost ("Right now." instead of the whole question). The tone says: speak now.
///
/// How it plays without disturbing the recognizer on the glasses (MWDATSpeech):
/// - It never switches the glasses to call mode (HFP) and never opens a microphone.
/// - `prewarm()` runs when the listen is REQUESTED – on the trigger path that is before the glasses session
///   and the recognizer start. It switches plain playback on (no category change when the tap trigger's
///   claim left it at playback) and plays silence, so the audio stream to the glasses is already up.
/// - `play()` runs when the recognizer reports `started`: only a second player starts on the running
///   stream – nothing about the audio session changes at that moment.
/// - The silence runs until the listen is over (`finish()` / `handOver()`), so nothing changes while the
///   owner speaks either. Battery: `maxWarmSeconds` stops it in every case – it can never run on.
/// - Another app plays music and our audio is off: no tone (it would stop the music).
/// - If the voice session is on anyway (follow-up right after an answer), the tone plays on it as it is –
///   the same route the answers use, no change at all.
/// - Not during a phone call.
@MainActor
final class ReadyBeep {
    static let shared = ReadyBeep()

    var log: (String) -> Void = { DiagLog.shared.log($0) }

    private var warm: AVAudioPlayer?
    private var tone: AVAudioPlayer?
    /// This class switched plain playback on (the voice session was off) – it switches it off again
    private var ownsAudio = false
    private var endTask: Task<Void, Never>?
    /// Hard limit for the silent stream to the glasses (their battery)
    private static let maxWarmSeconds: UInt64 = 40

    private static let toneSeconds = 0.12
    private static let toneWAV = makeWAV(frequency: 880, seconds: toneSeconds, tail: 0.08, amplitude: 0.28)
    private static let silenceWAV = makeWAV(frequency: 0, seconds: 0.5, tail: 0, amplitude: 0)

    private init() {}

    /// Get the audio path ready (silence) so the tone starts without a delay. Idempotent.
    func prewarm(callActive: Bool) {
        guard warm == nil, !callActive else { return }
        if !AudioSessionManager.shared.isActive, AudioSessionManager.shared.isOtherAudioPlaying {
            log("BEEP skipped – another app plays audio")
            return
        }
        endTask?.cancel()
        endTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.maxWarmSeconds * 1_000_000_000)
            guard !Task.isCancelled, let self, self.warm != nil else { return }
            self.log("BEEP audio closed after \(Self.maxWarmSeconds) s (limit)")
            self.finish()
        }
        do {
            if !AudioSessionManager.shared.isActive {
                try AudioSessionManager.shared.beginNowPlayingClaim()
                ownsAudio = true
            }
            let player = try AVAudioPlayer(data: Self.silenceWAV)
            player.numberOfLoops = -1
            player.volume = 0
            guard player.play() else { throw BeepError.refused }
            warm = player
        } catch {
            log("BEEP prewarm failed – \(error.localizedDescription) (the tone may start late or not at all)")
            releaseAudio()
        }
    }

    /// The recognizer on the glasses reported `started`: play the tone now.
    func play(speechStartedAt: Date, callActive: Bool) {
        guard !callActive else {
            log("BEEP skipped – phone call")
            finish()
            return
        }
        if warm == nil { prewarm(callActive: false) } // not prewarmed (listen asked for elsewhere): do it now
        var played = false
        // No audio path (refused, or music plays): no tone – a lone player would switch the audio on by itself
        if warm != nil, let player = try? AVAudioPlayer(data: Self.toneWAV) {
            player.volume = 1
            played = player.play()
            tone = player
        }
        let ms = Int(Date().timeIntervalSince(speechStartedAt) * 1000)
        log("BEEP ready \(ms) ms after speech started · \(played ? "played" : "NOT played") · audio \(ownsAudio ? "playback" : "voice session")"
            + " · route \(AudioSessionManager.shared.routeSummary)")
    }

    /// The listen ended: stop the silence and switch the audio off again (if it was ours)
    func finish() {
        endTask?.cancel()
        endTask = nil
        tone?.stop()
        tone = nil
        warm?.stop()
        warm = nil
        releaseAudio()
    }

    /// An answer is about to be spoken: stop the players, but leave the audio session to the voice
    func handOver() {
        endTask?.cancel()
        endTask = nil
        tone?.stop()
        tone = nil
        warm?.stop()
        warm = nil
        ownsAudio = false
    }

    private func releaseAudio() {
        guard ownsAudio else { return }
        ownsAudio = false
        // Does nothing when the voice session was switched on in between
        AudioSessionManager.shared.endNowPlayingClaim()
    }

    private enum BeepError: LocalizedError {
        case refused
        var errorDescription: String? { "iOS refused to play" }
    }

    /// 16-bit mono WAV, 44.1 kHz: a sine tone with soft edges, then `tail` seconds of silence
    private static func makeWAV(frequency: Double, seconds: Double, tail: Double, amplitude: Double) -> Data {
        let sampleRate = 44_100.0
        let count = Int(sampleRate * seconds)
        let fade = max(1, Int(sampleRate * 0.02))
        var samples: [Int16] = []
        samples.reserveCapacity(count + Int(sampleRate * tail))
        for i in 0..<count {
            let envelope = min(1.0, Double(min(i, count - i)) / Double(fade))
            let value = sin(2 * .pi * frequency * Double(i) / sampleRate) * envelope * amplitude
            samples.append(Int16(value * Double(Int16.max)))
        }
        samples.append(contentsOf: [Int16](repeating: 0, count: Int(sampleRate * tail)))
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        let byteCount = UInt32(samples.count * 2)
        data.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36) + byteCount)
        data.append(contentsOf: Array("WAVEfmt ".utf8)); append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(UInt32(sampleRate)); append(UInt32(sampleRate) * 2); append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); append(byteCount)
        samples.forEach { append($0) }
        return data
    }
}
