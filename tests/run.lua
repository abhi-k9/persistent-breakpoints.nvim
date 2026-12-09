-- Run from the repository root. Plenary starts a headless Neovim for each
-- spec file, so both this runner and its children need the same runtimepath.
dofile("tests/minimal_init.lua")
require("plenary.test_harness").test_directory(
	"tests",
	{ minimal_init = "tests/minimal_init.lua", sequential = true, timeout = 10000 }
)
