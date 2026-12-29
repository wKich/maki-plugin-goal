# Design

## Context

See `proposal.md` for motivation. Current constraints in the plugin and host:

- `TurnStart` carries only `data.text`; a turn woken by background work has empty text, the same as a plugin mailbox wake. There is no turn-source field.
- `on_turn_start` currently classifies every empty-text turn as `origin = "goal"` (`lua/goal/runtime.lua:963`), and `on_turn_end` increments `no_progress_turns` for goal-origin turns with zero tool calls (`runtime.lua:1045-1051`).
- A background wait sets `wait_kind = "background"` and `wait_started_at` (`runtime.lua:886-908`), and `wait_timeout_ms` currently pauses any wait on timeout (`runtime.lua:220-224`, restore path `1263-1265`).
- The host keeps the session status `working` while background tasks run (`maki-ui/src/app/mod.rs:2425-2432`).
- Plugin state is runtime + per-session `goal.json`; no host changes are available for this change.

## Goals / Non-Goals

**Goals:**

- Exclude host background-woken turns from no-progress counting without disabling the no-progress guard for plugin-driven goal turns.
- Keep token and automatic-turn accounting for every automatic (empty-text) turn.
- Prevent background waits from pausing while the host still reports active work, and recover automatically when the session is idle or the idle event was missed.
- Keep provider-error waits bounded by `wait_timeout_ms` and keep legacy state/wait behavior compatible.

**Non-Goals:**

- Adding or relying on a host turn-source field or idle hook.
- Removing `no_progress_turns` or changing `max_automatic_turns` semantics.
- Retracting already queued mailbox wakes.
- Changing reviewer verdicts or multi-goal behavior.

## Decisions

### 1. Track plugin-initiated wake provenance

Add a runtime-only per-session `expected_wake` boolean to the session entry. `M.wake` sets it when `maki.session.notify(..., { wake = true })` succeeds. Because the mailbox coalesces wakes per session, a boolean is enough.

On every `TurnStart`, consume the flag and classify:

- `text ~= ""` -> `origin = "user"`; the user turn wins and drains the mailbox notice, so the flag is cleared.
- `text == ""` and `expected_wake` was set -> `origin = "goal"`.
- `text == ""` and no expected wake -> `origin = "host"` (background-task completion or other host wake).

Clear the flag on pause, clear, edit, forget, and session teardown alongside timer/review cleanup. The restore path schedules a reviewer instead of waking, so it does not need a flag. A plugin wake coalesced with a host completion still runs the continuation text and is reasonably treated as a goal wake for that one turn; the next host wake has no flag.

Alternatives considered:
- Inspecting the latest transcript message for a background-task notice is fragile against host wording and localization.
- Treating every empty-text turn as non-progress would disable the real stall guard.
- Removing `no_progress_turns` loses protection when the reviewer keeps returning `continue` and the model keeps replying without tools.

### 2. Split automatic accounting from no-progress accounting

Both `goal` and `host` turns are automatic: charge their token usage and add `num_turns` to `auto_turns` as today. Keep `goal.waiting` early returns and disposition precedence unchanged.

For `no_progress_turns`:

- `goal` turn with `tool_calls == 0`: increment.
- `goal` turn with tools: reset to zero.
- `host` turn with tools: reset to zero (real progress happened).
- `host` turn with no tools: leave the counter unchanged.

User turns still reset counters and `wait_started_at` and remain the only user-origin accounting path.

### 3. Re-check session status when a background wait times out

Extract the wait-timeout decision so `handle_timer` and the `restore_session` timeout branch share it:

- `wait_kind ~= "background"` (provider error or legacy wait): pause with the existing `wait timed out after ...` (or `wait timed out` on restore) reason.
- `wait_kind == "background"`: read `maki.session.read({ session = id }).status`.
  - `idle`: clear the wait, cancel the timer, enforce budget and limits, save/refresh, and schedule one reviewer evaluation (same behavior as `SessionStatusChanged("idle")`).
  - `working` or `needs_input`: keep waiting, reset `wait_started_at` to now, save, and re-arm the timer for another `wait_timeout_ms` interval.
  - missing or other status: fail closed and pause with the wait-timeout reason, preserving protection for a lost session/state.

Re-arming while working makes the timeout a status health check rather than a pause, and still recovers if a `SessionStatusChanged("idle")` event was missed. A background task that stays active forever leaves the goal visibly `waiting: waiting for background work` until the user pauses or stops the task; that is preferable to pausing work that is still running.

## Risks / Trade-offs

- A plugin wake coalesced with a host wake is counted as a goal turn; it carried the plugin continuation, so counting it as one goal turn is acceptable and bounded.
- If a user message arrives with a plugin wake pending, the flag is cleared on the user turn; any notice delivered in that run is still seen, and the following host turn is not miscounted.
- Setting `wait_timeout_ms = 0` disables both provider timeouts and background re-check ticks; background waits then rely on idle events plus restore/focus checks. This is the existing opt-out behavior and is documented.
- No persisted schema changes: `goal.json` stays compatible forward and backward; rollback to the current plugin restores the previous pause behavior.

## Migration Plan

No data migration. Reload the plugin (`/reload`) to pick up the runtime changes; existing paused goals resume with the new behavior. Rollback needs only reverting the Lua changes because state files are unchanged.
