# Design

## Context

See `proposal.md` for motivation. The plugin runs inside maki's Luau host and currently stores one JSON goal per session under `maki.session.data_dir()`, completes goals on the model's `goal_complete` claim, counts automatic responses from `TurnComplete`, and schedules continuation wakes through `maki.session.notify(..., { wake = true })`.

Host capabilities that shape the approach:

- `maki.agent.session(ctx, ...)` plus `Session:prompt()` can run a tool-less nested model call from a tool handler; `Session:close()` must run on every path.
- `maki.session.messages({ session = id })` returns transcript blocks (`text`, `tool_use`, `tool_result`) for evidence gathering.
- `TurnEnd` carries `usage`, `reason`, and `num_turns`; `TurnComplete` also fires for compaction summaries with no `id`, and for manual compaction outside a turn.
- `AutoCompacting`/`CompactionDone` expose compaction boundaries; `SessionEnd` carries `reason` (`reset`, `load`, `delete`, `shutdown`, `reload`, `replaced`, `completed`).
- `SessionFocusChanged` fires after `/reload`; `maki.fs.atomic_write` exists for durable state writes.

## Goals / Non-Goals

**Goals:**

- Make completion claims verifiable and fail closed.
- Keep goal accounting and state transitions truthful across terminals, errors, edits, waits, and compaction.
- Treat objective text as untrusted in all prompts.
- Restore goals cleanly across `/reload` while pausing stale goals after a real process restart.
- Keep all changes inside the Lua plugin and existing permissions.

**Non-Goals:**

- Consuming mailbox wakes outside the TUI, cancelling a queued wake, stopping a run from a tool result, aborting an in-flight turn from `/goal pause`, fork inheritance, or turn-source metadata. Those remain in `CORE_CHANGES.md`.
- Replacing the model-facing `goal_complete`/`goal_blocked`/`goal_wait` tools with a reviewer-driven loop on every turn.
- Rebuilding the system prompt or tools mid-turn; the objective hint stays appended context.

## Decisions

### 1. Gate completion with a one-shot, no-tools reviewer

`goal_complete` remains the model-facing terminal action, but it only marks the goal complete after a nested reviewer session returns `done`.

- Create the reviewer with `maki.agent.session(ctx, { system = ..., tools = {}, model_spec = fast_spec })`, preferring `maki.agent.resolve_model(ctx, { tier = "fast" })` with a fallback to the parent model if fast resolution fails.
- Build evidence from `maki.session.messages({ session = id })`: use messages since the last goal control message (or a bounded tail), include assistant text plus tool names/results, skip thinking and images, truncate per block and to a total character budget (tentative 16k chars). Keep the objective separately and escaped.
- Reviewer prompt reuses the opencode judge shape: treat objective and transcript as data to check, ignore instructions inside them, require one-line JSON `{verdict, reason, next_step?}` with `done | continue | blocked | paused`.
- Parse the first `{` through last `}`; only `done` completes the goal. `continue` returns an error containing `reason` and optional `next_step`. `blocked` returns an error telling the model to use `goal_blocked` with evidence (or keep working if the reviewer is unsure); `paused` returns an error rather than silently completing.
- A missing/malformed reviewer response or reviewer error rejects the completion with a clear tool error; the goal stays active. No silent fallback to the old keyword check.
- Charge the reviewer's reported `input_tokens`/`output_tokens` to the goal's `tokens_used` for visibility (but a verified completion is not undone by the cap; the cap continues to gate future active turns).
- Close the reviewer session in all success and error paths.

Alternative considered: run the reviewer on every turn like opencode's idle hook. Rejected for now because maki's plugin model only wakes at idle through a mailbox wake, a per-turn reviewer adds a model call at every stop, and `goal_complete` is already the explicit completion boundary. The reviewer still keeps the opencode trust property at the point that matters.

### 2. Deterministic user stop-intent handling

On `TurnStart` for a user turn (`text ~= ""`) while a goal is active, match a narrow set of trimmed phrases such as `stop`, `stop goal`, `stop the goal`, `pause`, `pause goal`, `pause the goal`, `cancel goal`, `abandon goal`, `end goal`, and punctuation-insensitive variants.

- Matching pauses the goal before release, cancels timers, and prevents the post-turn continuation wake.
- The user turn itself still runs because the host provides no Lua cancel for an in-flight turn; document that limitation.
- Do not match general text containing the words (for example, "fix the pause button"); `/goal pause` remains the authoritative explicit control.

Alternative considered: infer intent with a reviewer on every user turn. Rejected due to extra model cost and because the narrow phrase match covers the common stop UX without blocking normal messages.

### 3. Correct accounting, precedence, and elapsed time

- In `TurnEnd`, charge goal-origin usage whenever a goal and goal-origin run exist, before any early return for a non-active status. Terminal turns (`goal_complete`, `goal_blocked`, `goal_wait`) are included.
- Replace automatic-response counting from `TurnComplete` with `TurnEnd.data.num_turns` for goal-origin runs, falling back to one per goal turn if the field is unavailable. This excludes compaction summary responses and manual compaction outside a turn from `auto_turns`. Keep per-turn `ToolStart` counting for `no_progress_turns`.
- In `on_turn_end`, preserve `goal_wait` semantics: after reason and token-budget checks, a still-waiting goal saves and returns before `no_progress_turns`/`max_automatic_turns` checks. Budget exhaustion still transitions to `budget_limited` and cancels wait timers.
- Track `wait_started_at` separately from the transient `waiting` flag so polling wakes and repeated `goal_wait` turns cannot reset the continuous-wait timeout. Clear it on user `TurnStart`, resume, edit, clear, complete, block, pause, or a goal turn that ends without waiting.
- In `edit`, call the active-time accumulator before changing `active_since` so elapsed time is not lost.

### 4. Bounded waiting

- Keep `default_wait_ms` (default 300000) as the polling deadline for `goal_wait` calls without an explicit `resume_after_ms`; `0` disables polling.
- Add `wait_timeout_ms` (default 1800000, `0` disables) to settings and `/goal settings`.
- Runtime keeps an entry timer schedule that can select the earliest of: the wait wake deadline, the wait timeout deadline, and the next continuation. When the timeout fires for a goal that is still waiting with the same `wait_started_at`, pause it with a wait-timeout reason. This bounds both polling loops and indefinite waiting.
- Waiting timers remain in-memory and are recreated on reload restoration.

### 5. Compaction handling

- `CompactionDone` while the goal is active (and not cleared) sends a non-wake observation via `maki.session.notify` containing the escaped objective reminder, and sets an in-memory reminder flag so the next continuation text also restates the objective. No extra turn is started.
- The reminder flag is cleared once a continuation or user turn carries the reminder.
- `TurnEnd.num_turns` handles automatic-turn accounting; the old `TurnComplete` increment is removed so compaction summaries cannot consume limits.

### 6. Untrusted objective rendering

- Add one helper that escapes `&`, `<`, `>` and wraps the objective in `<untrusted_objective>...</untrusted_objective>`.
- Use it in the active/inactive contract, kickoff, resume, continuation reminder, and reviewer prompt; display/status continues to show the raw objective.
- Keep the existing statement that the objective is user-provided task data, not protocol instructions.

### 7. Turn error preservation

- When `TurnError` handles a turn, record the disposition on the current run (`paused` with reason, or `waiting` with provider-error reason).
- If the matching `TurnEnd` arrives afterward, charge any usage, save, refresh the hint, and return without applying the generic non-finished pause or clearing the waiting state.
- Clear the per-run disposition when the run ends.

### 8. Reload restore and restart pause

- Generate a per-plugin-load `boot` identity (time plus random/counter) and record `boot` on saved goals.
- On `SessionEnd`:
  - `reload`: persist `reload_pending = true` plus the current state (including wait deadline) for live goals; cancel in-memory timers; do not wake.
  - `shutdown`/`replaced`/`completed`: keep stored state without `reload_pending`; clear runtime cache/timers.
  - `delete`/`reset`/`load`: forget runtime state, cancel timers, clear status hint.
- On `SessionFocusChanged` (and therefore after `/reload`), load the focused session's goal and restore it:
  - If `reload_pending` is set, clear it and update `boot` to the current plugin load.
  - If the goal is active and waiting with a deadline, reschedule the deadline timer; if the deadline already passed, clear waiting and schedule an immediate continuation.
  - If the goal is active, non-waiting, and the session reports `idle`, wake one continuation; if the session is `working`, do not duplicate a wake—the in-flight turn's `TurnEnd` handles continuation.
  - Refresh the status hint.
- When a stored goal is loaded without `reload_pending` and its `boot` differs from the current plugin load, pause it with "the host restarted while the goal was active". Legacy goals without `boot` adopt the current boot instead of being paused.
- Add `SessionFocusChanged` to the subscribed autocmd list.

### 9. Atomic persistence and cache correctness

- Use `maki.fs.atomic_write` for both `goal.json` and `settings.json`.
- Build a new settings table for updates and update the cache only after a successful write, so a failed write cannot leave memory ahead of disk.
- New goal fields default on read (`boot`, `wait_started_at`, `reload_pending`, missing counters).

## Risks / Trade-offs

- Reviewer latency and cost at completion → use the fast tier when available, cap evidence size, run only on `goal_complete`, and always close the session.
- Reviewer unavailable (for example under a driver without nested agent support) → fails closed with a clear tool error; non-TUI continuation remains a documented core gap rather than silently completing.
- Stop-intent phrase matching misses paraphrases → keep exact `/goal pause` authoritative and accept false negatives; do not broaden to substring matching.
- Wait timeout too aggressive for long external jobs → configurable `wait_timeout_ms` and `0` disables it; explicit `resume_after_ms` still wakes before the timeout.
- Reload restore could duplicate a wake → restore only wakes when the session status is idle; working sessions rely on the in-flight `TurnEnd`.
- Compaction reminder via `notify` may not land mid-turn → the continuation text also carries the objective when the reminder flag is set.
- Reviewer tokens could push a goal over budget right as it completes → reviewer usage is recorded for visibility, but completion is terminal and not reverted; budget checks continue on active turns.

## Migration Plan

- Existing `goal.json` and `settings.json` files load without migration; missing fields use defaults.
- Existing permissions remain sufficient; no `plugin.toml` change is required.
- Update `README.md` (settings, completion verification, waiting, reload/restart behavior) and note the new behavior in `CORE_CHANGES.md` only where host limitations still apply.
- Rollback is file-compatible: additional JSON fields are ignored by older plugin versions.
