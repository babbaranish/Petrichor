//
// LinkedPlaylistFolderSync
//
// Keeps one regular playlist per .m3u/.m3u8 file in a folder the user links in Settings.
// Syncs only at launch (when a folder is linked) and on Sync Now, each time after a library
// refresh. The decision rules live in LinkedPlaylistFolderLogic; every playlist write goes
// through PlaylistManager.importPlaylistFromAutomation and its safeguards.
//

import Foundation
import AppKit

struct LinkedPlaylistFileRow: Identifiable, Equatable {
    let id: String
    let status: LinkedFileStatus
    let message: String?
    let canApplyAnyway: Bool
}

enum LinkedPlaylistSyncTrigger {
    case launch
    case manual
}

@MainActor
final class LinkedPlaylistFolderSync: ObservableObject {
    static let shared = LinkedPlaylistFolderSync()

    @Published private(set) var folderPath: String?
    @Published private(set) var isSyncing = false
    @Published private(set) var lastSyncDate: Date?
    @Published private(set) var lastSyncSummary: String?
    @Published private(set) var fileRows: [LinkedPlaylistFileRow] = []   // attention-needed first, then by name
    @Published private(set) var linkedPlaylistFiles: [UUID: String] = [:] // playlist ID to file name (header indicator)

    private enum Message {
        static let folderUnavailable = "Folder unavailable. Choose it again."
        static let libraryBlocked = "Library is still being set up. Try Sync Now later."
        static let folderUnreadable = "Couldn't read the linked folder. Nothing was changed."
        static let duplicateName = "Skipped: another file in the folder has the same name"
    }

    private weak var libraryManager: LibraryManager?
    private weak var playlistManager: PlaylistManager?
    private var store: LinkedPlaylistFolderStore?
    private var state = LinkedPlaylistFolderState()
    private var folderURL: URL?                // resolved and accessed for the app's lifetime
    private var syncTask: Task<Void, Never>?
    private var generation: UInt64 = 0         // bumped by choose and unlink, so a running pass's or launch load's results are dropped
    private var syncAfterCurrent = false       // a folder was chosen while a sync ran
    private var forgottenDuringSync = Set<String>()
    private let saveQueue = DispatchQueue(label: "org.petrichor.linked-playlist-folder", qos: .utility)

    private init() {}

    // MARK: - Lifecycle

    /// Loads the state file off the main thread. With no folder linked nothing else happens. Otherwise
    /// resolves the bookmark, publishes the stored rows, and runs the launch sync once a window is up.
    func start(libraryManager: LibraryManager, playlistManager: PlaylistManager) {
        guard self.libraryManager == nil else { return }
        self.libraryManager = libraryManager
        self.playlistManager = playlistManager
        // Choose and unlink bump the generation; after each await below, a change means the user acted
        // meanwhile, so the loaded or resolved result is stale and dropped
        let startGeneration = generation

        Task(priority: .utility) { [weak self] in
            let loaded = await Task.detached(priority: .utility) { () -> (LinkedPlaylistFolderStore, LinkedPlaylistFolderState)? in
                guard let url = Self.stateFileURL() else { return nil }
                let store = LinkedPlaylistFolderStore(fileURL: url)
                return (store, store.load())
            }.value
            guard let self, let (store, loadedState) = loaded else { return }
            guard self.generation == startGeneration else {
                // A link saved through its own store. An unlink before any store existed couldn't save,
                // so its cleared state is written now, or the stale link would come back next launch.
                if self.store == nil {
                    self.store = store
                    if self.state.folderBookmark == nil { self.saveState() }
                }
                return
            }
            self.store = store
            self.state = loadedState
            guard let bookmark = loadedState.folderBookmark else { return }

            self.publish()
            let resolved = await Task.detached(priority: .utility) { Self.resolveFolderBookmark(bookmark) }.value
            guard self.generation == startGeneration, self.state.folderBookmark == bookmark else {
                resolved?.url.stopAccessingSecurityScopedResource()
                return
            }
            guard let resolved else {
                Logger.warning("Linked playlist folder bookmark could not be resolved")
                self.lastSyncSummary = Message.folderUnavailable
                return
            }
            if self.adoptResolvedFolder(resolved) {
                self.saveState()
            }

            await self.waitForFirstWindow()
            guard self.generation == startGeneration else { return }
            self.requestSync(.launch)
        }
    }

    // MARK: - Folder

    /// Lets the user pick the folder, stores its bookmark, then runs a first sync.
    func chooseFolder() {
        let openPanel = NSOpenPanel()
        openPanel.canChooseFiles = false
        openPanel.canChooseDirectories = true
        openPanel.allowsMultipleSelection = false
        openPanel.prompt = String(localized: "Link Folder")
        openPanel.message = String(localized: "Select the folder that holds your .m3u playlist files")

        let handler: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = openPanel.url else { return }
            Task { @MainActor [weak self] in
                await self?.linkFolder(url)
            }
        }
        if let keyWindow = NSApp.keyWindow {
            openPanel.beginSheetModal(for: keyWindow, completionHandler: handler)
        } else {
            openPanel.begin(completionHandler: handler)
        }
    }

    /// Stops access and clears the link and every file record. Playlists are kept.
    func unlinkFolder() {
        // Bumped even when nothing is loaded yet, so a launch load still in flight can't bring the link back
        invalidateRunningSync()
        guard state.folderBookmark != nil || folderURL != nil else { return }
        syncAfterCurrent = false
        folderURL?.stopAccessingSecurityScopedResource()
        folderURL = nil
        state = LinkedPlaylistFolderState()
        saveState()
        publish()
        Logger.info("Linked playlist folder unlinked")
    }

    private func linkFolder(_ url: URL) async {
        let standardized = url.standardizedFileURL
        let bookmark = await Task.detached(priority: .userInitiated) {
            try? standardized.bookmarkData(
                options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        }.value
        guard let bookmark else {
            Logger.error("Failed to create a bookmark for the linked playlist folder")
            NotificationManager.shared.addMessage(.error, String(localized: "Couldn't link that folder"))
            return
        }
        guard let resolved = await Task.detached(priority: .userInitiated, operation: {
            Self.resolveFolderBookmark(bookmark)
        }).value else {
            NotificationManager.shared.addMessage(.error, String(localized: "Couldn't link that folder"))
            return
        }
        if store == nil, let fileURL = await Task.detached(operation: { Self.stateFileURL() }).value {
            store = LinkedPlaylistFolderStore(fileURL: fileURL)
        }

        invalidateRunningSync()
        let samePath = state.folderPath == resolved.url.path
        if !samePath {
            // Records belong to the old folder; its playlists stay as they are
            state = LinkedPlaylistFolderState()
        }
        adoptResolvedFolder((resolved.url, resolved.refreshedBookmark ?? bookmark))
        saveState()
        publish()
        Logger.info("Linked playlist folder set to \(resolved.url.lastPathComponent)")

        if isSyncing {
            syncAfterCurrent = true
        } else {
            requestSync(.manual)
        }
    }

    /// Takes over the access `resolveFolderBookmark` started. Returns true when the stored bookmark
    /// or path changed and needs saving.
    @discardableResult
    private func adoptResolvedFolder(_ resolved: (url: URL, refreshedBookmark: Data?)) -> Bool {
        // Access is counted per start, so the previous one is always balanced, even for the same URL
        folderURL?.stopAccessingSecurityScopedResource()
        folderURL = resolved.url
        var changed = false
        if state.folderPath != resolved.url.path {
            state.folderPath = resolved.url.path
            changed = true
        }
        if let refreshed = resolved.refreshedBookmark, refreshed != state.folderBookmark {
            state.folderBookmark = refreshed
            changed = true
        }
        folderPath = state.folderPath
        return changed
    }

    // MARK: - Sync

    /// Refreshes the library folders, then applies the linked folder. Ignored while a sync runs.
    func requestSync(_ trigger: LinkedPlaylistSyncTrigger) {
        guard !isSyncing else {
            Logger.info("Linked playlist sync already running, ignoring \(trigger)")
            return
        }
        guard let libraryManager, playlistManager != nil, state.folderBookmark != nil else { return }
        guard let folderURL else {
            lastSyncSummary = Message.folderUnavailable
            return
        }
        guard !libraryManager.isInitialLibraryScanBlocking else {
            lastSyncSummary = Message.libraryBlocked
            return
        }

        isSyncing = true
        let expected = generation
        Logger.info("Linked playlist sync (\(trigger)): refreshing library first")
        libraryManager.refreshLibrary(priority: trigger == .launch ? .utility : nil) { [weak self] in
            guard let self else { return }
            guard self.generation == expected else {
                self.finishSync()
                return
            }
            self.runPass(folderURL: folderURL, only: nil, expected: expected)
        }
    }

    /// Re-applies one refused file with the safeguards off, only if its bytes still match the refused
    /// ones (the pass checks `refusedHash` in the record snapshot). No library refresh. Ignored while a sync runs.
    func applyAnyway(_ name: String) {
        guard !isSyncing, let folderURL, playlistManager != nil,
              let record = state.files[name], record.status == .failed, record.canApplyAnyway else { return }
        isSyncing = true
        runPass(folderURL: folderURL, only: name, expected: generation)
    }

    /// Drops one record. Its playlist is kept.
    func forgetFile(_ name: String) {
        guard state.files.removeValue(forKey: name) != nil else { return }
        if isSyncing { forgottenDuringSync.insert(name) }
        saveState()
        publish()
    }

    private func runPass(folderURL: URL, only: String?, expected: UInt64) {
        guard let playlistManager else {
            finishSync()
            return
        }
        let editable = playlistManager.playlists.filter { $0.type == .regular && $0.isContentEditable }
        var nameCandidates: [String: PlaylistRef] = [:]
        for playlist in editable where nameCandidates[playlist.name.lowercased()] == nil {
            nameCandidates[playlist.name.lowercased()] = PlaylistRef(id: playlist.id, name: playlist.name)
        }
        let input = PassInput(
            folderURL: folderURL,
            files: state.files,
            editablePlaylistIDs: Set(editable.map(\.id)),
            nameCandidates: nameCandidates,
            only: only,
            libraryTrackCount: libraryManager?.totalTrackCount
        )

        syncTask = Task(priority: .utility) { [weak self] in
            let pass = Task.detached(priority: .utility) {
                await Self.performPass(input, playlistManager: playlistManager)
            }
            let output = await withTaskCancellationHandler {
                await pass.value
            } onCancel: {
                pass.cancel()
            }
            guard let self else { return }
            if self.generation == expected, !Task.isCancelled {
                self.finishPass(output, isFullSync: only == nil)
            }
            self.finishSync()
        }
    }

    private func finishPass(_ output: PassOutput, isFullSync: Bool) {
        var newState = state
        newState.files = output.files
        for name in forgottenDuringSync {
            newState.files[name] = nil
        }

        if isFullSync {
            if let present = output.present {
                let existingIDs = Set(
                    playlistManager?.playlists
                        .filter { $0.type == .regular && $0.isContentEditable }
                        .map(\.id) ?? []
                )
                LinkedPlaylistFolderLogic.markMissing(&newState, present: present, existingPlaylistIDs: existingIDs)
                newState.lastSyncDate = Date()
                var summary = LinkedPlaylistFolderLogic.summary(
                    files: output.selectedCount,
                    updated: output.updated,
                    skipped: output.skipped
                )
                if output.overflow > 0 {
                    summary += ". \(output.overflow) more over the \(LinkedPlaylistFolderLogic.maxFiles) file limit"
                }
                newState.lastSyncSummary = summary
                Logger.info("Linked playlist sync finished: \(summary)")
            } else {
                newState.lastSyncSummary = Message.folderUnreadable
            }
        }

        state = newState
        saveState()
        publish()
    }

    private func finishSync() {
        syncTask = nil
        isSyncing = false
        forgottenDuringSync = []
        if syncAfterCurrent {
            syncAfterCurrent = false
            requestSync(.manual)
        }
    }

    /// Drops the results of a running pass. The pass stops before its next file; `isSyncing` stays
    /// true until it has, so two passes never write at once.
    private func invalidateRunningSync() {
        generation &+= 1
        syncTask?.cancel()
    }

    // MARK: - Pass (off the main actor)

    private struct PlaylistRef: Sendable {
        let id: UUID
        let name: String
    }

    private struct PassInput: Sendable {
        let folderURL: URL
        let files: [String: LinkedPlaylistFileState]
        let editablePlaylistIDs: Set<UUID>
        let nameCandidates: [String: PlaylistRef]   // lower-cased name to the first matching playlist
        let only: String?                           // Apply Anyway: this file alone, no listing
        let libraryTrackCount: Int?                 // in-memory count after the refresh; nil if unknown
    }

    private struct PassOutput: Sendable {
        var files: [String: LinkedPlaylistFileState]
        var present: Set<String>?                   // nil when the folder couldn't be listed (or Apply Anyway)
        var selectedCount = 0
        var overflow = 0
        var updated = 0
        var skipped = 0
    }

    /// Lists, reads and hashes off the main actor, one file at a time. Unchanged files cost a read and a
    /// hash. The import hops to the main actor itself, only for the playlist write.
    nonisolated private static func performPass(
        _ input: PassInput,
        playlistManager: PlaylistManager
    ) async -> PassOutput {
        var output = PassOutput(files: input.files)
        var editableIDs = input.editablePlaylistIDs

        let names: [String]
        if let only = input.only {
            names = [only]
        } else {
            guard let listed = listFolder(input.folderURL) else {
                Logger.error("Failed to list the linked playlist folder")
                return output
            }
            output.present = Set(listed)
            let selection = LinkedPlaylistFolderLogic.selectFiles(
                listed,
                allowedExtensions: PlaylistImportLimits.allowedExtensions,
                limit: LinkedPlaylistFolderLogic.maxFiles
            )
            names = selection.selected
            output.selectedCount = selection.selected.count
            output.overflow = selection.overflow

            let now = Date()
            let allowed = PlaylistImportLimits.allowedExtensions
            let duplicates = listed.filter { name in
                allowed.contains((name as NSString).pathExtension.lowercased())
                    && selection.duplicateStems.contains(stem(of: name).lowercased())
            }
            for name in duplicates {
                var record = output.files[name] ?? LinkedPlaylistFileState()
                markFailed(&record, message: Message.duplicateName)
                record.lastAttempt = now
                output.files[name] = record
                output.skipped += 1
            }
        }

        for name in names {
            if Task.isCancelled { break }
            await Task.yield()

            let previous = output.files[name]
            var record = previous ?? LinkedPlaylistFileState()
            record.lastAttempt = Date()

            let data: Data
            do {
                data = try PlaylistManager.loadPlaylistFileData(at: input.folderURL.appendingPathComponent(name))
            } catch {
                markFailed(&record, message: error.localizedDescription)
                output.files[name] = record
                output.skipped += 1
                continue
            }
            let hash = LinkedPlaylistFolderLogic.sha256Hex(data)

            let linkedExists = previous?.playlistID.map { editableIDs.contains($0) } ?? false
            var target: UUID?
            var allowLargeChanges = false
            var recheckedAfterChange = false
            if input.only != nil {
                target = linkedExists ? previous?.playlistID : nil
                allowLargeChanges = LinkedPlaylistFolderLogic.allowLargeChangesForApplyAnyway(
                    record: previous,
                    currentHash: hash
                )
                recheckedAfterChange = !allowLargeChanges && previous?.refusedHash != nil
            } else {
                switch LinkedPlaylistFolderLogic.decide(
                    record: previous,
                    contentHash: hash,
                    linkedPlaylistExists: linkedExists,
                    libraryTrackCount: input.libraryTrackCount
                ) {
                case .skipUnchanged:
                    if LinkedPlaylistFolderLogic.clearFileMissing(&record) {
                        output.files[name] = record
                    }
                    continue
                case .apply(let targetPlaylistID):
                    target = targetPlaylistID
                }
            }

            let playlistName = stem(of: name)
            var recreated = previous?.playlistID != nil && target == nil

            if target == nil, let conflict = linkedElsewhere(playlistName, file: name, input: input, files: output.files) {
                markFailed(&record, message: "Playlist '\(conflict)' is already linked to another file")
                output.files[name] = record
                output.skipped += 1
                continue
            }

            // No stored playlist ID: a name match is adopted, and the import refuses to drop its tracks
            var outcome = await playlistManager.importPlaylistFromAutomation(
                data: data,
                playlistName: playlistName,
                sourceDirectory: input.folderURL,
                replaceExisting: true,
                allowLargeChanges: allowLargeChanges,
                targetPlaylistID: target,
                adoptingUnlinkedPlaylist: previous?.playlistID == nil
            )

            if target != nil, case M3UImportError.linkedPlaylistNotFound? = outcome.result.error {
                // Deleted since the pass started: recreate, or adopt an unlinked playlist with this name
                if let conflict = linkedElsewhere(playlistName, file: name, input: input, files: output.files) {
                    markFailed(&record, message: "Playlist '\(conflict)' is already linked to another file")
                    output.files[name] = record
                    output.skipped += 1
                    continue
                }
                recreated = true
                outcome = await playlistManager.importPlaylistFromAutomation(
                    data: data,
                    playlistName: playlistName,
                    sourceDirectory: input.folderURL,
                    replaceExisting: true,
                    allowLargeChanges: allowLargeChanges,
                    targetPlaylistID: nil,
                    adoptingUnlinkedPlaylist: false
                )
            }

            let result = outcome.result
            if let error = result.error {
                markFailed(&record, message: error.localizedDescription, refusedHash: isSafeguardRefusal(error) ? hash : nil)
                output.skipped += 1
            } else if result.tracksAdded == 0 {
                let total = result.totalTracksInFile
                markFailed(&record, message: "None of its \(total) tracks are in your library. Nothing was changed.")
                output.skipped += 1
            } else {
                if let playlistID = outcome.playlistID ?? result.playlistID {
                    record.playlistID = playlistID
                    editableIDs.insert(playlistID)
                }
                record.appliedHash = hash
                record.lastMissingCount = result.tracksMissing.count
                record.libraryTrackCountAtApply = input.libraryTrackCount
                record.status = .synced
                record.canApplyAnyway = false
                record.refusedHash = nil
                record.message = LinkedPlaylistFolderLogic.appliedMessage(
                    recreated: recreated,
                    missingCount: result.tracksMissing.count
                )
                output.updated += 1
            }
            if recheckedAfterChange, let message = record.message {
                record.message = LinkedPlaylistFolderLogic.recheckedMessage(message)
            }
            output.files[name] = record
        }

        return output
    }

    /// Regular files at the folder's top level, without hidden files. Nil when the folder can't be read.
    nonisolated private static func listFolder(_ folderURL: URL) -> [String]? {
        let urls: [URL]
        do {
            urls = try FileManager.default.contentsOfDirectory(
                at: folderURL,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
            )
        } catch {
            return nil
        }
        return urls.compactMap { url in
            (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true ? url.lastPathComponent : nil
        }
    }

    /// The name of the playlist a create-or-adopt would take over, when another file is linked to it.
    nonisolated private static func linkedElsewhere(
        _ playlistName: String,
        file: String,
        input: PassInput,
        files: [String: LinkedPlaylistFileState]
    ) -> String? {
        guard let candidate = input.nameCandidates[playlistName.lowercased()] else { return nil }
        let isLinkedElsewhere = files.contains { name, record in
            name != file && record.playlistID == candidate.id
        }
        return isLinkedElsewhere ? candidate.name : nil
    }

    /// Keeps `appliedHash`, so the next sync retries the file. A safeguard refusal passes the refused
    /// bytes' hash, which offers Apply Anyway for exactly that content.
    nonisolated private static func markFailed(
        _ record: inout LinkedPlaylistFileState,
        message: String,
        refusedHash: String? = nil
    ) {
        record.status = .failed
        record.message = message
        record.canApplyAnyway = refusedHash != nil
        record.refusedHash = refusedHash
    }

    /// A Replace safeguard stopped the change; Apply Anyway turns the safeguards off.
    nonisolated private static func isSafeguardRefusal(_ error: Error) -> Bool {
        guard let replaceError = error as? PlaylistReplaceError else { return false }
        if case .saveFailed = replaceError { return false }
        return true
    }

    nonisolated private static func stem(of name: String) -> String {
        (name as NSString).deletingPathExtension
    }

    // MARK: - Storage and access

    nonisolated private static func stateFileURL() -> URL? {
        do {
            let root = try FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
            return root
                .appendingPathComponent(AppInfo.bundleIdentifier, isDirectory: true)
                .appendingPathComponent("linked-playlist-folder.json")
        } catch {
            Logger.error("Failed to locate linked playlist folder storage: \(error)")
            return nil
        }
    }

    /// Resolves the bookmark and starts security-scoped access, kept open for the app's lifetime.
    /// A stale bookmark is re-created (read-only) while access is open. Never shows a mount or login
    /// prompt. Nil when the folder can't be reached. Read-write bookmarks from earlier builds still resolve.
    nonisolated private static func resolveFolderBookmark(_ bookmark: Data) -> (url: URL, refreshedBookmark: Data?)? {
        var isStale = false
        guard let resolved = try? URL(
            resolvingBookmarkData: bookmark,
            options: [.withSecurityScope, .withoutUI, .withoutMounting],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else { return nil }
        let url = resolved.standardizedFileURL
        guard url.startAccessingSecurityScopedResource() else { return nil }
        guard isStale else { return (url, nil) }
        let refreshed = try? url.bookmarkData(
            options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        return (url, refreshed)
    }

    /// One write per change, in order, off the main thread.
    private func saveState() {
        guard let store else { return }
        let snapshot = state
        saveQueue.async {
            do {
                try store.save(snapshot)
            } catch {
                Logger.error("Failed to save linked playlist folder state: \(error)")
            }
        }
    }

    // MARK: - Published state

    private func publish() {
        folderPath = state.folderPath
        lastSyncDate = state.lastSyncDate
        lastSyncSummary = state.lastSyncSummary

        fileRows = state.files
            .map { name, record in
                LinkedPlaylistFileRow(
                    id: name,
                    status: record.status,
                    message: record.message,
                    canApplyAnyway: record.canApplyAnyway
                )
            }
            .sorted { lhs, rhs in
                let lhsNeedsAttention = lhs.status != .synced
                let rhsNeedsAttention = rhs.status != .synced
                if lhsNeedsAttention != rhsNeedsAttention { return lhsNeedsAttention }
                return lhs.id.localizedStandardCompare(rhs.id) == .orderedAscending
            }

        var linked: [UUID: String] = [:]
        for (name, record) in state.files where record.status != .fileMissing {
            if let playlistID = record.playlistID { linked[playlistID] = name }
        }
        linkedPlaylistFiles = linked
    }

    // MARK: - Launch timing

    /// Returns once a window is visible (or after 10 seconds, for a launch without one), plus a
    /// second, so the launch sync never competes with the first frame or playback restore.
    private func waitForFirstWindow() async {
        if !NSApplication.shared.windows.contains(where: { $0.isVisible }) {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let waiter = LaunchWindowWaiter(continuation: continuation)
                waiter.observer = NotificationCenter.default.addObserver(
                    forName: NSWindow.didBecomeKeyNotification,
                    object: nil,
                    queue: .main
                ) { _ in
                    waiter.finish()
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
                    waiter.finish()
                }
            }
        }
        try? await Task.sleep(nanoseconds: 1_000_000_000)
    }
}

/// Resumes the launch wait once, from either the first key window or the timeout. Main thread only.
private final class LaunchWindowWaiter: @unchecked Sendable {
    var observer: NSObjectProtocol?
    private var continuation: CheckedContinuation<Void, Never>?

    init(continuation: CheckedContinuation<Void, Never>) {
        self.continuation = continuation
    }

    func finish() {
        guard let continuation else { return }
        self.continuation = nil
        if let observer {
            NotificationCenter.default.removeObserver(observer)
            self.observer = nil
        }
        continuation.resume()
    }
}
