# Tasks

## 1. Remove model-facing goal tools and update contracts

- [x] 1.1 Delete `lua/goal/tools.lua`, remove `require("goal.tools").register()` from `lua/goal/init.lua`, and add `SessionStatusChanged` to the subscribed autocmd event list; verify `/reload` succeeds in a live TUI and `maki.api.get_tools()` contains no `goal_complete`, `goal_blocked`, or `goal_wait`
- [x] 1.2 Rewrite `Runtime.kickoff_text`, `continue_text`, `resume_text`, and `contract` for tool-less behavior: instruct the model to work, report blockers clearly, and stop its turn when done; state that completion is verified automatically and remove all goal tool/goal-id instructions; verify by `/goal help`/prompt inspection that generated texts contain no removed tool names
- [x] 1.3 Add an escaped untrusted reviewer-feedback block to continuation prompts and use it for reviewer `reason` and `next_step`; verify XML/instruction-like feedback is escaped and cannot break out of its block

## 2. Adapt reviewer prompt, evidence, and parsing

- [x] 2.1 Update `Reviewer.system_prompt` and `Reviewer.user_prompt` to judge objective completion from bounded transcript evidence without a completion claim, returning `done|continue|blocked|paused` with reason/optional next step and treating objective/transcript instructions as untrusted data; verify prompt text contains no completion-claim field and instructs `done` only on concrete evidence
- [x] 2.2 Update `Reviewer.parse_verdict` expectations and tests/checks for the new verdict-driven flow; verify valid JSON variants parse and missing/malformed/unsupported verdicts return errors
- [x] 2.3 Confirm `Reviewer.evidence` starts after the last `[MAKI GOAL` control message and stays bounded for reviewer calls after tool-less continuations; verify with a transcript containing old control messages and tool results that only post-marker evidence is included

## 3. Schedule reviews at idle and rework waiting

- [x] 3.1 Extend per-session runtime state with review generation/pending/task fields and implement `TurnEnd` + `SessionStatusChanged` scheduling: idle turns schedule one review, `working`/`needs_input` defer review, and concurrent triggers coalesce; verify a finished turn starts one reviewer only after idle and background-working turns do not start one early
- [x] 3.2 Implement background-work waiting: on a turn ending while the session is non-idle, set waiting with `wait_started_at` and extend timer scheduling so `wait_timeout_ms` pauses a stuck wait and idle clears waiting before limits/review; verify wait timeout pauses with the expected reason and idle resumes review
- [x] 3.3 Remove `default_wait_ms` from settings defaults, validation, `/goal settings` output/help, and state handling while keeping `wait_timeout_ms` and legacy file loading; update README settings text and verify `/goal settings` rejects `default_wait_ms` and reports only remaining settings

## 4. Implement reviewer execution and verdict transitions

- [x] 4.1 Implement the async no-tools reviewer task using `maki.agent.session({ session = id, ... })` with weak-tier model resolution and parent-model fallback, bounded evidence, `:close()` on every path, and best-effort reviewer task cleanup; verify reviewer runs from a `TurnEnd` without blocking the host and logs no leaked tasks/errors
- [x] 4.2 Implement verdict application for `done`, `continue`, `blocked`, and `paused`, including reviewer token charging, budget/limit checks, blocker evidence, continuation feedback with objective reminder, and status/hint updates; verify each verdict produces the specified state, wake, or no-wake behavior
- [x] 4.3 Implement fail-closed reviewer handling: retry one unusable response, then pause with a reviewer-error reason on repeated unusable output or transport/setup error; verify malformed-first-then-valid succeeds and two failures leave the goal paused without a wake
- [x] 4.4 Update `/goal status`/status hint/help and README behavior text for automatic verdicts and removed tools; verify status shows reviewer-driven complete/blocked/paused/waiting states and help lists no tool names

## 5. Make review lifecycle race-safe and reload-correct

- [x] 5.1 Implement review generation/id/status guards and `Runtime.cancel_review`, wiring cancellation into `/goal pause`, `/goal clear`, `/goal edit`, every `TurnStart`, `SessionEnd`, `SessionReset`, and reload teardown so stale verdicts never apply and reviewer sessions always close; verify commands/user turns during a review produce no stale completion or duplicate wake
- [x] 5.2 Update reload/restore behavior: cancel in-flight reviews on reload, schedule exactly one review for an active idle goal on restore, keep working sessions from duplicating work, and reschedule waiting timers; verify reload during idle/review/working and restart-pause scenarios match the spec
- [x] 5.3 Update `CORE_CHANGES.md` and README limitations with the remaining maki host gaps (no idle hook, no full-context `session.generate`, no background-job visibility) and the tool-less loop behavior; verify the docs match the implemented behavior and contain no stale goal-tool instructions

## 6. Integration verification

- [x] 6.1 Run live TUI integration scenarios covering idle review, `continue` wake, `done` completion, `blocked` verdict, `paused` verdict, stop phrase, budget limit, automatic/no-progress limits, and removal of goal tools; verify goal state/status/transcript match the spec
- [x] 6.2 Run live TUI integration scenarios covering background-work deferral + wait timeout, `/goal pause`/`resume`/`clear`/`edit` during review, reload restore, process restart pause, compaction reminder, and reviewer-failure pause; verify no stale verdicts, duplicate wakes, or leftover reviewer tasks
- [x] 6.3 Validate the OpenSpec change and ensure `README.md` screenshots/help text still match the tool-less UI; verify `openspec validate --strict --change "tool-less-goal-loop"` passes

## Workflow follow-up

- Archive the change after implementation and verification satisfy the project's review requirements, then sync the goal-mode spec.
