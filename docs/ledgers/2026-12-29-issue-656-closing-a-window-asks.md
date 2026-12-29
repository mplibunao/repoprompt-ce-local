# Run ledger for #656. Ask before closing a window with running work

A window used to close and end its agents without asking. Its close coordinator allowed every close because it lacked the window's state.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Ask about work in this window | Implemented | Both builders | `d481c1f7f` |
| 2. Remove the unused MCP background mode | Implemented | Both builders | `fix(app): remove the unused MCP background mode` |

## Window close

- Under #656, `WindowState` gives its close coordinator a weak reference to itself. The coordinator checks that window's agents, chats, Context Builder runs, and MCP tool calls. It counts an agent during startup, including the first send while the app creates a worktree. That send counts once even when two tabs show it.
- The approved design keeps the wording of **Close Window?**. **Close and End Sessions** is destructive and has no Return shortcut. Pressing Escape cancels the close. A quit can proceed with the sheet open. If AppKit refuses an approved close, the permission expires.
- Closing a window gives Oracle the same two seconds to finish saving replies as quitting the app does under #551.
- The last idle window closes even with MCP clients connected. Both unused MCP prompts and the menu bar code for hiding the last window are gone.

## Evidence

With the old behavior, 3 of the 5 close policy tests failed with 10 assertions. In the window test, `NSWindow.performClose` closed the window without a prompt. With the fix, **Cancel** kept the window open and the run marked active. Confirming closed it without a second question. A separate idle window closed right away.

All 114 tests in six suites passed, along with lint and the `RepoPrompt` build. I disabled each of the five fixes separately. Each time, the corresponding test failed. Two caught a close allowed during startup or worktree creation. The others caught an unfinished Oracle save, an unused permission that carried over to the next close, and a sheet that blocked quit.

The tests answer the question in code. The live check still needs to cover Return, Escape, quitting with the sheet open, and stopping a real agent. The sheet can list work that finished after it opened.
