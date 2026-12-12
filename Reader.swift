// Reads the Claude desktop app's session files and the CLI transcripts behind them.
// These are the app's own internal files — undocumented, so an app update can rename
// fields. Every session-file field read is in SessionReader.summarize().

import Foundation

// MARK: - Reading Claude's session files

struct Cached {
    let mtime: Date
    let summary: [String: Any]?   // nil for archived / unreadable
}

/// Reads up to `max` bytes from the start or the end of a file without loading all of it.
func readChunk(_ url: URL, max: Int, fromEnd: Bool) -> String? {
    guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
    defer { try? h.close() }
    let size = (try? h.seekToEnd()) ?? 0
    let start = fromEnd && size > UInt64(max) ? size - UInt64(max) : 0
    try? h.seek(toOffset: start)
    guard let data = try? h.read(upToCount: max) else { return nil }
    return String(decoding: data, as: UTF8.self)
}

func jsonLines(_ text: String) -> [[String: Any]] {
    text.split(separator: "\n").compactMap {
        (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
    }
}

/// Finds Claude Code's per-session transcripts under ~/.claude/projects/<project>/<cliSessionId>.jsonl.
/// The project folder name is derived from the cwd, so it is located by listing, refreshed each minute.
final class TranscriptIndex {
    private let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects")
    private var dirFor: [String: URL] = [:]
    private var builtAt = Date.distantPast

    func projectDir(for cli: String) -> URL? {
        if let d = dirFor[cli] { return d }
        if Date().timeIntervalSince(builtAt) > 60 { rebuild() }
        return dirFor[cli]
    }

    private func rebuild() {
        builtAt = Date()
        let fm = FileManager.default
        for p in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            for name in (try? fm.contentsOfDirectory(atPath: p.path)) ?? [] {
                let id = name.hasSuffix(".jsonl") ? String(name.dropLast(6)) : name
                if id.count == 36, id.contains("-") { dirFor[id] = p }
            }
        }
    }
}

final class SessionReader {
    private let root: URL
    private var cache: [String: Cached] = [:]            // session file path -> parsed summary
    private let transcripts = TranscriptIndex()
    struct TranscriptState {
        var live: [String] = []          // background tasks still in flight
        var turnOpen = false
        var pendingTool = ""             // a main-chain tool call with no result yet (latest one)
        var pendingAt: Double = 0        // when the oldest unanswered call was made (epoch s)
        var mtime: Double = 0            // when the transcript last changed (epoch s)
        var ctx: Double = 0              // context tokens the latest reply was given
    }
    private var bgCache: [String: (Date, TranscriptState)] = [:]  // transcript path -> (mtime, state)

    init() {
        root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Claude/claude-code-sessions")
    }

    /// All non-archived sessions, newest activity first. Re-parses only files whose mtime moved.
    func scan() -> [[String: Any]] {
        loadSections()
        let fm = FileManager.default
        var seen = Set<String>()
        var out: [[String: Any]] = []
        for acct in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            for org in (try? fm.contentsOfDirectory(at: acct, includingPropertiesForKeys: nil)) ?? [] {
                let files = (try? fm.contentsOfDirectory(at: org, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
                for f in files where f.lastPathComponent.hasPrefix("local_") && f.pathExtension == "json" {
                    let path = f.path
                    seen.insert(path)
                    let mtime = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    var s: [String: Any]?
                    if let c = cache[path], c.mtime == mtime {
                        s = c.summary
                    } else {
                        s = summarize(f)
                        cache[path] = Cached(mtime: mtime, summary: s)
                    }
                    if let s = s { out.append(enrich(s)) }
                }
            }
        }
        cache = cache.filter { seen.contains($0.key) }
        // Sub-chats aren't filed in a section of their own; show their parent's (up the chain).
        let byId = Dictionary(out.map { ($0["id"] as? String ?? "", $0) }, uniquingKeysWith: { a, _ in a })
        for i in out.indices where (out[i]["section"] as? String ?? "").isEmpty {
            var p = out[i]["parent"] as? String ?? "", hops = 0
            while !p.isEmpty, hops < 5, let ps = byId[p] {
                if let sec = ps["section"] as? String, !sec.isEmpty { out[i]["section"] = sec; break }
                p = ps["parent"] as? String ?? ""; hops += 1
            }
        }
        return out.sorted { ($0["activity"] as? Double ?? 0) > ($1["activity"] as? Double ?? 0) }
    }

    // Sidebar sections ("Bugs", "Ideas"…): the app keeps them in its config file under
    // preferences.epitaxyPrefs["dframe-group-scopes"][<account>/<org>], as `groups` [{id, name}]
    // and `assignments` {"code:<sessionId>": groupId}. Re-read only when the file changes.
    private var sectionOf: [String: String] = [:]
    private var sectionsMtime = Date.distantPast

    private func loadSections() {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Claude/claude_desktop_config.json")
        guard let m = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
              m != sectionsMtime else { return }
        sectionsMtime = m
        guard let data = try? Data(contentsOf: url),
              let d = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let prefs = (d["preferences"] as? [String: Any])?["epitaxyPrefs"] as? [String: Any],
              let scopes = prefs["dframe-group-scopes"] as? [String: Any] else { return }
        var out: [String: String] = [:]
        for case let scope as [String: Any] in scopes.values {
            var name: [String: String] = [:]
            for case let g as [String: Any] in scope["groups"] as? [Any] ?? [] {
                if let id = g["id"] as? String, let n = g["name"] as? String { name[id] = n }
            }
            for (key, gid) in scope["assignments"] as? [String: Any] ?? [:] where key.hasPrefix("code:") {
                if let gid = gid as? String, let n = name[gid] { out[String(key.dropFirst(5))] = n }
            }
        }
        sectionOf = out
    }

    /// The CLI transcript behind a desktop session, if found.
    func transcriptURL(_ cli: String) -> URL? {
        guard !cli.isEmpty, let dir = transcripts.projectDir(for: cli) else { return nil }
        return dir.appendingPathComponent("\(cli).jsonl")
    }

    /// Adds live background work (async agents, background shells, monitors) from the transcript,
    /// for sessions touched in the last 12h. Keeps "cli" so the prompt index can find the transcript.
    private func enrich(_ base: [String: Any]) -> [String: Any] {
        var s = base
        s["section"] = sectionOf[s["id"] as? String ?? ""] ?? ""
        s["background"] = [String]()
        let activity = s["activity"] as? Double ?? 0
        guard Date().timeIntervalSince1970 * 1000 - activity < 12 * 3600 * 1000,
              let url = transcriptURL(s["cli"] as? String ?? "") else { return s }
        let t = transcriptState(url)
        s["background"] = t.live
        s["turnOpen"] = t.turnOpen
        if t.turnOpen && !t.pendingTool.isEmpty {
            s["pendingTool"] = t.pendingTool; s["pendingAt"] = t.pendingAt; s["transcriptAt"] = t.mtime
        }
        s["ctx"] = t.ctx
        return s
    }

    /// Whether the transcript's last turn is still in flight, from its last turn-relevant entry:
    /// a prompt, a task notification or a tool result opens (or continues) a turn; a reply that
    /// ends the turn, a stop hook summary, or an interrupt closes it. A pending AskUserQuestion /
    /// ExitPlanMode is waiting on you, not working. Catches turns the desktop app never stamps,
    /// e.g. one a background task's notification started.
    private static func turnOpen(_ d: [String: Any], _ open: Bool) -> Bool {
        let msg = d["message"] as? [String: Any]
        switch d["type"] as? String {
        case "user":
            if (d["isMeta"] as? Bool) == true { return open }
            let c = msg?["content"]
            let blocks = c as? [[String: Any]] ?? []
            if blocks.contains(where: { $0["type"] as? String == "tool_result" }) { return true }
            let text = (c as? String) ?? blocks.compactMap { $0["text"] as? String }.joined()
            if text.hasPrefix("[Request interrupted") { return false }
            if text.hasPrefix("<local-command") || text.hasPrefix("<command-") { return open }
            return text.isEmpty ? open : true
        case "assistant":
            switch msg?["stop_reason"] as? String {
            case "end_turn", "stop_sequence", "max_tokens", "refusal": return false
            case "tool_use":
                let names = (msg?["content"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
                return !names.contains(where: { $0 == "AskUserQuestion" || $0 == "ExitPlanMode" })
            default: return true
            }
        case "system":
            return (d["subtype"] as? String) == "stop_hook_summary" ? false : open
        default:
            return open
        }
    }

    /// Background work still in flight in the main transcript: an async Agent, a Bash with
    /// run_in_background, or a Monitor, whose tool call has no <task-notification> with a final
    /// <status> yet, no TaskStop of its task id, and (for a Monitor) not past its expiry.
    /// Launch and finish are matched by tool-use id or task id. Launches older than 6h are
    /// ignored (if the app quit, the task died without a notification).
    /// Also the main-chain tool calls still waiting for their result, so the board can tell a chat
    /// stuck on a permission prompt from one that is working (see AppDelegate.awaitingPermission).
    private func transcriptState(_ url: URL) -> TranscriptState {
        guard let mtime = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        else { return TranscriptState() }
        if let (m, cached) = bgCache[url.path], m == mtime {
            var c = cached
            c.turnOpen = c.turnOpen && Date().timeIntervalSince(m) < 6 * 3600
            return c
        }
        guard let tail = readChunk(url, max: 1024 * 1024, fromEnd: true) else { return TranscriptState() }
        var open = false
        var pending: [String: (name: String, at: Double)] = [:]   // tool-use id -> tool, call time
        var ctx: Double = 0

        var launched: [(id: String, name: String, desc: String, at: Date)] = []
        var confirmed = Set<String>()
        var taskIdOf: [String: String] = [:]       // tool-use id -> task id the tool result names
        var expiresAt: [String: Date] = [:]        // tool-use id -> Monitor expiry
        var finished = Set<String>()               // tool-use ids and task ids that ended
        let taskRe = try! NSRegularExpression(pattern: #"(?:with ID: |agentId: |\(task )([A-Za-z0-9]+)"#)
        let expRe = try! NSRegularExpression(pattern: #"expires in (\d+)m"#)
        func first(_ re: NSRegularExpression, _ text: String) -> String? {
            let ns = text as NSString
            guard let m = re.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
            return ns.substring(with: m.range(at: 1))
        }
        let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for d in jsonLines(tail) {
            let blocks = (d["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
            let at = (d["timestamp"] as? String).flatMap { iso.date(from: $0) } ?? .distantPast
            if (d["isSidechain"] as? Bool) != true {
                open = SessionReader.turnOpen(d, open)
                if !open { pending.removeAll() }
                // Context in use = everything the latest reply was given: input + cache write + cache read.
                // A compaction resets it to its post-compaction size until the next reply.
                if (d["type"] as? String) == "assistant", let u = (d["message"] as? [String: Any])?["usage"] as? [String: Any] {
                    let n = { (k: String) in (u[k] as? NSNumber)?.doubleValue ?? 0 }
                    let c = n("input_tokens") + n("cache_creation_input_tokens") + n("cache_read_input_tokens")
                    if c > 0 { ctx = c }
                } else if (d["subtype"] as? String) == "compact_boundary",
                          let post = ((d["compactMetadata"] as? [String: Any])?["postTokens"] as? NSNumber)?.doubleValue {
                    ctx = post
                }
                for b in blocks {
                    if (b["type"] as? String) == "tool_use", let id = b["id"] as? String {
                        pending[id] = (b["name"] as? String ?? "", at.timeIntervalSince1970)
                    } else if (b["type"] as? String) == "tool_result", let id = b["tool_use_id"] as? String {
                        pending[id] = nil
                    }
                }
            }
            for b in blocks {
                if (b["type"] as? String) == "tool_use", let id = b["id"] as? String, let name = b["name"] as? String {
                    let input = b["input"] as? [String: Any] ?? [:]
                    let bg = name == "Monitor" || name == "Agent"
                        || (name == "Bash" && (input["run_in_background"] as? Bool) == true)
                    if bg { launched.append((id, name, input["description"] as? String ?? name, at)) }
                    if name == "TaskStop", let t = input["task_id"] as? String { finished.insert(t) }
                } else if (b["type"] as? String) == "tool_result", let id = b["tool_use_id"] as? String,
                          (b["is_error"] as? Bool) != true {
                    let text = "\(b["content"] ?? "")"
                    if text.contains("Async agent launched") || text.contains("running in background")
                        || text.contains("Monitor started") {
                        confirmed.insert(id)
                        if let t = first(taskRe, text) { taskIdOf[id] = t }
                        if let mins = first(expRe, text).flatMap(Double.init) {
                            expiresAt[id] = at.addingTimeInterval(mins * 60)
                        }
                    }
                }
            }
        }
        // Finished: a notification naming the task id or the tool-use id with a status other than running.
        let re = try! NSRegularExpression(
            pattern: #"<task-id>([A-Za-z0-9]+)</task-id>(?:.{0,400}?<tool-use-id>(toolu_[A-Za-z0-9]+)</tool-use-id>)?.{0,800}?<status>([a-z_]+)</status>"#,
            options: [.dotMatchesLineSeparators])
        let ns = tail as NSString
        for m in re.matches(in: tail, range: NSRange(location: 0, length: ns.length)) where ns.substring(with: m.range(at: 3)) != "running" {
            finished.insert(ns.substring(with: m.range(at: 1)))
            if m.range(at: 2).location != NSNotFound { finished.insert(ns.substring(with: m.range(at: 2))) }
        }
        let now = Date()
        let live = launched
            .filter { l in
                confirmed.contains(l.id) && !finished.contains(l.id)
                    && !(taskIdOf[l.id].map { finished.contains($0) } ?? false)
                    && (expiresAt[l.id].map { now < $0 } ?? true)       // a Monitor past its expiry has ended
                    && now.timeIntervalSince(l.at) < 6 * 3600
            }
            .map { $0.desc }
        // Stale guard: an open turn whose transcript hasn't moved in 6h is a dead one.
        if now.timeIntervalSince(mtime) > 6 * 3600 { open = false }
        var st = TranscriptState(live: live, turnOpen: open, mtime: mtime.timeIntervalSince1970, ctx: ctx)
        if open, let latest = pending.values.max(by: { $0.at < $1.at }) {
            st.pendingTool = latest.name
            st.pendingAt = pending.values.map(\.at).min() ?? latest.at
        }
        bgCache[url.path] = (mtime, st)
        return st
    }

    private func summarize(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url),
              let d = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let id = d["sessionId"] as? String else { return nil }
        if (d["isArchived"] as? Bool) == true { return nil }

        let num = { (k: String) -> Double in (d[k] as? NSNumber)?.doubleValue ?? 0 }
        let activity = num("lastActivityAt")
        let focused = num("lastFocusedAt")
        let userFrame = num("latestUserFrameAt")
        let turnEdge = num("lastTurnEdgeAt")
        let nowMs = Date().timeIntervalSince1970 * 1000

        // Blue dot: something happened after you last had the session on screen.
        let unread = activity > focused + 1000

        // Running: the app stamps lastTurnEdgeAt when a turn starts (≈ the user's message)
        // and again when it ends. An edge still sitting on the user frame = turn in flight.
        // Stale guard: a crash or quit can leave a start edge with no end edge forever,
        // so a turn that started more than 6h ago is not treated as running.
        // NOTE: this is the main turn only. Background work is found in enrich().
        let running = turnEdge > 0 && userFrame > 0 && (turnEdge - userFrame) < 2000
            && (nowMs - turnEdge) < 6 * 3600 * 1000

        // The app's own post-turn summary, only if it describes the latest reply.
        var category = ""
        var needsAction = ""
        var detail = ""
        if let p = d["postTurnSummary"] as? [String: Any],
           (d["postTurnSummaryFor"] as? String) == (d["lastAssistantUuid"] as? String) {
            category = p["status_category"] as? String ?? ""
            needsAction = p["needs_action"] as? String ?? ""
            detail = p["status_detail"] as? String ?? ""
        }
        if let w = d["turnWrapUp"] as? [String: Any], let desc = w["description"] as? String, !desc.isEmpty {
            detail = desc
        }

        // Sub-chats: a side session or fork records the chat it came from.
        let spawned = d["spawnedFrom"] as? [String: Any]
        let parent = (spawned?["sessionId"] as? String) ?? (d["forkedFromSessionId"] as? String) ?? ""
        let isFork = (spawned?["userFork"] as? Bool) == true || (spawned == nil && d["forkedFromSessionId"] != nil)

        let cwd = d["cwd"] as? String ?? ""
        return [
            "parent": parent,
            "fork": isFork,
            "id": id,
            "cli": d["cliSessionId"] as? String ?? "",
            "title": (d["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Untitled",
            "folder": (cwd as NSString).lastPathComponent,
            "cwd": cwd,
            "activity": activity,
            "focused": focused,
            "unread": unread,
            "running": running,
            "turnStart": running ? turnEdge : 0,
            "category": category,
            "needsAction": needsAction,
            "detail": detail,
        ]
    }
}

