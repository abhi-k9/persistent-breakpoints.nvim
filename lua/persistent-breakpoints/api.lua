-- Public compatibility surface. Persistence and DAP lifetime live in core.
local core = require("persistent-breakpoints.core")
local views = require("persistent-breakpoints.views")
local M = {
	list_breakpoints = views.list,
	diff_breakpoints = views.diff,
	set_breakpoint = core.set_breakpoint,
	toggle_breakpoint = core.toggle,
	breakpoints_changed_in_current_buffer = core.changed,
	clear_all_breakpoints = core.clear,
	load_breakpoints = core.refresh,
	reload_breakpoints = core.reload,
	snapshot = core.snapshot,
	store_breakpoints = core.store_all,
}
function M.edit_breakpoint(source_line)
	local current = core.current_breakpoint()
	if source_line then
		source_line = assert(tonumber(source_line), "expected a saved line number")
		current = core.unresolved(vim.api.nvim_get_current_buf(), source_line)
		if not current then
			vim.notify("No unresolved breakpoint at line " .. source_line, vim.log.levels.WARN)
			return false
		end
	end
	current = current or {}
	-- Stage all three answers before changing DAP so Escape cancels the whole edit.
	local fields = {}
	local cancel = string.char(27)
	for _, field in ipairs({ { "condition", "Condition" }, { "hitCondition", "Hit count" }, { "logMessage", "Log message" } }) do
		local key, label = unpack(field)
		local value = vim.fn.input({ prompt = label .. ": ", default = current[key] or "", cancelreturn = cancel })
		if value == cancel then
			return false
		end
		fields[key] = value ~= "" and value or nil
	end
	return core.set_breakpoint(fields, source_line)
end

function M.remove_unresolved(line)
	line = assert(tonumber(line), "expected a saved line number")
	return core.remove_unresolved(line)
end

function M.export_snapshot(path)
	local data = core.snapshot()
	require("persistent-breakpoints.store").export(path, data)
	vim.notify("Exported breakpoints to " .. path)
end
function M.set_conditional_breakpoint()
	local condition = vim.fn.input("[Condition] > ")
	if condition == "" then
		return
	end
	require("dap").set_breakpoint(condition)
	return core.changed()
end
function M.set_log_point()
	local message = vim.fn.input("[Message] > ")
	if message == "" then
		return
	end
	require("dap").set_breakpoint(nil, nil, message)
	return core.changed()
end
return M
