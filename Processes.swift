// Play / pause for chats, by freezing the chat's Claude process.
//
// Each desktop chat runs as its own `claude` process. SIGSTOP freezes it where it is: no more
// model calls, so no more tokens (its in-process subagents freeze with it). SIGCONT resumes it
// exactly where it was. Only the Claude process itself is frozen, not the commands it started
// (tests, deploy watchers), so those finish on their own instead of hanging mid-way.
//
// Known effects: a reply being streamed at the moment of pause usually fails and is retried on
// resume; a long pause may make the Claude app show the chat as stuck. Quitting the board
// resumes everything it paused, so nothing is left frozen behind your back.
//
// Which chat a process belongs to: its CLAUDE_CODE_HOST_SESSION_ID environment variable. Only
// that one variable is read; nothing else from the environment is kept.

import Foundation
import Darwin

final class Processes {
    private var sessionOfPid: [Int32: String] = [:]
    private(set) var pidOf: [String: Int32] = [:]
    private(set) var paused: Set<String> = []
    private var pausedByUs: Set<Int32> = []
    /// Start times (epoch s) of each chat's direct child processes: a Bash tool call runs as one,
    /// so "no child since the call" means the call hasn't started, e.g. it's waiting for approval.
    private(set) var childStartsOf: [String: [Double]] = [:]

    /// Re-reads the process table (cheap: one `ps`); looks up the chat of new processes once.
    func refresh() {
        var stopped: [Int32: Bool] = [:]
        var childStarts: [Int32: [Double]] = [:]   // parent pid -> children's start times
        let now = Date().timeIntervalSince1970
        for line in run("/bin/ps", ["-axo", "pid=,ppid=,etime=,stat=,command="]).split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 4, omittingEmptySubsequences: true)
            guard parts.count >= 4, let pid = Int32(parts[0]), let ppid = Int32(parts[1]) else { continue }
            if let age = Processes.seconds(parts[2]) { childStarts[ppid, default: []].append(now - age) }
            guard Processes.isClaudeProcess(line) else { continue }
            stopped[pid] = parts[3].hasPrefix("T")
        }
        sessionOfPid = sessionOfPid.filter { stopped[$0.key] != nil }
        pausedByUs = pausedByUs.filter { stopped[$0] != nil }
        for pid in stopped.keys where sessionOfPid[pid] == nil {
            sessionOfPid[pid] = hostSessionId(pid) ?? ""
        }
        var pids: [String: Int32] = [:]
        for (pid, sid) in sessionOfPid where !sid.isEmpty {
            if let other = pids[sid], other > pid { continue }   // newest process wins
            pids[sid] = pid
        }
        pidOf = pids
        childStartsOf = pids.mapValues { childStarts[$0] ?? [] }
        paused = Set(pids.filter { stopped[$0.value] == true }.keys)
    }

    func pause(_ session: String) -> Bool {
        guard let pid = pidOf[session], kill(pid, SIGSTOP) == 0 else { return false }
        pausedByUs.insert(pid); paused.insert(session)
        return true
    }

    func resume(_ session: String) -> Bool {
        guard let pid = pidOf[session], kill(pid, SIGCONT) == 0 else { return false }
        pausedByUs.remove(pid); paused.remove(session)
        return true
    }

    /// On quit: never leave a chat frozen without the board there to show it.
    func resumeAllPausedByUs() {
        for pid in pausedByUs { kill(pid, SIGCONT) }
        pausedByUs.removeAll()
    }

    /// `ps` elapsed time, "[[dd-]hh:]mm:ss", in seconds.
    static func seconds(_ etime: Substring) -> Double? {
        let dayParts = etime.split(separator: "-")
        let days = dayParts.count == 2 ? Double(dayParts[0]) ?? 0 : 0
        var total = 0.0
        for f in (dayParts.last ?? "").split(separator: ":") {
            guard let v = Double(f) else { return nil }
            total = total * 60 + v
        }
        return days * 86400 + total
    }

    /// The Claude Code binary the desktop app runs for each chat (not its launcher wrapper).
    private static func isClaudeProcess(_ line: Substring) -> Bool {
        line.contains("/Claude/claude-code/") && line.contains("/claude.app/Contents/MacOS/claude ")
            && !line.contains("/Helpers/disclaimer")
    }

    private func hostSessionId(_ pid: Int32) -> String? {
        let out = run("/bin/ps", ["eww", "-o", "command=", "-p", String(pid)])
        guard let r = out.range(of: " CLAUDE_CODE_HOST_SESSION_ID=") else { return nil }
        let id = out[r.upperBound...].prefix { !$0.isWhitespace }
        return id.hasPrefix("local_") ? String(id) : nil
    }

    private func run(_ path: String, _ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}
