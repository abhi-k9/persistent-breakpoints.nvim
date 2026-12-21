-- Build quickfix entries from project snapshots so closed files can appear
-- alongside live breakpoints. Their filenames and line numbers are jump targets.
local core = require("persistent-breakpoints.core")
local Records = require("persistent-breakpoints.records")
local M = {}

local function sorted_paths(data)
	local paths = vim.tbl_keys(data)
	table.sort(paths)
	return paths
end

local function describe(bp)
	-- JSON quoting keeps a condition or log message with newlines on one row.
	local parts = {}
	for _, key in ipairs(Records.fields) do
		if bp[key] ~= nil then
			parts[#parts + 1] = key .. "=" .. vim.json.encode(bp[key])
		end
	end
	return #parts > 0 and table.concat(parts, "  ") or "breakpoint"
end

local function show(title, items, empty)
	vim.fn.setqflist({}, " ", { title = title, items = items })
	if #items > 0 then
		vim.cmd.copen()
	else
		vim.notify(empty)
	end
end

local function show_snapshot(data, title, active)
	-- Only loaded buffers have a restore queue. Looking them up by path lets
	-- us label closed files without loading them as a side effect.
	local loaded = {}
	if active then
		for _, buf in ipairs(vim.api.nvim_list_bufs()) do
			if vim.api.nvim_buf_is_loaded(buf) then
				loaded[vim.api.nvim_buf_get_name(buf)] = buf
			end
		end
	end
	local items = {}
	for _, path in ipairs(sorted_paths(data)) do
		local buf = loaded[path]
		for _, bp in ipairs(data[path]) do
			local status = ""
			if not active then
				status = "[inactive] "
			elseif not buf then
				status = "[unloaded] "
			elseif core.unresolved(buf, bp.line) then
				status = "[unresolved] "
			end
			items[#items + 1] = { filename = path, lnum = bp.line, text = status .. describe(bp) }
		end
	end
	show(title, items, active and "No project breakpoints" or "No breakpoints in this profile")
end

function M.list()
	show_snapshot(core.snapshot(), "Project breakpoints", true)
end

function M.inspect(name)
	local data, err = core.profile_snapshot(name)
	if not data then
		vim.notify(err, vim.log.levels.WARN)
		return
	end
	local index = assert(core.profile_index())
	show_snapshot(data, "Breakpoint profile · " .. name, name == index.names[index.active])
end

local function difference(items, path, before, after)
	local left = before and describe(before) or "(absent)"
	local right = after and describe(after) or "(absent)"
	items[#items + 1] = {
		filename = path,
		lnum = (before or after).line,
		text = "disk: " .. left .. " | memory: " .. right,
	}
end

function M.diff()
	local disk, err = core.disk_snapshot()
	if not disk then
		vim.notify("Cannot compare saved breakpoints: " .. err, vim.log.levels.ERROR)
		return false
	end
	local memory = core.snapshot()
	-- Both snapshots have one sorted list per file. Walk them in parallel
	-- without allocating a second index or sorting all the lines again.
	local items = {}
	for _, path in ipairs(sorted_paths(vim.tbl_extend("force", disk, memory))) do
		local saved, current = disk[path] or {}, memory[path] or {}
		local i, j = 1, 1
		while saved[i] or current[j] do
			local before, after = saved[i], current[j]
			if not after or (before and before.line < after.line) then
				difference(items, path, before, nil)
				i = i + 1
			elseif not before or after.line < before.line then
				difference(items, path, nil, after)
				j = j + 1
			else
				if not Records.same_fields(before, after) then
					difference(items, path, before, after)
				end
				i, j = i + 1, j + 1
			end
		end
	end
	show("Breakpoint differences (disk vs memory)", items, "Disk and memory breakpoints match")
	return true
end

return M
