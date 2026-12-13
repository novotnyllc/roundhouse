# Using Roundhouse

[Install the plugin](../README.md#install) for Codex or Claude Code, or
try the local example from a checkout of this repository. Inventory works on
one machine. A shared store is optional.

## Check one machine

On macOS, Linux or WSL, use Bash and `jq`. If you already have a
`roundhouse` launcher on your path, set `CLI=roundhouse`. From the root
of this repository you can use the bundled CLI directly.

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

Validation succeeds silently. Look for a row like this in the rendered
table, with your own hostname in the last column.

```text
HOST   KIND  ID     STATUS   SUMMARY
local  host  local  present  laptop
```

An `unavailable` privilege broker is expected on a machine without one.
An exit code of 2 from `collect` means partial results. Replace
`render -` with `render --format json -` to inspect each record’s
`errors`. Keep that output private. For a missing or invalid file, check
the path, JSON and file permissions. Collection requires a regular file
you own, with no symlink and no group or world write access.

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
Add office-mac as build-mac
with Roundhouse. Show me the
config and prerequisites
before making changes.
Skip shared sync for now.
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
[Transport options](agents/transports.md) explain which checks each route
supports.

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
covers schedules, reviews and recovery. For repository changes, start with
[the contributor instructions](../AGENTS.md).
