# Roundhouse

<img src="docs/assets/roundhouse.png" alt="" width="80" align="right"/>

**Find out which machines can run your agent work and what’s missing.**

Roundhouse is a plugin for Codex and Claude Code. Check one laptop, compare
plugins across machines, or keep a whole fleet in sync. Use it on its own or
with [Railyard](https://railyard.express/), which decides where
to run the work.

[Try a local inventory](docs/guide.md#check-one-machine) ·
[Add a remote Mac](docs/guide.md#add-a-remote-mac) ·
[Read the Roundhouse guide](https://railyard.express/roundhouse/)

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
`roundhouse@novotnyllc`. Then open a new session.

## Start with a report

```text
Use Roundhouse here. List my
plugins or show me a proposed
config if I need one.
Don't change anything.
```

A first inventory needs no shared store. Once you have a second machine,
use its configured name to ask a more specific question.

```text
Can build-mac test this SHA?
Check the repo, tools and
login. Show me any blockers.
Don't run tests or make edits.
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

## License

MIT — see [LICENSE](LICENSE), which preserves the upstream copyright notice
for the `remote-mac` and `ssh-doctor` skills adapted from
`steipete/agent-scripts` (MIT). Incorporations are itemized in
[THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).
