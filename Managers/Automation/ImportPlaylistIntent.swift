//
// Automation App Intents - Import Playlist
//
// Imports an .m3u/.m3u8 file, or replaces the tracks of the regular playlist with
// the same name, so a tool that maintains playlist files can sync them through
// `shortcuts run`. Parsing, matching and replacing live in PlaylistManager
// (PMImportExport); this adapter only works out where the file is and reads it.
// It runs in the background (openAppWhenRun = false) so a sync doesn't steal focus.
//
// Sandbox: entries relative to the playlist (e.g. `../Artist/Song.flac`) resolve as
// path strings against the playlist's folder, so what matters is knowing the real
// folder path, not having access to it. Shortcuts may hand the app a copy of the
// file in a temporary folder; then only filename matching works. The optional
// Playlist Path names the real location. Petrichor holds security-scoped access to
// its library folders for its whole lifetime, so a path inside one is readable;
// for a path elsewhere, the File's contents are used with the path's folder, but
// only when the File has the same name. Files are read off the main actor and
// capped by PlaylistImportLimits. Replace stops, changing nothing, on a suspicious
// result unless Allow Large Changes is on (see PlaylistManager.replaceSafeguardError).
//

import AppIntents
import Foundation
import UniformTypeIdentifiers

enum ExistingPlaylistOption: String, AppEnum {
    case createNew
    case replace

    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "If Playlist Exists")
    static var caseDisplayRepresentations: [ExistingPlaylistOption: DisplayRepresentation] = [
        .createNew: "Create New",
        .replace: "Replace"
    ]
}

struct ImportPlaylistIntent: AppIntent {
    static var title: LocalizedStringResource = "Import Playlist"
    static var description = IntentDescription(
        "Imports an M3U playlist into Petrichor. Replace updates the regular playlist with the same name in place."
    )
    static var openAppWhenRun = false

    @Parameter(
        title: "File",
        supportedContentTypes: [.m3uPlaylist],
        inputConnectionBehavior: .connectToPreviousIntentResult
    )
    var file: IntentFile?

    @Parameter(title: "If Playlist Exists", default: .createNew)
    var existingPlaylist: ExistingPlaylistOption

    @Parameter(
        title: "Playlist Path",
        description: "Full path to the playlist file. Lets entries relative to the playlist's folder resolve."
    )
    var playlistPath: String?

    @Parameter(
        title: "Allow Large Changes",
        description: "Lets Replace go ahead when most tracks weren't found or it would remove most of the playlist.",
        default: false
    )
    var allowLargeChanges: Bool

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        guard let playlistManager = AutomationManager.shared.playlist else {
            throw ImportPlaylistError.appNotReady
        }

        let replaceExisting = existingPlaylist == .replace
        let source = try await Self.loadSource(file: file, playlistPath: playlistPath, replaceExisting: replaceExisting)
        let outcome = await playlistManager.importPlaylistFromAutomation(
            data: source.data,
            playlistName: source.name,
            sourceDirectory: source.directory,
            replaceExisting: replaceExisting,
            allowLargeChanges: allowLargeChanges
        )
        let message = try Self.message(for: outcome)
        return .result(value: message, dialog: IntentDialog("\(message)"))
    }

    // MARK: - Source

    /// The playlist's data, its name (the file stem, as the menu import names it) and the
    /// real folder its relative entries resolve against (nil when only a copy is known).
    private struct PlaylistSource: Sendable {
        let data: Data
        let name: String
        let directory: URL?
    }

    /// Reads the playlist off the main actor (perform runs on it), so file IO and size
    /// checks never block the UI. Library and database work hop back as usual.
    private static func loadSource(
        file: IntentFile?,
        playlistPath: String?,
        replaceExisting: Bool
    ) async throws -> PlaylistSource {
        try await Task.detached(priority: .userInitiated) {
            do {
                return try readSource(file: file, playlistPath: playlistPath, replaceExisting: replaceExisting)
            } catch let error as PlaylistFileError {
                throw ImportPlaylistError.importFailed(error.localizedDescription)
            }
        }.value
    }

    private static func readSource(
        file: IntentFile?,
        playlistPath: String?,
        replaceExisting: Bool
    ) throws -> PlaylistSource {
        let trimmedPath = playlistPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if !trimmedPath.isEmpty {
            guard let pathURL = fileURL(fromPath: trimmedPath),
                  PlaylistImportLimits.allowedExtensions.contains(pathURL.pathExtension.lowercased()) else {
                throw ImportPlaylistError.invalidPath
            }
            let pathFilename = pathURL.lastPathComponent
            let stem = pathURL.deletingPathExtension().lastPathComponent
            let directory = pathURL.deletingLastPathComponent()

            do {
                let data = try withSecurityScope(pathURL) { try PlaylistManager.loadPlaylistFileData(at: pathURL) }
                return PlaylistSource(data: data, name: stem, directory: directory)
            } catch PlaylistFileError.unreadable {
                // Outside the library folders the sandbox can block the path. The File's
                // contents stand in only when it's the same playlist (same name).
                guard let file else {
                    throw ImportPlaylistError.unreadable(pathFilename)
                }
                let filename = displayName(of: file)
                guard (filename as NSString).deletingPathExtension.lowercased() == stem.lowercased() else {
                    throw ImportPlaylistError.fileMismatch(path: pathFilename, file: filename)
                }
                return PlaylistSource(data: try readData(from: file, filename: filename), name: stem, directory: directory)
            }
        }

        guard let file else {
            throw ImportPlaylistError.noInput
        }

        let filename = displayName(of: file)
        let name = (filename as NSString).deletingPathExtension
        guard !name.isEmpty else {
            throw ImportPlaylistError.unreadable("the file")
        }
        // Shortcuts may pass a copy in a temporary folder, so the real folder is unknown.
        // Create New still tries the File's folder for relative entries, as before; Replace
        // passes nil so its unknown-folder safeguard applies.
        let directory = replaceExisting ? nil : file.fileURL?.deletingLastPathComponent()
        return PlaylistSource(data: try readData(from: file, filename: filename), name: name, directory: directory)
    }

    private static func displayName(of file: IntentFile) -> String {
        file.filename.isEmpty ? (file.fileURL?.lastPathComponent ?? "") : file.filename
    }

    /// The File's contents, within the size limit. Reads its file URL when it has one
    /// (size checked before reading), otherwise the data Shortcuts passed in memory.
    private static func readData(from file: IntentFile, filename: String) throws -> Data {
        let label = filename.isEmpty ? "the file" : filename
        if let url = file.fileURL {
            do {
                return try withSecurityScope(url) { try PlaylistManager.loadCappedFileData(at: url, filename: label) }
            } catch PlaylistFileError.unreadable {
                // Fall back to the data Shortcuts holds for the File
            }
        }
        let data = file.data
        try PlaylistManager.validatePlaylistFileSize(data.count, filename: label)
        guard !data.isEmpty else {
            throw ImportPlaylistError.unreadable(label)
        }
        return data
    }

    private static func withSecurityScope<T>(_ url: URL, _ body: () throws -> T) rethrows -> T {
        let didStartAccess = url.startAccessingSecurityScopedResource()
        defer {
            if didStartAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }
        return try body()
    }

    /// Accepts an absolute path, a `~/` path or a file:// URL. Sandboxed, `~` would expand
    /// to the app container, so it's resolved against the user's real home folder.
    private static func fileURL(fromPath path: String) -> URL? {
        if path.hasPrefix("file://") {
            guard let url = URL(string: path), url.isFileURL else { return nil }
            return url.standardizedFileURL
        }

        var expanded = path
        if expanded == "~" || expanded.hasPrefix("~/") {
            expanded = realHomeDirectory + String(expanded.dropFirst())
        }
        guard expanded.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: expanded).standardizedFileURL
    }

    private static var realHomeDirectory: String {
        guard let home = getpwuid(getuid())?.pointee.pw_dir else { return NSHomeDirectory() }
        return String(cString: home)
    }

    // MARK: - Result

    private static func message(for outcome: PlaylistAutomationImportResult) throws -> String {
        let result = outcome.result

        if let error = result.error {
            throw ImportPlaylistError.importFailed(error.localizedDescription)
        }
        guard outcome.trackCount > 0 else {
            throw ImportPlaylistError.noTracksFound(name: result.playlistName, total: result.totalTracksInFile)
        }

        let verb = outcome.replacedExisting ? "Updated" : "Created"
        var message = "\(verb) \(result.playlistName): \(trackCount(outcome.trackCount))"
        if !result.tracksMissing.isEmpty {
            message += ", \(result.tracksMissing.count) not found in library"
        }
        if outcome.otherNameMatches > 0 {
            let others = outcome.otherNameMatches == 1
                ? "1 other playlist"
                : "\(outcome.otherNameMatches) other playlists"
            message += ". \(others) named \(result.playlistName) left unchanged"
        }
        return message
    }

    private static func trackCount(_ count: Int) -> String {
        count == 1 ? "1 track" : "\(count) tracks"
    }
}

enum ImportPlaylistError: Error, CustomLocalizedStringResourceConvertible {
    case appNotReady
    case noInput
    case invalidPath
    case unreadable(String)
    case fileMismatch(path: String, file: String)
    case importFailed(String)
    case noTracksFound(name: String, total: Int)

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .appNotReady:
            return "Petrichor isn't ready yet. Open Petrichor and try again."
        case .noInput:
            return "Choose a playlist file or enter a Playlist Path."
        case .invalidPath:
            return "Playlist Path must be a full path to an .m3u or .m3u8 file."
        case .unreadable(let filename):
            return "Petrichor can't read \(filename). Pass it as File, or keep it inside a library folder."
        case .fileMismatch(let path, let file):
            return """
                Petrichor can't read \(path), and the File (\(file)) is a different playlist. \
                Pass \(path) as File, or keep it inside a library folder.
                """
        case .importFailed(let reason):
            return "\(reason)"
        case .noTracksFound(let name, let total):
            return "None of the \(total) tracks in \(name) were found in the library. Nothing was changed."
        }
    }
}
