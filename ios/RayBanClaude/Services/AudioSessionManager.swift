import Foundation
import AVFoundation

/// Manages the audio session for speaking and listening.
///
/// Important for Ray-Ban Meta Gen 2: the session is configured only ONCE as
/// `.playAndRecord` + Bluetooth HFP and is not switched constantly afterwards –
/// Meta advises against reconfiguring the AVAudioSession while a glasses session
/// is open (otherwise it results in “Device unavailable”).
final class AudioSessionManager {
    static let shared = AudioSessionManager()

    private let options: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .allowBluetoothHFP, .allowBluetoothA2DP]

    /// Battery saver ended the session (glasses out of Bluetooth call mode) – nothing may switch it on
    /// again by itself (route change, end of a phone call); only speaking, listening or the camera do.
    private(set) var released = false

    private init() {
        setupNotifications()
    }

    /// Voice chat with Bluetooth microphone (glasses). Idempotent: changes nothing if already suitable.
    func configureForVoiceChat(caller: String = #function, file: String = #fileID) throws {
        let session = AVAudioSession.sharedInstance()
        let wasOn = switchedOn && !released
        let alreadyConfigured = session.category == .playAndRecord
            && session.mode == .voiceChat
            && session.categoryOptions.isSuperset(of: options)
        if !alreadyConfigured {
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: options)
        }
        do {
            try session.setActive(true)
        } catch {
            DiagLog.shared.log("Audio session ON failed (\(file) \(caller)): \(error)")
            throw error
        }
        released = false
        switchedOn = true
        routeToBluetoothMicIfAvailable()
        if !wasOn { DiagLog.shared.log("Audio session ON (\(file) \(caller)) · route \(routeSummary)") }
    }

    private var switchedOn = false

    /// The app's audio session is on right now (the glasses may be in Bluetooth call mode)
    var isActive: Bool { switchedOn && !released }

    /// For the diagnostics: category, mode, and where sound goes in and out
    var routeSummary: String {
        let session = AVAudioSession.sharedInstance()
        let ins = session.currentRoute.inputs.map { "\($0.portType.rawValue):\($0.portName)" }.joined(separator: ",")
        let outs = session.currentRoute.outputs.map { "\($0.portType.rawValue):\($0.portName)" }.joined(separator: ",")
        return "in[\(ins)] out[\(outs)]"
    }

    var stateSummary: String {
        let session = AVAudioSession.sharedInstance()
        let on = switchedOn && !released
        return "audio \(on ? "ON" : "off") \(session.category.rawValue)/\(session.mode.rawValue) \(routeSummary)"
    }

    /// Order for microphone and speaker: Ray-Ban Meta → other Bluetooth headset → iPhone.
    /// With Bluetooth voice connections (HFP), the speaker automatically follows the microphone.
    func routeToBluetoothMicIfAvailable() {
        let session = AVAudioSession.sharedInstance()
        guard let inputs = session.availableInputs else { return }
        let current = session.currentRoute.inputs.first

        // 1. The glasses always take priority – also over car, AirPods & co.
        if let glasses = inputs.first(where: Self.isMetaGlasses) {
            if current?.uid != glasses.uid { setPreferred(glasses, in: session) }
            return
        }
        // 2. Otherwise another Bluetooth headset, if one is already active or available
        if let current, Self.isBluetooth(current) { return }
        if let headset = inputs.first(where: { $0.portType == .bluetoothHFP }) ?? inputs.first(where: { $0.portType == .bluetoothLE }) {
            setPreferred(headset, in: session)
            return
        }
        print("[Audio] No glasses and no Bluetooth microphone – using the iPhone")
    }

    private func setPreferred(_ input: AVAudioSessionPortDescription, in session: AVAudioSession) {
        do {
            try session.setPreferredInput(input)
            print("[Audio] Microphone and speaker: \(input.portName)")
        } catch {
            print("[Audio] Switching to \(input.portName) failed: \(error)")
        }
    }

    private static func isBluetooth(_ port: AVAudioSessionPortDescription) -> Bool {
        port.portType == .bluetoothHFP || port.portType == .bluetoothLE
    }

    /// Ray-Ban Meta / Oakley Meta is recognized by the Bluetooth device name
    static func isMetaGlasses(_ port: AVAudioSessionPortDescription) -> Bool {
        guard isBluetooth(port) else { return false }
        let name = port.portName.lowercased()
        return ["ray-ban", "rayban", "ray ban", "meta", "oakley"].contains { name.contains($0) }
    }

    var isBluetoothInputActive: Bool {
        AVAudioSession.sharedInstance().currentRoute.inputs.contains(where: Self.isBluetooth)
    }

    /// For display: what are the microphone and voice currently routed through?
    var currentRouteLabel: String {
        let route = AVAudioSession.sharedInstance().currentRoute
        guard let input = route.inputs.first else { return "–" }
        if Self.isMetaGlasses(input) { return "Glasses (\(input.portName))" }
        return Self.isBluetooth(input) ? input.portName : "iPhone"
    }

    /// - Returns: false if iOS refused (audio still running) – then the glasses stay in call mode
    @discardableResult
    func deactivate(caller: String = #function, file: String = #fileID) -> Bool {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setActive(false, options: .notifyOthersOnDeactivation)
            released = true
            // Back to the iOS default: the category used to stay PlayAndRecord/VoiceChat after the release.
            // The session is off here, so nothing is re-routed; configureForVoiceChat() sets it again when needed.
            let category: String
            do {
                try session.setCategory(.soloAmbient, mode: .default, options: [])
                category = " · category reset"
            } catch {
                category = " · category reset failed: \(error.localizedDescription)"
            }
            DiagLog.shared.log("Audio session OFF (\(file) \(caller))\(category)")
            return true
        } catch {
            print("[Audio] Deactivate failed: \(error)")
            DiagLog.shared.log("Audio session OFF failed (\(file) \(caller)): \(error)")
            return false
        }
    }

    // MARK: Now Playing claim (v8.3, media key trigger)

    /// For the short silent clip that makes this app the "Now Playing" app: plain playback, NOT mixable
    /// (iOS gives the media keys only to an app whose audio does not mix), no microphone, no call mode.
    /// Only used while the voice session is off – `isActive` stays false, so nothing else thinks audio is on.
    func beginNowPlayingClaim() throws {
        let session = AVAudioSession.sharedInstance()
        if session.category != .playback || session.mode != .default || session.categoryOptions != [] {
            try session.setCategory(.playback, mode: .default, options: [])
        }
        try session.setActive(true)
    }

    /// The clip is over: audio off again (the glasses get no stream). Not when the voice session was
    /// switched on in between (a question started) – that one owns the audio then.
    @discardableResult
    func endNowPlayingClaim() -> Bool {
        guard !isActive else { return true }
        do {
            // Notify: a player that was interrupted by the clip after all gets its audio back
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            return true
        } catch {
            DiagLog.shared.log("Audio session OFF after the Now Playing claim failed: \(error)")
            return false
        }
    }

    /// Another app plays audio right now (music, a podcast, a video)
    var isOtherAudioPlaying: Bool { AVAudioSession.sharedInstance().isOtherAudioPlaying }

    /// Where sound goes right now: the glasses, another Bluetooth or car device, or the iPhone itself
    enum OutputKind: String { case glasses, otherDevice = "other device", phone }
    var outputKind: OutputKind {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        if outputs.contains(where: Self.isMetaGlassesName) { return .glasses }
        let external: [AVAudioSession.Port] = [.bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .carAudio, .airPlay, .headphones, .usbAudio]
        return outputs.contains { external.contains($0.portType) } ? .otherDevice : .phone
    }

    private static func isMetaGlassesName(_ port: AVAudioSessionPortDescription) -> Bool {
        guard [.bluetoothA2DP, .bluetoothHFP, .bluetoothLE].contains(port.portType) else { return false }
        let name = port.portName.lowercased()
        return ["ray-ban", "rayban", "ray ban", "meta", "oakley"].contains { name.contains($0) }
    }

    /// When the audio route last changed (glasses connected, car, headphones) – for the auto-play guard
    private(set) var lastRouteChangeAt: Date = .distantPast

    private func setupNotifications() {
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleInterruption),
            name: AVAudioSession.interruptionNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleRouteChange),
            name: AVAudioSession.routeChangeNotification, object: nil
        )
    }

    @objc private func handleRouteChange(notification: Notification) {
        guard let raw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
        DiagLog.shared.log("Audio route change (reason \(raw)) · \(routeSummary)")
        if reason == .newDeviceAvailable || reason == .oldDeviceUnavailable {
            lastRouteChangeAt = Date()
            NotificationCenter.default.post(name: .audioOutputDeviceChanged, object: nil)
        }
        // Glasses (back) or route changed externally → take the glasses back
        if !released, reason == .newDeviceAvailable || reason == .override || reason == .routeConfigurationChange {
            routeToBluetoothMicIfAvailable()
        }
    }

    @objc private func handleInterruption(notification: Notification) {
        guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            NotificationCenter.default.post(name: .audioInterruptionBegan, object: nil)
        case .ended:
            let optionsRaw = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            if AVAudioSession.InterruptionOptions(rawValue: optionsRaw).contains(.shouldResume) {
                // After a phone call: back into call mode only if the app was using audio before
                if !released { try? configureForVoiceChat() }
                NotificationCenter.default.post(name: .audioInterruptionEnded, object: nil)
            }
        @unknown default:
            break
        }
    }
}

extension Notification.Name {
    static let audioInterruptionBegan = Notification.Name("audioInterruptionBegan")
    static let audioInterruptionEnded = Notification.Name("audioInterruptionEnded")
    /// A sound device came or went (glasses connected, car, headphones)
    static let audioOutputDeviceChanged = Notification.Name("audioOutputDeviceChanged")
}
