# Proposal

## Why

The current plugin lets the model mark a goal complete on its own claim, can misreport token accounting and elapsed time, leaves prompt objective text unguarded against injection, and does not robustly handle compaction, waiting, reload, or process restart. These gaps make goal mode feel unreliable compared with opencode v2's reviewer-driven loop, while several host-level gaps remain core changes recorded in `CORE_CHANGES.md`.

## What Changes

- Verify completion independently: `goal_complete` runs a no-tools reviewer agent session over the objective and relevant transcript evidence before accepting completion. Rejection returns the reviewer's reason and optional next step as a tool error.
- Handle explicit user stop intent: a user turn whose message clearly asks to stop, pause, cancel, or abandon the goal pauses the goal and suppresses automatic continuation after that turn.
- Correct accounting and state transitions: charge terminal goal turns before status early-return, ignore compaction-summary responses in automatic-turn counting, fix `/goal edit` elapsed-time loss, make `TurnError`/`TurnEnd` transitions deterministic, and define wait vs budget/limit precedence.
- Harden objective prompts: XML-escape and wrap objective text as untrusted task data in contract, kickoff, resume, continuation reminder, and reviewer prompts.
- Add compaction awareness: after `CompactionDone`, re-surface the objective for the next model run without starting an extra turn; stop compaction summaries from consuming automatic-turn budget.
- Bound waiting: keep `default_wait_ms` polling behavior but add a configurable maximum continuous-wait timeout (default 30 minutes) that pauses a still-waiting goal when it fires without a user turn or progress.
- Improve session lifecycle: distinguish `SessionEnd` reasons so `/reload` restores active/waiting goals and timers on the next focus, while shutdown/restart pauses goals armed by a previous plugin process; refresh the status hint on focus.
- Persist state atomically and remain backward-compatible with existing `goal.json` files by defaulting new fields.
- Leave non-TUI wake consumption, wake cancellation, early tool stop, in-flight pause abort, fork lineage, and turn-source metadata out of scope; they remain in `CORE_CHANGES.md`.

## Capabilities

### New Capabilities

- `goal-mode`: Session-scoped goal lifecycle, continuation safety, completion verification, prompt contract, waiting, persistence, and host lifecycle handling.

### Modified Capabilities

- None.

## Impact

- `lua/goal/runtime.lua`, `lua/goal/tools.lua`, `lua/goal/state.lua`, `lua/goal/commands.lua`, `lua/goal/status.lua`, `lua/goal/init.lua`
- `README.md`, `CORE_CHANGES.md`
- Existing permissions remain sufficient: `agent`, `fs_read`, `fs_write`, `session_read`, `session_write`. Reviewer sessions use no tools, so no new tool permissions are needed.
- Goal state gains backward-compatible fields such as `boot`, `waiting_since`, and `reload_pending`; settings gain `wait_timeout_ms`.
- No break to existing `/goal` commands or tools; completion behavior becomes stricter only when a completion claim is rejected by the reviewer.
