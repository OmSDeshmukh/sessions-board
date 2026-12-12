// How one agent worked: every tool call it made, in order, sorted by what the call was *for*.
//
// Tool names alone say little: a reviewer's run can be 13 × Bash. So each call gets a kind from
// its tool and, for shell commands, from the command itself (grep = search, mvnw test = test,
// sed -i = edit…). From the steps come a mix (how many of each kind), phases (runs of the same
// kind over time) and a few facts (test runs, errors, resumes).
//
// Read from the agent's own transcript, cached by file mtime, so a running agent's trace updates
// as it writes. No model calls.

import Foundation

final class AgentTracer {
    private var cache: [String: (Date, [String: Any])] = [:]

    func trace(_ file: URL, description: String, type: String, finished: Bool, tokens: Double) -> [String: Any]? {
        guard let mt = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
        else { return nil }
        if let (m, t) = cache[file.path], m == mt {
            var t = t; t["tokens"] = tokens; t["running"] = !finished; return t
        }
        guard let data = try? Data(contentsOf: file) else { return nil }
        var t = AgentTracer.build(String(decoding: data, as: UTF8.self))
        t["description"] = description; t["type"] = type
        cache[file.path] = (mt, t)
        if cache.count > 40 { cache.removeAll() }
        t["tokens"] = tokens; t["running"] = !finished
        return t
    }

    // MARK: Building the trace

    static func build(_ text: String) -> [String: Any] {
        let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var t0: Double? = nil, last: Double = 0
        var steps: [[String: Any]] = []
        var index: [String: Int] = [:]          // tool_use id -> step index, to attach its result
        var userTurns = 0, resumes = 0

        for d in jsonLines(text) {
            guard let ts = (d["timestamp"] as? String).flatMap({ iso.date(from: $0) })?.timeIntervalSince1970 else { continue }
            if t0 == nil { t0 = ts }
            let at = ts - t0!
            last = max(last, at)
            let msg = d["message"] as? [String: Any]
            let blocks = msg?["content"] as? [[String: Any]] ?? []
            switch d["type"] as? String {
            case "assistant":
                for b in blocks {
                    if b["type"] as? String == "text", let s = b["text"] as? String {
                        let flat = s.split(whereSeparator: { $0.isNewline }).joined(separator: " ").trimmingCharacters(in: .whitespaces)
                        if !flat.isEmpty { steps.append(["t": at, "kind": "say", "label": String(flat.prefix(220))]) }
                    }
                    guard b["type"] as? String == "tool_use", let name = b["name"] as? String else { continue }
                    let input = b["input"] as? [String: Any] ?? [:]
                    let (kind, label, detail) = describe(name, input)
                    if let id = b["id"] as? String { index[id] = steps.count }
                    steps.append(["t": at, "kind": kind, "tool": name, "label": label, "detail": detail])
                }
            case "user":
                let results = blocks.filter { $0["type"] as? String == "tool_result" }
                for r in results {
                    guard let id = r["tool_use_id"] as? String, let i = index[id] else { continue }
                    let c = r["content"]
                    let body = (c as? String) ?? (c as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
                    steps[i]["err"] = (r["is_error"] as? Bool) == true
                    steps[i]["lines"] = body.isEmpty ? 0 : body.split(separator: "\n", omittingEmptySubsequences: false).count
                    steps[i]["end"] = at
                }
                // A message that isn't a tool result: the brief (first one), or the caller resuming it.
                if results.isEmpty && (d["isMeta"] as? Bool) != true {
                    userTurns += 1
                    if userTurns > 1 { resumes += 1; steps.append(["t": at, "kind": "resume", "label": "Resumed by its caller"]) }
                }
            default: break
            }
        }

        // Mix and phases over tool calls only (narration and resumes aren't work).
        let calls = steps.filter { !["say", "resume"].contains($0["kind"] as? String ?? "") }
        var mix: [String: Int] = [:]
        for s in calls { mix[s["kind"] as! String, default: 0] += 1 }
        var phases: [[String: Any]] = []
        for (i, s) in calls.enumerated() {
            let k = s["kind"] as! String, from = s["t"] as! Double
            // A call lasts until its result; the thinking gap after it counts too, unless the gap is long
            // (> 2 min) or the agent had handed back: then it was idle, and the bar stays empty.
            let end = (s["end"] as? Double) ?? from
            let next = i + 1 < calls.count ? (calls[i + 1]["t"] as! Double) : end
            let to = (k == "handback" || next - end > 120) ? end : max(end, next)
            if var p = phases.last, p["kind"] as? String == k, (p["to"] as! Double) >= from - 1 { p["to"] = to; phases[phases.count - 1] = p }
            else { phases.append(["kind": k, "from": from, "to": to]) }
        }
        return [
            "steps": steps, "calls": calls.count, "duration": last,
            "mix": mix.sorted { $0.value > $1.value }.map { ["kind": $0.key, "n": $0.value] },
            "phases": phases, "resumes": resumes,
            "errors": calls.filter { ($0["err"] as? Bool) == true }.count,
            "tests": mix["test"] ?? 0, "start": (t0 ?? 0) * 1000,
        ]
    }

    // MARK: One call → (kind, short label, full detail)

    static func describe(_ tool: String, _ i: [String: Any]) -> (String, String, String) {
        let path = short(i["file_path"] as? String ?? i["path"] as? String ?? "")
        switch tool {
        case "Read": return ("read", "Read \(path)", "")
        case "Edit", "MultiEdit", "NotebookEdit": return ("edit", "Edited \(path)", "")
        case "Write": return ("edit", "Wrote \(path)", "")
        case "Grep": return ("search", "Searched for \(i["pattern"] as? String ?? "")\(path.isEmpty ? "" : " in \(path)")", "")
        case "Glob": return ("search", "Listed \(i["pattern"] as? String ?? "")", "")
        case "Monitor": return ("wait", "Waited: \(i["description"] as? String ?? "monitor")", i["command"] as? String ?? "")
        case "Agent", "Task": return ("delegate", "Delegated: \(i["description"] as? String ?? "")", "")
        case "SubagentHandback": return ("handback", "Handed back its report", "")
        case "WebFetch", "WebSearch": return ("web", "\(tool): \(i["url"] as? String ?? i["query"] as? String ?? "")", "")
        case "Bash":
            let cmd = i["command"] as? String ?? ""
            let kind = bashKind(cmd)
            let desc = (i["description"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            let label = desc.isEmpty ? String(stripCd(cmd).prefix(110)) : desc
            return (kind, label, String(short(cmd).prefix(600)))
        default: return ("other", tool, "")
        }
    }

    /// What a shell command is for. First match wins, most specific first.
    static func bashKind(_ c: String) -> String {
        let rules: [(String, String)] = [
            ("edit", #"sed -i|perl -pi|\bcat\s*>|\btee\b|apply_patch|git apply|python3? - <<|>\s*\S+\.(java|kt|ts|tsx|js|sql|md|json|ya?ml|xml)\b"#),
            ("test", #"mvnw[^|;&]*(test|verify)|-Dtest=|npm (run )?test|node --test|surefire|jest|vitest|pytest|playwright"#),
            ("build", #"npm run (build|lint)|\btsc\b|eslint|mvnw[^|;&]*(compile|package)|gradle"#),
            ("wait", #"^\s*(until|while|sleep)\b"#),
            ("git", #"(^|[;&|]\s*)git\b"#),
            ("search", #"\bgrep\b|\brg\b|\bfind\b|\bag\b"#),
            ("read", #"\bcat\b|sed -n|\bhead\b|\btail\b|\bls\b|\bwc\b|\bjq\b"#),
        ]
        for (k, p) in rules where c.range(of: p, options: .regularExpression) != nil { return k }
        return "other"
    }

    /// "cd <dir> && cmd" → "cmd", paths shortened, whitespace collapsed.
    static func stripCd(_ c: String) -> String {
        var s = short(c).split(whereSeparator: { $0.isNewline }).joined(separator: " ")
        while let r = s.range(of: #"^\s*cd\s+\S+\s*(&&|;)\s*"#, options: .regularExpression) { s.removeSubrange(r) }
        return s.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
    }

    static func short(_ s: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return s.replacingOccurrences(of: home + "/", with: "~/")
    }
}

/// One line saying what a lane agent did, from the fixed sections its report already has.
func agentHeadline(_ report: String, type: String) -> String {
    let lines = report.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
    let body = lines.map { $0.replacingOccurrences(of: "**", with: "") }
    func after(_ prefix: String) -> String? {
        guard let i = body.firstIndex(where: { $0.hasPrefix(prefix) }) else { return nil }
        var v = body[i].dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
        if v.count < 12, i + 1 < body.count {         // "VERIFY: pass." → take the first detail line too
            let next = body[(i + 1)...].first { !$0.isEmpty } ?? ""
            v += " " + next.trimmingCharacters(in: CharacterSet(charactersIn: "-• "))
        }
        return v
    }
    var parts: [String] = []
    switch type {
    case "builder":
        if let r = report.range(of: #"Amendment \d+ applied"#, options: .regularExpression) { parts.append(String(report[r])) }
        if let v = after("VERIFY:") { parts.append("verify " + v) }
        let wts = Set(body.compactMap { l -> String? in
            guard let r = l.range(of: #"\.wt-[A-Za-z0-9._-]+"#, options: .regularExpression) else { return nil }
            return String(l[r])
        }).count
        if wts > 0 { parts.append("\(wts) worktree\(wts == 1 ? "" : "s")") }
    case "reviewer":
        // Items are "PASS …", and anything else is a problem: FAIL, WRONG, MISSING, PARTIAL…
        let bad = ["FAIL", "WRONG", "MISSING", "PARTIAL", "GAP", "BROKEN"]
        let pass = body.filter { $0.hasPrefix("PASS") }.count
        let fail = body.filter { l in bad.contains { l.hasPrefix($0 + " ") || l.hasPrefix($0 + "\t") } }
        if pass + fail.count > 0 { parts.append("\(pass) spec item\(pass == 1 ? "" : "s") pass, \(fail.count) not") }
        if let f = fail.first {
            let word = bad.first { f.hasPrefix($0) } ?? ""
            parts.append(word.lowercased() + ": " + f.dropFirst(word.count).trimmingCharacters(in: .whitespaces))
        }
    case "verifier":
        if let v = after("UNREACHABLE:") { parts.append(v) }
        else if let j = after("JOURNEYS:") { parts.append(j) }
        if let e = after("EVIDENCE:"), !e.lowercased().hasPrefix("none") { parts.append("evidence " + e) }
    case "integrator":
        for l in body where l.hasPrefix("PUSHED") {
            let f = l.dropFirst(6).trimmingCharacters(in: CharacterSet(charactersIn: ": "))
                .split(separator: " ").filter { !$0.hasPrefix("(") && $0 != "full:" }
            // "<repo> <branch> <a..b>" → "repo a..b"
            let repo = f.first.map(String.init) ?? ""
            let range = f.first { $0.contains("..") }.map(String.init) ?? ""
            parts.append("\(repo) \(range)".trimmingCharacters(in: .whitespaces))
        }
        if let s = after("STOPPED BECAUSE:"), !["n/a", "none", "-", "—"].contains(where: { s.lowercased().hasPrefix($0) }) {
            parts.append("stopped: " + s)
        }
    default: break
    }
    if parts.isEmpty, let first = body.first(where: { !$0.isEmpty && !$0.hasPrefix("VERDICT") }) {
        parts.append(first.trimmingCharacters(in: CharacterSet(charactersIn: "#* ")))
    }
    return String(parts.joined(separator: " · ").prefix(180))
}
