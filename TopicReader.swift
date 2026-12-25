// Topics: lanes of subagents a planning chat lays out and runs, read back from disk.
//
//  - Lanes:  <repo>/actions/*.lanes.json = {topic, nodes: [{id, title, actionFile, dependsOn}]}.
//            Waves are computed (topological levels), not stored.
//  - Agents: every lane agent's description starts "[<topic>/<id>] <stage>:"; "[<topic>/*]" is
//            topic-wide (problem set). Its stage (builder/reviewer/verifier/integrator, any "<prefix>-" allowed) is agentType in subagents/agent-<id>.meta.json,
//            which also gives spawnDepth / parentAgentId / finished. Agents nested deeper than 1
//            never show as nodes; their tokens roll up into the lane of their depth-1 ancestor.
//            The tag ties a topic to the chat that spawned it: lanes.json needs no session id.
//  - Verdicts: the last line starting "VERDICT:" in the agent's final report (reviewer SHIP|AMEND,
//            verifier PASS|FAIL|UNREACHABLE); the integrator's report says PUSHED or STOPPED BECAUSE.
//  - Markdown: <repo>/questions/<topic>.md (rows with an empty Answer cell are open),
//            <repo>/learning/problems/<topic>.md ("**Answer (after landing):**" filled vs empty),
//            ~/Library/Application Support/SessionsBoard/rules.md (Status "candidate", Origin "<topic>/…").
//
// All of these are internal or hand-written files: anything missing or malformed reads as empty.

import Foundation

struct ChatRef {
    let id: String          // desktop session id
    let cwd: String
    let subagents: URL      // <transcript dir>/<cli>/subagents
    let alive: Bool         // the chat's Claude process is running
}

final class TopicReader {
    static let stages = ["builder", "reviewer", "verifier", "integrator"]
    static let slowAfter: Double = 45 * 60        // a lane agent unfinished this long needs you
    static let amendLimit = 2
    static let readyAfter: Double = 30 * 60       // dependencies landed but nothing started this long: needs you
    static let staleLanes: Double = 7 * 86400     // a lanes file with no agents anywhere stops alerting after this
    static let tileAgentsFor: Double = 86400      // a chat's finished agents stay listed this long
    static let tileAgentsMax = 30

    struct Agent {
        let id: String, chat: String, file: URL
        var type = "", description = "", depth = 1, parent = "", finished = false
        var topic = "", lane = "", stageText = ""     // from the tag; lane "*" = topic-wide
        var start: Double = 0, end: Double = 0        // epoch seconds; end = its last entry's time
        var began: Double = 0, last: Double = 0       // its own prompt's and last entry's times
        var verdict = "", reason = ""
        var headline = ""                             // one line saying what it did, from its report
        var tokens: Double = 0
        var model = "", calls = 0, lastTool = ""
    }

    private struct MetaCache { var mtime: Date; var agent: Agent }
    private struct FileCache { var mtime: Date; var start: Double; var verdict: String; var reason: String; var headline: String; var began: Double; var last: Double }
    private struct TokCache { var offset: UInt64; var total: Double; var recent: [String: Double]; var calls = 0; var lastTool = ""; var model = "" }
    private var metas: [String: MetaCache] = [:]       // meta.json path
    private var files: [String: FileCache] = [:]       // agent .jsonl path
    private var toks: [String: TokCache] = [:]
    private var parsedCache: [String: (Date, Any)] = [:]   // markdown path -> what was read from it
    private let rulesURL: URL
    private var agentIndex: [String: Agent] = [:]     // last read's agents, for trace lookups
    private let tracer = AgentTracer()

    /// How one agent worked, step by step (see AgentTrace.swift). Nil if the agent isn't known.
    func trace(_ id: String) -> [String: Any]? {
        guard let a = agentIndex[id] else { return nil }
        var t = tracer.trace(a.file, description: a.description, type: a.type, finished: a.finished, tokens: a.tokens)
        t?["id"] = id
        return t
    }
    private let tagRe = try! NSRegularExpression(pattern: #"^\s*\[([A-Za-z0-9._-]+)/([A-Za-z0-9*._-]+)\]\s*([^:]*):?"#)

    init(rulesURL: URL? = nil) {
        self.rulesURL = rulesURL ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/SessionsBoard/rules.md")
    }

    /// Topics from the lanes files under `roots` and the tagged agents of `chats`, plus the cross-chat
    /// "needs you" list and the chats that ran tagged agents (the caller keeps those in later scans
    /// whatever their age). `agents` is each chat's own untagged agents, running first, for its tile
    /// (tagged ones are already on it as lanes). Cheap when nothing changed.
    func read(_ chats: [ChatRef], roots: [String]) -> (topics: [[String: Any]], needs: [[String: Any]], tagged: Set<String>, agents: [String: [[String: Any]]]) {
        let now = Date().timeIntervalSince1970
        var agents: [Agent] = []
        var plain: [Agent] = []                       // untagged, running or finished in the last day
        var aliveOf: [String: Bool] = [:], rootOf: [String: String] = [:]
        for c in chats {
            aliveOf[c.id] = c.alive
            rootOf[c.id] = TopicReader.repoRoot(c.cwd)
            var mine = loadAgents(c)
            // A chat that ran tagged lane agents gets every agent transcript read; any other chat
            // only the recent ones, for its tile.
            let tagged = mine.contains { !$0.topic.isEmpty }
            for i in mine.indices where tagged || recent(mine[i], now: now) { fillFromTranscript(&mine[i]) }
            plain += mine.filter { $0.topic.isEmpty && $0.depth <= 1 && now - $0.last < TopicReader.tileAgentsFor }
            if tagged { agents += mine }
        }
        let byId = Dictionary(agents.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        agentIndex = byId.merging(plain.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let tiles = Dictionary(grouping: plain, by: { $0.chat }).mapValues { list in
            list.sorted { ($0.finished ? 0 : 1, $0.began) > ($1.finished ? 0 : 1, $1.began) }
                .prefix(TopicReader.tileAgentsMax).map { a -> [String: Any] in
                    var r = TopicReader.row(a, alive: aliveOf[a.chat] == true, now: now)
                    // Whole minutes while running, so the page redraws once a minute and not every tick.
                    r["duration"] = a.finished ? a.last - a.began : ((now - a.began) / 60).rounded(.down) * 60
                    r["start"] = a.began * 1000
                    return r
                }
        }

        // Depth-1 ancestor of every agent, for the token roll-up.
        func top(_ a: Agent) -> String {
            var cur = a, hops = 0
            while cur.depth > 1, hops < 6, let p = byId[cur.parent] { cur = p; hops += 1 }
            return cur.id
        }
        var rolled: [String: Double] = [:]
        for a in agents { rolled[top(a), default: 0] += a.tokens }

        // Group tagged depth-1 agents by topic.
        var byTopic: [String: [Agent]] = [:]
        var otherOf: [String: [Agent]] = [:]
        for var a in agents where a.depth <= 1 {
            a.tokens = rolled[a.id] ?? a.tokens
            if a.topic.isEmpty { otherOf[a.chat, default: []].append(a) }
            else { byTopic[a.topic, default: []].append(a) }
        }

        // Every lanes file, so a planned topic shows even before (or long after) its chat was active.
        var lanesOf: [String: (root: String, info: LanesInfo)] = [:]
        for root in Set(roots.map(TopicReader.repoRoot)) where !root.isEmpty {
            for (t, info) in lanes(root: root) where lanesOf[t] == nil || lanesOf[t]!.info.mtime < info.mtime {
                lanesOf[t] = (root, info)
            }
        }

        var topics: [[String: Any]] = []
        var needs: [[String: Any]] = []
        let tagged = Set(byTopic.values.flatMap { $0.map { $0.chat } })
        for topic in Set(byTopic.keys).union(lanesOf.keys) {
            let list = byTopic[topic] ?? []
            var tneeds: [[String: Any]] = []
            let chatsOf = Array(Set(list.map { $0.chat }))
            let alive = chatsOf.contains { aliveOf[$0] == true }
            let lanes = lanesOf[topic]?.info
            let root = lanesOf[topic]?.root ?? chatsOf.compactMap { rootOf[$0] }.first ?? ""
            // A plan nobody ever started and nobody touched for a week: old, not urgent.
            let staleUnstarted = list.isEmpty && now - (lanes?.mtime ?? 0) > TopicReader.staleLanes
            var nodes = lanes?.nodes ?? []
            let laneAgents = list.filter { $0.lane != "*" }
            // Tagged lanes the file doesn't list (or no file): nodes from the tags, no dependencies.
            for id in Set(laneAgents.map { $0.lane }) where !nodes.contains(where: { $0.id == id }) {
                nodes.append(Node(id: id, title: "", actionFile: "", dependsOn: []))
            }
            let waves = TopicReader.waves(nodes)
            nodes.sort { (waves[$0.id] ?? 1, $0.id) < (waves[$1.id] ?? 1, $1.id) }   // dependencies first
            var outNodes: [[String: Any]] = []
            var landed = Set<String>()
            var landedAt: [String: Double] = [:]
            for n in nodes {
                let mine = laneAgents.filter { $0.lane == n.id }.sorted { $0.start < $1.start }
                // Ready since: the last dependency landed, or (no dependencies) the plan was written.
                var readySince: Double? = nil
                let deps = n.dependsOn.filter { id in nodes.contains { $0.id == id } }
                if !staleUnstarted, deps.allSatisfy({ landed.contains($0) }) {
                    readySince = deps.isEmpty ? lanes?.mtime : deps.compactMap { landedAt[$0] }.max()
                }
                let lane = TopicReader.lane(n, mine, root: root, alive: alive, now: now, readySince: readySince)
                if lane["state"] as? String == "landed" { landed.insert(n.id); landedAt[n.id] = lane["landedAt"] as? Double ?? 0 }
                var l = lane; l["wave"] = waves[n.id] ?? 1
                outNodes.append(l)
                for label in lane["needs"] as? [String] ?? [] {
                    tneeds.append(["topic": topic, "lane": n.id, "label": "\(topic)/\(n.id) \(label)", "kind": "lane"])
                }
            }
            let maxWave = waves.values.max() ?? 1
            let current = nodes.filter { !landed.contains($0.id) }.compactMap { waves[$0.id] }.min()
            let q = questions(root: root, topic: topic)
            let p = problems(root: root, topic: topic)
            if q.open > 0 { tneeds.append(["topic": topic, "lane": "", "label": "\(topic): \(q.open) open question\(q.open == 1 ? "" : "s")", "kind": "questions"]) }
            if p.answered > 0 { tneeds.append(["topic": topic, "lane": "", "label": "\(topic): \(p.answered) problem\(p.answered == 1 ? "" : "s") answered", "kind": "problems"]) }
            let last = max(list.map { max($0.end, $0.start) }.max() ?? 0, lanes?.mtime ?? 0)
            // Fully landed and quiet for a week: drop it.
            if current == nil && now - last > 7 * 86400 { continue }
            needs += tneeds
            topics.append([
                "topic": topic, "chats": chatsOf, "root": root, "hasLanesFile": lanes != nil, "lanesFile": lanes?.file ?? "",
                "nodes": outNodes, "waves": maxWave, "wave": current ?? 0, "last": last * 1000,
                "questions": ["open": q.open, "total": q.total],
                "problems": ["answered": p.answered, "total": p.total],
                "rules": rules(topic: topic),
                "topicAgents": list.filter { $0.lane == "*" }.sorted { $0.start > $1.start }
                    .map { TopicReader.row($0, alive: alive, now: now) },
                "other": chatsOf.flatMap { otherOf[$0] ?? [] }.sorted { $0.start > $1.start }.prefix(20)
                    .map { TopicReader.row($0, alive: aliveOf[$0.chat] == true, now: now) },
            ])
        }
        topics.sort { ($0["last"] as? Double ?? 0) > ($1["last"] as? Double ?? 0) }
        return (topics, needs, tagged, tiles)
    }

    private func recent(_ a: Agent, now: Double) -> Bool {
        guard let mt = (try? FileManager.default.attributesOfItem(atPath: a.file.path))?[.modificationDate] as? Date else { return false }
        return now - mt.timeIntervalSince1970 < TopicReader.tileAgentsFor
    }

    // MARK: Lanes

    struct Node { let id, title, actionFile: String; let dependsOn: [String] }

    /// Wave of each node: 1 + the deepest wave among its dependencies (cycles cut).
    static func waves(_ nodes: [Node]) -> [String: Int] {
        let deps = Dictionary(nodes.map { ($0.id, $0.dependsOn) }, uniquingKeysWith: { a, _ in a })
        var memo: [String: Int] = [:]
        func w(_ id: String, _ seen: Set<String>) -> Int {
            if let m = memo[id] { return m }
            if seen.contains(id) { return 1 }
            let d = (deps[id] ?? []).filter { deps[$0] != nil }.map { w($0, seen.union([id])) }.max() ?? 0
            memo[id] = d + 1
            return d + 1
        }
        for n in nodes { _ = w(n.id, []) }
        return memo
    }

    /// One lane: its stage chain, state and anything that needs you.
    static func lane(_ n: Node, _ agents: [Agent], root: String, alive: Bool, now: Double, readySince: Double? = nil) -> [String: Any] {
        func status(_ a: Agent) -> String { TopicReader.status(a, alive: alive) }
        var chain: [[String: Any]] = []
        for s in stages {
            let mine = agents.filter { $0.type == s }
            guard let last = mine.last else { chain.append(["stage": s, "status": "", "rounds": 0]); continue }
            var c: [String: Any] = [
                "stage": s, "status": status(last), "rounds": mine.count, "reason": last.reason,
                "tokens": mine.reduce(0) { $0 + $1.tokens }, "lastTokens": last.tokens,
                "duration": (last.finished ? last.end : now) - last.start,
                "description": last.description,
            ]
            if s == "verifier" && !n.actionFile.isEmpty {
                let slug = ((n.actionFile as NSString).lastPathComponent as NSString).deletingPathExtension
                c["evidence"] = "verify-evidence/\(slug)/"
            }
            chain.append(c)
        }
        let running = agents.contains { !$0.finished && alive }
        let pushed = agents.filter { $0.type == "integrator" && $0.verdict == "PUSHED" }
        let landed = !pushed.isEmpty
        let fails = agents.filter { $0.type == "verifier" && $0.verdict == "FAIL" }.count
        let amends = agents.filter { $0.type == "reviewer" && $0.verdict == "AMEND" }.count

        var needs: [String] = []
        if !landed {
            // A failed round is only yours once nothing else is running for the lane (no auto-retry in flight).
            if !running, let lastDone = agents.filter({ $0.finished }).max(by: { $0.end < $1.end }) {
                switch (lastDone.type, lastDone.verdict) {
                case ("verifier", "FAIL"): needs.append("verifier FAIL ×\(fails)")
                case ("verifier", "UNREACHABLE"): needs.append("verifier UNREACHABLE")
                case ("integrator", "STOPPED"): needs.append("integrator stopped")
                case (let t, "") where gates.contains(t) && now - lastDone.end > readyAfter:
                    needs.append("\(short(t)) ended without a verdict")
                default: break
                }
            }
            if amends > amendLimit { needs.append("reviewer AMEND ×\(amends)") }
            for a in agents where !a.finished && now - a.start > slowAfter {
                needs.append("\(short(a.type)) \(alive ? "running" : "stalled") \(Int((now - a.start) / 60))m")
            }
            if agents.isEmpty, let r = readySince, now - r > readyAfter {
                needs.append("ready, not started \(fmtWait(now - r))")
            }
        }
        let current = agents.last { stages.contains($0.type) } ?? agents.last
        let state = landed ? "landed" : !needs.isEmpty ? "needs" : agents.isEmpty ? "waiting" : "progress"
        return [
            "id": n.id, "title": n.title.isEmpty ? (current.map { stripTag($0.description) } ?? "") : n.title,
            "actionFile": n.actionFile, "dependsOn": n.dependsOn, "state": state, "needs": needs,
            "stage": current.map { short($0.type) } ?? "", "stageStatus": current.map(status) ?? "",
            "chain": chain, "tokens": agents.reduce(0) { $0 + $1.tokens },
            "landedAt": pushed.map { $0.end }.max() ?? 0, "ready": readySince != nil && agents.isEmpty,
            "runs": agents.map { row($0, alive: alive, now: now) },
        ]
    }

    static func fmtWait(_ sec: Double) -> String {
        let m = Int(sec / 60)
        return m < 120 ? "\(m)m" : m < 48 * 60 ? "\(m / 60)h" : "\(m / 1440)d"
    }

    /// Reviewer, verifier and integrator must end with a verdict; one that doesn't (e.g. it ended its
    /// turn "waiting for the test run") didn't finish its job.
    static let gates: Set<String> = ["reviewer", "verifier", "integrator"]
    static func status(_ a: Agent, alive: Bool) -> String {
        if !a.finished { return alive ? "running" : "stopped" }
        if !a.verdict.isEmpty { return a.verdict }
        return gates.contains(a.type) ? "no verdict" : "done"
    }

    static func short(_ type: String) -> String { type }

    /// The lane stage of an agent type: "builder" or any "<prefix>-builder" (e.g. "myteam-builder")
    /// both read as "builder", so the board works with whatever agent names your workflow uses.
    static func stage(_ type: String) -> String {
        stages.first { type == $0 || type.hasSuffix("-" + $0) } ?? type
    }

    static func stripTag(_ d: String) -> String {
        guard d.hasPrefix("["), let close = d.firstIndex(of: "]") else { return d }
        var rest = d[d.index(after: close)...].trimmingCharacters(in: .whitespaces)
        if let colon = rest.firstIndex(of: ":"), rest.distance(from: rest.startIndex, to: colon) < 24 {
            rest = rest[rest.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return rest
    }

    static func row(_ a: Agent, alive: Bool, now: Double) -> [String: Any] {
        [
            "id": a.id, "headline": a.headline,
            "description": a.lane == "*" ? stripTag(a.description) : a.description,
            "stage": a.stageText.isEmpty ? short(a.type) : a.stageText, "type": a.type,
            "status": status(a, alive: alive), "model": a.model, "calls": a.calls, "lastTool": a.lastTool,
            "tokens": a.tokens, "duration": (a.finished ? a.end : now) - a.start, "start": a.start * 1000,
        ]
    }

    struct LanesInfo { let nodes: [Node]; let file: String; let mtime: Double }
    private var lanesCache: [String: (Date, [String: LanesInfo])] = [:]   // actions dir

    /// Every <root>/actions/*.lanes.json, by topic; the newest file wins for a topic.
    private func lanes(root: String) -> [String: LanesInfo] {
        let dir = URL(fileURLWithPath: root).appendingPathComponent("actions")
        let fm = FileManager.default
        let names = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasSuffix(".lanes.json") }
        let newest = names.compactMap { (try? fm.attributesOfItem(atPath: dir.appendingPathComponent($0).path))?[.modificationDate] as? Date }.max() ?? .distantPast
        let stamp = newest.addingTimeInterval(Double(names.count) / 1000)   // a removed file changes the count
        if let (m, map) = lanesCache[dir.path], m == stamp { return map }
        var map: [String: LanesInfo] = [:]
        for n in names.sorted() {
            let f = dir.appendingPathComponent(n)
            let mt = ((try? fm.attributesOfItem(atPath: f.path))?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            guard let d = try? Data(contentsOf: f),
                  let j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
                  let t = j["topic"] as? String else { continue }
            let nodes = (j["nodes"] as? [[String: Any]] ?? []).compactMap { x -> Node? in
                guard let id = x["id"] as? String else { return nil }
                return Node(id: id, title: x["title"] as? String ?? "", actionFile: x["actionFile"] as? String ?? "",
                            dependsOn: x["dependsOn"] as? [String] ?? [])
            }
            // The plan's own "updated" time, if it has one, outlives a clone or a copy.
            let age = (j["updated"] as? String).flatMap { ISO8601DateFormatter().date(from: $0)?.timeIntervalSince1970 } ?? mt
            if let old = map[t], old.mtime > age { continue }
            map[t] = LanesInfo(nodes: nodes, file: "actions/\(n)", mtime: age)
        }
        lanesCache[dir.path] = (stamp, map)
        return map
    }

    /// A worktree under <repo>/.claude/worktrees/<name> reads the repo's own actions/questions.
    static func repoRoot(_ cwd: String) -> String {
        if let r = cwd.range(of: "/.claude/worktrees/") { return String(cwd[..<r.lowerBound]) }
        return cwd
    }

    // MARK: Agents

    private func loadAgents(_ c: ChatRef) -> [Agent] {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: c.subagents.path)) ?? []
        var out: [Agent] = []
        for n in names where n.hasSuffix(".meta.json") {
            let metaURL = c.subagents.appendingPathComponent(n)
            let id = String(n.dropFirst("agent-".count).dropLast(".meta.json".count))
            let jsonl = c.subagents.appendingPathComponent("agent-\(id).jsonl")
            guard let mm = (try? fm.attributesOfItem(atPath: metaURL.path))?[.modificationDate] as? Date else { continue }
            var a: Agent
            if let m = metas[metaURL.path], m.mtime == mm { a = m.agent }
            else {
                a = Agent(id: id, chat: c.id, file: jsonl)
                if let d = try? Data(contentsOf: metaURL), let j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] {
                    a.type = TopicReader.stage(j["agentType"] as? String ?? "")
                    a.description = j["description"] as? String ?? ""
                    a.depth = (j["spawnDepth"] as? NSNumber)?.intValue ?? 1
                    a.parent = j["parentAgentId"] as? String ?? ""
                    a.finished = (j["finished"] as? Bool) == true
                    let ns = a.description as NSString
                    if let m = tagRe.firstMatch(in: a.description, range: NSRange(location: 0, length: ns.length)) {
                        a.topic = ns.substring(with: m.range(at: 1))
                        a.lane = ns.substring(with: m.range(at: 2))
                        a.stageText = ns.substring(with: m.range(at: 3)).trimmingCharacters(in: .whitespaces)
                    }
                }
                metas[metaURL.path] = MetaCache(mtime: mm, agent: a)
            }
            out.append(a)
        }
        return out
    }

    /// Start time, end time, final verdict and weighted tokens, from the agent's own transcript.
    private func fillFromTranscript(_ a: inout Agent) {
        let path = a.file.path
        guard let mt = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date else { return }
        if let f = files[path], f.mtime == mt {
            a.start = f.start; a.verdict = f.verdict; a.reason = f.reason; a.headline = f.headline; a.began = f.began; a.last = f.last
        } else {
            var start = files[path]?.start ?? 0
            if start == 0, let head = readChunk(a.file, max: 16 * 1024, fromEnd: false) {
                start = TopicReader.firstTimestamp(head) ?? mt.timeIntervalSince1970
            }
            // An agent's file opens with entries copied from the chat, minutes older than its prompt.
            var began = files[path]?.began ?? 0
            if began == 0 { began = readChunk(a.file, max: 512 * 1024, fromEnd: false).flatMap(TopicReader.firstPromptTime) ?? start }
            var verdict = "", reason = "", headline = ""
            // The last entry's own time: reopening a chat touches its agents' files.
            var last = mt.timeIntervalSince1970
            if a.finished || a.depth == 1, let tail = readChunk(a.file, max: 256 * 1024, fromEnd: true) {
                last = TopicReader.lastTimestamp(tail) ?? last
                let report = TopicReader.finalReport(tail)
                (verdict, reason) = TopicReader.verdict(report, integrator: a.type == "integrator")
                if a.finished { headline = agentHeadline(report, type: a.type) }
            }
            files[path] = FileCache(mtime: mt, start: start, verdict: verdict, reason: reason, headline: headline, began: began, last: last)
            a.began = began; a.last = last; a.start = start; a.verdict = verdict; a.reason = reason; a.headline = headline
        }
        a.end = a.last                                // not the file's date: git and reopening a chat change it
        a.tokens = tokens(a.file)
        if let t = toks[path] { a.calls = t.calls; a.lastTool = t.lastTool; a.model = t.model }
    }

    private static let toolUseTag = Data(#""type":"tool_use""#.utf8)

    /// Weighted tokens in one agent file, read incrementally (same weighting as the chat totals).
    /// The same pass counts its tool calls and notes the last tool and the model.
    private func tokens(_ url: URL) -> Double {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? UInt64 else { return 0 }
        var t = toks[url.path] ?? TokCache(offset: 0, total: 0, recent: [:])
        if size < t.offset { t = TokCache(offset: 0, total: 0, recent: [:]) }
        guard size > t.offset, let h = try? FileHandle(forReadingFrom: url) else { return t.total }
        defer { try? h.close() }
        try? h.seek(toOffset: t.offset)
        guard let data = try? h.read(upToCount: Int(min(size - t.offset, 64 * 1024 * 1024))),
              let lastNL = data.lastIndex(of: 0x0A) else { return t.total }
        for line in data[data.startIndex..<lastNL].split(separator: 0x0A) {
            if line.range(of: TopicReader.toolUseTag) != nil,
               let d = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], d["type"] as? String == "assistant",
               let msg = d["message"] as? [String: Any] {
                if let m = msg["model"] as? String { t.model = m }
                for b in msg["content"] as? [[String: Any]] ?? [] where b["type"] as? String == "tool_use" {
                    t.calls += 1
                    let tool = (b["name"] as? String ?? "").components(separatedBy: "__").last ?? ""
                    if tool != "SubagentHandback" { t.lastTool = tool }   // its report, not work
                }
            }
            guard let u = ChatIndex.usage(from: line) else { continue }
            let before = t.recent[u.id] ?? 0
            if u.weight > before { t.total += u.weight - before; t.recent[u.id] = u.weight }
        }
        if t.recent.count > 64 { t.recent = Dictionary(uniqueKeysWithValues: t.recent.suffix(32).map { ($0.key, $0.value) }) }
        t.offset += UInt64(lastNL - data.startIndex + 1)
        toks[url.path] = t
        return t.total
    }

    static func firstTimestamp(_ text: String) -> Double? {
        guard let r = text.range(of: #""timestamp":"([^"]+)""#, options: .regularExpression) else { return nil }
        let s = text[r].dropFirst(13).dropLast()
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: String(s))?.timeIntervalSince1970
    }

    static func firstPromptTime(_ text: String) -> Double? {
        jsonLines(text).first { $0["type"] as? String == "user" }.flatMap { $0["timestamp"] as? String }.flatMap { firstTimestamp("\"timestamp\":\"\($0)\"") }
    }

    static func lastTimestamp(_ text: String) -> Double? {
        guard let r = text.range(of: #""timestamp":""#, options: .backwards) else { return nil }
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: String(text[r.upperBound...].prefix(24)))?.timeIntervalSince1970
    }

    /// The agent's final report: its last text reply, or the message it handed back.
    static func finalReport(_ tail: String) -> String {
        var report = ""
        for d in jsonLines(tail) where (d["type"] as? String) == "assistant" {
            for b in (d["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? [] {
                if b["type"] as? String == "text", let t = b["text"] as? String, !t.isEmpty { report = t }
                if b["type"] as? String == "tool_use", (b["name"] as? String) == "SubagentHandback",
                   let t = (b["input"] as? [String: Any])?["message"] as? String { report = t }
            }
        }
        return report
    }

    static func verdict(_ report: String, integrator: Bool) -> (String, String) {
        var verdict = "", reason = ""
        var pushed = false, stopped: String? = nil
        for raw in report.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "**", with: "")
            if line.hasPrefix("VERDICT:") {
                verdict = line.dropFirst(8).trimmingCharacters(in: .whitespaces)
                    .split(whereSeparator: { !$0.isLetter }).first.map(String.init)?.uppercased() ?? ""
            }
            if integrator {
                if line.hasPrefix("PUSHED") { pushed = true }
                if line.contains("STOPPED BECAUSE") {
                    let why = line.components(separatedBy: "STOPPED BECAUSE").last?
                        .trimmingCharacters(in: CharacterSet(charactersIn: ": ").union(.whitespaces)) ?? ""
                    // The report template always has this line; "n/a" / "none" means it did not stop.
                    let empty = why.isEmpty || ["n/a", "na", "none", "-", "—", "nothing"].contains { why.lowercased().hasPrefix($0) }
                    if !empty { stopped = why }
                }
            }
        }
        if integrator { if let why = stopped { verdict = "STOPPED"; reason = why } else if pushed { verdict = "PUSHED" } }
        return (verdict, String(reason.prefix(160)))
    }

    // MARK: Markdown

    /// `parse` of the file's text, redone only when the file changes; nil if there is no file.
    /// Each path must always be read with the same `parse`.
    private func parsed<T>(_ url: URL, _ parse: (String) -> T) -> T? {
        guard let m = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date else { return nil }
        if let (cm, v) = parsedCache[url.path], cm == m, let t = v as? T { return t }
        let t = parse((try? String(contentsOf: url, encoding: .utf8)) ?? "")
        parsedCache[url.path] = (m, t)
        return t
    }

    static func cells(_ line: String) -> [String] {
        var t = line.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("|") { t.removeFirst() }
        if t.hasSuffix("|") { t.removeLast() }
        return t.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// Rows of every markdown table whose header has all of `columns`, as [column: cell].
    static func tableRows(_ md: String, columns: [String]) -> [[String: String]] {
        var out: [[String: String]] = []
        var header: [String]? = nil
        for raw in md.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("|") else { header = nil; continue }
            let c = cells(line)
            if header == nil {
                let lower = c.map { $0.lowercased() }
                if columns.allSatisfy({ col in lower.contains { $0.hasPrefix(col) } }) { header = lower }
                continue
            }
            if c.allSatisfy({ $0.allSatisfy { "-: ".contains($0) } }) { continue }   // separator row
            var row: [String: String] = [:]
            for (i, h) in header!.enumerated() where i < c.count { row[h] = c[i] }
            out.append(row)
        }
        return out
    }

    private func questions(root: String, topic: String) -> (open: Int, total: Int) {
        guard !root.isEmpty else { return (0, 0) }
        return parsed(URL(fileURLWithPath: root).appendingPathComponent("questions/\(topic).md"), TopicReader.countQuestions) ?? (0, 0)
    }

    private static func countQuestions(_ md: String) -> (open: Int, total: Int) {
        let rows = TopicReader.tableRows(md, columns: ["answer"])
        let open = rows.filter { r in
            let a = r.first { $0.key.hasPrefix("answer") }?.value ?? ""
            return TopicReader.isBlank(a)
        }.count
        return (open, rows.count)
    }

    static func isBlank(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "_*`"))
        return t.isEmpty || ["-", "—", "–", "tbd", "?", "…", "..."].contains(t.lowercased())
    }

    private func problems(root: String, topic: String) -> (answered: Int, total: Int) {
        guard !root.isEmpty else { return (0, 0) }
        return parsed(URL(fileURLWithPath: root).appendingPathComponent("learning/problems/\(topic).md"), TopicReader.countProblems) ?? (0, 0)
    }

    private static func countProblems(_ md: String) -> (answered: Int, total: Int) {
        let marker = "**Answer (after landing):**"
        let lines = md.components(separatedBy: "\n")
        var total = 0, answered = 0
        for (i, l) in lines.enumerated() {
            guard let r = l.range(of: marker) else { continue }
            total += 1
            let after = String(l[r.upperBound...])
            if !TopicReader.isBlank(after) { answered += 1; continue }
            // Nothing on the line: the answer is the next non-blank line, unless that starts the next item.
            if let next = lines[(i + 1)...].first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
                let t = next.trimmingCharacters(in: .whitespaces)
                if !(t.hasPrefix("**") || t.hasPrefix("#") || t.hasPrefix("---") || t.hasPrefix("|")) && !TopicReader.isBlank(t) { answered += 1 }
            }
        }
        return (answered, total)
    }

    private func rules(topic: String) -> [[String: String]] {
        (parsed(rulesURL, TopicReader.candidateRules) ?? []).filter { $0["origin"]!.hasPrefix("\(topic)/") }
    }

    /// Every rule still waiting for a decision, whatever its topic.
    private static func candidateRules(_ md: String) -> [[String: String]] {
        tableRows(md, columns: ["id", "status", "origin"]).compactMap { r in
            let status = (r["status"] ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "`* "))
            let origin = (r["origin"] ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "`* "))
            guard status.lowercased() == "candidate" else { return nil }
            let never = r.first { $0.key.hasPrefix("never") }?.value ?? ""
            return ["id": r["id"] ?? "", "never": never, "origin": origin]
        }
    }
}
