-- Reconcile saved lines once per buffer. A later buffer event retries only
-- entries that could not be placed, so removing a live sign stays effective.
local Debugger = require("persistent-breakpoints.debugger")
local Tracking = require("persistent-breakpoints.tracking")
local M = {}

local function place(buf, bp, hook, warn)
	-- The setter targets the current cursor. A hook can switch buffers or
	-- windows, so establish the target afresh for every breakpoint.
	vim.api.nvim_buf_call(buf, function()
		local window = vim.api.nvim_get_current_win()
		local cursor = vim.api.nvim_win_get_cursor(window)
		vim.api.nvim_win_set_cursor(window, { bp.line, 0 })
		local placed, reason = pcall(Debugger.set, bp)
		if placed and hook then
			-- Keep the snake_case callback contract. A hook failure must never
			-- turn a successful placement into a second attempt.
			local fields = { condition = bp.condition, hit_condition = bp.hitCondition, log_message = bp.logMessage }
			local ok, err = pcall(hook, fields, buf, bp.line)
			if not ok then
				warn("on_load_breakpoint failed: " .. tostring(err))
			end
		end
		if vim.api.nvim_win_is_valid(window) and vim.api.nvim_win_get_buf(window) == buf then
			cursor[1] = math.min(cursor[1], vim.api.nvim_buf_line_count(buf))
			vim.api.nvim_win_set_cursor(window, cursor)
		end
		if not placed then
			error(reason, 0)
		end
	end)
end

---@param project PBProject
local function apply_buffer(project, buf, hook, warn)
	local name = Debugger.filename(buf)
	if not name or not vim.api.nvim_buf_is_loaded(buf) then
		return
	end
	if not project.tracked[buf] then
		local saved = project.data[name]
		if not saved or #saved == 0 then
			return
		end
		Tracking.track(project, buf, name, Debugger.by_line(saved))
	end
	-- Until capture confirms a rename, the queue belongs to the old path.
	local entry = project.tracked[buf]
	local remaining = entry.pending
	if entry.path ~= name or not next(remaining) then
		return
	end

	local live = Debugger.by_line(Debugger.get(buf)[buf] or {})
	local lines = vim.tbl_keys(remaining)
	table.sort(lines)
	for _, line in ipairs(lines) do
		-- A hook may also close or rename the target. Leave its remaining
		-- records available for a later refresh.
		if not vim.api.nvim_buf_is_loaded(buf) or Debugger.filename(buf) ~= name then
			break
		end
		local bp = remaining[line]
		if live[line] then
			if not Debugger.same_fields(live[line], bp) then
				warn(("keeping live breakpoint fields at %s:%d"):format(name, line))
			end
			remaining[line] = nil
		elseif line > vim.api.nvim_buf_line_count(buf) then
			warn(("saved line exceeds file length: %s:%d"):format(name, line))
		else
			local ok, err = pcall(place, buf, bp, hook, warn)
			if ok then
				remaining[line] = nil
			else
				warn(("restore failed at %s:%d: %s"):format(name, line, tostring(err)))
			end
		end
	end
end

---@param project PBProject
---@param buf? integer
function M.apply(project, buf, hook, warn)
	-- Buffer events and callback code can call the plugin again. Avoid a save
	-- or a second restore while the first one has only placed some signs.
	project.applying = true
	for _, target in ipairs(buf and { buf } or vim.api.nvim_list_bufs()) do
		local ok, err = pcall(apply_buffer, project, target, hook, warn)
		if not ok then
			warn("restore failed: " .. tostring(err))
		end
	end
	project.applying = false
end

return M
