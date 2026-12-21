-- Keep nvim-dap dependencies here. Public setters notify active adapters.
-- Reading structured fields and detecting Run to Cursor require DAP internals
-- covered by the compatibility tests against both pinned and current nvim-dap.
local Records = require("persistent-breakpoints.records")
local M = {}

function M.filename(buf)
	if not vim.api.nvim_buf_is_valid(buf) or vim.bo[buf].buftype ~= "" then
		return nil
	end
	-- Some language servers open URI buffers with an ordinary buftype.
	local name = vim.api.nvim_buf_get_name(buf)
	if Records.absolute(name) then
		return name
	end
end

function M.active()
	local dap = require("dap")
	return type(dap.sessions) ~= "function" or type(dap.clear_breakpoints) ~= "function" or next(dap.sessions()) ~= nil
end

-- Run to Cursor replaces every sign with one temporary breakpoint. DAP owns
-- the original list until its before-listener restores it on stop/termination.
-- During shutdown the session may disappear before the signs are restored.
function M.temporary()
	return require("dap").listeners.before.event_stopped["dap.run_to_cursor"] ~= nil
end

function M.listen(refresh, needs_restore)
	local after = require("dap").listeners.after
	-- Ordinary debugger stops need no buffer scan. A file may have opened
	-- while Run to Cursor suspended restoration, so catch up in that case.
	after.event_stopped.persistent_breakpoints = function()
		if needs_restore() then
			vim.schedule(refresh)
		end
	end
	for _, event in ipairs({ "event_terminated", "event_exited", "disconnect" }) do
		after[event].persistent_breakpoints = function()
			-- Let DAP finish restoring signs and updating its session list.
			vim.schedule(refresh)
		end
	end
end

function M.get(buf)
	return require("dap.breakpoints").get(buf)
end

---@param fields PBFields
function M.set(fields)
	require("dap").set_breakpoint(fields.condition, fields.hitCondition, fields.logMessage)
end

-- A successful setter and a failed sign_place() both return nil. Read only
-- the target buffer and reuse the verified result for persistence. A failed
-- replacement can remove the old sign before the new one is placed.
function M.edit(buf, fields)
	local line = vim.api.nvim_win_get_cursor(0)[1]
	local before = Records.at_line(M.get(buf)[buf], line)
	local ok
	if fields then
		ok = pcall(M.set, fields)
	else
		ok = pcall(require("dap").toggle_breakpoint)
	end
	local points = M.get(buf)[buf] or {}
	local after = Records.at_line(points, line)
	if fields then
		ok = ok and after ~= nil and Records.same_fields(after, fields)
	else
		ok = ok and (before == nil) ~= (after == nil)
	end
	return ok, points, not after and before or nil
end

function M.clear()
	require("dap").clear_breakpoints()
end

return M
