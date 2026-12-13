# roundhouse self-check — doctrine, skill and reference contract assertions.
#
# Sourced by scripts/test-roundhouse in a fixed order; not a
# standalone test file. See that driver for why.
# shellcheck shell=bash

fleet_agents_skill="$script_dir/../skills/fleet-agents/SKILL.md"
remote_control_reference="$script_dir/../references/codex-remote-control.md"
fleet_agents_text=$(cat "$fleet_agents_skill")
remote_control_text=$(cat "$remote_control_reference")

# Codex task dispatch leaves model and reasoning-effort choice to the task
# tool's own controls. Roundhouse keeps no model constants, no reference to the
# retired `railyard` model-routing skill, and no retired resolver ceremony
# (resolve/admit/claim/reconcile receipts, dispatch banners).
routing_retired_pattern='model-routing/v1|contractVersion|budgetEffect|claim-dispatch|admit\(requestId\)|model_routing_capability_unavailable|visible-provider bridge|visible-task authority|senderOwnerDigest|dispatch banner|harness-model-invocation|▸ <model>|Allocation:|shared routing dispatch|admitted and claimed'
routing_model_constant_pattern='(^|[^[:alnum:]_])((GPT|gpt)-[0-9]+[[:alnum:].-]*|Sol|Luna|Astra|Opus|Fable|Sonnet|Haiku)([^[:alnum:]_]|$)|claude-(opus|sonnet|haiku|fable)'
for routing_doc in "$script_dir"/../skills/*/SKILL.md "$script_dir"/../references/*.md \
  "$script_dir"/../../../docs/agents/*.md; do
  if grep -Fq 'model-routing' "$routing_doc"; then
    fail "$(basename "$routing_doc") references the retired railyard model-routing skill"
  fi
  if grep -Eq -- "$routing_retired_pattern" "$routing_doc"; then
    fail "$(basename "$(dirname "$routing_doc")")/$(basename "$routing_doc") still carries the retired model-routing resolver contract"
  fi
  if grep -Eq -- "$routing_model_constant_pattern" "$routing_doc"; then
    fail "$(basename "$(dirname "$routing_doc")")/$(basename "$routing_doc") embeds a model constant instead of using the task tool's own controls"
  fi
done

assert_contains "$fleet_agents_text" 'ROUNDHOUSE_CONFIG'
assert_contains "$fleet_agents_text" '${XDG_CONFIG_HOME:-$HOME/.config}/roundhouse/config.json'
assert_contains "$fleet_agents_text" "use each"
assert_contains "$fleet_agents_text" 'guess an SSH alias'
assert_contains "$fleet_agents_text" 'fleet-wide inventory/readiness matrix'
assert_contains "$fleet_agents_text" 'update every installed'
assert_contains "$fleet_agents_text" 'Do not install other catalog entries'
assert_contains "$fleet_agents_text" 'EACH_INSTALLED_PLUGIN@MARKETPLACE'
assert_contains "$fleet_agents_text" 'freeze a'
assert_contains "$fleet_agents_text" 'outside-marketplace record to be unchanged'
assert_contains "$fleet_agents_text" 'Update `roundhouse@novotnyllc` last'
assert_contains "$fleet_agents_text" 'Report before/after versions per'
# Codex follows its own startup sync: the routine triggers it and never
# upgrades then "updates" (the upgrade already reinstalled the plugins).
assert_ordered "$fleet_agents_skill" \
  'codex plugin marketplace list --json' \
  'codex-plugin-hooks.mjs" sync ROOT REVISION'
assert_contains "$fleet_agents_text" 'Do not run `codex plugin marketplace upgrade` followed by'
assert_contains "$fleet_agents_text" 'never send or interpolate'
assert_contains "$fleet_agents_text" '"$TARGET_CLI" verify-executor'
assert_contains "$fleet_agents_text" 'previously resolved and verified `"$TARGET_CLI"`'
assert_contains "$fleet_agents_text" 'integrity-gated `-ApproveCodexPluginHooks` path'
assert_contains "$fleet_agents_text" 'only pre-helper fallback'
assert_contains "$fleet_agents_text" 'codex plugin add roundhouse@novotnyllc --json'
assert_ordered "$fleet_agents_skill" \
  'claude plugin marketplace update MARKETPLACE' \
  'claude plugin update EACH_INSTALLED_PLUGIN@MARKETPLACE --scope user'
# Workflow owners declare plugin dependencies; Roundhouse executes their
# authorized desired state without recreating a removed behavior plugin.
if grep -Eiq 'ponytail|compound-engineering' \
  "$fleet_agents_skill" "$script_dir/../skills/fleet-hosts/SKILL.md" \
  "$script_dir/../skills/fleet-update/SKILL.md"; then
  fail "fleet instructions hardcode a workflow plugin dependency"
fi
if grep -Eiq 'premium model|cheap-model child|mechanical-tier work' \
  "$script_dir/../skills/fleet-update/SKILL.md"; then
  fail "fleet-update prescribes model selection instead of executing owner-supplied policy"
fi
assert_contains "$fleet_agents_text" 'Plugin dependencies belong to the workflow that declares them'
assert_contains "$fleet_agents_text" 'Do not infer dependencies from the presence of another plugin'
assert_contains "$remote_control_text" '`list_projects`'
assert_contains "$remote_control_text" '`create_thread`'
assert_contains "$remote_control_text" '`wait_threads`'
assert_contains "$remote_control_text" '`wait_threads` (plus
`set_thread_archived` only when archival is explicitly authorized)'
assert_contains "$remote_control_text" 'An absent eager tool listing is not evidence'
assert_contains "$remote_control_text" 'owner-controlled policy permits the
destination'"'"'s provider, tenant, audience, and data class'
assert_contains "$remote_control_text" 'Block an
unknown destination'
assert_contains "$remote_control_text" 'Never spawn a trial task'
assert_contains "$remote_control_text" 'no broader than the parent'"'"'s (`child <=
parent`)'
case $remote_control_text in
  *'only for an operation the user explicitly'*)
    fail "remote-control reference still gates visible-task creation on an explicit request"
    ;;
esac
assert_contains "$remote_control_text" "task tool's own model and effort controls"
assert_contains "$remote_control_text" 'report that instead of silently
substituting'
assert_contains "$remote_control_text" 'Do not copy model names, effort
defaults, or routing tables into Roundhouse'
assert_contains "$remote_control_text" 'Model choice never relaxes the 48 KiB'
assert_contains "$remote_control_text" 'Every remote-control operation starts a new visible task'
assert_contains "$remote_control_text" 'Never resume,'
assert_contains "$remote_control_text" 'Reuse only the tool-availability result'
assert_contains "$remote_control_text" 'never a `list_projects` response or project ID'
assert_contains "$remote_control_text" 'Pass that same object'
assert_contains "$remote_control_text" '`projectId`'
assert_contains "$remote_control_text" '`hostDisplayName` matches the configured `codex_host`'
assert_contains "$remote_control_text" 'Retain its opaque'
assert_contains "$remote_control_text" 'environment: { type: "local" }'
assert_contains "$remote_control_text" '`Unknown projectId`'
assert_contains "$remote_control_text" 'controller invocation error'
assert_contains "$remote_control_text" 'whether or not'
assert_contains "$remote_control_text" 'discard every prior project object and ID'
assert_contains "$remote_control_text" 'reconstruct, cache, or copy an ID'
assert_contains "$remote_control_text" '`set_thread_archived`'
assert_contains "$remote_control_text" '`fork_thread`'
assert_contains "$remote_control_text" '`handoff_thread`'
assert_contains "$remote_control_text" 'Follow-ups are allowed only on the new task'
assert_contains "$remote_control_text" 'The controller that creates the task owns its full lifecycle'
assert_contains "$remote_control_text" 'it leaves that exact new task completed and
resumable'
assert_contains "$remote_control_text" 'Never archive a completed task, delete its worktree, or delete the
task itself without'
assert_contains "$remote_control_text" 'archival, worktree cleanup, and task deletion are independent grants'
assert_contains "$remote_control_text" 'archive-only grant never deletes a worktree or the task'
assert_contains "$remote_control_text" 'never archives or deletes the task'
assert_contains "$remote_control_text" 'deletion-only grant never archives
the task or cleans its worktree'
assert_contains "$remote_control_text" 'Only when worktree cleanup was explicitly'
assert_contains "$remote_control_text" 'Only when
archival was explicitly authorized'
assert_contains "$remote_control_text" 'task title, brief, attachment, inherited
history, or follow-up'
assert_contains "$remote_control_text" 'do not assume archive removes it'
assert_contains "$remote_control_text" 'Never use raw filesystem deletion or force'
assert_contains "$remote_control_text" 'client task ID'
assert_contains "$remote_control_text" '`unavailableHosts`'
assert_contains "$remote_control_text" 'matching both the configured'
for native_status in tool_surface_missing host_offline saved_project_missing native_evidence_unavailable task_creation_failed task_cleanup_failed executor_mismatch executor_or_plugin_failure; do
  assert_contains "$remote_control_text" "$native_status"
done
assert_contains "$remote_control_text" 'does not require or preflight the Roundhouse executor'
# Windows remote-control targets follow Codex's own startup sync too.
assert_ordered "$remote_control_reference" \
  'codex plugin marketplace list --json' \
  'codex-plugin-hooks.mjs" sync --codex-executable "RESOLVED-CODEX-EXE" ROOT REVISION'
assert_contains "$remote_control_text" 'Do not run `codex plugin marketplace upgrade` followed by'
assert_contains "$remote_control_text" 'applicable Codex'
assert_contains "$remote_control_text" 'Claude harnesses'
assert_contains "$remote_control_text" 'native PowerShell only'
assert_contains "$remote_control_text" '`claude plugin list --json`'
assert_contains "$remote_control_text" 'de-duplicated set'
assert_contains "$remote_control_text" 'Attempt every'
assert_contains "$remote_control_text" 'do not install'
assert_contains "$remote_control_text" 'outside-marketplace'
assert_contains "$remote_control_text" 'Update `roundhouse@novotnyllc` last'
assert_contains "$remote_control_text" 'Report every before/after version'
assert_contains "$remote_control_text" 'mark only the Claude harness unavailable'
assert_contains "$remote_control_text" 'WSL or SSH are prohibited'
assert_contains "$remote_control_text" 'Treat Codex and Claude harness failures independently'
case $remote_control_text in
  *'Claude is not applicable to `codex-remote-control`'*)
    fail "remote-control routine still excludes native Claude"
    ;;
esac
assert_ordered "$remote_control_reference" \
  'claude plugin marketplace update MARKETPLACE' \
  'claude plugin update EACH_INSTALLED_PLUGIN@MARKETPLACE --scope user'
assert_contains "$fleet_agents_text" 'may run the native Claude CLI in the visible native PowerShell'

# --- desired-state sync: the runbook and the dispatch table, together ---

# The skill carries the RUNBOOK for the verbs the CLI actually dispatches. The
# doc and the dispatch table fall together or this suite goes green while the
# skill lies — which is exactly what the excision-era stub was guarding against
# in the other direction.
assert_contains "$fleet_agents_text" '## Desired-state sync'
assert_contains "$fleet_agents_text" 'docs/specs/2026-08-06-dsc-storage-design-v2.md'
# Nothing user-facing calls this system a version of itself. It is presented
# unversioned; only the spec FILENAME carries the label it was written under.
case ${fleet_agents_text//docs\/specs\/2026-08-06-dsc-storage-design-v2.md/} in
  *[Vv]2*) fail "fleet-agents presents the system as a version of itself" ;;
esac
for sync_excised_command in sync-init sync-refresh-signers sync-fetch \
    sync-run-begin sync-lease sync-verdict sync-apply sync-materialize \
    sync-effective sync-status sync-pending sync-finding; do
  ! grep -Fq -- "$sync_excised_command" "$cli" ||
    fail "the CLI entrypoint still carries $sync_excised_command"
  case $fleet_agents_text in
    *"$sync_excised_command"*)
      fail "fleet-agents still documents the v1 verb $sync_excised_command" ;;
  esac
done

# Every verb the runbook names is a verb the CLI dispatches, and every fleet
# verb the CLI dispatches is named in the runbook. A documented command that
# does not exist and an undocumented command that does are the same bug.
for fleet_documented_verb in fleet-init fleet-enroll fleet-verify-remote \
    fleet-set-remote fleet-seed fleet-doctor fleet-explain fleet-run \
    fleet-review fleet-apply fleet-accept fleet-hold fleet-pending \
    fleet-journal fleet-finding fleet-lock fleet-unlock fleet-rollback \
    fleet-adopt-pin fleet-add fleet-join fleet-remove fleet-renew \
    fleet-reparent fleet-reconstitute fleet-checkpoint fleet-reroot; do
  grep -Eq "^  $fleet_documented_verb\)" "$cli" ||
    fail "fleet-agents documents $fleet_documented_verb, which has no dispatch arm"
  assert_contains "$fleet_agents_text" "$fleet_documented_verb"
done
for fleet_dispatched_verb in $(grep -Eo '^  fleet-[a-z-]+\)' "$cli" |
    tr -d ' )'); do
  assert_contains "$fleet_agents_text" "$fleet_dispatched_verb"
done

# The enrollment sequence, in order, and the gate in the middle of it. The
# first push REFUSES without fleet-verify-remote, so a runbook that omits it
# walks every new host into a refusal it has no name for.
#
# `fleet-enroll` before `fleet-verify-remote` is also §3.3's brick ordering:
# [signing] must follow key existence, and the roster commit that IS the
# genesis cannot come before the key it lists.
assert_ordered "$fleet_agents_skill" 'roundhouse fleet-init' 'roundhouse fleet-enroll'
assert_ordered "$fleet_agents_skill" 'roundhouse fleet-enroll' 'roundhouse fleet-verify-remote'
assert_ordered "$fleet_agents_skill" 'roundhouse fleet-verify-remote' 'roundhouse fleet-seed'
assert_ordered "$fleet_agents_skill" 'roundhouse fleet-seed' \
  'roundhouse fleet-run --fast    # the first convergence'
assert_contains "$fleet_agents_text" '**the first push
refuses without it**'
assert_contains "$fleet_agents_text" 'an unreachable remote is **inconclusive and never
satisfies the gate**'

# The properties that make the supervised surface safe, stated rather than
# implied: a verdict binds to a digest, and none of these verbs publishes.
assert_contains "$fleet_agents_text" '**Every one of them writes into the
working copy and stops**'
assert_contains "$fleet_agents_text" '**A verdict binds to a digest.**'
assert_contains "$fleet_agents_text" 'A stale `pass` fails exactly like an
  absent one'
assert_contains "$fleet_agents_text" 'refused rather than silently
redacted'

# The trust ratchet, stated rather than implied. Each of these is a property a
# reader has to be able to find in the runbook, because getting any of them
# wrong turns a containment story into a fleet outage.
assert_contains "$fleet_agents_text" 'signed by a
key the file already trusted one commit earlier'
assert_contains "$fleet_agents_text" '**no CA, no certificate, no authority key**'
assert_contains "$fleet_agents_text" '**Leaves may not sponsor**'
assert_contains "$fleet_agents_text" '**cleanup metadata and nothing else**'
# The store id is the genesis commit id and is an OUTPUT, never a paste.
assert_contains "$fleet_agents_text" '**genesis commit id**'
assert_contains "$fleet_agents_text" 'It is an *output* of setup'
# Removal freezes at position in history; the KRL is retroactive and total.
assert_contains "$fleet_agents_text" '**Revocation lives in the chain, and position in history decides validity.**'
assert_contains "$fleet_agents_text" '**The KRL is the emergency lever, not the default.**'
assert_contains "$fleet_agents_text" 'freeze at position in
history'
assert_contains "$fleet_agents_text" 'fleet-adopt-pin PLUGIN PIN.json` is advisory'
assert_contains "$fleet_agents_text" 'Clear stale join requests'
assert_contains "$fleet_agents_text" 'Require fresh consent'
# Checkpoints are tags and the archive is part of the protocol.
assert_contains "$fleet_agents_text" '**A
bookmark does not do this.**'
assert_contains "$fleet_agents_text" '**The archive ref is part of the protocol, not hygiene.**'
assert_contains "$fleet_agents_text" 'Delegated owner-authority receipts'
assert_contains "$fleet_agents_text" 'fleet-reroot --authority-receipt'
assert_contains "$fleet_agents_text" 'atomically consumes the file before'
assert_contains "$fleet_agents_text" 'Railyard follow-up: its trusted in-process `user-turn-attestor`'
# The residuals, named rather than hidden.
assert_contains "$fleet_agents_text" '**Instruction-chain compromise has no technical mitigation.**'
assert_contains "$fleet_agents_text" '**Availability is out of scope.**'

# The conflict posture, and the boundary on agent resolution.
assert_contains "$fleet_agents_text" '**Publication-silent while a conflict is open.**'
assert_contains "$fleet_agents_text" 'Anything the ladder cannot decide on evidence **holds and
  is reported by name**'
# Rollback is the ordinary path, and --now is bound rather than a switch.
assert_contains "$fleet_agents_text" 'Rollback is **not a special path**'
assert_contains "$fleet_agents_text" 'A bypass nobody counts is a
bypass that becomes routine'
# B-1, recorded where a reader will look for it rather than only in the plan.
assert_contains "$fleet_agents_text" '**platform and groups
only**'
# The privilege-broker seam is unchanged by the storage redesign: the U1/U2
# lane is exactly what phase 1 must not touch.
assert_contains "$fleet_agents_text" 'Desired state lives here; root-touching authority lives with the privilege
broker per `docs/specs/2026-08-06-unattended-privileged-updates.md`'
assert_contains "$fleet_agents_text" 'must not change without
cross-checking the sibling spec'


# The per-type state-alignment capability table (spec open item 2).
assert_contains "$fleet_agents_text" '### State-alignment capability per item type'
assert_contains "$fleet_agents_text" 'claude plugin enable\|disable PLUGIN@MARKETPLACE --scope user'
assert_contains "$fleet_agents_text" 'no enable/disable verb — presence only'
assert_contains "$fleet_agents_text" 'hooks.state."HOOK-KEY".enabled'
assert_contains "$fleet_agents_text" 'host-local trust and is never synced'
assert_contains "$fleet_agents_text" 'only *state* falls back to config edits'
# The verbs are stated as VERIFIED against named harness versions, and the
# Codex row no longer claims a plugin enable/disable verb that does not exist.
assert_contains "$fleet_agents_text" 'verified against claude 2.1.222 / codex-cli 0.146.0'
assert_contains "$fleet_agents_text" '`[plugins."PLUGIN@MARKETPLACE"] enabled` key in `~/.codex/config.toml`'
case $fleet_agents_text in
  *'unverified per-harness'*)
    fail "fleet-agents still hedges the capability verbs as unverified" ;;
  *'codex plugin enable'* | *'codex plugin disable'*)
    fail "fleet-agents still claims a codex plugin enable/disable verb" ;;
esac

# One owned scheduler entry per host survives the excision; the prompt it runs
# no longer drives a sync run, and no second entry appears in its place.
fleet_update_skill="$script_dir/../skills/fleet-update/SKILL.md"
fleet_update_text=$(cat "$fleet_update_skill")
assert_contains "$fleet_update_text" 'exactly one owned scheduler
entry per host'
assert_contains "$fleet_update_text" 'Two local runners racing one
plugin cache is the failure this prevents'
assert_contains "$fleet_update_text" 'so a second entry is never
added'
# The one owned entry now runs `fleet-run`, and it ABSORBS the older
# autoupdate entry rather than sitting beside it. A host carrying both is the
# double-runner the singularity rule exists to prevent, so the absorption is
# asserted by name — a doc that merely says "one entry" while the old one is
# still loaded is a doc that reads true and is false.
assert_contains "$fleet_update_text" 'it runs `roundhouse fleet-run`'
assert_contains "$fleet_update_text" '**Absorb, never duplicate**'
assert_contains "$fleet_update_text" 'com.novotnyllc.roundhouse.autoupdate'
assert_contains "$fleet_update_text" 'unload it and set it aside (renamed `.absorbed`, never deleted) in the
same step that installs the fleet entry'
assert_contains "$fleet_update_text" 'roundhouse fleet-run --fast'
assert_contains "$fleet_update_text" 'roundhouse fleet-run --full'
# All three platforms, because a scheduler section that only says "launchd"
# leaves two thirds of this fleet with nothing scheduled.
assert_contains "$fleet_update_text" 'com.novotnyllc.roundhouse.fleet-fast.plist'
assert_contains "$fleet_update_text" 'com.novotnyllc.roundhouse.fleet-full.plist'
assert_contains "$fleet_update_text" 'roundhouse fleet-schedule install'
assert_contains "$fleet_update_text" 'systemd **user** timer pair'
assert_contains "$fleet_update_text" 'per-user** scheduled task'
case $fleet_update_text in
  *'Windows hook helper exits 69'*'`PATH node`'*'`CODEX-BUNDLED node`'*'`Claude-bundled node`'*'WSL interop recovery'*) ;;
  *) fail "fleet-update omits Windows hook runtime diagnostics or WSL recovery" ;;
esac
case $fleet_update_text in
  *'three-phase sync run'*)
    fail "fleet-update still schedules the deleted three-phase sync run"
    ;;
  *'autoupdate.plist'*)
    fail "fleet-update still schedules the superseded autoupdate entry"
    ;;
esac
# The lock's exit codes, as the code actually uses them: an ordinary overlap
# exits 0 and only a STALE lock is 75. The skill used to promise 75 for the
# ordinary case, so anyone alerting on it got a signal that never fires — and
# that compounded the meta-less lock, which reported `ok` while wedging every
# later run.
assert_contains "$fleet_update_text" 'a second run finds the lock
held and exits 0 without acting'
assert_contains "$fleet_update_text" 'Exit 75 is the STALE-lock refusal'
assert_contains "$fleet_update_text" 'whose `meta.json` is missing so its age cannot be read'
# A scheduled run may carry verified trust, never grant first-time approval.
assert_contains "$fleet_update_text" 'managed automatic path'
assert_contains "$fleet_update_text" 'Automatic approval only carries existing trust'
assert_contains "$fleet_update_text" 'Manual approval requires explicit consent'
case $fleet_update_text in
  *'approve-codex-plugin-hooks'*|*'codex-plugin-hooks.ps1 approve'*|*'codex-plugin-hooks.mjs approve'*)
    fail "fleet-update directs the operator to a bare hook approval command" ;;
esac
assert_contains "$fleet_update_text" '`privilege_lane: "disabled"` or a `legacy` route'
assert_contains "$fleet_update_text" 'opts out of scheduled apt actions'
assert_contains "$fleet_update_text" 'lookup-privilege-result PLAN INDEX OUTPUT'
assert_contains "$fleet_update_text" 'Never resubmit'
assert_contains "$fleet_update_text" '`install_scope: "user"`'
assert_contains "$fleet_update_text" '`--scope user`'
assert_contains "$fleet_update_text" 'Refuse remote mixed plans containing ordinary operations'
assert_contains "$fleet_update_text" '$SHELL -lc'

# fleet-hosts carries the store-credential lifecycle and the restore sequence.
fleet_hosts_skill="$script_dir/../skills/fleet-hosts/SKILL.md"
fleet_hosts_text=$(cat "$fleet_hosts_skill")
assert_contains "$fleet_hosts_text" 'an SSH deploy key generated on the host and
   kept in `~/.ssh`, or a token held by a credential helper'
assert_contains "$fleet_hosts_text" '**Never embed
   the credential in the remote URL**'
assert_contains "$fleet_hosts_text" 'Scope it to the single private
   store repository and reuse it for nothing else'
assert_contains "$fleet_hosts_text" '`expected_hostname` and `expected_user`'
assert_contains "$fleet_hosts_text" 'consent for persistent access'
assert_contains "$fleet_hosts_text" 'Removal cascades to those leaves'
assert_contains "$fleet_hosts_text" '`joins/<host>.yaml`'
assert_ordered "$fleet_hosts_skill" 'fleet-remove HOST' '**Config removal**'
assert_contains "$fleet_hosts_text" '**Revoke the store credential alongside SSH trust**'
assert_contains "$fleet_hosts_text" '## Restore a host'
assert_contains "$fleet_hosts_text" 'configs plus a shopping list'
assert_contains "$fleet_hosts_text" '**Read first**'
assert_contains "$fleet_hosts_text" 'cannot restore secrets, per-machine auth, or
SSH identity'
for sync_restore_step in \
    '**Enrollment** — run the add-a-host flow above for X' \
    '**Store credentials** — provision X'"'"'s own store credential' \
    '**Materialize file-carried surfaces**' \
    '**Replay manager installs**' \
    '**Per-artifact reauth**'; do
  assert_contains "$fleet_hosts_text" "$sync_restore_step"
done
assert_ordered "$fleet_hosts_skill" '**Enrollment** — run the add-a-host flow' \
  '**Store credentials** — provision X'
assert_ordered "$fleet_hosts_skill" '**Store credentials** — provision X' \
  '**Materialize file-carried surfaces**'
assert_ordered "$fleet_hosts_skill" '**Materialize file-carried surfaces**' \
  '**Replay manager installs**'
assert_ordered "$fleet_hosts_skill" '**Replay manager installs**' \
  '**Per-artifact reauth**'

readiness_skill="$script_dir/../skills/fleet-readiness/SKILL.md"
[ -f "$readiness_skill" ] || fail "fleet-readiness skill is missing"
grep -Fx 'name: fleet-readiness' "$readiness_skill" >/dev/null ||
  fail "fleet-readiness frontmatter name is missing"
jq -e '.skills | index("./skills/fleet-readiness") != null' \
  "$script_dir/../.claude-plugin/plugin.json" >/dev/null ||
  fail "Claude manifest does not expose fleet-readiness"
readiness_text=$(cat "$readiness_skill")
assert_contains "$readiness_text" 'Run `roundhouse fleet-readiness [HOST]...` first.'
assert_contains "$readiness_text" 'check chezmoi: chezmoi is an optional personal integration'
assert_contains "$readiness_text" 'optional personal integration, not a fleet'
assert_contains "$readiness_text" '`roundhouse fleet-doctor`, whose contract lives in'
assert_contains "$readiness_text" 'never duplicate or'
assert_contains "$readiness_text" 'paraphrase them here'

# Browser automation (Ardia + agentcookie): non-secret cookie sync only, with
# every guardrail present, and credentials owned by Roundhouse + 1Password.
fleet_auth_text=$(cat "$script_dir/../skills/fleet-auth/SKILL.md")
auth_reference_text=$(cat "$script_dir/../references/agent-settings-and-auth.md")
for cookie_guardrail in \
  'version `v1.10.0` or later' \
  '--skip-secrets --skip-local-storage --skip-dbsc-suspect' \
  'IndexedDB export is explicitly disabled' \
  'Partitioned cookies are never transferred.' \
  'Fail-closed source-side `policy: allowlist`' \
  'separate source configs' \
  '127.0.0.1:9223' \
  'skip_chrome_sqlite: true' \
  'dedicated, isolated automation browser profile or VM' \
  '`blocklist.yaml`, `source.yaml`, and' \
  'Windows and WSL hosts omit all of it' \
  '`keys/<peer>.json`' \
  '`*/browser/*`' \
  'AGENTCOOKIE_SYNC_INDEXEDDB=0' \
  'fleet_sweep_gate'; do
  assert_contains "$fleet_agents_text" "$cookie_guardrail"
done
assert_contains "$fleet_hosts_text" '`agentcookie pair`'
assert_contains "$fleet_hosts_text" 'exits with an error'
assert_contains "$fleet_hosts_text" 'generate the one-time code'
assert_contains "$fleet_hosts_text" 'pairing URL, and code'
assert_contains "$fleet_hosts_text" 'device-bound session credentials (DBSC)'
assert_ordered "$fleet_hosts_skill" 'remove the host'"'"'s peer and every alias' \
  'rotate any shared key'
assert_ordered "$fleet_hosts_skill" 'rotate any shared key' 'reload the source'
assert_ordered "$fleet_hosts_skill" 'reload the source' 'verify the retired identity is denied'
assert_contains "$fleet_hosts_text" 'purge browser, sidecar, and adapter copies'
assert_contains "$fleet_hosts_text" 'revoke its sessions at each issuing'
assert_contains "$fleet_hosts_text" 'post-revocation rotation'
assert_contains "$fleet_hosts_text" '`needs-rotation`'
for auth_doc_text in "$fleet_auth_text" "$auth_reference_text"; do
  assert_contains "$auth_doc_text" '1Password `op://`'
  assert_contains "$auth_doc_text" 'Secrets'
  assert_contains "$auth_doc_text" '`agentcookie-sync`'
  assert_contains "$auth_doc_text" '`agentcookie doctor`'
  assert_contains "$auth_doc_text" '`--skip-secrets`'
done
assert_contains "$fleet_auth_text" 'A denied-case pass is mandatory'
assert_contains "$fleet_auth_text" 'treats sync-all as informational and exits 0'
assert_contains "$fleet_auth_text" 'partitioned cookie and require it to be absent from the exact'
assert_contains "$readiness_text" 'lists both equal the approved domains'
assert_contains "$readiness_text" '`browser-automation`'
assert_contains "$readiness_text" 'allowed, denied, and partitioned-cookie cases'
ROUNDHOUSE_CONFIG="$script_dir/../config.example.json" "$cli" validate-config >/dev/null ||
  fail "config.example.json does not pass validate-config"
jq -e '.auth_artifacts["agentcookie-sync"] |
  (has("path") or has("paths") or has("secret_ref") | not) and
  .strategy == "ignore" and .verify == ["agentcookie","doctor"]' \
  "$script_dir/../config.example.json" >/dev/null ||
  fail "config.example.json agentcookie-sync entry is not pathless and status-only"
