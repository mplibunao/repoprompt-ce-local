# Run ledger: a switch for the additional Oracles

Request: #608 for the hints, and a request without an issue for the switch · Plan: `608-additional-oracles-switch-2026-12-28.md`, a local working file

A new Oracle conversation asks the primary Oracle and every model in the list of additional Oracles. Until now, the only way to stop the additional ones was to empty the list, for example when an allowance is used up. The run adds a switch, on by default. While it's off, the list stays and a new conversation asks only the primary. The run also adds hints in Agent Models, Model Presets and the `Models` popover that a Model Preset keeps the additional Oracles from answering agents.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. The switch and the hints | done | none, written by the orchestrator; design, for the critique of the plan; pair, one for the review and one for the refactor pass | `feat(oracle): add a switch for the additional Oracles` |

## 1. The switch and the hints

- Decision: `additionalOraclesEnabled` is a field of `AgentModelsSettingsProfile`, beside the list, so it's global or a workspace's own, as the list is. Emptying the list and keeping a copy would store one fact twice. Source: approved plan.
- Decision: no higher schema version for the settings file. An older build ignores the field and drops it on its next save, so the additional Oracles answer again there. With a higher version it would refuse the whole file. Source: approved plan.
- Decision: a request that names additional Oracles while they're off fails before anything is sent. An empty list is fine. Source: request.
- Decision: a conversation that already has several Oracles keeps asking all of them while the switch is off. Source: request.
- Decision: the primary Oracle is the same with the switch on and off. `oracle_send` takes it from the profile whenever a list exists, so the code checks the list there and not the switch. Source: approved plan.
- Decision: a second place for the switch in the `Models` popover of Agent Mode, shown only while the list isn't empty. It changes the profile that applies to the shown workspace. Source: approved plan.
- Decision: the hints say that the additional Oracles don't answer agents, because a Plan or Review that a person starts in Context Builder doesn't use presets and still asks every Oracle. Source: approved plan.
- Decision: the hint in Model Presets disappears while the Setup Wizard hides the presets, because the additional Oracles answer then. Source: review finding.
- Decision: the descriptions of the `additional_oracles` parameters don't mention the switch. They say "Omit for all of them", which isn't true while the switch is off or a Model Preset applies. Every client would pay for the exceptions in each `tools/list`, and `oracle_utils` with `op: "models"` shows both states. Source: approved plan, with the reason corrected by the plan's critique.
- Evidence: with the switch saved but ignored, the tests of every way to start a conversation fail. With a write of the whole profile that forgets it, the tests of saving, Settings, the popover and `app_settings` fail. With the change, all 253 tests pass in the seven suites closest to it. Lint, guardrails and the builds of `RepoPrompt` and `repoprompt-mcp` pass.
- Deferred: the live check in the debug app. Nobody has seen the switch, the checkbox and the hints on screen.
