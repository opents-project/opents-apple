import SwiftUI

struct WhisperHistoryView: View {
    let account: ChatAccount
    @ObservedObject private var history = WhisperHistoryStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [WhisperHistoryEntry] = []
    @State private var confirmingClear = false

    var body: some View {
        NavigationStack {
            Group {
                if entries.isEmpty {
                    ContentUnavailableView("No whispers yet", systemImage: "ear")
                } else {
                    List(entries.reversed()) { entry in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Label(entry.outgoing ? "Sent whisper" : "Received whisper",
                                      systemImage: entry.outgoing ? "arrow.up.right" : "arrow.down.left")
                                Spacer()
                                Text(entry.timestamp, format: .dateTime.month().day().hour().minute())
                                    .foregroundStyle(.secondary)
                            }
                            .font(.caption)
                            if !entry.members.isEmpty {
                                Text(verbatim: ListFormatter.localizedString(byJoining: entry.members))
                            }
                            if !entry.channels.isEmpty {
                                Label(ListFormatter.localizedString(byJoining: entry.channels), systemImage: "bubble")
                            }
                        }
                    }
                }
            }
            .navigationTitle("Whisper History")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Clear History", systemImage: "trash") { confirmingClear = true }
                        .disabled(entries.isEmpty)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .confirmationDialog("Clear whisper history?", isPresented: $confirmingClear, titleVisibility: .visible) {
                Button("Clear History", role: .destructive) { history.clear(account) }
            }
        }
        .task(id: account) { entries = history.load(account) }
        .onReceive(history.$changedAccount) { changed in
            if changed == account { entries = history.load(account) }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 380)
        #endif
    }
}
