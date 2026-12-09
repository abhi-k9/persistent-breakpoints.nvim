local M = {}

-- Plugin managers call this entry point with the user's options. Loading core
-- here lets callers require the module before they are ready to start persistence.
function M.setup(opts)
	require("persistent-breakpoints.core").setup(opts)
end

return M
