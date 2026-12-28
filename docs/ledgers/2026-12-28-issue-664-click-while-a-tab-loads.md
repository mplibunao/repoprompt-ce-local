# Run ledger: a clicked tab keeps its files until they're shown

Request: #664 · Plan: none, the request gave the approach

A clicked tab is in front before the file view shows its files. The next click stored the files of the tab before it in the clicked one.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Store the file view only in the tab that it shows | done | none, written by the orchestrator; pair, one for the review and one for the refactor pass | `fix(workspace): keep a tab's files if I click on while it loads` |

## 1. Store the file view only in the tab that it shows

- Decision: the rule is in `collectComposeTabSnapshot`, which every snapshot uses. During a tab switch, it reads the file view only for the tab that the view was last loaded for (`tabInFileView`). Source: request.
- Decision: the block ends as soon as the tab's files are shown, not at the end of the switch. The switch also covers a full token recount, and files selected during that time would be lost if I left the tab then. Source: orchestrator judgment.
- Decision: the rule applies only while a switch is running. An outdated `tabInFileView` can't keep a tab from storing its files later. Source: orchestrator judgment.
- Decision: the load after a merge or a failed start no longer repeats after a second click on the tab, because the new rule protects the tab until the second load is done. The mark `tabToLoad` stays for the time before a load starts. Source: request.
- Decision: #654 keeps a limit. A file selected after another window's save has arrived, but before its files are shown, can be lost. One more check right before the files are applied would leave most of that time open, because looking up the files comes after it. The mirror also serves the MCP tools, where a skipped update would drop files that an agent has just added. Source: review finding on #654, orchestrator judgment.
- Decision: each load of a tab has an ID, and after every wait it checks that it's still the newest one before it changes files, folders, parts of files or code maps. A click can't cancel every load, such as the one after closing a tab. Only the load of a tab takes over. An update from the MCP tools doesn't, because it could stop a tab load with its folders half open. Source: review finding.
- Decision: a tab with a mark for a load after a merge or a failed start also counts as shown once its files are there. A file selected during its token count is stored. Source: review finding on #647.
- Decision: if one of the tab's files isn't found, the tab doesn't count as shown until the load is over. Otherwise the shorter list replaces the stored one while the tokens are still being counted. Source: a failed run of an existing recovery test, orchestrator judgment.
- Decision: the end of a folder sync applies the stored selection of the tab in front once more. Files in a new folder couldn't be found before that. Source: review finding on #654.
- Decision: a view chosen while the tab loads isn't stored if the tab is left before the load ends. Source: review finding, declined, because the proposed rule would store the wrong tab's view after a merge.
- Evidence: without the change it checks, each new test fails, and so does the stricter recovery test. With the change, 298 tests passed in the 13 suites closest to it, along with lint and the `RepoPrompt` build. The closed-tab test from #647, which used to fail now and then because of its setup, passed 100 times in a row.
- Deferred: the live check in the debug app.
