//
// PlaylistManager class extension
//
// This extension contains methods for importing and exporting M3U playlists.
//

import Foundation

// MARK: - Import/Export Result Types

enum M3UImportError: Error, LocalizedError {
    case fileReadFailed(filename: String)
    case invalidFormat(filename: String)
    case emptyFile(filename: String)
    case linkedPlaylistNotFound(name: String)
    
    var errorDescription: String? {
        switch self {
        case .fileReadFailed(let filename):
            return "Could not read file '\(filename)'"
        case .invalidFormat(let filename):
            return "File '\(filename)' has invalid M3U format"
        case .emptyFile(let filename):
            return "File '\(filename)' contains no tracks"
        case .linkedPlaylistNotFound(let name):
            return "The linked playlist '\(name)' no longer exists"
        }
    }
}

struct PlaylistImportResult {
    let playlistName: String
    let totalTracksInFile: Int
    let tracksAdded: Int
    let tracksMissing: [String]
    let error: Error?
    /// The created or replaced playlist; nil when nothing was applied
    var playlistID: UUID?
    
    var isSuccess: Bool {
        error == nil && tracksAdded > 0
    }
    
    var hasWarnings: Bool {
        error == nil && !tracksMissing.isEmpty && tracksAdded > 0
    }
    
    var isCompleteFailure: Bool {
        error != nil || (tracksAdded == 0 && totalTracksInFile > 0)
    }
}

/// Limits for playlist files read by automation (Shortcuts). All are checked before
/// anything changes. `maxLineLength` is in UTF-8 bytes.
enum PlaylistImportLimits {
    static let maxFileBytes = 5 * 1024 * 1024
    static let maxEntries = 10_000
    static let maxLineLength = 4096
    static let allowedExtensions: Set<String> = ["m3u", "m3u8"]
}

/// Why a playlist file was refused before import. Messages name only the file, never its path.
enum PlaylistFileError: Error, LocalizedError {
    case notAFile(filename: String)
    case unsupportedType(filename: String)
    case tooLarge(filename: String)
    case unreadable(filename: String)
    case tooManyEntries(filename: String)
    case lineTooLong(filename: String, line: Int)

    var errorDescription: String? {
        switch self {
        case .notAFile(let filename):
            return "'\(filename)' isn't a file. Choose an .m3u or .m3u8 playlist file."
        case .unsupportedType(let filename):
            return "'\(filename)' isn't an .m3u or .m3u8 playlist file."
        case .tooLarge(let filename):
            let limit = PlaylistImportLimits.maxFileBytes / (1024 * 1024)
            return "'\(filename)' is larger than \(limit) MB, the limit for playlist files. Nothing was changed."
        case .unreadable(let filename):
            return "Could not read '\(filename)'"
        case .tooManyEntries(let filename):
            let limit = PlaylistImportLimits.maxEntries.formatted()
            return "'\(filename)' has more than \(limit) tracks, the limit for one playlist. Nothing was changed."
        case .lineTooLong(let filename, let line):
            let limit = PlaylistImportLimits.maxLineLength.formatted()
            return "Line \(line) of '\(filename)' is longer than \(limit) characters, so it isn't a valid " +
                "playlist entry. Nothing was changed."
        }
    }
}

/// Why a Replace from automation stopped. In every case the playlist is left unchanged.
enum PlaylistReplaceError: Error, LocalizedError {
    case tooFewMatched(matched: Int, total: Int)
    case unknownSourceFolder(unmatched: Int, total: Int)
    case tooManyRemoved(playlistName: String, removed: Int, current: Int)
    /// Linking a file to an existing, unlinked playlist would remove some of its tracks
    case unlinkedPlaylistHasOtherTracks(playlistName: String)
    case saveFailed(playlistName: String)

    private static let allowHint = "Turn on Allow Large Changes to apply anyway."

    var errorDescription: String? {
        switch self {
        case .tooFewMatched(let matched, let total):
            return "Replace stopped: \(matched) of \(total) tracks matched. Nothing was changed. \(Self.allowHint)"
        case .unknownSourceFolder(let unmatched, let total):
            return "Replace stopped: \(unmatched) of \(total) tracks weren't found, and the playlist file's " +
                "folder is unknown. Nothing was changed. Set Playlist Path to the file's full path, " +
                "or turn on Allow Large Changes to apply anyway."
        case .tooManyRemoved(let playlistName, let removed, let current):
            return "Replace stopped: it would remove \(removed) of the \(current) tracks in \(playlistName). " +
                "Nothing was changed. \(Self.allowHint)"
        case .unlinkedPlaylistHasOtherTracks(let playlistName):
            return "Playlist '\(playlistName)' already exists with tracks that aren't in this file. " +
                "Nothing was changed. Use Apply Anyway to replace it."
        case .saveFailed(let playlistName):
            return "Couldn't update \(playlistName). Nothing was changed. Try again."
        }
    }
}

/// Outcome of the Import Playlist Shortcuts action. `otherNameMatches` counts regular
/// playlists that also matched the name but were left unchanged by a replace.
struct PlaylistAutomationImportResult {
    let result: PlaylistImportResult
    let replacedExisting: Bool
    let otherNameMatches: Int
    /// Tracks in the playlist after the import. For Replace, the playlist's size after the
    /// update (duplicate entries count once); for Create New, the matched entries, as the
    /// menu import counts them. 0 when nothing changed.
    let trackCount: Int
    /// The created or replaced playlist; nil when nothing was applied
    let playlistID: UUID?
}

struct BulkImportResult {
    let results: [PlaylistImportResult]
    
    var totalFiles: Int { results.count }
    var successful: Int { results.filter { $0.isSuccess && !$0.hasWarnings }.count }
    var withWarnings: Int { results.filter { $0.hasWarnings }.count }
    var failed: Int { results.filter { $0.isCompleteFailure }.count }
    var totalTracksImported: Int { results.reduce(0) { $0 + $1.tracksAdded } }
    var totalTracksMissing: Int { results.reduce(0) { $0 + $1.tracksMissing.count } }
}

struct PlaylistExportResult {
    let playlistName: String
    let error: Error?
    
    var isSuccess: Bool { error == nil }
}

struct BulkExportResult {
    let results: [PlaylistExportResult]
    
    var totalPlaylists: Int { results.count }
    var successful: Int { results.filter { $0.isSuccess }.count }
    var failed: [(playlist: String, error: Error)] {
        results.filter { !$0.isSuccess }.compactMap { result in
            guard let error = result.error else { return nil }
            return (result.playlistName, error)
        }
    }
}

private enum M3UFormat {
    static let header = "#EXTM3U"
    static let infoPrefix = "#EXTINF:"
    static let commentPrefix = "#"
    static let lineEnding = "\r\n"
}

// MARK: - PlaylistManager Extension

extension PlaylistManager {
    // MARK: - Import
    
    func importPlaylists(from urls: [URL]) async -> BulkImportResult {
        let existingNames = await fetchExistingPlaylistNames()
        var usedNames = Set(existingNames.map { $0.lowercased() })
        var results: [PlaylistImportResult] = []
        
        for url in urls {
            let didStartAccess = url.startAccessingSecurityScopedResource()
            let result = await importSinglePlaylist(from: url, usedNames: usedNames)
            results.append(result)
            
            if didStartAccess {
                url.stopAccessingSecurityScopedResource()
            }
            
            usedNames.insert(result.playlistName.lowercased())
        }
        
        return BulkImportResult(results: results)
    }
    
    private func fetchExistingPlaylistNames() async -> [String] {
        await MainActor.run { playlists.map { $0.name } }
    }
    
    private func importSinglePlaylist(from url: URL, usedNames: Set<String>) async -> PlaylistImportResult {
        let basePlaylistName = url.deletingPathExtension().lastPathComponent
        let sourceDirectory = url.deletingLastPathComponent()
        
        let fileContent = (try? String(contentsOf: url, encoding: .utf8)) ??
                          (try? String(contentsOf: url, encoding: .isoLatin1))
        
        guard let content = fileContent else {
            Logger.error("Failed to read '\(url.lastPathComponent)' (tried UTF-8 and Latin-1)")
            return PlaylistImportResult(
                playlistName: basePlaylistName,
                totalTracksInFile: 0,
                tracksAdded: 0,
                tracksMissing: [],
                error: M3UImportError.fileReadFailed(filename: url.lastPathComponent)
            )
        }
        
        return await processM3UContent(
            content,
            playlistName: basePlaylistName,
            usedNames: usedNames,
            sourceDirectory: sourceDirectory
        )
    }
    
    private func processM3UContent(
        _ content: String,
        playlistName: String,
        usedNames: Set<String>,
        sourceDirectory: URL? = nil
    ) async -> PlaylistImportResult {
        let trackPaths = parseM3UContent(content)
        
        guard !trackPaths.isEmpty else {
            Logger.error("Empty M3U file: \(playlistName)")
            return PlaylistImportResult(
                playlistName: playlistName,
                totalTracksInFile: 0,
                tracksAdded: 0,
                tracksMissing: [],
                error: M3UImportError.emptyFile(filename: "\(playlistName).m3u")
            )
        }
        
        let matchResult = await matchTracksToLibrary(
            trackPaths: trackPaths,
            sourceDirectory: sourceDirectory
        )
        
        guard !matchResult.matchedTracks.isEmpty else {
            Logger.error("Import failed - '\(playlistName)': 0/\(trackPaths.count) tracks found in library")
            return PlaylistImportResult(
                playlistName: playlistName,
                totalTracksInFile: trackPaths.count,
                tracksAdded: 0,
                tracksMissing: matchResult.unmatchedPaths,
                error: nil
            )
        }
        
        if !matchResult.unmatchedPaths.isEmpty {
            let sample = matchResult.unmatchedPaths.prefix(3).joined(separator: ", ")
            let more = matchResult.unmatchedPaths.count > 3 ? " (+\(matchResult.unmatchedPaths.count - 3) more)" : ""
            let message = """
                Partial import - '\(playlistName)': \(matchResult.matchedTracks.count)/\(trackPaths.count) \
                tracks. Missing: \(sample)\(more)
                """
            Logger.warning(message)
        }
        
        let uniquePlaylistName = generateUniquePlaylistName(baseName: playlistName, existingNames: usedNames)

        // Populate album artwork on matched tracks before creating the playlist
        // so that the collage artwork and gradient are available immediately
        var mutableTracks = matchResult.matchedTracks
        libraryManager?.databaseManager.populateAlbumArtworkForTracks(&mutableTracks)
        let tracksWithArtwork = mutableTracks

        let createdPlaylistID = await MainActor.run {
            createPlaylist(name: uniquePlaylistName, tracks: tracksWithArtwork).id
        }
        
        return PlaylistImportResult(
            playlistName: uniquePlaylistName,
            totalTracksInFile: trackPaths.count,
            tracksAdded: matchResult.matchedTracks.count,
            tracksMissing: matchResult.unmatchedPaths,
            error: nil,
            playlistID: createdPlaylistID
        )
    }
    
    private func parseM3UContent(_ content: String) -> [String] {
        content.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix(M3UFormat.commentPrefix) }
    }
    
    private func matchTracksToLibrary(
        trackPaths: [String],
        sourceDirectory: URL? = nil
    ) async -> (matchedTracks: [Track], unmatchedPaths: [String]) {
        guard let dbManager = libraryManager?.databaseManager else {
            return ([], trackPaths)
        }
        
        var matchedTracks: [Track] = []
        var unmatchedPaths: [String] = []
        
        for originalPath in trackPaths {
            let pathVariations = generatePathVariations(originalPath, sourceDirectory: sourceDirectory)
            
            var matched = false
            for path in pathVariations {
                if let track = await dbManager.findTrackByPath(path) {
                    matchedTracks.append(track)
                    matched = true
                    break
                }
            }
            
            if !matched {
                unmatchedPaths.append(originalPath)
            }
        }
        
        if !unmatchedPaths.isEmpty {
            let filenames = unmatchedPaths.map { ($0 as NSString).lastPathComponent }
            let filenameMap = await dbManager.findTracksByFilenames(filenames)
            
            var stillUnmatched: [String] = []
            for path in unmatchedPaths {
                let filename = (path as NSString).lastPathComponent.lowercased()
                if let track = filenameMap[filename] {
                    matchedTracks.append(track)
                } else {
                    stillUnmatched.append(path)
                }
            }
            unmatchedPaths = stillUnmatched
        }
        
        return (matchedTracks, unmatchedPaths)
    }
    
    /// Generates possible path variations for M3U import matching
    private func generatePathVariations(_ path: String, sourceDirectory: URL? = nil) -> [String] {
        var normalized = path
        
        for scheme in ["file://", "smb://", "afp://", "nfs://"] where normalized.lowercased().hasPrefix(scheme) {
            normalized = String(normalized.dropFirst(scheme.count))
            break
        }
        
        // Handle Windows-style UNC paths (leading double-slash, e.g. server/share)
        if normalized.hasPrefix("//") {
            normalized = "/Volumes" + String(normalized.dropFirst(1))
        }
        
        normalized = normalized.replacingOccurrences(of: "\\", with: "/")
        
        // URL decode
        normalized = normalized.removingPercentEncoding ?? normalized
        
        var variations = [normalized]
        
        if normalized.hasPrefix("/Volumes/") {
            variations.append(String(normalized.dropFirst(8)))
        } else if normalized.hasPrefix("/") && !normalized.hasPrefix("/Users/") {
            variations.append("/Volumes" + normalized)
        } else if !normalized.hasPrefix("/"), let sourceDirectory {
            var relativePath = normalized
            while relativePath.hasPrefix("./") {
                relativePath = String(relativePath.dropFirst(2))
            }
            // Stored paths are absolute, so the raw relative entry can't match; trying it
            // would only add lookups (one a table scan) for every missing entry
            let resolved = sourceDirectory.appendingPathComponent(relativePath).standardizedFileURL.path
            variations = [resolved]
        }
        
        return variations
    }
    
    private func generateUniquePlaylistName(baseName: String, existingNames: Set<String>) -> String {
        guard existingNames.contains(baseName.lowercased()) else {
            return baseName
        }
        
        let baseNameLower = baseName.lowercased()
        let highestNumber = existingNames.reduce(1) { currentMax, name in
            guard name.hasPrefix(baseNameLower + " ") else { return currentMax }
            let suffix = String(name.dropFirst(baseNameLower.count + 1))
            return max(currentMax, Int(suffix) ?? 0)
        }
        
        return "\(baseName) \(highestNumber + 1)"
    }
    
    // MARK: - Automation Import

    /// Imports M3U data for the Import Playlist Shortcuts action. Without `replaceExisting`
    /// this is the menu import, so a taken name gets a numbered copy. With it, the first
    /// regular playlist named `playlistName` (case-insensitive, as the importer compares
    /// names) has its tracks replaced in place, keeping its ID, pin, sidebar position and
    /// artwork. Smart playlists are never matched. If none matches, one is created.
    /// `sourceDirectory` is the playlist file's real folder, or nil when it is unknown (only a
    /// copy was passed); Replace then stops if any entry is unmatched. `allowLargeChanges`
    /// skips Replace's safeguards (see `replaceSafeguardError`). A non-nil `targetPlaylistID`
    /// (the linked playlist folder) replaces exactly that regular, content-editable playlist
    /// whatever its name, with the same safeguards, and wins over `replaceExisting`. If it no
    /// longer exists this returns `linkedPlaylistNotFound` and creates nothing.
    /// `adoptingUnlinkedPlaylist` (the linked folder taking over a playlist by name) adds a
    /// safeguard when Replace matches an existing playlist: it stops if any of the playlist's
    /// tracks would be removed. It has no effect when a playlist is created.
    func importPlaylistFromAutomation(
        data: Data,
        playlistName: String,
        sourceDirectory: URL?,
        replaceExisting: Bool,
        allowLargeChanges: Bool = false,
        targetPlaylistID: UUID? = nil,
        adoptingUnlinkedPlaylist: Bool = false
    ) async -> PlaylistAutomationImportResult {
        guard let content = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            Logger.error("Failed to decode '\(playlistName)' (tried UTF-8 and Latin-1)")
            return Self.failedAutomationImport(
                playlistName: playlistName,
                error: M3UImportError.fileReadFailed(filename: playlistName)
            )
        }

        let trackPaths: [String]
        do {
            trackPaths = try Self.validatedPlaylistEntries(content, filename: playlistName)
        } catch {
            Logger.error("Rejected '\(playlistName)': \(error.localizedDescription)")
            return Self.failedAutomationImport(playlistName: playlistName, error: error)
        }

        if let targetPlaylistID {
            let linkedTarget = await MainActor.run {
                playlists.first { $0.id == targetPlaylistID && $0.type == .regular && $0.isContentEditable }
            }
            guard let linkedTarget else {
                Logger.warning("Linked playlist for '\(playlistName)' no longer exists, nothing imported")
                return Self.failedAutomationImport(
                    playlistName: playlistName,
                    error: M3UImportError.linkedPlaylistNotFound(name: playlistName)
                )
            }
            let result = await replacePlaylistTracks(
                linkedTarget,
                trackPaths: trackPaths,
                sourceDirectory: sourceDirectory,
                allowLargeChanges: allowLargeChanges,
                refuseAnyRemoval: false
            )
            return PlaylistAutomationImportResult(
                result: result,
                replacedExisting: true,
                otherNameMatches: 0,
                trackCount: result.tracksAdded,
                playlistID: result.playlistID
            )
        }

        let nameKey = playlistName.lowercased()
        let replaceTargets = await MainActor.run {
            playlists.filter { $0.type == .regular && $0.isContentEditable && $0.name.lowercased() == nameKey }
        }

        guard replaceExisting, let target = replaceTargets.first else {
            // Create New, or Replace with nothing to replace. Replace keeps the exact name
            // (no "Name 2") so the next run finds this playlist again.
            var usedNames = Set<String>()
            if !replaceExisting {
                usedNames = Set(await fetchExistingPlaylistNames().map { $0.lowercased() })
            }
            let result = await processM3UContent(
                content,
                playlistName: playlistName,
                usedNames: usedNames,
                sourceDirectory: sourceDirectory
            )
            return PlaylistAutomationImportResult(
                result: result,
                replacedExisting: false,
                otherNameMatches: 0,
                trackCount: result.tracksAdded,
                playlistID: result.playlistID
            )
        }

        let result = await replacePlaylistTracks(
            target,
            trackPaths: trackPaths,
            sourceDirectory: sourceDirectory,
            allowLargeChanges: allowLargeChanges,
            refuseAnyRemoval: adoptingUnlinkedPlaylist
        )
        return PlaylistAutomationImportResult(
            result: result,
            replacedExisting: true,
            otherNameMatches: replaceTargets.count - 1,
            trackCount: result.tracksAdded,
            playlistID: result.playlistID
        )
    }

    private static func failedAutomationImport(playlistName: String, error: Error) -> PlaylistAutomationImportResult {
        let result = PlaylistImportResult(
            playlistName: playlistName,
            totalTracksInFile: 0,
            tracksAdded: 0,
            tracksMissing: [],
            error: error
        )
        return PlaylistAutomationImportResult(
            result: result,
            replacedExisting: false,
            otherNameMatches: 0,
            trackCount: 0,
            playlistID: nil
        )
    }

    /// Reads a playlist file for automation. Requires a regular file with an .m3u or .m3u8
    /// extension (case-insensitive) no larger than `PlaylistImportLimits.maxFileBytes`, all
    /// checked before reading. Symlinks are resolved first. Blocking file IO: call it off
    /// the main actor. The caller handles security-scoped access.
    nonisolated static func loadPlaylistFileData(at url: URL) throws -> Data {
        let filename = url.lastPathComponent
        let resolvedURL = url.resolvingSymlinksInPath()
        guard PlaylistImportLimits.allowedExtensions.contains(resolvedURL.pathExtension.lowercased()) else {
            throw PlaylistFileError.unsupportedType(filename: filename)
        }
        return try loadCappedFileData(at: resolvedURL, filename: filename)
    }

    /// Reads a file whose type is already known (e.g. a Shortcuts File, which Shortcuts only
    /// accepts as an M3U playlist): requires a regular file within the size limit, checked
    /// before reading. Blocking file IO: call it off the main actor.
    nonisolated static func loadCappedFileData(at url: URL, filename: String? = nil) throws -> Data {
        let filename = filename ?? url.lastPathComponent
        let resolvedURL = url.resolvingSymlinksInPath()

        let values: URLResourceValues
        do {
            values = try resolvedURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        } catch {
            throw PlaylistFileError.unreadable(filename: filename)
        }
        guard values.isRegularFile == true else {
            throw PlaylistFileError.notAFile(filename: filename)
        }
        if let size = values.fileSize {
            try validatePlaylistFileSize(size, filename: filename)
        }

        let data: Data
        do {
            data = try Data(contentsOf: resolvedURL)
        } catch {
            throw PlaylistFileError.unreadable(filename: filename)
        }
        // The file can change between the check and the read
        try validatePlaylistFileSize(data.count, filename: filename)
        return data
    }

    /// Throws when `byteCount` is over `PlaylistImportLimits.maxFileBytes`. Use it for data
    /// that arrives in memory (a Shortcuts File without a file URL).
    nonisolated static func validatePlaylistFileSize(_ byteCount: Int, filename: String) throws {
        guard byteCount <= PlaylistImportLimits.maxFileBytes else {
            throw PlaylistFileError.tooLarge(filename: filename)
        }
    }

    /// The track entries of M3U content (non-empty, non-comment lines, trimmed), refusing
    /// content with a line over `maxLineLength` or more than `maxEntries` entries, so an
    /// oversized or malformed file changes nothing.
    nonisolated static func validatedPlaylistEntries(_ content: String, filename: String) throws -> [String] {
        var entries: [String] = []
        // "\r\n" is one Character, so CRLF files count lines correctly
        let lines = content.split(omittingEmptySubsequences: false, whereSeparator: { $0.isNewline })

        for (index, rawLine) in lines.enumerated() {
            guard rawLine.utf8.count <= PlaylistImportLimits.maxLineLength else {
                throw PlaylistFileError.lineTooLong(filename: filename, line: index + 1)
            }
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix(M3UFormat.commentPrefix) else { continue }

            entries.append(line)
            guard entries.count <= PlaylistImportLimits.maxEntries else {
                throw PlaylistFileError.tooManyEntries(filename: filename)
            }
        }
        return entries
    }

    /// Replace's safeguards. Without `allowLargeChanges` it stops when:
    /// - more entries are unmatched than matched;
    /// - the file's real folder is unknown and any entry is unmatched (filename-only matching
    ///   can't tell same-named files apart, so real tracks could silently drop out);
    /// - `refuseAnyRemoval` is set (an unlinked playlist being adopted) and any track would
    ///   be removed;
    /// - the playlist has at least 10 tracks and more than half of them would be removed.
    /// Returns nil when the replace may go ahead.
    nonisolated static func replaceSafeguardError(
        playlistName: String,
        matchedEntries: Int,
        unmatchedEntries: Int,
        currentTrackCount: Int,
        removedTrackCount: Int,
        sourceFolderKnown: Bool,
        allowLargeChanges: Bool,
        refuseAnyRemoval: Bool = false
    ) -> PlaylistReplaceError? {
        guard !allowLargeChanges else { return nil }
        let totalEntries = matchedEntries + unmatchedEntries

        if unmatchedEntries > matchedEntries {
            return .tooFewMatched(matched: matchedEntries, total: totalEntries)
        }
        if !sourceFolderKnown && unmatchedEntries > 0 {
            return .unknownSourceFolder(unmatched: unmatchedEntries, total: totalEntries)
        }
        if refuseAnyRemoval && removedTrackCount > 0 {
            return .unlinkedPlaylistHasOtherTracks(playlistName: playlistName)
        }
        if currentTrackCount >= 10 && removedTrackCount * 2 > currentTrackCount {
            return .tooManyRemoved(playlistName: playlistName, removed: removedTrackCount, current: currentTrackCount)
        }
        return nil
    }

    /// Replace a regular playlist's tracks with the matched M3U entries, in file order. The
    /// safeguards, removals, additions and new order all run in one database transaction, so
    /// on any failure the playlist keeps its tracks. Kept tracks retain their dateAdded. The
    /// in-memory state is then updated as the playlist editor's save does. Leaves the
    /// playlist untouched when no entry matches the library, or when it already has exactly
    /// these tracks in this order. `refuseAnyRemoval` is passed to `replaceSafeguardError`.
    private func replacePlaylistTracks(
        _ playlist: Playlist,
        trackPaths: [String],
        sourceDirectory: URL?,
        allowLargeChanges: Bool,
        refuseAnyRemoval: Bool
    ) async -> PlaylistImportResult {
        guard !trackPaths.isEmpty else {
            Logger.error("Empty M3U file: \(playlist.name)")
            return PlaylistImportResult(
                playlistName: playlist.name,
                totalTracksInFile: 0,
                tracksAdded: 0,
                tracksMissing: [],
                error: M3UImportError.emptyFile(filename: "\(playlist.name).m3u")
            )
        }

        let matchResult = await matchTracksToLibrary(trackPaths: trackPaths, sourceDirectory: sourceDirectory)

        guard !matchResult.matchedTracks.isEmpty, let dbManager = libraryManager?.databaseManager else {
            Logger.error("Replace skipped - '\(playlist.name)': 0/\(trackPaths.count) tracks found in library")
            return PlaylistImportResult(
                playlistName: playlist.name,
                totalTracksInFile: trackPaths.count,
                tracksAdded: 0,
                tracksMissing: matchResult.unmatchedPaths,
                error: nil
            )
        }

        // One entry per track, first occurrence wins, matching what the database stores.
        // No artwork yet: only tracks added to a loaded playlist need it, after the write.
        var seenTrackIds = Set<Int64>()
        let newTracks = matchResult.matchedTracks.filter { track in
            track.trackId.map { seenTrackIds.insert($0).inserted } ?? false
        }
        let newTrackIds = newTracks.compactMap { $0.trackId }
        let newTrackIdSet = Set(newTrackIds)

        let playlistName = playlist.name
        let matchedEntries = matchResult.matchedTracks.count
        let unmatchedEntries = matchResult.unmatchedPaths.count
        let sourceFolderKnown = sourceDirectory != nil

        let changes: (added: Int, removed: Int, unchanged: Bool)
        do {
            // The safeguards run inside the write, against the membership being replaced
            changes = try await dbManager.replacePlaylistTracks(
                playlistId: playlist.id,
                orderedTrackIds: newTrackIds
            ) { currentTrackIds in
                let removedTrackCount = currentTrackIds.subtracting(newTrackIdSet).count
                if let refusal = Self.replaceSafeguardError(
                    playlistName: playlistName,
                    matchedEntries: matchedEntries,
                    unmatchedEntries: unmatchedEntries,
                    currentTrackCount: currentTrackIds.count,
                    removedTrackCount: removedTrackCount,
                    sourceFolderKnown: sourceFolderKnown,
                    allowLargeChanges: allowLargeChanges,
                    refuseAnyRemoval: refuseAnyRemoval
                ) {
                    throw refusal
                }
            }
        } catch {
            let replaceError = error as? PlaylistReplaceError ?? .saveFailed(playlistName: playlistName)
            if case .saveFailed = replaceError {
                Logger.error("Failed to replace tracks of '\(playlistName)': \(error)")
            } else {
                Logger.warning("Replace refused - '\(playlistName)': \(replaceError.localizedDescription)")
            }
            return PlaylistImportResult(
                playlistName: playlistName,
                totalTracksInFile: trackPaths.count,
                tracksAdded: 0,
                tracksMissing: matchResult.unmatchedPaths,
                error: replaceError
            )
        }

        let result = PlaylistImportResult(
            playlistName: playlistName,
            totalTracksInFile: trackPaths.count,
            tracksAdded: newTrackIds.count,
            tracksMissing: matchResult.unmatchedPaths,
            error: nil,
            playlistID: playlist.id
        )

        // Already up to date: nothing was written, so leave the in-memory playlists alone
        if changes.unchanged {
            Logger.info("Tracks of '\(playlistName)' already match, \(unmatchedEntries) not found")
            return result
        }

        // Kept tracks reuse their loaded objects and a cold playlist only updates its count,
        // so only tracks added to a playlist loaded in memory need their artwork
        let loadedTrackIds: Set<Int64>? = await MainActor.run {
            guard let loaded = playlists.first(where: { $0.id == playlist.id }), !loaded.tracks.isEmpty else {
                return nil
            }
            return Set(loaded.tracks.compactMap { $0.trackId })
        }
        var displayTracks = newTracks
        if let loadedTrackIds {
            let addedIndices = displayTracks.indices.filter { index in
                displayTracks[index].trackId.map { !loadedTrackIds.contains($0) } ?? false
            }
            var addedTracks = addedIndices.map { displayTracks[$0] }
            if !addedTracks.isEmpty {
                dbManager.populateAlbumArtworkForTracks(&addedTracks)
                for (index, track) in zip(addedIndices, addedTracks) {
                    displayTracks[index] = track
                }
            }
        }
        let tracksToApply = displayTracks

        await MainActor.run {
            applyReplacedTracksInMemory(playlistID: playlist.id, newTracks: tracksToApply)

            // Show the file's order, as the editor does after a reorder, unless the user
            // already chose a sort for this playlist. No .trackTableSortChanged post: this
            // runs in the background, and the table on screen may be another playlist.
            let sortManager = PlaylistSortManager.shared
            if !sortManager.hasSortPreference(for: playlist.id) {
                sortManager.setSortField(.custom, for: playlist.id)
            }
        }

        Logger.info(
            "Replaced tracks of '\(playlistName)': added \(changes.added), removed \(changes.removed), " +
            "\(newTrackIds.count) total, \(unmatchedEntries) not found"
        )

        return result
    }

    /// Mirror a saved replace in memory, as addTracksToPlaylist, removeTracksFromPlaylist
    /// and applyPlaylistTrackOrder do together. Hot playlists keep their loaded `Track`
    /// objects for kept tracks, in the new order; cold ones only update the count and
    /// reload lazily on view.
    @MainActor
    private func applyReplacedTracksInMemory(playlistID: UUID, newTracks: [Track]) {
        guard let index = playlists.firstIndex(where: { $0.id == playlistID }) else { return }

        if playlists[index].tracks.isEmpty {
            playlists[index].trackCount = newTracks.count
        } else {
            let existingById = Dictionary(
                playlists[index].tracks.compactMap { track in track.trackId.map { ($0, track) } }
            ) { first, _ in first }
            let now = Date()
            var addedCount = 0
            playlists[index].tracks = newTracks.compactMap { track in
                guard let trackId = track.trackId else { return nil }
                if let existing = existingById[trackId] {
                    return existing
                }
                // Same staggered dateAdded as the database rows
                var copy = track
                copy.dateAdded = now.addingTimeInterval(TimeInterval(addedCount))
                addedCount += 1
                return copy
            }
            playlists[index].trackCount = playlists[index].tracks.count
        }

        playlists[index].dateModified = Date()
    }

    // MARK: - Export
    
    func exportPlaylists(_ playlists: [Playlist], to directoryURL: URL) async -> BulkExportResult {
        var results: [PlaylistExportResult] = []
        
        for playlist in playlists {
            let filename = FilesystemUtils.sanitizeFilename(playlist.name) + ".m3u"
            let fileURL = directoryURL.appendingPathComponent(filename)
            let result = await exportSinglePlaylist(playlist, to: fileURL)
            results.append(result)
        }
        
        return BulkExportResult(results: results)
    }
    
    private func exportSinglePlaylist(_ playlist: Playlist, to fileURL: URL) async -> PlaylistExportResult {
        let tracks = playlist.tracks.isEmpty
            ? await MainActor.run { getPlaylistTracks(playlist) }
            : playlist.tracks
        
        let m3uContent = generateM3UContent(for: tracks)
        
        do {
            try FilesystemUtils.writeM3UFile(content: m3uContent, to: fileURL)
            return PlaylistExportResult(
                playlistName: playlist.name,
                error: nil
            )
        } catch {
            Logger.error("Failed to export '\(playlist.name)': \(error)")
            return PlaylistExportResult(
                playlistName: playlist.name,
                error: error
            )
        }
    }
    
    private func generateM3UContent(for tracks: [Track]) -> String {
        var lines = [M3UFormat.header]
        
        for track in tracks {
            let durationSeconds = Int(track.duration)
            let artistTitle = "\(track.artist) - \(track.title)"
            lines.append("\(M3UFormat.infoPrefix)\(durationSeconds),\(artistTitle)")
            lines.append(track.url.path)
        }
        
        return lines.joined(separator: M3UFormat.lineEnding)
    }
}
