# Historical upstream audit

This record describes the findings that motivated the maintenance fork.
See the [reliability guide](reliability.md) for current behavior and recovery.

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
