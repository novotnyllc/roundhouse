# Charter and boundaries

Roundhouse administers the operator’s machines and reports which prerequisites
they meet. It works independently of a dispatcher.

## Belongs here

- **Readiness** — `fleet-readiness` combines inventory, project, agent and
  authentication evidence for a requested task. The CLI preflight is one
  input to [that assessment](../guide.md#check-a-specific-task).
- **Host lifecycle** — `fleet-hosts` adds, restores or removes one machine.
  Shared store enrollment and certificate-based transport are separate
  choices. `railyard:setup` can call this skill during onboarding.
- **Inventory and parity** — `fleet-inventory` takes read-only snapshots.
  `fleet-agents` manages runtimes, plugins, skills and desired state.
  `fleet-projects` checks repositories and saved projects. `fleet-auth`
  checks authentication artifacts and native sessions.
- **Updates** — `fleet-update` handles packages, Node and update schedules.
  [Agent Utilities](https://github.com/novotnyllc/agent-utilities) provides
  optional integrations such as `fleet-chezmoi` and `one-password`.
- **Connections** — `remote-mac` and `ssh-doctor` handle remote administration
  and diagnosis. See [transports and privileged lanes](transports.md).
  `mcp-shim` connects Codex and Claude Code to desktop MCP servers that
  may go offline when an app closes.

## Belongs elsewhere

[Railyard](https://railyard.express/) owns work placement, [engineering
delivery](https://railyard.express/delivery/), ongoing product management
([Manage](https://railyard.express/skills/manage/)), model selection and review
gates. Its orchestrator uses Roundhouse to check candidate hosts before
dispatch. Fleet membership alone grants no authority to transfer data or run
work, and [Codex remote-control](https://railyard.express/integrations/codex-remote-control/)
task archival, worktree cleanup, and deletion remain separate explicit grants.

Use each tool’s own manager to install or change it. Keep general-purpose
craft skills (such as those in [Agent Utilities](https://github.com/novotnyllc/agent-utilities))
outside Roundhouse.
