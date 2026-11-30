
command! PBToggleBreakpoint lua require('persistent-breakpoints.api').toggle_breakpoint()
command! PBSetConditionalBreakpoint lua require('persistent-breakpoints.api').set_conditional_breakpoint()
command! PBSetLogPoint lua require('persistent-breakpoints.api').set_log_point()
command! PBClearAllBreakpoints lua require('persistent-breakpoints.api').clear_all_breakpoints()

command! PBReload lua require('persistent-breakpoints.api').reload_breakpoints(); vim.notify_once("Command PBReload will be removed in the future since we don't recommand using it directively. But you still can use it by lua module if you really like it.","WARN")
command! PBStore lua require('persistent-breakpoints.api').store_breakpoints(false) vim.notify_once("Command PBStore will be removed in the future since we don't recommand using it directively. But you still can use it by lua module if you really like it.","WARN")
command! PBLoad lua require('persistent-breakpoints.api').load_breakpoints() vim.notify_once("Command PBLoad will be removed in the future since we don't recommand using it directively. But you still can use it by lua module if you really like it.","WARN")

command! -nargs=1 -complete=file PBExport call v:lua.require'persistent-breakpoints.api'.export_snapshot(<f-args>)

command! PBList lua require('persistent-breakpoints.api').list_breakpoints()
command! PBDiff lua require('persistent-breakpoints.api').diff_breakpoints()
command! -nargs=? PBEdit call v:lua.require'persistent-breakpoints.api'.edit_breakpoint(<f-args>)
command! -nargs=1 PBRemoveUnresolved call v:lua.require'persistent-breakpoints.api'.remove_unresolved(<f-args>)
