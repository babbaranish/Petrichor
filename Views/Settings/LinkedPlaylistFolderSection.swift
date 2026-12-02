import SwiftUI

/// Settings section for the linked playlist folder: one regular playlist per .m3u file,
/// synced at launch and on Sync Now by `LinkedPlaylistFolderSync`.
struct LinkedPlaylistFolderSection: View {
    @ObservedObject private var sync = LinkedPlaylistFolderSync.shared

    @State private var showInfo = false
    @State private var isFilesListExpanded = false

    private var isLinked: Bool { sync.folderPath != nil }

    var body: some View {
        Section("Linked Playlist Folder") {
            introRow
            folderRow

            if isLinked {
                syncRow

                if !sync.fileRows.isEmpty {
                    filesSection
                }
            }
        }
    }

    // MARK: - Rows

    private var introRow: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(String(localized: "Sync playlists from a folder"))
                    infoButton
                }

                Text(String(localized: "One playlist for each .m3u file, updated when Petrichor opens or on Sync Now."))
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }

            Spacer()

            Button(action: { sync.chooseFolder() }, label: {
                Label(
                    isLinked ? String(localized: "Change...") : String(localized: "Choose..."),
                    systemImage: Icons.folder
                )
            })
            .help(String(localized: "Choose a folder of .m3u playlists"))
            .disabled(sync.isSyncing)
        }
    }

    private var folderRow: some View {
        HStack(spacing: 8) {
            Image(systemName: Icons.folderFill)
                .font(.system(size: 14))
                .foregroundColor(.secondary)

            if let path = sync.folderPath {
                Text(path)
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(path)
            } else {
                Text(String(localized: "No folder linked"))
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
            }

            Spacer(minLength: 8)

            if isLinked {
                Button(action: { sync.unlinkFolder() }, label: {
                    Label(String(localized: "Unlink"), systemImage: Icons.minusCircleFill)
                })
                .help(String(localized: "Stop syncing this folder. Your playlists are kept."))
            }
        }
    }

    private var syncRow: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                // A fixed date and time rather than a relative one, so no timer is needed to keep it current.
                if let date = sync.lastSyncDate {
                    Text(String(localized: "Last synced \(date.formatted(date: .abbreviated, time: .shortened))"))
                } else {
                    Text(String(localized: "Not synced yet"))
                }

                if let summary = sync.lastSyncSummary {
                    Text(summary)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }
            }

            Spacer()

            if sync.isSyncing {
                ProgressView()
                    .controlSize(.small)
            }

            Button(action: { sync.requestSync(.manual) }, label: {
                Label(
                    sync.isSyncing ? String(localized: "Syncing...") : String(localized: "Sync Now"),
                    systemImage: Icons.arrowClockwise
                )
            })
            .help(String(localized: "Refresh your library folders, then update playlists from this folder"))
            .disabled(sync.isSyncing)
        }
    }

    private var filesSection: some View {
        let attentionCount = sync.fileRows.filter { $0.status != .synced }.count

        return DisclosureGroup(isExpanded: $isFilesListExpanded) {
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(sync.fileRows) { row in
                        LinkedPlaylistFileRowView(
                            row: row,
                            isSyncing: sync.isSyncing,
                            onApplyAnyway: { sync.applyAnyway(row.id) },
                            onForget: { sync.forgetFile(row.id) }
                        )
                        .padding(.horizontal, 6)
                    }
                }
                .padding(.vertical, 4)
            }
            .frame(height: filesListHeight(rowCount: sync.fileRows.count))
            .background(Color.secondary.opacity(0.08))
            .cornerRadius(6)
            .padding(.top, 6)
        } label: {
            HStack(spacing: 6) {
                Text("Files (\(sync.fileRows.count))")

                if attentionCount > 0 {
                    Text(String(localized: "\(attentionCount) need attention"))
                        .font(.caption)
                        .foregroundColor(.orange)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation(.easeInOut(duration: AnimationDuration.mediumDuration)) {
                    isFilesListExpanded.toggle()
                }
            }
        }
        .onAppear {
            // Open the list when something needs a decision, so Apply Anyway and Forget are visible.
            if attentionCount > 0 {
                isFilesListExpanded = true
            }
        }
    }

    private var infoButton: some View {
        Button { showInfo.toggle() } label: {
            Image(systemName: Icons.questionmarkCircle)
                .font(.system(size: 12))
                .foregroundColor(.secondary)
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showInfo, arrowEdge: .trailing) {
            Text(String(localized: """
                Petrichor keeps one playlist for each .m3u or .m3u8 file in this folder. \
                When Petrichor opens and when you click Sync Now, it refreshes your library folders, then updates the playlists. \
                Subfolders are ignored. Removing or renaming a file never deletes a playlist, \
                and a linked playlist you delete comes back on the next sync.
                """))
                .font(.system(size: 12))
                .padding(10)
                .frame(width: 260)
        }
    }

    /// Fits a short list and caps a long one, which then scrolls.
    private func filesListHeight(rowCount: Int) -> CGFloat {
        min(CGFloat(rowCount) * 40 + 8, 160)
    }
}

private struct LinkedPlaylistFileRowView: View {
    let row: LinkedPlaylistFileRow
    let isSyncing: Bool
    let onApplyAnyway: () -> Void
    let onForget: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: statusIcon)
                .font(.system(size: 13))
                .foregroundColor(statusColor)
                .help(statusText)
                .accessibilityLabel(statusText)

            VStack(alignment: .leading, spacing: 1) {
                Text(row.id)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(row.id)

                if let message = row.message, !message.isEmpty {
                    Text(message)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                        .help(message)
                }
            }

            Spacer(minLength: 8)

            if row.status == .failed && row.canApplyAnyway {
                Button(String(localized: "Apply Anyway"), action: onApplyAnyway)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(String(localized: "Apply this file even though the safety check stopped it"))
                    .disabled(isSyncing)
            } else if row.status == .fileMissing {
                Button(String(localized: "Forget"), action: onForget)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(String(localized: "Remove this file from the list. The playlist is kept."))
                    .disabled(isSyncing)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
    }

    private var statusIcon: String {
        switch row.status {
        case .synced: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .fileMissing: return Icons.questionmarkCircle
        }
    }

    private var statusColor: Color {
        switch row.status {
        case .synced: return .green
        case .failed: return .orange
        case .fileMissing: return .secondary
        }
    }

    private var statusText: String {
        switch row.status {
        case .synced: return String(localized: "Synced")
        case .failed: return String(localized: "Not applied")
        case .fileMissing: return String(localized: "File not found")
        }
    }
}
