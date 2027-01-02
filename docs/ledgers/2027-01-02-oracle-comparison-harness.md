# Run ledger: a harness that compares how an Oracle is asked

Request: none · Plan: `oracle-context-builder-full-agents-2027-01-01.md`, item 3

A script that asks the same review question in several forms and measures what each form finds and costs. Two questions: whether a prepared packet helps an agent that can look for itself, and whether a caller's file selection helps Context Builder.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. The script with two cases | done | pair · Orchestrate 1/2: comparison harness with two cases; engineer · Refactor: comparison harness | `feat(scripts): compare how an Oracle is asked` |
| 2. Ten more cases | partial | pair · Orchestrate 2/2: ten more cases for the harness | `feat(scripts): add six cases to the Oracle comparison` |
| 3. A case whose recorded state isn't in the checkout | done | engineer · Harness: skip a case whose state isn't here (#863) | `fix(scripts): skip a comparison case whose state isn't here` |

## 1. The script with two cases

- Decision: two questions only. A compares a review question alone, with a brief and a file list, and with the brief and the whole packed context. D compares Context Builder from a clean start, with the changed files named, and with them selected. Source: user.
- Decision: nothing calls a model without `--go`. Without it, each command prints one line per model run. Source: user.
- Decision: each run gets a clone that ends at the reviewed change. It has no remote and can't read the fix, and the script checks that. Source: approved plan.
- Decision: a finished run is saved at once. Anything unexpected stops the script with an error, and the same command started again does only what is missing. The first version recorded and handled every possible failure and had grown to 527 lines. Source: orchestrator judgment.
- Decision: after an agent run, the script stops the clone's own developer daemon and looks for processes that still work in the clone. If there are any, it names them and stops. The repository's instructions send an agent to that daemon, which outlives the agent. Source: independent review.
- Decision: agents get the repository's instructions and not the user's own configuration, for both programs. Source: independent review.
- Decision: the agents run with full access and no sandbox, as the Oracles they stand for. The clone hides the fix, but it isn't a security boundary: an agent can reach everything the user can, and it inherits the environment. Source: user.
- Decision: a case counts only if the reviewed change brings the fault in or turns a rare state into a regular one. #374 dropped out for that reason, and #728 because its fix isn't committed. Source: orchestrator judgment.
- Decision: question D leaves out a case whose fix touches no file outside the change, because the starts that get the change's files would have the right one for free. Neither of the first two cases counts for D. Source: independent review.
- Decision: the grader sees only the fault and the answer, has no tools, and isn't the model that answered. It also counts the faults an answer reports. Source: approved plan for the first part, independent review for the rest.
- Decision: about 600 lines are accepted for the script; the plan said 220. The plan left out the Context Builder runs in the app, and the two reviewers found that the length comes from what the script has to do. Source: refactor review.
- Decision: no committed test, because one person runs the script for one comparison and reads what it prints. Source: orchestrator judgment, by `rpce-test-quality`.
- Decision: the brief of question A is asked for in the builder's instructions, in the form the plan has for the app later. Today's builder writes for a model that can't look anything up, and that would have been the wrong thing to compare. Source: independent review.
- Decision, parts of the independent review that weren't taken over:
  - The project note and the text about reviews that prove things aren't in the prompts. They would be the same in all three forms, and the app doesn't have them yet.
  - A failed Context Builder run gets no row. The script stops with the error, and the table lists the run as not finished.
  - No partial grade, and no masking of words in an answer that hint at its form. A person reads the answers where the forms differ.
  - No prepared build in the clones. A full agent in the app can meet a cold build too, and the first runs show what it costs.
  - No count of files that Context Builder picked without need. The table shows how many it picked.
  - Tool calls that started and never ended aren't searched for hints, and a hint can be harmless. It only tells a person which run to read.
  Source: orchestrator judgment.
- Evidence: on stand-ins for `codex`, `claude` and the RepoPrompt CLI, both cases gave a row for each form of A, and a sample case one for each start of D. Times, tokens, tool calls and grades matched what the stand-ins sent. Without `--go`, no program started.
- Evidence: real clones of both cases couldn't read their fix. The grader's prompt held the fault and the answer and no name of a form.
- Evidence: a time limit, Ctrl-C, SIGTERM and a failed step left no process, workspace or clone behind, and a restart did only what was missing. In a real clone, `./conductor` started its daemon, and the script stopped it without touching those of other checkouts.
- Evidence: in the last round of the refactor review, one reviewer had no findings. The other had two small ones, which are fixed.
- Limit: the reply of `context_builder` has the size of the picked context and not what the builder itself used, so D can't compare the builder's tokens.
- Limit: with eight cases run once, a form that finds 80% of the faults where another finds 40% shows a clear difference in only about one of ten comparisons. A result without a clear difference therefore doesn't show that the forms are equal. Repeated runs need another `--out` each.
- Limit: each clone whose daemon ran leaves a small folder with the daemon's state in the user's Application Support folder.
- Limit: nothing ran against the real programs or the app. That includes the launches, the shape of the app's replies, and how well the grader judges.

## 2. Ten more cases

- Decision: six new cases, not ten, so there are eight. The other candidates were dropped: in most, the fault was older than the change, and in some the clone already described it, the cause was unclear, or the fix isn't committed. A weak case would make the result worse than a missing one. Source: orchestrator judgment.
- Decision: five of the eight faults were met in use or reported later, and three came from reviews. Six count for question D, because their fix touches a file outside the change. Source: approved plan for the first part.
- Decision: no refactor review, because the item has only case texts and no code. Source: orchestrator judgment.
- Evidence: for each new case, the fault is in the code at the change and gone at the fix. Real clones of all eight cases couldn't read their fix. Without `--go`, question A plans 32 model runs and question D 18.
- Evidence: the review had four rounds and ended without findings from both reviewers.
- Limit: in the case from #119, the fix changes only a comment in its one file outside the change. The fault is in that file, so picking it still counts for question D.
- Limit: no model has read the cases, so how well a grader can judge from the fault texts isn't known.
- Deferred: more cases. A new one is an object in `Scripts/Fixtures/oracle-eval/cases.json`.

## 3. A case whose recorded state isn't in the checkout

- Decision: one case, #716, was recorded as a local Git ref to a snapshot of unfinished work. In any other checkout, both `run` commands stopped there with Git's error. The ref isn't published in any form, because such a snapshot can hold files that were never meant to be public. Source: pull request review for the fault, user for the rest.
- Decision: `run` checks the recorded state of each chosen case before it starts or creates anything. It names a case whose state is missing, says why, and skips it, with and without `--go`. If no case is left, it says so and ends with exit code 3. `grade` and `table` don't check, because they read saved results. Source: user for the skip, orchestrator judgment for the rest.
- Decision: a missing commit of the published history, as in a shallow clone, gets its own text. If Git itself fails, the script still stops with Git's message. Source: orchestrator judgment for the first part, review finding for the second.
- Decision: the script's help says where the cases were recorded and how to record a new one. Source: user.
- Evidence: in a fresh clone from GitHub, question A names the missing case and plans 28 model runs, and question D plans 18. With only that case chosen, the script ends with exit code 3 and creates nothing, with and without `--go`. Before the change, the same clone stopped with Git's error. In the checkout that has the ref, A still plans 32 and D 18.
- Evidence: on stand-ins with `--go`, a run with one missing and one present case skipped the first and finished the four runs of the second.
- Evidence: the review had two rounds. The last one left a point about the help's wording and a comment, and both are corrected.
