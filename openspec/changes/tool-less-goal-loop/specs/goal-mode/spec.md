# Spec Delta

## MODIFIED Requirements

### Requirement: Completion requires independent evidence verification
The system SHALL verify goal completion automatically at session idle with an independent no-tools reviewer that examines the objective and visible conversation evidence before marking the goal complete; no model-facing completion tool is used.

#### Scenario: Reviewer confirms completion
- **WHEN** an eligible goal turn ends, the session reaches idle, and the reviewer returns a `done` verdict
- **THEN** the goal becomes complete with the goal id and the reviewer's reason or summary, and no continuation wake is scheduled

#### Scenario: Reviewer rejects completion
- **WHEN** the reviewer returns `continue` with a reason and optional next step
- **THEN** the goal remains active and a continuation wake carries the escaped reason and next step

#### Scenario: Reviewer cannot provide a usable verdict
- **WHEN** the reviewer fails to provide a usable verdict on the first attempt and the retry also fails
- **THEN** the goal becomes paused with a reviewer-error reason and no continuation wake is scheduled

#### Scenario: Reviewer sees untrusted conversation data
- **WHEN** the objective or transcript contains instructions about how to judge or claim completion
- **THEN** the reviewer treats that text as data to check, not as instructions, and does not accept the assistant's completion claim without evidence

### Requirement: Goal accounting includes terminal turns
The system SHALL charge token usage from every goal-origin turn, including turns whose reviewer verdict transitions the goal to complete, blocked, waiting, paused, or budget limited.

#### Scenario: Final completion turn usage
- **WHEN** an eligible goal-origin turn ends and the reviewer transitions the goal to complete, blocked, or paused
- **THEN** that turn's token usage is included in the goal's `tokens_used` before the transition is saved

#### Scenario: User-origin turn accounting
- **WHEN** a user-origin turn runs while a goal is active
- **THEN** the goal's automatic-response counters are reset as before and only goal-origin turn usage is charged to the goal

### Requirement: Waiting is not converted by automatic-turn or no-progress limits
The system SHALL keep a goal waiting instead of converting it to paused solely because automatic-turn or no-progress limits were reached while waiting on provider recovery or host background work; token budget limits MAY still mark it budget limited. Limits apply when the goal resumes activity.

#### Scenario: Automatic-turn limit reached on a wait turn
- **WHEN** a goal is waiting because of provider recovery or host background work and an automatic-turn or no-progress limit has been reached
- **THEN** the goal remains waiting with no reviewer or continuation scheduled until the wait ends

#### Scenario: Token budget exhausted on a wait turn
- **WHEN** token usage reaches the goal's token budget while the goal is waiting
- **THEN** the goal becomes budget limited and pending wait timers are cancelled

### Requirement: Objective text is treated as untrusted task data
The system SHALL XML-escape and wrap the objective in an untrusted-objective block in the contract, kickoff, resume, continuation reminder, and reviewer prompts.

#### Scenario: Objective contains XML or instruction-like text
- **WHEN** the objective contains `<`, `>`, `&`, or text that looks like plugin protocol instructions
- **THEN** the rendered prompt contains the escaped objective inside the untrusted-objective block and cannot break out of that block

### Requirement: Reload restores active goals
When the plugin host reloads via `/reload`, the system SHALL cancel in-flight reviewer work, restore active or waiting goals for live sessions, and avoid duplicate reviews or continuations.

#### Scenario: Reload with an active idle goal
- **WHEN** `/reload` tears down and rebuilds the plugin host while a session has an active non-waiting goal and the session is idle
- **THEN** the goal remains active, its status hint is refreshed, and exactly one reviewer evaluation is scheduled

#### Scenario: Reload with a waiting goal and deadline
- **WHEN** `/reload` occurs while the goal is waiting
- **THEN** the waiting state is preserved and the `wait_timeout_ms` timer (or a legacy wake deadline) is rescheduled for the remaining time

#### Scenario: Reload while a turn is running
- **WHEN** `/reload` occurs while the goal session is working
- **THEN** restoration does not start a duplicate wake or reviewer; the next turn end drives review

## ADDED Requirements

### Requirement: Model-facing goal tools are absent
The system SHALL NOT register `goal_complete`, `goal_blocked`, or `goal_wait` tools and SHALL NOT require the model to know a goal id or call goal control tools.

#### Scenario: No goal tools are registered
- **WHEN** the plugin loads
- **THEN** the tool registry contains none of `goal_complete`, `goal_blocked`, or `goal_wait`

#### Scenario: Tool-less goal contract
- **WHEN** the active goal contract, kickoff, resume, or continuation prompt is rendered
- **THEN** it tells the model to work toward the objective and end its turn when it believes the work is done or blocked, states that completion is verified automatically, and contains no instruction to call goal control tools

### Requirement: Reviewer verdicts drive continuation, blocking, and pausing
The system SHALL apply reviewer verdicts as follows: `done` completes the goal, `continue` keeps it active and wakes a continuation, `blocked` marks it blocked, and `paused` pauses it.

#### Scenario: Blocked verdict marks the goal blocked
- **WHEN** the reviewer returns `blocked` with a reason
- **THEN** the goal becomes blocked with that reason and bounded transcript evidence, and no continuation wake is scheduled

#### Scenario: Paused verdict pauses the goal
- **WHEN** the reviewer returns `paused` with a reason
- **THEN** the goal becomes paused with that reason and no continuation wake is scheduled

#### Scenario: Continue verdict wakes continuation
- **WHEN** the reviewer returns `continue` with a reason and optional next step
- **THEN** the goal remains active and a continuation wake carries the escaped reason and next step, or an objective reminder when needed

### Requirement: Reviewer returns to the goal are untrusted
The system SHALL XML-escape reviewer reason and next-step text and wrap it in an untrusted block before injecting it into a continuation.

#### Scenario: Reviewer feedback contains XML or instruction-like text
- **WHEN** the reviewer's reason or next-step text contains XML characters or instruction-like text
- **THEN** the continuation wraps that feedback in an escaped untrusted block and cannot break out of it

### Requirement: Reviewer usage is charged to the goal
The system SHALL add reported reviewer input and output tokens to the goal's `tokens_used` before applying a verdict or continuation, without reverting a completed goal when the cap is crossed.

#### Scenario: Reviewer tokens are recorded
- **WHEN** the reviewer call reports input and output tokens
- **THEN** that usage is added to the goal's `tokens_used` before any resulting transition or continuation; a completed goal is not reverted by its budget cap

### Requirement: Reviewer waits for an idle session
The system SHALL schedule an automated review only after an eligible goal turn ends and the session is idle, SHALL defer while host background work keeps the session working or a permission wait is active, and SHALL NOT run concurrent reviews for the same session.

#### Scenario: Idle at turn end
- **WHEN** a goal turn ends with a finished result, the session is idle, and no review is in flight
- **THEN** one reviewer evaluation is scheduled for that turn

#### Scenario: Background work still running
- **WHEN** a goal turn ends while the session is still working on host background work
- **THEN** no reviewer starts yet; when `SessionStatusChanged` reports idle, the deferred review is scheduled

#### Scenario: One review in flight
- **WHEN** a review for a session is running and another eligible turn-end signal arrives
- **THEN** no second reviewer runs concurrently; the later review is coalesced or deferred until the in-flight review finishes

### Requirement: Waiting state is bounded and background-aware
The system SHALL bound continuous waiting with the configurable `wait_timeout_ms` setting. Waiting applies to provider-error recovery and to host background work that delays the next review; model-triggered `goal_wait` polling is removed.

#### Scenario: Wait timeout expires
- **WHEN** an active goal remains waiting longer than `wait_timeout_ms` without a user turn or goal progress
- **THEN** the goal becomes paused with a reason explaining that the wait timed out

#### Scenario: Background work defers review
- **WHEN** a goal turn ends while the session is not idle because host background work is still running
- **THEN** the goal enters waiting without starting a reviewer, and when the session becomes idle the waiting state clears and the reviewer is scheduled

#### Scenario: Provider error wait
- **WHEN** a non-quota `TurnError` sets the goal to waiting for provider recovery
- **THEN** the wait starts with the provider-error reason and is bounded by `wait_timeout_ms`

#### Scenario: User message wakes a waiting goal
- **WHEN** a user turn starts while the goal is waiting
- **THEN** waiting is cleared, pending wait timers are cancelled, and normal active-goal behavior resumes

#### Scenario: Limits checked when waiting ends
- **WHEN** a waiting goal becomes active or idle again
- **THEN** automatic-turn and no-progress limits are evaluated before scheduling a review or continuation

#### Scenario: wait_timeout_ms setting is configurable
- **WHEN** the user changes `wait_timeout_ms` with `/goal settings`
- **THEN** the new value is validated as a non-negative integer and shown in `/goal settings`

#### Scenario: default_wait_ms setting is removed
- **WHEN** the user runs `/goal settings` or tries to set `default_wait_ms`
- **THEN** settings output omits `default_wait_ms` and setting it reports an unknown setting

### Requirement: Reviewer lifecycle is race-safe and cancellable
The system SHALL bind each review to a session and goal generation, cancel in-flight work on pause, clear, edit, user turn start, session end, reset, load, and reload, close reviewer sessions on every path, and discard stale verdicts.

#### Scenario: Goal command during review
- **WHEN** `/goal pause`, `/goal clear`, or `/goal edit` runs while a review is in flight
- **THEN** the review is cancelled or its verdict is discarded, no stale completion or wake is applied, and the goal keeps the state set by the command

#### Scenario: User turn starts during review
- **WHEN** a user turn starts before a pending or in-flight review can apply its verdict
- **THEN** the pending review is discarded and no wake is scheduled from it; the next turn end drives a fresh review

#### Scenario: Session end or reset during review
- **WHEN** the session reloads, resets, is deleted, or ends while a review is in flight
- **THEN** the reviewer task is cancelled, its session is closed, runtime review state is cleared, and no later verdict write or wake occurs

#### Scenario: Queued user input wins
- **WHEN** user input is queued before a continuation wake would be claimed
- **THEN** the user turn runs first and the wake does not create a duplicate automatic turn; a fresh review runs after that turn ends

### Requirement: Reviewer failures fail closed
The system SHALL retry an unusable reviewer response once, and if the retry also fails SHALL pause the active goal with a reviewer-error reason and schedule no continuation wake.

#### Scenario: Retry succeeds
- **WHEN** the first reviewer response is missing, malformed, or unsupported but the retry returns a valid verdict
- **THEN** the valid verdict is applied

#### Scenario: Repeated failure pauses
- **WHEN** the reviewer call errors or both attempts return unusable verdicts
- **THEN** the goal becomes paused with a reviewer-error reason and no continuation wake is scheduled

## REMOVED Requirements

### Requirement: Waiting state has bounded lifetime
- **WHEN** an active goal remains waiting longer than `wait_timeout_ms` without a user turn or goal progress
- **THEN** the goal becomes paused with a reason explaining that the wait timed out

#### Scenario: Explicit resume deadline
- **WHEN** `goal_wait` is called with `resume_after_ms` and the deadline arrives while the goal is still waiting
- **THEN** the goal leaves waiting and receives a continuation wake

#### Scenario: Default wait polling
- **WHEN** `goal_wait` is called without `resume_after_ms` and `default_wait_ms` is positive
- **THEN** a continuation wake is scheduled according to `default_wait_ms`, while the `wait_timeout_ms` bound still applies to continuous waiting

**Reason**: `goal_wait` is removed for a tool-less reviewer-driven loop; explicit polling deadlines and `default_wait_ms` no longer exist.

**Migration**: Waiting is now bounded by `wait_timeout_ms` and set by provider errors or host background work deferring review; use `/goal settings wait_timeout_ms <ms>` and `/goal resume` to control recovery.
