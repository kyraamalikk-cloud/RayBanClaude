import Foundation

/// Fixed sentences the app says without the PC, recorded in the same voice as Claude's answers.
/// A sentence that is not here is spoken with the iPhone voice (last resort).
enum VoiceClip {
    static let timer = "Your timer has finished."
    static let alarm = "Your alarm is ringing."

    static let files: [String: String] = [
        timer: "vc_timer",
        alarm: "vc_alarm",
        "I can't reach the glasses. Please try again.": "vc_no_glasses",
        "I can't reach the PC. Please try again in a moment.": "vc_no_pc",
        "I could not send that to the PC. Please ask again.": "vc_not_sent",
        "Claude did not answer. Please ask again.": "vc_no_answer",
        "The PC did not get that. Please ask again.": "vc_not_received",
    ]

    static func audio(for text: String) -> Data? {
        guard let name = files[text], let url = Bundle.main.url(forResource: name, withExtension: "mp3") else { return nil }
        return try? Data(contentsOf: url)
    }
}
