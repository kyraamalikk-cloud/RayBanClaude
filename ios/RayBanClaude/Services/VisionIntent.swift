import Foundation

/// Decides whether a question needs a camera image – as with Meta AI, a photo is only taken then.
///
/// Strict on purpose (owner, 15 Dec): general knowledge, health, news, maths or advice questions
/// never take a photo. A photo is taken only when he clearly means the thing in front of him:
/// "take a photo", "look at this", "what is this?", "does this colour suit me", "which brand is this".
/// If Claude really needs an image it asks for one itself (tool request_photo). When in doubt, no photo.
enum VisionIntent {
    /// Phrases that always mean "use the camera", anywhere in the sentence.
    private static let explicitPhrases = [
        "take a photo", "take a picture", "take a pic", "click a photo", "click a picture", "click a pic",
        "snap a photo", "snap a picture", "take photo", "take picture", "use the camera", "use camera",
        "look at this", "look at that", "look at these", "look at it", "have a look", "see this",
        "see these", "can you see", "do you see", "what do you see", "what can you see",
        "read this", "read it out", "read out", "read these", "what does this say",
        "what does that say", "what does it say", "what is written", "what's written", "scan this", "scan the",
        "in front of me", "in my hand", "i'm holding", "i am holding", "i'm looking at", "i am looking at",
        "what am i looking at", "what i'm looking at", "what i am looking at", "what i see",
        "this one or that one", "left or right", "left one or", "right one or",
        "look good on me", "looks good on me", "look on me", "suit me", "suits me", "match with this",
        "goes with this", "go with this",
        // Hinglish
        "photo lo", "photo le", "pic lo", "pic le", "isko dekh", "ise dekh", "yeh dekh", "ye dekh", "dekho isko",
        "dekh ke batao", "dekhkar batao", "kya likha hai", "isme kya likha", "padh ke", "padhke",
        "kaisa lag raha", "kaisi lag rahi", "kaise lag rahe", "mere upar", "mujh pe", "mujhpe",
    ]

    /// Short questions that only make sense with an image – they count only at the END of the
    /// sentence (at most 1 word after), so "what is this disease called" takes no photo.
    private static let endQuestions = [
        "what is this", "what's this", "what is that", "what's that", "who is this", "who's this",
        "what are these", "what are those", "how much is this", "how much does this cost", "is this real",
        "is this fake", "is this original", "can i eat this", "is this good", "is this a good brand",
        "which brand is this", "what brand is this", "which model is this", "what model is this",
        "what colour is this", "what color is this", "which one", "which one is better", "which is better",
        "does this look good", "does this suit me", "how does this look", "how do i look",
        "yeh kya hai", "ye kya hai", "yeh kaun hai", "ye kaun hai", "kaunsa wala", "kaun sa wala",
        "kaunsa better hai", "yeh kaisa hai", "ye kaisa hai", "yeh achha hai", "ye achha hai",
    ]

    /// - Parameter partial: true for words still being spoken (camera warm-up). Then only the
    ///   explicit phrases count, so a half-said general question never starts the camera.
    static func needsImage(_ text: String, partial: Bool = false) -> Bool {
        let lowered = " " + text.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "'")).inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ") + " "
        if explicitPhrases.contains(where: { lowered.contains(" " + $0 + " ") }) {
            return true
        }
        if partial { return false }
        return endQuestions.contains { phrase in
            guard let range = lowered.range(of: " " + phrase + " ", options: .backwards) else { return false }
            let rest = lowered[range.upperBound...].split(separator: " ")
            return rest.count <= 1
        }
    }
}
