// What the board learns from each chat's CLI transcripts, read incrementally:
//
//  1. Every prompt you typed (main transcript only), for search. Long chats drift: the title
//     and first prompt stop describing them; what you typed along the way does.
//     Claude's replies are left out on purpose: long, and noisy to match.
//  2. Token usage of every Claude reply, the chat's subagents included, in 10-minute buckets,
//     so the board can show what each chat burned in the last hour / 5 hours / today.
//
// Transcripts total hundreds of MB, so the index is persisted and each file is read only from
// the byte offset where the previous read stopped. Cheap byte checks run before any JSON parse.

import Foundation

final class ChatIndex {
    struct FileState: Codable {
        var offset: UInt64
        var recent: [String: Double]      // message id -> weight already counted (one reply spans several lines)
    }
    struct Chat: Codable {
        var prompts: [String] = []
        var buckets: [Int: Double] = [:]  // 10-minute bucket (epoch seconds / 600) -> weighted tokens
    }
    struct Store: Codable {
        var files: [String: FileState] = [:]   // transcript path -> read state
        var chats: [String: Chat] = [:]        // cliSessionId -> data
    }

    static let maxCharsPerChat = 40_000      // keep the first two prompts and the most recent ones
    static let maxPromptChars = 300
    static let hugeLine = 4 * 1024 * 1024    // a line this long is a tool output, never a prompt
    static let bucketSeconds = 600.0
    static let keepDays = 8.0

    private var store = Store()
    private var lowered: [String: (Int, [String])] = [:]
    private let url: URL
    private var dirty = false
    private var lastSave = Date.distantPast

    init() {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/SessionsBoard")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("chat-index-v1.json")
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("prompts-v1.json"))  // superseded
        if let d = try? Data(contentsOf: url), let s = try? JSONDecoder().decode(Store.self, from: d) { store = s }
    }

    // MARK: Reading results

    func prompts(_ cli: String) -> [String] { store.chats[cli]?.prompts ?? [] }

    func promptsLowered(_ cli: String) -> [String] {
        let p = prompts(cli)
        if let (n, l) = lowered[cli], n == p.count { return l }
        let l = p.map { $0.lowercased() }
        lowered[cli] = (p.count, l)
        return l
    }

    /// Weighted tokens the chat used since `since`.
    func usage(_ cli: String, since: Date) -> Double {
        guard let b = store.chats[cli]?.buckets else { return 0 }
        let from = Int(since.timeIntervalSince1970 / ChatIndex.bucketSeconds)
        return b.reduce(0) { $1.key >= from ? $0 + $1.value : $0 }
    }

    // MARK: Indexing

    /// Reads new bytes from each chat's transcript and its subagent transcripts, in the order
    /// given, until about `budget` bytes are read. Returns true once everything is caught up.
    @discardableResult
    func step(_ chats: [(cli: String, url: URL)], budget: Int) -> Bool {
        var left = budget
        let fm = FileManager.default
        for c in chats {
            var files = [(c.url, true)]
            let subDir = c.url.deletingPathExtension().appendingPathComponent("subagents")
            for n in (try? fm.contentsOfDirectory(atPath: subDir.path)) ?? [] where n.hasSuffix(".jsonl") {
                files.append((subDir.appendingPathComponent(n), false))
            }
            for (file, isMain) in files {
                if left <= 0 { return false }
                left -= read(file, cli: c.cli, prompts: isMain, budget: left)
            }
        }
        return true
    }

    /// Reads one file from its saved offset; returns the bytes consumed.
    private func read(_ file: URL, cli: String, prompts wantPrompts: Bool, budget: Int) -> Int {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? UInt64
        else { return 0 }
        var fs = store.files[file.path] ?? FileState(offset: 0, recent: [:])
        var chat = store.chats[cli] ?? Chat()
        if size < fs.offset { fs = FileState(offset: 0, recent: [:]) }   // rewritten
        if size == fs.offset { return 0 }

        guard let h = try? FileHandle(forReadingFrom: file) else { return 0 }
        try? h.seek(toOffset: fs.offset)
        let want = Int(min(size - fs.offset, UInt64(max(budget, ChatIndex.hugeLine))))
        let data = (try? h.read(upToCount: want)) ?? Data()
        try? h.close()
        if data.isEmpty { return 0 }

        guard let lastNL = data.lastIndex(of: 0x0A) else {
            if data.count >= ChatIndex.hugeLine {                // one enormous line: skip past it
                fs.offset += UInt64(data.count); store.files[file.path] = fs; dirty = true
            }
            return data.count
        }
        for line in data[data.startIndex..<lastNL].split(separator: 0x0A) {
            if wantPrompts, let p = ChatIndex.prompt(from: line), p != chat.prompts.last { chat.prompts.append(p) }
            if let u = ChatIndex.usage(from: line) {
                let before = fs.recent[u.id] ?? 0
                if u.weight > before {
                    chat.buckets[u.bucket, default: 0] += u.weight - before
                    fs.recent[u.id] = u.weight
                }
            }
        }
        if fs.recent.count > 64 { fs.recent = Dictionary(uniqueKeysWithValues: fs.recent.suffix(32).map { ($0.key, $0.value) }) }
        fs.offset += UInt64(lastNL - data.startIndex + 1)
        ChatIndex.cap(&chat.prompts)
        let oldest = Int((Date().timeIntervalSince1970 - ChatIndex.keepDays * 86400) / ChatIndex.bucketSeconds)
        chat.buckets = chat.buckets.filter { $0.key >= oldest }
        store.files[file.path] = fs
        store.chats[cli] = chat
        dirty = true
        return data.count
    }

    func save(force: Bool = false) {
        guard dirty, force || Date().timeIntervalSince(lastSave) > 20 else { return }
        if let d = try? JSONEncoder().encode(store) { try? d.write(to: url, options: .atomic) }
        dirty = false
        lastSave = Date()
    }

    // MARK: Line parsing

    private static let userTag = Data(#""type":"user""#.utf8)
    private static let toolResultTag = Data(#""tool_use_id""#.utf8)
    private static let assistantTag = Data(#""type":"assistant""#.utf8)
    private static let usageTag = Data(#""usage":{"#.utf8)
    private static let idRe = try! NSRegularExpression(pattern: #""id":"(msg_[A-Za-z0-9]+)""#)
    private static let tsRe = try! NSRegularExpression(pattern: #""timestamp":"([^"]+)""#)
    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()

    /// Usage of one Claude reply, weighted by what each kind of token costs relative to plain input:
    /// output ×5, cache write ×1.25 (5-minute) or ×2 (1-hour), cache read ×0.1. One number that tracks
    /// what eats the budget. Only the small "usage" object is parsed, not the whole (large) line.
    static func usage(from line: Data) -> (id: String, bucket: Int, weight: Double)? {
        guard line.range(of: assistantTag) != nil, let u0 = line.range(of: usageTag) else { return nil }
        // The usage object: from its "{" to the matching "}".
        var depth = 0, end = u0.upperBound - 1, inString = false, prev: UInt8 = 0
        var i = u0.upperBound - 1
        while i < line.endIndex {
            let b = line[i]
            if inString { if b == 0x22 && prev != 0x5C { inString = false } }
            else if b == 0x22 { inString = true }
            else if b == 0x7B { depth += 1 }
            else if b == 0x7D { depth -= 1; if depth == 0 { end = i; break } }
            prev = b; i += 1
        }
        guard depth == 0,
              let u = (try? JSONSerialization.jsonObject(with: line[(u0.upperBound - 1)...end])) as? [String: Any]
        else { return nil }

        let text = String(decoding: line, as: UTF8.self)
        let ns = text as NSString
        guard let idm = idRe.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let id = ns.substring(with: idm.range(at: 1))
        var at = Date()
        if let tm = tsRe.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
           let d = iso.date(from: ns.substring(with: tm.range(at: 1))) { at = d }

        let n = { (k: String) -> Double in (u[k] as? NSNumber)?.doubleValue ?? 0 }
        var write = n("cache_creation_input_tokens") * 1.25
        if let cc = u["cache_creation"] as? [String: Any] {
            let w5 = (cc["ephemeral_5m_input_tokens"] as? NSNumber)?.doubleValue ?? 0
            let w1h = (cc["ephemeral_1h_input_tokens"] as? NSNumber)?.doubleValue ?? 0
            if w5 + w1h > 0 { write = w5 * 1.25 + w1h * 2 }
        }
        let weight = n("input_tokens") + write + n("cache_read_input_tokens") * 0.1 + n("output_tokens") * 5
        guard weight > 0 else { return nil }
        return (id, Int(at.timeIntervalSince1970 / bucketSeconds), weight)
    }

    /// A prompt you typed, or nil.
    private static func prompt(from line: Data) -> String? {
        guard line.range(of: userTag) != nil, line.range(of: toolResultTag) == nil,
              let d = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              (d["type"] as? String) == "user", (d["isMeta"] as? Bool) != true else { return nil }
        let c = (d["message"] as? [String: Any])?["content"]
        var text = c as? String ?? ""
        if let blocks = c as? [[String: Any]] {
            text = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
                .joined(separator: " ")
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Not things you typed: system reminders, task/agent notifications, slash-command wrappers.
        if text.isEmpty || text.hasPrefix("<") || text.hasPrefix("[SYSTEM") || text.hasPrefix("Caveat:")
            || text.hasPrefix("Another Claude session") || text.hasPrefix("This session is being continued") {
            return nil
        }
        let flat = text.split(whereSeparator: { $0 == "\n" || $0 == "\r" || $0 == "\t" }).joined(separator: " ")
        return String(flat.prefix(maxPromptChars))
    }

    private static func cap(_ p: inout [String]) {
        var total = p.reduce(0) { $0 + $1.count }
        while total > maxCharsPerChat && p.count > 3 { total -= p.remove(at: 2).count }
    }
}
