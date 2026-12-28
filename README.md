# Roundhouse

<img src="docs/assets/roundhouse.png" alt="" width="80" align="right"/>

**Find out which machines can run your agent work and what’s missing.**

Roundhouse is a plugin for Codex and Claude Code. Check one laptop, compare
plugins across machines, or keep a fleet in sync. Use it on its own or with
[Railyard](https://railyard.express/), which coordinates work and delivery.

[Try a local inventory](docs/guide.md#check-one-machine) ·
[Add a remote Mac](docs/guide.md#add-a-remote-mac) ·
[Read the Roundhouse guide](https://railyard.express/roundhouse/)

## Should you use it?

Use it when a command works on your laptop but fails on a build machine.
Compare installed tools, plugins, runtimes and checkouts before changing
either setup. On one machine, start with an inventory. You can leave SSH,
shared storage and scheduled updates for later.

Skip the plugin if your current tools already answer these questions and
you have no need for repeatable reports or remote work.

## How it fits

- [Railyard](https://railyard.express/) coordinates a [delivery](https://railyard.express/delivery/)
  or tracks a product initiative with [Manage](https://railyard.express/skills/manage/).
  It can ask Roundhouse whether a machine is ready before assigning a job.
  [Either plugin works on its own](https://railyard.express/start/).
- [Agent Utilities](https://github.com/novotnyllc/agent-utilities) supplies
  individual tools such as `fleet-chezmoi`, `one-password` and `cleanup-codex`.

## Install

Choose the app you use. If you already have the `novotnyllc` marketplace,
skip the first command.

**Codex**

```sh
codex plugin marketplace add novotnyllc/marketplace
codex plugin add roundhouse@novotnyllc
```

**Claude Code**

```sh
claude plugin marketplace add novotnyllc/marketplace
claude plugin install roundhouse@novotnyllc
```

Check `codex plugin list --json` for `roundhouse` with `installed` and
`enabled` both true, or `claude plugin list` for an enabled
`roundhouse@novotnyllc`. Then open a new session. If the shell can’t find
`roundhouse`, [locate the installed CLI](docs/guide.md#check-one-machine).
You can use it without cloning this repository or editing your `PATH`.

## Start with a report

```text
Use Roundhouse to list the agent plugins on this machine only.
If you need a config, show me a proposal first.
Don't change settings, install anything or contact other hosts.
```

Check the report against the plugin list from installation. If you need a
configuration, [try a temporary one](docs/guide.md#check-one-machine).

For a remote check, open a project at the commit you want to test. Replace
`build-mac` with a configured machine name.

```text
Use Roundhouse to check whether build-mac can test my current commit.
Compare the checkout, tools and login. Show me any blockers.
Do not run tests or make changes.
```

Expect a verdict of **ready**, **not ready** or **unknown**, with evidence
and the next step. For example, a reachable Mac might have the right tools
and a checkout on the wrong commit. The [readiness guide](docs/guide.md#check-a-specific-task)
explains how to tell those cases apart.

## Choose a skill

| I want to… | Use |
| --- | --- |
| Check a host for a specific job | [fleet-readiness](plugins/roundhouse/skills/fleet-readiness/SKILL.md) |
| Add, remove or restore a machine | [fleet-hosts](plugins/roundhouse/skills/fleet-hosts/SKILL.md) |
| Compare snapshots across hosts | [fleet-inventory](plugins/roundhouse/skills/fleet-inventory/SKILL.md) |
| Find missing plugins or duplicate skills | [fleet-agents](plugins/roundhouse/skills/fleet-agents/SKILL.md) |
| Verify a checkout or saved Codex project | [fleet-projects](plugins/roundhouse/skills/fleet-projects/SKILL.md) |
| Find sessions that need a fresh login | [fleet-auth](plugins/roundhouse/skills/fleet-auth/SKILL.md) |
| Plan package or Node updates | [fleet-update](plugins/roundhouse/skills/fleet-update/SKILL.md) |
| Run a check on a remote Mac | [remote-mac](plugins/roundhouse/skills/remote-mac/SKILL.md) |
| Diagnose macOS Remote Login failures | [ssh-doctor](plugins/roundhouse/skills/ssh-doctor/SKILL.md) |
| Reconnect to a desktop app’s MCP server after it reopens | [mcp-shim](plugins/roundhouse/skills/mcp-shim/SKILL.md) |

## Keep machines in sync

[Set up a private store](https://railyard.express/start/fleet-bootstrap/)
to share selected tools and settings. Sync is opt-in for each host. Installing
Roundhouse or running inventory leaves sync off. Once enrolled, a host checks
signed changes, applies eligible updates and records what happened when you
run `fleet-run`. Enable scheduled runs separately with `fleet-schedule install`.
[Trace a held update](docs/guide.md#trace-a-held-update) to see which
setting won and what still needs attention.

## Boundaries and recovery

A readiness check authorizes no repairs or job launches. You decide whether
to enroll a machine, schedule updates or enable privileged work. After a
[Codex remote-control task](https://railyard.express/integrations/codex-remote-control/)
finishes, the task stays available to resume. Archiving it, removing its
worktree and deleting the task each need separate permission.
[See how to stop schedules and recover a store](docs/guide.md#boundaries-and-recovery).

## License

MIT — see [LICENSE](LICENSE), which preserves the upstream copyright notice
for the `remote-mac` and `ssh-doctor` skills adapted from
`steipete/agent-scripts` (MIT). Incorporations are itemized in
[THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).
