---
name: fleet-hosts
description: "Add a host to the fleet or remove one, end to end: config entry, SSH reachability, optional privilege enrollment, target prerequisites (agent harnesses, plugins, tmux/jq), and readiness verification. Use when the user says to add, enroll, onboard, remove, retire, or decommission a machine."
---

# Fleet Hosts

Own the lifecycle of one fleet member at a time. Every mutating step names
its target and gets explicit consent. A readiness check alone authorizes
no changes. Resolve
`SKILL_DIR` and `CLI="$SKILL_DIR/../../scripts/roundhouse"` as usual.

## Add a host

Ask for (defaults in brackets): display name; SSH alias — it must already
resolve in `~/.ssh/config`, never invent one; platform
[detect via `ssh <alias> uname -s`]; transport [`ssh`; `codex-remote-control`
only for a native-Windows destination]; groups [none]. For a Windows
machine, also ask whether WSL runs on the same hardware (and vice versa):
paired entries share a `physical_host` value, and the Windows entry sets
`wsl_interop_via: <wsl-entry-name>` so maintenance can use the interop
lane. Validation requires that sibling to be a configured `platform: wsl`,
`transport: ssh` entry on the same `physical_host`.

1. **Reachability** — `ssh -o BatchMode=yes <alias> 'echo ok'` through the
   login shell. Fix reachability first (`roundhouse:ssh-doctor` for macOS
   sshd faults); nothing else proceeds without it.
2. **Config entry** — use `ROUNDHOUSE_CONFIG` or, by default,
   `${XDG_CONFIG_HOME:-$HOME/.config}/roundhouse/config.json`. Record the
   approved `expected_hostname` and `expected_user` and run
   `"$CLI" validate-config`. Verify both over the configured SSH alias
   before any remote write, including key generation or re-enrollment. Stop on
   missing or mismatched identity. An SSH alias alone is insufficient.
3. **Optional privilege lane** — on Linux and WSL, get separate explicit
   consent for persistent access on this host as this user before running
   `"$CLI" privilege-enroll HOST`. The owner approves at the OS prompt.
   This installs a root-owned helper, an owner-only queue and a passwordless
   sudoers grant for dispatch. Processes running as that user can request the
   fixed apt actions unattended until revoked. Never ask for or relay a sudo
   or Administrator password. Without approval, leave privileged work pending
   (`needs_one_time_approval`) and continue ordinary setup.
   `privilege_lane: "disabled"` opts out. A configured
   `privilege_broker.automation_transport` selects the separate `legacy`
   certificate route. In either case skip local enrollment and scheduled
   apt actions, even with a helper present. Neither setting revokes a grant.
   The local lane is unsupported on macOS and native Windows.
4. **Prerequisites on the target** (consent, via the target's own managers) —
   `tmux` and `jq` through `roundhouse:fleet-update`; agent harnesses
   verified and user-authorized plugin/marketplace desired state supplied by
   the owning workflows applied through `roundhouse:fleet-agents`' routine
   refresh; project checkouts through
   `roundhouse:fleet-projects`
   when the host will take delivery work.
5. **Optional store credential** (separate consent; only when the host opts
   into desired-state sync) — provision this host's own minimal credential
   for the sync store's remote: an SSH deploy key generated on the host and
   kept in `~/.ssh`, or a token held by a credential helper. **Never embed
   the credential in the remote URL** — a URL-embedded token replicates into
   config, logs, and every error message. Scope it to the single private
   store repository and reuse it for nothing else. Keep credentials out of
   plans, the store, logs and reports. For encrypted credential replacement,
   follow `roundhouse:fleet-auth`. Stop if backup or atomic rename fails.
   With explicit consent to enroll this host in the private store,
   follow `roundhouse:fleet-agents` and run `"$CLI" fleet-add HOST` from an
   enrolled durable sponsor. Obtain separate consent for scheduling.
6. **Lane check** — run `"$CLI" privilege-lane-status HOST OUT.json`. Require
   `ready` before local privilege work. Report `disabled`, `legacy`,
   `unsupported`, `unreachable` or `needs_one_time_approval` as returned.
   On `drifted`, pause privileged submissions, including scheduled apt
   work. Before upgrading an old queue or retrying interrupted enrollment,
   keep the sealed plans and any `lane-pending.json`. Check each pending ID
   against the original host's receipts, lane journal and fresh inventory
   as described in `roundhouse:fleet-update`. Keep unknown outcomes on hold.
   Never replay them or clear the pending plan by hand.

   Verify the host and user again and get fresh consent before re-enrolling.
   Enrollment moves the old `ingress` queue to `claims/ingress-v1` and opens
   `ingress-v2`. Ordinary dispatch rejects retired requests, including v2
   requests in the old queue. A refusal cannot settle a missing receipt
   from a different helper. If queues conflict, stop for operator review.
   Never recreate the old path or edit the protected tree. Require a fresh
   `ready` status before resuming.
7. **Browser automation** (consent; macOS and Linux hosts in the
   `browser-agents` group only) — after `roundhouse:fleet-agents` applies
   Ardia and the pinned `agentcookie`, pair out of band, and note that
   a bare `agentcookie pair` exits with an error: on the source host select
   the source role and generate the one-time code; on the sink host select the
   sink role and supply the source identity, pairing URL, and code, which the
   owner hands over through a separate channel. Never relay a pairing code
   through a task, the fleet store, or logs. Then have the owner sign in natively on the host to every
   site that uses device-bound session credentials (DBSC); those cookies do not
   sync. Keep the automation browser profile isolated from personal logins.
8. **Verify** — finish with `roundhouse:fleet-readiness` for the new host and
   report the go/no-go table. A host is not "added" until readiness reports
   it.

## Add an operated Windows instance

In the sponsor and WSL configs, give the Windows entry `platform: windows`,
`transport: codex-remote-control`, `codex_host`, and matching Windows
`expected_hostname` and `expected_user`. Set `wsl_interop_via` to the
enrolled `platform: wsl`, `transport: ssh` sibling on the same hardware.
Run `"$CLI" validate-config` on the sponsor and sibling. The sibling needs
`jj`, `jq`, `yq`, access to the private fleet store, and PowerShell 7 at
`/mnt/c/Program Files/PowerShell/7/pwsh.exe`. Use the same Roundhouse
executor build on Windows and WSL.

Verify the sibling's configured hostname and user over SSH and the native
Windows identity separately. With consent for the Windows enrollment,
use an enrolled durable sponsor to run `"$CLI" fleet-add WINDOWS_NAME` to
create the Windows instance's separate store and key on the sibling. Log
in interactively as the configured Windows user, open the sibling's WSL
distro, and run `"$CLI" fleet-run --fast --with-windows`. This collects
native inventory and reports items that need Windows changes as held.

## Remove a host

Before cleanup, check the shared roster and identify every sponsored
ephemeral host. Removal cascades to those leaves. Confirm the full scope
with the user and stop if any leaf must remain. For a lost or compromised
host, revoke access promptly and report unreachable cleanup as outstanding.

1. **Target-side cleanup** — while access still works, stop the retiring
   host's scheduled runs with `"$CLI" fleet-schedule uninstall` if managed.
   Check live work and get consent before transferring sessions, removing
   worktrees or uninstalling plugins. Keep the CLI available for revocation.
2. **Retire shared membership** — for a store member, run
   `"$CLI" fleet-remove HOST` on a remaining durable sponsor. Review the
   `trust/signers.yaml` diff for the host and its sponsored leaves.
   Verify that no stale `joins/<host>.yaml` requests remain for any of them
   before the next full pass. Review other pending changes before
   `fleet-run --fast`, which can also apply and publish them. Verify the
   published roster and peer uptake. Report any pending propagation.
3. **Revoke trust** — for each affected host with a local privilege grant,
   have the owner run
   `sudo /usr/local/libexec/roundhouse-lane/privilege-lane revoke` before
   dropping SSH access. This removes the grant, root copy and queue and
   keeps the journal. For a certificate broker use the platform's enrolled
   revocation procedure (see `references/ssh-automation-identity.md` or
   `references/windows-sftp.md`).
   **Revoke the store credential alongside SSH trust**:
   revoke each retiring host’s deploy key or token at the remote and verify
   that the revoked credential no longer grants access.
   **Browser-agents revocation** (host ran `agentcookie`), in this order:
   - remove the host's peer and every alias from each source and sink;
   - rotate any shared key;
   - reload the source;
   - verify the retired identity is denied with a synthetic transfer that must
     fail;
   - purge browser, sidecar, and adapter copies of the host's cookies and keys
     on every reachable host;
   - if the host was lost or compromised, revoke its sessions at each issuing
     service.

   Then emit a post-revocation rotation ledger listing every 1Password item or
   other auth artifact previously synced to the retired host as
   `needs-rotation`, and keep each entry open until the owner confirms it is
   rotated. List names only, never values.
4. **Config removal** — delete the machine entry, re-run
   `"$CLI" validate-config`, and drop the host from any groups.
5. **Report** — if the entry shares a `physical_host` with others, say so
   (removing one environment does not remove the hardware or its siblings).
   State what was removed, what was revoked, and any residual
   state deliberately left on the machine (an unenrolled box keeps its own
   harnesses and user data — that is expected, name it rather than
   implying a wipe).

## Restore a host

Restoring host X from the sync store is **configs plus a shopping list**,
not a machine image: the store cannot restore secrets, per-machine auth, or
SSH identity. **Read first** — show the full delta before touching
anything. Then, in this order:

1. **Enrollment** — run the add-a-host flow above for X through step 4.
   Verify identity afresh and get separate consent for any privilege grant.
2. **Store credentials** — provision X's own store credential (step 5
   above), never reusing another host's.
3. **Materialize file-carried surfaces** — skills, agents, hooks, and
   allowlisted config keys from the `host/X` branch, each through the
   ordinary apply-time review.
4. **Replay manager installs** — reinstall the plugins and manager-owned
   items recorded in X's inventory snapshot, using each manager's own
   commands at the recorded pins.
5. **Per-artifact reauth** — work the auth shopping list with the user;
   every credential is re-established on X by hand.

If X's reviewed-ref names a fully abandoned reviewed line, re-enrollment is
the sanctioned recovery: back up `~/.config/roundhouse/identity.yaml`, never
delete it, then re-add X from the hub with `fleet-add`. That flow performs the
host bootstrap, clones the published hub store, fetches the enrollment head,
and seeds the host; do not run a second manual clone. If the roster commit was
already published but the fetch or seed stopped, use the printed recovery:
run `fleet-verify-remote`, fetch the published enrollment head, rerun
`fleet-seed`, then `fleet-run`. Do not hand-edit or force the abandoned ref.

## Boundaries

- One named host per invocation, including its approved retirement cascade.
  Use `fleet-readiness` or `fleet-agents` for fleet-wide sweeps.
- Never generate SSH keys anywhere but the host they identify; never move a
  private key between machines; the CSR is public-only by construction.
- Never infer consent to enroll, restore or grant persistent privileges from
  a join request, an old roster entry or a request to check readiness.
- `railyard:setup` delegates per-host work here during first-run setup;
  this skill is also directly invocable any time after.
