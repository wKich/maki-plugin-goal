local Runtime = require("goal.runtime")

require("goal.commands").register()
require("goal.tools").register()

maki.api.register_prompt_hint({
  slot = "after_instructions",
  content = function(ctx)
    if not ctx or not ctx.session_id then
      return ""
    end
    return Runtime.contract(ctx.session_id)
  end,
})

maki.api.create_autocmd({
  "TurnStart",
  "ToolStart",
  "TurnEnd",
  "TurnError",
  "CompactionDone",
  "SessionFocusChanged",
  "SessionEnd",
  "SessionReset",
}, {
  callback = function(ev)
    Runtime.on_event(ev)
  end,
})
