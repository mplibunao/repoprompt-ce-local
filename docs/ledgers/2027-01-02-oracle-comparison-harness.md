# Run ledger: a harness that compares how an Oracle is asked

Request: none · Plan: `oracle-context-builder-full-agents-2027-01-01.md`, item 3

A script that asks the same review question in several forms and measures what each form finds and costs. Two questions: whether a prepared packet helps an agent that can look for itself, and whether a caller's file selection helps Context Builder.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. The script with two cases | done | pair · Orchestrate 1/2: comparison harness with two cases; engineer · Refactor: comparison harness | `feat(scripts): compare how an Oracle is asked` |
| 2. Ten more cases | pending | | |

## 1. The script with two cases

- Decision: two questions only. A compares a review question alone, with a brief and a file list, and with the brief and the whole packed context. D compares Context Builder from a clean start, with the changed files named, and with them selected. Source: user.
- Decision: nothing calls a model without `--go`. Without it, each command prints one line per model run. Source: user.
- Decision: each run gets a clone that ends at the reviewed change. It has no remote and can't read the fix, and the script checks that. Source: approved plan.
- Decision: a finished run is saved at once. Anything unexpected stops the script with an error, and the same command started again does only what is missing. The first version recorded and handled every possible failure and had grown to 527 lines. Source: orchestrator judgment.
- Decision: after an agent run, the script stops the clone's own developer daemon and looks for processes that still work in the clone. If there are any, it names them and stops. The repository's instructions send an agent to that daemon, which outlives the agent. Source: independent review.
- Decision: agents get the repository's instructions and not the user's own configuration, for both programs. Source: independent review.
- Decision: a case counts only if the reviewed change brings the fault in or turns a rare state into a regular one. #374 dropped out for that reason, and #728 because its fix isn't committed. Source: orchestrator judgment.
- Decision: question D leaves out a case whose fix touches no file outside the change, because the starts that get the change's files would have the right one for free. Neither of the first two cases counts for D. Source: independent review.
- Decision: the grader sees only the fault and the answer, has no tools, and isn't the model that answered. It also counts the faults an answer reports. Source: approved plan for the first part, independent review for the rest.
- Decision: about 600 lines are accepted for the script; the plan said 220. The plan left out the Context Builder runs in the app, and the two reviewers found that the length comes from what the script has to do. Source: refactor review.
- Decision: no committed test, because one person runs the script for one comparison and reads what it prints. Source: orchestrator judgment, by `rpce-test-quality`.
- Decision: the brief of question A is asked for in the builder's instructions, in the form the plan has for the app later. Today's builder writes for a model that can't look anything up, and that would have been the wrong thing to compare. Source: independent review.
- Evidence: on stand-ins for `codex`, `claude` and the RepoPrompt CLI, both cases gave a row for each form of A, and a sample case one for each start of D. Times, tokens, tool calls and grades matched what the stand-ins sent. Without `--go`, no program started.
- Evidence: real clones of both cases couldn't read their fix. The grader's prompt held the fault and the answer and no name of a form.
- Evidence: a time limit, Ctrl-C, SIGTERM and a failed step left no process, workspace or clone behind, and a restart did only what was missing. In a real clone, `./conductor` started its daemon, and the script stopped it without touching those of other checkouts.
- Evidence: in the last round of the refactor review, one reviewer had no findings. The other had two small ones, which are fixed.
- Limit: the reply of `context_builder` has the size of the picked context and not what the builder itself used, so D can't compare the builder's tokens.
- Limit: with twelve cases, a form that finds 75% of the faults where another finds 50% shows a clear difference in only about one of ten comparisons. A result without a clear difference therefore doesn't show that the forms are equal.
- Limit: each clone whose daemon ran leaves a small folder with the daemon's state in the user's Application Support folder.
- Limit: nothing ran against the real programs or the app. That includes the launches, the shape of the app's replies, and how well the grader judges.

## 2. Ten more cases
