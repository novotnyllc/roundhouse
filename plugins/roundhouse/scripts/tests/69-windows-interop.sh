# roundhouse self-check — the WSL interop lane to native Windows: config
# validation, collect, executor fail-closed, and sealed apply (the lane
# fixtures are skipped without pwsh).
#
# Sourced by scripts/test-roundhouse in a fixed order; not a
# standalone test file. See that driver for why.
# shellcheck shell=bash

interop_config="$tmp/interop-config.json"
jq --arg hostname "$(hostname)" --arg user "$(id -un)" '
  .machines["test-wsl"] = {
    platform:"wsl",transport:"ssh",ssh_alias:"fake-wsl",
    expected_hostname:$hostname,expected_user:$user,
    groups:["development"],package_managers:[],dev_root:"~/dev",physical_host:"fixture-hardware"
  } |
  .machines["test-windows"].wsl_interop_via = "test-wsl" |
  .machines["test-windows"].physical_host = "fixture-hardware" |
  del(.machines["test-windows"].codex_control_project)
' "$ROUNDHOUSE_CONFIG" >"$interop_config"
chmod 600 "$interop_config"
ROUNDHOUSE_CONFIG="$interop_config" "$cli" validate-config ||
  fail "a native-Windows entry with a valid WSL interop sibling was rejected"
for interop_invalid in \
  '.machines["test-windows"].wsl_interop_via = "missing-machine"' \
  '.machines["test-windows"].wsl_interop_via = "test-ssh"' \
  '.machines["test-wsl"].transport = "codex-remote-control"' \
  '.machines["test-windows"].wsl_interop_via = "../test-wsl"' \
  '.machines["test-windows"].wsl_interop_via = ["test-wsl"]' \
  '.machines["test-windows"].physical_host = "other-hardware"' \
  '.machines["test-ssh"].wsl_interop_via = "test-wsl"'; do
  jq "$interop_invalid" "$interop_config" >"$tmp/interop-invalid-config.json"
  chmod 600 "$tmp/interop-invalid-config.json"
  if ROUNDHOUSE_CONFIG="$tmp/interop-invalid-config.json" "$cli" validate-config >/dev/null 2>&1; then
    fail "config validation accepted an invalid WSL interop sibling: $interop_invalid"
  fi
done
# The WSL side's own config can name itself local without an SSH alias.
jq '.machines["test-wsl"].transport = "local" | del(.machines["test-wsl"].ssh_alias)' \
  "$interop_config" >"$tmp/interop-local-config.json"
chmod 600 "$tmp/interop-local-config.json"
ROUNDHOUSE_CONFIG="$tmp/interop-local-config.json" "$cli" validate-config ||
  fail "a native-Windows entry naming the local WSL side as its sibling was rejected"
(
  # shellcheck source=/dev/null
  ROUNDHOUSE_LIB_ONLY=1 . "$cli"
  ! wsl_interop_alias "$tmp/interop-local-config.json" test-windows >/dev/null ||
    fail "a local WSL sibling was given an SSH interop lane"
  wsl_interop_alias "$interop_config" test-windows >/dev/null ||
    fail "an SSH WSL sibling lost its interop lane"
  wsl_interop_local "$tmp/interop-local-config.json" test-windows test-wsl &&
    ! wsl_interop_local "$tmp/interop-local-config.json" test-windows test-ssh ||
    fail "local interop did not require this host to be the configured WSL sibling"
  export ROUNDHOUSE_CONFIG="$tmp/interop-local-config.json"
  run_host=test-wsl
  run_status=0
  fleet_run_windows_children 2>"$tmp/interop-child.err"
  [ "$run_status" -eq 65 ] && grep -Fq 'instance test-windows is not enrolled here' "$tmp/interop-child.err" ||
    fail "the local WSL route silently skipped an unavailable Windows instance"
)
(
  # shellcheck source=/dev/null
  ROUNDHOUSE_LIB_ONLY=1 . "$cli"
  export ROUNDHOUSE_CONFIG="$interop_config"
  fleet_run_state_dir() { printf '%s\n' "$tmp/interop-nudge-state"; }
  fleet_run_nudge_peer() { printf '%s\n' "$1" >>"$tmp/interop-nudged"; }
  mkdir -p "$tmp/interop-nudge/hosts"
  touch "$tmp/interop-nudge/hosts/"{test-windows,test-wsl}.yaml
  fleet_run_nudge "$tmp/interop-nudge" test-local "$tmp/interop-nudge" 60
  [ "$(cat "$tmp/interop-nudged")" = test-wsl ] ||
    fail "a fleet publish nudged the operated Windows instance over SSH"
)
if [ -n "$fleet_fixture_yq" ]; then
  (
    # shellcheck source=/dev/null
    ROUNDHOUSE_LIB_ONLY=1 . "$cli"
    export PATH="$fleet_fixture_path" ROUNDHOUSE_FLEET_STORE="$tmp/interop-evidence/store"
    run_store=$ROUNDHOUSE_FLEET_STORE
    run_host=test-windows
    run_tmp="$tmp/interop-evidence/pass"
    mkdir -p "$run_store" "$run_tmp"
    observed_item=$(fleet_fold_item_values '{"packages":{"Example.Package":"enabled"}}' | fleet_value_digests)
    printf 'converge %s\n' "$observed_item" >"$run_tmp/verdicts"
    run_now=2026-01-01T00:00:00Z
    run_applied_any=false
    collect_inventory() { return 2; }
    fleet_run_windows_pass
    [ "$run_applied_any" = false ] || fail "failed interop supplied positive evidence"

    run_now=2026-01-01T00:01:00Z
    collect_inventory() {
      printf '%s\n' '{"kind":"package","status":"present","id":"winget:Example.Package","data":{"name":"Example.Package"}}' >"$run_tmp/windows-snapshot.jsonl"
    }
    fleet_run_windows_pass
    fleet_journal_entries "$run_store" "$run_host" | jq -es \
      --arg item "${observed_item% *}" --arg digest "${observed_item##* }" '
        map(.outcome) == ["held", "satisfied"] and all(.[]; .item == $item and .digest == $digest)
      ' >/dev/null && [ "$run_applied_any" = true ] && [ ! -d "$run_store/applied" ] ||
      fail "verified Windows recovery did not replace a hold with satisfied evidence"
  )
fi
# The bounded worker config carries only its own target, so its dangling
# sibling reference is expected there and must still validate.
ROUNDHOUSE_CONFIG="$interop_config" "$cli" worker-config test-windows inventory \
  "$tmp/interop-worker-config.json"
[ "$(jq -r '.machines | keys | join(",")' "$tmp/interop-worker-config.json")" = test-windows ] ||
  fail "interop worker config leaked the WSL sibling machine"

# A sealed Windows plan with neither a Codex control project nor an interop
# sibling has no native lane, so sealing still refuses it; the refusal and the
# interop acceptance are both covered once a real snapshot exists below.

# Local refusals: nothing may reach the target for a malformed, tampered, or
# misconfirmed plan. These need no pwsh: the lane must refuse before launch.
cat >"$tmp/interop-unsealed-plan.json" <<'JSON'
{"schema":"roundhouse.plan","schema_version":2,"plan_id":"plan-0000000000000000","domain":"updates","target":"test-windows","operations":[{"type":"package-upgrade","kind":"package","id":"winget:Example.Package","candidate_version":"2.0.0","argv":["winget","upgrade","--id","Example.Package","--exact","--version","2.0.0","--scope","user","--accept-package-agreements","--accept-source-agreements","--disable-interactivity"]}],"required_section":"packages","planning_snapshot_id":"x","planning_observed_at":"2026-01-01T00:00:00Z","configuration_digest":{"algorithm":"sha256","value":"0000000000000000000000000000000000000000000000000000000000000000"},"worker_configuration_digest":{"algorithm":"sha256","value":"0000000000000000000000000000000000000000000000000000000000000000"},"precondition_digest":{"algorithm":"sha256","value":"0000000000000000000000000000000000000000000000000000000000000000"},"required_executor":{"plugin":"roundhouse","marketplace":"novotnyllc","version":"0.0.0","integrity_manifest_sha256":"0000000000000000000000000000000000000000000000000000000000000000","files":[]},"plan_digest":{"algorithm":"sha256","value":"0000000000000000000000000000000000000000000000000000000000000000"},"created_at":"2026-01-01T00:00:00Z"}
JSON
chmod 600 "$tmp/interop-unsealed-plan.json"
: >"$SSH_COMMAND_LOG"
if ROUNDHOUSE_CONFIG="$interop_config" "$cli" apply-interop-plan "$tmp/interop-unsealed-plan.json" \
  plan-0000000000000000 "$tmp/interop-unsealed-result.jsonl" 2>"$tmp/interop-unsealed.err"; then
  fail "apply-interop-plan accepted a plan whose digest does not match"
fi
assert_contains "$(cat "$tmp/interop-unsealed.err")" 'apply plan integrity check failed'
jq '.schema_version = 3' "$tmp/interop-unsealed-plan.json" >"$tmp/interop-protected-plan.json"
chmod 600 "$tmp/interop-protected-plan.json"
if ROUNDHOUSE_CONFIG="$interop_config" "$cli" apply-interop-plan "$tmp/interop-protected-plan.json" \
  plan-0000000000000000 "$tmp/interop-protected-result.jsonl" >/dev/null 2>&1; then
  fail "apply-interop-plan accepted a protected plan schema"
fi
[ ! -s "$SSH_COMMAND_LOG" ] || fail "a locally refused interop plan reached the WSL sibling"
[ ! -e "$tmp/interop-unsealed-result.jsonl" ] && [ ! -e "$tmp/interop-protected-result.jsonl" ] ||
  fail "a locally refused interop plan wrote a result"

if [ -n "$pwsh_command" ]; then
  # The WSL sibling: the ssh stub runs the lane's remote sh locally. The fake
  # drive root stands in for /mnt/c and its pwsh.exe for full-path PowerShell
  # 7; it asserts the lane changed to the drive root first, then runs real
  # pwsh as the "Windows" user whose profile holds the installed executor.
  interop_drive="$tmp/interop-drive"
  mkdir -p "$interop_drive/Program Files/PowerShell/7" "$tmp/interop-windows-temp" "$tmp/interop-bin"
  cat >"$interop_drive/Program Files/PowerShell/7/pwsh.exe" <<'SH'
#!/usr/bin/env bash
[ "$(pwd -P)" = "$(CDPATH='' cd -P -- "$INTEROP_DRIVE" && pwd -P)" ] || {
  printf 'interop fixture: Windows process did not start from the drive root\n' >&2
  exit 97
}
[ -z "${INTEROP_PWSH_LOG:-}" ] || printf '%s\n' "$*" >>"$INTEROP_PWSH_LOG"
if [ -n "${INTEROP_FAKE_ENVELOPE:-}" ]; then
  cat >/dev/null
  printf 'stray native output\r\n'
  cat "$INTEROP_FAKE_ENVELOPE"
    exit "${INTEROP_FAKE_EXIT:-0}"
fi
export HOME="$INTEROP_WINDOWS_HOME"
export TMPDIR="$INTEROP_WINDOWS_TEMP"
if [ "${INTEROP_SIMULATE_INTERACTIVE:-0}" = 1 ]; then
  set -o pipefail
  # POSIX test runners cannot mint a Windows token. Assert the local
  # request demanded one before letting the rest of the real worker run.
  jq -ce 'select(.request.require_interactive == true) | del(.request.require_interactive)' |
    "$REAL_PWSH" "$@"
  exit "$?"
fi
exec "$REAL_PWSH" "$@"
SH
  chmod +x "$interop_drive/Program Files/PowerShell/7/pwsh.exe"
  # Probes the private staging directory while the native worker runs.
  cat >"$tmp/interop-bin/winget" <<'SH'
#!/usr/bin/env bash
if [ -n "${INTEROP_STAGE_LOG:-}" ]; then
  for stage in "$INTEROP_WINDOWS_TEMP"/roundhouse-interop-*; do
    [ -d "$stage" ] || continue
    printf 'stage %s %s\n' "$(stat -c %a "$stage" 2>/dev/null || stat -f %Lp "$stage")" \
      "$(cd "$stage" && ls | tr '\n' ' ')" >>"$INTEROP_STAGE_LOG"
  done
fi
exec "$INTEROP_REAL_WINGET" "$@"
SH
  chmod +x "$tmp/interop-bin/winget"
  export INTEROP_DRIVE="$interop_drive" INTEROP_WINDOWS_TEMP="$tmp/interop-windows-temp"
  export INTEROP_REAL_WINGET="$tmp/bin/winget" REAL_PWSH="$pwsh_command"
  export ROUNDHOUSE_INTEROP_ROOT="$interop_drive"
  export ROUNDHOUSE_INTEROP_PWSH="$interop_drive/Program Files/PowerShell/7/pwsh.exe"
  interop_stage_clean() {
    # The real pwsh runs with this as its TMPDIR, and the .NET runtime keeps
    # its own cross-process state there (`.dotnet/lockfiles`, `.dotnet/shm`,
    # created by .NET on macOS 26 runners). That is the runtime's, not a
    # roundhouse staging directory; everything else must be gone.
    [ -z "$(ls -A "$tmp/interop-windows-temp" | grep -vxF .dotnet)" ] ||
      fail "interop staging directory was not removed: $1: $(cd "$tmp/interop-windows-temp" && ls -lAR | tr '\n' ';')"
  }

  # Collect: the installed, integrity-verified executor in the "Windows"
  # profile runs natively and its records come back validated and unchanged.
  : >"$SSH_COMMAND_LOG"
  : >"$tmp/interop-stage.log"
  INTEROP_WINDOWS_HOME="$tmp/home" INTEROP_STAGE_LOG="$tmp/interop-stage.log" \
    INTEROP_PWSH_LOG="$tmp/interop-pwsh.log" PATH="$tmp/interop-bin:$PATH" \
    ROUNDHOUSE_CONFIG="$interop_config" "$cli" collect --target test-windows \
    --section packages --section chezmoi --output "$tmp/interop-collect.jsonl" ||
    fail "collect over the WSL interop lane did not complete"
  "$cli" validate "$tmp/interop-collect.jsonl"
  interop_config_hash=$(shasum -a 256 "$interop_config" | awk '{print $1}')
  interop_worker_hash=$(shasum -a 256 "$tmp/interop-worker-config.json" | awk '{print $1}')
  jq -e -s --arg digest "$interop_config_hash" --arg worker "$interop_worker_hash" '
    all(.[]; .host_id == "test-windows") and
    ([.[] | select(.kind == "snapshot")] | length == 1 and
      .[0].data.configuration_digest.value == $digest and
      .[0].data.configuration_digest.scope == "controller-raw-bytes" and
      .[0].data.worker_configuration_digest.value == $worker and
      (.[0].data.sections | sort) == ["chezmoi","packages"]) and
    any(.[]; .kind == "chezmoi_state" and .id == "live") and
    any(.[]; .kind == "package" and .id == "winget:Example.Package" and .data.candidate_version == "2.0.0") and
    ([.[] | select(.kind == "operation")] | length == 1 and .[0].id == "collect" and
      .[0].data.operation_status == "completed")
  ' "$tmp/interop-collect.jsonl" >/dev/null ||
    fail "interop collect did not return the native worker's bound snapshot"
  assert_contains "$(cat "$SSH_COMMAND_LOG")" 'fake-wsl'
  assert_contains "$(cat "$tmp/interop-pwsh.log")" '-NoProfile -NonInteractive -EncodedCommand'
  grep -q '^stage 700 config.json executor.json $' "$tmp/interop-stage.log" ||
    fail "interop collect did not stage exactly its bounded inputs in an owner-only directory"
  interop_stage_clean collect

  (
    # shellcheck source=/dev/null
    ROUNDHOUSE_LIB_ONLY=1 . "$cli"
    export INTEROP_WINDOWS_HOME="$tmp/home" PATH="$tmp/interop-bin:$PATH"
    export ROUNDHOUSE_CONFIG="$tmp/interop-local-config.json" XDG_CONFIG_HOME="$tmp/interop-operator"
    mkdir -p "$XDG_CONFIG_HOME/roundhouse"
    printf 'name: test-wsl\n' >"$XDG_CONFIG_HOME/roundhouse/identity.yaml"
    interop_local_config_hash=$(sha256_file "$ROUNDHOUSE_CONFIG")
    : >"$SSH_COMMAND_LOG"

    interop_local_fixture() {
      mkdir "$tmp/interop-$1"
      : >"$tmp/interop-$1.jsonl"
      interop_collect '' test-windows local-snapshot packages "$interop_local_config_hash" \
        2026-01-01T00:00:00Z "$tmp/interop-$1" "$tmp/interop-$1.jsonl" local
    }

    interop_local_fixture no-token 2>"$tmp/interop-no-token.err"
    [ "$interop_collect_ok" = false ] || fail "local interop accepted a non-Windows token"
    assert_contains "$(cat "$tmp/interop-no-token.err")" 'requires an interactive Windows logon'
    jq -e '.kind == "error" and .errors[0].code == "native_worker_failed"' \
      "$tmp/interop-no-token.jsonl" >/dev/null || fail "local interop claimed evidence without a token"
    interop_stage_clean local-no-token

    INTEROP_SIMULATE_INTERACTIVE=1 interop_local_fixture interactive-token
    [ "$interop_collect_ok" = true ] || fail "local interop did not accept a successful native result"
    jq -e -s 'any(.[]; .host_id == "test-windows" and .kind == "package" and .id == "winget:Example.Package")' \
      "$tmp/interop-interactive-token.jsonl" >/dev/null || fail "local interop did not return native packages"
    (INTEROP_SIMULATE_INTERACTIVE=1 collect_inventory local --target test-windows \
      --section packages --output "$tmp/interop-local-collect.jsonl") ||
      fail "collect did not use the local WSL sibling without an SSH alias"

    INTEROP_FAKE_ENVELOPE="$tmp/interop-interactive-token/interop/output" INTEROP_FAKE_EXIT=70 \
      interop_local_fixture failed-transport 2>"$tmp/interop-failed-transport.err"
    [ "$interop_collect_ok" = false ] || fail "local interop accepted a completed envelope on transport failure"
    jq -e '.kind == "error" and .errors[0].code == "wsl_interop_unavailable"' \
      "$tmp/interop-failed-transport.jsonl" >/dev/null || fail "local interop claimed evidence on transport failure"

    if [ -n "$fleet_fixture_yq" ]; then
      seed_root="$tmp/interop-seed"
      mkdir -p "$seed_root/store"
      printf 'name: test-windows\nplatform: windows\n' >"$seed_root/identity.yaml"
      export ROUNDHOUSE_FLEET_STORE="$seed_root/store" PATH="$tmp/fleet-tools:$PATH"
      seed_host_file="$ROUNDHOUSE_FLEET_STORE/hosts/test-windows.yaml"
      seed_rc=0
      "$cli" fleet-seed >"$tmp/interop-seed.out" 2>"$tmp/interop-seed.err" || seed_rc=$?
      [ "$seed_rc" -eq 2 ] && [ ! -e "$seed_host_file" ] ||
        fail "Windows seed recorded host data without native evidence (status $seed_rc)"
      assert_contains "$(cat "$tmp/interop-seed.err")" 'requires an interactive Windows logon'
      # The fixture reports partial capabilities and a usable package inventory.
      INTEROP_SIMULATE_INTERACTIVE=1 "$cli" fleet-seed ||
        fail "Windows seed did not accept native collector data"
      [ "$(yq -r '.packages."Example.Package"' "$seed_host_file")" = enabled ] ||
        fail "Windows seed did not record the native package"
    fi
    [ ! -s "$SSH_COMMAND_LOG" ] || fail "local interop used the SSH launcher"
  )

  # The Codex task lane is still the answer when no interop sibling exists.
  jq 'del(.machines["test-windows"].wsl_interop_via)' "$interop_config" >"$tmp/interop-no-lane-config.json"
  chmod 600 "$tmp/interop-no-lane-config.json"
  if ROUNDHOUSE_CONFIG="$tmp/interop-no-lane-config.json" "$cli" collect --target test-windows \
    --section host --output "$tmp/interop-no-lane.jsonl" 2>/dev/null; then
    fail "collect without an interop sibling claimed a native Windows inventory"
  fi
  jq -e -s 'any(.[]; .kind == "error" and .errors[0].code == "codex_task_required")' \
    "$tmp/interop-no-lane.jsonl" >/dev/null || fail "collect without an interop sibling lost the Codex task fallback"

  # Executor fail-closed: no installed executor of the controller's version,
  # and an installed one whose bytes differ. Neither may run the collector.
  mkdir -p "$tmp/interop-empty-home/.codex/plugins/cache/novotnyllc/roundhouse/0.0.1"
  : >"$tmp/interop-stage.log"
  if INTEROP_WINDOWS_HOME="$tmp/interop-empty-home" INTEROP_STAGE_LOG="$tmp/interop-stage.log" \
    PATH="$tmp/interop-bin:$PATH" ROUNDHOUSE_CONFIG="$interop_config" "$cli" collect \
    --target test-windows --section packages --output "$tmp/interop-missing-executor.jsonl" \
    2>"$tmp/interop-missing-executor.err"; then
    fail "interop collect succeeded without the controller's executor installed"
  fi
  assert_contains "$(cat "$tmp/interop-missing-executor.err")" \
    "executor_update_required: test-windows has no verified roundhouse $plugin_version executor"
  assert_contains "$(cat "$tmp/interop-missing-executor.err")" 'installed: 0.0.1'
  jq -e -s 'any(.[]; .kind == "error" and .id == "executor:wsl-interop" and
    .errors[0].code == "executor_update_required") and
    any(.[]; .kind == "operation" and .data.operation_status == "blocked")' \
    "$tmp/interop-missing-executor.jsonl" >/dev/null ||
    fail "interop executor mismatch was not recorded as executor_update_required"
  [ ! -s "$tmp/interop-stage.log" ] || fail "interop collect ran the collector without a matching executor"
  interop_stage_clean missing-executor

  interop_stale_root="$tmp/interop-stale-home/.claude/plugins/cache/novotnyllc/roundhouse/$plugin_version"
  mkdir -p "$interop_stale_root"
  cp -R "$plugin_cache/." "$interop_stale_root/"
  printf '\nNew-Item -ItemType File -Path "%s" -Force | Out-Null\n' "$tmp/interop-stale-ran" \
    >>"$interop_stale_root/scripts/collect-windows.ps1"
  : >"$tmp/interop-stage.log"
  if INTEROP_WINDOWS_HOME="$tmp/interop-stale-home" INTEROP_STAGE_LOG="$tmp/interop-stage.log" \
    PATH="$tmp/interop-bin:$PATH" ROUNDHOUSE_CONFIG="$interop_config" "$cli" collect \
    --target test-windows --section packages --output "$tmp/interop-stale-executor.jsonl" \
    2>"$tmp/interop-stale-executor.err"; then
    fail "interop collect ran a modified installed executor"
  fi
  assert_contains "$(cat "$tmp/interop-stale-executor.err")" 'failed integrity verification against the controller'
  [ ! -e "$tmp/interop-stale-ran" ] && [ ! -s "$tmp/interop-stage.log" ] ||
    fail "interop collect executed an installed executor that failed verification"
  interop_stage_clean stale-executor
  # A tampered installed verifier never executes at all.
  cp "$plugin_cache/scripts/collect-windows.ps1" "$interop_stale_root/scripts/collect-windows.ps1"
  printf '\nNew-Item -ItemType File -Path "%s" -Force | Out-Null\n' "$tmp/interop-stale-verifier-ran" \
    >>"$interop_stale_root/scripts/apply-windows.ps1"
  if INTEROP_WINDOWS_HOME="$tmp/interop-stale-home" PATH="$tmp/interop-bin:$PATH" \
    ROUNDHOUSE_CONFIG="$interop_config" "$cli" collect --target test-windows --section packages \
    --output "$tmp/interop-stale-verifier.jsonl" 2>"$tmp/interop-stale-verifier.err"; then
    fail "interop collect accepted a modified installed verifier"
  fi
  assert_contains "$(cat "$tmp/interop-stale-verifier.err")" 'installed apply-windows.ps1 does not match the controller'
  [ ! -e "$tmp/interop-stale-verifier-ran" ] || fail "interop executed an installed verifier whose bytes did not match"
  interop_stage_clean stale-verifier

  # Sealed apply. Simulate the Windows platform and token on POSIX. The controller and the
  # "installed" Windows executor are that same copy, so verification is real.
  interop_executor="$tmp/interop-executor"
  mkdir -p "$interop_executor"
  cp -R "$plugin_cache/." "$interop_executor/"
  interop_before=$(shasum -a 256 "$interop_executor/scripts/apply-windows.ps1")
  sed -e 's/if (-not \$IsWindows -or \$Machine.platform -ne "windows" -or/if ($Machine.platform -ne "windows" -or/' \
    -e '/^function Test-ProcessElevated {/a\
    return $env:INTEROP_ELEVATED -eq "1"
' \
    "$interop_executor/scripts/apply-windows.ps1" >"$tmp/interop-apply-windows.ps1"
  cat "$tmp/interop-apply-windows.ps1" >"$interop_executor/scripts/apply-windows.ps1"
  [ "$(shasum -a 256 "$interop_executor/scripts/apply-windows.ps1")" != "$interop_before" ] ||
    fail "interop fixture could not relax the native platform check"
  chmod -R go-w "$interop_executor"
  "$interop_executor/scripts/update-integrity"
  interop_cli="$interop_executor/scripts/roundhouse"
  interop_apply_root="$tmp/interop-apply-home/.codex/plugins/cache/novotnyllc/roundhouse/$plugin_version"
  mkdir -p "$interop_apply_root"
  cp -R "$interop_executor/." "$interop_apply_root/"
  chmod -R go-w "$tmp/interop-apply-home"
  export INTEROP_WINDOWS_HOME="$tmp/interop-apply-home"
  export WINGET_STATE_FILE="$tmp/interop-winget-state"
  rm -f "$WINGET_STATE_FILE"

  ROUNDHOUSE_CONFIG="$interop_config" "$interop_cli" collect --target test-windows \
    --section packages --output "$tmp/interop-plan-snapshot.jsonl" ||
    fail "interop planning inventory did not complete"
  cat >"$tmp/interop-package-draft.json" <<'JSON'
{"domain":"updates","target":"test-windows","operations":[{"type":"package-upgrade","kind":"package","id":"winget:Example.Package","candidate_version":"2.0.0","argv":["winget","upgrade","--id","Example.Package","--exact","--version","2.0.0","--scope","user","--accept-package-agreements","--accept-source-agreements","--disable-interactivity"]}]}
JSON
  # With neither a Codex control project nor an interop sibling there is no
  # native lane, so sealing refuses; either one is enough.
  if ROUNDHOUSE_CONFIG="$tmp/interop-no-lane-config.json" "$interop_cli" seal-plan \
    "$tmp/interop-package-draft.json" "$tmp/interop-plan-snapshot.jsonl" \
    "$tmp/interop-no-lane-plan.json" 2>"$tmp/interop-no-lane-seal.err"; then
    fail "a Windows plan sealed without a Codex control project or interop sibling"
  fi
  assert_contains "$(cat "$tmp/interop-no-lane-seal.err")" 'a configured Codex control project or WSL interop sibling'
  ROUNDHOUSE_CONFIG="$interop_config" "$interop_cli" seal-plan "$tmp/interop-package-draft.json" \
    "$tmp/interop-plan-snapshot.jsonl" "$tmp/interop-plan.json" ||
    fail "a Windows plan did not seal with only a WSL interop sibling"
  jq '.operations[0].type = "chezmoi-external-reset"' "$tmp/interop-package-draft.json" \
    >"$tmp/interop-reset-draft.json"
  if ROUNDHOUSE_CONFIG="$interop_config" "$interop_cli" seal-plan "$tmp/interop-reset-draft.json" \
    "$tmp/interop-plan-snapshot.jsonl" "$tmp/interop-reset-plan.json" >/dev/null 2>&1; then
    fail "the interop lane relaxed the native Windows operation restrictions"
  fi
  interop_plan_id=$(jq -r '.plan_id' "$tmp/interop-plan.json")
  t_next_second

  # A tampered sealed plan or a wrong confirmation never reaches the target.
  jq '.operations[0].candidate_version = "3.0.0"' "$tmp/interop-plan.json" >"$tmp/interop-tampered-plan.json"
  chmod 600 "$tmp/interop-tampered-plan.json"
  : >"$SSH_COMMAND_LOG"
  if ROUNDHOUSE_CONFIG="$interop_config" "$interop_cli" apply-interop-plan "$tmp/interop-tampered-plan.json" \
    "$interop_plan_id" "$tmp/interop-tampered-result.jsonl" 2>"$tmp/interop-tampered.err"; then
    fail "apply-interop-plan accepted a tampered sealed plan"
  fi
  assert_contains "$(cat "$tmp/interop-tampered.err")" 'apply plan integrity check failed'
  if ROUNDHOUSE_CONFIG="$interop_config" "$interop_cli" apply-interop-plan "$tmp/interop-plan.json" \
    plan-0000000000000000 "$tmp/interop-tampered-result.jsonl" 2>"$tmp/interop-wrong-id.err"; then
    fail "apply-interop-plan accepted the wrong plan ID"
  fi
  assert_contains "$(cat "$tmp/interop-wrong-id.err")" 'apply confirmation must equal the sealed plan ID'
  [ ! -s "$SSH_COMMAND_LOG" ] && [ ! -e "$tmp/interop-tampered-result.jsonl" ] && [ ! -e "$WINGET_STATE_FILE" ] ||
    fail "a refused interop plan reached the target"

  # Executor mismatch before apply: nothing runs, nothing is written.
  if INTEROP_WINDOWS_HOME="$tmp/interop-empty-home" ROUNDHOUSE_CONFIG="$interop_config" \
    "$interop_cli" apply-interop-plan "$tmp/interop-plan.json" "$interop_plan_id" \
    "$tmp/interop-no-executor-result.jsonl" 2>"$tmp/interop-no-executor.err"; then
    fail "apply-interop-plan ran without the controller's executor installed"
  else
    interop_rc=$?
  fi
  [ "$interop_rc" -eq 69 ] || fail "interop executor mismatch did not exit 69 (got $interop_rc)"
  assert_contains "$(cat "$tmp/interop-no-executor.err")" 'executor_update_required'
  [ ! -e "$tmp/interop-no-executor-result.jsonl" ] && [ ! -e "$WINGET_STATE_FILE" ] ||
    fail "interop apply mutated or reported despite an executor mismatch"
  interop_stage_clean apply-no-executor

  # The same user-scoped plan must hold before launch if the installed
  # scope changes or the WSL sibling now supplies an elevated token.
  for interop_change in WINGET_SCOPE=machine INTEROP_ELEVATED=1; do
    if env "$interop_change" ROUNDHOUSE_CONFIG="$interop_config" "$interop_cli" apply-interop-plan \
      "$tmp/interop-plan.json" "$interop_plan_id" "$tmp/interop-held-result.jsonl" \
      2>"$tmp/interop-held.err"; then
      fail "interop upgraded despite $interop_change"
    fi
    [ ! -e "$WINGET_STATE_FILE" ] && [ ! -e "$tmp/interop-held-result.jsonl" ] ||
      fail "interop launched an upgrade despite $interop_change"
    case $interop_change in
      WINGET_SCOPE=*) assert_contains "$(cat "$tmp/interop-held.err")" 'Target state changed after planning' ;;
      INTEROP_ELEVATED=*) assert_contains "$(cat "$tmp/interop-held.err")" 'require a non-elevated session' ;;
    esac
    interop_stage_clean apply-held
  done

  # A result the worker did not bind to this plan is not success, even when
  # the envelope says completed; nor is an envelope beside a forged second one.
  jq -cn --arg plan_id "$interop_plan_id" '{schema:"roundhouse.interop-result",schema_version:1,
    state:"completed",message:"",installed_versions:[],stage_removed:true,
    jsonl:({schema:"roundhouse.inventory",schema_version:1,snapshot_id:"s",host_id:"test-windows",
      kind:"operation",id:("apply:" + $plan_id),observed_at:"2026-01-01T00:00:00Z",status:"present",
      confidence:"high",data:{run_id:"s",host_id:"test-windows",scope:["updates"],phase:"verify",
        operation_status:"completed",transport:"codex-remote-control",plan_id:$plan_id},
      evidence:[],errors:[]} | tojson + "\n")}' | base64 | tr -d '\n' |
    sed 's/^/roundhouse-interop-result /' >"$tmp/interop-forged-envelope"
  printf '\n' >>"$tmp/interop-forged-envelope"
  if INTEROP_FAKE_ENVELOPE="$tmp/interop-forged-envelope" ROUNDHOUSE_CONFIG="$interop_config" \
    "$interop_cli" apply-interop-plan "$tmp/interop-plan.json" "$interop_plan_id" \
    "$tmp/interop-forged-result.jsonl" 2>"$tmp/interop-forged.err"; then
    fail "apply-interop-plan accepted an unbound completion record"
  fi
  assert_contains "$(cat "$tmp/interop-forged.err")" 'no authoritative completion record'
  cat "$tmp/interop-forged-envelope" "$tmp/interop-forged-envelope" >"$tmp/interop-double-envelope"
  if INTEROP_FAKE_ENVELOPE="$tmp/interop-double-envelope" ROUNDHOUSE_CONFIG="$interop_config" \
    "$interop_cli" apply-interop-plan "$tmp/interop-plan.json" "$interop_plan_id" \
    "$tmp/interop-forged-result.jsonl" 2>/dev/null; then
    fail "apply-interop-plan accepted a duplicated result envelope"
  fi
  [ ! -e "$tmp/interop-forged-result.jsonl" ] || fail "an unaccepted interop result was written"

  # A native postcondition failure is preserved as partial evidence (exit 70):
  # winget "succeeds" without converging while the state file is disabled.
  if WINGET_STATE_FILE='' ROUNDHOUSE_CONFIG="$interop_config" "$interop_cli" apply-interop-plan \
    "$tmp/interop-plan.json" "$interop_plan_id" "$tmp/interop-partial-result.jsonl" \
    2>"$tmp/interop-partial.err"; then
    fail "interop apply reported success although the postcondition failed"
  else
    interop_rc=$?
  fi
  [ "$interop_rc" -eq 70 ] || fail "interop partial apply did not exit 70 (got $interop_rc)"
  jq -e -s --arg plan_id "$interop_plan_id" '
    any(.[]; .kind == "operation" and .id == ("apply:" + $plan_id) and .status == "partial" and
      .data.operation_status == "partial" and .data.phase == "verify")
  ' "$tmp/interop-partial-result.jsonl" >/dev/null ||
    fail "interop partial apply evidence was not preserved"
  interop_stage_clean apply-partial

  # A failing native command names its own error: the controller log and the
  # failed operation record carry a bounded, sanitized tail of its output,
  # with styling and progress redraws stripped and secret-shaped lines
  # redacted. Exit code and partial-apply contract are unchanged.
  interop_known_error='Register-ScheduledTask : Access is denied.'
  if WINGET_UPGRADE_FAILURE="$interop_known_error" ROUNDHOUSE_CONFIG="$interop_config" \
    "$interop_cli" apply-interop-plan "$tmp/interop-plan.json" "$interop_plan_id" \
    "$tmp/interop-failed-result.jsonl" 2>"$tmp/interop-failed.err"; then
    fail "interop apply reported success although the native command failed"
  else
    interop_rc=$?
  fi
  [ "$interop_rc" -eq 70 ] || fail "interop execute failure did not exit 70 (got $interop_rc)"
  assert_contains "$(cat "$tmp/interop-failed.err")" 'native Windows worker reported a partial apply'
  assert_contains "$(cat "$tmp/interop-failed.err")" \
    'Windows apply failed at execute: Native command failed: winget (exit 1); output tail:'
  assert_contains "$(cat "$tmp/interop-failed.err")" "$interop_known_error"
  assert_contains "$(cat "$tmp/interop-failed.err")" 'Found Example package [Example.Package]'
  assert_contains "$(cat "$tmp/interop-failed.err")" '[redacted: line matched a secret pattern]'
  ! grep -q 'ghp_' "$tmp/interop-failed.err" "$tmp/interop-failed-result.jsonl" ||
    fail "a secret-shaped line from the failing command reached the controller"
  ! LC_ALL=C grep -q "$(printf '\033')" "$tmp/interop-failed.err" ||
    fail "ANSI styling from the failing command reached the controller log"
  jq -e -s --arg plan_id "$interop_plan_id" --arg known "$interop_known_error" '
    any(.[]; .kind == "operation" and .id == ("apply:" + $plan_id + ":0") and
      .status == "error" and .data.phase == "execute" and .data.exit_code == 1 and
      (.data.output_tail | type == "array" and length <= 20 and index($known) != null and
        all(.[]; type == "string" and length <= 240)) and
      # stdout and stderr reach the worker on separate pipes, so only order
      # WITHIN a stream is defined: the error follows the redacted secret
      # line, and the message ends with the whole sanitized tail.
      (.data.output_tail | index("[redacted: line matched a secret pattern]") as $secret |
        $secret != null and $secret < index($known)) and
      (.data.output_tail as $tail |
        .errors[0].message | endswith($tail | map(select(length > 0)) | join(" | ")))) and
    any(.[]; .kind == "operation" and .id == ("apply:" + $plan_id) and .status == "partial" and
      .data.phase == "execute" and (.errors[0].message | contains($known)))
  ' "$tmp/interop-failed-result.jsonl" >/dev/null ||
    fail "the failed operation record did not carry the sanitized output tail"
  [ ! -e "$WINGET_STATE_FILE" ] || fail "a failed interop upgrade converged the package"
  interop_stage_clean apply-execute-failure

  # Success requires the worker's matching final record.
  ROUNDHOUSE_CONFIG="$interop_config" "$interop_cli" apply-interop-plan "$tmp/interop-plan.json" \
    "$interop_plan_id" "$tmp/interop-apply-result.jsonl" ||
    fail "sealed apply over the WSL interop lane did not complete"
  [ "$(cat "$WINGET_STATE_FILE")" = 2.0.0 ] || fail "interop apply did not run the exact sealed argv"
  jq -e -s --arg plan_id "$interop_plan_id" --arg plan_sha "$(shasum -a 256 "$tmp/interop-plan.json" | awk '{print $1}')" \
    --slurpfile plan "$tmp/interop-plan.json" '
    any(.[]; .kind == "operation" and .id == ("apply:" + $plan_id) and .status == "present" and
      .data.operation_status == "completed" and .data.plan_file_sha256 == $plan_sha and
      .data.executor == $plan[0].required_executor) and
    any(.[]; .kind == "package" and .id == "winget:Example.Package" and .data.installed_version == "2.0.0")
  ' "$tmp/interop-apply-result.jsonl" >/dev/null ||
    fail "interop apply result lacked the bound completion record or post-state"
  interop_stage_clean apply

  # A chezmoi apply that exits 0 but leaves drift reports why: what apply
  # itself printed, then the read-only `chezmoi status` lines still drifting.
  cat >"$tmp/interop-chezmoi-draft.json" <<'JSON'
{"domain":"chezmoi","target":"test-windows","operations":[{"type":"chezmoi-apply","kind":"chezmoi_state","id":"live","argv":["chezmoi","--no-tty","apply"]}]}
JSON
  CHEZMOI_STATUS_DRIFT=1 ROUNDHOUSE_CONFIG="$interop_config" "$interop_cli" collect \
    --target test-windows --section chezmoi --output "$tmp/interop-chezmoi-snapshot.jsonl" ||
    fail "interop chezmoi planning inventory did not complete"
  ROUNDHOUSE_CONFIG="$interop_config" "$interop_cli" seal-plan "$tmp/interop-chezmoi-draft.json" \
    "$tmp/interop-chezmoi-snapshot.jsonl" "$tmp/interop-chezmoi-plan.json" ||
    fail "a Windows chezmoi apply plan did not seal over the interop lane"
  interop_chezmoi_plan_id=$(jq -r '.plan_id' "$tmp/interop-chezmoi-plan.json")
  t_next_second
  interop_chezmoi_note='chezmoi: warning: .chezmoiscripts/run_onchange_after_10-register-task.ps1: skipped by fixture'
  if CHEZMOI_STATUS_DRIFT=1 CHEZMOI_APPLY_STDERR="$interop_chezmoi_note" \
    ROUNDHOUSE_CONFIG="$interop_config" "$interop_cli" apply-interop-plan \
    "$tmp/interop-chezmoi-plan.json" "$interop_chezmoi_plan_id" \
    "$tmp/interop-chezmoi-result.jsonl" 2>"$tmp/interop-chezmoi.err"; then
    fail "interop chezmoi apply reported success although drift remained"
  else
    interop_rc=$?
  fi
  [ "$interop_rc" -eq 70 ] || fail "interop chezmoi drift did not exit 70 (got $interop_rc)"
  assert_contains "$(cat "$tmp/interop-chezmoi.err")" \
    'Windows apply failed at verify: Chezmoi still reports drift after apply; output tail:'
  assert_contains "$(cat "$tmp/interop-chezmoi.err")" "$interop_chezmoi_note"
  assert_contains "$(cat "$tmp/interop-chezmoi.err")" '|  M .zshrc'
  jq -e -s --arg plan_id "$interop_chezmoi_plan_id" --arg note "$interop_chezmoi_note" '
    any(.[]; .kind == "operation" and .id == ("apply:" + $plan_id + ":0") and
      .data.phase == "verify" and .data.operation_status == "failed" and
      .data.output_tail == [$note, " M .zshrc"]) and
    any(.[]; .kind == "operation" and .id == ("apply:" + $plan_id) and .status == "partial" and
      .data.phase == "verify")
  ' "$tmp/interop-chezmoi-result.jsonl" >/dev/null ||
    fail "the chezmoi drift record did not carry the apply output and remaining status"
  interop_stage_clean apply-chezmoi-drift

  # The Node runtime switch over the interop lane. fnm in the "Windows"
  # profile (the POSIX layout pwsh uses off Windows) owns the npm globals;
  # the sealed fnm:node runs in apply-windows.ps1 with lib/node-runtime.sh's
  # semantics: carried into the target prefix before the flip, the hook run
  # under the new node, a failed hook restored and reported partial.
  if [ -n "$fleet_fixture_yq" ]; then
    ifn_root="$tmp/interop-fnm"
    ifn_dir="$ifn_root/fnm"
    mkdir -p "$ifn_root/bin" "$ifn_root/template/bin" "$ifn_root/store"
    cat >"$ifn_root/template/bin/node" <<'SH'
#!/usr/bin/env bash
self=$(CDPATH='' cd -P -- "$(dirname -- "$0")" && pwd -P)
case ${1:-} in
  --version) basename -- "$(dirname -- "$(dirname -- "$self")")" ;;
  # npm replacing itself runs as `node <prefix>/.../npm-cli.js ...`.
  */npm-cli.js) shift; exec "$self/npm" "$@" ;;
esac
SH
    cat >"$ifn_root/template/bin/npm" <<'SH'
#!/usr/bin/env bash
set -eu
prefix=$(dirname -- "$(CDPATH='' cd -P -- "$(dirname -- "$0")" && pwd -P)")
args=()
while [ $# -gt 0 ]; do
  case $1 in
    --prefix) prefix=$(CDPATH='' cd -P -- "$2" && pwd -P); shift 2 ;;
    *) args+=("$1"); shift ;;
  esac
done
set -- "${args[@]}"
state=$prefix/globals.json
[ -f "$state" ] || printf '{}\n' >"$state"
default=$(basename -- "$(dirname -- "$(CDPATH='' cd -P -- "$IFN_DIR/aliases/default" && pwd -P)")")
printf 'npm %s default=%s\n' "$*" "$default" >>"$IFN_LOG"
case "$1 ${2:-}" in
  "prefix --global") printf '%s\n' "$prefix" ;;
  "root --global") printf '%s/lib/node_modules\n' "$prefix" ;;
  "ls --global") jq -c '{dependencies:with_entries(.value = {version:.value})}' "$state" ;;
  "outdated --global") printf '{}\n' ;;
  "uninstall --global")
    shift 2
    for name in "$@"; do
      jq --arg n "$name" 'del(.[$n])' "$state" >"$state.next" && mv "$state.next" "$state"
      rm -rf "${prefix:?}/lib/node_modules/$name"
    done
    ;;
  "install --global")
    shift 2
    for spec in "$@"; do
      case $spec in --*) continue ;; esac
      case $spec in @*) name="@${spec#@}"; name="${name%@*}" ;; *) name="${spec%@*}" ;; esac
      jq --arg n "$name" --arg v "${spec##*@}" '.[$n] = $v' "$state" >"$state.next" && mv "$state.next" "$state"
      mkdir -p "$prefix/lib/node_modules/$name" "$prefix/bin"
      if [ "$name" = @example/svc ]; then
        printf '{"name":"%s","bin":{"svc":"cli.js"}}\n' "$name" >"$prefix/lib/node_modules/$name/package.json"
        cp "$IFN_HOOK" "$prefix/lib/node_modules/$name/cli.js"
        ln -sfn "../lib/node_modules/$name/cli.js" "$prefix/bin/svc"
      else
        printf '{"name":"%s"}\n' "$name" >"$prefix/lib/node_modules/$name/package.json"
      fi
    done
    ;;
  *) exit 64 ;;
esac
SH
    cat >"$ifn_root/svc" <<'SH'
#!/usr/bin/env bash
printf 'bin svc %s node=%s\n' "$*" "$(node --version)" >>"$IFN_LOG"
[ "${IFN_HOOK_FAIL:-0}" != 1 ]
SH
    cat >"$ifn_root/bin/fnm" <<'SH'
#!/usr/bin/env bash
set -eu
printf 'fnm %s\n' "$*" >>"$IFN_LOG"
case ${1:-} in
  list-remote) printf '%s\n' 'v24.2.0   (Krypton)' v26.0.0 v26.10.0 ;;
  install)
    dest=$FNM_DIR/node-versions/$2/installation
    if [ ! -d "$dest" ]; then
      mkdir -p "$dest/lib/node_modules/npm"
      cp -R "$IFN_TEMPLATE/bin" "$dest/bin"
      printf '{"name":"npm","version":"11.0.0"}\n' >"$dest/lib/node_modules/npm/package.json"
      printf '{"npm":"11.0.0"}\n' >"$dest/globals.json"
    fi
    ;;
  default)
    [ -d "$FNM_DIR/node-versions/$2/installation" ] || exit 1
    mkdir -p "$FNM_DIR/aliases"
    ln -sfn "$FNM_DIR/node-versions/$2/installation" "$FNM_DIR/aliases/default"
    ;;
  unalias) rm -f "$FNM_DIR/aliases/default" ;;
  *) exit 64 ;;
esac
SH
    chmod 755 "$ifn_root/template/bin/node" "$ifn_root/template/bin/npm" "$ifn_root/svc" "$ifn_root/bin/fnm"
    # yq alone, never its whole directory: that can hold a real ssh ahead of
    # the stub (/usr/bin on Linux runners).
    ln -sfn "$fleet_fixture_yq" "$ifn_root/bin/yq"
    printf '%s\n' 'packages:' '  svc: {npm: {name: "@example/svc", node_switch: [[svc, service]]}}' \
      >"$ifn_root/store/definitions.yaml"
    jq '.machines["test-windows"].package_managers = ["winget","npm"] |
      .node_switch_hooks = {"npm:@example/svc":[["svc","service"]]}' "$interop_config" >"$ifn_root/config.json"
    chmod 600 "$ifn_root/config.json"
    ifn_env() {
      env FNM_DIR="$ifn_dir" IFN_DIR="$ifn_dir" IFN_LOG="$ifn_root/calls.log" IFN_HOOK="$ifn_root/svc" \
        IFN_TEMPLATE="$ifn_root/template" ROUNDHOUSE_FLEET_STORE="$ifn_root/store" \
        ROUNDHOUSE_CONFIG="$ifn_root/config.json" \
        PATH="$ifn_root/bin:$PATH" "$@"
    }
    ifn_default() {
      basename -- "$(dirname -- "$(CDPATH='' cd -P -- "$ifn_dir/aliases/default" && pwd -P)")"
    }
    ifn_marker="$INTEROP_WINDOWS_HOME/.local/state/roundhouse/node-switch-inflight.json"
    ifn_env "$ifn_root/bin/fnm" install v26.0.0
    ifn_env "$ifn_root/bin/fnm" default v26.0.0
    ifn_env "$ifn_dir/aliases/default/bin/npm" install --global @example/svc@1.0.0 plain@2.0.0 npm@12.1.0
    ifn_env "$interop_cli" collect --target test-windows --section packages \
      --output "$tmp/ifn-snapshot.jsonl" || fail "the interop Node inventory did not complete"
    [ "$(jq -c 'select(.kind == "package" and .id == "fnm:node") | .data |
      [.installed_version,.candidate_version,.globals]' "$tmp/ifn-snapshot.jsonl")" = \
      '["v26.0.0","v26.10.0",{"@example/svc":"1.0.0","npm":"12.1.0","plain":"2.0.0"}]' ] ||
      fail "the native Windows collector did not report fnm:node over the interop lane"
    jq -n '{domain:"updates",target:"test-windows",operations:[{type:"package-upgrade",kind:"package",
      id:"fnm:node",candidate_version:"v26.10.0",argv:["fnm","default","v26.10.0"],
      carry:[{name:"@example/svc",version:"1.0.0"},{name:"plain",version:"2.0.0"}],
      hooks:[{package:"npm:@example/svc",argv:["svc","service"]}],
      required:[{package:"npm:@example/svc",argv:["svc","service"]}]}]}' >"$tmp/ifn-draft.json"
    ifn_env "$interop_cli" seal-plan "$tmp/ifn-draft.json" "$tmp/ifn-snapshot.jsonl" "$tmp/ifn-plan.json" ||
      fail "a Windows Node switch did not seal over the interop lane"
    t_next_second
    # A failed hook: the old default is restored and verified, nothing stays
    # recorded in flight, and the apply is partial.
    if ifn_env IFN_HOOK_FAIL=1 "$interop_cli" apply-interop-plan "$tmp/ifn-plan.json" \
      "$(jq -r '.plan_id' "$tmp/ifn-plan.json")" "$tmp/ifn-failed.jsonl" 2>"$tmp/ifn-failed.err"; then
      fail "a Windows Node switch whose hook failed was reported complete"
    else
      interop_rc=$?
    fi
    [ "$interop_rc" -eq 70 ] && [ "$(ifn_default)" = v26.0.0 ] && [ ! -e "$ifn_marker" ] ||
      fail "a failed Windows Node switch did not restore the old default (exit $interop_rc)"
    assert_contains "$(cat "$tmp/ifn-failed.err")" 'fnm default restored to v26.0.0'
    interop_stage_clean apply-node-hook-failure
    # v26.10.0 stays installed, which the record binds: re-collect and reseal.
    ifn_env "$interop_cli" collect --target test-windows --section packages \
      --output "$tmp/ifn-snapshot-2.jsonl" || fail "the second interop Node inventory did not complete"
    ifn_env "$interop_cli" seal-plan "$tmp/ifn-draft.json" "$tmp/ifn-snapshot-2.jsonl" "$tmp/ifn-plan-2.json" ||
      fail "the Windows Node switch did not reseal"
    t_next_second
    : >"$ifn_root/calls.log"
    ifn_env "$interop_cli" apply-interop-plan "$tmp/ifn-plan-2.json" "$(jq -r '.plan_id' "$tmp/ifn-plan-2.json")" \
      "$tmp/ifn-apply.jsonl" || fail "the sealed Windows Node switch did not complete over the interop lane"
    [ "$(ifn_default)" = v26.10.0 ] && [ ! -e "$ifn_marker" ] &&
      [ "$(jq -c . "$ifn_dir/node-versions/v26.10.0/installation/globals.json")" = \
        '{"npm":"12.1.0","@example/svc":"1.0.0","plain":"2.0.0"}' ] ||
      fail "the Windows Node switch did not carry every global into the new default"
    ! grep '^npm install' "$ifn_root/calls.log" | grep -qv 'default=v26.0.0' ||
      fail "the Windows Node switch installed into the target after the flip"
    grep -Fqx 'bin svc service node=v26.10.0' "$ifn_root/calls.log" ||
      fail "the Windows Node switch did not run its hook under the new node"
    [ "$(jq -c 'select(.kind == "package" and .id == "fnm:node") | [.data.installed_version,.data.globals]' \
      "$tmp/ifn-apply.jsonl")" = '["v26.10.0",{"@example/svc":"1.0.0","npm":"12.1.0","plain":"2.0.0"}]' ] ||
      fail "the Windows Node switch post-inventory did not show the carried globals under the new default"
    interop_stage_clean apply-node-switch
  fi
  unset WINGET_STATE_FILE INTEROP_WINDOWS_HOME ROUNDHOUSE_INTEROP_ROOT ROUNDHOUSE_INTEROP_PWSH
fi
