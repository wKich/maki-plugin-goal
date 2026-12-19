# maki-goal

Session-scoped goal mode for [maki](https://github.com/gabvee/maki), modeled on
[narumiruna/pi-goal](https://github.com/narumiruna/pi-extensions/tree/main/packages/pi-goal).

One `/goal` command, three terminal tools, append-only contract updates, and
automatic continuation through maki's mailbox wake. It replaces
[g4bwy/maki-goal](https://github.com/g4bwy/maki-goal), which stopped working
after maki's keymap and tool-schema changes.

It loads against current maki and has been exercised in live TUI sessions.

## Install

As a package, once the repository is published:

```lua
maki.pack.add({ "https://github.com/<owner>/maki-goal" })
```

The package entry is `plugin/goal.lua`; modules live under `lua/goal/`.

For local development, symlink the checkout into the package site dir. A
hand-placed package gets exactly the permissions in its own `plugin.toml`, so
the global config manifest stays untouched:

```sh
mkdir -p ~/.local/share/maki/site/pack/local/start
ln -s "$PWD" ~/.local/share/maki/site/pack/local/start/maki-goal
```

The copy-based fallback loads through `init.lua` instead and needs `fs_read`,
`fs_write`, and `agent` enabled in the global `plugin.toml`:

```sh
cp -R lua/goal ~/.config/maki/lua/goal
cp plugin.toml ~/.config/maki/plugin.toml
```

and add `require("goal")` to `~/.config/maki/init.lua`.

## Commands

| Command | Behavior |
| --- | --- |
| `/goal [--tokens 100k] <objective>` | Create and start one goal in the focused session |
| `/goal status` | Show status, elapsed time, automatic responses, and tokens |
| `/goal pause` | Stop future continuation; the in-flight turn is not aborted |
| `/goal resume [--tokens N] [text]` | Resume a paused or blocked goal; raise a budget limit |
| `/goal edit [--tokens N] <objective>` | Replace the objective and rotate the goal id |
| `/goal clear` (alias `stop`) | Archive the goal and remove the active contract |
| `/goal settings [key value]` | Show or change the global limits |
| `/goal help` | Show the command list |
| `/goal start <objective>` | Start when the objective begins with a route word |

## Tools

| Tool | Purpose |
| --- | --- |
| `goal_complete` | Mark the goal complete with `goal_id` and an evidence summary |
| `goal_blocked` | Report a blocker after at least three goal turns, with reason and evidence |
| `goal_wait` | Stop automatic work after arranging an external wake; optional safety deadline |

All three reject a stale `goal_id` and any status other than `active`.

## How it works

- A prompt hint (`after_instructions`) carries the goal contract while the goal
  is active. Changes reach the model as append-only context updates; completed
  goals get a short inactive contract instead of leaving stale instructions.
  Objective text is XML-escaped and wrapped in `<untrusted_objective>` in the
  contract, kickoff, resume, continuation reminder, compaction reminder, and
  reviewer prompts so it cannot break out of the data block.
- `/goal` and `/goal resume` send a mailbox wake: `maki.session.notify(...,
  { wake = true })`. Maki claims it only when the session is idle and no user
  input is queued, so user prompts win and the continuation runs once.
- A goal-owned run fires `TurnStart` with empty text; a user turn has text. The
  plugin uses that to reset the automatic-run epoch on user input. A user
  message that is exactly a stop phrase (`stop`, `pause`, `stop the goal`,
  `pause the goal`, `cancel goal`, `abandon the goal`, `end goal`, ...) pauses
  the active goal and suppresses the post-turn continuation wake.
- `TurnEnd` supplies token usage and `num_turns`; `ToolStart` counts progress.
  Every goal-origin turn is charged, including terminal `goal_complete`,
  `goal_blocked`, and `goal_wait` turns. The automatic-response counter adds
  `num_turns` model round-trips per goal turn (falling back to one) and pauses
  the goal at `max_automatic_turns`; repeated tool-free goal turns pause it at
  `no_progress_turns`. Compaction summary responses are not counted.
- A terminal `goal_wait` turn keeps the goal waiting even when automatic-turn or
  no-progress limits were reached; token-budget exhaustion still marks it
  budget limited and cancels wait timers. Waiting time is excluded from elapsed
  time, and `/goal edit` preserves already-accumulated active time.
- A non-quota `TurnError` leaves the goal waiting with the provider-error
  reason; a quota-shaped error pauses it with the usage-limit reason. The
  matching `TurnEnd` charges usage and preserves that disposition instead of
  overwriting it with a generic turn-ended pause.
- `goal_wait` schedules a wake with a 10-second minimum. The default polling
  deadline is 300 seconds (`default_wait_ms = 0` disables polling). Continuous
  waiting is separately bounded by `wait_timeout_ms` (default 30 minutes,
  `0` disables): when it elapses without a user turn or progress, the goal is
  paused with a wait-timeout reason. An explicit `resume_after_ms` wakes before
  the timeout when its deadline is earlier. Any user message clears waiting,
  cancels wait timers, and resumes active behavior.
- `CompactionDone` during an active goal sends a non-wake reminder containing
  the escaped objective and marks the next continuation to restate the
  objective. No extra automatic turn is started; the reminder flag clears once
  a continuation or user turn carries it.
- `goal_complete` runs an independent tool-less reviewer on the fast tier (with
  parent-model fallback) over the objective and bounded transcript evidence
  from `maki.session.messages`. Only a `done` JSON verdict completes the goal;
  `continue`, `blocked`, `paused`, malformed output, or reviewer errors reject
  completion with a tool error and leave the goal active. Reviewer tokens are
  charged to the goal for visibility. Completion fails closed if the host
  cannot run a reviewer.
- `SessionEnd` reasons are handled explicitly. On `/reload`, live goals are
  saved with `reload_pending` and their deadline, timers are cancelled, and
  `SessionFocusChanged` restores active/waiting goals: deadlines are
  rescheduled, an idle active goal gets one continuation wake, a working
  session gets no duplicate wake, and the status hint is refreshed. After a
  real shutdown or crash, a goal armed by a previous plugin process (`boot`
  identity differs without `reload_pending`) is paused instead of appearing
  active; legacy goals without `boot` adopt the current identity. Delete,
  reset, and load reasons release runtime state, timers, and the status hint.
- Goal and settings writes use `maki.fs.atomic_write`; the settings cache is
  updated only after a successful write. State lives in
  `maki.session.data_dir()/goal.json`; settings live in
  `<state_dir>/maki-goal/settings.json`.

## Settings

| Key | Default | Meaning |
| --- | --- | --- |
| `max_automatic_turns` | 25 | Goal-owned model round-trips per epoch; `0` disables automatic continuation |
| `no_progress_turns` | 3 | Consecutive goal-owned turns without a tool call before pausing; `0` disables |
| `default_wait_ms` | 300000 | Default `goal_wait` polling deadline; `0` disables polling |
| `wait_timeout_ms` | 1800000 | Maximum continuous wait before pausing; `0` disables the timeout |

## Permissions

```toml
[permissions]
agent = true
fs_read = true
fs_write = true
session_read = true
session_write = true
```

`session_read` lets `TurnStart` carry the prompt text used to tell user turns
from goal wakes, and lets `goal_complete` read transcript evidence. `agent`
allows the mailbox wake and the reviewer subagent; `session_write` allows the
mailbox wake and compaction reminder.

## Limitations

- TUI only. Mailbox wakes are claimed by `maki-ui`; headless (`-p`, SDK) and ACP
  cannot continue a goal yet. See [CORE_CHANGES.md](CORE_CHANGES.md).
- One goal per session. No task tree, Sisyphus mode, multi-goal pool, or
  per-turn auditor; `todo_write` covers task tracking.
- `/goal pause` does not abort the current turn; it stops the next continuation.
  A stop-phrase user message also runs its turn before the paused state takes
  effect for future continuations.
- Terminal tools cannot force the turn to end. The model is told to stop after
  `goal_complete`, `goal_blocked`, or `goal_wait`, but the host does not enforce
  it.
- `goal_complete` costs one reviewer model call (fast tier when available, with
  parent-model fallback) and its tokens are charged to the goal. The reviewer
  checks bounded transcript evidence plus the assistant's summary, and fails
  closed on reviewer errors or malformed verdicts. Where the host cannot open a
  nested reviewer session, completion is rejected rather than verified.
- A goal is not inherited by a fork. `/reload` restores an active or waiting
  goal and its wait timer on the next focus; a real shutdown or process restart
  pauses the previous process's active goal instead of silently leaving it
  unowned.
- Wait timers are in memory and recreated during reload restore; a restart
  pauses the goal.

## Upstream choice

pi-goal-x is a planning system: 16 commands, draft questionnaires, task trees,
an auditor child session, a blocker Oracle, and a dashboard. narumiruna/pi-goal
is a continuation system: one objective, three tools, explicit stop states, and
strict continuation safety. This port follows the second, and deliberately
leaves the first to maki's built-ins.
