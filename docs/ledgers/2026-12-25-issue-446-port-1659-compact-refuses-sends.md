# Run ledger: refuse messages while a Codex chat compacts

Request: #446 · Plan: `compact-refuses-sends-2026-12-25.md`

The run ports the visible refusal of upstream PR 1659 and upstream PR 1878: a message sent to a Codex chat while its `/compact` is in flight is refused before it's queued, and the sender and the chat see the same text.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. Refuse sends from acceptance to the end of the compaction | done | implementation sub-agent, with a pair agent for the first version | `fix(agent-mode): refuse messages while a Codex chat compacts` |
| 2. Refuse `steer` before it changes MCP state, and show the notice | done | implementation sub-agent | `fix(agent-mode): tell a steering agent that the Codex chat is compacting` |
| 3. Independent review and full check | done | implementation sub-agent, with a review agent | `fix(agent-mode): keep a tab's chat while its /compact waits for Codex` |
| 4. A refused change of chat leaves both tabs as they were | done | implementation sub-agent | `fix(agent-mode): leave both tabs alone when a chat can't move` |
| 5. The refusal lasts as long as the compaction | done | implementation sub-agent | `fix(agent-mode): keep refusing messages until a compaction really ends` |
| 6. A message queued before its turn starts is delivered. Fixes #479 | done | implementation sub-agent | `fix(agent-mode): deliver a message queued before its turn starts` |
| 7. `/compact` acts only on the chat's own thread | done | implementation sub-agent | `fix(agent-mode): don't compact the thread of the tab's previous chat` |
| 8. A compaction whose turn Codex reported takes only that turn's result | done | implementation sub-agent | `fix(agent-mode): report a compaction only from its own turn` |
| 9. A queued message that can't be sent comes back whole | done | implementation sub-agent | `fix(agent-mode): return every queued message that can't be sent` |
| 10. Another tab that takes the replaced chat keeps its worktree roots | done | implementation sub-agent | `fix(agent-mode): keep the roots of a chat that another tab took` |
| 11. A timed-out compaction leaves no Codex process behind | done | implementation sub-agent | `fix(agent-mode): retire Codex after an unconfirmed compaction` |
| 12. Two more cases say why a queued message wasn't sent. Completes the fix of #479 | done | implementation sub-agent | `fix(agent-mode): say why a queued message wasn't sent` |
| 13. An idle chat can be stopped after a follow-up without a turn ID | done | implementation sub-agent | `fix(agent-mode): let a chat stop after a follow-up without a turn ID` |

The sub-agent that ran this port wrote most of the code itself instead of starting one agent for each item, because Claude usage was limited that day.

Two terms used below: a *startup ticket* is the record a message leaves on an idle chat so that other sends can see that a run is about to start, and a *run attempt* is one run of a chat, from its start to its result.

## Design reviews

Two agents that didn't write the plan reviewed it together with the first version of item 1. Their findings:

| Finding | Outcome |
|---|---|
| A `/compact` that waits can take over the compaction of another chat on the same tab. | Fixed in item 1 |
| `/compact` can overtake an accepted message, which is then queued behind the compaction. | Fixed in item 1 |
| A message that waits for its chat to load is lost when it's refused afterward, and a `steer` waits for an answer that never comes. | Fixed in item 1 |
| The refusal can stay when the Codex controller is replaced during the compaction request. | Fixed in item 1 |
| The refusal doesn't check that the chat uses Codex, and a chat's first link to its saved session looks like a change of chat. | Fixed in item 1 |
| The notice can be skipped while the user types, or show in another chat after a tab switch. | Fixed in item 2 |
| `steer` can take control of a chat while a person's `/compact` waits to start. | Fixed in item 2 |
| `agent_run` `cancel` can't always end the refusal, although the plan said so. | Plan corrected. Stop in the composer ends it, and `cancel` is #365. |
| When a chat's saved file can't be read, a command's result can overwrite that file. | Not changed. `main` does this for every command. |

## 1. Refuse sends from acceptance to the end of the compaction

- Decision: a message sent while a `/compact` is in flight is refused before it's queued, from the moment `/compact` is accepted until the compaction has finished. That covers loading the chat, a cold resume of Codex, and the time before and after Codex assigns the turn ID. Source: the task.
- Decision: a refused send doesn't change the composer or the chat. The text and the attachments stay in the composer, and the app doesn't add a user row or install a startup ticket. Source: the task.
- Decision: running the message after the compaction is out of scope. Source: the task.
- Decision: the session records the accepted `/compact`, first as pending and then with the run attempt it runs under. The refusal ends when that attempt ends, for any reason, so no path has to clear a flag. Source: approved plan.
- Decision: a `/compact` acts only on the session object and the chat that accepted it. It checks both before and after loading, before the compaction begins, and before it writes its result. A command whose chat changed doesn't compact anything and doesn't write a row. Source: the design reviews. Upstream PR 1878 checks the chat too, but notes it only when the waiting command starts to run.
- Decision: the app refuses `/compact` while a startup ticket is pending, a message waits for its turn to be sent, or a follow-up is queued or being sent. It checks again when Codex is ready. Source: the design reviews, the code review of this item, and the independent review.
- Decision: while a `/compact` waits for Codex, its tab doesn't open another saved chat, as it doesn't during a run. A tab that is already opening another chat doesn't accept `/compact`. The command and the Codex thread it resumes belong to the chat that accepted it. Source: the independent review.
- Decision: a message that was accepted before the `/compact` and is refused after the chat has loaded goes back to its sender. A typed one returns to the composer above newer typing, with its attachments and workflow, and a steered one gets the error. Source: the design reviews.
- Decision: a compaction request that fails ends the refusal also when the Codex controller was replaced or removed. The exception is a turn that Codex already reports, which is the compaction's, because no other turn can start. Item 5 extends that to the original controller. A failed reconnect that leaves the chat without a controller and a run ID fails the compaction, because the composer couldn't offer Stop. Source: the design reviews.
- Decision: the check after Codex is ready has a test for a waiting message only. A run that begins during that wait already makes the readiness check report that the session changed, and that ends the command. Source: a test run.
- Evidence: on the sources of `main`, the first new test failed as #446 describes: the message was accepted, its ticket was installed, the attachments and the workflow were taken from the composer, and the chat got a user row.
- Evidence: a throwaway build had a switch for each fix of items 1 and 2. With every fix on, the seven affected suites passed (141 tests). With the fixes off, in two groups and one separate run, every new test failed at the assertion for its fix.
- Fixed after the code review of this item: a command whose tab got another session object could still begin its compaction on the old object. A replacement controller that couldn't tell the kind of the compaction's turn was treated as idle. `/compact` from an agent could overtake a start that was still loading its chat.
- Refactor pass: `executeNativeSlashCommand` requires the ID of the accepted `/compact` instead of defaulting to none, and the paths that return a waiting message to the composer share one helper.

## 2. Refuse `steer` before it changes MCP state, and show the notice

- Decision: `agent_run` `steer` returns an error with the refusal's text instead of `completed`, and the chat shows the same text. Source: the task.
- Decision: `steer` is refused before it raises a pending start. Without that check, everyone who polls the chat briefly sees "Queued to start". Source: approved plan.
- Decision: a `steer` into a chat that a person is compacting is refused before the chat is put under the agent's control, also when the `/compact` is accepted while that control is being set up. The chat's permission profile and automatic edits stay as they were. Source: approved plan and the design reviews.
- Decision: the notice is a one-time event for the composer and not a transcript row. A row added while a chat loads would make the app discard the loaded history, and an agent that keeps trying would fill the chat. The plan had put the notice in the composer's stored state. An event doesn't need cleanup, and a notice for a background chat doesn't rebuild the visible composer. Source: approved plan, and the implementing agent's judgment for the event.
- Decision: the composer keeps each notice with the chat it's about, so it doesn't show in another tab, and it doesn't show when another saved chat opens in the same tab. This applies to every notice of the composer. Source: the design reviews and the independent review.
- Fixed after the code review of this item: a `/compact` accepted while `steer` looked up its request's metadata passed the first check, so the check now runs after that lookup. A notice could come back for its remaining seconds when the user switched to another chat and returned.
- Refactor pass: the checks that come before `steer` takes control of a chat share one cleanup.
- Evidence: the throwaway build in item 1 covers this item's tests too. On the final code the seven affected suites pass (141 tests), as do `make dev-lint` and `make guardrails`.
- Not covered by a test: how the notice looks, and that it stays with its chat on screen. Both need a look at the running app, which hasn't happened yet.

## 3. Independent review and full check

An agent with another model, which hadn't seen the work before, compared the whole branch with `main` and with both upstream pull requests.

| Finding | Outcome |
|---|---|
| After a queued follow-up has run, `/compact` can stay refused when the turn's start and completion events carry no turn ID. | Fixed: a follow-up counts only until its request returns. |
| When the request of a queued follow-up fails after its run has ended, the failure can end a compaction that started since. | Fixed: the failure is ignored once the follow-up was given up, and until then `/compact` is refused. |
| The notice belongs to the tab, so it can show in another saved chat that opens in the same tab. | Fixed |

- Decision: when a chat moves from one tab to another, the first tab lets go of it only after the last wait of the move, and the checks run again at that point. Of two quick changes of chat in one tab, the later one still wins. Source: the implementing agent's judgment, after the review found that a move could go on after a later one had replaced it.
- Decision: a failed compaction request no longer cancels queued follow-ups, because none can be queued while a `/compact` is in flight. Source: the implementing agent's judgment.
- Evidence: each test for these findings failed without its fix. On the final code the seven affected suites and three more that change a tab's chat or start several runs pass, as do `make dev-lint` and `make guardrails`. The reviewer read each fix and has no open finding. The result of the full check is in the pull request description.
- Pending: the live check on the debug app.

## 4 to 7. Outside reviews

Two more reviewers, each using a different model, read the whole branch separately. Both said to merge after fixes. Their findings:

| Finding | Outcome |
|---|---|
| A refused change of chat makes the other tab's running compaction look stale, so neither its end nor Stop reopens the chat. If `/compact` still waits for Codex, it's dropped without a message. | Fixed in item 4 |
| A refused change of chat releases the worktree roots of the chat that the tab keeps. | Fixed in item 4 |
| When the compaction request times out although Codex began the turn, the chat takes messages while Codex still compacts. | Fixed in item 5 |
| When the Codex process ends during a compaction and a new one starts, the chat refuses messages until Stop or until the stall watchdog gives up on the run after about five minutes. | Fixed in item 5 |
| A message that is never delivered (#479) also blocks `/compact`, and an idle chat doesn't offer Stop. | Fixed in item 6 |
| After a compaction, another saved chat that opens in the same tab and never reached Codex can compact the first chat's thread. | Fixed in item 7 |
| Stopping an idle agent doesn't treat a waiting `/compact` as work in progress. | Not changed. The command starts Codex again, so nothing is lost. |
| The notice can come back when the user opens another chat in the same tab and returns within three seconds, and it can disappear early while a chat loads for the first time. | Not changed. It lasts three seconds at most, and the draft isn't affected. |

The reviewers disagreed on two findings. One accepted the timeout and the undelivered message as they were on `main`. The other didn't, and its view was followed.

### 4. A refused change of chat leaves both tabs as they were

- Decision: the app checks that neither tab has work before it begins the change in either one. Once the change has begun, a run in that tab counts as stale, and it still does after the change is refused. Source: both reviews.
- Decision: the checks after the waits are now one block instead of two. It runs after the last wait, and nothing waits between it and the new binding. Source: the implementing agent's judgment.
- Decision: the replaced chat's worktree roots are released after the tab has taken the new chat, and the change doesn't wait for that. Waiting there would leave the tab with the new chat's identity and the old chat's content. Source: the review for the order, and the implementing agent's judgment for not waiting.

### 5. The refusal lasts as long as the compaction

- Decision: when the request fails but Codex already reported a turn, the compaction goes on, and the chat shows the same row as after a request that succeeded. Before, it showed a failure while Codex compacted. Source: the review, and the implementing agent's judgment for the row.
- Decision: when the request times out and Codex reported no turn, the app reads the thread once. A running turn keeps the compaction, and an idle thread ends it. Every other failure ends it at once. Source: the review. Item 8 decides what happens when the read fails or doesn't name the turn.
- Decision: when a new Codex process takes over during a compaction, the run ends right after the reconnect instead of when the stall watchdog gives up. Source: the review. Item 8 decides its result.

### 6. A message queued before its turn starts is delivered

- Fixes #479, together with items 9, 12 and 13.
- Decision: of the two fixes the review offered, a turn that starts now takes over every queued message that has no turn yet, as it already did while the app checked the project's hooks. That was the smaller one, because it only drops a condition, and the message reaches Codex instead of coming back. Source: the review.
- Decision: a queued message that still has no turn when the run ends returns to the composer with the reason. That happens when the turn's events carry no ID, or when the run ends before Codex reports the start. A follow-up that was already chosen to run next keeps its queue. This part comes from the other fix the review offered. Without it, the message would never leave the queue in those cases, and `/compact` would still be refused. Source: the implementing agent's judgment.

### 7. `/compact` acts only on the chat's own thread

- Decision: a chat has a Codex thread only when the chat itself records one. The tab's Codex process isn't asked anymore, because it can still hold the previous chat's thread. Of the two fixes the review offered, this is the smaller one, because it only removes a check. It also covers `/goal`, except for setting a new goal. Source: the review.
- Finding, not fixed here: in such a chat, an ordinary message still goes to the first chat's Codex thread. A throwaway test with a simulated Codex showed it. From the code, setting a new goal with `/goal` does the same, and so does `main` in both cases.

### Evidence for items 4 to 7

- Evidence: every new or extended test failed without its fix. One run had all the fixes switched off. A second run switched off only the parts that an earlier failure had hidden in the first. In that second run, the chat refused messages both after its compaction had completed and after Stop.
- Evidence: on the final code, the thirteen suites that cover these paths pass, as do `make dev-lint` and `make guardrails`. All of them use a simulated Codex, so none of this has been seen with a real one yet.

## 8 to 10. Recheck of the outside reviews

Both reviewers read the fixes of items 4 to 7. They confirmed six of the seven findings as fixed, said to keep all 13 differences from upstream, and reported these problems in the fixes:

| Finding | Outcome |
|---|---|
| A second follow-up that is queued before the first one's turn starts never comes back when that turn's events carry no ID. It also blocks `/compact`. | Fixed in item 9 |
| A returned message replaces newer typing in a background tab, several returned messages replace each other, and returned attachments don't show in the composer. | Fixed in item 9 |
| The thread read after a Codex exit can override what the new process reports meanwhile. It can reopen the chat during a compaction or keep it closed after one. | Fixed in item 8 |
| An `agent_run` `steer` that was acknowledged as queued disappears, and its sender gets neither a delivery nor a failure. | Fixed in item 9 |
| The thread read after a timeout leaves out the turn's ID on long threads, so the compaction's end isn't recognized. | Fixed in item 8 |
| After a timeout and a failed thread read, the stall watchdog can report an earlier turn's success as the compaction's. | Fixed in item 8 |
| The worktree roots of a replaced chat are released even when another tab has opened that chat meanwhile. | Fixed in item 10 |
| A compaction that the stall watchdog finds completed doesn't mark the chat's context as compacted. | Fixed in item 8 |
| During a reconnect, the status changes from "Compacting context…" to "Waiting for response…". | Not changed. Only the wording is affected. |

One rule applied to this round: use the routines that exist, and add no new way to recover. Where a reviewer's fix needed more, the run fails with a visible error instead, and messages are refused only while a compaction is known to run. Source: the task.

### 8. A compaction whose turn Codex reported takes only that turn's result

- Fact: each chat starts its own Codex process, so a compaction can't outlive the process that runs it.
- Decision: after a Codex exit, the app doesn't read the thread for a compaction anymore. Once the new process is connected, the run fails with an error, unless that process has already reported a running turn. Without a read, there's no answer that can be out of date. Source: the rule above and that fact.
- Gap: a compaction that finished just before the process ended is shown as failed.
- Decision: after a timeout, the app reads the thread with its turns, as the recovery after a reconnect does. Only a running turn with an ID keeps the refusal. In every other case the chat shows the error and takes messages again, and the next message starts a new Codex process, so it can't reach one that still compacts. Item 11 changes when the old process ends. Source: both reviews for the read, and the rule above for the rest.
- Gap: a compaction that still runs after such a timeout, without the app seeing it, is cut off.
- Decision: when the stall watchdog finds an idle thread, a compaction whose turn Codex had reported takes only that turn's result. It fails with an error when the thread's latest finished turn is another one or when the reported turn had no ID. Source: the review.
- Gap: when Codex accepts the request but never reports a turn, the watchdog still takes the result of the thread's latest turn, as on `main`. The reviewer asked to keep that case.

### 9. A queued message that can't be sent comes back whole

- Decision: when a run ends, every follow-up that is still queued is given up, whichever turn it was waiting for, unless one was already chosen to run next. Nothing can release a follow-up after its run has ended. One check at the end of the run replaces two that each looked for certain follow-ups. Source: the implementing agent's judgment, after the review found a case that both checks missed.
- Decision: typed messages come back through the routine that already returns rejected messages. It puts all of them above newer typing in one step, in the order they were sent, restores their attachments, and shows the reason. Source: both reviews.
- Decision: a queued `steer` that is given up leaves an error in the chat with the reason and its text. A run that would have counted as completed then ends as failed, because its result is what the sending agent reads. Source: the rule above.
- Gap: that run shows as failed although its own turn completed.
- Gap: when the queue is given up in the middle of a run, the chat shows the unsent text, but the run can still end as completed. Item 12 closes a part of this.

### 10. Another tab that takes the replaced chat keeps its worktree roots

- Decision: the release that runs after a change of chat first checks that no tab has the replaced chat. Source: the review.

### Evidence for items 8 to 10

- Evidence: on the sources before this round, every new or extended test failed at the assertion for its finding, and with the fixes they pass. A throwaway change let each test go on to its next case after a failure, so each case was seen on its own.
- Evidence: on the final code, the thirteen suites that cover these paths pass, as do `make dev-lint` and `make guardrails`. All of them use a simulated Codex, so none of this has been seen with a real one yet.

## 11 to 13. Second recheck

Both reviewers read items 8 to 10. One had no new findings. The other accepted the rule and the gaps of item 8, and reported these problems. None of them blocks the port, and each needs a rare order of events:

| Finding | Outcome |
|---|---|
| When the stall watchdog reconnects, a queued `steer` is given up before the run ends, so the run still reports success. | Fixed in item 12 for a run that this recovery ends. The rest is a known limit. |
| After a timeout, the old Codex process keeps reporting. A late start can take over the next message's run, and the message then waits behind the old process. | Fixed in item 11 |
| A compaction that ends while the thread is being read is brought back by the outdated answer, and the chat keeps refusing messages. | Fixed in item 11 |
| A follow-up whose turn starts and ends without an ID before its request returns leaves a record behind. `agent_manage` `stop_session` then refuses to stop the idle chat. | Fixed in item 13 |
| In a background tab, a returned message comes back without the reason. | Fixed in item 12 |
| The chat's context is marked as compacted although the finished turn can be an earlier one. | Fixed in item 11 |
| The test for item 10 can check the worktree roots before the app has decided about them. | Fixed in the test |

The rule of the previous round applied here too.

### 11. A timed-out compaction leaves no Codex process behind

- Decision: when a timeout can't be resolved, the app retires that Codex process at once, through the routine that every reconnect uses. Before, it waited for the next message. Source: the review.
- Decision: any event that arrives while the thread is being read makes the answer out of date. If Codex reported no running turn by then, the timeout counts as not resolved. The app compares the counter that the stall watchdog already keeps for this. Source: the review.
- Gap: an event that has nothing to do with the end of the compaction also discards the answer, so a compaction that still runs can be cut off.
- Decision: the watchdog marks the context as compacted only when the finished turn is the compaction's own. Source: the review.

### 12. Two more cases say why a queued message wasn't sent

- Decision: when the stall watchdog's reconnect gives up a queued `steer` and the same recovery then finds the turn completed, the run ends as failed, as in item 9. Source: the review.
- Decision: when a typed message returns to a tab in the background, its chat gets one error with the reason. The composer shows the reason only while its tab is on screen. Source: the review.

### 13. An idle chat can be stopped after a follow-up without a turn ID

- Decision: the start of a turn without an ID now also marks the follow-up being sent as started, as a start with an ID does. The record then goes away when the request returns. This replaces the cleanup at the end of such a turn from item 9. Source: the review, and the implementing agent's judgment for the replacement.

### Evidence for items 11 to 13

- Evidence: on the sources before this round, every extended test failed at the assertion for its finding, and with the fixes they pass.
- Evidence: on the final code, the thirteen suites that cover these paths pass, as do `make dev-lint` and `make guardrails`. All of them use a simulated Codex, so none of this has been seen with a real one yet.

## What happens to a refused message

| How it was sent | Where it is refused | Where the text ends up |
|---|---|---|
| Composer, tab on screen | before the draft is cleared | It stays in the composer with its attachments, and a notice shows the reason. |
| Composer, tab that went to the background | before the draft is cleared | It stays in that tab's draft, including anything typed after sending. The tab on screen doesn't show a notice. |
| `agent_run` `steer` | before the chat changes | The agent that sent it gets the error and still has the text. The chat shows the notice while it's on screen. |
| Composer, accepted before the `/compact` while the chat was still loading | after the chat has loaded | It returns to that tab's draft, above anything typed since, with its attachments and workflow. |
| `agent_run` `steer`, accepted in the same way | after the chat has loaded | The agent that sent it gets the error. |

## Differences from upstream

1. The refusal starts when `/compact` is accepted. Upstream's starts with the active run, so it doesn't cover the cold start.
2. The refusal happens at admission, so no provisional row is added and removed.
3. The refusal has its own text. Upstream reports "The originating session did not reach Codex dispatch."
4. The same text answers `steer` and a composer send, also in a chat without MCP control. Upstream refuses only sends into a run that MCP controls.
5. Slash commands typed during a compaction are refused too, because `/goal` can replace the Codex process that compacts.
6. The refusal applies only to compactions. Upstream's guard applies to every active MCP-controlled run, and here steering an active Codex turn keeps working.
7. A refused `steer` returns `invalidParams` before an acknowledgement exists. Upstream returns `internalError` for the failed dispatch.
8. The chat shows a notice for a refused `steer`. Upstream shows none.
9. `/compact` is refused while a start is pending, a message waits to be sent, or a follow-up is queued or being sent. Upstream checks only follow-ups, and only for a compaction that another session requests.
10. A follow-up that is queued after Codex accepts a turn and before the turn starts is delivered, or it's given up visibly when the run ends: a typed one returns to the composer, and a queued `steer` fails the run. Upstream leaves it in the queue, except while it checks the project's hooks. Here it would also block `/compact`, because of difference 9.
11. A timeout of the compaction request doesn't end the refusal while Codex reports the compaction's turn. Upstream ends it on every failed request.
12. When the Codex process ends during a compaction, the run fails as soon as a new process is connected, unless that process reports a running turn. Upstream waits for the stall watchdog.
13. `/compact` asks only the chat whether it has a Codex thread. Upstream also accepts the thread that the tab's Codex process holds.

## Known limits

- The gaps in items 8, 9 and 11.
- When a reconnect gives up a queued `steer` and finds the turn still running, that turn can later complete, and the run then reports success. The chat shows the unsent text. Telling the sender would need a record that outlasts the reconnect, and this port adds none.
- When the compaction begins while a `steer` is taking control of the chat, the `steer` fails with "became active before MCP control activation" instead of the refusal's text. The message isn't sent.
- An agent doesn't get a signal when the compaction has finished, and `agent_run` `cancel` can answer that the run isn't active. Both are #365. Stop in the composer ends a compaction.
