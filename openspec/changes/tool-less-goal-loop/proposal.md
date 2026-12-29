# Proposal

## Why

Goal mode currently asks the model to drive control through three tools: `goal_complete`, `goal_blocked`, and `goal_wait`. That makes completion, blocking, and waiting depend on the model choosing the right tool and correct `goal_id`, and only reviews completion when the model claims it. OpenCode v2's built-in `/goal` instead has no model-facing goal tools: the model simply works and stops, and an independent reviewer decides whether the objective is met.

A tool-less loop would simplify the model contract, verify every stop automatically, and remove model-visible control instructions and tools while staying within maki's existing Lua APIs.

## What Changes

- **BREAKING** Remove the `goal_complete`, `goal_blocked`, and `goal_wait` tools. The model receives no goal control tools and is instructed to work toward the objective and end its turn when it believes the work is done or blocked.
- Run an independent no-tools reviewer automatically after a goal turn reaches an idle session. Use `TurnEnd` plus session status and `SessionStatusChanged` to approximate an idle hook without maki core changes.
- Map reviewer verdicts to goal transitions:
  - `done`: mark the goal complete with the reviewer's reason/summary.
  - `continue`: keep the goal active and wake a continuation carrying the reviewer's reason and optional next step.
  - `blocked`: mark the goal blocked with the reviewer's reason and bounded transcript evidence.
  - `paused`: pause the goal with the reviewer's reason.
- Manage asynchronous reviews safely: one review in flight per session, stale verdicts discarded after pause/clear/edit/user turn, in-flight reviews cancelled on lifecycle changes, reviewer sessions closed on every path, and reviewer tokens charged to the goal.
- Fail closed when the reviewer cannot produce a usable verdict: retry once, then pause the goal with a reviewer-error reason instead of continuing indefinitely.
- Keep the reviewer as a separate no-tools background subagent using bounded transcript evidence and a weak-tier model with parent-model fallback, because maki has no full-context `session.generate` API.
- **BREAKING** Remove `default_wait_ms` and explicit `goal_wait` polling. Keep `wait_timeout_ms` to bound provider-error waits and idle-pending-background waits; waiting state remains visible in status.
- Update goal prompts, continuation messages, status/help text, README, and the goal-mode spec for tool-less behavior.
- Preserve existing commands (`/goal`, status, pause, resume, edit, clear, settings, help), per-session state, reload restore, restart pausing, compaction reminders, stop phrases, and limits.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `goal-mode`: completion verification becomes automatic and reviewer-driven without model tools; active contract, continuation, blocking, waiting, reviewer failure/race handling, and accounting requirements change accordingly.

## Impact

- `lua/goal/runtime.lua`: idle/review scheduling, verdict transitions, cancellation/epoch guards, continuation feedback, waiting semantics.
- `lua/goal/reviewer.lua`: reviewer prompt/evidence/verdict parsing for verdict-driven decisions instead of completion claims.
- `lua/goal/tools.lua`: removed; `lua/goal/init.lua` stops registering tools and subscribes to `SessionStatusChanged`.
- `lua/goal/state.lua`, `lua/goal/commands.lua`, `lua/goal/status.lua`: settings, help/status text, waiting state details.
- `README.md`, `CORE_CHANGES.md`: user-facing behavior and remaining host limitations.
- No maki core changes; full idle hook, shared-context reviewer generation, and background-job visibility remain out of scope.
