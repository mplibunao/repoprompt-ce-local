# Keep `cleanup_sessions` away from chats that another window uses

Fixes #615

| Item | Outcome | Commit |
| --- | --- | --- |
| Skip a chat that another window is running or has open | done | `fix(mcp): keep cleanup_sessions away from chats another window uses`, `fix(mcp): count a run that is about to start as running in cleanup_sessions` |

`cleanup_sessions` asked only its own window whether a chat was running. For a chat that window didn't
have open, it read the chat's file, and that read turns a saved `running` into `idle`. It then deleted
the file. The app refuses every later save to a deleted file, so the window that was running the chat
lost the rest of it.

- Decision: a chat that any open or closing window is running or about to run is skipped with
  `skipped_active`. A chat that's open but idle in another window is skipped with
  `open_in_another_window`, and nothing about it changes. Any other chat is deleted as before.
- Decision: use one test for running in every window. It's the test that the cleanup already used for
  its own window. If an MCP caller controls the chat, the status that caller would see decides.
  Otherwise the chat counts as running if its run is active or about to start, a follow-up is pending
  or a superseded turn still has to complete.
- Decision: a run that is about to start counts as running. After a relaunch or in a second window, no
  MCP caller controls the chat, and its run state is idle until the agent starts. The cleanup could
  delete a chat right after a message was sent in it. Source: review finding.
- Decision: compare chats by ID, not by workspace. Since #603, a window can still have a chat of the
  workspace it just left, and the ID finds that one too. If two workspaces have copies with the same ID,
  the cleanup skips more than it has to and never deletes more.
- Decision: check the windows before choosing how to delete. If the chat has a tab in the window that was
  asked, that's the last check. Otherwise the cleanup reads the file first, and then asks again.
- Decision: "open" means that the other window has loaded the chat, which is also what `is_live` means
  in `list_sessions`. Windows on the same workspace share their tabs through the workspace file. If a
  tab that nobody has selected in the other window also counted, the cleanup would skip almost every
  chat that has a tab.
- Decision: a closing window counts only while it runs the chat. It keeps its idle chats in memory
  until the app releases it, but nobody can continue them there.
- Decision: update the tool's description, because it lists the reasons for a skip.
- Known limit: the actor that stores chats deletes the file, and the cleanup has to wait for that actor
  and its disk writer after its last check. If a window starts to open the chat in that moment, the
  cleanup misses it.

- Evidence: `testMCPCleanupLeavesChatsThatAnotherWindowUses` cleans up six chats from one window. The
  second window is running two of them, and the first window has one of those two open but idle. The
  second window also has a third chat open but idle, and it opens a fourth while the cleanup reads that
  chat's file. A fifth is about to start in the first window. No window has the sixth open. Without the
  change, all of them were deleted. With it, only the sixth is.
- Evidence: without the check for a run that is about to start, the test fails for the fifth chat only,
  which is deleted.
- Evidence: the test then takes the second window out of the list of open windows, as closing it does.
  The running chat is still skipped, and the idle one is deleted.
- Evidence: the ten related suites pass on top of #460, 196 tests in all, including the snapshot and the
  fingerprint of the tool descriptions. Formatting and lint pass too. Both products built before the
  branch moved onto #460.
- I haven't checked this in the running app.

## Left for later

- `list_sessions` lists a chat whose run is about to start with its last state, while `agent_run poll`
  reports it as running. Both should agree.
- Other deletions ask one window only (#619). I read these in the code:
  - Closing a tab, deleting a chat in the sidebar and deleting an archived chat all end in
    `handleComposeTabsDidRemove` in `AgentModeViewModel.swift`. It checks for a run and stops it only in
    its own window, then deletes the chat's file by tab ID.
  - Archiving a chat goes through the same function and keeps the file. It stops only the run in its
    own window.
  - When a start by an MCP caller fails, `finishProvisionalMCPSessionTargetArtifacts` deletes the file
    of the new chat it was preparing. A failed resume keeps the file.

## Found while testing

SwiftFormat 0.64.5 deletes code when consecutive lines call a function named `open` (#620). Its
`modifierOrder` rule reads the calls as repeated `open` access modifiers and keeps only one. The
formatter removed three lines of the new test that way, without a warning, and the test failed. The
test's function now has another name. I found no other consecutive calls like that in the repository.
