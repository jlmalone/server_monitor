# Local configuration

Server Monitor's core (the `sm` CLI + Services panel) needs no special setup —
`services.json` is generated on first run.

Several **optional** menu-bar panels are machine-specific and read their settings
from **untracked** local files that are **never committed** to this repo:

| Panel | What it shows | Local config |
|-------|---------------|--------------|
| **VPN** | Read-only network-protection status from a local status file (`/tmp/darkmesh-status.json`) written by a separate helper on your machine. | none in this repo — the helper is configured separately |
| **Worker** | Start/stop + throughput of a local background worker node. | `~/.config/server-monitor/worker.json` |
| **Transfers** | Active file transfers (per item: %, rate, ETA), preferably from an atomically written local status file. | `~/.config/server-monitor/transfers.json` |
| **Protection** | Read-only fail-closed integrity: one **OK / AT RISK** badge from bounded audit commands. | `~/.config/server-monitor/protection.json` |
| **Infrastructure Agent** | One signed registration that supervises persistent helpers, scheduled one-shot jobs, and network-change wakeups. | `~/.config/server-monitor/infrastructure-agent.json` |
| **Secrets sync** | Copies `~/.config/secrets` to other trusted machines over SSH. | `~/.config/server-monitor/secrets-sync.json` |
| **Network Status** | Compact desired/observed network posture, topology, peer state, and bounded health probes. | `~/.config/server-monitor/network.json` |

## Network Status config

Copy `config/network.example.json` to `~/.config/server-monitor/network.json`. It is
optional: without it, Network Status remains inert. `schema` is currently `1`.

Darkmesh command sources use its schema-2 envelopes: `profiles` contains the profile
array; `show` returns desired profile, observed status, and producer assessment;
`topology` returns passive local interfaces, routes, Tailscale health, and cached peer
state; `probe` is the explicit active peer check. Unknown fields are ignored, but an
unsupported envelope is unavailable rather than treated as healthy.

`probeCommand`, `probes`, and `diagnostics` are bounded direct argv arrays. Probes must be read-only;
use them for peer posture, health, VPN, SSH, and transfer-readiness checks. A failed
required probe is red; failed optional probes and producer degradation are yellow.
For Darkmesh 0.1.57 or newer, the confirmed local `applyCommand` includes
`--replace-host-policy` so an operator's chosen posture can replace a saved
host Tailscale requirement. Ordinary unconfirmed CLI application retains that
guard. Applying a Tailscale-forbidden profile disconnects private-overlay access.

`postures[].set_command` and `applyCommand` are the only mutating hooks, and both
always present an explicit confirmation before execution. No command is
shell-interpolated. Set only values
appropriate for the local trusted machine, and do not commit this file.

Command-driven producers may instead supply `profilesCommand`, `statusCommand`,
`topologyCommand`, and `probeCommand`, each a bounded direct argv array. The periodic window refresh runs
only local status/topology sources; SSH, remote health, deep audits, and logs are
explicit user actions. `applyCommand` is one argv template and must include a whole
`{profile}` element or substring; replacement is per argv element, never shell text.
Profiles may carry `id`, `title`, required/preferred/forbidden maps, priority,
degraded state, capabilities, and a connectivity consequence. `logSources` read a
capped local-file tail or run a bounded log command only after Refresh.
Optional `historyCommand` uses the read-only `darkmesh posture history --json`
command. Server Monitor reads it when the Posture history section is expanded
for the first time or refreshed. The periodic status poll does not read history.
Capability maps are descriptive producer telemetry. The versioned
`transition.apply: "refuse"` field is the authoritative apply gate, so an unrelated
false capability does not disable an otherwise supported profile.

## Secrets sync config

Copy `config/secrets-sync.example.json` to
`~/.config/server-monitor/secrets-sync.json`. Fill in SSH targets for other
machines on the tailnet. The CLI command is `sm secrets-sync`. It rsyncs the
source directory with destination mode `700`/`600` and runs the remote rsync at
nice 19. Host names stay in the untracked overlay. Do not commit this file.

To have the signed infrastructure agent own the cadence, add a scheduled job
whose command is this CLI. Do not create a separate LaunchAgent for it.

## Worker config

Copy the example and fill in your machine's real values:

```bash
mkdir -p ~/.config/server-monitor
cp config/worker.example.json ~/.config/server-monitor/worker.json
$EDITOR ~/.config/server-monitor/worker.json
```

Schema (`config/worker.example.json`):

| Key | Meaning |
|-----|---------|
| `repoDir` | working directory the launch script runs in |
| `script` | launch script in `repoDir` (invoked as `./<script> <action> <arg>`) |
| `arg` | argument passed to the script (e.g. a node label) |
| `pidPath` | file holding the running node's PID |
| `logPath` | log to tail for the throughput line |
| `ratePattern` | regex selecting the throughput substring shown in the panel |

With no `worker.json` present, the Worker panel reports **"not configured"** and
its controls stay hidden — the app stays fully generic.

## Transfers config

Point it at a file-transfer CLI that can print its queue as JSON, on one or more
machines:

```bash
cp config/transfers.example.json ~/.config/server-monitor/transfers.json
$EDITOR ~/.config/server-monitor/transfers.json
```

Schema (`config/transfers.example.json`):

| Key | Meaning |
|-----|---------|
| `pollSeconds` | optional poll interval (default 60) |
| `sources[].label` | machine label shown on each transfer row |
| `sources[].statusFile` | preferred local source: an atomically replaced queue-status JSON file; reading it does not spawn the queue runtime |
| `sources[].command` | optional bounded argv fallback that prints queue JSON, primarily for remote sources; it executes directly, not through a shell |
| `sources[].healthFile` | optional file whose modification time proves the queue producer or scheduler is alive |
| `sources[].maxHealthAgeSeconds` | heartbeat age limit (default 240 seconds, minimum 10) |
| `sources[].maxActiveSnapshotAgeSeconds` | maximum age of `generatedAt` while queue work is running or pending (default 30 seconds, minimum 10) |
| `sources[].receiptFile` | optional local atomic JSON file, capped at 256 KiB before parsing, containing one `choam.transfer-receipt.v1` receipt or a `choam.transfer-receipts.v1` envelope |
| `sources[].receiptCommand` | optional bounded argv fallback that prints the same receipt JSON directly; used only when `receiptFile` is absent |
| `sources[].retryFailedCommand` | optional direct argv with `{id}` for retrying exactly one FAILED queue entry; absent keeps that source read-only. The producer must reject other states and preserve the original request. |
| `history.command` | optional argv that prints the **past-transfers** log as JSON-lines (one record per line); enables the **History** tab in the **Manager** window (opened from the dropdown). Omit to leave it unconfigured. |
| `history.clearCommand` | optional argv that prunes the history log (e.g. drop FAILED entries); enables a **Clean** button in the History tab. Omit to leave history read-only |
| `manager.machines` | machines shown in each pane's switcher. Each entry: `label`, optional `local: true` (browse via the local filesystem), `ssh: "user@host"` (preferred remote target), optional ordered `sshFallbacks: ["user@alternate-host"]`, and `start` (initial directory) |
| `manager.transferCommand` | argv that performs a transfer, with `{mode}`/`{srcMachine}`/`{srcPath}`/`{dstMachine}`/`{dstPath}` placeholders the app fills in (substituted per-element, never into a shell string). Enables the **Files** tab's drag-to-transfer |
| `manager.moveEnabled` | when `true`, the drop dialog offers **Move** (copy then delete the source) next to **Copy**. Defaults to Copy-only |
| `manager.chickletsPath` | optional JSON file persisting the pinned **chicklet** shortcuts (machine + path) shown above both panes |
| `manager.logDir` | optional directory for per-operation logs (default `~/.config/server-monitor/transfer-logs`) |
| `manager.maxAttempts` | optional total tries (incl. the first) before a launched transfer gives up (default 5, min 1) |
| `manager.backoffBaseSeconds` | optional first-retry delay; doubles each attempt: 2, 4, 8, 16 (default 2) |

The command must print JSON shaped like
`{ "queue": [ { "id","source","dest","status","mode","bytesTransferred","bytesTotal","filesDone","filesTotal","rateBytesPerSec","currentFile" } ], "summary": { "running","pending","failed" } }`
— **raw byte counters**; the panel computes % and ETA itself. With no
`transfers.json`, the Transfers panel is inert.

A missing or stale heartbeat, unreadable queue source, or stale active snapshot is
shown inline and pulls the menu-bar tint off green. A fresh active snapshot is
itself the authoritative liveness signal because a scheduler heartbeat may remain
unchanged throughout one long transfer. An idle queue snapshot may be old without
being wrong; configure `healthFile` to distinguish that normal case from a dead
queue producer.

Failed queue entries remain orange and countable in Transfers. When a fresh
source also reports running queue work, those past failures do not turn the
combined menu icon orange. Source errors, receipt attention, and a failed queue
with no running work still require attention in the combined icon.

### Optional delivery receipts V1

For a producer that publishes the additive CHOAM receipt contract, configure one
of `receiptFile` or `receiptCommand` on the matching source. The consumer retains
only opaque transfer, attempt, and optional queue-entry IDs plus the lifecycle
state. It never renders routes, paths, hosts, accounts, proof material, hashes,
or failure details.

The app is intentionally **not** a destination-evidence verifier. It validates
the V1 authorities, route, content expectations, real ISO-8601 timestamps, and
state-dependent lineage before retaining only its safe display projection. It maps
`COMMAND_ACCEPTED`, `QUEUE_ADMITTED`, and `DEFERRED` to pending; `ACTIVE` and
the verification/commit states to in progress; and `FAILED`/`CANCELLED` to
attention. Even a receipt whose producer state is `COMPLETED` displays as
**destination evidence required**, never delivered. An unreadable, oversized,
unsupported, or malformed receipt source is shown as receipt unavailable/malformed; an
unverified `COMPLETED` receipt is likewise attention-required. Both pull the
menu-bar transfer status off green. This is fail-closed: it supplies no
delivery evidence and does not change the legacy queue snapshot behavior when no
receipt source is configured.

Manager transfer commands remain separate from receipt sources. A command that
enqueues work can print exactly one admission line:

```text
SERVER_MONITOR_QUEUE {"sourceLabel":"workstation","queueID":"transfer-123"}
```

`sourceLabel` must equal a configured transfer source's label. Manager binds that
ID only to a fresh queue entry with the same source path, destination and mode.
It shows queued/running progress and routes View Queue to the existing entry's
queue, without offering a second enqueue through Manager Retry. The admission
is retained even when the command subsequently exits nonzero. Malformed or
ambiguous admission output never triggers an automatic enqueue retry. Commands
without this contract retain the exit-zero **delivery unverified** behavior.
Completed queue entries still require trusted destination evidence before any
delivery claim. Active entries also appear in the Files banner after app restart,
without recreating or resubmitting the original operation.

The Manager window's **History** tab reads `history.command`, which must print **one
JSON object per line**, each shaped like `{ "id","repositories":[…],"sourceMachine",
"targetMachine","startTime","endTime","status","filesTransferred","bytesTransferred","errors" }`.
Only `id`/`startTime`/`status` are required; the rest degrade gracefully. The
window is searchable, status-filterable (defaults to **Failed** for triage) and
newest-first, with click-to-drill detail. It also carries **Inventory** and
**Reclaim** tabs that activate once the tool exposes those as JSON (Reclaim is
read-only / dry-run only — the app never deletes).
History records summarize past sessions and do not contain the complete source,
destination, mode, and queue ID needed for an exact retry. Do not turn a History
row into a new MOVE from its display text. Queue retries must target the original
failed queue entry after its error is reviewed.
The History detail links to **Transfers → Queue**. A configured failed queue row
shows its producer error and a confirmation before running `retryFailedCommand`.
The app substitutes a restricted queue ID into one argv array, never a shell
string, and refreshes the queue after success. Configure this only after the
producer's exact failed-entry command is installed. A retry does not resolve a
destination conflict or make a MOVE safe to overwrite.

With a `manager` block configured, the window's **Files** tab is a dual-pane browser.
Each pane lists a chosen machine's directory (locally, or via `ssh ls` for a remote).
When `sshFallbacks` are configured, unreachable SSH targets are tried in order.
Navigate by double-clicking folders or the up button. **Drag a row from one
pane onto a folder (or the path bar) of the other** to transfer it *into that exact
directory*; a dialog shows the source, the `from → into` route, and **Copy**, **Move**
(only when `moveEnabled`), and **Cancel**. **Chicklets** are pinned root shortcuts
shown identically above both panes: right-click a folder (or use the path-bar bookmark)
to make one, click it to send a pane straight there, persisted to `chickletsPath`.

The **Transfers** tab has a read-only **Queue** section sourced from the same
`transfers.json` feeds as the menu panel, with running, pending, and failed counts.
Its **Manager logs** section contains only transfers launched from this window
during the current app session. A pending queue entry is not a running transfer;
neither section claims destination delivery from an exit-zero command alone.

Each launched transfer streams its combined output to a per-operation log under
`manager.logDir`; **Transfers → Manager logs** live-tails the selected one so you can watch the
low-level commands and inspect failures. A failed transfer **retries with exponential
backoff** (2, 4, 8, 16 seconds) up to `manager.maxAttempts` and then stops, so it can
never become a runaway loop, and you can **Retry Now**, **Stop**, or **Retry** a
finished one. An exit-zero Manager command means only that its configured process
exited zero; it is not delivery proof. The app only ever runs the argv you configure (plus a generic `ls`
against an ssh target you supply): no host names or tool specifics live in this repo.

## Protection config

Verify the machine's fail-closed invariants without mutating them. Each check is
a directly executed argv with a shared deadline; **exit 0 = OK, nonzero, timeout,
or invalid configuration = AT RISK**.

```bash
cp config/protection.example.json ~/.config/server-monitor/protection.json
$EDITOR ~/.config/server-monitor/protection.json
```

Schema (`config/protection.example.json`):

| Key | Meaning |
|-----|---------|
| `pollSeconds` | optional healthy poll interval (minimum 10; use a slow cadence such as 300 for deep audits). A failing read-only audit retries within 30 seconds until it passes. |
| `timeoutSeconds` | deadline applied to each check (default 30) |
| `checks[].id` | stable identifier for the invariant |
| `checks[].label` | name shown in the panel |
| `checks[].check` | argv executed directly; exit 0 = OK, every other result = AT RISK |
| `checks[].note` | optional hint shown when the check is failing (e.g. "needs admin") |

The panel shows a single **Protection: OK / AT RISK** badge (distinct from the VPN
verdict) and lists failing invariants. With no `protection.json`, the panel is
inert. If the file exists but is invalid, empty, or still awaiting its first result,
the app fails closed and will not show the combined menu-bar state as green.
Failed checks include the bounded runner's first diagnostic line and the most
recent audit time, so a missing executable or timeout is distinguishable from a
failed invariant. Prefer a command name resolvable through `PATH` over an
installation-prefix-specific absolute path when a package manager owns the tool.

The VPN Protection panel reports `pf_kill_active` as **Transfer gate: blocking
traffic**. This is the separate transfer client's PF containment, not ExpressVPN's
connection state or proof that the client process itself is paused. Darkmesh can
report VPN Connected and network GO while the gate protects a transfer incident.

**Check depth matters.** `launchctl print …` only proves an agent is *loaded*. For
a watchdog loop, also assert it is *running* (has a pid) and its status output is
*fresh* — a loaded-but-dead loop is the silent failure mode. The simplest robust
approach is one **composite audit** command that returns nonzero if anything in the
stack is missing/stale (e.g. darkmesh's `darkmesh-audit`), plus a binding check
(`transfer-vpn-doctor --check`: exit `3` = stale). A failing check turns the
menu-bar dot **off green** via the existing combined tint — so "green requires every
keep-alive service running" needs no app code, just these checks.

For darkmesh schema 3, use its composite read-only `darkmesh-audit` check. The
audit also fails when the signed supervisor/children/jobs are stale, a persistent
recovery breaker gives up, or the fail-closed packet-filter state is invalid.

## Infrastructure agent config

The bundled LaunchAgent is registered through `SMAppService` and is the single
background-activity owner for infrastructure automation. Copy
`config/infrastructure-agent.example.json` to the untracked config directory, or
let the component installers merge the entries they own.

| Key | Meaning |
|-----|---------|
| `schema` | configuration contract version; currently `1` |
| `statusFile` | atomically replaced supervisor health report |
| `persistentChildren[]` | foreground helpers to supervise and restart; each has a unique `id`, direct `command`, optional restart delay, and optional `maxSilenceSeconds` output watchdog |
| `scheduledJobs[]` | non-overlapping one-shot work; each has a unique `id`, direct `command`, interval, deadline, and optional run-at-start flag |
| `watchNetworkChanges` | use the native network path monitor to wake children that declare `networkChangeSignal` |
| `watchPaths[]` | optional file-metadata fallback for network configuration files |

The agent validates the whole file before applying it, writes status schema 2 every
30 seconds, keeps distinct jobs concurrent while preventing a second instance of
the same job, and terminates its children/jobs during shutdown. A persistent
child with `maxSilenceSeconds` must write progress to stdout or stderr. When its
log remains unchanged past that deadline, the agent sends `SIGTERM`, escalates to
`SIGKILL` after five seconds, and applies the normal restart delay. Configuration
updates are atomic and preserve entries owned by other ecosystem components. An
explicit operator `SIGUSR2` request recycles persistent children without
interrupting scheduled work; polling code never sends it.

Scheduled jobs record a run ID before launch. A timeout, signal termination,
or supervisor interruption can leave ownership unresolved. Status publishes
`runID`, `terminationUncertain`, and `terminationReason` while admission is
paused for that job. The supervisor persists a known reason with the run ID.
After interruption or when reading older ownership records, it reports that
there is no recorded completion for the run.
Each scheduled command starts in its own local process group. The supervisor
signals the group while it can still identify the original leader and retains
ownership if the group may still contain work after the leader exits.
After verifying the previous work and its descendants have stopped, set
`acknowledgeUncertainRun` on the same job to the exact run ID shown in status.
That acknowledgment permits a new run with its own ID.

Configuration schema 2 requires an explicit `completionScope` per scheduled
job. Select `local-process-group` only when all work stays in the launched
local group. The supervisor checks for remaining group members and holds
admission if the output stream also stays open after the leader exits.
Select `completion-receipt` for jobs that hand work to another machine,
detach, or otherwise leave the owned group. Existing schema 1 configurations
still work. In schema 1, `requiresCompletionReceipt: true` selects the receipt
contract and omitted scope is reported as `legacy-local-process-group`.

A receipt-producing command inherits
`SERVER_MONITOR_JOB_RUN_ID`. After it has confirmed completion of all work
for that run, it prints one JSON object on stdout with `schema: 1`,
`runID` equal to the inherited UUID, and `workFinished: true`. The supervisor
requires complete stdout of at most 8 KiB. A missing, malformed or different-run receipt
holds admission even if the command exits normally. Timeout, supervisor
interruption and an unresolved local process group still hold admission.
The configured command is responsible for establishing completion of the
work it handed off before issuing its receipt.
Status distinguishes the current job's configured scope from the last
recorded completion scope. Neither a successful command exit nor a
local process-group check supplies proof for work delegated elsewhere.

Set `maxScheduledJobsInFlight` at the top level to bound scheduled job
admission on this supervisor. The slot budget defaults to 4 and accepts
1–32. Set a job's `scheduledSlotCost` between 1 and the configured budget
to reserve more capacity for work expected to use more resources.
Jobs and legacy ownership records default to one slot. An admitted run
retains its original reservation until it finishes or its exact unresolved
run is acknowledged and replaced. A budget reduction lets admitted work
finish and can postpone replacement until enough slots are available.
For recurring disk-intensive maintenance, set `deferWhileInteractiveReads`
on the scheduled job. The agent keeps pending starts queued while Server
Monitor holds a lease for storage refresh, catalog search, or copy
verification. Already admitted launches and running jobs continue.
Interactive reads can still proceed when a lease is unavailable, and
jobs that use the lease wait for the next normal admission pass.
Status reports the limit, the number of held slots,
and the run IDs of holds whose jobs were removed from the configuration.
`removedJobOwnership` includes the original run start and any recorded
reason. Storage shows the reason and run ID when a linked catalog job has
been removed and its hold remains.
To acknowledge a removed job's hold, restore its configuration and verify
the prior work has stopped before acknowledging the exact run ID.

Slot costs coordinate admissions. Set per-process limits separately when a
local command needs a CPU or open-file ceiling.

Set `maxScheduledStartsPerMinute` at the top level to limit admitted starts
across scheduled jobs. The default is 60 and the accepted range is 1–120.
Reservations are recorded before launch and survive supervisor restart.
When the budget is exhausted, a job keeps one pending request. The
supervisor reserves capacity for the oldest eligible request when active
runs can finish and free enough slots. An unresolved hold that prevents that
request from fitting still permits other requests within its remaining
budget. Later timer
ticks coalesce while a job is waiting, and changing or removing a job
discards its pending request.
Status reports the limit and the number of reservations in the current
60-second wall-clock window.

Scheduled jobs can set `cpuLimitSeconds` (1–86400) and `openFileLimit`
(32–65536). The operating system applies these as per-process ceilings inherited
by local descendants. The wall-clock deadline starts at admission, including
time spent preparing to launch. A command whose deadline expires before
launch is not started. Jobs with unspecified resource limits retain their
inherited limits.

## Versions config

Surface the version and build of the app itself plus the tools it monitors, in a
compact **Versions** section at the bottom of the menu. The app's own version and
build come straight from its bundle and are always shown, so this file is only for
the external tools.

```bash
cp config/versions.example.json ~/.config/server-monitor/versions.json
$EDITOR ~/.config/server-monitor/versions.json
```

Schema (`config/versions.example.json`):

| Key | Meaning |
|-----|---------|
| `components[].label` | name shown in the list |
| `components[].command` | bounded argv executed directly; the first non-empty stdout line is the version |
| `components[].enabled` | optional; set `false` to skip a component |
| `releaseManifestPath` | optional absolute path to a local copy of the tap's `darkmesh-release-manifest.json` |
| `rollbackArchives` | optional map from manifest component keys to absolute local archive paths |
| `components[].manifestComponent` | optional exact component key in the manifest, such as `choam`. Configure `command` to report the installed version only |
| `components[].runningCommand` | optional argv that reports the version of the running service, using the same version string format as the installed check |
| `components[].commandOutput` | optional `releaseIdentity` to decode a structured installed release observation |
| `components[].runningCommandOutput` | optional `releaseIdentity` to decode a structured running release observation |

The first non-empty line of stdout becomes the version string; a nonzero exit or
empty output shows as `unavailable` in red. Commands run **lazily**: the first time
you expand the Versions section and whenever you click **Refresh**, then cached.
They never run on a status poll, so a heavyweight probe (a JVM CLI, `brew`, an
`ssh` to another host) costs nothing until you actually look. As with the other
panels the app only runs the configured argv positionally (no interpolation, so
paths with spaces or metacharacters cannot inject) and reads stdout; no tool names
or host paths live in tracked source. With no `versions.json` only the app's own
version is shown.

With a manifest component configured, the section shows packaged and running
versions alongside the installed version. Missing evidence is shown as unknown.
Reported version strings are compared literally. Matching strings do not
establish artifact identity or upgrade and rollback compatibility.
The Versions panel compares declared Darkmesh status schemas for the packaged
pair and in each packaged-to-running direction. Running `releaseIdentity`
observations can supply `statusSchemasPublished` for Darkmesh or
`darkmeshStatusSchemasAccepted` for Server Monitor as arrays of positive integers.
Absent or ambiguous running observations show unknown. These checks cover
status document decoding only.
The packaged Darkmesh comparison with this app reads the same accepted
schema list used by the app's live status decoder.
On Versions refresh, configured rollback archives are read locally and compared
with the manifest's previous-package digest. The check accepts regular files
up to 512 MiB and shares a ten-second reading budget. A digest match establishes
archive identity only.
When the manifest provides the archive byte count, it must match as well.
The panel also compares the previous Darkmesh package's declared schema to
this app's decoder when the manifest identifies that package.

Structured probes emit one JSON object with schema `1`, a `version`, and
optional `sourceCommit` and `artifactSha256` values. Supply only independently
observed values. The hash must identify the release archive recorded in the
manifest, since the hash of an extracted executable measures different bytes.
The panel reports each identity field as matching, different, or unknown.

Good version sources: a brew package (`brew list --versions <name> | awk '{print
$NF}'`), a checkout's revision (`git -C <path> describe --tags --always --dirty`),
or a tool's native `--version`.

## Why these live outside git

These files carry **per-machine paths and operational specifics** that are
intentionally kept out of the public repository. They are synced across your own
machines **out-of-band** (e.g. via your file-transfer tooling), **not** through
git. Treat them like `.env`: local, private, and never staged. The repo's
`.gitignore` already excludes `*.local.*` and `config/worker.json` as a backstop.

## Storage Status and Sietch search

The menu shows filesystem-available bytes for the current home drive, refreshed
when opened and once per minute. **Storage Status** opens a machine → mounted
filesystem hierarchy. Opening it runs local `df -Pk`. Explicit refreshes
contact configured peers only, with one known-host-only SSH query per peer,
at most 32 peers per refresh and a shared time budget. Each peer also has an
individual refresh. The last successful readings and refresh position are
cached under the private `StorageCache` directory in Server Monitor's
Application Support folder. Cached readings show their original observation
age. Legacy readings are reused only for the same configured target. APFS volumes can share
capacity; do not sum rows as independent physical disks.

Optional private configuration: `~/.config/server-monitor/storage.json`, based on
[`config/storage.example.json`](config/storage.example.json). `hosts` maps peer
addresses to existing SSH aliases for account/key routing. No credentials or
private topology belong in tracked configuration.

An optional host `machineID` binds its storage observations to the enrolled
Darkmesh machine UUID. Explicit peer refreshes check the remote machine identity
before and after reading capacity over existing trusted SSH. A missing or
different identity leaves the last observation untouched. An already verified
reading can follow an SSH alias or address change for the same enrolled UUID.
Use the same UUID for the machine's Sietch origin where applicable.

**Search Sietch** queries an existing source selected in the Catalog picker:

The Infrastructure overview's Refresh action reads root metadata from up
to eight configured local offline indexes, with a shared five-second
budget and up to 32 roots per index. The app retains the last successful
reading if an index is temporarily unavailable. Overview, Diagnostics and
`sm doctor` use those readings. Revision observation, exchange and index
read times are distinct. An old revision does not prove that an unchanged
drive has gone unscanned.

- `offlineCatalog`: a local CHOAM offline index. To show scheduled
  permission failures or deferred scans, set `maintenanceJobID` to the catalog maintenance job's
  exact Infrastructure Agent ID. With a custom supervisor status file, also
  set `maintenanceStatusPath` to its absolute local path. The app checks
  configured local supervisor reports while running and on Refresh.
  An optional `physicalDevices` array maps `origin` and `root` UUIDs to an
  operator-assigned `physicalDevice` UUID. Give all roots on the same physical
  drive the same device UUID, including roots with different mount paths or
  display names. Search counts distinct identified devices across the published
  locations for each digest, and shows unmapped locations separately. These
  counts describe catalog observations and carry no current availability claim.
  A device mapping can also provide `localRootPath` (the absolute, canonical
  mounted root) and `localVolumeUUID` (the mounted volume identity). For
  displayed rows with both fields, search checks local paths and reports
  readable regular files whose size and volume agree with the mapping. The
  check is local metadata only and does not reread the file contents.
  For a readable mapped copy up to 1 GiB, `Verify local bytes` explicitly
  compares its contents to the catalog SHA-256. The read has a 20-second
  budget, requires stable file identity, and leaves the catalog untouched.
  The Availability filter applies to the current bounded search page. Use
  Next page to continue even if no locations matched on this page. Missing
  mappings and unchecked paths appear as unknown. The copy group also counts
  distinct mapped drives with a matching byte verification on that page
  in the last five minutes. The count describes past verification.
  For an enrolled SSH peer, a device binding can specify an absolute
  `remoteRootPath` and its Unix `remoteRootIdentity` as `device:inode`.
  The peer's enrolled `machineID` must equal the binding's catalog origin.
  `Check remote copy` reads metadata on demand and verifies SHA-256 for files
  up to 1 GiB. Files above that limit receive a metadata check only.
  The SSH read has a 20-second deadline and checks the peer, root, and file
  identity before and after the read. The catalog and remote files are
  read-only. Search and the local availability filter initiate no SSH probes.
  A matching remote byte verification can contribute to the recent verified
  device count, with each mapped device counted once.
- `sqliteCatalog`: CHOAM's existing Sietch catalog index (`files`, `files_fts`,
  `catalog_sources`). Name/path uses an FTS phrase. CID and Hash use exact matches.
  Search spans every machine/drive already in this index.
- `sqliteRegistry`: Sietch `content_locations`. CID uses exact match; other modes
  search the path literally (the registry has no hash column).
- `flatFile`: local UTF-8 catalog, streamed as raw TSV lines with a byte cursor.
  Search matches literal text anywhere in a line, regardless of the Match picker.
  Remote flat files should use their existing server-side SQLite index instead.

SQLite runs read-only on its owning machine, optionally via `ssh`, with the
configured `sqlite` binary (default `/usr/bin/sqlite3`). A modern SQLite with FTS5,
JSON output and `.progress` is required; Homebrew SQLite can be configured on Macs
whose system SQLite cannot open the FTS database. No catalog is rebuilt, imported,
transferred, indexed, fetched through IPFS, or modified by this UI.

Queries run only on Search/Return/Next, never per keystroke. Each page replaces
its predecessor: at most 50 displayed rows, one lookahead row, keyset pagination,
1 MiB captured output, a 2 MiB SQLite cache and a 10-million-opcode query budget.
There is one active query per window and a 15-second local process deadline.
Flat-file pages have 64 KiB chunks, a 1 MiB maximum line, and a 32 MiB / three-second
scan budget. Next continues after budget exhaustion even when a page has no hits.
Catalogs should remain unchanged while paging; restart a search after an index
refresh. Result dates are historical observations, never current file-presence
proof. Only indexed sources are searchable; this view makes no completeness claim
about files that have never been cataloged.

## Local ideas schedule

`sm ideas enable` adds only the `agent-ideas` job to the existing infrastructure
configuration. The CLI resolves the local Node and collector paths at installation.
The job uses local-process-group completion, a 900-second interval, run-at-start,
a five-second CPU limit and a 20-second timeout. `sm ideas disable` removes that
entry. Both operations preserve unrelated services and use atomic file replacement.
See the [inbox specification](docs/IDEAS.md) for source compatibility and retention.
