# Fail an Oracle that only asks for a tool

Fixes #582

| Item | Outcome | Commit |
| --- | --- | --- |
| Fail a lane whose whole reply is a tool request | done | `fix(oracle): fail a reply that only asks to run a tool` |

An Oracle has no tools. DeepSeek Flash through OpenCode sometimes replied with nothing but markup for a shell command, and I counted that as an answer.

On December 28, 2026 I read the 1,526 Oracle chats saved on my Mac by the production and debug apps. Nine replies had this markup, all from that model and all saved as `completed`. Eight were one `calls` block and nothing else. The ninth had a sentence before the block, which said what the model was about to inspect.

## Decisions

- **The reply fails with the reason "asked to run a tool instead of answering".** I don't send a second request. I can ask again in the same chat, and earlier that produced a real answer.
- **I recognize only the block I saw.** After I remove the optional chat-name tag, the reply has to start with the opening `calls` tag, and the first closing tag has to end it. Other models' tool markup still counts as an answer until I see it in a reply.
- **Text beside the block keeps the reply an answer.** I can't tell an announcement from a short answer, so the ninth reply would still count as one.
- **I check when the reply is finalized.** `ask_oracle`, `oracle_send`, Context Builder and a message typed in the chat all pass through there, with one Oracle or several. The reply stays in the chat with the error below it, like a reply that the provider cut off. A Context Builder follow-up for a workspace that isn't open in the window never reaches that code, so `OracleHeadlessRuntime` makes the same check.
- **The lane has no partial response.** The grouped reply would otherwise list it as "failed (partial)", although it contains no part of an answer.
- **The error code stays `provider_failed`.** A new code would change the reply format, and the message already gives the reason.

## Evidence

With only the new error type in place and no check, all four tests failed because the tool request counted as an answer. With the check they pass:

- `testOnlyAReplyWithoutTextBesideAToolRequestFailsItsLane` runs five lanes: a plain answer, the request alone after a chat-name tag, and text before, after and between requests. Only the second lane fails, and its saved chat has the reason.
- `testSingleOracleThatOnlyRequestsAToolReturnsAnErrorAndMarksTheReply` covers one Oracle and the text left in the chat.
- `testPrimaryFailureKeepsTheContinuationAndShowsTheFirstCompletedLane` now has a Context Builder group whose primary Oracle only asks for a tool.
- `testStrictTerminalFailuresRemainTyped` now covers the check in `OracleHeadlessRuntime`.

The 170 tests in the seven affected suites passed, and so did formatting, lint and the app build. The rule, rewritten as a script, matched the eight saved replies that were only a request and not the ninth. I haven't seen the change in the running app yet.
