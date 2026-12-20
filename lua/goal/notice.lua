-- Command feedback as a toast, not a status-bar flash: a flash is gone
-- before a multi-word message can be read. The bundled maki.toast helper
-- caps at 5 lines and 48 columns, which cuts off /goal status and
-- /goal help, so this wraps the message to the terminal width instead.

local M = {}

local ZINDEX = 200
local MIN_WIDTH = 20
local DEFAULT_TITLE = "goal"
local MIN_SECS = 6
local MAX_SECS = 30

local function display_width(text)
  if maki.ui.display_width then
    return maki.ui.display_width(text)
  end
  return #text
end

local function terminal_size()
  if maki.ui.terminal_size then
    local ok, size = pcall(maki.ui.terminal_size)
    if ok and type(size) == "table" and type(size.cols) == "number" and type(size.rows) == "number" then
      return size.cols, size.rows
    end
  end
  return 80, 24
end

local function wrap_line(line, width)
  if line == "" then
    return { "" }
  end
  local wrapped = {}
  local rest = line
  while rest ~= "" do
    local part = maki.ui.truncate_text(rest, width)
    if part.head == "" then
      wrapped[#wrapped + 1] = rest
      break
    end
    wrapped[#wrapped + 1] = part.head
    rest = part.tail
  end
  return wrapped
end

function M.show(message, opts)
  opts = opts or {}
  local cols, rows = terminal_size()
  local max_width = math.max(MIN_WIDTH, cols - 4)
  local inner_width = max_width - 2

  local lines = {}
  local width = MIN_WIDTH
  local text = tostring(message or ""):gsub("\r\n", "\n")
  for raw in (text .. "\n"):gmatch("(.-)\n") do
    for _, line in ipairs(wrap_line(raw, inner_width)) do
      lines[#lines + 1] = line
      width = math.max(width, display_width(line) + 2)
    end
  end
  if #lines == 0 then
    return
  end
  local max_lines = math.max(1, rows - 4)
  if #lines > max_lines then
    for i = #lines, max_lines + 1, -1 do
      lines[i] = nil
    end
    lines[max_lines] = "..."
  end
  width = math.min(width, max_width)

  local spans = {}
  for i, line in ipairs(lines) do
    spans[i] = { { line, "item" } }
  end
  local buf = maki.ui.buf({ scratch = true })
  buf:set_lines(spans)
  local win = maki.ui.open_win(buf, {
    title = opts.title or DEFAULT_TITLE,
    anchor = "NE",
    stack = true,
    col = 0,
    width = width,
    height = #lines + 2,
    zindex = ZINDEX,
    focus = false,
  })
  local timeout_secs = opts.timeout_secs or math.max(MIN_SECS, math.min(MAX_SECS, 5 + #lines))
  maki.defer_fn(function()
    win:close()
  end, math.floor(timeout_secs * 1000))
end

return M
