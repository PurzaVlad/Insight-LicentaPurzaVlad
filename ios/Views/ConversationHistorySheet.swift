import SwiftUI

struct ConversationHistorySheet: View {
    let conversations: [PersistedConversation]
    let onSelect: (PersistedConversation) -> Void
    let onDelete: (UUID) -> Void

    @Environment(\.dismiss) private var dismiss

    private var sorted: [PersistedConversation] {
        conversations.sorted { $0.updatedAt > $1.updatedAt }
    }

    var body: some View {
        NavigationStack {
            Group {
                if sorted.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "clock.arrow.counterclockwise")
                            .font(.system(size: 40))
                            .foregroundStyle(Color.secondary)
                        Text("No past conversations")
                            .font(.headline)
                            .foregroundStyle(Color.secondary)
                        Text("Start a conversation in the Chat tab and it will appear here.")
                            .font(.subheadline)
                            .foregroundStyle(Color(.tertiaryLabel))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        Section {
                        ForEach(sorted) { conversation in
                            Button {
                                onSelect(conversation)
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(conversation.title)
                                        .font(.body)
                                        .foregroundColor(.primary)
                                        .lineLimit(2)
                                    Text(relativeDate(conversation.updatedAt))
                                        .font(.caption)
                                        .foregroundStyle(Color.secondary)
                                }
                                .padding(.vertical, 2)
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    onDelete(conversation.id)
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        }
                        } footer: {
                            Text("Conversations are deleted 7 days after the last message.")
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle("History")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func relativeDate(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}
