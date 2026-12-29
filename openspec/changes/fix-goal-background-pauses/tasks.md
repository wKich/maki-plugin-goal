# Tasks

## 1. Wake provenance and no-progress accounting

- [x] 1.1 Add a runtime-only `expected_wake` flag to session entries, set it in `M.wake` only when `maki.session.notify(..., { wake = true })` succeeds, and clear it on pause, clear, edit, forget, and session teardown; verify `luajit -e "assert(loadfile('lua/goal/runtime.lua'))"` passes and every plugin wake goes through `M.wake`.
- [x] 1.2 Classify `TurnStart` as `user` (non-empty text), `goal` (empty text with consumed `expected_wake`), or `host` (empty text without it); update `on_turn_end` to charge tokens and `auto_turns` for both `goal` and `host` automatic turns, increment `no_progress_turns` only for tool-less `goal` turns, reset it on any tool-using turn, and leave it unchanged for tool-less `host` turns; verify with a stubbed autocmd sequence: three host-woken text-only turns keep `no_progress_turns` at 0, while three plugin-woken text-only turns pause the goal with `no progress`.
- [x] 1.3 Update `README.md` and `CORE_CHANGES.md` to document that host background-completion wakes are excluded from no-progress counting while still charged as automatic goal turns; verify the docs name the behavior and match the implemented classification.

## 2. Background wait timeout recheck

- [x] 2.1 Extract shared wait-timeout handling used by both `handle_timer` and `restore_session`: provider-error and legacy waits pause on timeout, while a `wait_kind == "background"` timeout reads session status, extends `wait_started_at` and re-arms the timer when `working`/`needs_input`, clears the wait and schedules one reviewer when `idle`, and pauses with the wait-timeout reason when status is unavailable; verify with stubbed status cases for each branch and `luajit -e "assert(loadfile('lua/goal/runtime.lua'))"`.
- [x] 2.2 Ensure the background-wait idle-timeout path runs budget and limit checks, saves state, refreshes the hint, and schedules exactly one review like the `SessionStatusChanged("idle")` path; update `README.md` and `CORE_CHANGES.md` for the background wait timeout behavior; verify with a stub asserting one review is scheduled and the docs describe `wait_timeout_ms` as a background status check.

## 3. Integration verification

- [x] 3.1 Run a combined stubbed lifecycle covering background wake acknowledgement, plugin-woken no-progress pause, background wait timeout while working then idle, and provider-error timeout; verify every transition matches the `goal-mode` delta spec and syntax checks pass for all edited Lua files.
- [x] 3.2 Run `openspec validate fix-goal-background-pauses --strict` and resolve any validation errors or warnings.

## Workflow follow-up

- Sync or archive the completed `tool-less-goal-loop` change so `openspec/specs/goal-mode/spec.md` has the tool-less baseline before archiving this change.
- Archive `fix-goal-background-pauses` after implementation and review are complete.
