local State = require("goal.state")
local Status = require("goal.status")
local Runtime = require("goal.runtime")
local Reviewer = require("goal.reviewer")

local M = {}

local MAX_REASON = 1000
local MAX_EVIDENCE = 4000
local MAX_SUMMARY = 4000
local MIN_WAIT_MS = 10000
local MAX_WAIT_MS = 2147483647
local NO_TOOLS = maki.json.decode("[]") or {}

local function fail(message)
  return { llm_output = "error: " .. message, is_error = true }
end

local function active_goal(ctx)
  local session_id = ctx:session_id()
  if not session_id then
    return nil, nil, "the tool is not bound to a session"
  end
  local goal = Runtime.get(session_id)
  if not goal then
    return session_id, nil, "no goal is set for this session"
  end
  if goal.status ~= "active" then
    return session_id, goal, "the goal is " .. goal.status
  end
  return session_id, goal, nil
end

local function check_id(input, goal)
  if input.goal_id ~= goal.id then
    return "stale goal id; the current id is " .. goal.id
  end
  return nil
end

local function resolve_reviewer_model(ctx)
  local model, err = maki.agent.resolve_model(ctx, { tier = "fast" })
  if model then
    return model, nil
  end
  local fallback, fallback_err = maki.agent.resolve_model(ctx)
  if fallback then
    return fallback, nil
  end
  return nil, err or fallback_err or "cannot resolve a reviewer model"
end

local function run_reviewer(ctx, session_id, goal, summary)
  local model, model_err = resolve_reviewer_model(ctx)
  if not model then
    return nil, "completion could not be verified: " .. tostring(model_err)
  end
  local evidence, evidence_err = Reviewer.evidence(session_id)
  if not evidence then
    return nil, "completion could not be verified: " .. tostring(evidence_err)
  end
  local reviewer, session_err = maki.agent.session(ctx, {
    system = Reviewer.system_prompt(),
    tools = NO_TOOLS,
    model_spec = model.spec,
    name = "goal-reviewer",
  })
  if not reviewer then
    return nil, "completion could not be verified: " .. tostring(session_err)
  end
  local prompt = Reviewer.user_prompt(goal, summary, evidence)
  local ok, result, prompt_err = pcall(reviewer.prompt, reviewer, prompt)
  pcall(reviewer.close, reviewer)
  if not ok then
    return nil, "completion could not be verified: reviewer error: " .. tostring(result)
  end
  if type(result) == "table" then
    local tokens = (tonumber(result.input_tokens) or 0) + (tonumber(result.output_tokens) or 0)
    if tokens > 0 then
      Runtime.add_tokens(session_id, tokens)
    end
  end
  if prompt_err then
    return nil, "completion could not be verified: reviewer error: " .. tostring(prompt_err)
  end
  local verdict, parse_err = Reviewer.parse_verdict(result and result.text or "")
  if not verdict then
    return nil, "completion could not be verified: " .. tostring(parse_err)
  end
  return verdict
end

local function goal_complete(input, ctx)
  local session_id, goal, err = active_goal(ctx)
  if not goal then
    return fail(err)
  end
  local id_err = check_id(input, goal)
  if id_err then
    return fail(id_err)
  end
  local summary = State.trim(input.summary)
  if summary == "" then
    return fail("summary is required")
  end
  if #summary > MAX_SUMMARY then
    return fail(string.format("summary is limited to %d characters", MAX_SUMMARY))
  end
  local verdict, review_err = run_reviewer(ctx, session_id, goal, summary)
  if not verdict then
    return fail(review_err)
  end
  if verdict.verdict == "done" then
    local done, complete_err = Runtime.complete(session_id, summary)
    if not done then
      return fail(complete_err)
    end
    local output = string.format("Goal %s is complete.\n\nCompletion evidence:\n%s", done.id, summary)
    if verdict.reason ~= "" then
      output = output .. "\n\nReviewer: " .. verdict.reason
    end
    return output
  elseif verdict.verdict == "continue" then
    local message = "completion not verified"
    if verdict.reason ~= "" then
      message = message .. ": " .. verdict.reason
    end
    if verdict.next_step then
      message = message .. "\nNext step: " .. verdict.next_step
    end
    return fail(message)
  elseif verdict.verdict == "blocked" then
    local message = "the reviewer found a blocker"
    if verdict.reason ~= "" then
      message = message .. ": " .. verdict.reason
    end
    message = message
      .. "\nCall goal_blocked with reason, evidence, and repeated_turns if the same blocker has repeated for at least three goal turns; otherwise keep working."
    return fail(message)
  else
    local message = "the reviewer could not verify completion and suggests pausing"
    if verdict.reason ~= "" then
      message = message .. ": " .. verdict.reason
    end
    return fail(message)
  end
end

local function goal_blocked(input, ctx)
  local session_id, goal, err = active_goal(ctx)
  if not goal then
    return fail(err)
  end
  local id_err = check_id(input, goal)
  if id_err then
    return fail(id_err)
  end
  local reason = State.trim(input.reason)
  if reason == "" then
    return fail("reason is required")
  end
  if #reason > MAX_REASON then
    return fail(string.format("reason is limited to %d characters", MAX_REASON))
  end
  local evidence = State.trim(input.evidence)
  if evidence == "" then
    return fail("evidence is required")
  end
  if #evidence > MAX_EVIDENCE then
    return fail(string.format("evidence is limited to %d characters", MAX_EVIDENCE))
  end
  local repeated = tonumber(input.repeated_turns)
  if not repeated or repeated ~= math.floor(repeated) or repeated < 3 then
    return fail("repeated_turns must be a whole number of at least 3")
  end
  local blocked, block_err = Runtime.block(session_id, reason, evidence, repeated)
  if not blocked then
    return fail(block_err)
  end
  return string.format("Goal %s is blocked.\n\nReason: %s\nEvidence: %s", blocked.id, reason, evidence)
end

local function goal_wait(input, ctx)
  local session_id, goal, err = active_goal(ctx)
  if not goal then
    return fail(err)
  end
  local id_err = check_id(input, goal)
  if id_err then
    return fail(id_err)
  end
  local reason = State.trim(input.reason)
  if reason == "" then
    return fail("reason is required")
  end
  if #reason > MAX_REASON then
    return fail(string.format("reason is limited to %d characters", MAX_REASON))
  end
  local delay = input.resume_after_ms
  if delay ~= nil then
    delay = tonumber(delay)
    if not delay or delay ~= math.floor(delay) or delay < 1 or delay > MAX_WAIT_MS then
      return fail("resume_after_ms must be a whole number from 1 to " .. MAX_WAIT_MS)
    end
    delay = math.max(MIN_WAIT_MS, delay)
  end
  local waiting, wait_err = Runtime.wait(session_id, reason, delay)
  if not waiting then
    return fail(wait_err)
  end
  local suffix
  if waiting.wait_deadline then
    local seconds = math.max(1, waiting.wait_deadline - State.now())
    suffix = string.format(" A wake is scheduled in %d seconds.", seconds)
  else
    suffix = " No deadline is set; a user message wakes the goal."
  end
  return string.format("Goal %s is waiting: %s.%s", waiting.id, reason, suffix)
end

function M.register()
  maki.api.register_tool({
    name = "goal_complete",
    description = "Mark the active goal complete with concrete completion evidence. Only call when the objective is actually met; an independent reviewer verifies the claim against the transcript.",
    schema = {
      type = "object",
      required = { "goal_id", "summary" },
      properties = {
        goal_id = { type = "string", description = "The id from the active goal contract." },
        summary = {
          type = "string",
          description = "Evidence that the objective is met: files, commands, tests, and results.",
        },
      },
    },
    audiences = { "main" },
    handler = goal_complete,
  })

  maki.api.register_tool({
    name = "goal_blocked",
    description = "Report that the active goal cannot continue without user or external action. Only call after the same blocker repeated for at least three goal turns.",
    schema = {
      type = "object",
      required = { "goal_id", "reason", "evidence", "repeated_turns" },
      properties = {
        goal_id = { type = "string", description = "The id from the active goal contract." },
        reason = { type = "string", description = "The concrete blocker and the action needed." },
        evidence = { type = "string", description = "What was attempted and how it failed." },
        repeated_turns = {
          type = "integer",
          minimum = 3,
          description = "How many consecutive goal turns hit the same blocker.",
        },
      },
    },
    audiences = { "main" },
    handler = goal_blocked,
  })

  maki.api.register_tool({
    name = "goal_wait",
    description = "Pause automatic goal work after arranging an external wake source. Call it alone, with the goal id and a reason.",
    schema = {
      type = "object",
      required = { "goal_id", "reason" },
      properties = {
        goal_id = { type = "string", description = "The id from the active goal contract." },
        reason = { type = "string", description = "What the goal is waiting for." },
        resume_after_ms = {
          type = "integer",
          minimum = 1,
          description = "Optional safety deadline in milliseconds. Values below 10000 are raised to 10000.",
        },
      },
    },
    audiences = { "main" },
    handler = goal_wait,
  })
end

return M
