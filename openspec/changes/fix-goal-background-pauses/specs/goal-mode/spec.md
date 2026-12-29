# Spec Delta

## ADDED Requirements

### Requirement: Host-woken turns are excluded from no-progress counting
The system SHALL increment `no_progress_turns` only when a plugin-requested goal wake starts a turn that ends without a tool call. Turns woken by host background work SHALL NOT increment the counter; a host-woken turn that calls a tool SHALL reset it.

#### Scenario: Background completion acknowledgement
- **WHEN** a host background-task completion wakes an empty-text turn, the turn ends with no tool calls, and the goal was not woken by the plugin
- **THEN** `no_progress_turns` is unchanged and that turn does not pause the goal for no progress

#### Scenario: Plugin-woken no-progress still pauses
- **WHEN** consecutive plugin-requested goal turns end with no tool calls and `no_progress_turns` reaches the configured limit
- **THEN** the goal becomes paused with a `no progress` reason

#### Scenario: Host-woken progress resets the counter
- **WHEN** a host-woken turn calls at least one tool
- **THEN** `no_progress_turns` becomes zero

### Requirement: Host-woken automatic turns count toward goal accounting
The system SHALL charge token usage and `auto_turns` from host-woken automatic turns to the active goal, like other empty-text automatic turns, while user-origin turns keep their existing reset and accounting behavior.

#### Scenario: Background completion turn usage
- **WHEN** a host-woken automatic turn ends while a goal is active
- **THEN** its token usage is added to the goal's `tokens_used` and its round-trips are added to `auto_turns`

## MODIFIED Requirements

### Requirement: Waiting state is bounded and background-aware
The system SHALL bound provider-error waiting with the configurable `wait_timeout_ms` setting. A background wait SHALL NOT pause the goal while the session reports working or needs_input; when its timeout expires the system SHALL re-check session status, extend the wait while working, clear it and schedule a review when idle, and pause only when status is unavailable. Model-triggered `goal_wait` polling is removed.

#### Scenario: Provider error wait timeout
- **WHEN** a provider-error wait remains longer than `wait_timeout_ms` without a user turn or goal progress
- **THEN** the goal becomes paused with a reason explaining that the wait timed out

#### Scenario: Background work defers review
- **WHEN** a goal turn ends while the session is not idle because host background work is still running
- **THEN** the goal enters waiting without starting a reviewer, and when the session becomes idle the waiting state clears and the reviewer is scheduled

#### Scenario: Background wait timeout while still working
- **WHEN** a background wait reaches `wait_timeout_ms` and the session status is `working` or `needs_input`
- **THEN** the goal stays waiting, its wait start is renewed, and the timeout timer is re-armed without pausing

#### Scenario: Background wait timeout at idle
- **WHEN** a background wait reaches `wait_timeout_ms` and the session status is `idle`
- **THEN** the waiting state clears and a reviewer evaluation is scheduled

#### Scenario: Background wait timeout with unavailable status
- **WHEN** a background wait reaches `wait_timeout_ms` and the session status is neither `idle` nor `working`/`needs_input`
- **THEN** the goal becomes paused with a reason explaining that the wait timed out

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
