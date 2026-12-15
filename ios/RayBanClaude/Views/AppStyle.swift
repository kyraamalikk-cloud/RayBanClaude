import SwiftUI

// Shared look of the app: system fonts, system colours, one accent colour.
// Mode colours stay in VisionMode.

extension Color {
    /// The one accent colour of the app (Claude orange)
    static let appAccent = Color.anthropicOrange
}

enum AppMetrics {
    /// Corner radius of cards and banners
    static let cardRadius: CGFloat = 20
    /// Corner radius of chat bubbles
    static let bubbleRadius: CGFloat = 18
    /// Corner radius of small tiles and thumbnails
    static let tileRadius: CGFloat = 12
}

/// Quiet card: grouped system surface with continuous corners
struct CardModifier: ViewModifier {
    var padding: CGFloat = 16

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemBackground),
                        in: RoundedRectangle(cornerRadius: AppMetrics.cardRadius, style: .continuous))
    }
}

extension View {
    /// Card surface for hints, questions and banners on the main screen
    func card(padding: CGFloat = 16) -> some View {
        modifier(CardModifier(padding: padding))
    }
}

/// Numbered step in a guide
struct StepRow: View {
    let number: Int
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: "\(number).circle.fill")
                .foregroundStyle(.tint)
                .accessibilityLabel("Step \(number)")
            Text(text)
        }
    }
}
