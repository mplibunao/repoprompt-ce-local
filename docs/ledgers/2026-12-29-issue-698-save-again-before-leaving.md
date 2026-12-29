# Run ledger: a switch away saves again if something changed during its save

Request: #698 · Plan: none, the request gave the approach

If I left a workspace right after opening it, and another program changed its `workspace.json` before I came back, the app didn't show that change.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. The switch saves once more | done | none, written by the orchestrator | `fix(workspace): save again if something changed during a switch's save` |

## 1. The switch saves once more

- Decision: if this window's copy still differs from the saved document after the switch's save, the switch saves once more. After a switch, the app gives the open tab a new chat in its own time, and that can happen while the next switch writes the file. The rest used to go into the journal only. The runtime doesn't look at a workspace's file while its journal has unsaved changes, so a file changed outside stayed hidden. Source: request.
- Decision: one more save, no loop. If something changes again during the second one, the journal takes it as before. Source: request.
- Decision: no second save after one that failed. The journal keeps those edits, and the alert or the blocked switch stays as it was. Source: request, orchestrator judgment.
- Decision: the switch doesn't wait for the chat instead. Every switch would then wait for a list of chats from the disk, and another late change would still be left over. Source: orchestrator judgment.
- Decision: the existing test for a file replaced outside now gives the tab a chat at the moment when the switch writes the file. Before, the test passed or failed depending on when the chat arrived. That's how the fault was found. Source: request.
- Evidence: without the change, this test fails. The journal is dirty at revision 3, the new chat isn't in the file, and the editor shows "saved" instead of "replaced outside". With the change, it passes.
- Evidence: with the change, all 546 app tests in 31 suites pass, among them every suite that switches a workspace through the window. `WindowLaunchRestoreTests`, which has this test, passes 20 times in a row. The debug app hasn't been checked.
- Known and left: if the journal has edits that a save couldn't write, a file changed outside still stays hidden, and the next save replaces it. #523 and #436 cover that.
