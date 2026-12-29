# Run ledger for #656. Ask before closing a window with running work

A window used to close and end its agents without asking. Its close coordinator allowed every close because it lacked the window's state.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Ask about work in this window | Implemented | Both builders | `d481c1f7f` |
| 2. Remove the unused MCP background mode | Implemented | Both builders | `5a46b6611` |
| 3. Count the same work on a workspace switch | Implemented | Second builder | `fix(app): count starting and queued turns on workspace switches` |

## Window close

- Under #656, `WindowState` gives its close coordinator a weak reference to itself. The coordinator checks that window's agents, chats, Context Builder runs, and MCP tool calls. It counts an agent during startup, including the first send while the app creates a worktree. That send counts once even when two tabs show it.
- The approved design keeps the wording of **Close Window?**. **Close and End Sessions** is destructive and has no Return shortcut. Pressing Escape cancels the close. The sheet is set to allow quitting. If AppKit refuses an approved close, the permission expires.
- Closing a window gives Oracle the same two seconds to finish saving replies as quitting the app does under #551.
- The last idle window closes even with MCP clients connected. Both unused MCP prompts and the menu bar code for hiding the last window are gone.

## Workspace switch

The review of #656 found that switching workspaces could discard a turn before the agent started. The window now uses the same count as the workspace switch. Both count a queued Codex follow-up while the first turn publishes its result. Approving a switch withdraws a pending submission and returns a typed Codex follow-up to the composer.

## Evidence

With the old behavior, 3 of the 5 close policy tests failed with 10 assertions. In the window test, `NSWindow.performClose` closed the window without a prompt. With the fix, **Cancel** kept the window open and the run marked active. Confirming closed it without a second question. A separate idle window closed right away.

Without the startup checks, the window closed after submission and the close decision allowed a close during worktree creation. Separate checks caught an unfinished Oracle save, a permission that carried over after a refused close, and a sheet that was set to block quitting.

With the old cancellation list, a pending turn started when the test released the wait for Codex. The switch also left the worktree submission in progress. Without the queue check, the switch missed the waiting follow-up. With the fix, the test controller recorded only the first turn and the queued text returned to the composer.

All 205 tests in eight suites passed, along with lint and the `RepoPrompt` build.

## Limits

If the first message was sent from a tab without a chat and the app is still creating its worktree, confirming a close or a switch loses the text, because that tab has no file to save it in (#735). A worktree that was being created stays on disk.

After an agent's turn ends, a command it left running in the background doesn't count. Closing the window or switching the workspace stops it without a question, as before.

While the app creates a worktree for an outside client's `agent_run`, closing the window shows **Close Window?** because the tool call counts. As on `main`, switching workspaces cancels the start without asking. The client keeps its message.

The tests answer the question in code. The live check still needs to cover Return, Escape and quitting with the sheet open. Agent cancellation, a switch during startup and a partial reply after reopening the chat also need a live check. The sheet can list work that finished after it opened.
