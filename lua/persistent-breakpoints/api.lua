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

-- Stage every answer before replacing a sign. The initial capture validates
-- the first prompt. Rechecking each answer also guards the next prompt.
local function prompt(questions, editing, source_line)
	local current, unchanged = core.edit_target(source_line)
	if not current or not unchanged then
		return false
	end
	local fields, cancel = {}, string.char(27)
	for _, question in ipairs(questions) do
		local key, label = unpack(question)
		local ok, value = pcall(vim.fn.input, {
			prompt = label .. ": ",
			default = editing and current[key] or "",
			cancelreturn = cancel,
		})
		if not ok then
			-- Ctrl-C can interrupt input() instead of returning cancelreturn.
			if not tostring(value):match("Interrupt") then
				error(value, 0)
			end
			return false
		end
		if value == nil or value == cancel or not unchanged() then
			return false
		end
		fields[key] = value ~= "" and value or nil
	end
	-- Only PBEdit can deliberately clear all fields to make a plain sign.
	if not editing and not next(fields) then
		return false
	end
	return core.set_breakpoint(fields, source_line)
end

function M.edit_breakpoint(source_line)
	if source_line then
		source_line = saved_line(source_line)
		if not source_line then
			return false
		end
	end
	return prompt({
		{ "condition", "Condition" },
		{ "hitCondition", "Hit count" },
		{ "logMessage", "Log message" },
	}, true, source_line)
end

-- Keymaps can offer a hit count without implementing their own input loop.
-- The Ex command and existing no-argument callers still ask one question.
function M.set_conditional_breakpoint(with_hit_count)
	if with_hit_count == true then
		return prompt({
			{ "condition", "Condition (empty = none)" },
			{ "hitCondition", "Hit count, e.g. 5 or >= 5 (empty = none)" },
		})
	end
	return prompt({ { "condition", "Condition" } })
end

function M.set_log_point()
	return prompt({ { "logMessage", "Log message ({expr} for variables)" } })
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

return M
