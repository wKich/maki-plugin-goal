# Core changes required for full goal-mode parity

The Lua plugin in this repository implements the narumiruna/pi-goal model on
top of maki's existing mailbox, autocmd, and prompt-hint APIs. This document
records the host changes needed for the parts Lua cannot reach, in priority
order.

Legend: **P0** blocks non-TUI goal mode; **P1** removes a behavioral difference;
**P2** is optional parity; **P3** is presentational.

## What maki already provides

- **Settled continuation.** `maki.session.notify(text, { wake = true })` queues
  an observation and asks the UI to start a run. The UI claims the wake only
  when the session is idle, no user input is queued, and no prompt is open
  (`takes_wake`, `maki-ui/src/app/mod.rs:2305`). A queued user turn runs first
  and picks up the notices itself; the wake is claimed exactly once
  (`start_woken_run`, `maki-ui/src/app/queue.rs:301`).
- **Goal-owned run detection.** A mailbox wake starts a run with an empty user
  message, and the UI fires `TurnStart` with empty text
  (`maki-ui/src/app/queue.rs:315`, `queue.rs:336`). A user prompt carries text.
  The plugin uses this instead of a new source field.
- **Append-only goal contract.** `register_prompt_hint` contributes to the
  system prompt and later changes are context updates
  (`maki-lua/src/api/tool.rs:1129`, `maki-agent/src/agent/frame.rs:368`). The
  frame is not rebuilt for a hint change.
- **Per-session state and timers.** `maki.session.data_dir()` scopes plugin
  files to one session; `maki.async.spawn`/`sleep` provide wake timers; the
  `TurnStart`, `ToolStart`, `TurnEnd`, `TurnError`, `CompactionDone`,
  `SessionFocusChanged`, `SessionEnd`, and `SessionReset` autocmds provide the
  counters and lifecycle signals.
- **Token accounting.** `TurnEnd` carries per-run token usage and `num_turns`
  (`maki-lua/src/agent_autocmd.rs:72`), so goal-origin turns charge terminal
  turns and model round-trips without counting compaction summaries.
- **Reload and restart signals.** `SessionEnd` distinguishes `reload` from
  `shutdown`/`replaced`/`completed`/`delete`/`reset`/`load`, and
  `SessionFocusChanged` fires after `/reload`. The plugin marks reload-pending
  goals, reschedules wait deadlines on focus, and pauses goals armed by a
  previous plugin process using a per-load `boot` identity. Reload restores
  driving; a real restart still pauses because no host-owned driver exists.

No core change is needed for one goal per session, the three terminal tools,
automatic-turn and no-progress limits, wait deadlines, status hints, or
settings.

## P0: non-TUI wake consumer

Goal mode cannot continue under `maki -p`, SDK mode, or ACP today.

Evidence:

- The plugin UI action sender exists only for a TTY:
  `(interaction == Interaction::Tty).then_some(ui_action_tx)`
  (`maki-lua/src/runtime.rs:5805`).
- `maki.session.prompt` is a UI roundtrip and fails with
  `no interactive UI attached` when there is no sender
  (`maki-lua/src/api/session.rs:1128`,
  `maki-lua/src/api/util/command.rs:25`).
- Mailbox wakes are claimed by `maki-ui`'s app loop
  (`maki-ui/src/app/queue.rs:301`); headless drivers have no equivalent.
- ACP runs its own agent loop and does not dispatch turn autocmds yet
  (`maki-lua/src/api/autocmd.rs`, "Drivers are not all caught up").

Needed:

- A host-owned settled dispatcher for non-TUI drivers, or a
  `maki.session.wake()` primitive that starts one run when the agent loop is
  idle. It must respect queued input, retries, compaction, and cancellation the
  way `takes_wake` does.
- Turn autocmds (`TurnStart`, `TurnComplete`, `TurnEnd`, `TurnError`) under ACP.
- A hard cap for plugin-started turns in `-p`/ACP, so a goal cannot run forever
  in automation. Reuse `--max-turns`/`--max-budget-usd` or a plugin-declared
  limit.

Acceptance: `maki -p "/goal <objective>"` continues until a terminal tool or
the configured limit; ACP does the same; a queued user message still wins.

## P1: cancel a pending wake

Pause, clear, and edit cannot retract a wake that is already queued.

Evidence:

- `maki.session.notify` returns `(true, err)` and no handle
  (`maki-lua/src/api/session.rs:1159`).
- `SessionMailbox` exposes `claim_wake` to the UI but no Lua-facing cancel
  (`maki-ui/src/app/queue.rs:301`).

Needed: `maki.session.cancel_wake({ session = id })`, or a wake handle with
`:cancel()`. The plugin would call it from `/goal pause`, `/goal clear`, and
`/goal edit`.

Workaround today: the continuation text names the goal id, the tools reject a
stale id, and an inactive contract is appended. A cancelled goal can still cost
one model turn.

## P1: early turn termination from a terminal tool

`goal_complete`, `goal_blocked`, and `goal_wait` cannot end the run. The agent
continues until the model chooses to stop.

Evidence:

- Tool handlers return text or `{ llm_output, is_error }`; no stop flag
  (`maki-lua/src/api/AGENTS.md`, error convention).
- The agent loop decides whether to issue another request; the tool result does
  not end the batch (`maki-agent/src/agent/run.rs`).

Needed: a `stop = true` field in a tool result, or
`ctx:finish({ stop = true })`, which ends the tool batch and the run after
delivering the result. pi-goal relies on this for `goal_complete` and
`goal_wait`.

Workaround today: the tool text tells the model to stop; a misbehaving model
gets one extra response, and the plugin's limit counters apply.

## P1: pause aborts the in-flight turn

`/goal pause` stops future continuation, but the current turn keeps running.

Evidence: `BuiltinAction` has no cancel or interrupt action
(`maki-lua/src/api/util/command.rs:710`); only the host's Esc path cancels a
run, and no Lua API reaches it.

Needed: a `cancel`/`interrupt` builtin action, or `maki.session.cancel()`, with
the same permission gate as sending a prompt.

Workaround today: the user presses Esc; `TurnEnd(reason = "cancelled")` pauses
the goal.

## P2: fork lineage

A forked session gets a new id, so the plugin cannot find the parent's goal.

Evidence: `session.data_dir` is keyed by session id
(`maki-lua/src/api/session.rs:538`); the `maki.session.read` snapshot carries
`id`, `cwd`, model, status, usage, and queue, but no parent or lineage
(`maki-lua/src/api/session.rs:194`).

Needed: expose the parent session id on read or a fork hook, or copy plugin
data when a session is forked. Then the plugin can restore the goal on a
compatible fork, as pi-goal does.

## P2: turn source metadata

TUI works because a mailbox wake fires `TurnStart` with empty text, while a user
turn carries text. That inference is unavailable headless and fails for an
image-only user message.

Evidence: `TurnStart { text }` only
(`maki-lua/src/agent_autocmd.rs:31`); `TurnEnd` has reason, usage, and counters
but no origin (`agent_autocmd.rs:72`).

Needed only once P0 lands: `source = "user" | "plugin" | "wake"` on turn
events, or an equivalent marker. This gives exact goal-owned accounting and
stale-epoch handling without text inference.

## P2: workflow mutex / plan-mode coexistence

Goal work and plan mode (or another workflow plugin) have no mutual exclusion.
The plugin can read `maki.session.read().mode` and refuse to start or pause on
`ModeChanged`, but that is cooperative, not a lock.

Needed only if multiple workflow plugins must exclude each other. A small
named-owner lock, released on pause/clear/session end, is enough.

## P2: provider usage reset hints

Usage-limit recovery needs the provider's reset time. `maki.provider.usage`
exists on integration branches (`5810b445`) but not on the current checkout;
the plugin falls back to pausing on a quota-shaped `TurnError`.

Needed: land that API on the release branch, or expose the reset hint through a
stable call. The plugin already treats it as optional.

## P3: deterministic hidden contract placement

Prompt hints live in the system prompt at frame build and become context
updates mid-session. pi-goal appends one hidden contract at a fixed history
position and supersedes it with another block.

Behaviorally the model sees the same rules and the request stays append-only.
Change this only if exact prompt structure or a byte-identical cache prefix
across implementations matters.

## P3: status bar segments

`maki.ui.status_segment` exists on integration branches (`2b6aaeeb`); the
current checkout uses `set_status_hint`. Presentational only.

## Upstream tests to add

- A mailbox wake starts exactly one run after queued input drains, and a user
  prompt wins (`maki-ui/src/app/tests.rs`, `a_pending_wake_is_work_only_while_it_may_run`).
- A cancelled wake produces no turn (after P1).
- A tool returning `stop = true` ends the run with no further request (after
  P1).
- `maki -p` and ACP continue a goal until a terminal tool or limit (after P0).
- A fork inherits the goal (after P2).
- Turn source is correct for user, wake, and plugin prompts (after P2).

## Invariants to preserve

- Do not rebuild `system` or `tools` mid-session; the goal contract stays a
  hint/context update (`AGENTS.md`, append-only requests).
- New event fields and enum variants keep the public serde rules: add only,
  with defaults; a new non-`ContentBlock` variant needs a `LOG_FORMAT_VERSION`
  bump.
- Dropping a wake, a timer, or a goal handle must not call into the Lua VM from
  a collector context.
