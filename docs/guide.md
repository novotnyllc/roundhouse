# Using Roundhouse

[Install the plugin](../README.md#install) for Codex or Claude Code, or
try the local example from a checkout of this repository. Inventory works on
one machine with no shared store, SSH setup, or scheduler.

The first check below answers a small question. Can Roundhouse collect and
validate a snapshot of this computer? Later, check whether another machine
can test a specific commit or find out why an update is on hold.

[Use Roundhouse with Railyard](https://railyard.express/start/) when an
agent should choose a suitable host for work you have authorized.

## Check one machine

On macOS, Linux or WSL, use Bash and `jq`. If `roundhouse` is on your
`PATH`, set `CLI=roundhouse`. Otherwise choose **one** option below.
Keep the same shell open for the inventory.

**Codex.** Find the enabled plugin’s version and check the standard cache
location. This example uses the output of Codex CLI 0.180.0.

```sh
CLI=
version=$(codex plugin list --marketplace novotnyllc --json |
  jq -er '.installed[] | select(.pluginId == "roundhouse@novotnyllc" and .enabled) | .version') &&
CLI="${CODEX_HOME:-$HOME/.codex}/plugins/cache/novotnyllc/roundhouse/$version/scripts/roundhouse" &&
test -x "$CLI" && printf '%s\n' "$CLI"
```

**Claude Code.** Ask the client for the enabled plugin’s install path.

```sh
CLI=$(claude plugin list --json |
  jq -er '.[] | select(.id == "roundhouse@novotnyllc" and .enabled) | .installPath + "/scripts/roundhouse"') &&
test -x "$CLI" && printf '%s\n' "$CLI"
```

If the lookup fails or prints no path, stop and check the [installation](../README.md#install).
For a custom cache, ask your client for the active plugin directory and
set `CLI` to its `scripts/roundhouse` executable.

**Source checkout.** From the root of this repository, use the bundled CLI.

```sh
CLI=./plugins/roundhouse/scripts/roundhouse
```

Create a temporary configuration for just this example. Change `macos`
to `linux` or `wsl` as appropriate. The subshell keeps your regular
fleet configuration in effect after the example finishes.

```sh
(
  set -e -o pipefail
  demo=$(mktemp)
  trap 'rm -f "$demo"' EXIT
  export ROUNDHOUSE_CONFIG=$demo
  cat > "$ROUNDHOUSE_CONFIG" <<'JSON'
{
  "version": 1,
  "machines": {
    "local": {
      "platform": "macos",
      "transport": "local"
    }
  }
}
JSON
  "$CLI" validate-config
  "$CLI" collect --target local \
    --section host | "$CLI" render -
)
```

Validation succeeds silently. A successful report looks like this example,
with your hostname in the summary column and tab-separated fields.

```text
HOST   KIND              ID         STATUS       SUMMARY
local  host              local      present      <your-hostname>
local  operation         collect    present
local  privilege_broker  readiness  unavailable
local  snapshot          snapshot   present
```

An `unavailable` privilege broker is expected on a machine without one.
To inspect installed agent tools as well, add `--section agents` to the
`collect` command. Compare each plugin with the listing for its own client.
Claude Code can list built-in plugins even in a fresh configuration.

An exit code of 2 from `collect` means partial results. Replace
`render -` with `render --format json -` to inspect each record’s
`errors`. To save a snapshot, replace the pipe and render step with
`--output host.jsonl` in a private directory. Use a new filename and verify
it with `"$CLI" validate host.jsonl`. Keep snapshots private because they
can identify machines and projects. For a missing or invalid file, check the
path, JSON and file permissions. Collection requires a regular file you own,
with no symlink and no group or world write access.

For regular use, Roundhouse reads `ROUNDHOUSE_CONFIG` first, then
`${XDG_CONFIG_HOME:-$HOME/.config}/roundhouse/config.json`.
The [configuration guide](https://railyard.express/roundhouse/configuration/)
and [example config](../plugins/roundhouse/config.example.json) cover
projects, groups and remote hosts. Use the example as a reference and
keep only entries that describe your machines.

## Add a remote Mac

Start with an SSH alias that already works from this computer. Replace
`office-mac` below with that alias. The fleet name `build-mac` is what
you’ll use in later requests.

```text
Use Roundhouse to plan adding office-mac as build-mac.
Show the config and prerequisites. Skip shared sync.
Stop before making changes.
```

[The fleet-hosts skill](../plugins/roundhouse/skills/fleet-hosts/SKILL.md) checks the
connection, confirms the hostname and user, and asks before changing
the configuration or installing tools. Ask for a readiness report
that calls out anything deferred.

## Check a specific task

Run the preflight with the machine name from your regular `config.json`.
Without a name the command checks every configured host.

```sh
"$CLI" fleet-readiness build-mac
```

Read the rows before relying on the exit status.

- **`ok`** describes one prerequisite, such as tools or SSH configuration.
  The preflight checks for a `roundhouse` launcher on the target’s path
  even when you run the script directly.
- **`FINDING`** makes the preflight exit 1. For example, a local
  `remote-posture` finding means Roundhouse couldn’t confirm a verified
  private store remote for the configured URL. Inventory still works
  without a store.
- **`PENDING`** on `privilege-lane` alone allows ordinary work to proceed.
  On Linux and WSL, privileged apt actions need separate enrollment.
  A broken enrollment reports a finding.

**Before syncing over SSH**, verify the private remote on the target
using the [store setup guide](https://railyard.express/start/fleet-bootstrap/).
An SSH host can report `ok` for `remote-posture` even if its store has
no `origin` remote.

For a job decision, ask the [readiness skill](../plugins/roundhouse/skills/fleet-readiness/SKILL.md)
to check the required repository, tools, login and transport. A clean
checkout at the wrong commit can still pass the CLI preflight. For
native Windows, ask for Windows evidence even when connecting through WSL.
For [Codex remote-control](https://railyard.express/integrations/codex-remote-control/)
hosts, CLI preflight emits findings because readiness requires
controller-side evidence. [Transport options](agents/transports.md) explain
which checks each route supports.

## Trace a held update

On a host enrolled in a [shared store](https://railyard.express/roundhouse/store/),
start with the local health report and open fleet alerts.

```sh
"$CLI" fleet-doctor
"$CLI" fleet-pending
```

To understand why one machine wants a different package, substitute
a configured host and an item ID in `category.name` form.

```sh
"$CLI" fleet-explain build-mac \
  packages.tmux
```

Look for `<- wins` beside the file that set the effective value.
In this example, the host disables a package the fleet enables.

```text
packages.tmux = "disabled"

fleet.yaml           "enabled"
hosts/build-mac.yaml "disabled" <- wins
```

The fleet default applies first, then the OS, the host’s groups in order and
finally the host override. An item with `<no opinion>` has no setting in
those layers. Compare that value with inventory and the alert reason before
requesting a change. An installed plugin may still need hook approval.

For missing standalone skills, Roundhouse uses npm’s `npx` to run
skills.sh with an explicit selection. Without that manager the install
stays on hold. Existing skills and their update metadata stay in place.

[Operate a fleet](https://railyard.express/roundhouse/operating/)
covers schedules, reviews and recovery.

## Boundaries and recovery

- **Approving changes** — Inventory and the CLI preflight leave host
  configuration in place. Shared store enrollment, `fleet-schedule install`, and
  privileged lanes (`privilege-enroll`) each require a separate explicit
  request.
- **Host boundaries** — Each OS and harness boundary requires its own
  evidence. WSL results never substitute for native Windows proof, SSH
  reachability never proves agent access or permission to dispatch, and
  fleet membership grants no authority to transfer data or run work.
- **Codex remote-control task lifecycle** — Completed visible tasks stay
  resumable. Task archival, worktree cleanup, and task deletion are
  separate actions. Authorize each explicitly if needed.
  See the [remote-control contract](../plugins/roundhouse/references/codex-remote-control.md).
- **Stop scheduled updates** — Check `"$CLI" fleet-schedule status`.
  Remove Roundhouse-managed jobs with `"$CLI" fleet-schedule uninstall`.
  If the host uses `"scheduler": "external"`, stop the routine or supervisor
  that runs `fleet-run` separately. Uninstalling jobs leaves it running.
- **Undo an update** — Stopping a schedule leaves previous changes in place.
  [Rollback](../plugins/roundhouse/skills/fleet-agents/SKILL.md#rollback)
  sends a signed revert through review. It changes the desired settings.
  For instance, reverting a hook setting cannot undo what the hook already
  did. See [Operating](https://railyard.express/roundhouse/operating/)
  for held changes and [Store recovery](https://railyard.express/roundhouse/store-recovery/)
  for renewal, changes of authority and recovery checkpoints.

For repository changes, start with [the contributor instructions](../AGENTS.md).
