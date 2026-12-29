# maki-plugin-goal

Session-scoped `/goal` mode for [maki](https://github.com/gabvee/maki). Give the
agent an objective once and it keeps working, turn after turn, until the goal
is completed, blocked, paused, or out of budget.

![maki /goal status](assets/goal-status.png)

## Install

Add the package in `~/.config/maki/init.lua`:

```lua
maki.pack.add({
  { src = "https://github.com/wKich/maki-plugin-goal", version = "main" },
})
```

Run `/reload` or restart maki. The plugin's own `plugin.toml` carries the
permissions it needs, so your global `plugin.toml` stays untouched.

For local development, symlink the checkout into the package dir:

```sh
mkdir -p ~/.local/share/maki/site/pack/local/start
ln -s "$PWD" ~/.local/share/maki/site/pack/local/start/maki-plugin-goal
```

## Usage

```text
/goal Fix the flaky login test and make the suite pass
/goal --tokens 100k Refactor the parser and keep tests green
```

The agent receives the goal contract, works until it ends its turn, and gets a
short reminder after compaction. After each eligible turn at idle, an
independent no-tools reviewer checks the transcript and decides `done`,
`continue`, `blocked`, or `paused`; goal control tools are not registered for
the model.

| Command | Action |
| --- | --- |
| `/goal [--tokens N] <objective>` | Create and start a goal |
| `/goal status` | Show status, objective, elapsed time, turns, tokens |
| `/goal pause` / `/goal resume [text]` | Pause continuations / resume a paused or blocked goal |
| `/goal edit [--tokens N] <objective>` | Replace the objective |
| `/goal clear` | Archive the goal |
| `/goal settings [key value]` | Show or change global limits |
| `/goal help` | Show the command list |

`/goal status` output and the status-bar hint:

```text
Goal goal-1766224000-123456
Status: paused
Objective: Make the test suite pass and fix the flaky login test
Elapsed: 12m34s
Automatic responses: 7/25
Tokens: 48320/100000
Paused: paused by user
```

```text
goal: Make the test suite pass and fix the ... [paused 48320/100000 tok]
```

A user message like `stop` or `pause the goal` pauses the active goal. Limits
default to 25 automatic model turns, 3 turns without a tool call, and a 30
minute wait timeout; change them with `/goal settings` (`max_automatic_turns`,
`no_progress_turns`, `wait_timeout_ms`). A background wait's timeout is a status
check: while the session reports `working` or `needs_input` the wait is renewed
instead of pausing, and when the session is `idle` the wait clears and the
reviewer is scheduled; provider-error and legacy waits still pause when the
timeout expires. Turns woken by host background-task completion are charged to
active goals as automatic turns, but only plugin-woken goal turns count as
no-progress when they end without a tool call. Reviewer failures retry once,
then pause the goal with a reviewer-error reason.

Currently TUI only: headless and ACP sessions cannot be woken for continuation
yet. The automatic review runs in a separate no-tools session because maki has
no plugin idle hook, no full-context `session.generate`, and no background-job
visibility; see [CORE_CHANGES.md](CORE_CHANGES.md) for host assumptions and
[openspec/specs/goal-mode/spec.md](openspec/specs/goal-mode/spec.md) for the
full behavior spec.

## Inspiration

- [narumiruna/pi-goal](https://github.com/narumiruna/pi-extensions/tree/main/packages/pi-goal) -
  the continuation model this port follows: one objective, explicit stop
  states, and bounded automatic turns.
- [g4bwy/maki-goal](https://github.com/g4bwy/maki-goal) - the original maki
  implementation, currently outdated after maki's keymap and tool-schema
  changes.
- OpenCode `/goal` -
  [implementation](https://github.com/anomalyco/opencode/blob/dev/packages/core/src/plugin/goal.ts)
  and [behavior](https://github.com/anomalyco/opencode/pull/58508): a reviewer
  decides `done`, `continue`, `blocked`, `paused`, or `wait` and the session
  continues from an idle hook.
