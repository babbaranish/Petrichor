import Foundation
import CryptoKit

// Pure rules for the linked playlist folder: which files to apply on a sync, how state is stored,
// and the text shown in Settings. No app types, so it can be checked with Tests/LinkedPlaylistFolderLogic.

struct LinkedPlaylistFolderState: Codable, Equatable {
    var version = 1
    var folderBookmark: Data?                 // security-scoped bookmark; nil when no folder is linked
    var folderPath: String?                   // standardized path, for display and the source folder
    var lastSyncDate: Date?
    var lastSyncSummary: String?              // e.g. "24 files, 2 updated, 1 skipped"
    var files: [String: LinkedPlaylistFileState] = [:]   // key: file name as on disk, "Hard Techno.m3u"
}

enum LinkedFileStatus: String, Codable {
    case synced
    case failed
    case fileMissing
}

struct LinkedPlaylistFileState: Codable, Equatable {
    var playlistID: UUID?                     // nil until the first successful apply
    var appliedHash: String?                  // SHA-256 hex of the bytes last applied successfully
    var lastMissingCount = 0                  // entries not in the library at the last apply
    var status: LinkedFileStatus = .synced
    var message: String?                      // last result shown in Settings
    var canApplyAnyway = false                // true when the import refused the change
    var lastAttempt: Date?
    var refusedHash: String?                  // SHA-256 hex of the refused bytes; Apply Anyway is bound to it
    var libraryTrackCountAtApply: Int?        // library track count at the last successful apply
}

enum LinkedPlaylistDecision: Equatable {
    case skipUnchanged
    case apply(targetPlaylistID: UUID?)
}

enum LinkedPlaylistFolderLogic {
    static let maxFiles = 200
    static let fileMissingMessage = "File not found, playlist kept"
    static let changedSinceCheckMessage = "File changed since the check, so it was checked again"

    /// Filters and orders the files in the linked folder for one sync.
    /// Hidden names and extensions outside `allowedExtensions` are ignored. Files whose stems collide
    /// case-insensitively are left out and reported in `duplicateStems` (lower-cased).
    static func selectFiles(
        _ names: [String],
        allowedExtensions: Set<String>,
        limit: Int
    ) -> (selected: [String], overflow: Int, duplicateStems: Set<String>) {
        let allowed = Set(allowedExtensions.map { $0.lowercased() })
        let candidates = names
            .filter { name in
                !name.hasPrefix(".") && allowed.contains(pathExtension(of: name).lowercased())
            }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }

        var stemCounts: [String: Int] = [:]
        for name in candidates {
            stemCounts[stem(of: name), default: 0] += 1
        }
        let duplicateStems = Set(stemCounts.filter { $0.value > 1 }.keys)

        let unique = candidates.filter { !duplicateStems.contains(stem(of: $0)) }
        let selected = Array(unique.prefix(max(limit, 0)))
        let overflow = max(unique.count - selected.count, 0)
        return (selected, overflow, duplicateStems)
    }

    /// Decides whether one file is applied on this sync. Rules are checked in order:
    /// 1. No record, or no playlist ID yet: apply and create.
    /// 2. The linked playlist is gone: apply and recreate it, whatever the hash.
    /// 3. The last attempt failed: retry.
    /// 4. The content changed since the last successful apply: apply.
    /// 5. Tracks were missing last time and the library track count changed since (or either count is
    ///    unknown): apply, so newly scanned tracks are picked up.
    /// 6. Otherwise skip.
    static func decide(
        record: LinkedPlaylistFileState?,
        contentHash: String,
        linkedPlaylistExists: Bool,
        libraryTrackCount: Int?
    ) -> LinkedPlaylistDecision {
        guard let record = record, let playlistID = record.playlistID else {
            return .apply(targetPlaylistID: nil)
        }
        guard linkedPlaylistExists else {
            return .apply(targetPlaylistID: nil)
        }
        if record.status == .failed {
            return .apply(targetPlaylistID: playlistID)
        }
        if record.appliedHash != contentHash {
            return .apply(targetPlaylistID: playlistID)
        }
        if record.lastMissingCount > 0 {
            guard let stored = record.libraryTrackCountAtApply,
                  let libraryTrackCount,
                  stored == libraryTrackCount else {
                return .apply(targetPlaylistID: playlistID)
            }
        }
        return .skipUnchanged
    }

    /// Apply Anyway turns the safeguards off only for the exact bytes that were refused. A record that
    /// isn't a refusal, or whose file changed since, is applied with the safeguards on.
    static func allowLargeChangesForApplyAnyway(record: LinkedPlaylistFileState?, currentHash: String) -> Bool {
        guard let record, record.status == .failed, record.canApplyAnyway,
              let refusedHash = record.refusedHash else { return false }
        return refusedHash == currentHash
    }

    /// A file that was missing is back and needs no apply: clears the File not found state.
    /// Returns true when the record changed and needs writing.
    static func clearFileMissing(_ record: inout LinkedPlaylistFileState) -> Bool {
        guard record.status == .fileMissing else { return false }
        record.status = .synced
        record.message = nil
        record.canApplyAnyway = false
        record.refusedHash = nil
        return true
    }

    /// A record key must be one plain file name in the linked folder, never a path or a hidden name.
    static func isSafeFileKey(_ name: String) -> Bool {
        !name.isEmpty && !name.contains("/") && !name.hasPrefix(".")
    }

    /// Marks records whose file is no longer in the folder. A record keeps its playlist, so it is marked
    /// `.fileMissing`. A record is dropped when its playlist is gone too, or when it never had one.
    static func markMissing(
        _ state: inout LinkedPlaylistFolderState,
        present: Set<String>,
        existingPlaylistIDs: Set<UUID>
    ) {
        for name in Array(state.files.keys) where !present.contains(name) {
            guard var record = state.files[name] else { continue }
            if let playlistID = record.playlistID, existingPlaylistIDs.contains(playlistID) {
                record.status = .fileMissing
                record.canApplyAnyway = false
                record.refusedHash = nil
                record.message = fileMissingMessage
                state.files[name] = record
            } else {
                state.files[name] = nil
            }
        }
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Summary line for the last sync, e.g. "24 files, 2 updated, 1 skipped".
    static func summary(files: Int, updated: Int, skipped: Int) -> String {
        let fileText = files == 1 ? "1 file" : "\(files) files"
        return "\(fileText), \(updated) updated, \(skipped) skipped"
    }

    /// Result text for an Apply Anyway whose file changed after it was refused, so it was checked again.
    static func recheckedMessage(_ message: String) -> String {
        "\(changedSinceCheckMessage). \(message)"
    }

    /// Result text for a file that was applied. Recreated means its linked playlist had been deleted.
    static func appliedMessage(recreated: Bool, missingCount: Int) -> String {
        let base = recreated ? "Recreated" : "Updated"
        return missingCount > 0 ? "\(base), \(missingCount) not in library" : base
    }

    private static func pathExtension(of name: String) -> String {
        (name as NSString).pathExtension
    }

    private static func stem(of name: String) -> String {
        (name as NSString).deletingPathExtension.lowercased()
    }
}

/// Reads and writes the state file as one JSON document. A missing or unreadable file loads as empty state,
/// and records whose key isn't a plain file name are dropped on load.
struct LinkedPlaylistFolderStore {
    let fileURL: URL

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    func load() -> LinkedPlaylistFolderState {
        guard let data = try? Data(contentsOf: fileURL) else {
            return LinkedPlaylistFolderState()
        }
        do {
            var state = try JSONDecoder().decode(LinkedPlaylistFolderState.self, from: data)
            state.files = state.files.filter { LinkedPlaylistFolderLogic.isSafeFileKey($0.key) }
            return state
        } catch {
            return LinkedPlaylistFolderState()
        }
    }

    func save(_ state: LinkedPlaylistFolderState) throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(state)
        try data.write(to: fileURL, options: .atomic)
    }
}
