# Run ledger: refuse messages while a Codex chat compacts

Request: #446 · Plan: `compact-refuses-sends-2026-12-25.md`

The run ports the visible refusal of upstream PR 1659 and upstream PR 1878: a message sent to a Codex chat while its `/compact` is in flight is refused before it's queued, and the sender and the chat see the same text.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. Refuse sends from acceptance to the end of the compaction | done | implementation sub-agent, with a pair agent for the first version | `fix(agent-mode): refuse messages while a Codex chat compacts` |
| 2. Refuse `steer` before it changes MCP state, and show the notice | done | implementation sub-agent | `fix(agent-mode): tell a steering agent that the Codex chat is compacting` |
| 3. Independent review and full check | done | implementation sub-agent, with a review agent | `fix(agent-mode): keep a tab's chat while its /compact waits for Codex` |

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
- Decision: a compaction request that fails ends the refusal also when the Codex controller was replaced or removed. The exception is a replacement that already reports a turn, which is the compaction's, because no other turn can start. A failed reconnect that leaves the chat without a controller and a run ID fails the compaction, because the composer couldn't offer Stop. Source: the design reviews.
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

## Known limits

- When `thread/compact/start` times out although Codex began the turn, the command ends its attempt, so a message is admitted while Codex may still compact. `main` does the same.
- When the compaction begins while a `steer` is taking control of the chat, the `steer` fails with "became active before MCP control activation" instead of the refusal's text. The message isn't sent.
- An agent doesn't get a signal when the compaction has finished, and `agent_run` `cancel` can answer that the run isn't active. Both are #365. Stop in the composer ends a compaction.
- Finding, not fixed here: a message queued after Codex accepted a turn and before Codex reports the turn's start is never delivered. `main` does the same. With this change `/compact` is refused in that chat until Stop or the end of the Codex process clears the queue.
