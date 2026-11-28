# Sessions Board

A small macOS app for people who run many Claude Code chats at once in the Claude desktop app.

It sits in its own window, on a second screen or Space, and shows a tile for each chat that is
running or waiting on you. Click a tile and the Claude app opens that chat. I built it because I
kept forgetting which chats were still running and where they were.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/board-dark.png">
  <img alt="Sessions Board: tiles for chats waiting on you, running, paused and pinned" src="docs/images/board-light.png">
</picture>

You can also search every prompt you've typed, in every chat, to find a chat by what you asked it.
Each tile shows the chat's token usage for the last hour, the last 5 hours and today, and a busy
chat can be paused and resumed.

Subagents show up two levels deep. If you tag your agents, the board draws each planned lane as a
dependency graph with its builder, reviewer, verifier and integrator steps, and lists stuck lanes in
a "Needs you" strip. See [docs/lanes.md](docs/lanes.md).

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/topic-dark.png">
  <img alt="Lanes view: waves of subagent lanes with each lane's builder, reviewer, verifier and integrator" src="docs/images/topic-light.png">
</picture>

You still type everything in the Claude app; the board only opens the right chat.

This is an unofficial tool and isn't affiliated with Anthropic. It reads the Claude desktop app's
internal session files and Claude Code's transcripts, which are undocumented, so a Claude update
can rename fields. When that happens the board shows less information until it's updated.

## Requirements

- macOS 13 or later
- Xcode command-line tools (`xcode-select --install`). You don't need Xcode itself.
- The Claude desktop app, using the Code tab

## Build and run

```bash
git clone https://github.com/OmSDeshmukh/sessions-board.git
cd sessions-board
./build.sh && open "Sessions Board.app"
```

To keep it, move `Sessions Board.app` to `/Applications` and choose **Open at Login** from the
app's menu. After a rebuild, quit the running copy first (`open` only brings a running app to the
front):

```bash
osascript -e 'quit app "Sessions Board"'; open "Sessions Board.app"
```

The build is signed ad hoc for your own Mac. If you send the `.app` to someone, they must
right-click it and choose **Open** the first time.

## Using it

| Key / control | Does |
|---|---|
| ⌥Space (anywhere) | Show or hide the board, with the search box focused |
| Type | Search every message you sent, in every chat |
| ↑ ↓ ↵ | Move between tiles; open the selected one |
| Esc | Clear the search, or leave the topic view |
| ⌘K | Pin any chat as a tile |
| ☆ on a tile | Pin / unpin |
| ❚❚ / ▶ on a busy tile | Pause / resume that chat's Claude process |
| Click a tile | Open the chat in Claude (or its topic view if it runs lanes) |
| ⌘Q | Quit, and resume anything the board paused |

### Board sections

| Section | Shows |
|---|---|
| Needs you | Lane alerts only; hidden when there are none |
| Waiting | Chats waiting for you to approve a tool call (first), then unread chats from the last 24h that aren't busy |
| Running | Running chats, chats with background tasks, and paused chats, sorted by highest 1h usage first |
| Pinned | Your pins that aren't already shown above |
| Older unread | Collapsed: unread chats older than 24h |

## How it works

Every 2 seconds it reads local files. It doesn't make network calls or model calls, so it costs no tokens.

| Source | Path | Used for |
|---|---|---|
| Desktop session files | `~/Library/Application Support/Claude/claude-code-sessions/…/local_*.json` | Title, folder, unread, running, recap, parent chat |
| Claude Code transcripts | `~/.claude/projects/<project>/<id>.jsonl` | Your prompts (search), token usage, background tasks, open turn |
| Subagent transcripts | `~/.claude/projects/<project>/<id>/subagents/agent-*.jsonl` + `.meta.json` | Agent type, depth, parent, verdicts, tokens |
| Desktop config | `~/Library/Application Support/Claude/claude_desktop_config.json` | Sidebar section names |
| Process table | `ps` | Which chat has a live `claude` process, and whether it's paused |

| Status or feature | How it's decided |
|---|---|
| Unread | Something happened in the chat after you last had it on screen. |
| Running | The app's own turn stamp is still open, or the transcript's last turn hasn't closed while the chat's process is alive. The second check catches turns started by a background task's notification. |
| Approve | Probably stuck on a permission prompt. The app doesn't record this, so the board infers it: the last tool call has no result and the transcript hasn't moved since. For Bash, no new child process has started 10 s after the call. For Edit, Write, Read and other fast tools, 10 s have passed; for web and MCP tools, 90 s. Agents are never counted. |
| Background | An `Agent`, `Monitor` or `run_in_background` Bash call from the last 6 h that hasn't reported back yet. |
| Usage | Token counts, deduplicated by message id and weighted by rough cost: input ×1, 5-minute cache write ×1.25, 1-hour cache write ×2, cache read ×0.1, output ×5. Subagents count toward their chat. The number is for comparing chats and isn't a price. |
| Pause | Sends `SIGSTOP` to the chat's `claude` process, which stops further model calls. Commands it already started keep running. Resume sends `SIGCONT`. |
| Search | Looks only at your own prompts. Every word you type must match the start of a word in the chat. Title matches rank highest, and ties go to the most recent chat. |

### Files it writes

It never writes Claude's files. It only writes these:

| Path | What |
|---|---|
| `~/Library/Application Support/SessionsBoard/chat-index-v1.json` | Search index and token buckets. Safe to delete; it rebuilds in ~15s. |
| UserDefaults `local.sessions-board` | Pins and window position |

## Debugging

Run the binary directly to see exactly what the board reads:

```bash
B="Sessions Board.app/Contents/MacOS/SessionsBoard"
"$B" --dump              # every chat as the board sees it (JSON)
"$B" --search "words"    # top 10 search matches with snippets
"$B" --usage             # top chats by 5h usage
"$B" --topics            # lanes topics and the needs-you list
"$B" --topics demo-fixture
```

To see the lanes UI without a real run, open the app with the demo fixture attached to any chat on
your board:

```bash
open "Sessions Board.app" --args --demo "$PWD/demo-fixture" <local_… session id>
```

## Source

| File | Job |
|---|---|
| `main.swift` | Window, 2s refresh, messages to and from the page, ⌥Space, Open at Login, debug flags |
| `Reader.swift` | Reads the desktop session files: unread, running, background tasks, sections, sub-chats |
| `ChatIndex.swift` | Incremental transcript index: prompts for search, weighted token usage |
| `Processes.swift` | Finds each chat's `claude` process; pause / resume |
| `Search.swift` | Word-start keyword search and ranking |
| `TopicReader.swift` | Lanes: plans, agent meta files, verdicts, waves, needs-you rules |
| `index.html` | The whole UI |
| `build.sh` | `swiftc` → `Sessions Board.app`, signed ad hoc |
| `icon/` | App icon: `icon.svg` (source), `icon-1024.png`, and `AppIcon.icns` that `build.sh` puts in the app |

The app is written in Swift (Cocoa + WKWebView), with one HTML page for the UI. It has no
dependencies and no Xcode project. The visual style takes after
[nodepad](https://github.com/mskayyali/nodepad).

## Known gaps

- The permission-prompt check is a guess. An MCP or web tool that takes over 90s can be
  mislabelled Approve until it finishes.
- Background tasks are found only in the last 1 MB of a transcript.
- Usage weights don't depend on the model.
- Search has no tolerance for typos or synonyms.
- The build targets the Mac it's built on only (no universal binary) and isn't notarised.

## Screenshots

The screenshots use made-up sample chats, not real data. To regenerate them after a UI change:

```bash
./build.sh
swiftc -O tools/snapshot.swift -o /tmp/snapshot -framework Cocoa -framework WebKit
python3 tools/sample_board.py /tmp/board.html
python3 tools/sample_board.py /tmp/topic.html --topic
/tmp/snapshot /tmp/board.html docs/images/board-light.png 1100 820 light
/tmp/snapshot /tmp/board.html docs/images/board-dark.png 1100 820 dark
/tmp/snapshot /tmp/topic.html docs/images/topic-light.png 1100 600 light
/tmp/snapshot /tmp/topic.html docs/images/topic-dark.png 1100 600 dark
```

## Roadmap

- A Windows version is planned. The Claude desktop app runs on Windows too, and the UI is one HTML
  page that can be reused. The app shell, process lookup and pause/resume need porting.
- Linux would need a different design: there's no Claude desktop app there, so it would be a board
  for Claude Code CLI sessions in terminals.

## License

[MIT](LICENSE)
