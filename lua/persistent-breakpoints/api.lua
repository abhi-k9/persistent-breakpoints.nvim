-- Ex commands and user keymaps share these public names. Keep prompts here so
-- callers that already have field values can use set_breakpoint directly.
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

-- Ex command arguments arrive as strings. Reject malformed input before
-- prompting or touching an unresolved entry.
local function saved_line(value)
	local line = tonumber(value)
	if line and line > 0 and line % 1 == 0 then
		return line
	end
	vim.notify("Expected a positive saved line number", vim.log.levels.WARN)
end

-- With a saved line, copy the unresolved entry's fields to the cursor location.
-- Without one, use the live breakpoint at the cursor as the prompt defaults.
function M.edit_breakpoint(source_line)
	if not core.can_edit() then
		return false
	end
	local current = core.current_breakpoint()
	if source_line then
		source_line = saved_line(source_line)
		if not source_line then
			return false
		end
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
	for _, field in ipairs({
		{ "condition", "Condition" },
		{ "hitCondition", "Hit count" },
		{ "logMessage", "Log message" },
	}) do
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
	line = saved_line(line)
	return line ~= nil and core.remove_unresolved(line)
end

function M.export_snapshot(path)
	-- Recovery files contain the snapshot's file map. The version and project
	-- root belong to the shared store's envelope and are omitted from an export.
	local data = core.snapshot()
	require("persistent-breakpoints.store").export(path, data)
	vim.notify("Exported breakpoints to " .. path)
end

-- These single-field prompts treat an empty answer as cancellation. All
-- replacements share the target validation and save path used by PBEdit.
function M.set_conditional_breakpoint()
	if not core.can_edit() then
		return false
	end
	local condition = vim.fn.input("[Condition] > ")
	if condition == "" then
		return false
	end
	return core.set_breakpoint({ condition = condition })
end

function M.set_log_point()
	if not core.can_edit() then
		return false
	end
	local message = vim.fn.input("[Message] > ")
	if message == "" then
		return false
	end
	return core.set_breakpoint({ logMessage = message })
end

return M
