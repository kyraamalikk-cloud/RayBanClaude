import Foundation
import AppIntents

/// v8.3 "Siri / Action Button trigger".
///
/// "Ask Claude" as an App Intent: Siri ("Ask Claude with RayBan Claude"), the iPhone Action Button, Back Tap
/// and the Shortcuts app can run it. It runs in the background (the app is not opened, the iPhone can stay
/// locked) and goes the same way as the tap on the glasses: open the glasses session, listen, answer.
/// The iPhone hears "Hey Siri" with its own microphone – the glasses do nothing until the intent runs.
///
/// No Info.plist entry is needed: Xcode reads the intents and phrases from this file at build time
/// (App Intents metadata). The phrases must contain the app name, so the spoken name is the display name
/// "RayBan Claude".
struct AskClaudeIntent: AppIntent {
    static var title: LocalizedStringResource = "Ask Claude"
    static var description = IntentDescription("Start Claude on the glasses: the glasses listen for your question and Claude answers.")
    static var openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult {
        try await TriggerIntentRunner.run(photo: false)
        return .result()
    }
}

/// "What do you see?" – photo with the glasses and Claude describes it
struct AskClaudePhotoIntent: AppIntent {
    static var title: LocalizedStringResource = "Ask Claude what you see"
    static var description = IntentDescription("The glasses take a photo and Claude says what it shows.")
    static var openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult {
        try await TriggerIntentRunner.run(photo: true)
        return .result()
    }
}

@MainActor
enum TriggerIntentRunner {
    static func run(photo: Bool) async throws {
        guard let viewModel = SessionViewModel.current else {
            DiagLog.shared.log("TRIGGER siri failed – the app is not ready")
            throw TriggerIntentError.notReady
        }
        guard viewModel.config.siriTrigger else {
            viewModel.rayBanManager.logGesture("TRIGGER siri ignored – switch off")
            throw TriggerIntentError.switchedOff
        }
        // The intent returns when the glasses listen (or the try failed) – Siri then steps back, and the
        // answer is spoken by the app. Nothing is returned as a dialog: Siri must not talk over the question.
        switch await viewModel.triggerFromOutside(source: .siri, photo: photo) {
        case .started, .ignored:
            return
        case .failed(let reason):
            throw TriggerIntentError.failed(reason)
        }
    }
}

enum TriggerIntentError: Error, CustomLocalizedStringResourceConvertible {
    case notReady
    case switchedOff
    case failed(String)

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .notReady: return "RayBan Claude is not ready yet. Open the app once."
        case .switchedOff: return "The Siri trigger is switched off in the RayBan Claude settings."
        case .failed(let reason): return "Claude could not start: \(reason)"
        }
    }
}

struct ClaudeShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: AskClaudeIntent(),
            phrases: [
                "Ask Claude with \(.applicationName)",
                "Talk to Claude in \(.applicationName)",
            ],
            shortTitle: "Ask Claude",
            systemImageName: "eyeglasses"
        )
        AppShortcut(
            intent: AskClaudePhotoIntent(),
            phrases: [
                "Ask Claude what I see with \(.applicationName)",
            ],
            shortTitle: "What do I see?",
            systemImageName: "camera"
        )
    }
}
