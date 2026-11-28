// Keyword search over each chat: title, sidebar section, folder, recap, the question it's waiting on,
// background-task names, and every prompt you typed (PromptIndex).
//
// Every word typed must appear somewhere in the chat, at the start of a word:
// "gate" matches "gates" and "gated" but not "aggregate". Ranking: a word in the title counts 3,
// in the recap/folder/tasks 2, in a prompt 1; ties go to the most recent chat.
// When the title doesn't explain the match, the prompt that matched is returned as a snippet.

import Foundation

struct SearchDoc {
    let id: String
    let activity: Double
    let titleL: String
    let metaL: String
    let prompts: [String]
    let promptsL: [String]
}

func searchChats(_ query: String, _ docs: [SearchDoc]) -> [[String: Any]] {
    let words = query.lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init)
    guard !words.isEmpty else { return [] }

    var hits: [(id: String, score: Int, activity: Double, snip: String)] = []
    for d in docs {
        var score = 0
        var allFound = true
        for w in words {
            if hasWord(d.titleL, w) { score += 3 }
            else if hasWord(d.metaL, w) { score += 2 }
            else if d.promptsL.contains(where: { hasWord($0, w) }) { score += 1 }
            else { allFound = false; break }
        }
        guard allFound else { continue }

        // Snippet: the most recent prompt holding the most query words not already in the title.
        var snip = ""
        let missing = words.filter { !hasWord(d.titleL, $0) }
        if !missing.isEmpty {
            var best = -1, bestCount = 0
            for i in d.promptsL.indices.reversed() {
                let n = missing.filter { hasWord(d.promptsL[i], $0) }.count
                if n > bestCount { best = i; bestCount = n }
            }
            if best >= 0 { snip = excerpt(d.prompts[best], around: missing) }
        }
        hits.append((d.id, score, d.activity, snip))
    }
    hits.sort { $0.score != $1.score ? $0.score > $1.score : $0.activity > $1.activity }
    return hits.map { ["id": $0.id, "score": $0.score, "snip": $0.snip] }
}

/// True when `w` occurs in `hay` at the start of a word (hay and w already lowercased).
func hasWord(_ hay: String, _ w: String) -> Bool {
    var from = hay.startIndex
    while let r = hay.range(of: w, range: from..<hay.endIndex) {
        if r.lowerBound == hay.startIndex { return true }
        let before = hay[hay.index(before: r.lowerBound)]
        if !(before.isLetter || before.isNumber) { return true }
        from = hay.index(after: r.lowerBound)
    }
    return false
}

/// ~160 characters of `text` around the first query word found in it.
private func excerpt(_ text: String, around words: [String]) -> String {
    guard let r = words.lazy.compactMap({ text.range(of: $0, options: .caseInsensitive) }).first else {
        return String(text.prefix(160))
    }
    let start = text.index(r.lowerBound, offsetBy: -50, limitedBy: text.startIndex) ?? text.startIndex
    let end = text.index(r.lowerBound, offsetBy: 110, limitedBy: text.endIndex) ?? text.endIndex
    return (start > text.startIndex ? "…" : "") + text[start..<end] + (end < text.endIndex ? "…" : "")
}
