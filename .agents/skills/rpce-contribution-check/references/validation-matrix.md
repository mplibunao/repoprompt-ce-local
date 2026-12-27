# RepoPrompt CE contribution validation matrix

Use this after the mandatory safety preflight when the touched boundary needs focused, PR-ready, release, or live-app evidence.

## Mandatory safety gates

| Gate | Required command / evidence |
| --- | --- |
| Before every commit | `.agents/skills/rpce-contribution-check/scripts/preflight.sh commit` runs whitespace checks, a redacted staged-index secret scan, and `make guardrails`. Rerun after any staging change. |
| Before every push | `.agents/skills/rpce-contribution-check/scripts/preflight.sh push` reruns commit safety, requires a clean working tree apart from untracked plans in `docs/plans/`, prints the current-branch outgoing range, and runs a redacted outgoing-range secret scan. |
| Before a candidate lands | `.agents/skills/rpce-contribution-check/scripts/preflight.sh candidate` on the candidate branch. [Candidate validation](../SKILL.md#candidate-validation) lists what it runs and the debug-app checks it prints. |

Default `push` is a safety gate. It does not run heavyweight lint, test, provider, conductor, product-build, or full Xcode workspace validation lanes. Run focused commands during iteration, and run `.agents/skills/rpce-contribution-check/scripts/preflight.sh pr-ready` when a computed-outgoing-range path-selected local PR-ready pass is required. Conductor-coordinated Swift/Xcode-heavy lanes may report `global-wait` while another worktree holds the per-user heavy slot; wait on the conductor ticket instead of bypassing the daemon or starting redundant heavy jobs.

After timing initialization, `pr-ready` makes a best-effort attempt to write a local schema-v1 timing receipt under `.build/validation-artifacts/pr-ready/` and print its path on normal success or ordinary failure. The ignored receipt is measurement-only and non-gating: initialization, state-transition, collision, or publication failure is warning-only and cannot change the validation result. Receipt status is authoritative only for normal process completion; signal termination is deliberately not inferred from an exit code, and a receipt produced around HUP/INT/TERM is non-authoritative and may be absent. No receipt is promised for pre-initialization failure, any signal (including SIGKILL), process crash, or power loss. Receipts record UTC timestamps, monotonic elapsed durations, safe commit/range provenance, selection counts and lane IDs, and ordered phase outcomes; the schema-v1 `signal` field remains null. They deliberately exclude repository paths, usernames, remote URLs, changed filenames/path lists, raw commands or output, secret-scan findings, conductor tickets/logs, environment variables, and signing or credential data. `commit`, `push`, and `candidate` do not emit timing receipts, and measurement does not alter validation command execution or the existing HUP/INT/TERM exit traps.

## Focused and PR-ready evidence

| Changed boundary | Focused / PR-ready evidence |
| --- | --- |
| `Scripts/conductor.py`, conductor/preflight control-plane tests, the contribution preflight script or timing helper, or `Makefile` conductor wiring | `make conductor-selftest`; included in `pr-ready` for these paths. |
| Hosted app-test CI runner boundary (`.github/workflows/ci.yml`, `Scripts/ci_app_test_runner.py`, `Scripts/test_ci_app_test_runner.py`) | `make ci-app-test-runner-selftest`; included in `pr-ready` for these paths. Hosted CI follow-up is still required for real macOS runner/process behavior. |
| Swift files | `make dev-format` first, then `make dev-lint`; the lint is included in `pr-ready` for Swift paths. |
| Any source folder under `Sources/`, an app dependency (`Package.swift`, `Package.resolved`, provider package source, `Vendor/Sparkle/`, `Vendor/UniversalCharsetDetection/`), root tests, or the MCP tool-definition snapshot in `docs/spec/` | Use the smallest focused `make dev-test FILTER=<Suite>` during iteration. Full `make dev-test` is the PR-ready/full local lane when required and is included in `pr-ready` for these paths. |
| Provider package source or tests | `make dev-provider-test`; included in `pr-ready` for provider-package paths. |
| `Sources/**` or an app dependency listed above | `make dev-swift-build PRODUCT=RepoPrompt`; included in `pr-ready` for these paths. |
| `Sources/RepoPromptMCP/**`, a source folder it depends on, such as `Sources/RepoPromptShared/**` or `Sources/RepoPromptDomainRuntime/**`, `Package.swift`, or `Package.resolved` | `make dev-swift-build PRODUCT=repoprompt-mcp`; included in `pr-ready` for these paths. |
| Generated Xcode workspace boundary (`Package.swift`, `Package.resolved`, `Makefile`, `Scripts/generate_xcode_workspace.py`, `Scripts/xcode_developer_workflow.sh`, `.github/workflows/xcode-workspace.yml`) | `make xcode-validate`; included in `pr-ready` for these executable/workflow paths. The dedicated hosted `Xcode Workspace Validation` workflow also runs for PR/main path-filtered changes to this boundary. A change to `docs/architecture/xcode-workspace.md` alone needs only guardrails, locally and in hosted CI, unless explicit validation is requested. |
| Packaging, MCP CLI/server, Agent Mode, or running-app-sensitive paths | Record non-disruptive `make dev-smoke` when an already-running CE debug app and installed debug CLI are available; `make dev-smoke-launch` and `make dev-run` launch the debug app beside production. |
| Release-sensitive changes | Run explicit release validation such as `make dev-release-preflight`; use `make dev-release-artifact` only when artifact evidence is required. Release lanes are not part of default `push` or `pr-ready`. |
| Destructive actions reserved by [`AGENTS.md`](../../../../AGENTS.md#commit-preflight) | Obtain explicit user approval immediately before the destructive command; redact secret values from output. |

## Secret hygiene

- Treat obfuscated, encoded, or split credentials as secrets. Do not print their decoded values.
- Use `gitleaks` with `--redact` for materialized staged index blobs and outgoing commits.
- Do not commit working files such as local configuration, prompt exports, daemon logs, or raw provider traces. [`CONTRIBUTING.md`](../../../../CONTRIBUTING.md#plans-and-committed-records) lists them, the records that are committed instead, and how a working document is promoted.
