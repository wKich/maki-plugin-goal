local State = require("goal.state")
local Status = require("goal.status")
local Runtime = require("goal.runtime")
local Notice = require("goal.notice")

local M = {}

local function notify(message)
  Notice.show(message)
end

local function focused_session()
  local session, err = maki.session.read()
  if not session then
    return nil, err
  end
  return session.id
end

local function parse_with_tokens(args)
  args = State.trim(args)
  if args:sub(1, 8) == "--tokens" then
    local tokens, rest = args:match("^%-%-tokens%s+(%S+)%s*(.*)$")
    if not tokens then
      return nil, nil, "usage: --tokens <budget> <objective>"
    end
    local budget, err = State.parse_budget(tokens)
    if not budget then
      return nil, nil, err
    end
    return State.trim(rest), budget
  end
  return args, nil
end

local function cmd_status(session_id)
  local goal = Runtime.get(session_id)
  notify(Status.detail(goal, State.settings()))
end

local function cmd_start(session_id, args)
  local objective, budget, err = parse_with_tokens(args)
  if not objective then
    notify(err)
    return
  end
  if objective == "" then
    notify("usage: /goal [--tokens 100k] <objective>")
    return
  end
  if #objective > State.max_objective() then
    notify(string.format("objective is limited to %d characters", State.max_objective()))
    return
  end
  local goal, start_err = Runtime.start(session_id, objective, budget)
  if not goal then
    notify(start_err)
    return
  end
  notify("goal started: " .. Status.truncate(objective, 60))
end

local function cmd_pause(session_id)
  Runtime.cancel_review(session_id)
  local goal, err = Runtime.pause(session_id, "paused by user")
  if not goal then
    notify(err)
    return
  end
  notify("goal paused")
end

local function cmd_resume(session_id, args)
  local text, budget, err = parse_with_tokens(args)
  if not text then
    notify(err)
    return
  end
  local goal, resume_err = Runtime.resume(session_id, text, budget)
  if not goal then
    notify(resume_err)
    return
  end
  notify("goal resumed")
end

local function cmd_edit(session_id, args)
  local objective, budget, err = parse_with_tokens(args)
  if not objective then
    notify(err)
    return
  end
  if objective == "" then
    notify("usage: /goal edit <objective>")
    return
  end
  if #objective > State.max_objective() then
    notify(string.format("objective is limited to %d characters", State.max_objective()))
    return
  end
  Runtime.cancel_review(session_id)
  local goal, edit_err = Runtime.edit(session_id, objective, budget)
  if not goal then
    notify(edit_err)
    return
  end
  notify("goal updated")
end

local function cmd_clear(session_id)
  Runtime.cancel_review(session_id)
  local goal, err = Runtime.clear(session_id)
  if not goal then
    notify(err)
    return
  end
  notify("goal cleared")
end

local function cmd_settings(args)
  local settings = State.settings()
  args = State.trim(args)
  if args == "" then
    notify(
      string.format(
        "max_automatic_turns=%d no_progress_turns=%d wait_timeout_ms=%d",
        settings.max_automatic_turns,
        settings.no_progress_turns,
        settings.wait_timeout_ms
      )
    )
    return
  end
  local key, value = args:match("^(%S+)%s+(%S+)$")
  if not key then
    notify("usage: /goal settings <key> <value>")
    return
  end
  if not State.has_setting(key) then
    notify("unknown setting: " .. key)
    return
  end
  local number = tonumber(value)
  if not number or number < 0 or number ~= math.floor(number) then
    notify("value must be a non-negative integer")
    return
  end
  local updated = {}
  for existing_key, existing_value in pairs(settings) do
    updated[existing_key] = existing_value
  end
  updated[key] = number
  local ok, err = State.write_settings(updated)
  if not ok then
    notify("cannot save settings: " .. tostring(err))
    return
  end
  notify(string.format("%s=%d", key, number))
end

local function help()
  return table.concat({
    "/goal [--tokens 100k] <objective>  start a goal",
    "/goal status                      show the focused goal",
    "/goal pause                       pause automatic work",
    "/goal resume [--tokens N] [text]  resume a paused or blocked goal",
    "/goal edit [--tokens N] <obj>     change the objective",
    "/goal clear                       archive the goal",
    "/goal settings [key value]        show or change limits (max_automatic_turns, no_progress_turns, wait_timeout_ms)",
  }, "\n")
end

local function dispatch(session_id, args)
  local head, rest = args:match("^(%S+)%s*(.*)$")
  if not head then
    cmd_status(session_id)
  elseif head == "status" then
    cmd_status(session_id)
  elseif head == "pause" then
    cmd_pause(session_id)
  elseif head == "resume" then
    cmd_resume(session_id, rest)
  elseif head == "edit" then
    cmd_edit(session_id, rest)
  elseif head == "clear" or head == "stop" then
    cmd_clear(session_id)
  elseif head == "settings" then
    cmd_settings(rest)
  elseif head == "help" then
    notify(help())
  elseif head == "start" then
    cmd_start(session_id, rest)
  else
    cmd_start(session_id, args)
  end
end

function M.register()
  maki.api.register_command({
    name = "/goal",
    description = "Run a session goal to completion",
    nargs = "*",
    handler = function(opts)
      local session_id, err = focused_session()
      if not session_id then
        notify(err or "no focused session")
        return
      end
      dispatch(session_id, State.trim(opts.args))
    end,
  })
end

return M
