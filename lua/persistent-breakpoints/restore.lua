-- Reconcile saved lines once per buffer. A later buffer event retries only
-- entries that could not be placed, so removing a live sign stays effective.
local Debugger = require("persistent-breakpoints.debugger")
local Tracking = require("persistent-breakpoints.tracking")
local Records = require("persistent-breakpoints.records")
local M = {}

local function at_line(buf, line, fn)
	-- The setter targets the current cursor. A hook can switch buffers or
	-- windows, so establish the target afresh for every breakpoint.
	vim.api.nvim_buf_call(buf, function()
		local window = vim.api.nvim_get_current_win()
		local cursor = vim.api.nvim_win_get_cursor(window)
		vim.api.nvim_win_set_cursor(window, { line, 0 })
		local placed, reason = pcall(fn)
		if vim.api.nvim_win_is_valid(window) and vim.api.nvim_win_get_buf(window) == buf then
			cursor[1] = math.min(cursor[1], vim.api.nvim_buf_line_count(buf))
			vim.api.nvim_win_set_cursor(window, cursor)
		end
		if not placed then
			error(reason, 0)
		end
	end)
end

local function call_hook(hook, bp, buf, warn)
	-- Keep the snake_case contract. A hook failure cannot undo placement.
	local fields = { condition = bp.condition, hit_condition = bp.hitCondition, log_message = bp.logMessage }
	-- A callback error can contain the entire argument, including conditions.
	local ok = pcall(hook, fields, buf, bp.line)
	if not ok then
		warn(("on_load_breakpoint failed for buffer %d on line %d"):format(buf, bp.line))
	end
end

local function place(buf, bp, hook, warn)
	at_line(buf, bp.line, function()
		Debugger.set(bp)
		if hook then
			-- A hook can change or remove the sign. Confirm placement first
			-- so a failed setter cannot fire a successful load callback.
			local placed = Records.at_line(Debugger.get(buf)[buf], bp.line)
			assert(placed and Records.same_fields(placed, bp), "DAP placement failed")
			call_hook(hook, bp, buf, warn)
		end
	end)
end

-- Restoration by filename is inappropriate for rollback. A clear also
-- covers raw signs in buffers outside the persistence model, and a rejected
-- operation must not promote pending lines that happen to fit now.
function M.replay(signs)
	for buf, points in pairs(signs) do
		if vim.api.nvim_buf_is_loaded(buf) then
			for _, bp in ipairs(points) do
				place(buf, bp)
			end
		end
	end
end

---@param project PBProject
local function apply_buffer(project, buf, hook, warn, staged)
	local name = Debugger.filename(buf)
	if not name then
		return
	end
	if not project.tracked[buf] then
		local saved = project.data[name]
		if not saved or #saved == 0 then
			return
		end
		Tracking.track(project, buf, name, Records.by_line(saved))
	end
	-- Until capture confirms a rename, the queue belongs to the old path.
	local entry = project.tracked[buf]
	local remaining = entry.pending
	if entry.path ~= name or not next(remaining) then
		return
	end

	-- Staging starts with a cleared debugger and verifies the complete
	-- destination once. Ordinary restores must respect existing live signs.
	local live = staged and {} or Records.by_line(Debugger.get(buf)[buf] or {})
	local lines = vim.tbl_keys(remaining)
	table.sort(lines)
	local ran_hook, failed = false, false
	local verify = {}
	local function rejected(line)
		failed = true
		warn(("restore failed in buffer %d on line %d. Review :PBList"):format(buf, line))
	end
	for index, line in ipairs(lines) do
		-- A hook may also close or rename the target. Leave its remaining
		-- records available for a later refresh.
		if not vim.api.nvim_buf_is_loaded(buf) or Debugger.filename(buf) ~= name then
			break
		end
		local bp = remaining[line]
		if live[line] then
			if not Records.same_fields(live[line], bp) then
				warn(("keeping live breakpoint fields in buffer %d on line %d"):format(buf, line))
			end
			remaining[line] = nil
		elseif line > vim.api.nvim_buf_line_count(buf) then
			warn(("saved line %d exceeds length of buffer %d. Review :PBList"):format(line, buf))
		else
			local ok = pcall(place, buf, bp, hook, warn)
			if not ok then
				rejected(line)
			elseif staged or hook then
				remaining[line] = nil
				if staged then
					staged.signs[buf] = staged.signs[buf] or {}
					table.insert(staged.signs[buf], bp)
					if staged.callbacks then
						table.insert(staged.callbacks, { buf = buf, bp = bp })
					end
				end
				if hook then
					ran_hook = true
					-- A hook may have changed later lines through DAP itself.
					if index < #lines and vim.api.nvim_buf_is_loaded(buf) then
						live = Records.by_line(Debugger.get(buf)[buf] or {})
					end
				end
			else
				verify[#verify + 1] = line
			end
		end
	end
	-- nvim-dap can return normally after sign_place() failed. Only retire a
	-- queued record once its sign exists, or a later save would erase it.
	if #verify > 0 then
		local placed = Records.by_line(Debugger.get(buf)[buf] or {})
		for _, line in ipairs(verify) do
			if placed[line] and Records.same_fields(placed[line], remaining[line]) then
				remaining[line] = nil
			else
				rejected(line)
			end
		end
	end
	return ran_hook, failed
end

---@param project PBProject
---@param buf? integer
function M.apply(project, buf, hook, warn, staged)
	-- Buffer events and callback code can call the plugin again. Avoid a save
	-- or a second restore while the first one has only placed some signs.
	project.applying = true
	---@type integer[]?
	local targets = buf and { buf } or vim.api.nvim_list_bufs()
	local visited, complete = {}, true
	while targets do
		local rescan = false
		for _, target in ipairs(targets) do
			if not visited[target] and vim.api.nvim_buf_is_loaded(target) then
				visited[target] = true
				local ok, ran_hook, failed = pcall(apply_buffer, project, target, hook, warn, staged)
				if not ok or failed then
					complete = false
				end
				if not ok then
					warn(("restore failed in buffer %d. Review :PBList"):format(target))
				elseif ran_hook then
					rescan = true
				end
			end
		end
		-- Nested reads can miss BufReadPost. Visit newly loaded buffers once,
		-- and only when a user callback actually ran.
		targets = rescan and vim.api.nvim_list_bufs() or nil
	end
	project.applying = false
	return complete
end

-- A staged switch cannot run user code while it holds the project lock.
-- Only committed placements get callbacks, with the usual cursor context.
function M.finish(project, staged, hook, warn)
	if not hook or not staged or #staged == 0 then
		return
	end
	project.applying = true
	for _, item in ipairs(staged) do
		local buf, bp = item.buf, item.bp
		local entry = project.tracked[buf]
		if
			entry
			and entry.path == Debugger.filename(buf)
			and vim.api.nvim_buf_is_loaded(buf)
			and bp.line <= vim.api.nvim_buf_line_count(buf)
		then
			local ok = pcall(at_line, buf, bp.line, function()
				call_hook(hook, bp, buf, warn)
			end)
			if not ok then
				warn("Cannot revisit a restored line for on_load_breakpoint")
			end
		end
	end
	project.applying = false
	-- Hooks can open another saved file while events are suspended.
	M.apply(project, nil, hook, warn)
end

return M
