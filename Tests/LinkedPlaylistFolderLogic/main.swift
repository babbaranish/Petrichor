import Foundation

// Standalone checks for LinkedPlaylistFolderLogic.swift. Build and run with:
// swiftc Managers/Playlist/LinkedPlaylistFolderLogic.swift Tests/LinkedPlaylistFolderLogic/main.swift -o /tmp/lpf-logic-tests && /tmp/lpf-logic-tests

var passed = 0

func check(_ cond: Bool, _ label: String) {
    if cond {
        passed += 1
        print("PASS \(label)")
    } else {
        print("FAIL \(label)")
        exit(1)
    }
}

typealias Logic = LinkedPlaylistFolderLogic

let linkedID = UUID()
let hash = "h"

// MARK: decide

check(Logic.decide(record: nil, contentHash: hash, linkedPlaylistExists: false, libraryTrackCount: 100) == .apply(targetPlaylistID: nil),
      "no record applies and creates the playlist")

let noIDRecord = LinkedPlaylistFileState(playlistID: nil, appliedHash: hash)
check(Logic.decide(record: noIDRecord, contentHash: hash, linkedPlaylistExists: false, libraryTrackCount: 100) == .apply(targetPlaylistID: nil),
      "record without a playlist ID applies and creates the playlist")

let goneRecord = LinkedPlaylistFileState(playlistID: linkedID, appliedHash: hash)
check(Logic.decide(record: goneRecord, contentHash: hash, linkedPlaylistExists: false, libraryTrackCount: 100) == .apply(targetPlaylistID: nil),
      "deleted playlist is recreated even when the hash is unchanged")

let syncedRecord = LinkedPlaylistFileState(playlistID: linkedID, appliedHash: hash)
check(Logic.decide(record: syncedRecord, contentHash: hash, linkedPlaylistExists: true, libraryTrackCount: 100) == .skipUnchanged,
      "same hash with no missing tracks is skipped")

var missingRecord = syncedRecord
missingRecord.lastMissingCount = 3
check(Logic.decide(record: missingRecord, contentHash: hash, linkedPlaylistExists: true, libraryTrackCount: 100) == .apply(targetPlaylistID: linkedID),
      "same hash with missing tracks and no stored library count is applied again")

var missingCountedRecord = missingRecord
missingCountedRecord.libraryTrackCountAtApply = 100
check(Logic.decide(record: missingCountedRecord, contentHash: hash, linkedPlaylistExists: true, libraryTrackCount: 100) == .skipUnchanged,
      "same hash with missing tracks is skipped when the library track count is unchanged")
check(Logic.decide(record: missingCountedRecord, contentHash: hash, linkedPlaylistExists: true, libraryTrackCount: 101) == .apply(targetPlaylistID: linkedID),
      "same hash with missing tracks is applied again when the library track count changed")
check(Logic.decide(record: missingCountedRecord, contentHash: hash, linkedPlaylistExists: true, libraryTrackCount: nil) == .apply(targetPlaylistID: linkedID),
      "same hash with missing tracks is applied again when the current library count is unknown")
check(Logic.decide(record: missingCountedRecord, contentHash: "other", linkedPlaylistExists: true, libraryTrackCount: 100) == .apply(targetPlaylistID: linkedID),
      "changed hash is applied even when the library track count is unchanged")
var failedCountedRecord = missingCountedRecord
failedCountedRecord.status = .failed
check(Logic.decide(record: failedCountedRecord, contentHash: hash, linkedPlaylistExists: true, libraryTrackCount: 100) == .apply(targetPlaylistID: linkedID),
      "failed record is retried even when the library track count is unchanged")

check(Logic.decide(record: syncedRecord, contentHash: "other", linkedPlaylistExists: true, libraryTrackCount: 100) == .apply(targetPlaylistID: linkedID),
      "changed hash is applied to the linked playlist")

var failedRecord = syncedRecord
failedRecord.status = .failed
check(Logic.decide(record: failedRecord, contentHash: hash, linkedPlaylistExists: true, libraryTrackCount: 100) == .apply(targetPlaylistID: linkedID),
      "failed record with same hash is retried")

var missingFileRecord = syncedRecord
missingFileRecord.status = .fileMissing
check(Logic.decide(record: missingFileRecord, contentHash: hash, linkedPlaylistExists: true, libraryTrackCount: 100) == .skipUnchanged,
      "file-missing record with unchanged content is not re-applied")

let neverAppliedRecord = LinkedPlaylistFileState(playlistID: linkedID, appliedHash: nil, status: .failed)
check(Logic.decide(record: neverAppliedRecord, contentHash: hash, linkedPlaylistExists: true, libraryTrackCount: 100) == .apply(targetPlaylistID: linkedID),
      "failed first apply keeps its playlist ID and retries")

// MARK: Apply Anyway

var refusedRecord = syncedRecord
refusedRecord.status = .failed
refusedRecord.canApplyAnyway = true
refusedRecord.refusedHash = "H1"
check(Logic.allowLargeChangesForApplyAnyway(record: refusedRecord, currentHash: "H2") == false,
      "Apply Anyway keeps the safeguards on when the file changed since the refusal")
check(Logic.allowLargeChangesForApplyAnyway(record: refusedRecord, currentHash: "H1") == true,
      "Apply Anyway turns the safeguards off for the refused content")
var syncedWithRefusedHash = refusedRecord
syncedWithRefusedHash.status = .synced
check(Logic.allowLargeChangesForApplyAnyway(record: syncedWithRefusedHash, currentHash: "H1") == false,
      "Apply Anyway keeps the safeguards on for a record that isn't failed")
var notOffered = refusedRecord
notOffered.canApplyAnyway = false
check(Logic.allowLargeChangesForApplyAnyway(record: notOffered, currentHash: "H1") == false,
      "Apply Anyway keeps the safeguards on when it wasn't offered")
var legacyRefused = refusedRecord
legacyRefused.refusedHash = nil
check(Logic.allowLargeChangesForApplyAnyway(record: legacyRefused, currentHash: "H1") == false,
      "Apply Anyway keeps the safeguards on when no refused hash was stored")
check(Logic.allowLargeChangesForApplyAnyway(record: nil, currentHash: "H1") == false,
      "Apply Anyway keeps the safeguards on with no record")
check(Logic.recheckedMessage("Updated") == "File changed since the check, so it was checked again. Updated",
      "rechecked message text")

// MARK: clearFileMissing

var returned = syncedRecord
returned.status = .fileMissing
returned.message = Logic.fileMissingMessage
check(Logic.decide(record: returned, contentHash: hash, linkedPlaylistExists: true, libraryTrackCount: 100) == .skipUnchanged
        && Logic.clearFileMissing(&returned),
      "file-missing record whose file returned unchanged is skipped and cleared")
check(returned.status == .synced && returned.message == nil && !returned.canApplyAnyway && returned.refusedHash == nil,
      "cleared record is synced with no message")
check(returned.playlistID == linkedID && returned.appliedHash == hash, "cleared record keeps its playlist and hash")
var alreadySynced = syncedRecord
alreadySynced.message = "Updated"
check(!Logic.clearFileMissing(&alreadySynced) && alreadySynced.message == "Updated",
      "clearFileMissing leaves a synced record alone")

// MARK: selectFiles

let limited = Logic.selectFiles(["b.M3U", "a.m3u8", "c.txt"], allowedExtensions: ["m3u", "m3u8"], limit: 1)
check(limited.selected == ["a.m3u8"], "selectFiles keeps the first file in natural order")
check(limited.overflow == 1, "selectFiles reports the files over the limit")
check(limited.duplicateStems.isEmpty, "selectFiles reports no duplicates here")

let dupes = Logic.selectFiles(["Rock.m3u", "rock.m3u8", "Jazz.m3u"], allowedExtensions: ["m3u", "m3u8"], limit: 10)
check(dupes.duplicateStems == ["rock"], "case-insensitive stem collision is reported")
check(dupes.selected == ["Jazz.m3u"], "colliding stems are skipped from the selection")
check(dupes.overflow == 0, "skipped duplicates are not counted as overflow")

let hidden = Logic.selectFiles([".Secret.m3u", "Visible.M3U8", "readme"], allowedExtensions: ["m3u", "m3u8"], limit: 10)
check(hidden.selected == ["Visible.M3U8"], "hidden files and files without an allowed extension are ignored")

let capped = Logic.selectFiles((1...Logic.maxFiles + 5).map { "list\($0).m3u" },
                               allowedExtensions: ["m3u"], limit: Logic.maxFiles)
check(capped.selected.count == Logic.maxFiles, "selectFiles caps at maxFiles")
check(capped.overflow == 5, "selectFiles counts the five files over the cap")
check(Logic.maxFiles == 200, "maxFiles is 200")

// MARK: markMissing

var state = LinkedPlaylistFolderState()
let keptID = UUID()
state.files = [
    "Kept.m3u": LinkedPlaylistFileState(playlistID: keptID, appliedHash: hash, status: .failed,
                                        canApplyAnyway: true, refusedHash: "H1"),
    "Gone.m3u": LinkedPlaylistFileState(playlistID: UUID(), appliedHash: hash),
    "Never.m3u": LinkedPlaylistFileState(playlistID: nil, appliedHash: nil, status: .failed),
    "Here.m3u": LinkedPlaylistFileState(playlistID: linkedID, appliedHash: hash)
]
Logic.markMissing(&state, present: ["Here.m3u"], existingPlaylistIDs: [keptID, linkedID])

check(state.files["Here.m3u"]?.status == .synced, "present file keeps its status")
check(state.files["Kept.m3u"]?.status == .fileMissing, "missing file with a live playlist is marked fileMissing")
check(state.files["Kept.m3u"]?.playlistID == keptID, "missing file keeps its playlist ID")
check(state.files["Kept.m3u"]?.canApplyAnyway == false, "missing file has no Apply Anyway")
check(state.files["Kept.m3u"]?.refusedHash == nil, "missing file drops its refused hash")
check(state.files["Kept.m3u"]?.message == "File not found, playlist kept", "missing file gets the File not found message")
check(state.files["Gone.m3u"] == nil, "missing file whose playlist is gone is dropped")
check(state.files["Never.m3u"] == nil, "missing file that never had a playlist is dropped")

// MARK: hashing and text

check(Logic.sha256Hex(Data("abc".utf8)).hasPrefix("ba7816bf"), "sha256Hex matches the known digest prefix")
check(Logic.sha256Hex(Data("abc".utf8)).count == 64, "sha256Hex is 64 hex characters")
check(Logic.sha256Hex(Data()) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
      "sha256Hex of empty data matches the known digest")

check(Logic.summary(files: 24, updated: 2, skipped: 1) == "24 files, 2 updated, 1 skipped",
      "summary text for a sync")
check(Logic.appliedMessage(recreated: false, missingCount: 0) == "Updated",
      "applied message for a plain update")
check(Logic.appliedMessage(recreated: false, missingCount: 3) == "Updated, 3 not in library",
      "applied message with missing tracks")
check(Logic.appliedMessage(recreated: true, missingCount: 0) == "Recreated",
      "applied message for a recreated playlist")

// MARK: store

let storeDir = FileManager.default.temporaryDirectory
    .appendingPathComponent("lpf-tests-\(UUID().uuidString)", isDirectory: true)
let storeURL = storeDir.appendingPathComponent("linked-playlist-folder.json")
let store = LinkedPlaylistFolderStore(fileURL: storeURL)

check(store.load() == LinkedPlaylistFolderState(), "missing file loads as empty state")

var saved = LinkedPlaylistFolderState()
saved.folderPath = "/Users/example/Playlists"
saved.folderBookmark = Data([1, 2, 3])
saved.lastSyncDate = Date(timeIntervalSince1970: 1_800_000_000)
saved.lastSyncSummary = "1 files, 1 updated, 0 skipped"
saved.files["A.m3u"] = LinkedPlaylistFileState(
    playlistID: linkedID,
    appliedHash: hash,
    lastMissingCount: 2,
    status: .failed,
    message: "Refused",
    canApplyAnyway: true,
    lastAttempt: Date(timeIntervalSince1970: 1_800_000_100),
    refusedHash: "H1",
    libraryTrackCountAtApply: 42
)

do {
    try store.save(saved)
    check(store.load() == saved, "save then load round-trips the state")
} catch {
    check(false, "save throws \(error)")
}

var unsafeKeys = saved
for key in ["../Escape.m3u", "Sub/Inner.m3u", ".", "..", ".hidden.m3u", ""] {
    unsafeKeys.files[key] = LinkedPlaylistFileState(playlistID: UUID(), appliedHash: hash)
}
do {
    try store.save(unsafeKeys)
    check(store.load().files.keys.sorted() == ["A.m3u"], "load drops record keys that aren't a plain file name")
} catch {
    check(false, "save throws \(error)")
}
check(Logic.isSafeFileKey("Hard Techno.m3u") && !Logic.isSafeFileKey("a/b.m3u") && !Logic.isSafeFileKey("..")
        && !Logic.isSafeFileKey(".") && !Logic.isSafeFileKey(".x.m3u") && !Logic.isSafeFileKey(""),
      "isSafeFileKey accepts a plain name and rejects paths, dot names and empty")

let legacyJSON = """
{"version":1,"files":{"Old.m3u":{"playlistID":"\(linkedID.uuidString)","appliedHash":"h","lastMissingCount":2,
"status":"failed","canApplyAnyway":true}}}
"""
do {
    try Data(legacyJSON.utf8).write(to: storeURL)
    let legacy = store.load().files["Old.m3u"]
    check(legacy?.playlistID == linkedID && legacy?.canApplyAnyway == true
            && legacy?.refusedHash == nil && legacy?.libraryTrackCountAtApply == nil,
          "state from an earlier build decodes with the new fields as nil")
} catch {
    check(false, "could not write legacy fixture \(error)")
}

do {
    try Data("{ not json".utf8).write(to: storeURL)
    check(store.load() == LinkedPlaylistFolderState(), "corrupt file loads as empty state")
} catch {
    check(false, "could not write corrupt fixture \(error)")
}

try? FileManager.default.removeItem(at: storeDir)

print("All \(passed) checks passed")
