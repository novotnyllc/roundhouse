---
name: fleet-update
description: Plan and explicitly apply package updates across Homebrew, APT, winget, global npm packages, and the Node runtime under them. Use for fleet patching, outdated-package reports, manager-specific updates, package or Node version drift, or post-update verification.
---

# Fleet Update

Set `SKILL_DIR` to the absolute directory containing this loaded `SKILL.md` and
`CLI="$SKILL_DIR/../../scripts/roundhouse"`; the shell working directory
is not the skill directory. Resolve exact hosts or groups from the user config
and inventory the package section first.

An explicit update request authorizes the named package work on the
specified hosts. Plan, seal, verify and apply within that scope. A scheduled
run uses only its previously authorized scope. Inspection and planning stop
at a read-only report. Privilege enrollment and manual hook approval each
require separate explicit consent. Execute ordinary CLI operations
directly. The calling workflow owns any model selection or agent dispatch
policy.

- Homebrew: on an update request, refresh metadata (`brew update`) and
  proceed; use `brew outdated --json=v2` for the plan and `brew upgrade` for
  the planned formulae/casks. macOS casks run as the ordinary Homebrew owner through the
  packaged bridge hook so Homebrew retains Caskroom authority. An unprivileged
  app upgrade (including Visual Studio Code when its destination is writable)
  follows Homebrew normally. A cask package that reaches Homebrew's hardcoded
  `sudo` succeeds only when it byte-matches an active exact
  `sealed-cask-payload-v1` enrollment on the optional CA lane; otherwise it
  holds (see "Protected package actions").
- APT — refresh metadata through the authorized privilege route, then plan
  with `apt-get --simulate upgrade`. Use only the supported sealed actions
  below. Autoremove requires its own explicit request.
- WinGet — ordinary upgrades require fresh inventory proving
  `install_scope: "user"` for each exact package. Require a non-elevated
  Windows session and `--scope user` in the sealed command. Hold if the
  executor cannot verify the token, scope, package ID or candidate version.
  Scheduled installs and upgrades also require a non-elevated token and
  user scope. A fresh install requires confirmed absence and `--no-upgrade`.
  Never use `--all` or prompt for elevation. Machine upgrades require
  the separately authorized `winget.upgrade-machine-package.v1` action
  advertised by the Windows SFTP broker for that channel.
- npm (global scope, any platform; list `npm` in the host's
  `package_managers`): the collector reports `npm:<name>` records from
  `npm ls --global --json --depth=0` and `npm outdated --global --json`, each
  carrying the global `prefix` and `node_version` it was observed under. A
  `package-upgrade` argv is exactly `["npm","install","--global",
  "<name>@<candidate_version>"]`, or the package's own updater when the
  configuration declares it under top-level `package_updaters` (for example
  `"npm:@bitkyc08/opencodex": ["ocx", "update"]`) and the snapshot record shows
  `updater_status: "proven"`, meaning `argv[0]` is a bin the installed package
  declares and its global link resolves inside that package. Nothing else
  seals. An updater takes no version, so right before it runs the executor
  asks the registry (`npm view <name> version`) and refuses, running
  nothing, unless `latest` still equals the sealed `candidate_version`. The
  post-state check still requires the installed version to equal it. A
  residual race remains: a release that lands between that check and the
  updater's own resolution installs the newer version, and the apply then
  reports `partial` rather than silently accepting it. Empty `npm outdated`
  output is a failed query (npm prints `{}` itself when nothing is
  outdated), never "all current". npm always runs through the durable npm: fnm's `default` alias first,
  then PATH, then the fixed Homebrew/Linuxbrew/system prefixes, never an
  `fnm_multishells` path, and always with npm's own directory first on PATH so
  the matching `node` owns the install. On native Windows the
  executor resolves the durable npm the same way (fnm's `default` alias
  `npm.cmd` first, then PATH, which is the MSI's npm on a host without fnm)
  and an updater from the prefix that npm reports. npm 12 blocks dependency install scripts unless
  `~/.npmrc` allows them (`allow-scripts[]=<package>`, written in the ini
  array form because `npm config set` rejects it). chezmoi owns that file;
  Roundhouse neither writes nor rewrites it.
- Node runtime (the one runtime Roundhouse owns: the host-default Node under
  the managed npm globals). On POSIX the collector reports `fnm:node` next to
  the npm records: `installed_version` is `fnm default`, `candidate_version`
  the newest published release in that major (`fnm list-remote`), plus
  `installed_versions`, `stale_versions` (installed, not the default),
  `globals` (the default's top-level globals), `globals_unpinnable` (globals
  that cannot be reinstalled by exact registry version: `file:`, `link:`,
  git, no version, as far as npm reports a source) and `switch_hooks_unproven`.
  Known limit: npm 12 reports no install source for most globals, so one
  installed from a non-registry tarball under a published `name@version`
  looks pinnable and a switch replaces it with the registry copy.
  A switch is a `package-upgrade` with `id: "fnm:node"`, argv exactly
  `["fnm","default","<candidate_version>"]`, a `carry` list
  `[{"name","version"}]`, a `hooks` list and a `required` list (both
  `[{"package","argv"}]`), placed before any `npm:*` upgrade in the same plan.
  None of them is chosen; seal-plan derives them with the one carry rule and
  requires the draft to equal it exactly: `carry` is every global the
  snapshot shows installed under the current default at its exact version,
  less what the target Node provides (`npm`, and `corepack` only when the
  target is Node 24 or older; moving 24 to 26 carries an installed corepack); `hooks` is, in carry order, every argv the configuration
  declares under top-level `node_switch_hooks` for the carried packages (for
  example `"npm:@bitkyc08/opencodex": [["ocx", "service"]]`); `required` is
  every `node_switch` hook the store definitions require for a carried
  package, each of which must be in `hooks`. An empty or partial carry, a
  hook mismatch, an unpinnable global, and a host with no store (hook
  requirements unknown) are refused. At apply, the executing host (local or
  the SSH worker) re-derives the carry from its fresh snapshot and requires
  the same carry, hooks and required hooks; no lane reads a store at apply.
  The executor takes the host's Node switch lock, proves each hook bin under
  the current prefix, and STAGES the new version before anything live
  moves: `fnm install`, the new version's npm brought up to the host's if
  older, one exact `npm install --global a@x b@y …` into the new prefix
  through its own npm, anything else left in a previously used prefix
  uninstalled (bundled npm/corepack excepted), and the set verified as
  exactly the carry at its versions. A failure there leaves the default
  untouched. Only then does it RECORD the switch in flight, FLIP `fnm
  default`, verify the default, run each hook by absolute path under the new
  node, verify the default again, and clear the record. Any failure after
  the flip points it back at the old version and the apply reports
  `partial`. Old
  versions are never removed (a service may still run from one); they are
  reported. The sealed lane moves within the current major; a major change is
  a store edit (`runtimes.node`, below). Native Windows has two cases.
- Node on a Windows host migrated to fnm: the collector reports the same
  `fnm:node` record (root from `%FNM_DIR%`, `%APPDATA%\fnm` or
  `%LOCALAPPDATA%\fnm`; default from the `aliases\default` junction; npm
  records from that default's `npm.cmd`), and the same sealed switch runs
  through `apply-interop-plan` in `apply-windows.ps1`, in the user's own
  session, never elevated, with the same carry rule, hooks (projected to
  Windows workers too), in-flight record and post-state. List `npm` in the
  host's `package_managers` so the record is collected. The winget MSI
  (`OpenJS.NodeJS`) may stay installed; its record then shows `shadowed_by:
  "fnm:node"`, `managed: false`, `update_available: false`, and `seal-plan`
  refuses its upgrade (`hold: Node.js (winget OpenJS.NodeJS) is shadowed by
  fnm …`): never plan one. Migrate a host once, as its own user, from a
  non-elevated PowerShell 7: `pwsh -NoProfile -File
  <plugin>\scripts\apply-windows.ps1 -BootstrapNodeFnm -NodeMajor 26`. It is
  idempotent: fnm user-scope via winget, else the pinned SHA-256-verified
  release; `FNM_DIR`; the newest release in the major carrying every global
  of the MSI's `%APPDATA%\npm` (an fnm default already in the major is left
  as it is; the sealed lane moves it and runs the hooks); the alias first on
  the user PATH. Rerunning
  it also restores a Windows switch left in flight. The machine PATH still
  puts the MSI's `node` first for a bare `node`/`npm` in new sessions;
  global bins and Roundhouse itself use fnm.
- Node on a Windows host without fnm: the MSI rules stand. Its record
  carries the gating `pin` (`winget pin add --id OpenJS.NodeJS --version
  26.*`), `line` and `install_scope` (from the package's HKLM/HKCU uninstall
  registration, never from PATH). Hold ambiguous scope. A machine-scope
  upgrade holds unless readiness advertises the protected
  `winget.upgrade-machine-package.v1` action for that channel. Never trigger
  a UAC prompt.

Present exact host, manager, package, current version, candidate version, and
command. Every `package-upgrade` operation must carry the exact observed
`candidate_version`; sealing refuses a candidate not present in the snapshot,
and the fresh precondition snapshot must still report it. Put those inert
operations in a plan draft and run
`"$CLI" seal-plan DRAFT SNAPSHOT PLAN`. Before apply, verify live host and
platform identity, recapture package inventory, and require
`"$CLI" verify-preconditions PLAN CURRENT-SNAPSHOT` to succeed. This binds
config, plan integrity, and preconditions without executing plan text. Then
execute only the exact argv sealed in the plan. For a local target use `"$CLI" apply-plan PLAN PLAN-ID OUTPUT`; for SSH
use `"$CLI" apply-ssh-plan PLAN PLAN-ID OUTPUT`; for native Windows with a
`wsl_interop_via` sibling use `"$CLI" apply-interop-plan PLAN PLAN-ID OUTPUT`
(winget and npm upgrades and the `fnm:node` switch run through the installed,
verified `apply-windows.ps1`).
Each recaptures trusted preflight and enforces the same executor, identity, manager-command,
fresh-precondition, and semantic post-state checks. If an operation or
postcondition fails, preserve the authoritative partial result emitted when
post-inventory remains available. SSH uses bounded connection/keepalive
timeouts and verifies the configured native hostname/user. Never infer apply
permission from a request to inspect or plan.

Refuse remote mixed plans containing ordinary operations. Never execute an
ordinary step on the controller for a remote target. Seal separate plans for
the target's ordinary executor and the protected broker, refreshing inventory
and preconditions between them. Stop on failure and verify post-state before
continuing.

For Windows, prefer `apply-interop-plan` via the configured WSL sibling.
Use `"$SKILL_DIR/../../references/codex-remote-control.md"` for supported
interactive work. Never substitute WSL package state for native inventory
or use an interactive session to bypass a protected hold. Cleanup and
autoremove require separate explicit requests.

## Unattended schedule

Auto-updating on a schedule uses the OS scheduler calling the CLI — no new
daemon, database, or engine. **There is exactly one owned scheduler
entry per host**: the fast and full job pair that `roundhouse fleet-schedule`
installs, and it runs `roundhouse fleet-run`. Two local runners racing one
plugin cache is the failure this prevents, so a second entry is never
added: the desired-state run **absorbs** the older autoupdate entry rather
than being given one of its own. Marketplace refresh and package updates are
not a separate job — the full cadence does both, on the same convergence that
applies everything else, and the fast cadence also refreshes any plugin
marketplace whose upstream moved, so plugins stay current between full passes
(see `roundhouse:fleet-agents`).

Marketplace convergence compares resolved source bytes with the installed
plugin identity; a same-version SHA change reinstalls, while a matching SHA is
already current.

Scheduled hook approval belongs to the managed automatic path in
`roundhouse fleet-run` on POSIX and `plugins-windows.ps1` on Windows.
Let that path verify the enabled Codex copy's source and installed bytes
against the verified Claude tree and recheck the active identity and hook
hashes when writing trust. Automatic approval only carries existing trust.
Skip absent or disabled Codex copies. Hold never-trusted hooks, changed
third-party hooks and any verification failure. Report the hold and repair
the source or retry managed convergence as appropriate.

Never invoke a bare approval helper from a schedule or as a fallback.
Manual approval requires explicit consent for the current hooks of the
exact plugin on the named host. Follow `roundhouse:fleet-agents` for that
target-local procedure.

The entry drives **two cadences from one owned slot**:

| Cadence | Command | Default | Covers |
| --- | --- | --- | --- |
| Fast | `roundhouse fleet-run --fast` | every 20 min | converge desired state: fetch, review, apply, publish; refresh plugin marketplaces whose upstream moved |
| Full | `roundhouse fleet-run --full` | twice a day | the fast pass plus a refresh of every plugin marketplace, unpinned package updates, re-seed, promotion proposals, and `fleet-doctor` |

The full cadence's package pass also covers npm globals the store declares.
A logical package reaches npm only through a definition with an `npm:` entry
(for example `opencodex: {npm: {name: "@bitkyc08/opencodex", update: [ocx,
update]}}`). npm never applies the default rule, and the system managers do
not guess at a package declared for npm. The pass upgrades only what
`npm outdated` reports behind, to that exact version, through the declared
`update` argv when there is one and `npm install --global <name>@<version>`
otherwise. Store content is written by every synced host, so a definition
alone never introduces a command: the pass runs a definition's `update` only
when this host's own `config.json` declares the identical argv under
`package_updaters`, with the same bin check as the sealed lane. Otherwise it
prints `hold  packages.<name> — npm updater … is not declared identically …`
and skips that package, with no `npm install` fallback. A `version:` pin
installs exactly and is skipped by the update pass, as with winget and APT.
The fast pass installs an enabled npm global that is missing, then requires
`npm ls` to list it (at the pinned version when there is one) before it
journals `applied`. A host without a durable npm holds the item.

The Node runtime under those globals is desired state too, in its own
category, `runtimes`, with exactly one item:

```yaml
# fleet.yaml: the fleet line, the newest release in major 26
runtimes:
  node: {major: 26}
# hosts/<name>.yaml: a per-host override, by ordinary layering
runtimes:
  node: {major: 24}          # or {version: "26.7.0"}: an exact pin
```

`major:` is the normal form: fnm never moves within a major on its own, so
the full cadence does, to the newest published release in that major. An
exact `version:` pins, like a package `version:`, and the full cadence then
only restores it after a drift (a host that must drop a fleet pin sets
`version: null`). The reviewed apply (fast cadence, on a new or changed value)
switches only when the default is outside the major or is not the pin. One
rule governs every lane: a switch carries every global installed under the
current default at its exact version (less what the target Node provides:
`npm`, and `corepack` only on Node 24 and older), then runs post-switch
hooks. It never adds a
package and never leaves an installed one behind, whatever the store says
about it (disabled, renamed, held); a global it cannot reinstall by exact
registry version (`file:`, `link:`, git) holds the switch by name. The
carry is installed and verified in the new Node's own prefix before the
default moves, so a failed carry never touches the live default; the npm
that installs it is upgraded first if the host's global npm is newer than
the one the new Node bundles. The move itself is recorded in flight
(`~/.local/state/roundhouse/node-switch-inflight.json`, a fixed path whatever
`XDG_STATE_HOME` says) until it verifies or its restore does, and one lock
covers every switch and every recovery, so a run never rolls back a switch
that is still running (it holds the item instead). A record left by a crash
is rolled back by the next run (that run holds the item). One that cannot be
rolled back reports the default as unverified, alerts
`node-runtime-unverified`, and refuses every npm mutation (the full pass's
npm step, fast-pass npm installs, sealed `npm:*` upgrades) until it is
resolved. When the old version is gone for good, set a working default
(`fnm default <version>`) and run `roundhouse node-switch-clear`: it clears
the record (and any hook backoff) only if no switch is running and the
current default verifies. A post-switch hook that fails restores the old
default, and the reviewed apply then defers that exact attempt instead of
flipping again every fast pass; the full cadence retries it, even in a run
whose apply loop just deferred it. An npm install deferred by a switch in
flight alerts `package-deferred`, not `package-hold`. A `runtimes.node` hold of any kind also
alerts (`alerts/<host>/runtime-hold--runtimes.node.yaml`), so a persistent hold is visible.
These three alerts are conditions: each clears itself on the first pass that
checks the item and finds the hold, the deferral or the in-flight record gone.
Hooks a definition requires are sealed from the sealing host's config; a
hook only the target host declares cannot ride a plan sealed elsewhere (the
target refuses it), so such a host converges through its scheduled run. `fleet-seed` never seeds `packages.node` or
`runtimes.node` from the runtime record, nor a package from an `npm:*`
record (npm manages only through an `npm:` definition). A definition may require hooks with
`node_switch:` on its npm entry (`opencodex: {npm: {name:
"@bitkyc08/opencodex", update: [ocx, update], node_switch: [[ocx,
service]]}}`), but only this host's `config.json` `node_switch_hooks`
introduces a command: every hook a definition requires for a carried
package must be declared there identically, or the switch prints `hold
runtimes.node — npm:<name> requires node_switch hook …` and changes nothing.
The host may declare further host-only hooks (a WSL-only shim reinstall,
say); those run too. What the new Node provides, and older Node versions
(never removed), are reported as `note` lines. `runtimes.node: disabled` stops managing the
runtime. Only fnm is a runtime source; DSC never runs on native Windows, whose
fnm Node converges only through the sealed lane above (seal the `fnm:node`
switch for the Windows target; a Windows switch left in flight is restored by
rerunning the bootstrap). Add `runtimes:` to the
store only once every host runs a Roundhouse that knows the category (0.9.30
or later): an older host holds everything on an unknown category.

Both intervals are jittered from the host **name**, so the fleet does not
re-synchronise on the same minute; the interval keys live in the store's
policy block, not on the machine being governed.

The calling workflow installs the entry on request, on the host itself, after
`roundhouse launcher-install` (the jobs run that `~/.local/bin/roundhouse`
shim):

```bash
roundhouse fleet-schedule install     # write and load both jobs; idempotent
roundhouse fleet-schedule status      # installed / enabled / loaded, definition matches or differs
roundhouse fleet-schedule uninstall   # unload and remove both
```

`install` and `uninstall` are mutations, so they ride the **sealed-plan
pipeline** like `launcher-install` (they need the mutation configuration and
one local machine whose `expected_hostname`/`expected_user` are this host's).
The collector observes the jobs (an `agent_artifact roundhouse:schedule`
record: every definition file's sha256 or its absence, each job's
loaded/disabled or enabled/active state, the superseded entries); the plan
lists the exact files to write, keep, remove or absorb (each written file with
its rendered sha256) and the exact `launchctl`/`systemctl --user` commands, in
order, and is sealed with that record as its precondition. `apply-plan`
re-collects and refuses if anything changed since the seal — a job disabled or
a definition edited in between gets a refusal, not a surprise — then runs only
those steps (a definition only while it still renders to the sealed digest, a
command only when it names this host's own jobs), checks every written file is
at its sealed digest and every removed one is gone, and `status` must then
report the result. `status` is read-only and unsealed. One `install` or
`uninstall` runs at a time: each holds the schedule lock
(`store.run/schedule.lock`) from its first look at the jobs to its last
bookkeeping write, and a second one exits 75 having changed nothing (a lock
whose holder died is taken over). A HUP, INT or TERM never leaves an
`uninstall` with the jobs gone and the opt-out unwritten: once the sealed step
has begun the signal is held, the opt-out is recorded whenever `status` then
shows both jobs gone and let go, and the command exits with the signal. On
Linux, lingering is
checked before anything is planned: without it `install` exits 75 with the
`loginctl enable-linger` fix and writes nothing.

`install` matches a job that already exists: an identical definition is left
alone (not rewritten, not reloaded); a differing one is reported by path
(never by content — a hand-added environment variable may be a secret), then
replaced and reloaded. **Absorb, never duplicate**: if
`com.novotnyllc.roundhouse.autoupdate` or the older one-plist
`com.novotnyllc.roundhouse.fleet` (or a systemd/Task Scheduler equivalent)
exists, unload it and set it aside (renamed `.absorbed`, never deleted) in the
same step that installs the fleet entry; `install` does this for both macOS
labels. A superseded job launchd still holds must unload: if the `bootout`
fails, `install` fails and reports nothing absorbed, and the next `install`
unloads it even though its plist was already set aside. A replaced definition that differed is kept as `.replaced`, and one
`uninstall` removes as `.removed`; a backup that cannot be made stops the step.
`uninstall` unloads a job the scheduler still holds before it removes the file,
and is not done until the scheduler has let go of it. A scheduler this session
cannot reach (no GUI domain over SSH, or a systemd user manager that runs but
cannot be asked) may still hold the job, so `uninstall` refuses with 75 there,
even when the definitions were deleted by hand but the job was last seen
loaded or disabled (that memory is kept until a scheduler is seen to have let
go). With no systemd user manager running at all (WSL without systemd, say),
nothing holds the timer but its `timers.target.wants` link on disk, which the
sealed plan removes with the units. It also opts the host
out of triggers: after `uninstall`, a trigger or peer nudge only stamps and
starts no pass until `install` runs again. A host carrying both
is the exact double-runner this rule exists to prevent. `install` is also the only thing that enables a job: a scheduled pass
never re-enables one an operator disabled, it raises a `schedule-disabled`
alert (and `schedule-missing` for a job that disappeared) instead.

The shape per platform; macOS and Linux run the same two commands, and native Windows runs neither:

Both intervals come from the same policy the run reads
(`fast_interval_minutes` ± `fast_jitter_minutes`, `cadence_hours` ±
`jitter_minutes`; 20 ± 5 min and 12 h ± 90 min by default), with the offset
seeded from the host name, so each host's jobs fire on their own stable
minute. Re-run `install` after changing those keys: until it runs, every pass
raises a `schedule-drift` alert for each job whose definition no longer
matches.

- **macOS** — two per-user launchd agents (launchd cannot run two commands
  from one), `~/Library/LaunchAgents/com.novotnyllc.roundhouse.fleet-fast.plist`
  and `com.novotnyllc.roundhouse.fleet-full.plist`, each a `StartInterval`
  job running
  `/bin/zsh -lc 'exec "$HOME/.local/bin/roundhouse" fleet-run --fast|--full'`
  and logging to `~/Library/Logs/roundhouse-fleet-fast.log` /
  `roundhouse-fleet-full.log`. Over SSH with nobody logged in at the console
  there is no GUI domain to load into; the agents load at the next login.
- **Linux** — a systemd **user** timer pair, each timer with its oneshot
  service, `roundhouse-fleet-fast.timer` and `roundhouse-fleet-full.timer`, on
  `OnBootSec`/`OnUnitActiveSec` monotonic intervals, so a laptop that was
  asleep resumes its cadence at wake rather than storming. The user manager
  must linger (`loginctl enable-linger`) for the timers to outlive a login
  session — `install` checks that first, exits 75 and names the fix, and
  writes nothing — and WSL needs systemd enabled (an unreachable user manager
  is its own diagnostic). A job is its timer AND its service: either one
  missing is a missing job, and `status` compares both. A replaced unit runs
  only once the user manager reloads it, so `install`'s `daemon-reload` is a
  required step, and an `install` that finds the manager still on an older
  copy (`NeedDaemonReload`) reloads it and restarts the timers.
- **Windows** — no **per-user** scheduled task runs `fleet-run` natively.
  Roundhouse has no native Windows runtime (the CLI is Bash, the store is a
  jj repository), so a Task Scheduler entry there would have nothing to run,
  and `fleet-schedule` on native Windows exits 69 and says so. A Windows
  machine with a WSL distribution is scheduled by that distribution's systemd
  timer pair; its native side changes only through the interop lane
  (`collect` / `apply-interop-plan`). On the WSL side, `fleet-schedule status`
  and `install` also read the native Task Scheduler over interop, as the
  logged-in user and unelevated, of the Windows machine the WSL side's own
  config names: the one `platform: windows` entry whose `wsl_interop_via` is
  that host's `local` WSL entry. Every request carries that entry's
  `expected_hostname` and `expected_user`, and a session that is not it is
  refused. With no such entry the native half is reported as not inspected
  and skipped; the timers still install. `status` lists every `Roundhouse*` task by
  class (the privilege lane's `RoundhouseBrokerV1`/`RoundhouseProfileV1`,
  obsolete one-shot release-gate tasks named `Roundhouse-<word>-<32 hex>`
  with no trigger, or unknown, under any bounded name in a `\Roundhouse*`
  folder), and `install` removes only the obsolete one-shot tasks, each bound
  to its sealed definition digest, checked again after its definition is kept
  under `%LOCALAPPDATA%\Roundhouse\schedule-removed\` (in the UTF-16 its XML
  declares). Unknown tasks are reported and never changed. A native removal
  that does not happen leaves the apply partial; if the Task Scheduler
  refuses the interop session ("Access is denied"), `install` still installs
  the timers, exits 75, and names the `Unregister-ScheduledTask` command to
  run from the user's own desktop session.
- **Windows plugin currency** — the one native task `install` registers is
  `\RoundhousePluginCurrency`: per-user, unelevated, no window, every 20
  minutes, stopped after 15. It runs a content-addressed copy of this
  version's `scripts/plugins-windows.ps1` and hook helper under
  `%LOCALAPPDATA%\Roundhouse\plugin-currency\bundles\`, and each `install`
  that ships new bytes re-points it. Each run, inside a 13-minute bound:
  `claude plugin marketplace update` then `claude plugin update ID --scope
  user` for every installed user-scope plugin (never an install, enable or
  removal); Codex's own Git-marketplace sync (`codex-plugin-hooks.mjs sync`);
  `codex plugin add` for every enabled Codex copy whose source SHA is not its
  catalog's (Codex reinstalls only when a clone moves, so a clone already at
  the latest revision can still hold an old copy); byte-verified hook
  approval for the fleet's own `novotnyllc` plugins under the POSIX run's
  verified-identity contract; and a status file that `fleet-schedule status`
  reports. Third-party hooks that change upstream stay untrusted until the
  operator approves them, as Codex leaves them. Node is resolved PATH first,
  then Codex's bundled runtime
  (`%USERPROFILE%\.cache\codex-runtimes\codex-primary-runtime\dependencies\node\bin\node.exe`),
  then Claude's bundled Node as a last fallback. If none is available, the
  Windows hook helper exits 69 and reports all three probes (`PATH node`,
  `CODEX-BUNDLED node`, `Claude-bundled node`). Install Node on the Windows
  PATH or repair Codex to restore its bundled `node.exe`. For
  WSL interop recovery through a configured `wsl_interop_via` sibling, follow the
  [fleet-agents routine](../fleet-agents/SKILL.md) and run the native Windows
  tools from `/mnt/c`.
  A refused registration is reported and `install` exits 75
  with the timers installed; `uninstall` removes the task.

```bash
roundhouse fleet-run --fast    # the fast slot
roundhouse fleet-run --full    # the heavy slot
```

On POSIX use the user's login shell (`$SHELL -lc`) or an explicit PATH with
Node and the harnesses. On Windows use the managed task described above.

The run is non-interactive by construction: every jj, git and ssh invocation
it makes is closed to editors, pagers and credential prompts, so a scheduled
run can never block on a human at a machine nobody is sitting at. A local
run-lock enforces one runner at a time per host: a second run finds the lock
held and exits 0 without acting, which is the ordinary overlap and not a
failure. The holder is checked before the age: the lock records the holder's
pid, process start time, command and a random nonce, and a lock whose holder is
dead — the pid is gone, or now belongs to a process with a different start time
or command — is taken over (renamed aside, verified by nonce, recreated) and
raises a `lock-takeover` alert. A holder that is provably the recorded run
(pid, start time and command all match) but has held the lock past the pass
ceiling (2 h) is a hung pass, not a slow one: the next run stops it and every
process under it (TERM, then KILL, then confirms it is gone), takes the lock
over the same way, and raises a `lock-takeover` alert naming the stopped run.
A `manual` lock is never stopped. Every package- and agent-manager query a
pass makes is bounded (about a minute for a listing, longer only for an
install), so a manager that hangs makes only its own inventory unknown for
that pass and raises an `inventory-timeout` alert. A run releases the lock only while it still
carries that run's nonce. Exit 75 is the STALE-lock refusal — a lock past two
full cadences whose holder cannot be shown dead, or one
whose `meta.json` is missing so its age cannot be read — and it names the
recovery rather than forcing. `roundhouse fleet-unlock` releases a lock by hand, and refuses while a
verified-live run holds it unless given `--force`; `roundhouse fleet-lock` marks
its lock `manual`, which is never judged dead (the age rule governs it), and also
exits 75 when the lock is already held.

Check the host's route before scheduled apt work. An explicit
`privilege_lane: "disabled"` or a `legacy` route selected by
`privilege_broker.automation_transport` opts out of scheduled apt actions
on both cadences. The scheduler reads the inventory on the scheduled host.
An invalid or inaccessible inventory, a missing machine entry, or a missing
file named by `ROUNDHOUSE_CONFIG` holds local apt work. A host can use its
enrolled lane without inventory only if `ROUNDHOUSE_CONFIG` is unset or
empty and the default inventory is absent. Record any opt-out on that host.
Neither opt-out revokes an existing grant. Never switch routes or prompt
for enrollment during a scheduled run.

On the local lane, require `ready` before the fast pass installs a missing
apt package or the full pass refreshes metadata and upgrades unpinned
packages. For `needs_one_time_approval`, report the hold and the command
`roundhouse privilege-enroll HOST`. A scheduled run never prompts. Check
`roundhouse fleet-pending` and `roundhouse fleet-doctor` for failures.

## Protected package actions

On Linux and WSL, the local **privilege lane** uses a root-owned helper and
an owner-only queue. Before `roundhouse privilege-enroll HOST`, obtain
explicit consent for persistent passwordless dispatch by the verified user
on that host. See `roundhouse:fleet-hosts` for enrollment and revocation.

**Upgrading to request binding v2.** Hold new privileged work and reconcile
outstanding requests on the original host before upgrading. Keep the sealed
plan and any `lane-pending.json`. The new helper rejects queued v1 mutations
and requests bound to a different enrollment (`enrollment_mismatch`). The
new controller cannot look up plans without `lane_binding`. If the original
receipt cannot be verified, keep the hold and reconcile the request ID with
the target journal and fresh inventory. Never clear a pending marker by
hand or replay a request with an unknown outcome.

For `helper_upgrade_required` or `incompatible_request_helper`, update the
target plugin and launcher first. If the protected helper lacks
`lane-binding|2` or enrollment was interrupted, the lane reports `drifted`.
Verify the hostname and user again and obtain fresh, separate consent for
persistent dispatch on that host and account before re-running
`roundhouse privilege-enroll HOST` in a terminal. Require
`roundhouse privilege-lane-status HOST OUT.json` to report `ready`, then
refresh inventory and seal a new plan only for work known to be unsubmitted.

The catalog is closed. A request carries a package token and a
version, never argv, an executable, an installer selector, an environment, a
shell, or an elevation control:

| Platform | Actions |
| --- | --- |
| linux, wsl | `apt.update-metadata.v1`, `apt.upgrade-package.v1` (package, candidate version), `apt.install-package-version.v1`, `apt.autoremove.v1`, `lane.probe.v1` |
| macos, windows | The local lane is `unsupported`. Hold protected work unless the configured certificate broker advertises the required `macos.*` or `winget.*` action. |

User-scope winget packages, fnm/Node and profile configuration are not lane
work: they run in the ordinary lane as the user. Never use root Homebrew,
arbitrary `sudo`, arbitrary installer scripts, or arbitrary plist paths;
Homebrew cask steps that reach Homebrew's own `sudo` are not routed through
the lane in this version and hold.

To drive it from a plan: `"$CLI" privilege-status HOST SNAPSHOT` (a
`privilege_broker`/`readiness` record whose `lifecycle_status` must be
`ready`), append the package records the plan depends on, seal a lane draft
(`{"domain":"updates","target":HOST,"lane":"local","operations":[{"type":
"semantic-action","kind":"privileged_action","id":ACTION,"package":…,
"version":…,"source":…}]}`) with `seal-plan`, run `verify-privilege-plan`
immediately before `submit-privilege-plan`.

If submission is interrupted or the reply is lost, stop dependent work.
Keep the original sealed plan and use
`lookup-privilege-result PLAN INDEX OUTPUT` with the zero-based operation
index to query the original request ID. For
`claimed_result_pending_use_result_lookup`, repeat only the lookup.
Never resubmit or seal a replacement to retry an unknown outcome.
Preserve partial or stale evidence. If no authoritative result is available,
report the outcome as unknown and reconcile the target journal and fresh
inventory before continuing.

`prepare-privilege-enrollment HOST OUT` reports
`ready`, `needs_one_time_approval` with the exact command, `disabled`,
`drifted`, or `unreachable`; `prepare-privilege-identity`,
`preview-privilege-upgrade`, and `preview-privilege-revocation` belong to
the optional CA lane and are not needed here. Preserve the readiness states
`ready`, `needs_one_time_approval`, `disabled`, `legacy`, `unsupported`,
`drifted`, and `unreachable`, and the operation-result states `partial` and
`rejected`, exactly; perform no fallback.
Never ask for or relay a sudo or Administrator password: the one approval is
typed by the owner at the host's own prompt, and the agent's job
when it is missing is to report `needs_one_time_approval` and the command.
After a Roundhouse plugin install or update on POSIX, run
`roundhouse launcher-install ~/.local/bin/roundhouse` so the maintained
launcher is refreshed from the installed plugin and selects the highest
version across both harness caches. It resolves the local target by the
configured hostname/user; when more than one local entry matches, pass its
machine id as the second argument instead of relying on inventory order.
