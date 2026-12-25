#!/usr/bin/env python3
"""Writes a standalone HTML page of the board filled with made-up chats, for screenshots.

    python3 tools/sample_board.py out.html [--topic]

It inlines index.html, stubs the app bridge, and calls window.render() with sample data plus the
lanes from demo-fixture/ (via the built app's --topics). --topic opens the lanes view. No real chat
data is read, so the result is safe to publish.
"""
import json, re, subprocess, sys, time
from pathlib import Path

root = Path(__file__).resolve().parent.parent
out = Path(sys.argv[1])
open_topic = "--topic" in sys.argv[2:]
now = time.time() * 1000
MIN = 60_000

def chat(id, title, mins_ago, **kw):
    s = dict(id=id, title=title, activity=now - mins_ago * MIN, focused=now - (mins_ago + 5) * MIN,
             background=[], category="", detail="", folder="app", fork=False, needsAction="", parent="",
             paused=False, proc=False, running=False, section="", unread=False, u1=0, u5=0, ud=0, ctx=0, turnStart=0)
    s.update(kw)
    return s

def agent(id, description, mins_ago, status="running", **kw):
    a = dict(id=id, description=description, type="general-purpose", stage="general-purpose", status=status,
             headline="", model="claude-sonnet-5-6", calls=12, lastTool="Bash", tokens=9e4,
             start=now - mins_ago * MIN, duration=(mins_ago if status == "running" else mins_ago - 2) * 60)
    a.update(kw)
    return a

sessions = [
    chat("local_perm", "Refactor auth middleware", 3, section="Backend", folder="api", proc=True,
         permission="Bash", lastPrompt="Split the session check out of the auth middleware", u1=3.1e5, u5=9e5, ud=1.2e6,
         agents=[agent(f"b{i}", d, 5) for i, d in enumerate(["Map auth call sites", "Read session tests", "Find token helpers", "Check API docs"])]),
    chat("local_ask", "Pick a chart library", 9, section="Dashboard", folder="web", unread=True,
         category="blocked", needsAction="Recharts or ECharts? Both fit; ECharts handles 100k points better."),
    chat("local_review", "Fix flaky checkout test", 22, section="Backend", folder="api", unread=True,
         category="review_ready", detail="Found the race in cart.spec.ts and fixed it. Ready for your review.", u5=4e5),
    chat("local_done", "Write release notes v2.3", 41, section="Docs", folder="docs", unread=True,
         category="completed", detail="Drafted notes for 14 merged PRs, grouped by area."),
    chat("local_fixture", "Build todo-app v2", 1, section="Todo app", folder="todo-app", proc=True, running=True,
         lastPrompt="Run lanes A to F from the plan; ping me if a verifier fails", u1=1.9e6, u5=5.2e6, ud=6.1e6, ctx=4.3e5, turnStart=now - 48 * MIN),
    chat("local_db", "Migrate DB to Postgres 17", 2, section="Backend", folder="api", proc=True, running=True,
         lastPrompt="Write the migration and a rollback, then run it against staging", u1=8.4e5, u5=2.1e6, ud=2.4e6, ctx=2.4e5, turnStart=now - 12 * MIN,
         agents=[agent("a1", "Check extension support", 4), agent("a2", "List breaking changes", 9, "done")]),
    chat("local_slow", "Investigate slow orders query", 6, section="Backend", folder="api", proc=True,
         running=True, parent="local_db", lastPrompt="Why does /orders take 3s on staging?", u1=2.2e5, u5=3e5, ud=3e5, turnStart=now - 6 * MIN),
    chat("local_bg", "Dev servers", 14, section="Todo app", folder="todo-app", proc=True,
         background=["Start dev servers", "Watch e2e run"], detail="Servers up on :3000 and :8080.", u1=4e4, u5=1.5e5),
    chat("local_paused", "Bulk image resize", 30, section="Ideas", folder="media", proc=True, paused=True,
         lastPrompt="Resize every photo in /assets to 3 widths", u5=6e5, ud=6e5),
    chat("local_pin", "Weekly planning", 300, section="Ideas", folder="notes",
         detail="Plan for the week is in plan.md."),
]

app = root / "Sessions Board.app/Contents/MacOS/SessionsBoard"
lanes = json.loads(subprocess.run([str(app), "--topics", str(root / "demo-fixture")],
                                  capture_output=True, text=True, check=True).stdout)
# The fixture's clock is frozen, so running ages keep growing; show believable ones instead.
for n in lanes["needs"]:
    n["label"] = re.sub(r"running \d+m", "running 52m", n["label"])
for t in lanes["topics"]:
    for n in t.get("nodes", []):
        n["needs"] = [re.sub(r"running \d+m", "running 52m", x) for x in n.get("needs", [])]
        for c in n.get("chain", []):
            if c.get("status") == "running":
                c["duration"] = 52 * 60

def calm(o, i=[0]):
    """Durations over 3h are fixture-clock artefacts; give them believable lengths."""
    if isinstance(o, dict):
        for k, v in o.items():
            if k == "duration" and isinstance(v, (int, float)) and v > 3 * 3600:
                i[0] += 1
                o[k] = (14 + 9 * i[0] % 37) * 60
            else:
                calm(v)
    elif isinstance(o, list):
        for v in o:
            calm(v)
calm(lanes)

lanes["needs"].append(dict(kind="context", chat="local_fixture", topic="", lane="",
                           label="Build todo-app v2: context 430k, /checkpoint"))

payload = dict(sessions=sessions, topics=lanes["topics"], needs=lanes["needs"], pins=["local_pin"],
               now=now, hits={}, indexing=False, hotkey="⌥Space")

html = (root / "index.html").read_text()
stub = "<script>window.webkit = { messageHandlers: { board: { postMessage() {} } } };</script>"
boot = (f"<script>window.addEventListener('load', () => {{ window.render({json.dumps(payload)});"
        + (" openTopic('todo-app');" if open_topic else "") + " });</script>")
html = html.replace("<head>", "<head>" + stub, 1).replace("</body>", boot + "</body>", 1)
out.write_text(html)
print(out)
