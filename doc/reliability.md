# Reliable breakpoint persistence

For installation, a first breakpoint, and an example key mapping, see the
[quick start](../README.md). For the command and Lua API reference inside
Neovim, run `:help persistent-breakpoints`.

## Audit decision and fork assessment

The original audit evaluated the upstream persistent-breakpoints revision
`d1656221836207787b8a7969cc2dc72668c4742a`, also the main head returned by GitHub
during this audit. Upstream was unarchived; its latest commit (2025-03-22)
addresses session loading. No open PRs were returned. Open issues included #28
(initialization/module loading) and #8 (whole-project loading).

The maintenance fork fixes demonstrated storage and lifecycle defects while
retaining the public mapping API. Its `store.lua` and `core.lua` replace unsafe
storage and duplicate mutable state; there are no config-local persistence wrappers.
No new runtime dependency was added. Fork maintenance includes the small enumeration
boundary with nvim-dap and the storage/lifecycle regression suites.

| Finding | Severity | Likelihood and practical impact | Evidence and disposition |
| --- | --- | --- | --- |
| Destination opened with `w+` before encoding | High | Encoding/I/O failures or interruption can lose the previous store | Injected unencodable value: save threw and a valid file became zero bytes. Validate/encode first, write/fsync a sibling, then rename. |
| Decode errors escape initialization | High | Any truncated/malformed store can prevent setup | Invalid JSON reproduced a thrown load. Warn, preserve bytes and block writes to unreadable state. Ordinary debugging remains available. |
| Slash-to-underscore cwd collision | High | Projects such as `/a_b/c` and `/a/b_c` share state | Reproduced identical filenames. Hash canonical cwd and verify root metadata. |
| Editors overwrite stale whole maps | High | Likely with multiple editors of one project; another editor's work disappears | Independent store contexts now demonstrate stale-writer rejection under an exclusive lock. No silent last-writer-wins merge. |
| DirChanged clears through `dap.breakpoints.clear()` | High | During debugging, signs and adapter breakpoints can disagree | Source-confirmed bypass of adapter broadcast. Defer switches during debugging; use public setters/clear. |
| Restore uses low-level placement | Medium | Files loaded during debugging may show markers without notifying the adapter | Public setters now notify sessions; fake-session request recording tests this boundary. |
| Snapshots do not automatically follow edits/renames | Medium | Wrong lines or old filenames after editing | Real sign movement/rename tests; capture tracked files on write/unload/exit and mapped changes. |
| Unchecked write/close results | High, conditional | Disk full, permissions or filesystem failures may appear successful | Source-confirmed risk. Fault tests cover denied reads, partial/failed writes, fsync and rename; no real disk was filled. |
| Session buffers exist before contents load | Medium | Premature/wrong-line restoration | Upstream #24 documents this history. Restore only loaded files, including late arrivals. |

## Lifecycle and debugger contract

Setup reads the working directory's store and restores breakpoints in loaded
files. BufReadPost and BufWinEnter reconcile the affected buffer. SessionLoadPost
checks all loaded buffers. Restoration waits for Neovim to load a file, and
repeated events reuse the in-memory state for the current project.

Mapped changes save immediately. Writes, unload and exit capture moved lines and
renamed loaded buffers in tracked files; unchanged state produces no disk write.
External renames of unopened files cannot be inferred. Persisted fields are
`line`, `condition`, `hitCondition` and `logMessage`; adapter IDs, verification
results and buffer numbers are transient.

Restore/clear use public `dap.set_breakpoint()` / `dap.clear_breakpoints()`.
Enumeration uses one isolated typed but undocumented API, `dap.breakpoints.get()`:
public quickfix lists omit structured fields. Test this contract on DAP updates.
No adapter-specific persistence logic is involved. C/C++, Rust, Python, Bash and
other adapters receive the same fields; support for conditional/hit/log features
still depends on the adapter.

The effective working directory, including a window- or tab-local directory,
owns the store. Realpath canonicalizes existing roots, without globally
lowercasing case-sensitive volumes. Aliases realpath cannot unify may produce
separate stores. Windows drive/UNC and unusual filenames never enter shell
commands; relative persisted filenames and NUL are rejected.

During any DAP session, cwd switching is deferred with a warning and edits still
belong to the original project. After termination/disconnect, a scheduled refresh
or subsequent buffer/directory event reconciles cwd. Failed saves and unreadable
destinations also prevent destructive project switches.

Raw DAP calls in untracked files remain outside automatic persistence. In tracked
files, DAP UI/raw changes are captured on write/unload/exit: raw calls are not a
guaranteed temporary-breakpoint API. Restore matches live and saved breakpoints by line. When their fields differ at the
same line, it warns and keeps the live fields. A load callback error produces a warning
and restoration continues. Out-of-range lines remain in snapshots alongside valid
breakpoints. Later buffer and session refreshes retry them. Use `:PBList` to find
unresolved entries, `:PBEdit {saved-line}` to move one to the cursor in its file,
or `:PBRemoveUnresolved {saved-line}` to remove it.

## Storage and migration

Storage is `stdpath("data")/nvim_checkpoints/v1-<sha256-root>.json`:

```json
{
  "version": 1,
  "root": "/absolute/canonical/project",
  "breakpoints": {
    "/absolute/source.cpp": [
      {"line": 42, "condition": "x > 0", "hitCondition": ">= 5", "logMessage": "x={x}"}
    ]
  }
}
```

Empty maps/lists may encode as `[]`; both empty representations are accepted.
Absent, empty and explicit clear differ: absent state can import legacy data;
an existing versioned empty store always takes precedence. Unknown schema,
wrong root, malformed fields/lines, relative names, symlink/nonregular files
and files over 4 MiB are rejected.

When no versioned store exists, the cwd-derived legacy JSON is read/validated.
The first successful mutation writes and verifies the new copy. **Legacy bytes
are never rewritten or removed.** A changed legacy source during migration
rejects saving. Old filename collisions cannot be disambiguated: inspect imported
markers when projects had colliding names. Other cwd aliases and custom legacy
`save_dir` overrides require manual review; no speculative scan imports other
projects. The plugin retains `setup({save_dir = ...})` for custom storage. A relative directory is resolved against the effective cwd at setup. Update old
Lazy overrides to the fork owner; do not install both repositories. Do not mix old/new editors during migration.

When updating an older configuration, remove `load_breakpoints_event` and
`always_reload`. Setup registers the restore events automatically. The old
`perf_record` and `print_perf_data` functions and the internal `utils`,
`inmemory`, and `config` modules have been retired. Use
`persistent-breakpoints.api` for integrations.

The deprecated Ex commands `:PBLoad`, `:PBReload`, and `:PBStore` have been
removed. Setup handles routine loading and saving. For mappings that need an
explicit operation, call `load_breakpoints()`, `reload_breakpoints()`, or
`store_breakpoints()`, respectively, from `require("persistent-breakpoints.api")`.

For rollback, close editors, back up the checkpoint directory, restore the
previous config/lockfile and run `:Lazy restore`. Legacy originals remain usable.
New edits exist only in versioned files: review and copy the `breakpoints` map
to the appropriate backed-up legacy JSON to retain them. Never blindly overwrite
an ambiguous legacy filename; retain new files until rollback is verified.

## Failure recovery and multiple editors

New directories use POSIX 0700 and files 0600. Existing permissions and Windows
ACLs are not rewritten. Store-file symlinks are rejected; a symlink at the writable
directory blocks saving. Parent directories are trusted user storage, not a
sandbox against a process running as the same OS user.

Saving exclusively creates `<store>.lock`, compares current bytes with this
instance's baseline, writes/fsyncs/closes a unique sibling, then renames over the
destination and verifies readback. There is no delete-old-file fallback on Windows.
Partial writes complete or fail without replacing the previous store.

Conflicts, corruption and permission failures warn and retain unsaved memory.
Later changes/writes/exit retry transient failures. Dirty state is never silently
reloaded or blindly merged with another editor's clear. Manual retry:
`:lua require("persistent-breakpoints.api").store_breakpoints()`.

If a clear fails, live breakpoints stay active. Retry the clear after resolving the
storage error. Project names containing literal environment references such as
`$PROJECT` now get their own store. If an older version expanded the name,
inspect the old project's snapshot before moving any breakpoints. Its store may
also contain breakpoints from the directory with the expanded name.

After a conflict, use `:PBDiff` in the rejected editor to inspect additions,
removals and field changes. It compares the pending snapshot with a fresh read of
the owned store, including entries for unloaded files. The comparison leaves the
save baseline intact, so a later save still detects the conflict.

In the editor whose save was rejected, run `:PBExport <file>` before quitting.
Choose a new filename in an existing directory where you keep backups. File
completion is available, including for paths with spaces.

```vim
:PBExport /path/to/backups/second\ editor.json
```

Wait for the export confirmation. If the name exists or writing fails, keep the
editor open and retry with a writable, unused filename. Exporting leaves the
shared store and the editor's pending changes intact.

The JSON is the file-to-breakpoints map returned by `snapshot()`. It includes
current sign positions in tracked buffers, their condition, hit count and log
message fields, and retained entries for unloaded files. The second Lua return
value is the owned store filename. After closing the relevant editors, compare
the export with the winning store's `breakpoints` field and reconcile manually.

Corrupt files are not automatically deleted or replaced by empty maps: back up,
repair JSON or restore a reviewed backup. Deleting versioned files can expose
older legacy state again. Use `:PBClearAllBreakpoints` to clear the owned project's state.

Interrupted writers may leave `.lock` / `.tmp-*` siblings. They are never stolen
or imported automatically. Stop all relevant editors, back up and inspect the
directory, then remove only stale lock/temp files. File fsync is performed, but
parent-directory fsync is not: power-loss durability is not guaranteed.
Network shares and Windows antivirus/rename interference require native testing.

## Validation and limitations

Tests use temporary directories, never real user stores. Storage coverage includes
all fields, first run/clear, migration preservation, malformed/truncated JSON,
schema/path validation, Unicode/drive/UNC paths, injected permissions and I/O
failures, partial writes, symlinks, stale writers and stale locks. Lifecycle tests
use real DAP signs/setters for breakpoint edits, restart-like reinitialization,
late/session loads, multiple files, renames, switches, clear and adapter notification.

The original audit used Linux, Neovim 0.12.6, and nvim-dap revision
`cfa2d58f4537aca6ca83e2de1a0d9f1491121264`. The recovery test runs two
concurrent headless editors and checks the winning store from a fresh third
process. Native Windows/macOS filesystems, network shares, power-loss behavior,
and live debuggees require separate validation.

## Sources

- [Persistence utilities](https://github.com/Weissle/persistent-breakpoints.nvim/blob/d1656221836207787b8a7969cc2dc72668c4742a/lua/persistent-breakpoints/utils.lua),
  [API/lifecycle](https://github.com/Weissle/persistent-breakpoints.nvim/blob/d1656221836207787b8a7969cc2dc72668c4742a/lua/persistent-breakpoints/api.lua)
  and [setup](https://github.com/Weissle/persistent-breakpoints.nvim/blob/d1656221836207787b8a7969cc2dc72668c4742a/lua/persistent-breakpoints/init.lua).
- [Session issue #24](https://github.com/Weissle/persistent-breakpoints.nvim/issues/24),
  [initialization issue #28](https://github.com/Weissle/persistent-breakpoints.nvim/issues/28),
  [whole-project request #8](https://github.com/Weissle/persistent-breakpoints.nvim/issues/8).
- [DAP API](https://github.com/mfussenegger/nvim-dap/blob/cfa2d58f4537aca6ca83e2de1a0d9f1491121264/doc/dap.txt),
  [public setters/broadcast](https://github.com/mfussenegger/nvim-dap/blob/cfa2d58f4537aca6ca83e2de1a0d9f1491121264/lua/dap.lua)
  and [enumeration contract](https://github.com/mfussenegger/nvim-dap/blob/cfa2d58f4537aca6ca83e2de1a0d9f1491121264/lua/dap/breakpoints.lua).
