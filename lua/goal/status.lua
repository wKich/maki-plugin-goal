local M = {}

local LABELS = {
  active = "active",
  paused = "paused",
  blocked = "blocked",
  budget_limited = "budget limit",
  complete = "complete",
  cleared = "cleared",
}

function M.truncate(text, limit)
  text = (text or ""):gsub("%s+", " ")
  if #text <= limit then
    return text
  end
  return text:sub(1, limit - 3) .. "..."
end

function M.duration(seconds)
  seconds = math.max(0, math.floor(seconds or 0))
  local hours = math.floor(seconds / 3600)
  local minutes = math.floor((seconds % 3600) / 60)
  local rest = seconds % 60
  if hours > 0 then
    return string.format("%dh%02dm", hours, minutes)
  end
  if minutes > 0 then
    return string.format("%dm%02ds", minutes, rest)
  end
  return string.format("%ds", rest)
end

function M.elapsed(goal)
  local seconds = goal.active_seconds or 0
  if goal.active_since then
    seconds = seconds + math.max(0, os.time() - goal.active_since)
  end
  return seconds
end

function M.label(goal)
  local label = LABELS[goal.status] or goal.status
  if goal.status == "active" and goal.waiting then
    return "waiting"
  end
  return label
end

function M.hint(goal)
  if not goal or goal.status == "complete" or goal.status == "cleared" then
    return nil
  end
  local progress = ""
  if goal.token_budget then
    progress = string.format(" %d/%d tok", goal.tokens_used or 0, goal.token_budget)
  end
  return string.format("goal: %s [%s%s]", M.truncate(goal.objective, 40), M.label(goal), progress)
end

function M.detail(goal, settings)
  if not goal then
    return "No goal is set."
  end
  local max_turns = settings.max_automatic_turns
  local turn_limit = max_turns == 0 and "off" or tostring(max_turns)
  local lines = {
    string.format("Goal %s", goal.id),
    string.format("Status: %s", M.label(goal)),
    string.format("Objective: %s", goal.objective),
    string.format("Elapsed: %s", M.duration(M.elapsed(goal))),
    string.format("Automatic responses: %d/%s", goal.auto_turns or 0, turn_limit),
    string.format(
      "Tokens: %d%s",
      goal.tokens_used or 0,
      goal.token_budget and string.format("/%d", goal.token_budget) or ""
    ),
  }
  if goal.waiting then
    local deadline = goal.wait_deadline and (", deadline " .. os.date("%H:%M:%S", goal.wait_deadline)) or ""
    lines[#lines + 1] = string.format("Waiting: %s%s", goal.wait_reason or "external wake", deadline)
  end
  if goal.pause_reason then
    lines[#lines + 1] = "Paused: " .. goal.pause_reason
  end
  if goal.blocker_reason then
    lines[#lines + 1] = "Blocked: " .. goal.blocker_reason
    if goal.blocker_evidence then
      lines[#lines + 1] = "Evidence: " .. M.truncate(goal.blocker_evidence, 200)
    end
  end
  if goal.completion_summary then
    lines[#lines + 1] = "Summary: " .. M.truncate(goal.completion_summary, 200)
  end
  return table.concat(lines, "\n")
end

return M
