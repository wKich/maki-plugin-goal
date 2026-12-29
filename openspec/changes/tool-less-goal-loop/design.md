# Design

## Context

See `proposal.md` for motivation. The current plugin exposes `goal_complete`, `goal_blocked`, and `goal_wait` tools and runs the reviewer only inside `goal_complete`. The new loop must stay inside maki's existing Lua APIs and keep the existing commands, per-session state, persistence, reload/restart handling, stop phrases, compaction reminders, and permission set. See `specs/goal-mode/spec.md` for required behavior.

maki capabilities that shape this design:

- `TurnEnd` carries `session_id`, `reason`, `usage`, and `num_turns`; it fires at the end of every main-session turn, including turns that still have host background work running.
- `SessionStatusChanged` reports `working`, `needs_input`, or `idle`; `maki.session.read({ session = id }).status` gives the same status synchronously. A session stays `working` while a background task it waits on is still running.
- `maki.agent.session({ session = id, scope = "task", system = ..., tools = {}, name = ... })` opens a no-tools reviewer without an agent context from an autocmd or `maki.async.spawn` task, and `:prompt()`/`:close()` manage it. Background sessions owned by a chat appear as plugin tasks in that chat.
- `maki.session.messages({ session = id })` returns bounded transcript evidence; `maki.model.tier("weak", provider)` resolves a cheap reviewer model, with parent-model fallback.
- maki has no plugin idle hook, no same-session `session.generate` with `toolChoice: none`, and no plugin-visible list of the bash tool's background jobs. Those remain host gaps, not core changes in this change.

## Goals / Non-Goals

**Goals:**

- Remove all model-facing goal control tools and simplify the model contract to "work, then end your turn".
- Run one independent no-tools reviewer automatically after an eligible goal turn settles at idle.
- Apply reviewer verdicts atomically and race-safely, with cancellation and fail-closed error handling.
- Preserve existing state/commands/reload/restart/compaction/limits behavior, adapted to tool-less transitions.
- Keep all implementation in the Lua plugin and existing permissions.

**Non-Goals:**

- Adding a maki core idle hook, full-context `session.generate`, or background-job inspection APIs.
- Exact OpenCode parity for `wait` verdicts or shared prompt-cache reviewer calls.
- Replacing `/goal` with a multi-goal workflow or changing non-TUI wake support.
- Backward-compatible `goal_wait` timing or `default_wait_ms` polling.

## Decisions

### 1. Approximate idle with `TurnEnd` plus session status

Add `SessionStatusChanged` to the subscribed autocmd events. Extend each runtime session entry with review state: a monotonically increasing generation/epoch, a pending-review flag, and a task handle for an in-flight review.

- On `TurnEnd`, after charging usage and handling dispositions/errors, apply the existing budget/limit checks and stop-phrase rules. If the goal is still active and the turn is eligible, inspect `maki.session.read({ session = id }).status`:
  - `idle`: schedule one review for this generation immediately.
  - `working` or `needs_input`: mark the goal waiting for host background work (reason such as "waiting for background work") and do not start a reviewer.
  - missing/`stored`: do not schedule; lifecycle events will clean up or restore.
- When `SessionStatusChanged` reports `idle` for a session with a pending deferred review, clear the background wait, re-check limits/budget, and schedule the pending review.
- If a review is already in flight when a later turn-end arrives, record a pending review for the current generation instead of running concurrently. On completion, coalesce/discard stale work and schedule one fresh review if still eligible.
- Use `maki.async.spawn` so the reviewer runs after `TurnEnd` returns. The reviewer task has no deadline tied to the ended turn and is tracked per session for cancellation.

Alternative considered: using `SessionStatusChanged("idle")` alone. Rejected because idle events are not guaranteed after every turn/transition and user-prompt queueing can mask the exact turn boundary; `TurnEnd` gives the accounting and turn reason, status only decides whether it is safe to review.

### 2. Reviewer remains a separate no-tools background subagent

- Create the reviewer with `maki.agent.session({ session = id, scope = "task", system = Reviewer.system_prompt(), tools = {}, model_spec = model_spec, name = "goal-reviewer" })`, call `:prompt()`, and `:close()` on every path.
- Resolve the model without an agent context: try `maki.model.tier("weak", provider)` using the owning session's provider when available, then fall back to the parent session model spec. Never escalate above the session's model.
- Reuse `Reviewer.evidence(session_id)` (bounded transcript after the last `[MAKI GOAL` control message) so the reviewer sees assistant text, tool calls, and tool results without unbounded context. The objective stays separate and escaped.
- Update reviewer prompts for verdict-driven decisions: no completion-claim field; reviewer judges from objective + transcript and returns one-line JSON `{"verdict":"done|continue|blocked|paused","reason":"...","next_step":"..."}`. `done` requires concrete evidence, `continue` means work remains or evidence is missing, `blocked` requires a repeated blocker needing user/external action, and `paused` pauses the goal. No `wait` verdict is offered because the plugin waits for idle before reviewing and cannot inspect the bash tool's background jobs.
- Best-effort remove the finished reviewer task from the task UI after closing it (`pcall(maki.task.remove, ...)`) so repeated reviews do not leave clutter; cleanup failures are logged, not fatal.

Alternative considered: passing the full transcript into a separate reviewer session. Rejected for now because it does not gain prompt-cache reuse, increases per-review tokens substantially, and can overflow the reviewer context. A bounded excerpt preserves the current cost profile while the spec keeps the reviewer behavior testable.

### 3. Verdict application and transition mapping

After the reviewer returns and tokens are charged with `Runtime.add_tokens`, re-read the goal and verify it is still `active`, has the same id and generation, and no user turn/command invalidated the review. Only then apply:

- `done`: `Runtime.complete(session_id, reason or "reviewer verified completion")`; clear pending review; no wake.
- `continue`: check budget (reviewer tokens may have crossed the cap → `budget_limited`), check limits, save active state, and wake with a continuation containing escaped reviewer `reason`/`next_step` and the objective reminder when needed.
- `blocked`: `Runtime.block(session_id, reason, evidence, 3)` using bounded transcript evidence (or reviewer text when transcript is empty); no wake. Existing `/goal resume` remains the way out.
- `paused`: `Runtime.pause(session_id, reason or "paused by reviewer")`; no wake.

Update `kickoff_text`, `continue_text`, `resume_text`, and `contract` to remove all goal-tool instructions and goal-id requirements. They tell the model to work toward the objective, state blockers clearly, and stop its turn when it believes the goal is met or blocked; completion is verified automatically after the turn.

### 4. Race-safe review lifecycle and cancellation

Add a `Runtime.cancel_review(session_id)` helper that increments the session review generation, cancels the tracked task handle, clears pending-review state, and logs asynchronous errors. It must be safe to call when no review exists and must not cancel the currently applying review from inside its own transition.

Cancel or invalidate review work on:

- `/goal pause`, `/goal clear`, and `/goal edit` (public commands call cancellation before state changes).
- `TurnStart` of any new turn (including a user turn arriving while a review is in flight); the next `TurnEnd` drives a fresh review.
- `SessionEnd` (all reasons), `SessionReset`, and plugin reload teardown.
- A goal id/status/generation mismatch when a reviewer result returns.

Capture the generation and goal id before opening the reviewer; after every await, compare them before applying a verdict. Close the reviewer session in a `finally`-style cleanup path around the whole review call. Never wake directly from a stale review; queued user input still wins through the host's normal mailbox wake claim, and the plugin does not schedule a duplicate review from an invalidated generation.

When `TurnError` sets a provider-error disposition or a `TurnEnd` arrives while a review is in flight, preserve the existing disposition precedence and ensure no duplicate wake/review is scheduled.

### 5. Fail closed on unusable reviewer output

Run at most two attempts for unusable verdicts: missing/empty response, malformed JSON, or unsupported verdict. Transport/setup errors and a second unusable response fail closed.

On failure, if the goal is still active and unchanged, pause it with a reason such as `reviewer error: <detail>` and cancel pending wake/tasks. Do not leave the goal active without a driver and do not mark it complete. Charge any reviewer tokens that were reported before pausing. Update `wait_timeout_ms` behavior unchanged for provider-error waits.

### 6. Waiting and limits without `goal_wait`

- Remove `default_wait_ms` from `State.DEFAULTS`, settings output, `/goal settings` help, and state migration; loading an old settings file ignores the extra key.
- Keep `wait_timeout_ms`; extend the existing timer schedule to select the earliest applicable deadline: legacy stored `wait_deadline` if present, provider-error/background wait timeout, and no new tool-driven deadlines.
- When a goal turn ends while background work keeps the session non-idle, set waiting with `wait_started_at` and no deadline. When `SessionStatusChanged` reports idle, clear waiting and run limits before scheduling the review. If `wait_timeout_ms` expires first, pause with the wait-timeout reason.
- Waiting (provider recovery or background-work deferral) is not converted to paused solely by automatic-turn or no-progress limits; those limits are checked when waiting ends and before any review or continuation. Budget exhaustion still transitions to `budget_limited` and cancels timers, including reviewer tokens charged during review.
- Preserve existing stop-phrase handling, `TurnError` disposition preservation, and elapsed-time accumulation. `ToolStart` counting remains for `no_progress_turns`; tool-less turns with no tool calls still increment no-progress only when a goal turn finishes without progress.

### 7. Reload and state compatibility

- On `SessionEnd("reload")`, cancel any in-flight or pending review, save `reload_pending`, cancel timers, and clear runtime review state as today.
- On restore (`SessionFocusChanged`), active non-waiting idle goals schedule exactly one reviewer evaluation instead of a direct continuation wake; active working sessions do not start a duplicate review. Waiting goals reschedule their `wait_timeout_ms` (and legacy `wait_deadline` if present) timers. If a waiting goal is already idle and has no legacy wake deadline, clear waiting and schedule review.
- Keep `boot`/restart pause behavior and legacy goal file defaults unchanged. Old `goal.json` files with `wait_deadline`/`waiting` fields load without crashing; legacy deadlines may still wake once, but new code never creates them.
- Reviewer task handles and sessions are runtime-only and never persisted.

### 8. Commands, docs, and removed code

- Remove `require("goal.tools").register()` from `init.lua` and delete `lua/goal/tools.lua` (no tool registrations remain). Keep the tool-less contract in the runtime prompts only.
- Update `/goal help`, `/goal status`, settings output, `README.md`, and `CORE_CHANGES.md` to describe automatic reviewer verdicts, removed tools, removed `default_wait_ms`, remaining wait semantics, and the maki host gaps (`idle` hook, full-context reviewer, background job visibility).
- Preserve the existing permission set: `agent` for the background reviewer and mailbox wake, `session_read` for transcript evidence and turn-origin detection, `session_write` for wakes/reminders, `fs_read`/`fs_write` for state.

## Risks / Trade-offs

- Reviewer runs after every eligible turn → cost/latency grows. Mitigation: weak-tier model with fallback, bounded 16k-char evidence, one in-flight review per session, reviewer tokens charged to the goal, existing auto-turn/no-progress limits, and fail-closed pause on repeated failures.
- `TurnEnd` is not a true idle hook and bash background jobs are not visible to the plugin → background waits rely on session status and may pause on `wait_timeout_ms` even while host work is still running. Mitigation: status-based deferral, wait timeout reason, documented host gap; no bogus `wait` verdict.
- Reviewer appears as a plugin task and is a separate no-tools session → UI clutter and no shared prompt cache. Mitigation: `:close()` on every path, best-effort task removal, bounded evidence, accept higher token cost versus OpenCode's full-context reviewer.
- Race between reviewer result, queued user input, and goal commands → stale completion or duplicate wake. Mitigation: generation/id/status checks before application, cancellation on lifecycle events, host wake user-priority, no concurrent review per session.
- Reviewer errors or malformed JSON could stall or loop a goal → fail closed after one retry with a paused reason; no silent completion and no infinite continuation.
- Removing tools and `default_wait_ms` breaks old prompts/workflows → document breaking changes in README/CORE_CHANGES; keep `/goal` commands and state files readable; update tests/spec scenarios to tool-less behavior.

## Migration Plan

- Remove the three tool registrations and `default_wait_ms` handling; existing `settings.json` and `goal.json` files keep loading because unknown keys and missing fields are ignored/defaulted.
- Existing goals that were active across the upgrade restore as before, but their next turn-end drives reviewer evaluation rather than waiting for goal tools; legacy waiting goals retain timeouts or wake deadlines.
- Rollback is file-compatible for goal/settings state; an older plugin version will ignore new review fields and may expose removed tools again, so users should `/goal clear` or pause active goals before downgrading.
- No `plugin.toml` permission changes are required.
