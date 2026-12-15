import SwiftUI
import UIKit

/// View and manage memory: delete entries, add your own, import from the Claude app.
struct MemoryView: View {
    @ObservedObject var memory: MemoryStore
    @Binding var enabled: Bool

    @State private var newFact = ""
    @State private var showImport = false
    @State private var confirmClear = false

    var body: some View {
        List {
            Section {
                Toggle("Claude remembers things about you", isOn: $enabled)
            } footer: {
                Text("Say \"Hey Claude, remember that my daughter's name is Mia\", or \"Forget about …\" to remove it. The list stays on this iPhone and goes to Claude at the start of each conversation.")
            }

            if enabled {
                Section {
                    HStack {
                        TextField("e.g. Drinks espresso without sugar", text: $newFact)
                            .submitLabel(.done)
                            .onSubmit(addFact)
                        Button("Add", action: addFact)
                            .disabled(MemoryStore.clean(newFact).isEmpty)
                    }
                    Button {
                        showImport = true
                    } label: {
                        Label("Import from the Claude app", systemImage: "square.and.arrow.down")
                    }
                } header: {
                    Text("Add")
                }

                Section {
                    if memory.items.isEmpty {
                        Text("Nothing remembered yet.").foregroundStyle(.secondary)
                    }
                    ForEach(memory.items.reversed()) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.text)
                            Text(item.created, format: .dateTime.day().month().year())
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .onDelete { offsets in
                        // Display is reversed (newest on top) → convert indices back
                        let count = memory.items.count
                        memory.remove(at: IndexSet(offsets.map { count - 1 - $0 }))
                    }
                } header: {
                    Text("Remembered (\(memory.items.count))")
                } footer: {
                    Text("Swipe left to delete.")
                }

                if !memory.items.isEmpty {
                    Section {
                        Button("Forget everything", role: .destructive) { confirmClear = true }
                    }
                }
            }
        }
        .navigationTitle("Memory")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showImport) { MemoryImportView(memory: memory) }
        .confirmationDialog("Really delete all \(memory.items.count) entries?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Forget everything", role: .destructive) { memory.clear() }
        }
    }

    private func addFact() {
        guard memory.add(newFact) != nil else { return }
        newFact = ""
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }
}

/// Import from the official Claude app: there you ask Claude for a summary
/// and paste it here. (There is no interface for reading the chats directly.)
struct MemoryImportView: View {
    @ObservedObject var memory: MemoryStore
    @Environment(\.dismiss) private var dismiss

    @State private var text = ""
    @State private var copied = false

    static let prompt = "Summarize in short bullet points what you permanently know about me from our previous chats: names, family, job, preferences, plans, important appointments. One line per point, no introduction."

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    StepRow(number: 1, text: "Open the Claude app (or claude.ai) and send Claude this question:")
                    Text(Self.prompt)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Button {
                        UIPasteboard.general.string = Self.prompt
                        copied = true
                    } label: {
                        Label(copied ? "Copied" : "Copy question", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                    StepRow(number: 2, text: "Copy Claude's answer and paste it below.")
                } header: {
                    Text("How it works")
                } footer: {
                    Text("On the PC it is easier: tell the Claude desktop app \"Transfer what you know about me to the glasses\".")
                }

                Section {
                    TextEditor(text: $text)
                        .frame(minHeight: 160)
                    // PasteButton pastes without the "Allow Paste?" prompt
                    PasteButton(payloadType: String.self) { strings in
                        if let pasted = strings.first { text = pasted }
                    }
                } header: {
                    Text("Claude's answer")
                } footer: {
                    Text("Each line becomes an entry. Delete anything Claude should not know. Everything stays on this iPhone.")
                }
            }
            .navigationTitle("From the Claude app")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Import") {
                        _ = memory.importLines(text)
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}
