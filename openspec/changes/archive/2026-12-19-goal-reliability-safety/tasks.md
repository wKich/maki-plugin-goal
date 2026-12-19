# Tasks

## 1. Persistence, settings, and prompt safety foundations

- [x] 1.1 Extend `lua/goal/state.lua` with backward-compatible defaults for `boot`, `wait_started_at`, and `reload_pending`; verify an existing `goal.json` without these fields loads with defaults and does not error.
- [x] 1.2 Switch goal and settings writes to `maki.fs.atomic_write`, update the settings cache only after a successful write, and add `wait_timeout_ms` (default `1800000`) to `DEFAULTS`; verify `/goal settings` shows it and `/goal settings wait_timeout_ms 0` persists and re-reads as `0`.
- [x] 1.3 Add a reusable objective renderer that escapes `&`, `<`, `>` and wraps text in `<untrusted_objective>`; apply it to `Runtime.contract`, kickoff, resume, and reminder prompts; verify a rendered prompt with `<x>&y` contains `&lt;x&gt;&amp;y` inside one wrapper and no raw break-out sequence.
- [x] 1.4 Document the new `wait_timeout_ms` setting and untrusted-objective prompt behavior in `README.md`; verify the settings table and prompt description match the implemented key and defaults.

## 2. Accounting, error handling, and elapsed time

- [x] 2.1 Update `on_turn_end` to charge goal-origin usage before the non-active status early return, and charge terminal turns such as `goal_complete`, `goal_blocked`, and `goal_wait`; verify a goal-origin turn that completes a goal reports its usage in `/goal status`'s token total.
- [x] 2.2 Fix `Runtime.edit` to accumulate active time before resetting `active_since`; verify elapsed time before and after `/goal edit` is continuous rather than reset.
- [x] 2.3 Record the `TurnError` disposition on the current run and make the matching `TurnEnd` preserve it after charging usage; verify a non-quota provider error leaves the goal waiting with the provider reason, and a quota error leaves it paused with the usage-limit reason.
- [x] 2.4 Replace the `TurnComplete` automatic-response count with `TurnEnd.data.num_turns` for goal-origin runs (falling back to one per goal turn if unavailable), removing summary-response inflation; verify a goal turn containing multiple model round-trips increments `auto_turns` by `num_turns` and a compaction summary does not increment it.
- [x] 2.5 Update `README.md`'s accounting and error-behavior notes to match the implementation; verify the documented terminal-turn and error semantics match the code paths.

## 3. Bounded waiting and compaction awareness

- [x] 3.1 Track `wait_started_at` separately from the transient `waiting` flag, clear it on user turns, resume, edit, clear, complete, block, pause, and non-waiting goal turns; verify repeated polling wakes and repeated `goal_wait` calls do not reset the continuous-wait timer.
- [x] 3.2 Extend the runtime timer scheduling to handle the earliest wake deadline and wait-timeout deadline, pausing with a wait-timeout reason when `wait_timeout_ms` elapses; verify `wait_timeout_ms` expiry pauses a waiting goal, `resume_after_ms` wakes before the timeout, and `0` disables the timeout.
- [x] 3.3 Reorder `on_turn_end` so a terminal `goal_wait` turn returns waiting before `no_progress_turns`/`max_automatic_turns` checks, while token-budget exhaustion still transitions to `budget_limited` and cancels wait timers; verify both limit scenarios in a simulated turn or live goal session.
- [x] 3.4 Handle `CompactionDone` by delivering a non-wake objective reminder and marking the next continuation to restate the objective, clearing the flag after the reminder is carried; verify compaction produces no additional automatic turn and the next model run sees the objective.
- [x] 3.5 Update `README.md` wait, settings, and compaction sections; verify the documented timeout, wake, and reminder behavior matches the implementation.

## 4. Independent completion verification

- [x] 4.1 Implement evidence extraction and reviewer prompt/verdict parsing for `goal_complete` using `maki.session.messages`, bounded transcript excerpts, escaped objective, and JSON verdict parsing; verify malformed JSON, wrapped JSON, and transcript instruction text are handled as designed.
- [x] 4.2 Integrate a no-tools `maki.agent.session` reviewer call into `goal_complete`, including fast-tier model resolution with fallback, reviewer token accounting, fail-closed errors, and `Session:close()` on every success/error path; verify `done` completes the goal, `continue` returns reason/next step with the goal still active, and reviewer errors reject completion.
- [x] 4.3 Remove or supersede the substring completion check now that the reviewer gates completion, keeping summary validation (required, length limit); verify a contradictory summary is still rejected and a valid summary with reviewer approval succeeds.
- [x] 4.4 Document completion verification, reviewer cost, fail-closed behavior, and the non-TUI limitation in `README.md`; verify the README does not promise completion verification where the host cannot run a reviewer.

## 5. Stop intent and host lifecycle

- [x] 5.1 Add narrow stop-phrase matching on user `TurnStart` to pause an active goal and suppress the post-turn continuation wake; verify "stop the goal"/"pause"/"abandon the goal" pause it while "fix the pause button" does not.
- [x] 5.2 Add a per-plugin-load boot identity and persist it with goals; on load, pause active goals from a different boot without a reload marker, while allowing legacy goals without `boot` to adopt the current identity; verify restart-style loading pauses and legacy loading does not error.
- [x] 5.3 Handle `SessionEnd` reasons explicitly: mark reload-pending goals on `reload`, leave shutdown/replaced/completed stored without the marker, and release state/timers/hints on delete/reset/load; verify `/reload` writes the marker and delete/reset clears runtime state.
- [x] 5.4 Subscribe to `SessionFocusChanged` and implement restore logic for active/waiting goals (reschedule deadlines, wake only an idle session, refresh hint, avoid duplicate wakes for a working session); verify `/reload` on an idle active goal schedules one wake and on a waiting goal reschedules the deadline.
- [x] 5.5 Update `README.md` and `CORE_CHANGES.md` to distinguish reload restore from restart pause and keep the remaining core-only gaps accurate; verify the limitations section matches the final behavior.

## 6. Integration verification

- [x] 6.1 Run `openspec validate "goal-reliability-safety" --strict` and verify the change validates with no errors.
- [x] 6.2 Load the plugin in maki, run `/reload`, and check the maki log for no plugin load/require/permission errors; verify status hints and `/goal` commands still register.
- [x] 6.3 Walk through the full goal lifecycle in a live TUI session (start, continuation, wait timeout or wake, edit, compaction, complete rejection/acceptance, pause, reload restore, clear) and verify observable behavior matches the specs.

## Workflow follow-up

- Archive the change after implementation and live verification are complete.
