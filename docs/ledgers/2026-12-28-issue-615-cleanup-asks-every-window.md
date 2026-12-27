# Keep `cleanup_sessions` away from chats that another window uses

Fixes #615

| Item | Outcome | Commit |
| --- | --- | --- |
| Skip a chat that another window is running or has open | done | `fix(mcp): keep cleanup_sessions away from chats another window uses` |

`cleanup_sessions` asked only its own window whether a chat was running. For a chat that window didn't
have open, it read the chat's file, and that read turns a saved `running` into `idle`. It then deleted
the file. The app refuses every later save to a deleted file, so the window that was running the chat
lost the rest of it.

- Decision: a chat that any open or closing window is running is skipped with `skipped_active`. A chat
  that's open but idle in another window is skipped with `open_in_another_window`, and nothing about
  it changes. Any other chat is deleted as before.
- Decision: use one test for running in every window. It's the test that the cleanup already used for
  its own window. If an MCP caller controls the chat, the status that caller would see decides.
  Otherwise the chat counts as running if its run is active, a follow-up is pending or a superseded
  turn still has to complete.
- Decision: check the windows before choosing how to delete. If the chat has a tab in its
  own window, it deletes without waiting in between. Otherwise it reads the file first, and then asks
  again.
- Decision: "open" means that the other window has loaded the chat, which is also what `is_live` means
  in `list_sessions`. Windows on the same workspace share their tabs through the workspace file. If a
  tab that nobody has selected in the other window also counted, the cleanup would skip almost every
  chat that has a tab.
- Decision: a closing window counts only while it runs the chat. It keeps its idle chats in memory
  until the app releases it, but nobody can continue them there.
- Decision: update the tool's description, because it lists the reasons for a skip.
- Known limit: the actor that stores chats deletes the file, and the cleanup has to wait for that actor
  after its last check. If a window starts to open the chat in that moment, the cleanup misses it.

- Evidence: `testMCPCleanupLeavesChatsThatAnotherWindowUses` cleans up five chats from one window. The
  second window is running two of them, and the first window has one of those two open but idle. The
  second window also has a third chat open but idle, and it opens a fourth while the cleanup reads that
  chat's file. No window has the fifth open. Without the change, all five files were deleted. With it,
  only the fifth is.
- Evidence: the test then takes the second window out of the list of open windows, as closing it does.
  The running chat is still skipped, and the idle one is deleted.
- Evidence: the ten related suites pass, 184 tests in all, including the snapshot and the fingerprint of
  the tool descriptions. Formatting, lint and both product builds pass too.
- I haven't checked this in the running app.

## Other deletions that ask one window only

I read these in the code. This change leaves them alone.

- Closing a tab, deleting a chat in the sidebar and deleting an archived chat all end in
  `handleComposeTabsDidRemove` in `AgentModeViewModel.swift`. It checks for a run and stops it only in
  its own window, then deletes the chat's file by tab ID.
- Archiving a chat goes through the same function and keeps the file. It stops only the run in its own
  window.
- When a start by an MCP caller fails, `finishProvisionalMCPSessionTargetArtifacts` deletes the file of
  the new chat it was preparing. A failed resume keeps the file.

## Found while testing

SwiftFormat 0.64.5 deletes code when consecutive lines call a function named `open`. Its `modifierOrder`
rule reads the calls as repeated `open` access modifiers and keeps only one. `make dev-format` removed
three lines of the new test that way, without a warning, and the test failed. The test's function now
has another name. I found no other consecutive calls like that in the repository.
