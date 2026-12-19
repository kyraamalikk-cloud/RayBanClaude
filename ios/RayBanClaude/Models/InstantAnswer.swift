import Foundation

/// Answers the iPhone gives at once, without Claude: the local time, the local date / day, "can you hear me".
/// A round trip to Claude takes 5–8 s with the iPhone locked; these take none.
///
/// v8.4: the match is no longer an exact sentence. A question counts when
///   1. it has the key word (`time`, or `date` / `day`),
///   2. EVERY word is in a small list of harmless words (so any other word – a place, "does", "open",
///      "much", "tomorrow", a name – sends the question to Claude), and
///   3. it asks ("what", "tell", "current", "now" …) or is just two or three words ("time right now").
/// "in" is only accepted before India / IST / here: the owner is in India, so that is the local time.
/// Every other place goes to Claude.
///
/// Self-check table (`cases`, run by `selfCheckFailures()`; reasoning per line):
///   time     "What time is it?"                              key + what, all words known
///   time     "What's the time?"                              whats
///   time     "Time right now."                               3 words, key – the clipped sentence from the log
///   time     "Current time"                                  2 words, key
///   time     "Can you tell me what time it is?"              tell + what
///   time     "Can you tell me what time right now?"          the 21:41:04 question from the log
///   time     "Tell me the time"                              tell
///   time     "Hey Claude, what time is it in India?"         in + india = local
///   none     "What's the time in London?"                    "london" unknown (and "in" + other place)
///   none     "What time does the pharmacy open?"             "does", "pharmacy", "open" unknown
///   none     "How much time is left?"                        "how", "much", "left" unknown
///   none     "Set a timer for ten minutes"                   no key ("timer" is not "time")
///   none     "Right now."                                    no key
///   none     "Time."                                         one word – too little to be sure
///   none     "What time is the meeting?"                     "meeting" unknown
///   date     "What day is it?"                               key + what
///   date     "What's the date?"                              whats
///   date     "Today's date"                                  2 words, key date
///   date     "What day is it in India?"                      in + india = local
///   none     "What day is Diwali?"                           "diwali" unknown
///   none     "What's the date tomorrow?"                     "tomorrow" unknown
///   none     "What day is it in Japan?"                      "japan" unknown
///   both     "What's the date and time?"                     both keys
///   hear     "Can you hear me?"                              kept as before
///   none     "Prime Minister of India."                      no key
enum InstantAnswer {
    enum Kind: String { case time, date, both, hear }

    private static let hearQuestions: Set<String> = [
        "can you hear me", "do you hear me", "hello can you hear me", "test can you hear me",
        "testing can you hear me", "are you there", "hello are you there", "are you listening",
    ]
    /// Filler words at the start and the end that do not change the question
    private static let leadWords: Set<String> = ["hey", "hi", "ok", "okay", "claude", "so", "and", "please", "um", "uh"]
    private static let trailWords: Set<String> = ["please", "now", "right", "today", "claude", "currently", "thanks"]

    /// Words that may stand in a question for the local time or date. Anything else → Claude.
    private static let commonWords: Set<String> = [
        "what", "whats", "which", "is", "it", "its", "the", "tell", "me", "can", "could", "would", "you", "please",
        "do", "know", "say", "give", "check", "current", "currently", "now", "right", "exactly", "exact", "just",
        "today", "todays", "at", "this", "moment", "present", "here", "local", "in", "india", "indian", "ist",
        "and", "hey", "hi", "hello", "ok", "okay", "claude", "so", "um", "uh", "thanks", "thank", "again", "quickly",
    ]
    private static let timeWords: Set<String> = ["time"]
    private static let dateWords: Set<String> = ["date", "day", "of", "week"]
    /// Words that make it a question (or a request) rather than a remark
    private static let askWords: Set<String> = [
        "what", "whats", "which", "tell", "say", "give", "check", "know", "current", "now", "todays",
    ]
    /// After "in" only these mean "where the owner is"
    private static let localPlaces: Set<String> = ["india", "ist", "here"]
    private static let maxWords = 12

    static func reply(to text: String, language: String, now: Date = Date()) -> String? {
        guard let kind = kind(of: text) else { return nil }
        if kind == .hear { return "Yes, I can hear you." }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: language.hasPrefix("en") ? language.replacingOccurrences(of: "-", with: "_") : "en_US")
        // "in India" / "IST" was said: answer in Indian time also when the iPhone travels
        let words = Set(tokens(text))
        if words.contains("india") || words.contains("ist"), let india = TimeZone(identifier: "Asia/Kolkata") {
            formatter.timeZone = india
        }
        switch kind {
        case .time:
            formatter.dateStyle = .none
            formatter.timeStyle = .short
        case .date:
            formatter.setLocalizedDateFormatFromTemplate("EEEEMMMMd")
        case .both:
            formatter.setLocalizedDateFormatFromTemplate("EEEEMMMMdjmm")
        case .hear:
            break
        }
        return "It's \(formatter.string(from: now))."
    }

    /// What the question asks for, nil = not an instant answer (Claude gets it)
    static func kind(of text: String) -> Kind? {
        if hearQuestions.contains(normalize(text)) { return .hear }
        let words = tokens(text)
        guard words.count >= 2, words.count <= maxWords else { return nil }
        let hasTime = words.contains("time")
        let hasDate = words.contains("date") || words.contains("day")
        guard hasTime || hasDate else { return nil }
        var allowed = commonWords
        if hasTime { allowed.formUnion(timeWords) }
        if hasDate { allowed.formUnion(dateWords) }
        guard words.allSatisfy(allowed.contains) else { return nil }
        // "in" only before the owner's own place
        for (index, word) in words.enumerated() where word == "in" {
            guard index + 1 < words.count, localPlaces.contains(words[index + 1]) else { return nil }
        }
        // A question, or a clipped one of two or three words ("time right now", "todays date")
        let asks = words.contains(where: askWords.contains)
        let short = words.count <= 3 && (hasTime || words.contains("date"))
        guard asks || short else { return nil }
        if hasTime && hasDate { return .both }
        return hasTime ? .time : .date
    }

    /// Lower case, no punctuation: "What's the time?" → ["whats", "the", "time"]
    static func tokens(_ text: String) -> [String] {
        text.lowercased()
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "\u{2019}", with: "")
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    /// Lower case, no punctuation, no filler words at either end: "Hey Claude, can you hear me now?" → "can you hear me"
    static func normalize(_ text: String) -> String {
        var words = tokens(text)
        while let first = words.first, leadWords.contains(first) { words.removeFirst() }
        while let last = words.last, trailWords.contains(last) { words.removeLast() }
        return words.joined(separator: " ")
    }

    // MARK: Self-check

    static let cases: [(phrase: String, expected: Kind?)] = [
        ("What time is it?", .time),
        ("What's the time?", .time),
        ("Time right now.", .time),
        ("Current time", .time),
        ("Can you tell me what time it is?", .time),
        ("Can you tell me what time right now?", .time),
        ("Tell me the time", .time),
        ("Hey Claude, what time is it in India?", .time),
        ("What's the time in London?", nil),
        ("What time does the pharmacy open?", nil),
        ("How much time is left?", nil),
        ("Set a timer for ten minutes", nil),
        ("Right now.", nil),
        ("Time.", nil),
        ("What time is the meeting?", nil),
        ("What day is it?", .date),
        ("What's the date?", .date),
        ("Today's date", .date),
        ("What day is it in India?", .date),
        ("What day is Diwali?", nil),
        ("What's the date tomorrow?", nil),
        ("What day is it in Japan?", nil),
        ("What's the date and time?", .both),
        ("Can you hear me?", .hear),
        ("Prime Minister of India.", nil),
    ]

    /// The table above against the matcher. Empty = all as expected. Logged once at app start in debug builds.
    static func selfCheckFailures() -> [String] {
        cases.compactMap { item in
            let got = kind(of: item.phrase)
            return got == item.expected ? nil
                : "\"\(item.phrase)\" → \(got?.rawValue ?? "none"), expected \(item.expected?.rawValue ?? "none")"
        }
    }
}
