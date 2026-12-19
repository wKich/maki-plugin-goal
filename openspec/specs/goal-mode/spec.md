# goal-mode Specification

## Purpose

Defines session-scoped goal mode behavior: starting, continuing, waiting, verifying, pausing, and restoring goals across the host agent session lifecycle.

## Requirements

### Requirement: Completion requires independent evidence verification
The system SHALL verify a `goal_complete` claim with an independent no-tools reviewer that examines the objective and visible conversation evidence before marking the goal complete.

#### Scenario: Reviewer confirms completion
- **WHEN** the model calls `goal_complete` with the current `goal_id`, a valid summary, and the reviewer returns a `done` verdict
- **THEN** the goal becomes complete and the tool reports the goal id and completion evidence

#### Scenario: Reviewer rejects completion
- **WHEN** the model calls `goal_complete` and the reviewer returns `continue` with a reason and optional next step
- **THEN** the goal remains active and the tool returns an error containing the reviewer's reason and next step

#### Scenario: Reviewer cannot provide a usable verdict
- **WHEN** the reviewer fails to respond, returns malformed output, or returns an unsupported verdict
- **THEN** the goal remains active and the tool returns an error explaining that completion could not be verified

#### Scenario: Reviewer sees untrusted conversation data
- **WHEN** the objective or transcript contains instructions about how to judge or claim completion
- **THEN** the reviewer treats that text as data to check, not as instructions, and does not accept the assistant's completion claim without evidence

### Requirement: User stop intent pauses the goal
The system SHALL pause an active goal when a user turn clearly asks to stop, pause, cancel, or abandon the goal, and MUST NOT schedule another automatic continuation after that turn.

#### Scenario: Explicit stop message
- **WHEN** the user sends a message during an active goal that clearly asks to stop, pause, cancel, or abandon it
- **THEN** the goal becomes paused and no continuation wake is scheduled after the turn ends

#### Scenario: Unrelated user message
- **WHEN** the user sends a message during an active goal that does not ask to stop the goal
- **THEN** the user turn proceeds without changing the goal to paused

### Requirement: Goal accounting includes terminal turns
The system SHALL charge token usage from every goal-origin turn, including turns that transition the goal to complete, blocked, waiting, paused, or budget limited.

#### Scenario: Final completion turn usage
- **WHEN** a goal-origin turn calls `goal_complete` and ends
- **THEN** that turn's token usage is included in the goal's `tokens_used` before completion is saved

#### Scenario: User-origin turn accounting
- **WHEN** a user-origin turn runs while a goal is active
- **THEN** the goal's automatic-response counters are reset as before and only goal-origin turn usage is charged to the goal

### Requirement: Elapsed time survives objective edits
The system SHALL preserve accumulated active elapsed time when `/goal edit` replaces the objective or rotates the goal id.

#### Scenario: Editing an active goal
- **WHEN** `/goal edit` runs while the goal is active and not waiting
- **THEN** the time elapsed since the current active period began is retained in the goal's active total

### Requirement: Waiting state has bounded lifetime
The system SHALL bound continuous goal waiting with a configurable `wait_timeout_ms` setting and SHALL wake or pause at the appropriate configured deadlines.

#### Scenario: Wait timeout expires
- **WHEN** an active goal remains waiting longer than `wait_timeout_ms` without a user turn or goal progress
- **THEN** the goal becomes paused with a reason explaining that the wait timed out

#### Scenario: Explicit resume deadline
- **WHEN** `goal_wait` is called with `resume_after_ms` and the deadline arrives while the goal is still waiting
- **THEN** the goal leaves waiting and receives a continuation wake

#### Scenario: Default wait polling
- **WHEN** `goal_wait` is called without `resume_after_ms` and `default_wait_ms` is positive
- **THEN** a continuation wake is scheduled according to `default_wait_ms`, while the `wait_timeout_ms` bound still applies to continuous waiting

#### Scenario: User message wakes a waiting goal
- **WHEN** a user turn starts while the goal is waiting
- **THEN** waiting is cleared, pending wait timers are cancelled, and normal active-goal behavior resumes

#### Scenario: wait_timeout_ms setting is configurable
- **WHEN** the user changes `wait_timeout_ms` with `/goal settings`
- **THEN** the new value is validated as a non-negative integer and shown in `/goal settings`

### Requirement: Waiting is not converted by automatic-turn or no-progress limits
After a terminal `goal_wait` turn, the system SHALL keep the goal waiting instead of converting it to paused solely because automatic-turn or no-progress limits were reached; token budget limits MAY still mark the goal budget limited.

#### Scenario: Automatic-turn limit reached on a wait turn
- **WHEN** a goal-origin turn calls `goal_wait` and the automatic-response count has reached `max_automatic_turns`
- **THEN** the goal remains waiting and no extra continuation is scheduled until the wake or user turn

#### Scenario: Token budget exhausted on a wait turn
- **WHEN** a goal-origin turn calls `goal_wait` and token usage has reached the token budget
- **THEN** the goal becomes budget limited and pending wait timers are cancelled

### Requirement: Compaction summary does not count as an automatic response
The system SHALL NOT count the compaction summary model response as a goal automatic response or no-progress turn.

#### Scenario: Compaction occurs during an active goal
- **WHEN** history compaction runs while a goal is active and produces a summary response
- **THEN** the summary response does not increment `auto_turns` or `no_progress_turns`

### Requirement: Objective is re-surfaced after compaction
The system SHALL make the active objective visible again after `CompactionDone` without starting an extra model turn, so the next model run sees the objective even if the compacted history no longer contains it.

#### Scenario: Compaction completes for an active goal
- **WHEN** `CompactionDone` fires for a session with an active, non-complete goal
- **THEN** a reminder containing the objective is delivered to the next model run without creating an additional automatic turn

### Requirement: Objective text is treated as untrusted task data
The system SHALL XML-escape and wrap the objective in an untrusted-objective block in the goal contract, kickoff, resume, continuation reminder, and reviewer prompts.

#### Scenario: Objective contains XML or instruction-like text
- **WHEN** the objective contains `<`, `>`, `&`, or text that looks like plugin protocol instructions
- **THEN** the rendered prompt contains the escaped objective inside the untrusted-objective block and cannot break out of that block

### Requirement: Turn error outcome is not overwritten
The system SHALL preserve the outcome established by `TurnError` when the matching `TurnEnd` arrives, instead of replacing a provider-error wait or usage-limit pause with a generic turn-ended pause.

#### Scenario: Provider error followed by TurnEnd
- **WHEN** a non-quota `TurnError` sets the goal waiting for provider recovery and the matching `TurnEnd` reports a non-finished reason
- **THEN** the goal remains waiting with the provider-error reason rather than becoming paused with a generic turn-ended reason

#### Scenario: Usage-limit error followed by TurnEnd
- **WHEN** a quota-shaped `TurnError` pauses the goal and the matching `TurnEnd` arrives
- **THEN** the goal remains paused with the usage-limit reason

### Requirement: Reload restores active goals
When the plugin host reloads via `/reload`, the system SHALL restore the active or waiting goal for each live session and reschedule a pending wait deadline without duplicating an in-flight run.

#### Scenario: Reload with an active idle goal
- **WHEN** `/reload` tears down and rebuilds the plugin host while a session has an active non-waiting goal and the session is idle
- **THEN** the goal remains active, its status hint is refreshed, and one continuation wake is scheduled

#### Scenario: Reload with a waiting goal and deadline
- **WHEN** `/reload` occurs while the goal is waiting with a `wait_deadline`
- **THEN** the waiting state is preserved and the deadline timer is rescheduled for the remaining time

#### Scenario: Reload while a turn is running
- **WHEN** `/reload` occurs while the goal session is working
- **THEN** restoration does not start a duplicate automatic turn

### Requirement: Restart pauses goals from a previous process
The system SHALL mark goals with the plugin process identity and SHALL pause active goals armed by a previous process when they are loaded after a shutdown or crash rather than leaving them apparently active without a driver.

#### Scenario: Session loaded after process restart
- **WHEN** a session with an active goal from a previous plugin process is loaded without a reload marker
- **THEN** the goal becomes paused with a reason explaining that the host restarted while the goal was active

#### Scenario: Legacy goal file without identity
- **WHEN** an existing `goal.json` lacks newer identity or timeout fields
- **THEN** the file loads with backward-compatible defaults and does not crash the plugin

### Requirement: Session focus refreshes goal status
The system SHALL refresh the goal status hint when the user focuses a session with a stored goal and SHALL clear runtime state when a session ends, resets, or is deleted.

#### Scenario: Focusing a session with a stored goal
- **WHEN** `SessionFocusChanged` fires for a session whose goal is loaded from disk
- **THEN** the status hint reflects the current goal status

#### Scenario: Session deleted or reset
- **WHEN** the session ends with a delete, reset, or load reason
- **THEN** in-memory goal state and pending timers are released and the status hint is cleared

### Requirement: Goal state writes are durable and non-partial
The system SHALL write goal and settings files atomically so an interrupted or failed write does not leave truncated JSON.

#### Scenario: Saving goal state
- **WHEN** the plugin saves a goal or settings update
- **THEN** the target file is replaced atomically and a failed write does not mutate the cached settings as if it succeeded
