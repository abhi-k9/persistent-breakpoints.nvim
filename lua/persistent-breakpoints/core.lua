-- Synchronize one project's saved breakpoints with nvim-dap. DAP owns live
-- signs and notifies adapters through its public set, toggle, and clear calls.
assert(vim.fn.has("nvim-0.12") == 1, "persistent-breakpoints.nvim requires Neovim 0.12 or newer")

local Store = require("persistent-breakpoints.store")
local M = {}

-- data maps each project file's path to its list, including unloaded files.
-- tracked[buf] is the last path captured for a participating buffer. dirty
-- stays set after a failed save so the next save can retry the same changes.
local store, data, tracked, dirty, directory
-- pending[buf][line] holds a saved record until restore or an explicit edit
-- resolves it. Repeated buffer events retry only the entries still here.
local pending = {}
local notices = {}
local applying = false
local settings = {}

local function warn(message)
	-- Buffer events can encounter the same conflict many times before a save succeeds.
	if notices[message] then
		return
	end
	notices[message] = true
	vim.notify("Breakpoint persistence: " .. message, vim.log.levels.WARN)
end

local function snapshot(buf)
	-- Only undocumented DAP module dependency: quickfix omits structured fields.
	return require("dap.breakpoints").get(buf)
end

local function active()
	local dap = require("dap")
	-- Fail closed if an incompatible/missing API cannot confirm session safety.
	return type(dap.sessions) ~= "function" or type(dap.clear_breakpoints) ~= "function" or next(dap.sessions()) ~= nil
end

local function filename(buf)
	-- A store key must outlive the buffer. Scratch, terminal and unnamed
	-- buffers have no ordinary file path to restore in a later session.
	if not vim.api.nvim_buf_is_valid(buf) or vim.bo[buf].buftype ~= "" then
		return nil
	end
	local name = vim.api.nvim_buf_get_name(buf)
	return name ~= "" and name or nil
end

local function by_line(points)
	local result = {}
	for _, bp in ipairs(points) do
		result[bp.line] = bp
	end
	return result
end

local function capture()
	-- DAP signs follow text edits. Read their current positions, updating only
	-- participating buffers so unloaded files retain their last saved entries.
	local all = snapshot()
	for buf, old in pairs(tracked) do
		local name = filename(buf)
		if name and vim.api.nvim_buf_is_loaded(buf) then
			local points = all[buf] or {}
			-- DAP only reports placed signs. Carry unresolved lines into the snapshot
			-- until restore succeeds or a live breakpoint takes over that line.
			if pending[buf] and next(pending[buf]) then
				local live = by_line(points)
				for line, bp in pairs(pending[buf]) do
					if not live[line] then
						points[#points + 1] = bp
					elseif not applying then
						pending[buf][line] = nil
					end
				end
			end
			points = Store.validate({ [name] = points })[name]
			if name ~= old then
				data[old], tracked[buf], dirty = nil, name, true
			end
			if not vim.deep_equal(points, data[name] or {}) then
				data[name], dirty = points, true
			end
		end
	end
end

function M.save()
	if not store or applying then
		return true
	end
	capture()
	if not dirty then
		return true
	end
	local ok, err = store.save(data)
	-- A false result reports a persistence failure. The DAP edit is already
	-- live, and data still holds the snapshot for a retry or recovery export.
	if ok then
		dirty, notices = false, {}
	else
		warn(err .. "; changes remain in memory")
	end
	return ok
end

local function place(buf, bp)
	-- The public setter targets the cursor in the current buffer. apply_buffer
	-- supplies that context and restores the user's cursor after the batch.
	vim.api.nvim_win_set_cursor(0, { bp.line, 0 })
	require("dap").set_breakpoint(bp.condition, bp.hitCondition, bp.logMessage)
	if settings.on_load_breakpoint then
		-- The user hook takes the original snake_case field names. A hook error
		-- is reported separately because DAP has already placed the breakpoint.
		local ok, err = pcall(settings.on_load_breakpoint,
			{ condition = bp.condition, hit_condition = bp.hitCondition, log_message = bp.logMessage }, buf, bp.line)
		if not ok then
			warn("on_load_breakpoint failed: " .. tostring(err))
		end
	end
end

local function apply_buffer(buf)
	local name = filename(buf)
	if not name or not vim.api.nvim_buf_is_loaded(buf) then
		return
	end
	if not tracked[buf] then
		-- Seed pending once per buffer. Reseeding on BufWinEnter could restore
		-- a live breakpoint removed since the last capture.
		if not data[name] then
			return
		end
		tracked[buf], pending[buf] = name, by_line(data[name])
	end
	local remaining = pending[buf]
	if not remaining or not next(remaining) then
		return
	end
	local live = by_line(snapshot(buf)[buf] or {})
	local length = vim.api.nvim_buf_line_count(buf)
	vim.api.nvim_buf_call(buf, function()
		local window = vim.api.nvim_get_current_win()
		local cursor = vim.api.nvim_win_get_cursor(window)
		local lines = vim.tbl_keys(remaining)
		table.sort(lines)
		for _, line in ipairs(lines) do
			local bp = remaining[line]
			local existing = live[line]
			-- A live point wins a collision. Leave an out-of-range or failed
			-- placement in remaining so a later refresh can try that line again.
			if existing then
				if existing.condition ~= bp.condition or existing.hitCondition ~= bp.hitCondition
					or existing.logMessage ~= bp.logMessage then
					warn(("keeping live breakpoint fields at %s:%d"):format(name, line))
				end
				remaining[line] = nil
			elseif line > length then
				warn(("saved line exceeds file length: %s:%d"):format(name, line))
			else
				local ok, err = pcall(place, buf, bp)
				if ok then
					remaining[line] = nil
				else
					warn(("restore failed at %s:%d: %s"):format(name, line, tostring(err)))
				end
			end
		end
		vim.api.nvim_win_set_cursor(window, cursor)
	end)
end

local function apply(buf)
	-- Entering another buffer to place a sign can trigger our own autocommands.
	-- A nested refresh or save would see a partially restored project.
	applying = true
	local ok, err = pcall(function()
		if buf then
			apply_buffer(buf)
		else
			for _, loaded_buf in ipairs(vim.api.nvim_list_bufs()) do
				apply_buffer(loaded_buf)
			end
		end
	end)
	applying = false
	if not ok then
		warn("restore failed: " .. tostring(err))
	end
end

local function refresh(buf)
	if applying then
		return true
	end
	local cwd = vim.fn.getcwd()
	if store and store.root == Store.identity(cwd) then
		-- The same project can restore directly from memory, even when a
		-- conflict has prevented the latest edits from reaching disk.
		apply(buf)
		return true
	end
	if store and active() then
		-- Switching clears DAP's breakpoints. Keep the current project as the
		-- owner while an adapter may still be using those breakpoints.
		warn("project switch deferred while debugging; breakpoints still belong to " .. store.root)
		return false
	end
	if store and not M.save() then
		return false
	end
	-- Read the destination before clearing DAP. If the new store is unreadable,
	-- the current project can keep its signs and ownership.
	local candidate = Store.new(directory, cwd)
	local loaded, err = candidate.load()
	if not loaded then
		warn(err .. "; store left untouched")
		if store then
			return false
		end
		-- On first setup DAP can still operate with an empty snapshot.
		-- The failed load keeps this store from overwriting unreadable bytes.
		loaded = {}
	end
	if store then
		require("dap").clear_breakpoints()
	end
	store, data, tracked, pending, dirty = candidate, loaded, {}, {}, false
	apply()
	return true
end

function M.refresh()
	if not store then
		M.setup()
		return true
	end
	return refresh()
end

function M.changed()
	M.setup()
	local buf = vim.api.nvim_get_current_buf()
	local name = filename(buf)
	if not name then
		return false
	end
	-- A mapped edit or an explicit call from a DAP integration opts this
	-- buffer into capture, even if its last breakpoint has just been removed.
	tracked[buf] = tracked[buf] or name
	return M.save()
end

function M.toggle()
	M.setup()
	require("dap").toggle_breakpoint()
	return M.changed()
end

function M.clear()
	M.setup()
	-- Commit the empty map first so a rejected clear leaves live signs intact.
	local ok, err = store.save({})
	if not ok then
		warn(err .. "; clear cancelled")
		return false
	end
	require("dap").clear_breakpoints()
	data, tracked, pending, dirty, notices = {}, {}, {}, false, {}
	return true
end

-- Explicit reload preserves pending changes; it never silently discards a conflict.
function M.reload()
	if not store then
		return M.setup()
	end
	if active() or not M.save() then
		return false
	end
	local loaded, err = store.load()
	if not loaded then
		warn(err)
		return false
	end
	require("dap").clear_breakpoints()
	data, tracked, pending, dirty = loaded, {}, {}, false
	apply()
	return true
end

function M.store_all(clear)
	if clear == true then
		return M.clear()
	end
	M.setup()
	-- This explicit save also adopts buffers changed directly through DAP.
	for buf in pairs(snapshot()) do
		local name = filename(buf)
		if name then
			tracked[buf] = tracked[buf] or name
		end
	end
	return M.save()
end

function M.snapshot()
	M.setup()
	capture()
	-- Callers can edit their copy of the project map without changing the
	-- snapshot used by the next save.
	return vim.deepcopy(data), store.path
end

-- Return independent values so inspecting conflicts cannot advance the save baseline.
function M.disk_snapshot()
	M.setup()
	local disk, err = store.peek()
	return disk, err
end

function M.unresolved(buf, line)
	return pending[buf] and pending[buf][line]
end

function M.remove_unresolved(line)
	M.setup()
	local buf = vim.api.nvim_get_current_buf()
	if not M.unresolved(buf, line) then
		warn("no unresolved breakpoint at line " .. line)
		return false
	end
	pending[buf][line] = nil
	return M.changed()
end

function M.current_breakpoint()
	M.setup()
	local buf = vim.api.nvim_get_current_buf()
	return by_line(snapshot(buf)[buf] or {})[vim.api.nvim_win_get_cursor(0)[1]]
end

function M.set_breakpoint(fields, source_line)
	vim.validate("fields", fields, "table")
	M.setup()
	local buf = vim.api.nvim_get_current_buf()
	if not filename(buf) or (source_line and not M.unresolved(buf, source_line)) then
		return false
	end
	require("dap").set_breakpoint(fields.condition, fields.hitCondition, fields.logMessage)
	if source_line then
		-- Moving an unresolved entry consumes the old line only after DAP has
		-- accepted the setter call at the cursor.
		pending[buf][source_line] = nil
	end
	return M.changed()
end

function M.setup(opts)
	if store then
		return
	end
	settings = opts or {}
	local configured = settings.save_dir or settings.directory or vim.fn.stdpath("data") .. "/nvim_checkpoints"
	-- Resolve the storage directory once. Later cwd changes select a project
	-- within that directory even when the user supplied a relative save_dir.
	directory = vim.fs.normalize(vim.fn.fnamemodify(configured, ":p"), { expand_env = false })
	refresh()
	local group = vim.api.nvim_create_augroup("persistent_breakpoints", { clear = true })
	vim.api.nvim_create_autocmd({ "BufReadPost", "BufWinEnter", "SessionLoadPost", "DirChanged" }, {
		group = group,
		callback = function(ev)
			if ev.event == "BufReadPost" or ev.event == "BufWinEnter" then
				-- In the same project a buffer event only needs to reconcile ev.buf.
				refresh(ev.buf)
			else
				refresh()
			end
		end,
	})
	vim.api.nvim_create_autocmd({ "BufWritePost", "BufUnload", "VimLeavePre" }, {
		group = group,
		callback = function(ev)
			M.save()
			if ev.event == "BufUnload" then
				-- Capture while signs are still available, then release the buffer
				-- number. Its file remains in data for the next load.
				tracked[ev.buf], pending[ev.buf] = nil, nil
			end
		end,
	})
	for _, event in ipairs({ "event_terminated", "event_exited", "disconnect" }) do
		require("dap").listeners.after[event].persistent_breakpoints = function()
			-- Recheck a deferred cwd switch after DAP's event handler returns.
			vim.schedule(M.refresh)
		end
	end
end

return M
