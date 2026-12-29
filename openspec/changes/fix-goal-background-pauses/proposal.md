# Proposal

## Why

Multi-item goals driven by background subagents pause themselves after each item for reasons that are not real blockers: host background-task completion wakes are counted as goal no-progress turns, and a long-running background wait hits `wait_timeout_ms` while the session is still working. Both force the user to run `/goal resume` repeatedly instead of letting the reviewer-driven loop continue.

## What Changes

- Track plugin-initiated wakes per session so an empty-text turn is goal-origin only when the plugin asked for it. Empty-text turns woken by host background work are host-origin automatic turns.
- Count `no_progress_turns` only for plugin-woken goal turns. Host-woken turns with no tool calls leave the counter unchanged; host-woken turns that call tools reset it. Token usage and `auto_turns` still include all automatic (goal and host) turns.
- Treat `wait_timeout_ms` on background waits as a status check instead of an unconditional pause: while the session reports `working` or `needs_input`, extend the wait and re-arm the timer; when it is `idle`, clear the wait and schedule the reviewer; only pause when the status is neither idle nor working. Provider-error waits and legacy waits still pause on timeout.
- Update the goal-mode spec and documentation for host-woken turn accounting and background wait timeout behavior.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `goal-mode`: background/host-woken turn accounting (no-progress exclusion) and background wait timeout semantics change.

## Impact

- `lua/goal/runtime.lua`: wake provenance tracking, turn origin classification and accounting, background wait timeout recheck in timer and restore paths.
- `lua/goal/state.lua`/`status.lua`: no persisted state changes; status text may clarify waiting timeout behavior if needed.
- `README.md`, `CORE_CHANGES.md`: document that long background work no longer pauses on wait timeout and that host notification turns do not count as no-progress.
- No maki core changes; uses existing `TurnStart`, `maki.session.notify`, `maki.session.read`, and timer APIs.
