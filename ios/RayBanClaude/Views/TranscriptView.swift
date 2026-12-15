import SwiftUI

struct TranscriptView: View {
    let messages: [TranscriptMessage]
    let fileRequest: @MainActor (String) -> URLRequest?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(spacing: 10) {
                    ForEach(messages) { message in
                        MessageBubble(message: message, fileRequest: fileRequest).id(message.id)
                    }
                }
                .padding(.vertical, 12)
                .padding(.horizontal, 16)
            }
            .scrollDismissesKeyboard(.interactively)
            .onAppear {
                guard let lastId = messages.last?.id else { return }
                proxy.scrollTo(lastId, anchor: .bottom)
            }
            .onChange(of: messages.last?.id) { _, lastId in
                guard let lastId else { return }
                withAnimation(.smooth) { proxy.scrollTo(lastId, anchor: .bottom) }
            }
        }
    }
}

struct MessageBubble: View {
    let message: TranscriptMessage
    let fileRequest: @MainActor (String) -> URLRequest?

    var body: some View {
        switch message.role {
        case .system:
            Text(message.text)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 2)
        case .user, .assistant:
            bubble
        }
    }

    private var isUser: Bool { message.role == .user }

    /// Your messages in a soft accent tint on the right, Claude in neutral grey on the left
    private var bubbleColor: Color {
        isUser ? Color.appAccent.opacity(0.18) : Color(.secondarySystemBackground)
    }

    private var bubble: some View {
        HStack(alignment: .bottom, spacing: 6) {
            if isUser { Spacer(minLength: 48) }
            VStack(alignment: isUser ? .trailing : .leading, spacing: 6) {
                Text(message.text)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)

                ForEach(message.attachments) { attachment in
                    AttachmentView(attachment: attachment, request: fileRequest(attachment.path))
                }

                if !message.toolCalls.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: "wrench.and.screwdriver")
                        Text(message.toolCalls.prefix(2).joined(separator: ", "))
                        if message.toolCalls.count > 2 {
                            Text("+\(message.toolCalls.count - 2)")
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }

                if isUser && !message.delivered {
                    Image(systemName: "clock")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("sending")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(bubbleColor, in: RoundedRectangle(cornerRadius: AppMetrics.bubbleRadius, style: .continuous))
            if !isUser { Spacer(minLength: 48) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(isUser ? "You" : "Claude"): \(message.text)")
    }
}

/// Attachment from Claude: images are loaded with the token and displayed, otherwise just the name.
struct AttachmentView: View {
    let attachment: Attachment
    let request: URLRequest?
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 200, maxHeight: 200)
                    .clipShape(RoundedRectangle(cornerRadius: AppMetrics.tileRadius, style: .continuous))
            } else {
                Label(attachment.name, systemImage: attachment.isImage ? "photo" : "paperclip")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: attachment.path) {
            guard attachment.isImage, let request,
                  let result = try? await URLSession.shared.data(for: request),
                  (result.1 as? HTTPURLResponse)?.statusCode == 200 else { return }
            image = UIImage(data: result.0)
        }
    }
}
