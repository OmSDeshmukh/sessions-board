# Lanes: showing a multi-agent plan on the board

This part is optional. If a chat runs subagents in planned **lanes** (parallel pieces of work, each
going through build → review → verify → integrate), the board can draw them. It needs one plan
file and one naming rule for agent descriptions. Without them, subagents still count toward their
chat's usage, but you won't see a lanes view.

## 1. The plan: `<repo>/actions/<anything>.lanes.json`

`<repo>` is the chat's working folder. A worktree under `<repo>/.claude/worktrees/<name>` maps
back to `<repo>`.

```json
{
  "topic": "todo-app",
  "nodes": [
    { "id": "A", "title": "Task model + migration", "actionFile": "actions/todo-app-A.md", "dependsOn": [] },
    { "id": "C", "title": "Sharing flow",           "actionFile": "actions/todo-app-C.md", "dependsOn": ["A"] }
  ]
}
```

- If several files name the same topic, the newest file wins.
- Optional `"updated": "2026-11-25T13:00:00Z"` (next to `topic`) sets the plan's age. Without it, the board
  uses the file's modified date, which a git clone resets.
- Waves aren't stored. The board computes them: a lane's wave is 1 + the deepest wave among its
  dependencies.

## 2. The agents: tag each description

```
[<topic>/<lane id>] <stage>: <what>      e.g. [todo-app/A] builder: task model
[<topic>/*] <anything>                   topic-wide work, not a lane
```

The stage comes from the agent's type (`agentType` in `subagents/agent-<id>.meta.json`). It must be
`builder`, `reviewer`, `verifier` or `integrator`, with an optional prefix such as `myteam-builder`.

- Agents at depth 2 or deeper (`spawnDepth > 1`) never become nodes. Their tokens are added to their
  depth-1 ancestor.
- Untagged agents in the same chat show up under **Other agents** in the topic view.

## 3. Verdicts: the agent's final report

The board reads the agent's last text reply, or the message it handed back with
`SubagentHandback`.

| Stage | Looks for | Values |
|---|---|---|
| reviewer | last line starting `VERDICT:` | SHIP, AMEND |
| verifier | last line starting `VERDICT:` | PASS, FAIL, UNREACHABLE |
| integrator | a line starting `PUSHED`, or `STOPPED BECAUSE: <reason>` | PUSHED, STOPPED |
| builder | nothing required | done |

A reviewer, verifier or integrator that finishes without a verdict shows "no verdict".

## 4. Lane state and "Needs you"

| State | When | Dot |
|---|---|---|
| landed | the integrator reported PUSHED | green |
| needs you | any rule below fires | pink |
| in progress | it has agents, and nothing above applies | blue |
| waiting | no agents yet | hollow grey |

These rules raise a **Needs you** item. A lane that has landed never raises one.

- The verifier's last result was FAIL or UNREACHABLE, or the integrator stopped, and nothing else is
  running in the lane.
- A gate stage ended with no verdict, 30+ minutes ago.
- The reviewer said AMEND more than twice.
- An agent is still unfinished 45+ minutes after it started.
- Every dependency has landed, but no agent has started for 30+ minutes ("ready, not started").

Plans with no agents that are older than 7 days stop raising alerts. Topics that have fully landed
drop off after 7 quiet days.

## 5. Runs and agent traces

The lane panel lists every agent run, oldest first, with one line saying what it did. The line comes
from the agent's own report; no model call is made.

| Stage | Built from |
|---|---|
| builder | `Amendment N applied`, the `VERIFY:` line, the number of `.wt-*` worktrees |
| reviewer | count of lines starting `PASS` against `FAIL`, `WRONG`, `MISSING`, `PARTIAL`…, plus the first problem |
| verifier | the `UNREACHABLE:` reason or `JOURNEYS:` line, plus `EVIDENCE:` |
| integrator | each `PUSHED: <repo> <branch> <a..b>` line, or the `STOPPED BECAUSE:` reason |
| anything else | the report's first line, or the agent's description |

Click a run to open its trace: tool calls, errors, resumes, a bar of what the calls were for, phases
over time, and a step log. Shell commands are sorted by purpose (search, read, edit, test, build, git,
wait), because agents do most work through Bash. Idle gaps over 2 minutes stay empty. The trace updates
while the agent runs.

## 6. Optional markdown counters

| File | Counted |
|---|---|
| `<repo>/questions/<topic>.md` | Rows of an "Answer" table whose Answer cell is empty / `-` / `TBD` / `?` |
| `<repo>/learning/problems/<topic>.md` | Each `**Answer (after landing):**` line, and whether it has been filled in |
| `~/Library/Application Support/SessionsBoard/rules.md` | Table rows with Status `candidate` and Origin starting `<topic>/` |

## Try it

`demo-fixture/` covers every state. To use it:

```bash
"Sessions Board.app/Contents/MacOS/SessionsBoard" --topics demo-fixture
open "Sessions Board.app" --args --demo "$PWD/demo-fixture" <local_… session id>
```
