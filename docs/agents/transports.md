# Transports and privileged lanes

## Choose a transport

- **SSH** — use the configured alias and check the hostname and user.
  `remote-mac` handles remote Mac operations and `ssh-doctor` diagnoses
  macOS Remote Login failures. Certificate enrollment is optional.
- **Windows through WSL** — for ordinary inventory and sealed plans,
  `collect` and `apply-interop-plan` can reach the configured
  `wsl_interop_via` sibling over SSH and launch the installed Windows
  executor. It must match the controller and pass `-VerifyExecutor`.
  On `executor_update_required`, check the installed version and hashes.
  A probe that runs only in WSL cannot verify Windows state.
- **Codex Desktop** — use the
  [remote-control contract](../../plugins/roundhouse/references/codex-remote-control.md)
  for supported interactive Windows tasks. CLI readiness rows for
  `codex-remote-control` need controller-side evidence. A saved project
  alone cannot establish readiness.
- **Protected Windows operations** — use the enrolled
  [Windows SFTP broker](../../plugins/roundhouse/references/windows-sftp.md).
  Neither an interactive task nor WSL can substitute for it.

## Privileged lanes

Choose one privileged route per host. SSH access, store enrollment and an
update request do not authorize persistent elevation.

- **Local privilege lane (Linux and WSL)** — before `roundhouse privilege-enroll HOST`,
  verify `expected_hostname` and `expected_user` and get separate explicit
  consent for that host and account. The owner's OS approval installs a
  root-owned helper, an owner-only queue and a persistent passwordless sudoers
  grant for the helper's `dispatch` command. Processes running as that user can
  request the fixed apt actions without further prompts until revoked. The
  [privilege lane](../specs/2026-10-01-hands-off-privilege-lane.md) records results.
  Set `privilege_lane: "disabled"` to opt out. This does not revoke an
  installed grant. Both scheduled apt passes honor the disabled and legacy
  routes in the host's own inventory. A controller-only opt-out cannot
  disable a separately scheduled host without that configuration.
- **Certificate broker** — configuring `privilege_broker.automation_transport`
  selects the `legacy` route exclusively. Set its `mode` to `posix-ssh` on Linux
  or macOS and `windows-sftp` on native Windows. WSL cannot use this broker. Obtain
  separate consent for broker enrollment. Never fall back to the local lane
  or combine both grants. Revoke the previous enrollment before switching.

See the [SSH identity reference](../../plugins/roundhouse/references/ssh-automation-identity.md)
for certificate enrollment.

Use the [sealed-plan process](../../AGENTS.md#always) for privileged changes.
