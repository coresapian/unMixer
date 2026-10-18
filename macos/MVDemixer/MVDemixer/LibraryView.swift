import SwiftUI

/// The persistent Library: every finished demix, newest first.
/// Tap "Open in Mixer" to remix; delete removes the record and its files.
struct LibraryView: View {
    @EnvironmentObject private var persistence: PersistenceController
    @EnvironmentObject private var appState: AppState
    @Environment(\.openWindow) private var openWindow
    @State private var pendingDelete: DemixRecord?

    var body: some View {
        VStack(spacing: 0) {
            if persistence.records.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "square.stack")
                        .font(.system(size: 48))
                        .foregroundStyle(.secondary)
                    Text("No demixes yet").font(.title2)
                    Text("Demix a video and it will be saved here automatically.")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(persistence.records, id: \.objectID) { record in
                        LibraryRow(record: record,
                                   onOpen: { openInMixer(record) },
                                   onDelete: { pendingDelete = record })
                    }
                }
                .listStyle(.inset)
            }
        }
        .frame(minWidth: 680, minHeight: 480)
        .alert("Delete this demix?", isPresented: deleteBinding) {
            Button("Delete", role: .destructive) {
                if let record = pendingDelete {
                    persistence.deleteRecord(record)
                    pendingDelete = nil
                }
            }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
        } message: {
            Text("This removes the record and its audio files from this Mac. This can't be undone.")
        }
    }

    private var deleteBinding: Binding<Bool> {
        Binding(get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } })
    }

    private func openInMixer(_ record: DemixRecord) {
        guard let source = record.mixSource() else { return }
        appState.mixerSource = source
        openWindow(id: "mixer")
    }
}

private struct LibraryRow: View {
    let record: DemixRecord
    var onOpen: () -> Void
    var onDelete: () -> Void

    var body: some View {
        HStack {
            Image(systemName: "film").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(record.videoName ?? "Untitled")
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("\(dateString) · \(durationString)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if record.mixSource() != nil {
                Button("Open in Mixer", action: onOpen)
                    .buttonStyle(.link)
            } else {
                // Record synced via CloudKit; the audio lives on another Mac.
                Text("Files not on this Mac")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("This record synced from another Mac — its audio files stay where the demix was made.")
            }
            Button("Delete", action: onDelete)
                .buttonStyle(.link)
                .foregroundStyle(.red)
        }
        .padding(.vertical, 4)
    }

    private var dateString: String {
        guard let date = record.createdAt else { return "Unknown date" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    private var durationString: String {
        let total = Int(record.duration)
        guard total > 0 else { return "—" }
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
