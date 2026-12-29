local State = require("goal.state")
local Status = require("goal.status")
local Reviewer = require("goal.reviewer")

local M = {}

local sessions = {}

local handle_wait_timeout

local BACKGROUND_WAIT_REASON = "waiting for background work"
local REVIEWER_MAX_ATTEMPTS = 2
local MAX_BLOCKER_EVIDENCE = 4000
local REVIEWER_NAME = "goal-reviewer"
local NO_TOOLS = maki.json.decode("[]") or {}

local function make_boot_id()
  local sec, usec = 0, 0
  if maki.uv and maki.uv.gettimeofday then
    local ok, s, u = pcall(maki.uv.gettimeofday)
    if ok then
      sec, usec = s or 0, u or 0
    end
  end
  if sec == 0 then
    sec = os.time()
  end
  return string.format("%d-%06d-%06d", sec, usec or 0, math.random(0, 999999))
end

local BOOT_ID = make_boot_id()

function M.boot_id()
  return BOOT_ID
end

local STOP_PHRASES = {
  ["stop"] = true,
  ["pause"] = true,
  ["stop goal"] = true,
  ["stop the goal"] = true,
  ["stop this goal"] = true,
  ["pause goal"] = true,
  ["pause the goal"] = true,
  ["pause this goal"] = true,
  ["cancel goal"] = true,
  ["cancel the goal"] = true,
  ["cancel this goal"] = true,
  ["abandon goal"] = true,
  ["abandon the goal"] = true,
  ["abandon this goal"] = true,
  ["end goal"] = true,
  ["end the goal"] = true,
  ["end this goal"] = true,
}

local function entry(session_id)
  local current = sessions[session_id]
  if not current then
    current = {
      goal = nil,
      loaded = false,
      run = nil,
      timer = nil,
      objective_reminder = false,
      review_gen = 0,
      review_pending = false,
      review_token = nil,
      expected_wake = false,
    }
    sessions[session_id] = current
  end
  return current
end

local function clear_expected_wake(session_id)
  local current = sessions[session_id]
  if current then
    current.expected_wake = false
  end
end

local function warn(action, err)
  maki.log.warn(string.format("maki-plugin-goal: %s: %s", action, tostring(err)))
end

local function add_active_time(goal)
  if goal.active_since then
    goal.active_seconds = (goal.active_seconds or 0) + math.max(0, State.now() - goal.active_since)
    goal.active_since = nil
  end
end

local function objective_block(goal)
  return State.objective_block(goal.objective)
end

local function is_stop_phrase(text)
  local value = State.trim(text):lower()
  value = value:gsub("%s+", " ")
  value = value:gsub("^[%p]+%s*", ""):gsub("%s*[%p]+$", "")
  return STOP_PHRASES[State.trim(value)] == true
end

local function clear_wait(goal)
  goal.waiting = false
  goal.wait_deadline = nil
  goal.wait_reason = nil
  goal.wait_started_at = nil
  goal.wait_kind = nil
end

local function wait_timeout_deadline(goal)
  if not goal or not goal.waiting or not goal.wait_started_at then
    return nil
  end
  local settings = State.settings()
  local timeout_ms = settings.wait_timeout_ms or 0
  if timeout_ms <= 0 then
    return nil
  end
  return goal.wait_started_at + math.ceil(timeout_ms / 1000)
end

local function next_deadline(goal)
  local earliest
  if goal.waiting and goal.wait_deadline then
    earliest = goal.wait_deadline
  end
  local timeout_deadline = wait_timeout_deadline(goal)
  if timeout_deadline and (not earliest or timeout_deadline < earliest) then
    earliest = timeout_deadline
  end
  return earliest, timeout_deadline
end

function M.peek(session_id)
  local current = sessions[session_id]
  return current and current.goal or nil
end

local function pause_stale_goal(session_id, current, goal)
  goal.status = "paused"
  goal.pause_reason = "the host restarted while the goal was active"
  clear_wait(goal)
  goal.active_since = nil
  goal.reload_pending = false
  current.goal = goal
  current.loaded = true
  M.save(session_id)
  M.refresh_hint(session_id)
end

function M.get(session_id)
  if not session_id then
    return nil
  end
  local current = entry(session_id)
  if not current.loaded then
    local goal, err = State.read_goal(session_id)
    if err then
      warn("read", err)
    end
    current.goal = goal
    current.loaded = true
    if goal then
      local boot = goal.boot
      if boot == nil or boot == "" then
        goal.boot = BOOT_ID
      elseif boot ~= BOOT_ID and not goal.reload_pending and goal.status == "active" then
        pause_stale_goal(session_id, current, goal)
        return goal
      end
      if goal.status == "active" and not goal.waiting then
        goal.active_since = State.now()
      end
    end
  end
  return current.goal
end

function M.save(session_id)
  local current = sessions[session_id]
  if not current or not current.goal then
    return true
  end
  current.goal.boot = BOOT_ID
  current.goal.updated_at = State.now()
  local ok, err = State.write_goal(session_id, current.goal)
  if not ok then
    warn("save", err)
    return nil, err
  end
  return true
end

function M.refresh_hint(session_id)
  local goal = M.peek(session_id)
  local hint = goal and Status.hint(goal) or nil
  maki.ui.set_status_hint(hint and { { hint, "tool_dim" } } or nil, { session = session_id })
end

function M.cancel_timer(session_id)
  local current = sessions[session_id]
  if current and current.timer then
    local timer = current.timer
    current.timer = nil
    timer:cancel()
  end
end

local function handle_timer(session_id)
  local goal = M.get(session_id)
  if not goal or goal.status ~= "active" then
    return
  end
  local now = State.now()
  local wake_deadline = goal.wait_deadline
  local timeout_deadline = wait_timeout_deadline(goal)
  local wake_due = goal.waiting and wake_deadline and now >= wake_deadline
  local timeout_due = timeout_deadline and now >= timeout_deadline
  if wake_due and (not timeout_due or wake_deadline <= timeout_deadline) then
    clear_wait(goal)
    goal.active_since = now
    M.save(session_id)
    M.refresh_hint(session_id)
    M.wake(session_id, M.continue_text(goal))
    return
  end
  if timeout_due then
    handle_wait_timeout(session_id, goal, false, now)
    return
  end
  M.schedule_timers(session_id)
end

function M.schedule_timers(session_id)
  M.cancel_timer(session_id)
  local goal = M.get(session_id)
  if not goal or goal.status ~= "active" then
    return
  end
  local deadline = next_deadline(goal)
  if not deadline then
    return
  end
  local current = entry(session_id)
  local delay = math.min(2147483647, math.max(1, (deadline - State.now()) * 1000))
  current.timer = maki.async.spawn(function()
    maki.async.sleep(delay)
    local active = sessions[session_id]
    if active then
      active.timer = nil
    end
    handle_timer(session_id)
  end)
end

function M.wake(session_id, text, display)
  local ok, err = maki.session.notify(text, { session = session_id, wake = true, display = display })
  if not ok then
    warn("wake", err)
    return ok, err
  end
  entry(session_id).expected_wake = true
  return ok, err
end

function M.kickoff_text(goal)
  return string.format(
    [[
[MAKI GOAL START id=%s]
The user set a goal for this session. Work toward it now.

%s

Keep working without asking for permission at every step. End your turn when you believe the objective is met or you are clearly blocked. Completion is verified automatically by an independent reviewer after your turn, so do not claim completion without concrete evidence. If a blocker needs user or external action, state it clearly in your final message.]],
    goal.id,
    objective_block(goal)
  )
end

function M.continue_text(goal, feedback, with_objective)
  local lines = {
    string.format("[MAKI GOAL CONTINUE id=%s]", goal.id),
    "The goal is still active. An independent reviewer has not verified completion yet. Continue working toward the objective. Do not stop just to summarize progress. End your turn when you believe the objective is met or you are clearly blocked; completion is verified automatically after your turn.",
  }
  if feedback and ((feedback.reason and feedback.reason ~= "") or (feedback.next_step and feedback.next_step ~= "")) then
    lines[#lines + 1] = ""
    lines[#lines + 1] = State.reviewer_feedback_block(feedback.reason, feedback.next_step)
  end
  if with_objective then
    lines[#lines + 1] = ""
    lines[#lines + 1] = objective_block(goal)
  end
  return table.concat(lines, "\n")
end

function M.resume_text(goal, text)
  if not text or text == "" then
    return M.kickoff_text(goal)
  end
  return string.format(
    [[
[MAKI GOAL RESUME id=%s]
The user resumed the goal with this instruction:
%s

%s

End your turn when you believe the objective is met or you are clearly blocked; completion is verified automatically after your turn.]],
    goal.id,
    text,
    objective_block(goal)
  )
end

function M.contract(session_id)
  local goal = M.get(session_id)
  if not goal or goal.status == "cleared" then
    return ""
  end
  if goal.status ~= "active" then
    return string.format(
      "[MAKI GOAL INACTIVE id=%s]\nThe goal is %s. Do not continue working on it unless the user asks or resumes it.",
      goal.id,
      goal.status
    )
  end
  local lines = {}
  if goal.waiting then
    lines[#lines + 1] = "[MAKI GOAL WAITING id=" .. goal.id .. "]"
    lines[#lines + 1] =
      "The goal is waiting for background work or provider recovery. Do not start new work until a user message or an automatic wake arrives."
  else
    lines[#lines + 1] = "[MAKI GOAL ACTIVE id=" .. goal.id .. "]"
    lines[#lines + 1] = "Keep working toward the objective below across turns."
    lines[#lines + 1] =
      "End your turn when you believe the work is done or you are clearly blocked. Completion is verified automatically by an independent reviewer after your turn; do not claim completion without concrete evidence. If a blocker needs user or external action, state it clearly. The user owns the objective; do not edit it yourself."
  end
  lines[#lines + 1] = ""
  lines[#lines + 1] = objective_block(goal)
  if goal.token_budget then
    lines[#lines + 1] = ""
    lines[#lines + 1] = string.format("Token budget for this goal: %d.", goal.token_budget)
  end
  return table.concat(lines, "\n")
end

function M.start(session_id, objective, budget)
  local goal = M.get(session_id)
  if goal and (goal.status == "active" or goal.status == "paused" or goal.status == "blocked") then
    return nil, "a goal already exists; run /goal clear first"
  end
  M.cancel_review(session_id)
  local now = State.now()
  goal = {
    version = 1,
    id = State.new_id(),
    objective = objective,
    status = "active",
    boot = BOOT_ID,
    created_at = now,
    updated_at = now,
    active_since = now,
    active_seconds = 0,
    tokens_used = 0,
    auto_turns = 0,
    no_progress_turns = 0,
    token_budget = budget,
    waiting = false,
    wait_started_at = nil,
    reload_pending = false,
  }
  entry(session_id).goal = goal
  local ok, err = M.save(session_id)
  if not ok then
    return nil, err
  end
  M.refresh_hint(session_id)
  M.wake(session_id, M.kickoff_text(goal), "goal started")
  return goal
end

function M.pause(session_id, reason)
  local goal = M.get(session_id)
  if not goal or goal.status ~= "active" then
    return nil, "no active goal"
  end
  add_active_time(goal)
  goal.status = "paused"
  goal.pause_reason = reason or "paused by user"
  clear_wait(goal)
  goal.reload_pending = false
  clear_expected_wake(session_id)
  M.cancel_timer(session_id)
  M.save(session_id)
  M.refresh_hint(session_id)
  return goal
end

function M.resume(session_id, text, budget)
  local goal = M.get(session_id)
  if not goal then
    return nil, "no goal is set"
  end
  if goal.status ~= "paused" and goal.status ~= "blocked" and goal.status ~= "budget_limited" then
    return nil, "the goal is " .. goal.status
  end
  if goal.status == "budget_limited" and not budget then
    return nil, "the goal is budget limited; resume with /goal resume --tokens <budget>"
  end
  if budget and budget <= (goal.tokens_used or 0) then
    return nil, "the new budget must be above the tokens already used"
  end
  M.cancel_review(session_id)
  if budget then
    goal.token_budget = budget
  end
  goal.status = "active"
  goal.pause_reason = nil
  goal.blocker_reason = nil
  goal.blocker_evidence = nil
  goal.repeated_turns = nil
  clear_wait(goal)
  goal.reload_pending = false
  goal.active_since = State.now()
  goal.auto_turns = 0
  goal.no_progress_turns = 0
  M.cancel_timer(session_id)
  M.save(session_id)
  M.refresh_hint(session_id)
  M.wake(session_id, M.resume_text(goal, State.trim(text)))
  return goal
end

function M.edit(session_id, objective, budget)
  local goal = M.get(session_id)
  if not goal then
    return nil, "no goal is set"
  end
  if goal.status ~= "active" and goal.status ~= "paused" and goal.status ~= "blocked" then
    return nil, "the goal is " .. goal.status
  end
  add_active_time(goal)
  goal.objective = objective
  goal.id = State.new_id()
  if budget then
    goal.token_budget = budget
  end
  clear_wait(goal)
  goal.reload_pending = false
  goal.auto_turns = 0
  goal.no_progress_turns = 0
  clear_expected_wake(session_id)
  M.cancel_timer(session_id)
  if goal.status == "active" then
    goal.active_since = State.now()
  end
  M.save(session_id)
  M.refresh_hint(session_id)
  if goal.status == "active" then
    M.wake(session_id, M.resume_text(goal, "The objective changed. Re-read it and continue."))
  end
  return goal
end

function M.complete(session_id, summary)
  local goal = M.get(session_id)
  if not goal or goal.status ~= "active" then
    return nil, "no active goal"
  end
  add_active_time(goal)
  goal.status = "complete"
  goal.completion_summary = summary
  clear_wait(goal)
  goal.reload_pending = false
  M.cancel_timer(session_id)
  M.save(session_id)
  M.refresh_hint(session_id)
  return goal
end

function M.block(session_id, reason, evidence, repeated_turns)
  local goal = M.get(session_id)
  if not goal or goal.status ~= "active" then
    return nil, "no active goal"
  end
  add_active_time(goal)
  goal.status = "blocked"
  goal.blocker_reason = reason
  goal.blocker_evidence = evidence
  goal.repeated_turns = repeated_turns
  clear_wait(goal)
  goal.reload_pending = false
  M.cancel_timer(session_id)
  M.save(session_id)
  M.refresh_hint(session_id)
  return goal
end

function M.budget_limited(session_id)
  local goal = M.get(session_id)
  if not goal or goal.status ~= "active" then
    return nil, "no active goal"
  end
  add_active_time(goal)
  goal.status = "budget_limited"
  clear_wait(goal)
  goal.reload_pending = false
  M.cancel_timer(session_id)
  M.save(session_id)
  M.refresh_hint(session_id)
  return goal
end

function M.clear(session_id)
  local goal = M.get(session_id)
  if not goal then
    return nil, "no goal is set"
  end
  add_active_time(goal)
  goal.status = "cleared"
  clear_wait(goal)
  goal.reload_pending = false
  goal.active_since = nil
  clear_expected_wake(session_id)
  M.cancel_timer(session_id)
  M.save(session_id)
  M.refresh_hint(session_id)
  return goal
end

function M.cancel_review(session_id)
  local current = sessions[session_id]
  if not current then
    return
  end
  current.review_gen = (current.review_gen or 0) + 1
  current.review_pending = false
  local token = current.review_token
  current.review_token = nil
  if token then
    token.cancelled = true
    local task = token.task
    token.task = nil
    if task then
      local ok, err = pcall(task.cancel, task)
      if not ok then
        warn("cancel review", err)
      end
    end
  end
end

function M.forget(session_id)
  M.cancel_review(session_id)
  M.cancel_timer(session_id)
  clear_expected_wake(session_id)
  sessions[session_id] = nil
  maki.ui.set_status_hint(nil, { session = session_id })
end

function M.add_tokens(session_id, amount)
  local goal = M.get(session_id)
  if not goal or not amount or amount <= 0 then
    return
  end
  goal.tokens_used = (goal.tokens_used or 0) + amount
  M.save(session_id)
  M.refresh_hint(session_id)
end

local function charge(goal, usage)
  if not usage then
    return
  end
  goal.tokens_used = (goal.tokens_used or 0)
    + (usage.input_tokens or 0)
    + (usage.output_tokens or 0)
    + (usage.cache_creation_input_tokens or 0)
    + (usage.cache_read_input_tokens or 0)
end

local function truncate_plain(text, limit)
  text = tostring(text or "")
  if #text <= limit then
    return text
  end
  return text:sub(1, limit - 3) .. "..."
end

local function session_status(session_id)
  local ok, snapshot = pcall(maki.session.read, { session = session_id })
  if not ok then
    return nil
  end
  return snapshot and snapshot.status or nil
end

local function model_spec_from_snapshot(session_id)
  local ok, snapshot = pcall(maki.session.read, { session = session_id })
  if not ok or type(snapshot) ~= "table" then
    return nil
  end
  local model = snapshot.model
  if type(model) == "string" then
    return model
  end
  if type(model) == "table" then
    if type(model.spec) == "string" then
      return model.spec
    end
    if type(model.provider) == "string" and type(model.id) == "string" then
      return model.provider .. "/" .. model.id
    end
  end
  return nil
end

local function resolve_reviewer_model(session_id)
  local parent_spec = model_spec_from_snapshot(session_id)
  local provider
  if parent_spec then
    provider = parent_spec:match("^([^/]+)/")
  end
  local ok, model = pcall(maki.model.tier, "weak", provider)
  if ok and type(model) == "table" and type(model.spec) == "string" and model.spec ~= "" then
    return model.spec
  end
  return parent_spec
end

local function cleanup_reviewer_task(task_id)
  if not task_id then
    return
  end
  local ok, removed, err = pcall(maki.task.remove, task_id)
  if not ok then
    warn("reviewer cleanup", removed)
  elseif not removed and err then
    warn("reviewer cleanup", err)
  end
end

local function call_reviewer(session_id, goal, evidence, model_spec)
  local opts = {
    session = session_id,
    scope = "task",
    system = Reviewer.system_prompt(),
    tools = NO_TOOLS,
    name = REVIEWER_NAME,
  }
  if model_spec then
    opts.model_spec = model_spec
  end
  local ok, reviewer, setup_err = pcall(maki.agent.session, opts)
  if not ok then
    return nil, "reviewer setup failed: " .. tostring(reviewer), 0
  end
  if not reviewer then
    return nil, "reviewer setup failed: " .. tostring(setup_err), 0
  end
  local task_id
  local id_ok, id = pcall(function()
    return reviewer:id()
  end)
  if id_ok then
    task_id = id
  end
  local closed = false
  local function close_reviewer()
    if closed then
      return
    end
    local close_ok, close_err = pcall(function()
      reviewer:close()
    end)
    if close_ok then
      closed = true
    else
      warn("close reviewer", close_err)
    end
  end
  local hook_ok, hook_err = pcall(maki.async.on_cancel, function()
    close_reviewer()
  end)
  if not hook_ok then
    warn("reviewer cancel hook", hook_err)
  end
  local prompt = Reviewer.user_prompt(goal, evidence)
  local prompt_ok, result, prompt_err = pcall(function()
    return reviewer:prompt(prompt)
  end)
  close_reviewer()
  cleanup_reviewer_task(task_id)
  local tokens = 0
  if type(result) == "table" then
    tokens = (tonumber(result.input_tokens) or 0) + (tonumber(result.output_tokens) or 0)
  end
  if not prompt_ok then
    return nil, "reviewer call failed: " .. tostring(result), tokens
  end
  if prompt_err then
    return nil, "reviewer call failed: " .. tostring(prompt_err), tokens
  end
  if type(result) ~= "table" then
    return nil, "reviewer returned no response", tokens
  end
  return tostring(result.text or ""), nil, tokens
end

local function run_review_attempts(session_id, goal)
  local evidence, evidence_err = Reviewer.evidence(session_id)
  if not evidence then
    return {
      error = "reviewer setup failed: cannot read transcript: " .. tostring(evidence_err),
      tokens = 0,
      evidence = "",
    }
  end
  local model_spec = resolve_reviewer_model(session_id)
  local total_tokens = 0
  local last_err
  for _ = 1, REVIEWER_MAX_ATTEMPTS do
    local text, err, tokens = call_reviewer(session_id, goal, evidence, model_spec)
    total_tokens = total_tokens + (tokens or 0)
    if err then
      return { error = err, tokens = total_tokens, evidence = evidence }
    end
    local verdict, parse_err = Reviewer.parse_verdict(text)
    if verdict then
      return { verdict = verdict, tokens = total_tokens, evidence = evidence }
    end
    last_err = parse_err
  end
  return {
    error = tostring(last_err or "reviewer returned an unusable response"),
    tokens = total_tokens,
    evidence = evidence,
  }
end

local function enforce_budget(session_id, goal)
  if goal.token_budget and (goal.tokens_used or 0) >= goal.token_budget then
    M.budget_limited(session_id)
    return true
  end
  return false
end

local function enforce_limits(session_id, goal)
  local settings = State.settings()
  if settings.no_progress_turns > 0 and (goal.no_progress_turns or 0) >= settings.no_progress_turns then
    M.pause(session_id, "no progress")
    return true
  end
  if settings.max_automatic_turns > 0 and (goal.auto_turns or 0) >= settings.max_automatic_turns then
    M.pause(session_id, "automatic turn limit")
    return true
  end
  return false
end

local mark_background_wait
local schedule_review

local function finish_background_wait(session_id, goal)
  clear_wait(goal)
  M.cancel_timer(session_id)
  if goal.active_since == nil then
    goal.active_since = State.now()
  end
  if enforce_budget(session_id, goal) then
    return
  end
  if enforce_limits(session_id, goal) then
    return
  end
  M.save(session_id)
  M.refresh_hint(session_id)
  schedule_review(session_id, "idle")
end

handle_wait_timeout = function(session_id, goal, restore, now)
  now = now or State.now()
  if goal.wait_kind == "background" then
    local status = session_status(session_id)
    if status == "idle" then
      finish_background_wait(session_id, goal)
      return
    end
    if status == "working" or status == "needs_input" then
      goal.wait_started_at = now
      M.save(session_id)
      M.schedule_timers(session_id)
      return
    end
  end
  if restore then
    M.pause(session_id, "wait timed out")
    return
  end
  local waited = math.max(0, now - (goal.wait_started_at or now))
  M.pause(session_id, "wait timed out after " .. Status.duration(waited))
end

local function review_is_current(current, token, goal_id, gen)
  return token ~= nil
    and not token.cancelled
    and current.review_token == token
    and current.review_gen == gen
    and current.goal ~= nil
    and current.goal.id == goal_id
    and current.goal.status == "active"
end

local function maybe_schedule_pending(session_id)
  local current = sessions[session_id]
  if not current or not current.review_pending then
    return
  end
  current.review_pending = false
  if current.review_token then
    return
  end
  local goal = M.get(session_id)
  if not goal or goal.status ~= "active" or goal.waiting then
    return
  end
  local status = session_status(session_id)
  if status == "working" or status == "needs_input" then
    mark_background_wait(session_id, goal, current)
    return
  end
  if status ~= "idle" then
    return
  end
  if enforce_budget(session_id, goal) then
    return
  end
  if enforce_limits(session_id, goal) then
    return
  end
  M.save(session_id)
  M.refresh_hint(session_id)
  schedule_review(session_id, "idle")
end

local function run_review(session_id, goal_id, gen, token)
  local current = entry(session_id)
  local goal = current.goal
  if not goal or goal.id ~= goal_id then
    if current.review_token == token then
      current.review_token = nil
    end
    maybe_schedule_pending(session_id)
    return
  end
  local outcome = run_review_attempts(session_id, goal)
  local valid = review_is_current(current, token, goal_id, gen)
  if current.review_token == token then
    current.review_token = nil
  end
  if not valid then
    maybe_schedule_pending(session_id)
    return
  end
  goal = M.get(session_id)
  if not goal or goal.status ~= "active" or goal.id ~= goal_id then
    maybe_schedule_pending(session_id)
    return
  end
  current.review_pending = false
  if outcome.tokens and outcome.tokens > 0 then
    goal.tokens_used = (goal.tokens_used or 0) + outcome.tokens
  end
  if outcome.error then
    M.pause(session_id, "reviewer error: " .. truncate_plain(outcome.error, 200))
    return
  end
  local verdict = outcome.verdict
  local reason = (verdict and verdict.reason) or ""
  if not verdict then
    M.pause(session_id, "reviewer error: missing verdict")
    return
  end
  if verdict.verdict == "done" then
    local summary = reason ~= "" and reason or "reviewer verified completion"
    local done, err = M.complete(session_id, summary)
    if not done then
      warn("complete", err)
    end
    return
  elseif verdict.verdict == "continue" then
    if enforce_budget(session_id, goal) then
      return
    end
    if enforce_limits(session_id, goal) then
      return
    end
    if goal.waiting then
      clear_wait(goal)
    end
    if goal.active_since == nil then
      goal.active_since = State.now()
    end
    M.cancel_timer(session_id)
    M.save(session_id)
    M.refresh_hint(session_id)
    local with_objective = current.objective_reminder == true
    if with_objective then
      current.objective_reminder = false
    end
    M.wake(session_id, M.continue_text(goal, verdict, with_objective))
    return
  elseif verdict.verdict == "blocked" then
    local evidence = outcome.evidence or ""
    if evidence == "" then
      evidence = reason ~= "" and reason or "reviewer reported a blocker"
    end
    local blocked, err = M.block(
      session_id,
      reason ~= "" and reason or "blocked by reviewer",
      truncate_plain(evidence, MAX_BLOCKER_EVIDENCE),
      3
    )
    if not blocked then
      warn("block", err)
    end
    return
  elseif verdict.verdict == "paused" then
    M.pause(session_id, reason ~= "" and reason or "paused by reviewer")
    return
  else
    M.pause(session_id, "reviewer error: unsupported verdict")
    return
  end
end

mark_background_wait = function(session_id, goal, current)
  if not goal or goal.status ~= "active" then
    return
  end
  if goal.waiting then
    if goal.wait_kind == "background" then
      M.schedule_timers(session_id)
    end
    return
  end
  add_active_time(goal)
  goal.waiting = true
  goal.wait_kind = "background"
  goal.wait_reason = BACKGROUND_WAIT_REASON
  goal.wait_deadline = nil
  if not goal.wait_started_at then
    goal.wait_started_at = State.now()
  end
  goal.active_since = nil
  M.save(session_id)
  M.refresh_hint(session_id)
  M.schedule_timers(session_id)
end

schedule_review = function(session_id, status_hint)
  local current = entry(session_id)
  local goal = M.get(session_id)
  if not goal or goal.status ~= "active" or goal.waiting then
    return
  end
  if current.review_token then
    current.review_pending = true
    return
  end
  local status = status_hint or session_status(session_id)
  if status == "working" or status == "needs_input" then
    mark_background_wait(session_id, goal, current)
    return
  end
  if status ~= "idle" then
    return
  end
  current.review_gen = (current.review_gen or 0) + 1
  local gen = current.review_gen
  local goal_id = goal.id
  local token = { gen = gen, goal_id = goal_id, cancelled = false }
  current.review_token = token
  current.review_pending = false
  token.task = maki.async.spawn(function()
    local ok, err = pcall(run_review, session_id, goal_id, gen, token)
    if ok then
      return
    end
    warn("review", err)
    local active = sessions[session_id]
    if not active or active.review_token ~= token then
      return
    end
    active.review_token = nil
    active.review_pending = false
    if token.cancelled or active.review_gen ~= gen then
      return
    end
    local active_goal = active.goal
    if active_goal and active_goal.status == "active" and active_goal.id == goal_id then
      M.pause(session_id, "reviewer error: " .. truncate_plain(tostring(err), 200))
    end
  end)
end

local function on_turn_start(session_id, text)
  M.cancel_review(session_id)
  local current = entry(session_id)
  local origin = "user"
  if text == "" then
    if current.expected_wake then
      origin = "goal"
    else
      origin = "host"
    end
  end
  current.expected_wake = false
  current.run = { origin = origin, tool_calls = 0 }
  local goal = M.get(session_id)
  if not goal then
    return
  end
  if goal.status ~= "active" then
    M.refresh_hint(session_id)
    return
  end
  if text ~= "" then
    current.objective_reminder = false
    goal.auto_turns = 0
    goal.no_progress_turns = 0
    goal.wait_started_at = nil
    if is_stop_phrase(text) then
      current.run.stop_requested = true
      M.pause(session_id, "stopped by user message")
      return
    end
  end
  if goal.waiting then
    clear_wait(goal)
    M.cancel_timer(session_id)
  end
  if goal.active_since == nil then
    goal.active_since = State.now()
  end
  M.save(session_id)
  M.refresh_hint(session_id)
end

local function on_tool_start(session_id)
  local current = sessions[session_id]
  if current and current.run then
    current.run.tool_calls = current.run.tool_calls + 1
  end
end

local function on_turn_end(session_id, data)
  local goal = M.get(session_id)
  local current = entry(session_id)
  local run = current.run
  current.run = nil
  if not goal then
    return
  end
  if run and (run.origin == "goal" or run.origin == "host") then
    charge(goal, data.usage)
    local turns = tonumber(data.num_turns)
    if not turns or turns < 1 or turns ~= math.floor(turns) then
      turns = 1
    end
    goal.auto_turns = (goal.auto_turns or 0) + turns
  end
  if run and run.disposition then
    M.save(session_id)
    M.refresh_hint(session_id)
    return
  end
  if goal.status ~= "active" then
    M.save(session_id)
    M.refresh_hint(session_id)
    return
  end
  if not run then
    M.save(session_id)
    M.refresh_hint(session_id)
    return
  end
  local reason = data.reason
  if reason == "cancelled" then
    M.pause(session_id, "cancelled by user")
    return
  end
  if reason ~= "finished" then
    M.pause(session_id, "turn ended: " .. tostring(reason))
    return
  end
  if enforce_budget(session_id, goal) then
    return
  end
  if goal.waiting then
    M.save(session_id)
    M.refresh_hint(session_id)
    return
  end
  if run.origin == "goal" then
    goal.wait_started_at = nil
  end
  if run.tool_calls > 0 then
    goal.no_progress_turns = 0
  elseif run.origin == "goal" then
    goal.no_progress_turns = (goal.no_progress_turns or 0) + 1
  end
  if run.stop_requested then
    M.save(session_id)
    M.refresh_hint(session_id)
    return
  end
  local status = session_status(session_id)
  if status == "working" or status == "needs_input" then
    mark_background_wait(session_id, goal, current)
    return
  end
  if enforce_limits(session_id, goal) then
    return
  end
  if status == "idle" then
    if goal.active_since == nil then
      goal.active_since = State.now()
    end
    M.save(session_id)
    M.refresh_hint(session_id)
    schedule_review(session_id, "idle")
    return
  end
  M.save(session_id)
  M.refresh_hint(session_id)
end

local function on_turn_error(session_id, data)
  local goal = M.get(session_id)
  if not goal or goal.status ~= "active" then
    return
  end
  local current = sessions[session_id]
  local message = tostring(data.message or "")
  local lower = message:lower()
  local usage_limit = lower:find("usage limit", 1, true)
    or lower:find("quota", 1, true)
    or lower:find("rate limit", 1, true)
    or lower:find("insufficient", 1, true)
  if usage_limit then
    local reason = "usage limit: " .. Status.truncate(message, 120)
    M.pause(session_id, reason)
    if current and current.run then
      current.run.disposition = { status = "paused", reason = reason }
    end
    return
  end
  add_active_time(goal)
  local reason = "provider error: " .. Status.truncate(message, 120)
  goal.waiting = true
  goal.wait_kind = "provider"
  goal.wait_reason = reason
  goal.wait_deadline = nil
  if not goal.wait_started_at then
    goal.wait_started_at = State.now()
  end
  goal.active_since = nil
  M.cancel_timer(session_id)
  M.save(session_id)
  M.refresh_hint(session_id)
  M.schedule_timers(session_id)
  if current and current.run then
    current.run.disposition = { status = "waiting", reason = reason }
  end
end

local function on_compaction_done(session_id)
  local goal = M.get(session_id)
  if not goal or goal.status ~= "active" then
    return
  end
  local current = entry(session_id)
  current.objective_reminder = true
  local reminder = string.format(
    [[
[MAKI GOAL REMINDER id=%s]
The conversation history was compacted. The goal is still active. Re-read the objective below before continuing. End your turn when you believe the objective is met or you are clearly blocked; completion is verified automatically after your turn.

%s]],
    goal.id,
    objective_block(goal)
  )
  local ok, err = maki.session.notify(reminder, { session = session_id, display = "goal reminder after compaction" })
  if not ok then
    warn("reminder", err)
  end
end

local function on_status_changed(session_id, status)
  if status ~= "idle" then
    return
  end
  local current = sessions[session_id]
  if not current then
    return
  end
  local goal = M.get(session_id)
  if not goal or goal.status ~= "active" then
    return
  end
  if goal.waiting then
    if goal.wait_kind ~= "background" then
      return
    end
    finish_background_wait(session_id, goal)
    return
  end
  maybe_schedule_pending(session_id)
end

local function dispatch_restore(session_id, current, goal)
  local status = session_status(session_id)
  if status == "idle" then
    if enforce_budget(session_id, goal) then
      return
    end
    if enforce_limits(session_id, goal) then
      return
    end
    M.save(session_id)
    M.refresh_hint(session_id)
    schedule_review(session_id, "idle")
  elseif status == "working" or status == "needs_input" then
    if not current.run then
      current.run = { origin = "goal", tool_calls = 0, recovered = true }
    end
  end
end

local function on_session_end(session_id, reason)
  local current = sessions[session_id]
  M.cancel_review(session_id)
  clear_expected_wake(session_id)
  if reason == "reload" then
    local goal = current and current.goal
    if not goal then
      goal = M.get(session_id)
    end
    if goal then
      goal.reload_pending = true
      M.save(session_id)
    end
    M.cancel_timer(session_id)
    sessions[session_id] = nil
    return
  end
  if reason == "shutdown" or reason == "replaced" or reason == "completed" then
    local goal = current and current.goal
    if not goal then
      goal = M.get(session_id)
    end
    if goal then
      goal.reload_pending = false
      M.save(session_id)
    end
    M.cancel_timer(session_id)
    sessions[session_id] = nil
    return
  end
  M.forget(session_id)
end

local function restore_session(session_id)
  local current = entry(session_id)
  local goal = M.get(session_id)
  if not goal then
    M.refresh_hint(session_id)
    return
  end
  local changed = false
  if goal.reload_pending then
    goal.reload_pending = false
    goal.boot = BOOT_ID
    changed = true
  end
  if goal.status ~= "active" then
    if changed then
      M.save(session_id)
    end
    M.refresh_hint(session_id)
    return
  end
  if goal.waiting then
    local now = State.now()
    local wake_deadline = goal.wait_deadline
    local timeout_deadline = wait_timeout_deadline(goal)
    local wake_due = wake_deadline and wake_deadline <= now
    local timeout_due = timeout_deadline and timeout_deadline <= now
    local wake_wins = wake_due and (not timeout_due or wake_deadline <= timeout_deadline)
    if wake_wins then
      clear_wait(goal)
      if goal.active_since == nil then
        goal.active_since = now
      end
      M.save(session_id)
      M.refresh_hint(session_id)
      M.wake(session_id, M.continue_text(goal))
      return
    end
    if timeout_due then
      handle_wait_timeout(session_id, goal, true, now)
      return
    end
    local status = session_status(session_id)
    if not goal.wait_deadline and status == "idle" then
      finish_background_wait(session_id, goal)
      return
    end
    if changed then
      M.save(session_id)
    end
    M.refresh_hint(session_id)
    M.schedule_timers(session_id)
    return
  end
  if goal.active_since == nil then
    goal.active_since = State.now()
  end
  if changed then
    M.save(session_id)
  end
  M.refresh_hint(session_id)
  dispatch_restore(session_id, current, goal)
end

function M.on_event(ev)
  local data = ev.data or {}
  local session_id = data.session_id
  if not session_id then
    return
  end
  if ev.event == "TurnStart" then
    if data.text ~= nil then
      on_turn_start(session_id, data.text)
    end
  elseif ev.event == "ToolStart" then
    on_tool_start(session_id)
  elseif ev.event == "TurnEnd" then
    on_turn_end(session_id, data)
  elseif ev.event == "TurnError" then
    on_turn_error(session_id, data)
  elseif ev.event == "CompactionDone" then
    on_compaction_done(session_id)
  elseif ev.event == "SessionFocusChanged" then
    restore_session(session_id)
  elseif ev.event == "SessionStatusChanged" then
    on_status_changed(session_id, data.status)
  elseif ev.event == "SessionEnd" then
    on_session_end(session_id, data.reason)
  elseif ev.event == "SessionReset" then
    M.forget(session_id)
  end
end

return M
