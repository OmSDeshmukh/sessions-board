// Sessions Board — a separate window that shows Claude Code desktop sessions
// that are running, unread (the sidebar's blue dot) or pinned, as square tiles.
// Clicking a tile opens claude://claude.ai/epitaxy/<sessionId>, which jumps the
// main Claude app to that session. Nothing is written to Claude's files.
//
// Files: Reader.swift (session state), ChatIndex.swift (your prompts + token usage per chat),
// Processes.swift (play/pause), Search.swift (ranking), index.html (the board),
// this file (window, hotkey, wiring).

import Cocoa
import WebKit
import Carbon.HIToolbox
import ServiceManagement

// MARK: - Shared state, touched only on `work`

final class Board {
    let reader = SessionReader()
    let prompts = ChatIndex()
    let procs = Processes()
    let topicReader = TopicReader()
    var sessions: [[String: Any]] = []
    var topics: [[String: Any]] = []
    var needs: [[String: Any]] = []
    /// Demo: `open "Sessions Board.app" --args --demo <fixtureDir> <sessionId>` shows a fixture topic
    /// (laid out like `--topics <dir>`) as if that chat had run it. Nothing is written anywhere.
    var demo: (reader: TopicReader, ref: ChatRef)? = {
        let a = CommandLine.arguments
        guard let i = a.firstIndex(of: "--demo"), i + 2 < a.count else { return nil }
        let dir = URL(fileURLWithPath: a[i + 1])
        return (TopicReader(rulesURL: dir.appendingPathComponent("rules.md")),
                ChatRef(id: a[i + 2], cwd: dir.path, subagents: dir.appendingPathComponent("subagents"), alive: true))
    }()
    private var taggedChats = Set<String>()     // chats that ran lane agents: scanned whatever their age
    static let checkpointAt: Double = 400_000   // context tokens: every message re-reads this much; remind to /checkpoint
    private var lastSweep = Date.distantPast
    var indexing = true

    /// Re-reads session state, processes, and advances the chat index by up to `budget` bytes.
    func refresh(budget: Int) {
        sessions = reader.scan()
        let files = sessions.compactMap { s -> (cli: String, url: URL)? in
            guard let cli = s["cli"] as? String, let u = reader.transcriptURL(cli) else { return nil }
            return (cli, u)
        }
        indexing = !prompts.step(files, budget: budget)
        prompts.save()
        procs.refresh()

        // Per chat: weighted token usage, and whether it has a live process / is paused.
        let now = Date()
        let h1 = now.addingTimeInterval(-3600), h5 = now.addingTimeInterval(-5 * 3600)
        let today = Calendar.current.startOfDay(for: now)
        sessions = sessions.map { s in
            var c = s
            let cli = s["cli"] as? String ?? "", id = s["id"] as? String ?? ""
            c["u1"] = prompts.usage(cli, since: h1)
            c["u5"] = prompts.usage(cli, since: h5)
            c["ud"] = prompts.usage(cli, since: today)
            // Your last message in the chat: what a running chat is working on (its recap only comes
            // when the turn ends), and the fallback text for a card with nothing else to say.
            if (s["running"] as? Bool) == true || (s["turnOpen"] as? Bool) == true || (s["detail"] as? String ?? "").isEmpty,
               let last = prompts.prompts(cli).last {
                c["lastPrompt"] = String(last.prefix(220))
            }
            c["proc"] = procs.pidOf[id] != nil
            c["paused"] = procs.paused.contains(id)
            // A turn the app didn't stamp (started by a task notification or another session),
            // seen as still open in the transcript. Only trusted while the chat's process is alive:
            // a crash leaves an open turn behind forever.
            if (s["turnOpen"] as? Bool) == true && procs.pidOf[id] != nil { c["running"] = true }
            c["turnOpen"] = nil
            // Looks busy but is really waiting for you to approve a tool call.
            if (c["running"] as? Bool) == true, (c["paused"] as? Bool) != true,
               let tool = AppDelegate.awaitingPermission(s, children: procs.childStartsOf[id], now: now.timeIntervalSince1970) {
                c["running"] = false
                c["permission"] = tool
            }
            c["pendingTool"] = nil; c["pendingAt"] = nil; c["transcriptAt"] = nil
            return c
        }

        // Lanes of tagged subagents. Each tick reads chats active in the last 3 days plus every chat known
        // to have run lane agents (a stalled lane's chat can be quiet for days). Once a minute every
        // chat's agent list is swept (meta files only, cached) to find new ones.
        let since = now.timeIntervalSince1970 * 1000 - 3 * 86_400_000
        let sweep = now.timeIntervalSince(lastSweep) > 60
        if sweep { lastSweep = now }
        let refs = sessions.compactMap { s -> ChatRef? in
            guard sweep || (s["activity"] as? Double ?? 0) > since || taggedChats.contains(s["id"] as? String ?? ""),
                  let cli = s["cli"] as? String,
                  let u = reader.transcriptURL(cli), let id = s["id"] as? String else { return nil }
            return ChatRef(id: id, cwd: s["cwd"] as? String ?? "",
                           subagents: u.deletingPathExtension().appendingPathComponent("subagents"),
                           alive: procs.pidOf[id] != nil)
        }
        let roots = Set(sessions.compactMap { $0["cwd"] as? String }.filter { !$0.isEmpty })
        let r = topicReader.read(refs, roots: Array(roots))
        (topics, needs) = (r.topics, r.needs)
        var agentsOf = r.agents
        // Checkpoint reminders: chats active in the last 24h re-reading 400k+ on every message.
        let dayAgo = now.timeIntervalSince1970 * 1000 - 86_400_000
        for s in sessions where (s["ctx"] as? Double ?? 0) >= Board.checkpointAt && (s["activity"] as? Double ?? 0) > dayAgo {
            needs.append(["kind": "context", "chat": s["id"] as? String ?? "", "topic": "", "lane": "",
                          "label": "\(s["title"] as? String ?? "Chat"): context \(Int((s["ctx"] as? Double ?? 0) / 1000))k, /checkpoint"])
        }
        if sweep { taggedChats = r.tagged } else { taggedChats.formUnion(r.tagged) }
        if let d = demo {
            let x = d.reader.read([d.ref], roots: [d.ref.cwd])
            topics += x.topics; needs += x.needs
            agentsOf.merge(x.agents) { $1 + $0 }
        }
        sessions = sessions.map { s in
            guard let list = agentsOf[s["id"] as? String ?? ""] else { return s }
            var c = s; c["agents"] = list; return c
        }
    }

    func trace(_ id: String) -> [String: Any]? {
        topicReader.trace(id) ?? demo?.reader.trace(id)
    }

    func docs() -> [SearchDoc] {
        sessions.map { s in
            let cli = s["cli"] as? String ?? ""
            let meta = [s["section"], s["folder"], s["detail"], s["needsAction"]].compactMap { $0 as? String }
                + (s["background"] as? [String] ?? [])
            return SearchDoc(id: s["id"] as? String ?? "",
                             activity: s["activity"] as? Double ?? 0,
                             titleL: (s["title"] as? String ?? "").lowercased(),
                             metaL: meta.joined(separator: " \u{1F} ").lowercased(),
                             prompts: prompts.prompts(cli),
                             promptsL: prompts.promptsLowered(cli))
        }
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, WKScriptMessageHandler, WKNavigationDelegate {
    var window: NSWindow!
    var web: WKWebView!
    let board = Board()
    // .workItem: free each check's temporary data when it ends. Without it the app grew to 20 GB in 20 h.
    let work = DispatchQueue(label: "sessions-board.work", autoreleaseFrequency: .workItem)
    var traceId = ""                          // agent whose trace the topic view has open; touched only on `work`
    var queries: [String: String] = [:]      // "filter" | "picker" -> query; touched only on `work`
    var timer: Timer?
    var ticking = false                       // a check is running; touched only on the main thread
    var lastTick = -Double.infinity           // uptime when the last check began; touched only on the main thread
    var pageReady = false
    var hotKeyRef: EventHotKeyRef?
    var hotKeyOK = false
    var loginItem: NSMenuItem!
    let pinsKey = "pinnedSessionIds"

    var pins: [String] {
        get { UserDefaults.standard.stringArray(forKey: pinsKey) ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: pinsKey) }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        let cfg = WKWebViewConfiguration()
        cfg.userContentController.add(self, name: "board")
        web = WKWebView(frame: .zero, configuration: cfg)
        web.navigationDelegate = self
        web.setValue(false, forKey: "drawsBackground")

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 620),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        window.title = "Sessions Board"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden   // the page header shows the name; the native title overlapped it
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 360, height: 300)
        window.contentView = web
        window.center()
        window.setFrameAutosaveName("SessionsBoardMain")
        window.makeKeyAndOrderFront(nil)

        if let html = Bundle.main.url(forResource: "index", withExtension: "html") {
            web.loadFileURL(html, allowingReadAccessTo: html.deletingLastPathComponent())
        }
        hotKeyOK = registerHotKey()
        setupMenu()
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationWillTerminate(_ n: Notification) {
        work.sync {
            board.procs.resumeAllPausedByUs()
            board.prompts.save(force: true)
        }
    }

    func webView(_ w: WKWebView, didFinish nav: WKNavigation!) {
        pageReady = true
        tick()
        timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            // The 0.5 allows for a timer that fires slightly early.
            if let self, ProcessInfo.processInfo.systemUptime - self.lastTick >= self.interval - 0.5 { self.tick() }
        }
        for n in [NSApplication.didBecomeActiveNotification, NSWindow.didChangeOcclusionStateNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(cameBack), name: n, object: nil)
        }
    }

    /// Seconds between checks: 2 while you use the board, 6 while it is only in view, 10 while it is
    /// hidden or covered (the Dock badge still updates). A check costs ~0.4 s of processor time.
    var interval: Double { !window.occlusionState.contains(.visible) ? 10 : NSApp.isActive ? 2 : 6 }

    // Back in view or in front: check now instead of waiting out the longer interval.
    @objc func cameBack() { if pageReady, window.occlusionState.contains(.visible) { tick() } }

    /// Re-read state, index up to 60 MB of new transcript text, redraw.
    /// Skipped while the last check is still going: queued-up checks never let the app catch up or quit.
    func tick() {
        if ticking { return }
        ticking = true
        lastTick = ProcessInfo.processInfo.systemUptime
        work.async { [self] in
            board.refresh(budget: 60 * 1024 * 1024)
            push()
            DispatchQueue.main.async { self.ticking = false }
        }
    }

    /// The tool a running chat is waiting on you to approve, if it looks like a permission prompt.
    /// Nothing in Claude's files says so directly, so it's inferred: the main chain's last tool call
    /// has no result, the transcript hasn't moved since, and
    ///  - Bash / PowerShell: no new child process has started since the call (a running command is one);
    ///  - in-process tools that finish in a moment (Edit, Write, Read…): 10 s with no result;
    ///  - web and MCP tools, which can legitimately take a while: 90 s with no result.
    /// Agents, skills and the like run for as long as they need, so they're never counted.
    static func awaitingPermission(_ s: [String: Any], children: [Double]?, now: Double) -> String? {
        guard let tool = s["pendingTool"] as? String, !tool.isEmpty,
              let at = s["pendingAt"] as? Double, let children else { return nil }
        let quiet = now - max(at, s["transcriptAt"] as? Double ?? at)
        switch tool {
        case "Bash", "PowerShell":
            return quiet > 10 && !children.contains { $0 >= at - 2 } ? tool : nil
        case "Edit", "MultiEdit", "Write", "NotebookEdit", "Read", "Glob", "Grep", "LS":
            return quiet > 10 ? tool : nil
        case "WebFetch", "WebSearch":
            return quiet > 90 ? tool : nil
        default:
            return tool.hasPrefix("mcp__") && quiet > 90 ? tool : nil
        }
    }

    /// Sends sessions, pins and search hits to the page. Runs on `work`.
    func push() {
        let now = Date().timeIntervalSince1970 * 1000
        let busy = { (s: [String: Any]) in s["permission"] == nil && ((s["running"] as? Bool) == true || !((s["background"] as? [String])?.isEmpty ?? true)) }
        // Dock badge = blue-dot sessions from the last 24h that aren't busy (same as the header count).
        let waiting = board.sessions.filter {
            (($0["unread"] as? Bool) == true || $0["permission"] != nil) && !busy($0) && now - ($0["activity"] as? Double ?? 0) < 86_400_000
        }.count

        var hits: [String: Any] = [:]
        let active = queries.filter { !$0.value.trimmingCharacters(in: .whitespaces).isEmpty }
        if !active.isEmpty {
            let docs = board.docs()
            for (target, q) in active { hits[target] = ["q": q, "list": searchChats(q, docs)] }
        }
        let sessions = board.sessions.map { s -> [String: Any] in var c = s; c.removeValue(forKey: "cli"); c.removeValue(forKey: "cwd"); return c }
        var payload: [String: Any] = ["sessions": sessions, "topics": board.topics, "needs": board.needs, "pins": pins, "now": now, "hits": hits,
                                      "indexing": board.indexing, "hotkey": hotKeyOK ? "⌥Space" : ""]
        if !traceId.isEmpty, let t = board.trace(traceId) { payload["trace"] = t }
        guard let json = try? JSONSerialization.data(withJSONObject: payload),
              let s = String(data: json, encoding: .utf8) else { return }
        DispatchQueue.main.async { [self] in
            NSApp.dockTile.badgeLabel = waiting > 0 ? String(waiting) : nil
            if pageReady { web.evaluateJavaScript("window.render && window.render(\(s))") }
        }
    }

    // Messages from the page: {open: id} | {pin: id} | {unpin: id} | {pause: id} | {resume: id}
    //                         | {query: text, target: "filter"|"picker"}
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        guard let body = m.body as? [String: Any] else { return }
        if let id = body["open"] as? String, id.hasPrefix("local_"),
           let url = URL(string: "claude://claude.ai/epitaxy/\(id)") {
            NSWorkspace.shared.open(url)
        } else if let text = body["copy"] as? String {
            // Puts text on the clipboard and, given a chat, opens it; you paste and send.
            // The board never types into Claude itself.
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            if let id = body["chat"] as? String, id.hasPrefix("local_"),
               let url = URL(string: "claude://claude.ai/epitaxy/\(id)") { NSWorkspace.shared.open(url) }
        } else if let id = body["pin"] as? String {
            if !pins.contains(id) { pins = pins + [id] }
            work.async { self.push() }
        } else if let id = body["unpin"] as? String {
            pins = pins.filter { $0 != id }
            work.async { self.push() }
        } else if let id = body["pause"] as? String {
            work.async { _ = self.board.procs.pause(id); self.refreshPaused(); self.push() }
        } else if let id = body["resume"] as? String {
            work.async { _ = self.board.procs.resume(id); self.refreshPaused(); self.push() }
        } else if let id = body["trace"] as? String {
            work.async { self.traceId = id; self.push() }
        } else if let q = body["query"] as? String, let target = body["target"] as? String {
            work.async { self.queries[target] = q; self.push() }
        }
    }

    /// After a pause/resume: update the tiles' paused flags without a full rescan. Runs on `work`.
    func refreshPaused() {
        board.sessions = board.sessions.map { s in
            var c = s; c["paused"] = board.procs.paused.contains(s["id"] as? String ?? ""); return c
        }
    }

    // MARK: Global hotkey ⌥Space: bring the board forward with the filter focused, or hide it.

    func registerHotKey() -> Bool {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            DispatchQueue.main.async { (NSApp.delegate as? AppDelegate)?.toggleBoard() }
            return noErr
        }, 1, &spec, nil, nil)
        let id = EventHotKeyID(signature: OSType(0x5342_4244), id: 1)   // "SBBD"
        let status = RegisterEventHotKey(UInt32(kVK_Space), UInt32(optionKey), id,
                                         GetApplicationEventTarget(), 0, &hotKeyRef)
        if status != noErr { NSLog("Sessions Board: ⌥Space is taken (status \(status))") }
        return status == noErr
    }

    func toggleBoard() {
        if NSApp.isActive && window.isKeyWindow && window.isVisible {
            NSApp.hide(nil)
            return
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        web.evaluateJavaScript("window.focusFilter && window.focusFilter()")
    }

    // MARK: Open at Login

    @objc func toggleLogin(_ sender: Any?) {
        let svc = SMAppService.mainApp
        do {
            if svc.status == .enabled { try svc.unregister() } else { try svc.register() }
        } catch {
            let a = NSAlert()
            a.messageText = "Couldn't change Open at Login"
            a.informativeText = "\(error.localizedDescription)\n\nYou can add Sessions Board in System Settings → General → Login Items instead."
            a.runModal()
        }
        loginItem.state = svc.status == .enabled ? .on : .off
    }

    // Keep running with the window closed; clicking the Dock icon brings it back.
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ s: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { window.makeKeyAndOrderFront(nil) }
        return true
    }

    func setupMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem(); main.addItem(appItem)
        let appMenu = NSMenu()
        loginItem = NSMenuItem(title: "Open at Login", action: #selector(toggleLogin(_:)), keyEquivalent: "")
        loginItem.target = self
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        appMenu.addItem(loginItem)
        let hk = NSMenuItem(title: hotKeyOK ? "Show/Hide: ⌥Space" : "⌥Space is used by another app", action: nil, keyEquivalent: "")
        hk.isEnabled = false
        appMenu.addItem(hk)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Sessions Board", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Quit Sessions Board", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        let editItem = NSMenuItem(); main.addItem(editItem)
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        let winItem = NSMenuItem(); main.addItem(winItem)
        let win = NSMenu(title: "Window")
        win.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        win.addItem(withTitle: "Minimize", action: #selector(NSWindow.miniaturize(_:)), keyEquivalent: "m")
        winItem.submenu = win
        NSApp.mainMenu = main
    }
}

// MARK: - Command line (debugging)
//   SessionsBoard --dump              what the board would show, as JSON
//   SessionsBoard --search "words"    builds the chat index fully, prints ranked matches
//   SessionsBoard --usage             builds the chat index fully, prints token usage per chat
//   SessionsBoard --topics [dir]      lanes/topics as JSON; with a dir, reads a fixture laid out as
//                                     <dir>/subagents, <dir>/actions, <dir>/questions, … , <dir>/rules.md

let args = CommandLine.arguments
if let i = args.firstIndex(of: "--trace"), i + 1 < args.count {
    // --trace <agentId>: one agent's step trace (any agent the board can see), as JSON.
    // --trace <agentId> <fixtureDir>: same, from a fixture laid out like --topics <dir>.
    var t: [String: Any]
    if i + 2 < args.count {
        let dir = URL(fileURLWithPath: args[i + 2])
        let r = TopicReader(rulesURL: dir.appendingPathComponent("rules.md"))
        _ = r.read([ChatRef(id: "local_fixture", cwd: dir.path, subagents: dir.appendingPathComponent("subagents"), alive: true)], roots: [dir.path])
        t = r.trace(args[i + 1]) ?? ["error": "agent not found in fixture"]
    } else {
        let b = Board(); b.refresh(budget: 0)
        t = b.trace(args[i + 1]) ?? ["error": "agent not found (tagged lane chats, or any chat's agents from the last day)"]
    }
    print(String(decoding: try! JSONSerialization.data(withJSONObject: t, options: [.prettyPrinted, .sortedKeys]), as: UTF8.self))
    exit(0)
}
if let i = args.firstIndex(of: "--topics") {
    var out: [String: Any]
    if i + 1 < args.count {
        let dir = URL(fileURLWithPath: args[i + 1])
        let r = TopicReader(rulesURL: dir.appendingPathComponent("rules.md"))
        let ref = ChatRef(id: "local_fixture", cwd: dir.path, subagents: dir.appendingPathComponent("subagents"), alive: true)
        let res = r.read([ref], roots: [dir.path])
        out = ["topics": res.topics, "needs": res.needs]
    } else {
        let b = Board(); b.refresh(budget: 0)
        out = ["topics": b.topics, "needs": b.needs]
    }
    let data = try! JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys])
    print(String(decoding: data, as: UTF8.self))
    exit(0)
}
if args.contains("--dump") {
    let b = Board(); b.refresh(budget: 0)
    let out = b.sessions.map { s -> [String: Any] in var c = s; c.removeValue(forKey: "cli"); return c }
    let data = try! JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys])
    print(String(decoding: data, as: UTF8.self))
    exit(0)
}
if args.contains("--usage") {
    let b = Board()
    let t0 = Date()
    repeat { b.refresh(budget: 256 * 1024 * 1024) } while b.indexing
    b.prompts.save(force: true)
    FileHandle.standardError.write("indexed in \(String(format: "%.1f", Date().timeIntervalSince(t0)))s\n".data(using: .utf8)!)
    let fmt = { (x: Double) in x >= 1e6 ? String(format: "%.1fM", x / 1e6) : String(format: "%.0fk", x / 1e3) }
    let total5 = b.sessions.reduce(0.0) { $0 + ($1["u5"] as? Double ?? 0) }
    print("all chats, last 5h: \(fmt(total5))")
    for s in b.sessions.sorted(by: { ($0["u5"] as? Double ?? 0) > ($1["u5"] as? Double ?? 0) }).prefix(8) {
        let u5 = s["u5"] as? Double ?? 0
        guard u5 > 0 else { break }
        print(String(format: "%5.1f%%", u5 / total5 * 100), "5h \(fmt(u5))  1h \(fmt(s["u1"] as? Double ?? 0))  today \(fmt(s["ud"] as? Double ?? 0))",
              (s["proc"] as? Bool) == true ? "[proc]" : "", (s["paused"] as? Bool) == true ? "[PAUSED]" : "", s["title"] as? String ?? "")
    }
    exit(0)
}
if let i = args.firstIndex(of: "--search"), i + 1 < args.count {
    let b = Board()
    let t0 = Date()
    repeat { b.refresh(budget: 256 * 1024 * 1024) } while b.indexing
    b.prompts.save(force: true)
    FileHandle.standardError.write("indexed in \(String(format: "%.1f", Date().timeIntervalSince(t0)))s\n".data(using: .utf8)!)
    let titles = Dictionary(b.sessions.map { ($0["id"] as! String, $0["title"] as? String ?? "") }, uniquingKeysWith: { a, _ in a })
    for h in searchChats(args[i + 1], b.docs()).prefix(10) {
        let snip = (h["snip"] as? String) ?? ""
        print("[\(h["score"]!)] \(titles[h["id"] as! String] ?? "")" + (snip.isEmpty ? "" : "\n      ↳ \(snip)"))
    }
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
