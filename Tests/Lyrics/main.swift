import Foundation
// Plain-text (untimed) .lrc support. Run: swiftc Models/Core/Lyrics.swift Tests/Lyrics/main.swift -o /tmp/lyrics-tests && /tmp/lyrics-tests
var failures = 0
func check(_ ok: Bool, _ name: String) { print((ok ? "PASS " : "FAIL ") + name); if !ok { failures += 1 } }

let plain = "Imma play that acid\n\nHey! You there\r\nWho me?\n"
let p = LyricLine.parsePlainText(from: plain)
check(p.map(\.text) == ["Imma play that acid", "Hey! You there", "Who me?"], "plain text becomes untimed lines, blank lines dropped, CRLF handled")
check(p.allSatisfy { $0.startTime == 0 && $0.endTime == nil }, "plain lines are untimed")
check(!p.hasTimedLyrics, "plain lyrics are not treated as timed")

let tagsOnly = "[ar:Marie Vaunt]\n[ti:That Acid]\n[length: 03:12]\n[by:spotDL]\n"
check(LyricLine.parsePlainText(from: tagsOnly).isEmpty, "LRC header tags alone give no lyrics")

let tagsAndText = "[ar:Someone]\n[ti:Song]\nFirst line\nSecond line\n"
check(LyricLine.parsePlainText(from: tagsAndText).map(\.text) == ["First line", "Second line"], "header tags are skipped, real lines kept")

let bracketLyric = "[Chorus]\nSing it loud\n"
check(LyricLine.parsePlainText(from: bracketLyric).map(\.text) == ["[Chorus]", "Sing it loud"], "section labels like [Chorus] are kept")

let timed = "[00:05.85] Sometimes my words\n[00:11.09] are far from enough\n"
check(LyricLine.parseLRC(from: timed).count == 2, "timed LRC still parses as before")

print(failures == 0 ? "ALL PASS" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)
