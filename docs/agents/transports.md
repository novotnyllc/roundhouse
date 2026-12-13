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

On Linux and WSL, `roundhouse privilege-enroll HOST` requires a one-time
OS approval. It installs a root-owned helper and an owner-only queue.
The helper accepts a fixed set of apt actions and records their results.
The [privilege lane](../specs/2026-10-01-hands-off-privilege-lane.md)
doesn’t cover macOS or native Windows.

For the optional certificate-based broker, set
`privilege_broker.automation_transport.mode` to `posix-ssh` on Linux or
macOS, or `windows-sftp` on native Windows. WSL doesn’t support this
broker. SSH access alone grants no elevation.
See the [SSH identity reference](../../plugins/roundhouse/references/ssh-automation-identity.md)
for certificate enrollment.

Use the [sealed-plan process](../../AGENTS.md#always) for privileged changes.
