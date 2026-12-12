-- Keep nvim-dap dependencies here. Public setters notify active adapters.
-- Reading structured fields and detecting Run to Cursor require DAP internals
-- covered by the compatibility tests against both pinned and current nvim-dap.
local Store = require("persistent-breakpoints.store")
local M = {}

function M.filename(buf)
	if not vim.api.nvim_buf_is_valid(buf) or vim.bo[buf].buftype ~= "" then
		return nil
	end
	-- Some language servers open URI buffers with an ordinary buftype.
	local name = vim.api.nvim_buf_get_name(buf)
	if Store.absolute(name) then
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

function M.by_line(points)
	local result = {}
	for _, bp in ipairs(points) do
		result[bp.line] = bp
	end
	return result
end

function M.same_fields(a, b)
	return a.condition == b.condition and a.hitCondition == b.hitCondition and a.logMessage == b.logMessage
end

-- A join can move several signs to one line. Coalesce equivalent signs. If
-- their fields disagree, retain this file's last recoverable snapshot until
-- the user resolves the line. Other files can still be captured and saved.
function M.capture(name, points, pending)
	local live = {}
	local merged = {}
	for _, bp in ipairs(points) do
		local previous = live[bp.line]
		if not previous then
			live[bp.line] = bp
			table.insert(merged, bp)
		elseif not M.same_fields(previous, bp) then
			error(("conflicting signs at %s:%d. Use :PBEdit on the joined line"):format(name, bp.line), 0)
		end
	end
	for line, bp in pairs(pending) do
		if not live[line] then
			table.insert(merged, bp)
		end
	end
	-- Only consume unresolved entries after the complete file validates.
	local validated = Store.validate({ [name] = merged })[name]
	for line in pairs(live) do
		pending[line] = nil
	end
	return validated
end

---@param fields PBFields
function M.set(fields)
	require("dap").set_breakpoint(fields.condition, fields.hitCondition, fields.logMessage)
end

function M.toggle()
	require("dap").toggle_breakpoint()
end

function M.clear()
	require("dap").clear_breakpoints()
end

return M
