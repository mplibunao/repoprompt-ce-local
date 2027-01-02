# The Antigravity Oracle works as a full agent in the project folder, and RepoPrompt approves each request once

Status: accepted, 2027-01-02
Sources: `docs/ledgers/2027-01-01-port-1765-antigravity-oracle.md`

## Context

An Oracle answers one question from a packed context: instructions, file map, selected files and diff. When Context Builder misses a file, an Oracle that can't read the project has no way to correct that.

Upstream's Antigravity Oracle (upstream PR 1765 and later changes) starts `agy acp` in an empty folder, tells the model not to use tools, and cancels the run at the first permission request. Google's terms for Antigravity permit running the unmodified agent through its supported interfaces, and prohibit using it as a bare inference service. `agy acp` is a supported interface. A text-only Oracle, with the agent's tools switched off by an instruction, is closer to the use the terms prohibit.

`agy` 1.6.4 starts in its mode `default`, which asks before commands, edits, and reads outside its folders. It offers a one-time and a lasting approval. After a refused request it ends the turn without an answer. Its `--sandbox` option made every command fail on the development Mac, because the sandbox refused to start the shell.

## Decision

- The Antigravity Oracle is a full agent in the project folder. RepoPrompt starts `agy acp` in the working folder, with `--add-dir` for each further folder, and `agy` uses its own prompt and tools. RepoPrompt adds no sandbox and no limits of its own. The project note in the prompt says what the call is for, and that the Oracle tries a change in a copy of its own, in a temporary folder or a Git worktree, and removes it afterwards.
- `agy` stays in its mode `default`, and RepoPrompt approves each request once. RepoPrompt passes no skip-permissions flag. This follows T3 Code. A one-time approval changes nothing in the user's `agy` settings.
- What an Oracle may do is a level, decided per Oracle by `OracleAccessLevel.level(for:)`: packed context only, or full agent. Antigravity has only the full-agent level. Every other provider keeps answering from the packed context.

## Alternatives considered

- Upstream's text-only form: it leaves the project alone, but the Oracle can't correct its context, and the form is closer to the use that Google's terms prohibit.
- A read-only rule for `agy`'s requests: it was built and removed before any commit. Deciding safely which commands only read needs a parser that every shell reads the same way, and each refusal ends the turn without an answer.
- `agy`'s skip-permissions flag, which upstream's Agent Mode passes at Full Access: requests would no longer reach RepoPrompt at all.
- `--sandbox`: every command failed under it on the development Mac.

## Consequences

The Oracle can change the project. It runs commands, tests, and builds there without asking the user, and only the prompt tells it to try a change in a copy of its own. `agy` also runs the hooks that a project defines, as Google documents. It loads the MCP servers of the user's own configuration by itself, and their requests are approved like all others. The settings card and `docs/architecture/provider-plugins.md` therefore advise against using this Oracle on a branch you don't trust.

Each question starts its own `agy` process and waits for it to start.

Revisit this when Google documents a read-only mode for ACP, or when a setting per Oracle offers other providers the full-agent level.
