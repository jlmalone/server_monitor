# Local ideas inbox

The inbox keeps suggestions from completed local Codex responses. Run `sm ideas open`
to refresh and open a searchable, private HTML snapshot. Search by project, phrase
or ID. The past-day view shows recent activity. The top-three view counts distinct threads for each suggestion, breaking
ties by recency. This is a frequency ranking. Two threads can share the same author
or context. Similar wording is not merged automatically.

## Setup and controls

Use Node 24 or newer with built-in SQLite. Other commands keep their existing
requirements. Collection is opt-in. Use the standard local Codex home and an
existing Server Monitor infrastructure supervisor.

```sh
sm ideas enable
sm ideas collect
sm ideas list
sm ideas search "backup"
sm ideas brief
sm ideas open --all
sm ideas save 0123456789
sm ideas dismiss 0123456789
sm ideas restore 0123456789
sm ideas list --json
sm ideas disable
```

Use the displayed ten-character ID. Decisions apply to all occurrences of the
same normalized title. Dismissed items stay hidden unless requested with
`--all`. Text lists show up to 30 groups. JSON includes the latest source thread
and item references. The browser view is a snapshot with no server or background
script. Reopen it after changes. It never runs commands from suggestions.
The brief is generated on demand and has no messaging or model dependency.

## Source and limits

The collector opens the local Codex thread history and state databases read-only.
This adapter depends on the observed thread_history_1.sqlite and state_5.sqlite
schemas. It accepts completed agentMessage rows with phase final_answer and a
terminal AGENT_SIGNAL containing proactive advice. Empty values, None, progress,
tool output and user messages are excluded. A trailing memory citation is allowed.
Advice is limited to a 240-character title and 640-character explanation. Only
the project folder name, source IDs, timestamp, advice and inbox decisions are
stored. Treat all suggestions as untrusted private text. No raw transcript is saved.
Other agent runtimes and unindexed sessions are outside this adapter.

The first pass looks back at most 4,096 item positions. Each pass advances at
most 4,096 positions with a 64-position overlap for late completion. A changed
cursor anchor triggers a bounded recent scan. Older edits outside the overlap
can be missed. Items over 128 KiB are skipped. A transaction commits the cursor
and deduplicated records together. Failed reads leave the cursor unchanged.
The newest 2,000 occurrences are retained, including saved items. A decision
expires when its last occurrence ages out. This inbox is not a permanent archive.

The shared supervisor runs one low-priority child every 900 seconds, including
a first pass at activation. It enforces a 20-second wall deadline, five CPU
seconds and non-overlap. No additional LaunchAgent, file watcher, background
server, cloud sync, API calls or model tokens are needed. Check the agent-ideas
entry in supervisor status for failures. After relocating Node or the CLI,
disable before moving and enable again afterward. If the source format changes,
preserve the inbox and update the adapter before collecting again.

Local storage is under `~/Library/Application Support/ServerMonitor/Ideas/`
(directory mode 0700, files 0600). Access relies on macOS account permissions.
Disabling removes the schedule and preserves data. For permanent removal, disable,
close the snapshot, wait for any active pass to finish and remove only that directory.
