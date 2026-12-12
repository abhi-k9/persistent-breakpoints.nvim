local M = {}

---@class PBLoadFields
---@field condition? string
---@field hit_condition? string
---@field log_message? string

---@class PBSettings
---@field save_dir? string Directory shared by all project stores.
---@field directory? string Legacy spelling of save_dir.
---@field on_load_breakpoint? fun(fields: PBLoadFields, buf: integer, line: integer)

-- Plugin managers call this entry point with the user's options. Loading core
-- here lets callers require the module before they are ready to start persistence.
---@param opts? PBSettings
function M.setup(opts)
	require("persistent-breakpoints.core").setup(opts)
end

return M
