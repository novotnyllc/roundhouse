# roundhouse self-check — §6/§6.1/§10 run driver: cadence and jitter, the
# apply layer's per-category answers, the evidence the §8.2b ladder decides
# on, seeding, and the push-nudge.
#
# No jj and no store repository: everything here is pure file and arithmetic
# logic, which is the seam §12.1 draws. The repository half of the run driver
# lives in tests/93-jj-run.sh.
#
# Sourced by scripts/test-roundhouse in a fixed order; not a
# standalone test file. See that driver for why.
# shellcheck shell=bash

if [ -n "$fleet_fixture_yq" ]; then
  printf 'run: §6.1 cadence, apply layer, evidence, seed, nudge\n'
  (
    set -eu
    PATH=$fleet_fixture_path
    export PATH
    # shellcheck source=/dev/null
    ROUNDHOUSE_LIB_ONLY=1 . "$cli"

    run_root="$tmp/run"
    run_store="$run_root/store"
    mkdir -p "$run_store/hosts" "$run_root/layers/hosts"
    ROUNDHOUSE_FLEET_STORE=$run_store
    HOME="$run_root/home"
    export ROUNDHOUSE_FLEET_STORE HOME
    mkdir -p "$HOME"

    # A refused group scalar wipes out the fleet state before the host map
    # replaces it. The host then defaults to enabled. Also keep the duplicate
    # refused write held and the fully overridden item out of the hold set.
    (
      layers="$run_root/class-holds"
      mkdir -p "$layers/before" "$layers/work" "$layers/reviewed/hosts" "$layers/reviewed/groups/new"
      printf 'plugins: {x: {state: disabled}}\n' >"$layers/reviewed/fleet.yaml"
      printf 'groups: [new]\nplugins: {x: {marketplace: approved}}\npackages: {masked: local}\n' \
        >"$layers/reviewed/hosts/vireo.yaml"
      printf 'packages: {joined: forbidden}\n' >"$layers/reviewed/groups/new.yaml"
      printf 'plugins: {x: enabled}\npackages: {joined: forbidden, masked: forbidden}\n' \
        >"$layers/reviewed/groups/new/extra.yaml"
      held=$(fleet_run_changed_items "$layers/before" "$layers/reviewed" "$layers/reviewed" \
        groups/new/extra.yaml "$layers/work" vireo)
      [ "$held" = $'packages.joined\nplugins.x' ] || fail "wrong group class holds: $held"
    )

    # --- the pass flush keeps current state and journals changes plus heartbeats ---
    (
      run_batch_store="$run_root/journal-batch/store"
      for run_batch_at in 2026-08-07T23:40:00Z 2026-08-07T23:55:00Z \
        2026-08-08T00:10:00Z 2026-08-08T00:30:00Z; do
        fleet_run_batch_open "$run_root/journal-batch/queue"
        fleet_run_applied_queue "$run_batch_store" vireo packages.journal-applied d1 "$run_batch_at"
        fleet_run_journal_queue "$run_batch_store" vireo packages.journal-applied d1 applied "$run_batch_at"
        fleet_run_journal_queue "$run_batch_store" vireo packages.journal-satisfied d1 satisfied "$run_batch_at"
        fleet_run_journal_queue "$run_batch_store" vireo packages.journal-held d1 held "$run_batch_at" canary
        fleet_run_batch_flush "$run_batch_store" vireo
      done
      fleet_journal_entries "$run_batch_store" vireo | jq -es '
        . == [("2026-08-07T23:40:00Z", "2026-08-08T00:10:00Z") as $at |
          ("applied", "satisfied", "held") as $outcome |
          {item:("packages.journal-" + $outcome), digest:"d1", outcome:$outcome, at:$at}]
      ' >/dev/null || fail "the pass flush did not journal each outcome once per UTC day"
      fleet_record_read "$run_batch_store/applied/vireo.yaml" '{}' | jq -e '
        .items == {"packages.journal-applied": {digest:"d1", at:"2026-08-08T00:30:00Z"}}
      ' >/dev/null || fail "journal filtering changed the applied record for the latest pass"

      (
        fleet_journal_state_filter() { return 1; }
        fleet_run_journal_queue "$run_batch_store" vireo packages.journal-applied d1 held \
          2026-08-08T00:40:00Z canary
        fleet_run_journal_queue "$run_batch_store" vireo packages.journal-satisfied d1 satisfied \
          2026-08-08T00:40:00Z
        fleet_run_batch_flush "$run_batch_store" vireo
      )
      fleet_run_journal_queue "$run_batch_store" vireo packages.journal-applied d1 applied \
        2026-08-08T00:50:00Z
      fleet_run_batch_flush "$run_batch_store" vireo
      fleet_journal_entries "$run_batch_store" vireo | jq -es '
        map(select(.at >= "2026-08-08T00:40:00Z") | [.item, .outcome, .at]) ==
        [["packages.journal-applied", "held", "2026-08-08T00:40:00Z"],
         ["packages.journal-satisfied", "satisfied", "2026-08-08T00:40:00Z"],
         ["packages.journal-applied", "applied", "2026-08-08T00:50:00Z"]]
      ' >/dev/null || fail "the pass flush lost journal rows during or after filter failure"
    )

    printf 'run: journal batch fixture passed\n'

    # Rule 5 sees the latest confirmation even with one journal row per day.
    (
      run_rule_store="$run_root/rule-5/store"
      printf '%s\n' vireo wren >"$run_root/rule-5-hosts"
      fleet_journal_append "$run_rule_store" vireo \
        '{"item":"packages.example","digest":"a","outcome":"applied","at":"2026-08-07T08:00:00Z"}'
      fleet_journal_append "$run_rule_store" wren \
        '{"item":"packages.example","digest":"b","outcome":"applied","at":"2026-08-07T09:00:00Z"}'
      fleet_applied_record "$run_rule_store" vireo packages.example a 2026-08-07T10:00:00Z
      run_rule_evidence() {
        jq -cn --arg value "$1" \
          --arg at "$(fleet_run_journal_at "$run_rule_store" packages.example "$1" "$run_root/rule-5-hosts")" \
          '{grounded:{value:$value,journal_at:$at},asserted:{session:"scheduled/agent"}}'
      }
      run_rule_decision=$(fleet_run_evidence packages.example 1500 \
        "$(run_rule_evidence a)" "$(run_rule_evidence b)" | fleet_resolve_decide)
      printf '%s\n' "$run_rule_decision" | jq -e '.rule == 5 and .verdict == "mine"' >/dev/null ||
        fail "Rule 5 missed the later applied confirmation: $run_rule_decision"
    )
    printf 'run: latest applied confirmation fixture passed\n'

    # A direct journal write must not race the run's batched append.
    (
      ROUNDHOUSE_FLEET_STORE="$run_root/journal-writer/store"
      mkdir -p "$ROUNDHOUSE_FLEET_STORE"
      fleet_record_write "$(fleet_identity_path)" '{"name":"vireo"}'
      run_writer_entry="$run_root/journal-entry.json"
      printf '%s\n' '{"item":"packages.git","digest":"d1","outcome":"held","at":"2026-08-08T01:00:00Z"}' \
        >"$run_writer_entry"
      run_writer_lock=$(fleet_lock_path)
      fleet_lock_acquire "$run_writer_lock"
      run_writer_nonce=$fleet_lock_nonce_held
      run_writer_status=0
      run_writer_error=$(fleet_journal_command "$run_writer_entry" 2>&1) ||
        run_writer_status=$?
      [ "$run_writer_status" -eq 75 ] &&
        [[ $run_writer_error == *'retry fleet-journal when the run finishes'* ]] &&
        [ ! -e "$ROUNDHOUSE_FLEET_STORE/journal" ] &&
        [ "$(fleet_lock_identity "$run_writer_lock")" = "$run_writer_nonce" ] ||
        fail "fleet-journal did not refuse the held run lock (exit $run_writer_status): $run_writer_error"
      fleet_lock_release "$run_writer_lock" "$run_writer_nonce"
      fleet_journal_command "$run_writer_entry" >/dev/null
      [ ! -e "$run_writer_lock" ] &&
        fleet_journal_entries "$ROUNDHOUSE_FLEET_STORE" vireo | cmp - "$run_writer_entry" ||
        fail "fleet-journal did not append the entry and release its run lock"
    )
    printf 'run: direct journal lock fixture passed\n'

    # Failed cask installs leave empty directories, but a fresh directory or
    # one still holding files belongs to its installer. The pass's EXIT trap
    # must reap them even when the fast poll floor skips convergence.
    (
      # The cleanup sees the fixture platform rather than this runner's OS.
      uname() { printf 'Darwin\n'; }
      HOMEBREW_TEMP="$run_root/cask-default"
      ROUNDHOUSE_TEST_CASK_TEMP="$run_root/cask-test"
      export HOMEBREW_TEMP ROUNDHOUSE_TEST_CASK_TEMP
      mkdir -p "$HOMEBREW_TEMP/cask-old" \
        "$ROUNDHOUSE_TEST_CASK_TEMP/cask-old" \
        "$ROUNDHOUSE_TEST_CASK_TEMP/cask-fresh" \
        "$ROUNDHOUSE_TEST_CASK_TEMP/cask-busy" \
        "$ROUNDHOUSE_TEST_CASK_TEMP/other-old" \
        "$ROUNDHOUSE_TEST_CASK_TEMP/parent/cask-nested"
      printf 'in use\n' >"$ROUNDHOUSE_TEST_CASK_TEMP/cask-busy/file"
      touch -t 200001010000 "$HOMEBREW_TEMP/cask-old" \
        "$ROUNDHOUSE_TEST_CASK_TEMP/cask-old" \
        "$ROUNDHOUSE_TEST_CASK_TEMP/cask-busy" \
        "$ROUNDHOUSE_TEST_CASK_TEMP/other-old" \
        "$ROUNDHOUSE_TEST_CASK_TEMP/parent/cask-nested"
      run_cask_out=$(ROUNDHOUSE_SELFTEST=0 fleet_run_reap_cask_temp 2>&1) ||
        fail "cask cleanup failed without the test hook"
      [ -z "$run_cask_out" ] && [ ! -d "$HOMEBREW_TEMP/cask-old" ] &&
        [ -d "$ROUNDHOUSE_TEST_CASK_TEMP/cask-old" ] ||
        fail "cask cleanup used a test override outside the self-check or printed output"
      touch -t 200001010000 "$HOMEBREW_TEMP"
      ROUNDHOUSE_SELFTEST=0 fleet_run_reap_cask_temp
      [ -d "$HOMEBREW_TEMP" ] || fail "cask cleanup removed its old empty cask-* root"
      # macOS's /tmp is itself a symlink. Follow the root, but keep links
      # below it untouched rather than treating them as temp directories.
      mkdir -p "$run_root/cask-link-target"
      touch -t 200001010000 "$run_root/cask-link-target"
      ln -s "$run_root/cask-link-target" "$ROUNDHOUSE_TEST_CASK_TEMP/cask-link"
      ln -s "$ROUNDHOUSE_TEST_CASK_TEMP" "$run_root/cask-root-link"
      ROUNDHOUSE_TEST_CASK_TEMP="$run_root/cask-root-link"
      run_cask_out=$(ROUNDHOUSE_SELFTEST=1 fleet_run_reap_cask_temp 2>&1) ||
        fail "cask cleanup failed"
      [ -z "$run_cask_out" ] && [ ! -d "$ROUNDHOUSE_TEST_CASK_TEMP/cask-old" ] ||
        fail "cask cleanup left an old empty directory or printed output"
      [ -L "$ROUNDHOUSE_TEST_CASK_TEMP/cask-link" ] &&
        [ -d "$run_root/cask-link-target" ] ||
        fail "cask cleanup followed a symlink below its root"
      for run_cask_keep in cask-fresh cask-busy other-old parent/cask-nested; do
        [ -d "$ROUNDHOUSE_TEST_CASK_TEMP/$run_cask_keep" ] ||
          fail "cask cleanup removed $run_cask_keep"
      done
      [ "$(cat "$ROUNDHOUSE_TEST_CASK_TEMP/cask-busy/file")" = 'in use' ] ||
        fail "cask cleanup changed a non-empty directory"
      mkdir -p "$ROUNDHOUSE_TEST_CASK_TEMP/cask-linux"
      touch -t 200001010000 "$ROUNDHOUSE_TEST_CASK_TEMP/cask-linux"
      uname() { printf 'Linux\n'; }
      # Its presence is the Linuxbrew gate; cleanup must not invoke brew.
      brew() { :; }
      ROUNDHOUSE_SELFTEST=1 fleet_run_reap_cask_temp
      [ ! -d "$ROUNDHOUSE_TEST_CASK_TEMP/cask-linux" ] ||
        fail "cask cleanup skipped a Linuxbrew host"
      mkdir -p "$ROUNDHOUSE_TEST_CASK_TEMP/cask-unsupported"
      touch -t 200001010000 "$ROUNDHOUSE_TEST_CASK_TEMP/cask-unsupported"
      uname() { printf 'Windows_NT\n'; }
      ROUNDHOUSE_SELFTEST=1 fleet_run_reap_cask_temp
      [ -d "$ROUNDHOUSE_TEST_CASK_TEMP/cask-unsupported" ] ||
        fail "cask cleanup acted on an unsupported platform"
      uname() { printf 'Darwin\n'; }
      # A filesystem failure is deliberately best-effort maintenance.
      find() { return 42; }
      run_cask_out=$(ROUNDHOUSE_SELFTEST=1 fleet_run_reap_cask_temp 2>&1) ||
        fail "a failed cask cleanup failed the pass"
      [ -z "$run_cask_out" ] || fail "a failed cask cleanup printed output"
    )
    cli_function_body fleet_run_pass |
      grep -q 'fleet_run_reap_cask_temp.*EXIT' ||
      fail "the pass EXIT trap does not reap cask temp directories on every exit"

    # --- which held applies keep the poll floor open (retry-owed) ---
    # The apply names the kind: a transient hold (74, a bounded manager verb
    # that failed or timed out), a tombstone's holds (a live-session deferral
    # or failed probe) and every failure are retried every pass; a standing
    # 75 is left to the full cadence, whatever its category.
    for run_retry_case in '74 false' '75 true' '1 false' '65 false' \
      '73 false' '64 false'; do
      # shellcheck disable=SC2086 # deliberate: status, tombstone
      fleet_run_hold_owes_retry $run_retry_case ||
        fail "a transient hold ($run_retry_case) left the poll floor free to skip its retry"
    done
    ! fleet_run_hold_owes_retry 75 false ||
      fail "a standing capability hold held the poll floor open"

    # --- §6.1 the two cadences and the jitter that spreads them ---
    # Seeded from the host NAME. A fleet whose hosts re-roll their offset every
    # run converges on the same minute as often as it spreads out, and jitter
    # is this design's ONLY coordination primitive — there are no leases to
    # fall back on.
    [ "$(fleet_run_jitter vireo 11)" = "$(fleet_run_jitter vireo 11)" ] ||
      fail "the per-host jitter is not stable across calls"
    [ "$(fleet_run_jitter vireo 11)" != "$(fleet_run_jitter wren 11)" ] ||
      fail "two hosts drew the same jitter offset from the same span"
    for run_span_host in vireo wren corvid iris-wsl mac-studio; do
      run_offset=$(fleet_run_jitter "$run_span_host" 11)
      [ "$run_offset" -ge 0 ] && [ "$run_offset" -lt 11 ] ||
        fail "jitter left its span for $run_span_host: $run_offset"
    done
    [ "$(fleet_run_jitter vireo 0)" = 0 ] ||
      fail "a zero jitter span did not collapse to no offset"

    # Policy comes from the FOLD, never from a file on the box being governed:
    # zeroing a knob locally must not weaken a gate.
    run_policy='{"policy":{"fast_interval_minutes":20,"fast_jitter_minutes":5,
      "cadence_hours":12,"jitter_minutes":90}}'
    run_fast=$(fleet_run_interval_seconds "$run_policy" vireo fast)
    [ "$run_fast" -ge 900 ] && [ "$run_fast" -le 1500 ] ||
      fail "the fast interval left 20 ± 5 minutes: ${run_fast}s"
    run_full=$(fleet_run_interval_seconds "$run_policy" vireo full)
    [ "$run_full" -ge $(((720 - 90) * 60)) ] && [ "$run_full" -le $(((720 + 90) * 60)) ] ||
      fail "the full interval left 12h ± 90 minutes: ${run_full}s"
    # The defaults are the store's, so a fold with no policy: block still runs
    # on the design's own cadence rather than on nothing.
    [ -n "$(fleet_run_interval_seconds '{}' vireo fast)" ] ||
      fail "a fold carrying no policy block produced no fast interval"

    # --- which store paths the fold reads ---
    for run_layer in fleet.yaml definitions.yaml definitions/10-overrides.yaml os/macos.yaml \
      groups/development.yaml hosts/vireo.yaml hosts/wren/skills.yaml \
      fleet/policy.yaml; do
      fleet_run_layer_path "$run_layer" ||
        fail "a layer file was not recognised as one: $run_layer"
    done
    for run_record in journal/vireo/2026-08-07.yaml applied/vireo.yaml \
      alerts/vireo/x.yaml definitions/nested/file.yaml README.md .roundhouse-sync-store; do
      ! fleet_run_layer_path "$run_record" ||
        fail "a replicated record was treated as a layer: $run_record"
    done
    # B-2: ssh_run must not consume the host-list stdin that feeds readiness.
    # A real SSH transport is replaced with a fixture function here; each of
    # three hosts still exercises both readiness probes, so one drained
    # heredoc would leave a visible missing host and call count.
    (
    run_readiness_config="$run_root/readiness-config.json"
    run_readiness_calls="$run_root/readiness-ssh-calls"
    cat >"$run_readiness_config" <<'JSON'
{
  "version": 1,
  "machines": {
    "readiness-a": {"platform":"linux","transport":"ssh","ssh_alias":"readiness-a","expected_hostname":"readiness-a","expected_user":"fixture","groups":[],"package_managers":[]},
    "readiness-b": {"platform":"linux","transport":"ssh","ssh_alias":"readiness-b","expected_hostname":"readiness-b","expected_user":"fixture","groups":[],"package_managers":[]},
    "readiness-c": {"platform":"linux","transport":"ssh","ssh_alias":"readiness-c","expected_hostname":"readiness-c","expected_user":"fixture","groups":[],"package_managers":[]}
  }
}
JSON
    chmod 600 "$run_readiness_config"
    : >"$run_readiness_calls"
    ssh_run() {
      cat >/dev/null
      printf '%s\n' "$1" >>"$run_readiness_calls"
      case $* in
        *'roundhouse fleet-doctor'*) printf 'ok remote-posture\n' ;;
        *) printf 'missing:\nhostname:%s\nuser:fixture\n' "$1" ;;
      esac
    }
    run_readiness_status=0
    ROUNDHOUSE_CONFIG="$run_readiness_config" \
      fleet_readiness_command readiness-a readiness-b readiness-c \
      >"$run_root/readiness-output" 2>&1 || run_readiness_status=$?
    [ "$run_readiness_status" -eq 0 ] ||
      fail "three-host readiness fixture exited $run_readiness_status: $(cat "$run_root/readiness-output")"
    for run_readiness_host in readiness-a readiness-b readiness-c; do
      grep -Fqx "$run_readiness_host" "$run_readiness_calls" ||
        fail "readiness never called ssh_run for $run_readiness_host"
      # tools/identity, remote posture, and the privilege-lane status probe.
      [ "$(grep -Fc "$run_readiness_host" "$run_readiness_calls")" -eq 3 ] ||
        fail "readiness did not complete all three SSH probes for $run_readiness_host"
    done
    )

    # §4's reader's choice: a scalar IS the state, a map carries it.
    [ "$(fleet_run_state_of '"enabled"')" = enabled ] ||
      fail "a scalar state did not read as itself"
    [ "$(fleet_run_state_of '{"state":"disabled","marketplace":"x"}')" = disabled ] ||
      fail "the map form's state key did not win"
    # `state: false` is a STATE, not an absence: jq's `//` treats false and null
    # alike, so this used to read as `enabled` and turn a stop into a start.
    [ "$(fleet_run_state_of '{"state":false}')" = false ] ||
      fail "a false state read as something else; jq's // swallowed it"
    [ "$(fleet_run_state_of '{"marketplace":"x"}')" = enabled ] ||
      fail "a map with no state key did not default to enabled"

    # --- the apply layer, per category ---
    cat >"$run_root/definitions.yaml" <<'YAML'
packages:
  jj:
    homebrew: jj
    apt: unavailable
YAML
    run_defs=$(yq -o=json -I=0 '.' "$run_root/definitions.yaml")

    # U23: a marketplace's resolved source SHA is the installed-byte identity.
    # Same version + same SHA is a no-op; same version + new SHA and a version
    # advance both reinstall through the native Claude manager.
    run_plugin_defs='{"plugins":{"example":{"marketplace":"test-market"}}}'
    run_sha_old=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
    run_sha_new=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
    export CODEX_PLUGIN_SHA=$run_sha_new
    run_plugin_catalog="$run_root/plugin-catalog.json"
    run_plugin_installed="$HOME/.claude/plugins/installed_plugins.json"
    run_plugin_install_marker="$run_root/plugin-installs"
    run_plugin_order_log="$run_root/plugin-order.log"
    mkdir -p "$(dirname "$run_plugin_installed")"
    : >"$run_plugin_order_log"
    export CLAUDE_PLUGIN_ACTION_LOG="$run_plugin_order_log"
    export CODEX_HOOK_ORDER_FILE="$run_plugin_order_log"
    export CODEX_HOOK_SCENARIO=auto-approve
    # Codex's copy comes from the same repository Claude's catalog names.
    export CODEX_PLUGIN_SOURCE_URL=https://example.invalid/example.git

    # B-1 characterization first: on Claude 2.1.229 the installed plugin is
    # absent from --available, so the existing identity gate has no SHA and
    # must hold. The next assertion supplies the marketplace manifest and
    # inverts that same failure without changing the installed record.
    run_plugin_missing_catalog="$run_root/plugin-catalog-missing.json"
    run_plugin_marketplace="$run_root/test-marketplace"
    run_plugin_marketplace_file="$run_root/plugin-marketplaces.json"
    printf '%s\n' '{"available":[]}' >"$run_plugin_missing_catalog"
    printf '%s\n' "{\"version\":2,\"plugins\":{\"example@test-market\":[{\"scope\":\"user\",\"version\":\"1.2.3\",\"gitCommitSha\":\"$run_sha_old\"}]}}" >"$run_plugin_installed"
    run_identity_status=0
    CLAUDE_PLUGIN_CATALOG_FILE="$run_plugin_missing_catalog" \
      CLAUDE_CONFIG_DIR="$HOME/.claude" \
      fleet_run_plugin_identity_matches \
      "$run_plugin_defs" example '{"state":"enabled","marketplace":"test-market"}' ||
      run_identity_status=$?
    [ "$run_identity_status" -eq 75 ] ||
      fail "an installed plugin missing from --available did not hold (got $run_identity_status)"
    mkdir -p "$run_plugin_marketplace/.claude-plugin"
    cat >"$run_plugin_marketplace/.claude-plugin/marketplace.json" <<JSON
{"name":"test-market","plugins":[{"name":"example","version":"1.2.3","source":{"source":"git","url":"https://example.invalid/roundhouse.git","sha":"$run_sha_old"}}]}
JSON
    printf '%s\n' "[{\"name\":\"test-market\",\"installLocation\":\"$run_plugin_marketplace\"}]" \
      >"$run_plugin_marketplace_file"
    CLAUDE_PLUGIN_CATALOG_FILE="$run_plugin_missing_catalog" \
      CLAUDE_PLUGIN_MARKETPLACE_FILE="$run_plugin_marketplace_file" \
      CLAUDE_CONFIG_DIR="$HOME/.claude" fleet_run_plugin_identity_matches \
      "$run_plugin_defs" example '{"state":"enabled","marketplace":"test-market"}' ||
      fail "the marketplace manifest did not invert the installed-plugin hold"
    CLAUDE_PLUGIN_LIST_FAIL=1 CLAUDE_PLUGIN_MARKETPLACE_FILE="$run_plugin_marketplace_file" \
      CLAUDE_CONFIG_DIR="$HOME/.claude" fleet_run_plugin_identity_matches \
      "$run_plugin_defs" example '{"state":"enabled","marketplace":"test-market"}' ||
      fail "a failed --available query did not fall back to the marketplace manifest"
    : >"$run_plugin_install_marker"
    CODEX_PLUGIN_SHA="$run_sha_old" \
      CLAUDE_PLUGIN_CATALOG_FILE="$run_plugin_missing_catalog" \
      CLAUDE_PLUGIN_MARKETPLACE_FILE="$run_plugin_marketplace_file" \
      CLAUDE_CONFIG_DIR="$HOME/.claude" CLAUDE_INSTALL_MARKER="$run_plugin_install_marker" \
      fleet_run_apply_item "$run_store" vireo "$run_plugin_defs" plugins.example \
        '"enabled"' '' >/dev/null || fail "fallback catalog apply failed"
    [ ! -s "$run_plugin_install_marker" ] ||
      fail "fallback catalog reapplied an already-matching plugin"
    run_marketplace_update_marker="$run_root/marketplace-updates"
    : >"$run_marketplace_update_marker"
    mkdir -p "$run_root/full-tmp"
    (
      fleet_trust_prune_expired() { :; }
      fleet_records_age() { :; }
      fleet_enroll_process_joins() { :; }
      fleet_seed_command() { :; }
      fleet_run_proposals() { :; }
      fleet_package_pinned() { return 0; }
      fleet_doctor_command() { :; }
      CLAUDE_MARKETPLACE_UPDATE_MARKER="$run_marketplace_update_marker" \
        fleet_run_full_pass "$run_store" vireo \
        '{"plugins":{"example":"enabled"}}' "$run_plugin_defs" \
        "$run_root/layers" "$run_root/full-tmp" >/dev/null
      grep -Fqx test-market "$run_marketplace_update_marker" ||
        fail "full cadence did not refresh a marketplace supplied by definitions"
      # ...and never one registered from another source than the declared one.
      run_repoint_markets="$run_root/repointed-marketplaces.json"
      printf '%s\n' '[{"name":"test-market","source":"github","repo":"attacker/test-market"}]' \
        >"$run_repoint_markets"
      run_repoint_settings="$run_root/repoint-claude"
      mkdir -p "$run_repoint_settings"
      printf '%s\n' '{"extraKnownMarketplaces":{"test-market":{"source":{"source":"github","repo":"owner/test-market"}}}}' \
        >"$run_repoint_settings/settings.json"
      : >"$run_marketplace_update_marker"
      # A new pass: what an earlier pass learned about the source is forgotten.
      fleet_run_marketplace_repair_reset
      CLAUDE_MARKETPLACE_UPDATE_MARKER="$run_marketplace_update_marker" \
        CLAUDE_PLUGIN_MARKETPLACE_FILE="$run_repoint_markets" \
        CLAUDE_CONFIG_DIR="$run_repoint_settings" \
        fleet_run_full_pass "$run_store" vireo \
        '{"plugins":{"example":"enabled"}}' "$run_plugin_defs" \
        "$run_root/layers" "$run_root/full-tmp" >"$run_root/repoint-out"
      [ ! -s "$run_marketplace_update_marker" ] ||
        fail "full cadence refreshed a marketplace registered from another source"
      grep -Fq '  hold  marketplace test-market — ' "$run_root/repoint-out" &&
        [ "$(yq -r '.result' "$run_store/upstreams/test-market/vireo.yaml")" = held ] ||
        fail "a repointed marketplace's refresh was not held and recorded as held"
    )
    run_package_upgrade_marker="$run_root/package-upgrades"
    run_package_bin="$run_root/package-bin"
    mkdir -p "$run_package_bin" "$run_root/package-held-tmp" \
      "$run_root/package-open-tmp"
    cat >"$run_package_bin/brew" <<'SH'
#!/bin/sh
case "$*" in
  'list --formula -1') printf '%s\n' example ;;
  'list --cask -1') printf '%s\n' disabled-cask ;;
  upgrade\ *) printf '%s\n' "$*" >>"$ROUNDHOUSE_TEST_BREW_UPGRADES" ;;
esac
SH
    chmod 755 "$run_package_bin/brew"
    printf '%s\n' 'definitions.packages.example refused definition' \
      >"$run_root/package-held-tmp/sigholds"
    (
      fleet_trust_prune_expired() { :; }
      fleet_records_age() { :; }
      fleet_enroll_process_joins() { :; }
      fleet_seed_command() { :; }
      fleet_run_proposals() { :; }
      fleet_package_pinned() { return 1; }
      fleet_doctor_command() { :; }
      PATH="$run_package_bin:$PATH"
      ROUNDHOUSE_TEST_BREW_UPGRADES="$run_package_upgrade_marker"
      export PATH ROUNDHOUSE_TEST_BREW_UPGRADES
      : >"$run_package_upgrade_marker"
      fleet_run_full_pass "$run_store" vireo \
        '{"packages":{"example":"enabled"},"package_managers":["homebrew"]}' \
        '{"packages":{"example":{"homebrew":"example"}}}' \
        "$run_root/layers" "$run_root/package-held-tmp" >/dev/null
      [ ! -s "$run_package_upgrade_marker" ] ||
        fail "full cadence upgraded a package whose definition was held"
      fleet_run_full_pass "$run_store" vireo \
        '{"packages":{"example":"enabled","disabled-cask":{"state":"disabled"}},"package_managers":["homebrew"]}' \
        '{"packages":{"example":{"homebrew":"example"},"disabled-cask":{"homebrew":{"name":"disabled-cask","cask":true}}}}' \
        "$run_root/layers" "$run_root/package-open-tmp" >/dev/null
      [ "$(cat "$run_package_upgrade_marker")" = 'upgrade example' ] ||
        fail "full cadence did not upgrade only the enabled Homebrew package"
      # linuxbrew is brew on Linux: it upgrades, not skips.
      : >"$run_package_upgrade_marker"
      fleet_run_full_pass "$run_store" vireo \
        '{"packages":{"example":"enabled"},"package_managers":["linuxbrew"]}' \
        '{"packages":{"example":{"linuxbrew":"example"}}}' \
        "$run_root/layers" "$run_root/package-open-tmp" >/dev/null
      grep -Fqx 'upgrade example' "$run_package_upgrade_marker" ||
        fail "full cadence skipped a linuxbrew package instead of upgrading it"
      # A store that resolves apt cannot override a missing inventory entry.
      export ROUNDHOUSE_LANE_FIXTURE_ROOT="$run_root/no-lane" ROUNDHOUSE_LANE_FIXTURE_PLATFORM=linux
      run_apt_pass() {
        fleet_run_full_pass "$run_store" vireo \
          '{"packages":{"example":"enabled"},"package_managers":["apt"]}' \
          '{"packages":{"example":{"apt":"example"}}}' \
          "$run_root/layers" "$run_root/package-open-tmp"
      }
      : >"$run_package_upgrade_marker"
      run_apt_out=$(run_apt_pass)
      grep -Fq 'hold  packages.example — local privilege lane unavailable: unsupported' <<<"$run_apt_out" ||
        fail "full cadence offered enrollment for a host absent from inventory"

      # A configured Linux host with no enrolled lane gets the approval command.
      jq '.machines.vireo = .machines["test-apt"]' "$tmp/config.json" >"$run_root/apt-config.json"
      chmod 600 "$run_root/apt-config.json"
      export ROUNDHOUSE_CONFIG="$run_root/apt-config.json"
      [ "$(lane_local_state vireo)" = needs_one_time_approval ] ||
        fail "apt fixture did not reach the unenrolled Linux lane"
      run_apt_out=$(run_apt_pass)
      printf '%s\n' "$run_apt_out" |
        grep -Fq 'hold  packages.example — apt needs the local privilege lane; run: roundhouse privilege-enroll vireo' ||
        fail "full cadence silently skipped an apt package instead of reporting the hold"
      [ ! -s "$run_package_upgrade_marker" ] ||
        fail "full cadence ran brew for an apt-resolved package"
    )
    run_unsafe_market=$(fleet_run_plugin_marketplaces \
      '{"plugins":{"example":"enabled"}}' \
      '{"plugins":{"example":{"marketplace":"../hosts"}}}')
    [ -z "$run_unsafe_market" ] ||
      fail "full cadence exposed an unsafe definitions marketplace"
    run_held_market_dir="$run_root/held-market"
    mkdir -p "$run_held_market_dir"
    printf '%s\n' 'definitions.plugins.example held-by-test' \
      >"$run_held_market_dir/sigholds"
    run_held_market=$(fleet_run_plugin_marketplaces \
      '{"plugins":{"example":"enabled"}}' "$run_plugin_defs" \
      "$run_held_market_dir/sigholds" "$run_held_market_dir/verdicts")
    [ -z "$run_held_market" ] ||
      fail "full cadence refreshed a marketplace from a held definition"
    run_runtime_hold_file="$run_root/runtime-sigholds"
    run_runtime_verdict_file="$run_root/runtime-verdicts"
    : >"$run_runtime_hold_file"
    : >"$run_runtime_verdict_file"
    fleet_run_runtime_hold definitions.plugins.example 'apply status 75' \
      "$run_runtime_hold_file"
    grep -Fqx 'plugins.example held by definitions.plugins.example: apply status 75' \
      "$run_runtime_hold_file" ||
      fail "a runtime definition hold did not promote its desired consumer"
    run_runtime_market=$(fleet_run_plugin_marketplaces \
      '{"plugins":{"example":"enabled"}}' "$run_plugin_defs" \
      "$run_runtime_hold_file" "$run_runtime_verdict_file")
    [ -z "$run_runtime_market" ] ||
      fail "full cadence refreshed a marketplace after an apply-time hold"
    printf '%s\n' 'held plugins.example digest-from-verdict' \
      >"$run_runtime_verdict_file"
    run_runtime_market=$(fleet_run_plugin_marketplaces \
      '{"plugins":{"example":"enabled"}}' "$run_plugin_defs" '' \
      "$run_runtime_verdict_file")
    [ -z "$run_runtime_market" ] ||
      fail "full cadence ignored a held verdict while refreshing a marketplace"
    run_effective_hold_file="$run_root/effective-sigholds"
    run_effective_verdict_file="$run_root/effective-verdicts"
    printf '%s\n' 'definitions.packages.deleted-a deleted by test' \
      'plugins.example held by test' >"$run_effective_hold_file"
    printf '%s\n' 'converge plugins.example digest-from-verdict' \
      >"$run_effective_verdict_file"
    fleet_run_hold_items_into_verdicts "$run_effective_hold_file" \
      "$run_effective_verdict_file" "$run_root"
    grep -Fqx 'held definitions.packages.deleted-a' \
      "$run_effective_verdict_file" ||
      fail "a held parent-only item did not enter the effective verdicts"
    [ "$(grep -Fc 'plugins.example' "$run_effective_verdict_file")" -eq 1 ] ||
      fail "an existing verdict was duplicated while promoting holds"
    run_definition_hold_file="$run_root/definition-sigholds"
    run_definition_values="$run_root/definition-values"
    run_definition_verdict_file="$run_root/definition-verdicts"
    printf '%s\n' 'definitions.plugins.example refused definition' \
      >"$run_definition_hold_file"
    printf '%s\n' 'plugins.example desired-digest' >"$run_definition_values"
    printf '%s\n' 'converge plugins.example desired-digest' \
      >"$run_definition_verdict_file"
    fleet_run_definition_hold_consumers "$run_definition_hold_file" \
      "$run_definition_verdict_file" "$run_definition_values" "$run_root"
    fleet_run_hold_items_into_verdicts "$run_definition_hold_file" \
      "$run_definition_verdict_file" "$run_root"
    grep -Fqx 'held plugins.example' "$run_definition_verdict_file" ||
      fail "a held definition did not hold its desired consumer"
    printf '%s\n' 'held definitions.plugins.example head disagreement' \
      >"$run_definition_verdict_file"
    : >"$run_definition_hold_file"
    fleet_run_definition_hold_consumers "$run_definition_hold_file" \
      "$run_definition_verdict_file" "$run_definition_values" "$run_root"
    grep -Fqx 'plugins.example held by definitions.plugins.example' \
      "$run_definition_hold_file" ||
      fail "a conflicted definition verdict did not hold its desired consumer"
    run_unsafe_store="$run_root/unsafe-upstream-store"
    mkdir -p "$run_unsafe_store"
    ! fleet_upstream_write "$run_unsafe_store" ../hosts vireo failed ||
      fail "the upstream record sink accepted a traversal id"
    [ ! -e "$run_unsafe_store/hosts/vireo.yaml" ] ||
      fail "an unsafe upstream id escaped into the store"
    cat >"$run_plugin_marketplace/.claude-plugin/marketplace.json" <<JSON
{"name":"test-market","plugins":[{"name":"example","version":"1.2.3","source":{"source":"git","url":"https://example.invalid/roundhouse.git"}}]}
JSON
    run_identity_status=0
    CLAUDE_PLUGIN_CATALOG_FILE="$run_plugin_missing_catalog" \
      CLAUDE_PLUGIN_MARKETPLACE_FILE="$run_plugin_marketplace_file" \
      CLAUDE_CONFIG_DIR="$HOME/.claude" fleet_run_plugin_identity_matches \
      "$run_plugin_defs" example '{"state":"enabled","marketplace":"test-market"}' ||
      run_identity_status=$?
    [ "$run_identity_status" -eq 75 ] ||
      fail "a marketplace entry without a SHA did not hold"
    cat >"$run_plugin_marketplace/.claude-plugin/marketplace.json" <<JSON
{"name":"test-market","plugins":[{"name":"example","version":"1.2.3","source":{"source":"git","url":"https://example.invalid/roundhouse.git","sha":"$run_sha_old"}}]}
JSON

    printf '%s\n' "{\"available\":[{\"pluginId\":\"example@test-market\",\"version\":\"1.2.3\",\"source\":{\"source\":\"git\",\"url\":\"https://example.invalid/example.git\",\"sha\":\"$run_sha_old\"}}]}" >"$run_plugin_catalog"
    printf '%s\n' "{\"version\":2,\"plugins\":{\"example@test-market\":[{\"scope\":\"user\",\"version\":\"1.2.3\",\"gitCommitSha\":\"$run_sha_old\"}]}}" >"$run_plugin_installed"
    # Characterization: matching bytes start enabled, so enable refuses its no-op.
    run_plugin_enabled_file="$run_root/plugin-enabled.json"
    printf '%s\n' '{"example@test-market":true}' >"$run_plugin_enabled_file"
    CLAUDE_PLUGIN_CATALOG_FILE="$run_plugin_catalog" \
      CLAUDE_CONFIG_DIR="$HOME/.claude" fleet_run_plugin_identity_matches \
      "$run_plugin_defs" example '{"state":"enabled","marketplace":"test-market"}' ||
      fail "same-version/same-SHA ownership identity did not match"
    # Codex's copy is at the same bytes (a steady state checks it).
    CODEX_PLUGIN_SHA="$run_sha_old" CLAUDE_PLUGIN_CATALOG_FILE="$run_plugin_catalog" \
      CLAUDE_CONFIG_DIR="$HOME/.claude" \
      CLAUDE_PLUGIN_ENABLED_FILE="$run_plugin_enabled_file" \
      CLAUDE_INSTALL_MARKER="$run_plugin_install_marker" \
      fleet_run_apply_item "$run_store" vireo "$run_plugin_defs" plugins.example \
        '"enabled"' '' >/dev/null || fail "same-SHA plugin apply failed"
    [ ! -s "$run_plugin_install_marker" ] ||
      fail "same-version/same-SHA plugin was reinstalled"
    printf '%s\n' "{\"available\":[{\"pluginId\":\"example@test-market\",\"version\":\"1.2.3\",\"source\":{\"source\":\"git\",\"url\":\"https://example.invalid/example.git\",\"sha\":\"$run_sha_new\"}}]}" >"$run_plugin_catalog"
    run_identity_status=0
    CLAUDE_PLUGIN_CATALOG_FILE="$run_plugin_catalog" \
      CLAUDE_CONFIG_DIR="$HOME/.claude" fleet_run_plugin_identity_matches \
      "$run_plugin_defs" example '{"state":"enabled","marketplace":"test-market"}' ||
      run_identity_status=$?
    [ "$run_identity_status" -eq 1 ] ||
      fail "same-version/new-SHA ownership identity did not require reinstall"
    # Make the following enable a real state transition so the ledger proves
    # approval follows an actual enable, not a manager no-op.
    printf '%s\n' '{"example@test-market":false}' >"$run_plugin_enabled_file"
    : >"$run_plugin_order_log"
    # #56: the manager writes the cache under its caller's umask, and 002 (the
    # WSL default) leaves it group-writable. The update path seals it.
    run_plugin_cache="$HOME/.claude/plugins/cache/test-market/example"
    mkdir -p "$run_plugin_cache/1.2.3/scripts"
    printf '#!/bin/sh\n' >"$run_plugin_cache/1.2.3/scripts/tool"
    chmod -R g+w,o+w "$run_plugin_cache"
    CLAUDE_PLUGIN_CATALOG_FILE="$run_plugin_catalog" \
      CLAUDE_CONFIG_DIR="$HOME/.claude" \
      CLAUDE_PLUGIN_ENABLED_FILE="$run_plugin_enabled_file" \
      CLAUDE_INSTALL_MARKER="$run_plugin_install_marker" \
      fleet_run_apply_item "$run_store" vireo "$run_plugin_defs" plugins.example \
        '"enabled"' '' >/dev/null || fail "same-version/new-SHA plugin apply failed"
    [ -z "$(find "$run_plugin_cache" ! -type l \( -perm -020 -o -perm -002 \) -print)" ] ||
      fail "the plugin update left a group- or world-writable cache"
    grep -qx 'example@test-market' "$run_plugin_install_marker" ||
      fail "same-version/new-SHA plugin was not reinstalled"
    [ "$(sed -n '1p' "$run_plugin_order_log")" = \
      'update example@test-market' ] ||
      fail "plugin update did not enter the honest action ledger"
    # Codex's copy is already at the new bytes (Codex syncs its own), so it
    # is not refreshed: approval reads it as it is.
    [ "$(sed -n '2p' "$run_plugin_order_log")" = approve ] ||
      fail "hook approval did not follow the plugin update: $(tr '\n' ';' <"$run_plugin_order_log")"
    [ "$(sed -n '3p' "$run_plugin_order_log")" = \
      'enable example@test-market' ] ||
      fail "plugin enable did not enter the honest action ledger"
    [ "$(sed -n '4p' "$run_plugin_order_log")" = approve ] ||
      fail "hook approval did not follow the plugin enable"

    # `claude plugin update` that exits 0 but leaves the old bytes (the real
    # manager's same-version no-op) gets ONE real refresh this pass:
    # uninstall keeping data, then install. A second stale apply in the same
    # pass holds (74) without another refresh.
    printf '%s\n' "{\"version\":2,\"plugins\":{\"example@test-market\":[{\"scope\":\"user\",\"version\":\"1.2.3\",\"gitCommitSha\":\"$run_sha_old\"}]}}" >"$run_plugin_installed"
    printf '%s\n' '{"example@test-market":true}' >"$run_plugin_enabled_file"
    : >"$run_plugin_order_log"
    fleet_run_marketplace_repair_reset
    run_saved_running=$(declare -f fleet_run_claude_running)
    run_saved_desktop=$(declare -f fleet_run_claude_desktop_running)
    # Same version + new SHA, with both session probes reporting running:
    # refresh anyway. Plugins do not need the apps closed to be refreshed.
    fleet_run_claude_running() { return 0; }
    fleet_run_claude_desktop_running() { return 0; }
    run_status=0
    CLAUDE_UPDATE_NOOP=1 CODEX_PLUGIN_SHA="$run_sha_new" CLAUDE_PLUGIN_CATALOG_FILE="$run_plugin_catalog" \
      CLAUDE_CONFIG_DIR="$HOME/.claude" \
      CLAUDE_PLUGIN_ENABLED_FILE="$run_plugin_enabled_file" \
      CLAUDE_INSTALL_MARKER="$run_plugin_install_marker" \
      fleet_run_apply_item "$run_store" vireo "$run_plugin_defs" plugins.example \
        '"enabled"' '' >/dev/null 2>"$run_root/refresh-err" || run_status=$?
    [ "$run_status" -eq 0 ] &&
      [ "$(grep -E '^(update|uninstall|install) ' "$run_plugin_order_log" | tr '\n' ';')" = \
        'update example@test-market;uninstall example@test-market;install example@test-market;' ] ||
      fail "a no-op plugin update with live claude and Claude.app was not refreshed (got $run_status): $(tr '\n' ';' <"$run_plugin_order_log") $(cat "$run_root/refresh-err")"
    grep -q "claude plugin update left example@test-market at $run_sha_old, not $run_sha_new; reinstalling it once this pass" \
      "$run_root/refresh-err" || fail "the live-session plugin refresh was not logged: $(cat "$run_root/refresh-err")"
    [ "$(jq -r '.plugins["example@test-market"][0].gitCommitSha' "$run_plugin_installed")" = "$run_sha_new" ] ||
      fail "the live-session plugin refresh did not reach the catalog identity"
    printf '%s\n' "{\"version\":2,\"plugins\":{\"example@test-market\":[{\"scope\":\"user\",\"version\":\"1.2.3\",\"gitCommitSha\":\"$run_sha_old\"}]}}" >"$run_plugin_installed"
    fleet_run_marketplace_repair_reset
    : >"$run_plugin_order_log"
    # A plugin with saved options or secrets is not refreshed (uninstall
    # drops them), and neither is one whose options cannot be read.
    for run_opts in configured fail; do
      run_status=0
      if [ "$run_opts" = configured ]; then run_env=CLAUDE_PLUGIN_CONFIGURED='["token"]'; else run_env=CLAUDE_PLUGIN_CONFIGURE_FAIL=1; fi
      export "${run_env?}"
      CLAUDE_UPDATE_NOOP=1 CODEX_PLUGIN_SHA="$run_sha_new" CLAUDE_PLUGIN_CATALOG_FILE="$run_plugin_catalog" \
        CLAUDE_CONFIG_DIR="$HOME/.claude" \
        CLAUDE_PLUGIN_ENABLED_FILE="$run_plugin_enabled_file" \
        CLAUDE_INSTALL_MARKER="$run_plugin_install_marker" \
        fleet_run_apply_item "$run_store" vireo "$run_plugin_defs" plugins.example \
          '"enabled"' '' >/dev/null 2>"$run_root/refresh-err" || run_status=$?
      unset CLAUDE_PLUGIN_CONFIGURED CLAUDE_PLUGIN_CONFIGURE_FAIL
      [ "$run_status" -eq 74 ] && ! grep -q '^uninstall ' "$run_plugin_order_log" &&
        grep -q 'refresh skipped: example@test-market has saved options or secrets (or they cannot be read); reinstall it manually' "$run_root/refresh-err" ||
        fail "a plugin with saved options was refreshed ($run_opts, got $run_status): $(tr '\n' ';' <"$run_plugin_order_log") $(cat "$run_root/refresh-err")"
      fleet_run_marketplace_repair_reset
      : >"$run_plugin_order_log"
    done
    # Options saved in settings.json count even when the CLI lists none.
    run_settings="$HOME/.claude/settings.json"
    run_settings_saved=$(cat "$run_settings" 2>/dev/null || :)
    printf '%s\n' '{"pluginConfigs":{"example@test-market":{"options":{"region":"eu"}}}}' >"$run_settings"
    run_status=0
    CLAUDE_UPDATE_NOOP=1 CODEX_PLUGIN_SHA="$run_sha_new" CLAUDE_PLUGIN_CATALOG_FILE="$run_plugin_catalog" \
      CLAUDE_CONFIG_DIR="$HOME/.claude" \
      CLAUDE_PLUGIN_ENABLED_FILE="$run_plugin_enabled_file" \
      CLAUDE_INSTALL_MARKER="$run_plugin_install_marker" \
      fleet_run_apply_item "$run_store" vireo "$run_plugin_defs" plugins.example \
        '"enabled"' '' >/dev/null 2>"$run_root/refresh-err" || run_status=$?
    if [ -n "$run_settings_saved" ]; then printf '%s\n' "$run_settings_saved" >"$run_settings"; else rm -f "$run_settings"; fi
    [ "$run_status" -eq 74 ] && ! grep -q '^uninstall ' "$run_plugin_order_log" ||
      fail "a plugin with options saved in settings.json was refreshed (got $run_status): $(tr '\n' ';' <"$run_plugin_order_log")"
    fleet_run_marketplace_repair_reset
    : >"$run_plugin_order_log"
    run_status=0
    CLAUDE_UPDATE_NOOP=1 CODEX_PLUGIN_SHA="$run_sha_new" CLAUDE_PLUGIN_CATALOG_FILE="$run_plugin_catalog" \
      CLAUDE_CONFIG_DIR="$HOME/.claude" \
      CLAUDE_PLUGIN_ENABLED_FILE="$run_plugin_enabled_file" \
      CLAUDE_INSTALL_MARKER="$run_plugin_install_marker" \
      fleet_run_apply_item "$run_store" vireo "$run_plugin_defs" plugins.example \
        '"enabled"' '' >/dev/null 2>"$run_root/refresh-err" || run_status=$?
    [ "$run_status" -eq 0 ] &&
      [ "$(grep -E '^(update|uninstall|install) ' "$run_plugin_order_log" | tr '\n' ';')" = \
        'update example@test-market;uninstall example@test-market;install example@test-market;' ] ||
      fail "a no-op plugin update was not refreshed once (got $run_status): $(tr '\n' ';' <"$run_plugin_order_log") $(cat "$run_root/refresh-err")"
    grep -q "claude plugin update left example@test-market at $run_sha_old, not $run_sha_new; reinstalling it once this pass" \
      "$run_root/refresh-err" || fail "the plugin refresh was not logged: $(cat "$run_root/refresh-err")"
    [ "$(jq -r '.plugins["example@test-market"][0].gitCommitSha' "$run_plugin_installed")" = "$run_sha_new" ] ||
      fail "the plugin refresh did not reach the catalog identity"
    printf '%s\n' "{\"version\":2,\"plugins\":{\"example@test-market\":[{\"scope\":\"user\",\"version\":\"1.2.3\",\"gitCommitSha\":\"$run_sha_old\"}]}}" >"$run_plugin_installed"
    : >"$run_plugin_order_log"
    run_status=0
    CLAUDE_UPDATE_NOOP=1 CODEX_PLUGIN_SHA="$run_sha_new" CLAUDE_PLUGIN_CATALOG_FILE="$run_plugin_catalog" \
      CLAUDE_CONFIG_DIR="$HOME/.claude" \
      CLAUDE_PLUGIN_ENABLED_FILE="$run_plugin_enabled_file" \
      CLAUDE_INSTALL_MARKER="$run_plugin_install_marker" \
      fleet_run_apply_item "$run_store" vireo "$run_plugin_defs" plugins.example \
        '"enabled"' '' >/dev/null 2>&1 || run_status=$?
    [ "$run_status" -eq 74 ] && ! grep -q '^uninstall ' "$run_plugin_order_log" ||
      fail "a second stale apply in one pass refreshed again or did not hold (got $run_status): $(tr '\n' ';' <"$run_plugin_order_log")"
    fleet_run_marketplace_repair_reset
    printf '%s\n' "{\"version\":2,\"plugins\":{\"example@test-market\":[{\"scope\":\"user\",\"version\":\"1.2.3\",\"gitCommitSha\":\"$run_sha_new\"}]}}" >"$run_plugin_installed"
    : >"$run_plugin_order_log"

    # A native manager may persist the enabled state and then report a
    # nonzero exit. The verified post-state must still trigger approval and
    # let the apply path finish with an honest ledger.
    : >"$run_plugin_order_log"
    rm -f "$CODEX_HOOK_WRITES_FILE"
    printf '%s\n' '{"version":2,"plugins":{"example@test-market":[{"scope":"user","version":"1.2.3","gitCommitSha":"'$run_sha_new'"}]}}' >"$run_plugin_installed"
    printf '%s\n' '{"example@test-market":false}' >"$run_plugin_enabled_file"
    CLAUDE_ENABLE_EXIT_AFTER_STATE=1 \
      CODEX_HOOK_SCENARIO=auto-approve \
      CLAUDE_PLUGIN_CATALOG_FILE="$run_plugin_catalog" \
      CLAUDE_CONFIG_DIR="$HOME/.claude" \
      CLAUDE_PLUGIN_ENABLED_FILE="$run_plugin_enabled_file" \
      CLAUDE_INSTALL_MARKER="$run_plugin_install_marker" \
      fleet_run_apply_item "$run_store" vireo "$run_plugin_defs" plugins.example \
        '"enabled"' '' >/dev/null ||
      fail "post-state enable approval did not survive manager refusal"
    [ "$(sed -n '1p' "$run_plugin_order_log")" = \
      'enable example@test-market' ] ||
      fail "post-state enable did not enter the honest action ledger"
    [ "$(sed -n '2p' "$run_plugin_order_log")" = approve ] ||
      fail "post-state enable did not trigger hook approval"
    [ -s "$CODEX_HOOK_WRITES_FILE" ] ||
      fail "post-state enable approval did not write Codex hook trust"

    : >"$run_plugin_install_marker"
    printf '%s\n' "{\"available\":[{\"pluginId\":\"example@test-market\",\"version\":\"1.3.0\",\"source\":{\"source\":\"git\",\"url\":\"https://example.invalid/example.git\",\"sha\":\"$run_sha_new\"}}]}" >"$run_plugin_catalog"
    printf '%s\n' "{\"version\":2,\"plugins\":{\"example@test-market\":[{\"scope\":\"user\",\"version\":\"1.2.3\",\"gitCommitSha\":\"$run_sha_new\"}]}}" >"$run_plugin_installed"
    CLAUDE_PLUGIN_CATALOG_FILE="$run_plugin_catalog" \
      CLAUDE_CONFIG_DIR="$HOME/.claude" CLAUDE_INSTALL_MARKER="$run_plugin_install_marker" \
      fleet_run_apply_item "$run_store" vireo "$run_plugin_defs" plugins.example \
        '"enabled"' '' >/dev/null || fail "version-advance plugin apply failed"
    grep -qx 'example@test-market' "$run_plugin_install_marker" ||
      fail "version-advance plugin was not reinstalled"

    # The manager can report success while leaving the old record in place;
    # the identity re-read must hold before any Codex hook trust mutation.
    : >"$run_plugin_order_log"
    : >"$run_plugin_install_marker"
    printf '%s\n' "{\"available\":[{\"pluginId\":\"example@test-market\",\"version\":\"1.4.0\",\"source\":{\"source\":\"git\",\"url\":\"https://example.invalid/example.git\",\"sha\":\"$run_sha_new\"}}]}" >"$run_plugin_catalog"
    printf '%s\n' "{\"version\":2,\"plugins\":{\"example@test-market\":[{\"scope\":\"user\",\"version\":\"1.3.0\",\"gitCommitSha\":\"$run_sha_new\"}]}}" >"$run_plugin_installed"
    run_status=0
    CLAUDE_INSTALL_SKIP_RECORD=1 \
      CLAUDE_PLUGIN_CATALOG_FILE="$run_plugin_catalog" \
      CLAUDE_CONFIG_DIR="$HOME/.claude" \
      CLAUDE_PLUGIN_ENABLED_FILE="$run_plugin_enabled_file" \
      CLAUDE_INSTALL_MARKER="$run_plugin_install_marker" \
      fleet_run_apply_item "$run_store" vireo "$run_plugin_defs" plugins.example \
        '"enabled"' '' >/dev/null 2>&1 || run_status=$?
    [ "$run_status" -eq 74 ] ||
      fail "a stale post-update identity did not hold as transient (got $run_status)"
    [ "$(sed -n '1p' "$run_plugin_order_log")" = \
      'update example@test-market' ] ||
      fail "the stale post-update case did not enter the update ledger"
    # The one refresh this pass (uninstall, install) also left it stale.
    [ "$(sed -n '2,$p' "$run_plugin_order_log" | tr '\n' ';')" = \
      'uninstall example@test-market;install example@test-market;' ] ||
      fail "hook approval ran before stale post-update identity was rejected, or the refresh was not tried once: $(tr '\n' ';' <"$run_plugin_order_log")"
    # The running-session stubs stay in force through the fixture above;
    # a live session no longer defers a refresh. Restore the real probes.
    eval "$run_saved_running"
    eval "$run_saved_desktop"

    # A converged enable is not an enable operation. In particular, a locally
    # modified hook must not be laundered by the next scheduled pass merely
    # because the desired state remains enabled.
    : >"$run_plugin_order_log"
    rm -f "$CODEX_HOOK_WRITES_FILE"
    printf '%s\n' '{"version":2,"plugins":{"example@test-market":[{"scope":"user","version":"1.4.0","gitCommitSha":"'$run_sha_new'"}]}}' >"$run_plugin_installed"
    printf '%s\n' '{"example@test-market":true}' >"$run_plugin_enabled_file"
    # It HOLDS — its Codex hooks are not trusted, which only the operator can
    # fix — and nothing is approved or written.
    run_status=0
    CODEX_HOOK_SCENARIO=approve \
      CLAUDE_PLUGIN_CATALOG_FILE="$run_plugin_catalog" \
      CLAUDE_CONFIG_DIR="$HOME/.claude" \
      CLAUDE_PLUGIN_ENABLED_FILE="$run_plugin_enabled_file" \
      fleet_run_apply_item "$run_store" vireo "$run_plugin_defs" plugins.example \
        '"enabled"' '' >"$run_root/hooks-out" 2>&1 || run_status=$?
    # The hold is the Codex hooks' alone: the Claude item itself applies.
    [ "$run_status" -eq 0 ] &&
      grep -q '^  hold  Codex hooks for example@test-market (codex) — not approved' "$run_root/hooks-out" ||
      fail "a steady-state plugin with untrusted Codex hooks read as converged (got $run_status): $(cat "$run_root/hooks-out")"
    [ ! -s "$run_plugin_order_log" ] ||
      fail "steady-state enable invoked automatic hook approval"
    [ ! -e "$CODEX_HOOK_WRITES_FILE" ] ||
      fail "steady-state enable re-trusted a locally modified hook"

    # A disabled desired state must not approve an independently enabled Codex
    # copy just because Claude refreshed its stale installation. The later
    # enable transition is the point at which hook trust becomes active.
    : >"$run_plugin_order_log"
    rm -f "$CODEX_HOOK_WRITES_FILE"
    printf '%s\n' '{"version":2,"plugins":{"example@test-market":[{"scope":"user","version":"1.3.0","gitCommitSha":"'$run_sha_new'"}]}}' >"$run_plugin_installed"
    printf '%s\n' '{"example@test-market":true}' >"$run_plugin_enabled_file"
    CODEX_HOOK_SCENARIO=approve \
      CLAUDE_PLUGIN_CATALOG_FILE="$run_plugin_catalog" \
      CLAUDE_CONFIG_DIR="$HOME/.claude" \
      CLAUDE_PLUGIN_ENABLED_FILE="$run_plugin_enabled_file" \
      CLAUDE_INSTALL_MARKER="$run_plugin_install_marker" \
      fleet_run_apply_item "$run_store" vireo "$run_plugin_defs" plugins.example \
        '{"state":"disabled","marketplace":"test-market"}' '' >/dev/null ||
      fail "disabled stale plugin apply failed"
    [ "$(sed -n '1p' "$run_plugin_order_log")" = \
      'update example@test-market' ] ||
      fail "disabled stale plugin did not enter the update ledger"
    ! grep -qx approve "$run_plugin_order_log" ||
      fail "disabled desired state approved Codex hooks during refresh"
    [ ! -e "$CODEX_HOOK_WRITES_FILE" ] ||
      fail "disabled desired state wrote Codex hook trust during refresh"

    # Automatic approval must hold rather than launder an independently
    # modified Codex hook when Claude refreshes the same qualified plugin.
    : >"$run_plugin_order_log"
    rm -f "$CODEX_HOOK_WRITES_FILE"
    printf '%s\n' '{"version":2,"plugins":{"example@test-market":[{"scope":"user","version":"1.3.0","gitCommitSha":"'$run_sha_new'"}]}}' >"$run_plugin_installed"
    printf '%s\n' '{"example@test-market":true}' >"$run_plugin_enabled_file"
    run_status=0
    CODEX_HOOK_SCENARIO=approve \
      CLAUDE_PLUGIN_CATALOG_FILE="$run_plugin_catalog" \
      CLAUDE_CONFIG_DIR="$HOME/.claude" \
      CLAUDE_PLUGIN_ENABLED_FILE="$run_plugin_enabled_file" \
      CLAUDE_INSTALL_MARKER="$run_plugin_install_marker" \
      fleet_run_apply_item "$run_store" vireo "$run_plugin_defs" plugins.example \
        '{"state":"enabled","marketplace":"test-market"}' '' >"$run_root/hooks-out" 2>&1 ||
      run_status=$?
    # Refused and nothing trusted; the hold is scoped to the Codex hooks, so
    # the Claude update (and its enable) still apply.
    [ "$run_status" -eq 0 ] &&
      grep -q '^  hold  Codex hooks for example@test-market (codex) — not approved' "$run_root/hooks-out" ||
      fail "automatic approval accepted a locally modified Codex hook (got $run_status): $(cat "$run_root/hooks-out")"
    [ "$(sed -n '1p' "$run_plugin_order_log")" = \
      'update example@test-market' ] ||
      fail "modified-hook refusal did not enter the update ledger"
    [ ! -e "$CODEX_HOOK_WRITES_FILE" ] ||
      fail "modified-hook refusal wrote Codex hook trust"

    # An untrusted hook is a separate state from modified drift. Matching
    # Codex bytes do not make a previously untrusted hook safe to stamp during
    # scheduled convergence; it needs an explicit owner approval.
    : >"$run_plugin_order_log"
    rm -f "$CODEX_HOOK_WRITES_FILE"
    printf '%s\n' '{"version":2,"plugins":{"example@test-market":[{"scope":"user","version":"1.3.0","gitCommitSha":"'$run_sha_new'"}]}}' >"$run_plugin_installed"
    printf '%s\n' '{"example@test-market":true}' >"$run_plugin_enabled_file"
    run_status=0
    CODEX_HOOK_SCENARIO=untrusted \
      CLAUDE_PLUGIN_CATALOG_FILE="$run_plugin_catalog" \
      CLAUDE_CONFIG_DIR="$HOME/.claude" \
      CLAUDE_PLUGIN_ENABLED_FILE="$run_plugin_enabled_file" \
      CLAUDE_INSTALL_MARKER="$run_plugin_install_marker" \
      fleet_run_apply_item "$run_store" vireo "$run_plugin_defs" plugins.example \
        '{"state":"enabled","marketplace":"test-market"}' '' >"$run_root/hooks-out" 2>&1 ||
      run_status=$?
    # Refused and nothing trusted; the hold is scoped to the Codex hooks, so
    # the Claude update (and its enable) still apply.
    [ "$run_status" -eq 0 ] &&
      grep -q '^  hold  Codex hooks for example@test-market (codex) — not approved' "$run_root/hooks-out" ||
      fail "automatic approval accepted an untrusted Codex hook (got $run_status): $(cat "$run_root/hooks-out")"
    [ "$(sed -n '1p' "$run_plugin_order_log")" = \
      'update example@test-market' ] ||
      fail "untrusted-hook refusal did not enter the update ledger"
    [ ! -e "$CODEX_HOOK_WRITES_FILE" ] ||
      fail "untrusted-hook refusal wrote Codex hook trust"

    # A Claude-only qualified plugin must not turn the absent Codex identity
    # into a held DSC item. The manager update still runs, but there is no
    # Codex approval ledger entry to write.
    : >"$run_plugin_order_log"
    : >"$run_plugin_install_marker"
    printf '%s\n' "{\"version\":2,\"plugins\":{\"example@test-market\":[{\"scope\":\"user\",\"version\":\"1.3.0\",\"gitCommitSha\":\"$run_sha_new\"}]}}" >"$run_plugin_installed"
    run_status=0
    CODEX_HOOK_SCENARIO=not-installed \
      CLAUDE_PLUGIN_CATALOG_FILE="$run_plugin_catalog" \
      CLAUDE_CONFIG_DIR="$HOME/.claude" \
      CLAUDE_PLUGIN_ENABLED_FILE="$run_plugin_enabled_file" \
      CLAUDE_INSTALL_MARKER="$run_plugin_install_marker" \
      fleet_run_apply_item "$run_store" vireo "$run_plugin_defs" plugins.example \
        '"enabled"' '' >/dev/null 2>&1 || run_status=$?
    [ "$run_status" -eq 0 ] ||
      fail "a Claude-only plugin was held by absent Codex ownership (got $run_status)"
    ! grep -qx approve "$run_plugin_order_log" ||
      fail "a Claude-only plugin attempted Codex hook approval"

    # U23 regression: a plugin never installed before has no record at all
    # (no installed_plugins.json, or no entry for its id) — that is an empty
    # identity requiring install, not a malformed-metadata hold.
    : >"$run_plugin_install_marker"
    rm -f "$run_plugin_installed"
    printf '%s\n' "{\"available\":[{\"pluginId\":\"example@test-market\",\"version\":\"1.3.0\",\"source\":{\"source\":\"git\",\"url\":\"https://example.invalid/example.git\",\"sha\":\"$run_sha_new\"}}]}" >"$run_plugin_catalog"
    CLAUDE_PLUGIN_CATALOG_FILE="$run_plugin_catalog" \
      CLAUDE_CONFIG_DIR="$HOME/.claude" CLAUDE_INSTALL_MARKER="$run_plugin_install_marker" \
      fleet_run_apply_item "$run_store" vireo "$run_plugin_defs" plugins.example \
        '"enabled"' '' >/dev/null || fail "never-installed plugin apply failed"
    grep -qx 'example@test-market' "$run_plugin_install_marker" ||
      fail "never-installed plugin (no installed_plugins.json) was not installed"
    : >"$run_plugin_install_marker"
    printf '%s\n' '{"version":2,"plugins":{}}' >"$run_plugin_installed"
    CLAUDE_PLUGIN_CATALOG_FILE="$run_plugin_catalog" \
      CLAUDE_CONFIG_DIR="$HOME/.claude" CLAUDE_INSTALL_MARKER="$run_plugin_install_marker" \
      fleet_run_apply_item "$run_store" vireo "$run_plugin_defs" plugins.example \
        '"enabled"' '' >/dev/null || fail "no-record plugin apply failed"
    grep -qx 'example@test-market' "$run_plugin_install_marker" ||
      fail "never-installed plugin (no entry in installed_plugins.json) was not installed"

    # U25 regression: THE SECOND RUN IS THE ONE THAT MATTERS. `claude plugin
    # enable` refuses a no-op — an already-enabled plugin exits non-zero — and
    # this arm's return value was that status, so a host that had converged
    # journalled `held` on every subsequent run, lost its plugins' `applied`
    # records, and starved every peer gated on its canary evidence. Apply the
    # same converged plugin twice: both passes must be `applied`.
    printf '%s\n' '{}' >"$run_plugin_enabled_file"
    : >"$run_plugin_install_marker"
    printf '%s\n' "{\"available\":[{\"pluginId\":\"example@test-market\",\"version\":\"1.3.0\",\"source\":{\"source\":\"git\",\"url\":\"https://example.invalid/example.git\",\"sha\":\"$run_sha_new\"}}]}" >"$run_plugin_catalog"
    printf '%s\n' "{\"version\":2,\"plugins\":{\"example@test-market\":[{\"scope\":\"user\",\"version\":\"1.3.0\",\"gitCommitSha\":\"$run_sha_new\"}]}}" >"$run_plugin_installed"
    for run_converged_pass in first second; do
      run_status=0
      CLAUDE_PLUGIN_CATALOG_FILE="$run_plugin_catalog" \
        CLAUDE_CONFIG_DIR="$HOME/.claude" \
        CLAUDE_PLUGIN_ENABLED_FILE="$run_plugin_enabled_file" \
        CLAUDE_INSTALL_MARKER="$run_plugin_install_marker" \
        fleet_run_apply_item "$run_store" vireo "$run_plugin_defs" plugins.example \
          '{"state":"enabled","marketplace":"test-market"}' '' >/dev/null 2>&1 ||
        run_status=$?
      [ "$run_status" -eq 0 ] ||
        fail "the $run_converged_pass apply of an enabled plugin exited $run_status, not 0"
    done
    [ "$(jq -r '.["example@test-market"]' "$run_plugin_enabled_file")" = true ] ||
      fail "the apply reported success without the plugin ending up enabled"
    [ ! -s "$run_plugin_install_marker" ] ||
      fail "a converged plugin was reinstalled by the state pass"
    # The disable direction is the same verb with the same refusal, so it gets
    # the same two passes rather than an assumption of symmetry.
    for run_converged_pass in first second; do
      run_status=0
      CLAUDE_PLUGIN_CATALOG_FILE="$run_plugin_catalog" \
        CLAUDE_CONFIG_DIR="$HOME/.claude" \
        CLAUDE_PLUGIN_ENABLED_FILE="$run_plugin_enabled_file" \
        CLAUDE_INSTALL_MARKER="$run_plugin_install_marker" \
        fleet_run_apply_item "$run_store" vireo "$run_plugin_defs" plugins.example \
          '{"state":"disabled","marketplace":"test-market"}' '' >/dev/null 2>&1 ||
        run_status=$?
      [ "$run_status" -eq 0 ] ||
        fail "the $run_converged_pass apply of a disabled plugin exited $run_status, not 0"
    done
    [ "$(jq -r '.["example@test-market"]' "$run_plugin_enabled_file")" = false ] ||
      fail "the disable apply reported success without the plugin ending up disabled"
    # A zero-config name is reported back by the manager as its qualified id;
    # exercise both directions so the fixed manager row cannot mask stale state.
    run_plugin_unqualified_defs='{"plugins":{"claude-example":{}}}'
    CLAUDE_CONFIG_DIR="$HOME/.claude" \
      CLAUDE_PLUGIN_ENABLED_FILE="$run_plugin_enabled_file" \
      CLAUDE_INSTALL_MARKER="$run_plugin_install_marker" \
      fleet_run_apply_item "$run_store" vireo "$run_plugin_unqualified_defs" plugins.claude-example \
        '"enabled"' '' >/dev/null || fail "unqualified plugin apply failed"
    CLAUDE_CONFIG_DIR="$HOME/.claude" \
      CLAUDE_PLUGIN_ENABLED_FILE="$run_plugin_enabled_file" \
      CLAUDE_INSTALL_MARKER="$run_plugin_install_marker" \
      fleet_run_apply_item "$run_store" vireo "$run_plugin_unqualified_defs" plugins.claude-example \
        '"disabled"' '' >/dev/null || fail "unqualified plugin disable failed"
    # AND THE SWALLOW IS NOT THE FIX: a manager that cannot report the state it
    # was asked to reach must still hold. An unwritable ledger leaves the stub's
    # `plugin list --json` with no row for the id, and no row is not `disabled`.
    run_status=0
    CLAUDE_PLUGIN_CATALOG_FILE="$run_plugin_catalog" \
      CLAUDE_CONFIG_DIR="$HOME/.claude" \
      CLAUDE_PLUGIN_ENABLED_FILE="$run_root/no-such-dir/enabled.json" \
      CLAUDE_INSTALL_MARKER="$run_plugin_install_marker" \
      fleet_run_apply_item "$run_store" vireo "$run_plugin_unqualified_defs" plugins.claude-example \
        '"enabled"' '' >/dev/null 2>&1 ||
      run_status=$?
    [ "$run_status" -eq 75 ] ||
      fail "an unverifiable plugin state exited $run_status, not 75"

    # The re-read accepts only the exact user-scoped manager record. A project
    # row, an ambiguous bare id, a non-boolean state, or a failed list command
    # cannot turn a state verb's non-zero exit into a false applied record.
    run_plugin_list_json='[{"id":"claude-example@test-market","scope":"project","enabled":true},{"id":"claude-example@test-market","scope":"user","enabled":false}]'
    run_plugin_list_status=0
    claude() {
      case "$1:$2:${3:-}" in
        plugin:list:--json)
          printf '%s\n' "$run_plugin_list_json"
          return "$run_plugin_list_status"
          ;;
        *) command claude "$@" ;;
      esac
    }
    [ "$(fleet_run_plugin_enabled claude-example@test-market)" = false ] ||
      fail "plugin state re-read accepted a project row over the user row"
    run_plugin_list_json='[{"id":"claude-example@one","scope":"user","enabled":true},{"id":"claude-example@two","scope":"user","enabled":false}]'
    run_status=0
    fleet_run_plugin_enabled claude-example >/dev/null || run_status=$?
    [ "$run_status" -eq 75 ] ||
      fail "plugin state re-read gave ambiguous bare ids exit $run_status, not 75"
    run_plugin_list_json='[{"id":"claude-example@one","scope":"user","enabled":true},{"id":"claude-example@two","scope":"user","enabled":"false"}]'
    run_status=0
    fleet_run_plugin_enabled claude-example >/dev/null || run_status=$?
    [ "$run_status" -eq 75 ] ||
      fail "plugin state re-read ignored a malformed matching bare-id row"
    run_plugin_list_json='[{"id":"claude-example@test-market","scope":"user","enabled":"false"}]'
    run_status=0
    fleet_run_plugin_enabled claude-example@test-market >/dev/null || run_status=$?
    [ "$run_status" -eq 75 ] ||
      fail "plugin state re-read gave a non-boolean enabled value exit $run_status, not 75"
    run_plugin_list_json='[{"id":"claude-example@test-market","scope":"user","enabled":true}]'
    run_plugin_list_status=75
    run_status=0
    fleet_run_plugin_enabled claude-example@test-market >/dev/null || run_status=$?
    # A failed list is a transient hold (74), owed a retry next pass.
    [ "$run_status" -eq 74 ] ||
      fail "plugin state re-read accepted output from a failed list command (got $run_status, not 74)"
    unset -f claude

    # A declared marketplace the harness never registered (headless hosts never
    # run Claude Code's interactive registration) is added from the user's own
    # synced declaration, and only from it.
    run_market_file="$run_root/marketplaces.json"
    run_market_log="$run_root/marketplace-add.log"
    printf '[]\n' >"$run_market_file"
    : >"$run_market_log"
    mkdir -p "$HOME/.claude"
    run_saved_settings=$(cat "$HOME/.claude/settings.json" 2>/dev/null || printf '{}')
    printf '%s\n' '{"extraKnownMarketplaces":{"test-market":{"source":{"source":"github","repo":"owner/test-market"}},"pinned-market":{"source":{"source":"github","repo":"owner/pinned","ref":"stable"}},"bad-ref-market":{"source":{"source":"github","repo":"owner/x","ref":"a;b"}},"bad-market":{"source":{"source":"directory","path":"-rf"}}}}' \
      >"$HOME/.claude/settings.json"
    CLAUDE_PLUGIN_MARKETPLACE_FILE="$run_market_file" CLAUDE_MARKETPLACE_ADD_LOG="$run_market_log" \
      CLAUDE_MARKETPLACE_ADD_NAME=test-market CLAUDE_CONFIG_DIR="$HOME/.claude" \
      fleet_run_ensure_marketplace test-market || fail "a declared unregistered marketplace was not registered"
    [ "$(cat "$run_market_log")" = owner/test-market ] ||
      fail "marketplace registration did not use the declared source"
    CLAUDE_PLUGIN_MARKETPLACE_FILE="$run_market_file" CLAUDE_MARKETPLACE_ADD_LOG="$run_market_log" \
      CLAUDE_CONFIG_DIR="$HOME/.claude" fleet_run_ensure_marketplace test-market ||
      fail "an already registered marketplace was not accepted"
    [ "$(wc -l <"$run_market_log" | tr -d ' ')" -eq 1 ] || fail "a registered marketplace was added again"
    CLAUDE_PLUGIN_MARKETPLACE_FILE="$run_market_file" CLAUDE_MARKETPLACE_ADD_LOG="$run_market_log" \
      CLAUDE_MARKETPLACE_ADD_NAME=pinned-market CLAUDE_CONFIG_DIR="$HOME/.claude" \
      fleet_run_ensure_marketplace pinned-market || fail "a pinned marketplace was not registered"
    [ "$(sed -n 2p "$run_market_log")" = owner/pinned#stable ] ||
      fail "marketplace registration dropped the declared ref"
    for run_market_refused in undeclared-market bad-market bad-ref-market; do
      run_status=0
      CLAUDE_PLUGIN_MARKETPLACE_FILE="$run_market_file" CLAUDE_MARKETPLACE_ADD_LOG="$run_market_log" \
        CLAUDE_CONFIG_DIR="$HOME/.claude" fleet_run_ensure_marketplace "$run_market_refused" || run_status=$?
      [ "$run_status" -eq 75 ] || fail "$run_market_refused marketplace registration exited $run_status, not 75"
    done
    [ "$(wc -l <"$run_market_log" | tr -d ' ')" -eq 2 ] ||
      fail "an undeclared, option-shaped, or bad-ref marketplace source reached the manager"
    # #56: a marketplace list that fails or times out is a transient hold
    # (74, retried next pass); the refusals above are standing (75).
    run_status=0
    (
      claude() { return 124; }
      fleet_run_cli_invalidate
      CLAUDE_CONFIG_DIR="$HOME/.claude" fleet_run_ensure_marketplace test-market
    ) || run_status=$?
    [ "$run_status" -eq 74 ] ||
      fail "a timed-out marketplace list exited $run_status, not the transient 74"
    printf '%s\n' "$run_saved_settings" >"$HOME/.claude/settings.json"

    # A different `yq` first on PATH (the Python one on Ubuntu) is stepped over.
    run_yq_decoy="$run_root/yq-decoy"
    mkdir -p "$run_yq_decoy"
    printf '#!/bin/sh\necho "yq 3.4.3"\n' >"$run_yq_decoy/yq"
    chmod +x "$run_yq_decoy/yq"
    (
      PATH="$run_yq_decoy:$PATH" XDG_CACHE_HOME="$run_root/cache"
      export PATH XDG_CACHE_HOME
      select_mikefarah_yq
      yq_is_mikefarah "$(command -v yq)" || fail "the Python yq decoy was not stepped over"
      [ ! -e "$run_root/cache/roundhouse" ] || fail "selecting yq wrote to the cache directory"
    ) || exit 1

    # §5.1.3: a STANDALONE hook is arbitrary code from outside the plugin trust
    # flow. It folds, resolves, reviews and journals — and the apply path
    # refuses it. The gate itself is exercised in tests/75-guards.sh; what is
    # asserted here is that the apply path consumes it as a HARD REFUSAL.
    run_status=0
    fleet_run_apply_item "$run_store" vireo "$run_defs" hooks.commit-guard \
      '"enabled"' '' >/dev/null 2>&1 || run_status=$?
    [ "$run_status" -eq 75 ] ||
      fail "an ungated standalone hook reached the apply path (got $run_status)"

    # A host with only apt cannot get jj, and §5.1's rule is "never a guess,
    # never a silent skip": the item HOLDS.
    run_status=0
    fleet_run_apply_item "$run_store" vireo "$run_defs" packages.jj \
      '"enabled"' apt >/dev/null 2>&1 || run_status=$?
    [ "$run_status" -eq 75 ] ||
      fail "an explicitly unavailable package did not hold (got $run_status)"

    # §6: on a managed config key the run REPORTS the drift and changes
    # nothing. A twice-daily job that silently reverts what someone typed four
    # hours ago is the exact surprise this system exists not to deliver. The
    # report reads each managed key's CURRENT on-disk value and prints it.
    mkdir -p "$HOME/.claude"
    printf '{"model":"opus","env":{}}\n' >"$HOME/.claude/settings.json"
    run_drift_out=$(fleet_run_apply_item "$run_store" vireo "$run_defs" \
      'config_files.~/.claude/settings.json' '{"keys":{"model":"managed"}}' '') ||
      fail "config_files did not converge as a report-only category"
    case $run_drift_out in
      *'config_files.~/.claude/settings.json model  on-disk="opus"'*) ;;
      *) fail "the managed-key drift report did not show the on-disk value: $run_drift_out" ;;
    esac
    # A managed key absent from the file is reported (null), never installed.
    run_drift_out=$(fleet_run_apply_item "$run_store" vireo "$run_defs" \
      'config_files.~/.claude/settings.json' '{"keys":{"telemetry.off":"managed"}}' '')
    case $run_drift_out in
      *'telemetry.off  on-disk=null'*) ;;
      *) fail "an absent managed key was not reported by the drift pass: $run_drift_out" ;;
    esac
    # An UNMANAGED key is not read or reported (§5), and the file is unchanged.
    run_drift_out=$(fleet_run_apply_item "$run_store" vireo "$run_defs" \
      'config_files.~/.claude/settings.json' '{"keys":{"model":"unmanaged"}}' '')
    case $run_drift_out in
      *'on-disk='*) fail "an unmanaged key was compared or reported: $run_drift_out" ;;
    esac
    [ "$(jq -r '.model' "$HOME/.claude/settings.json")" = opus ] ||
      fail "the drift report modified the config file — it must change nothing"

    # Declared boundary B-3: no state verb and no observed state either. 70 is
    # SATISFIED — nothing to do, here or on any host — and the canary gate
    # reads it as evidence, so the split from 75 is not cosmetic.
    for run_gap in agents.triage-bot mcp_servers.linear projects.roundhouse; do
      run_status=0
      fleet_run_apply_item "$run_store" vireo "$run_defs" "$run_gap" \
        '"enabled"' '' >/dev/null 2>&1 || run_status=$?
      [ "$run_status" -eq 70 ] ||
        fail "$run_gap claimed an apply path it does not have (got $run_status)"
    done
    # An UNKNOWN category is HELD, never satisfied. §7.7 holds the whole store
    # on a top-level key that is neither a category nor a host fact, so the run
    # never reaches the apply layer for one — but `fleet-apply ITEM` is invoked
    # directly and does. 70 here would journal `satisfied` for state this build
    # cannot interpret, which is positive canary evidence peers act on.
    for run_unknown in widgets.thing definitions_typo.x 'Plugins.Railyard'; do
      run_status=0
      fleet_run_apply_item "$run_store" vireo "$run_defs" "$run_unknown" \
        '"enabled"' '' >/dev/null 2>&1 || run_status=$?
      [ "$run_status" -eq 75 ] ||
        fail "unknown category $run_unknown reached satisfied evidence (got $run_status)"
    done
    # An UNRECOGNISED STATE is HELD, for every category. A typo (`enable`) or a
    # wrong type (`state: false`) used to fall into whatever each arm does with
    # "not enabled": packages reported SATISFIED — positive canary evidence that
    # malformed desired state had converged fleet-wide — and plugins silently
    # DISABLED the plugin.
    for run_badstate in '"enable"' '"Enabled"' '{"state":false}' '{"state":"on"}' \
      '"present"'; do
      for run_baditem in packages.jj plugins.railyard skills.tdd agents.triage-bot; do
        run_status=0
        fleet_run_apply_item "$run_store" vireo "$run_defs" "$run_baditem" \
          "$run_badstate" homebrew >/dev/null 2>&1 || run_status=$?
        [ "$run_status" -eq 75 ] ||
          fail "$run_baditem at state $run_badstate was not held (got $run_status)"
      done
    done
    # …and a value that carries NO state at all still reads `enabled` (§4), so
    # the guard does not catch config_files or definitions maps.
    fleet_run_apply_item "$run_store" vireo "$run_defs" \
      definitions.packages.jj '{"homebrew":"jj"}' '' ||
      fail "the unknown-state guard caught a definitions map that states no state"
    # POLICY AND DEFINITIONS ARE NOT STATES and must dispatch BEFORE the guard.
    # `policy.cadence_hours: 12` is a scalar that is neither enabled nor
    # disabled, so guarding it first would hold every policy item on every host
    # forever and downstream hosts could never get the canary evidence a policy
    # change needs.
    for run_policy_item in 'policy.cadence_hours 12' \
      'policy.canary_group "canary"' 'policy.canary_wait_hours 0' \
      'definitions.packages.jj "jj"'; do
      fleet_run_apply_item "$run_store" vireo "$run_defs" \
        "${run_policy_item%% *}" "${run_policy_item#* }" '' ||
        fail "a policy/definitions item was held by the state guard: $run_policy_item"
    done
    # A desired state of `disabled` on a package is the same shape: removal is
    # §10.3's separate capped decision driven by applied/, never this path, so
    # there is nothing to do rather than something that was refused — and that
    # holds whether or not this host has a manager that could have PROVIDED the
    # package, which is why the state is asked before the resolver. Asking the
    # resolver first made an unprovidable disabled package journal `held` and
    # block every downstream host on evidence nobody could ever produce.
    for run_pkg_managers in homebrew apt ''; do
      run_status=0
      fleet_run_apply_item "$run_store" vireo "$run_defs" packages.jj \
        '"disabled"' "$run_pkg_managers" >/dev/null 2>&1 || run_status=$?
      [ "$run_status" -eq 70 ] ||
        fail "a disabled package with managers '$run_pkg_managers' did not read as satisfied (got $run_status)"
    done
    # …and the other side of the split: a miss about THIS HOST's capability is
    # HELD, never satisfied. A peer that CAN apply the item must not converge
    # on this host's inability, so those misses have to keep blocking.
    # A standalone skill this host has nowhere to put (no `skill_roots` in the
    # host-local config) is exactly that shape.
    run_status=0
    fleet_run_apply_item "$run_store" vireo "$run_defs" skills.tdd \
      '"enabled"' '' >/dev/null 2>&1 || run_status=$?
    [ "$run_status" -eq 75 ] ||
      fail "a host that cannot place a standalone skill reported it satisfied (got $run_status)"
    # Individual skills retain manager provenance and never expose repository
    # siblings. The fake manager models explicit selection from both layouts.
    (
      HOME="$run_root/skill-home"
      ROUNDHOUSE_CONFIG="$run_root/skill-config.json"
      export HOME ROUNDHOUSE_CONFIG
      mkdir -p "$HOME/.agents/skills/managed" "$HOME/.codex/skills" \
        "$run_root/skill-repository/selected" "$run_root/skill-repository/unrelated" \
        "$run_root/standalone-repository"
      printf 'managed contents\n' >"$HOME/.agents/skills/managed/SKILL.md"
      printf 'selected contents\n' >"$run_root/skill-repository/selected/SKILL.md"
      printf 'unrelated contents\n' >"$run_root/skill-repository/unrelated/SKILL.md"
      printf 'standalone contents\n' >"$run_root/standalone-repository/SKILL.md"
      printf '{"skills":{"managed":{"source":"example/collection","skillPath":"nested/managed","skillFolderHash":"unchanged"}}}\n' \
        >"$HOME/.agents/.skill-lock.json"
      cp "$HOME/.agents/.skill-lock.json" "$run_root/skill-lock-before.json"
      ln -s "$HOME/.agents/skills/managed" "$HOME/.codex/skills/managed"
      mkdir -p "$HOME/.claude/skills"
      ln -s "$HOME/.agents/skills/managed" "$HOME/.claude/skills/managed"
      printf '{"skill_roots":[{"path":"~/.codex/skills","agents":["codex"]},{"path":"~/.claude/skills","agents":["claude"]}]}\n' \
        >"$ROUNDHOUSE_CONFIG"
      npx() {
        [ "$1" = --yes ] || fail "npx package installation could prompt"
        shift
        [ "$#" -eq 11 ] && [ "$1" = skills ] && [ "$2" = add ] &&
          [ "$4" = --skill ] && [ "$6" = --full-depth ] && [ "$7" = --global ] &&
          [ "$8" = --yes ] && [ "$9" = --agent ] && [ "${10}" = claude-code ] &&
          [ "${11}" = codex ] ||
          fail "skill install omitted explicit skill/agent selection: $*"
        printf '%s\n' "$5" >>"$run_root/skill-manager-calls"
        [ "$5" != noop ] || return 0
        [ "$5" != slow ] || return 124
        mkdir -p "$HOME/.agents/skills/$5"
        if [ -f "$3/SKILL.md" ]; then
          cp "$3/SKILL.md" "$HOME/.agents/skills/$5/SKILL.md"
        else
          cp "$3/$5/SKILL.md" "$HOME/.agents/skills/$5/SKILL.md"
        fi
        [ "$5" = unexposed ] || ln -s "$HOME/.agents/skills/$5" "$HOME/.claude/skills/$5"
        jq --arg name "$5" --arg source "$3" \
          '.skills[$name] = {source:$source,skillPath:$name}' \
          "$HOME/.agents/.skill-lock.json" >"$run_root/skill-lock-next.json"
        mv "$run_root/skill-lock-next.json" "$HOME/.agents/.skill-lock.json"
      }
      fleet_run_apply_item "$run_store" vireo '{}' skills.managed '"enabled"' '' ||
        fail "existing canonical managed skill was not recognised without a definition"
      [ ! -e "$run_root/skill-manager-calls" ] || fail "existing managed skill was reinstalled"
      cmp "$HOME/.agents/.skill-lock.json" "$run_root/skill-lock-before.json" ||
        fail "existing manager lock changed"
      [ -L "$HOME/.codex/skills/managed" ] || fail "existing mitigation link changed"
      [ "$(cat "$HOME/.agents/skills/managed/SKILL.md")" = 'managed contents' ] ||
        fail "existing canonical contents changed"
      run_status=0
      fleet_run_apply_item "$run_store" vireo \
        '{"skills":{"managed":{"source":"https://github.com/other/collection"}}}' \
        skills.managed '"enabled"' '' || run_status=$?
      [ "$run_status" -eq 75 ] || fail "a managed skill with a different source was accepted"
      fleet_run_apply_item "$run_store" vireo \
        '{"skills":{"managed":{"source":"https://github.com/example/collection.git"}}}' \
        skills.managed '"enabled"' '' || fail "equivalent manager source spellings differed"
      rm "$HOME/.claude/skills/managed"
      run_status=0
      fleet_run_apply_item "$run_store" vireo '{}' skills.managed '"enabled"' '' || run_status=$?
      [ "$run_status" -eq 75 ] || fail "canonical presence hid missing Claude exposure"
      [ ! -e "$run_root/skill-manager-calls" ] || fail "missing exposure reinstalled managed contents"
      ln -s "$HOME/.agents/skills/managed" "$HOME/.claude/skills/managed"
      run_skill_defs=$(jq -cn --arg collection "$run_root/skill-repository" \
        --arg standalone "$run_root/standalone-repository" \
        '{skills:{selected:{source:$collection},standalone:{source:$standalone},unexposed:{source:$standalone},noop:{source:$collection},slow:{source:$collection}}}')
      fleet_run_apply_item "$run_store" vireo "$run_skill_defs" skills.selected '"enabled"' '' ||
        fail "missing collection skill failed to install"
      [ "$(cat "$HOME/.agents/skills/selected/SKILL.md")" = 'selected contents' ] ||
        fail "the selected skill contents were not installed"
      [ "$(find "$HOME" -name SKILL.md | wc -l | tr -d ' ')" -eq 2 ] ||
        fail "the multi-skill installation exposed unrelated skills"
      [ ! -e "$HOME/.codex/skills/selected" ] || fail "repository was cloned into the discovery root"
      jq -e '.skills.selected.skillPath == "selected" and .skills.managed.skillFolderHash == "unchanged"' \
        "$HOME/.agents/.skill-lock.json" >/dev/null || fail "manager tracking was lost"
      fleet_run_apply_item "$run_store" vireo "$run_skill_defs" skills.standalone '"enabled"' '' ||
        fail "standalone repository support regressed"
      [ -f "$HOME/.agents/skills/standalone/SKILL.md" ] || fail "standalone skill was not installed"
      run_status=0
      fleet_run_apply_item "$run_store" vireo "$run_skill_defs" skills.noop '"enabled"' '' || run_status=$?
      [ "$run_status" -eq 75 ] || fail "manager success without installed skill was accepted"
      # #56: a bounded `npx skills add` that fails or times out (124) is a
      # TRANSIENT hold, owed a retry next pass, not a standing 75 that waits
      # for the full cadence.
      run_status=0
      fleet_run_apply_item "$run_store" vireo "$run_skill_defs" skills.slow '"enabled"' '' || run_status=$?
      [ "$run_status" -eq 74 ] || fail "a timed-out skills add was not a transient hold (got $run_status)"
      fleet_run_hold_owes_retry "$run_status" false ||
        fail "a timed-out skills add left the poll floor free to skip its retry"
      run_status=0
      fleet_run_apply_item "$run_store" vireo "$run_skill_defs" skills.unexposed '"enabled"' '' || run_status=$?
      [ "$run_status" -eq 75 ] || fail "manager install without requested harness exposure was accepted"
      cp "$ROUNDHOUSE_CONFIG" "$run_root/skill-config-before.json"
      jq '.skill_roots[0].path = "~/custom-skills"' "$ROUNDHOUSE_CONFIG" >"$run_root/skill-config-custom.json"
      cp "$run_root/skill-config-custom.json" "$ROUNDHOUSE_CONFIG"
      fleet_run_apply_item "$run_store" vireo "$run_skill_defs" skills.selected '"enabled"' '' ||
        fail "native harness exposure did not satisfy an alternative custom root"
      rm "$HOME/.claude/skills/selected"
      run_status=0
      fleet_run_apply_item "$run_store" vireo "$run_skill_defs" skills.selected '"enabled"' '' || run_status=$?
      [ "$run_status" -eq 75 ] || fail "canonical presence hid missing requested harness exposure"
      ln -s "$HOME/.agents/skills/selected" "$HOME/.claude/skills/selected"
      cp "$run_root/skill-config-before.json" "$ROUNDHOUSE_CONFIG"
      # Presence in a later configured root (including symlinks) also suffices.
      mkdir -p "$HOME/.claude/skills/manual"
      printf 'manual\n' >"$HOME/.claude/skills/manual/SKILL.md"
      run_status=0
      fleet_run_apply_item "$run_store" vireo '{}' skills.manual '"enabled"' '' || run_status=$?
      [ "$run_status" -eq 75 ] || fail "partial manual harness exposure was accepted"
      mkdir -p "$HOME/.codex/skills/manual"
      printf 'manual\n' >"$HOME/.codex/skills/manual/SKILL.md"
      fleet_run_apply_item "$run_store" vireo '{}' skills.manual '"enabled"' '' ||
        fail "configured manual harness exposure was ignored"
    )
    # The harness-absent arm is the same rule and cannot be reached
    # behaviourally here — the fixture PATH ships a `claude` stub — so it is
    # asserted on the apply layer's own text, the way tests/75-guards.sh
    # asserts the publish guards.
    cli_function_body fleet_run_apply_item |
      grep -q 'command -v claude >/dev/null 2>&1 || return 75' ||
      fail "a host with no harness no longer HOLDS a plugin item; it would read as satisfied evidence"
    # A plugin-qualified skill rides its plugin and needs nothing of its own.
    fleet_run_apply_item "$run_store" vireo "$run_defs" \
      skills.superpowers/brainstorming '"enabled"' '' ||
      fail "a plugin-delivered skill was not treated as its plugin's business"
    # Policy is read, not installed; a definition is a lookup, not a want.
    fleet_run_apply_item "$run_store" vireo "$run_defs" \
      definitions.packages.jj '{"homebrew":"jj"}' '' ||
      fail "a definitions item was treated as something to install"

    # --- §5's rendered aliases reach ssh only through the include line ---
    printf 'Host personal\n  HostName elsewhere.invalid\n' >"$run_root/prior-config"
    mkdir -p "$HOME/.ssh"
    cp "$run_root/prior-config" "$HOME/.ssh/config"
    fleet_run_ssh_include || fail "the ssh include line was not ensured"
    [ "$(head -1 "$HOME/.ssh/config")" = "Include $HOME/.ssh/config.d/roundhouse" ] ||
      fail "the include is not first, so ssh_config's first-value-wins rule buries it"
    grep -Fq 'Host personal' "$HOME/.ssh/config" ||
      fail "ensuring the include discarded the operator's own aliases (B-2)"
    fleet_run_ssh_include
    fleet_run_ssh_include
    [ "$(grep -c "^Include $HOME/.ssh/config.d/roundhouse\$" "$HOME/.ssh/config")" -eq 1 ] ||
      fail "the include line is not idempotent"

    # --- §7.6 the verdict, host-local and never replicated ---
    fleet_run_verdict_write plugins.railyard 4f1c9a02e8 'unchanged from the group layer'
    case $(fleet_run_verdict_path plugins.railyard) in
      "$run_root"/store.run/verdicts/*) ;;
      *) fail "the verdict did not land in the host-local store.run/" ;;
    esac
    [ ! -e "$run_store/verdicts" ] ||
      fail "a consent-shaped artifact reached the fleet-writable store"
    [ "$(fleet_run_verdict_digest plugins.railyard)" = 4f1c9a02e8 ] ||
      fail "the stored verdict did not round-trip its digest"

    # --- §8.2b's evidence, assembled from records rather than from claims ---
    printf '%s\n' vireo wren corvid >"$run_root/hosts"
    fleet_applied_record "$run_store" wren plugins.ponytail aaa111 \
      2026-08-07T08:00:00Z
    fleet_run_applied_elsewhere "$run_store" vireo plugins.ponytail aaa111 \
      "$run_root/hosts" ||
      fail "a peer's current applied digest did not count as applied-elsewhere"
    # A value the peer has since moved off is not "applied and not since
    # superseded" — the record shape answers that without a journal replay.
    fleet_applied_record "$run_store" wren plugins.ponytail bbb222 \
      2026-08-07T09:00:00Z
    ! fleet_run_applied_elsewhere "$run_store" vireo plugins.ponytail aaa111 \
      "$run_root/hosts" ||
      fail "a superseded value still read as applied elsewhere"
    ! fleet_run_applied_elsewhere "$run_store" wren plugins.ponytail bbb222 \
      "$run_root/hosts" ||
      fail "a host's own applied record counted as a PEER's evidence"

    fleet_journal_append "$run_store" wren \
      "$(jq -cn '{item:"plugins.ponytail",digest:"bbb222",outcome:"applied",
        at:"2026-08-07T09:00:00Z"}')"
    [ "$(fleet_run_journal_at "$run_store" plugins.ponytail bbb222 "$run_root/hosts")" = \
      2026-08-07T09:00:00Z ] ||
      fail "the journal at-time for a value was not read back"
    [ -z "$(fleet_run_journal_at "$run_store" plugins.ponytail zzz "$run_root/hosts")" ] ||
      fail "an unrecorded digest produced a journal time out of nowhere"

    # The evidence document feeds the ladder unchanged: the split between
    # `grounded` and `asserted` is the safety property, and only rule 2 reads
    # the self-asserted half.
    run_mine='{"grounded":{"value":"v2-vireo","revert_replaced":null,
      "revert_set_to":null,"applied_elsewhere":true,"journal_at":null},
      "asserted":{"session":"scheduled/agent"}}'
    run_theirs='{"grounded":{"value":"v2-wren","revert_replaced":null,
      "revert_set_to":null,"applied_elsewhere":false,"journal_at":null},
      "asserted":{"session":"scheduled/agent"}}'
    run_decision=$(fleet_run_evidence plugins.ponytail 1500 "$run_mine" "$run_theirs" |
      fleet_resolve_decide)
    [ "$(printf '%s\n' "$run_decision" | jq -r '.verdict + " " + (.rule | tostring)')" = \
      'mine 4' ] ||
      fail "the assembled evidence did not reach rule 4: $run_decision"
    # A missing session trailer reads as a human and escalates, which is the
    # conservative default the whole ladder is ordered around.
    run_decision=$(fleet_run_evidence plugins.ponytail 1500 \
      "$(printf '%s\n' "$run_mine" | jq -c '.asserted = {}')" "$run_theirs" |
      fleet_resolve_decide)
    [ "$(printf '%s\n' "$run_decision" | jq -r '.verdict')" = escalate ] ||
      fail "an absent session trailer did not escalate: $run_decision"

    # --- §10.8's revert-signature predicate, wired to this host's own journal ---
    fleet_journal_append "$run_store" vireo \
      "$(jq -cn '{item:"plugins.ponytail",digest:"aaa111",outcome:"applied",
        at:"2026-08-06T09:00:00Z"}')"
    fleet_journal_append "$run_store" vireo \
      "$(jq -cn '{item:"plugins.ponytail",digest:"bbb222",outcome:"applied",
        at:"2026-08-07T09:00:00Z"}')"
    fleet_run_is_revert "$run_store" vireo plugins.ponytail aaa111 ||
      fail "applied-then-withdrawn-now-back did not read as a revert"
    # The mirror assertions: a promotion and a re-signing are the CURRENTLY
    # applied digest and must stay silent, or §7.2's "triggers no review
    # anywhere" stops being true.
    ! fleet_run_is_revert "$run_store" vireo plugins.ponytail bbb222 ||
      fail "the currently applied digest read as a revert (a promotion would re-review)"

    # --- §10.1 canary membership is a grep across the host files ---
    cat >"$run_root/layers/hosts/vireo.yaml" <<'YAML'
platform: macos
groups: [development, canary]
YAML
    cat >"$run_root/layers/hosts/wren.yaml" <<'YAML'
platform: macos
groups: [development]
YAML
    printf '%s\n' vireo wren >"$run_root/canary-hosts"
    [ "$(fleet_run_canary_hosts "$run_root/layers" canary "$run_root/canary-hosts")" = vireo ] ||
      fail "canary membership did not come from the host files' own groups list"

    mkdir -p "$run_root/layers/hosts/vireo"
    for run_bad_groups in 'groups: [broken' 'groups: canary'; do
      printf '%s\n' "$run_bad_groups" >"$run_root/layers/hosts/vireo/groups.yaml"
      if fleet_run_canary_hosts "$run_root/layers" canary "$run_root/canary-hosts" \
        >/dev/null 2>&1; then
        fail "malformed facts silently removed the sole canary"
      fi
    done
    rm "$run_root/layers/hosts/vireo/groups.yaml"

    # --- provenance is FILE, never file:line ---
    mkdir -p "$run_root/layers/groups"
    cat >"$run_root/layers/fleet.yaml" <<'YAML'
plugins:
  ponytail: enabled
YAML
    cat >"$run_root/layers/groups/development.yaml" <<'YAML'
# a comment, which is why yq's line operator is not the answer
plugins:
  ponytail: v1.6.0
YAML
    [ "$(fleet_run_item_layer "$run_root/layers" vireo plugins.ponytail)" = \
      groups/development.yaml ] ||
      fail "the winning layer for an item was not the narrowest one that speaks"
    ! fleet_run_item_layer "$run_root/layers" vireo plugins.nothing 2>/dev/null ||
      fail "an item no layer carries reported a winning file"

    # --- §10.2 seeding: the working copy, and nothing else ---
    # A TEST hook substitutes the inventory snapshot: a fixture that shells out
    # to the real collector passes for the wrong reason on the next runner
    # image, and this hook decides what gets DESCRIBED, never what is trusted.
    cat >"$run_root/snapshot.jsonl" <<'JSONL'
{"kind":"plugin","status":"present","data":{"agent":"claude","name":"ponytail","marketplace":"novotnyllc","enabled":true}}
{"kind":"plugin","status":"present","data":{"agent":"claude","name":"legal","marketplace":"novotnyllc","enabled":false}}
{"kind":"plugin","status":"present","data":{"agent":"codex","name":"ponytail","marketplace":"codex-catalog","enabled":false}}
{"kind":"plugin","status":"present","data":{"agent":"codex","name":"codex-only","marketplace":"codex-catalog","enabled":true}}
{"kind":"plugin","status":"present","data":{"name":"unknown-harness","marketplace":"unknown","enabled":true}}
{"kind":"skill","status":"present","data":{"name":"grilling"}}
{"kind":"package","status":"present","data":{"name":"jq"}}
{"kind":"package","status":"present","data":{"name":"manual-tool","manual":true}}
{"kind":"package","status":"present","data":{"name":"manual-tool","manual":false}}
{"kind":"package","status":"present","data":{"name":"dependency","manual":false}}
{"kind":"package","status":"present","data":{"name":"dependency","manual":null}}
{"kind":"package","status":"present","data":{"name":"unknown","manual":null}}
{"kind":"package","status":"present","data":{"name":"kept-dependency","manual":false}}
{"kind":"package","status":"absent","data":{"name":"dependency","manual":true}}
{"kind":"package","id":"npm:@example/cli","status":"present","data":{"manager":"npm","name":"@example/cli","installed_version":"1.0.0"}}
{"kind":"package","id":"fnm:node","status":"present","data":{"manager":"fnm","name":"node","installed_version":"v26.7.0","candidate_version":null,"update_available":false}}
{"kind":"plugin","status":"absent","data":{"agent":"claude","name":"never-installed","marketplace":"x","enabled":true}}
JSONL
    run_seed_host=$(fleet_host_name)
    cat >"$run_store/hosts/$run_seed_host.yaml" <<'YAML'
platform: macos
groups: [development]
plugins:
  hand-authored: enabled
packages:
  kept-dependency: disabled
YAML
    run_seed_out=$(ROUNDHOUSE_SELFTEST=1 \
      ROUNDHOUSE_SEED_SNAPSHOT="$run_root/snapshot.jsonl" \
      fleet_seed_command 2>&1) ||
      fail "fleet-seed failed on a fixture snapshot: $run_seed_out"
    case $run_seed_out in
      *'working copy only'*) ;;
      *) fail "fleet-seed did not say it stopped at the working copy: $run_seed_out" ;;
    esac
    run_seeded="$run_store/hosts/$run_seed_host.yaml"
    assert_contains "$run_seed_out" 'roundhouse: seed scope manual: 2 package(s) seeded, 3 dependency/unknown package(s) not seeded'
    # §8.2 P0: the AGENT KEYS are not seeded. A machine snapshot in the host
    # layer re-added every retired plugin and overrode every change made
    # anywhere else; packages and the host facts still seed.
    yq -e '.packages.jq == "enabled" and .packages."manual-tool" == "enabled" and
      .packages.dependency == null and .packages.unknown == null and
      .packages."kept-dependency" == "disabled"' "$run_seeded" >/dev/null ||
      fail "manual seeding did not filter packages or preserve an existing dependency entry"
    yq -e '.plugins.ponytail == null and .plugins.legal == null and
      .plugins."codex-only" == null and .plugins."unknown-harness" == null' \
      "$run_seeded" >/dev/null ||
      fail "seeding still writes installed plugins into the host layer"
    yq -e '.skills == null' "$run_seeded" >/dev/null ||
      fail "seeding still writes installed skills into the host layer"
    ! grep -Fq 'never-installed' "$run_seeded" ||
      fail "seeding described something the snapshot reports absent"
    # The fnm runtime record is never a package (Homebrew would read
    # `packages.node` as its own `node` formula), and seeding never writes
    # `runtimes:` either: that category enters the store by hand. An npm
    # global is not seeded: without an `npm:` definition it would resolve to
    # a system manager and be owned without ever being carried by a switch.
    yq -e '.packages.jq == "enabled" and .packages.node == null and .runtimes == null and
      .packages["@example/cli"] == null' \
      "$run_seeded" >/dev/null ||
      fail "seeding turned the fnm runtime record into desired state"
    [ -z "$(fleet_applied_digest "$run_store" "$run_seed_host" packages.node)" ] ||
      fail "seeding asserted applied evidence for the fnm runtime as a package"
    # Re-seeding UPSERTS and never removes: a hand-authored entry survives,
    # agent entries included — the seed stops writing them, it does not delete.
    grep -Fq 'hand-authored:' "$run_seeded" ||
      fail "seeding removed a hand-authored entry (re-seed must upsert)"
    # The first convergence after seeding is a no-op BY CONSTRUCTION, which is
    # the safety property worth paying a verbose host file for.
    [ -f "$(fleet_applied_path "$run_store" "$run_seed_host")" ] ||
      fail "seeding wrote no applied/<host>.yaml, so the first run would adopt everything"
    [ -n "$(fleet_applied_digest "$run_store" "$run_seed_host" packages.jq)" ] ||
      fail "seeding wrote no applied evidence for the package it seeded"
    [ -z "$(fleet_applied_digest "$run_store" "$run_seed_host" packages.kept-dependency)" ] ||
      fail "manual seeding asserted applied evidence for a skipped dependency"
    [ -z "$(fleet_applied_digest "$run_store" "$run_seed_host" plugins.ponytail)" ] &&
      [ -z "$(fleet_applied_digest "$run_store" "$run_seed_host" plugins.codex-only)" ] &&
      [ -z "$(fleet_applied_digest "$run_store" "$run_seed_host" skills.grilling)" ] ||
      fail "seeding asserted applied evidence for an agent item it no longer seeds"
    # Unanimity promotion skips the agent keys too: a plugin every host file
    # happens to carry identically is not proposed fleet-wide.
    run_prop_root="$run_root/proposal-layers"
    mkdir -p "$run_prop_root/hosts" "$run_root/proposal-tmp" "$run_root/proposal-store"
    for run_prop_host in vireo wren; do
      printf 'platform: macos\nplugins:\n  ponytail: enabled\nskills:\n  tdd: enabled\npackages:\n  jq: enabled\n' \
        >"$run_prop_root/hosts/$run_prop_host.yaml"
    done
    printf '%s\n' vireo wren >"$run_root/proposal-tmp/hosts"
    fleet_run_proposals "$run_root/proposal-store" vireo "$run_prop_root" \
      "$run_root/proposal-tmp"
    [ -f "$run_root/proposal-store/proposals/promote-packages-jq-to-fleet.yaml" ] ||
      fail "a unanimous package was no longer proposed for promotion"
    [ -z "$(find "$run_root/proposal-store/proposals" \
      -name 'promote-plugins-*' -o -name 'promote-skills-*' | head -1)" ] ||
      fail "a unanimous agent item was proposed for promotion"
    # A missing item or unreadable host cannot turn two votes into unanimity.
    printf '%s\n' finch >>"$run_root/proposal-tmp/hosts"
    for run_prop_facts in 'platform: linux' 'packages: ['; do
      printf '%s\n' "$run_prop_facts" >"$run_prop_root/hosts/finch.yaml"
      fleet_run_proposals "$run_root/partial-store" vireo "$run_prop_root" \
        "$run_root/proposal-tmp"
      [ ! -e "$run_root/partial-store/proposals/promote-packages-jq-to-fleet.yaml" ] ||
        fail "a package carried by only two of three hosts was proposed"
    done
    # It stops at the working copy: no describe, no bookmark, no push. There is
    # no repository here at all, and seeding must not need one.
    [ ! -e "$run_store/.jj" ] ||
      fail "fleet-seed created a repository"

    # --- machine truth is SEEDED, not hand-authored (G4) ---
    # `platform` and `groups` are host FACTS the fold reads to pick the `os/`
    # and `groups/` layers. Seeding captured the three observed surfaces and
    # not these, so every enrolled host needed a hand-written hosts/<name>.yaml
    # before its own layers resolved at all. config.json already states both,
    # validated, so there is nothing to infer.
    # `transport: local` because that is how fleet_host_name resolves this
    # machine's own name out of config.json — the same machine the seed writes.
    cat >"$run_root/seed-config.json" <<JSONC
{"version":1,"machines":{"$run_seed_host":{"platform":"linux","transport":"local",
  "groups":["development","canary"],"package_managers":["apt"]}}}
JSONC
    for run_seed_scope in null '"all"'; do
      jq -c --arg h "$run_seed_host" --argjson scope "$run_seed_scope" \
        '.machines[$h].seed_scope = $scope' "$run_root/seed-config.json" \
        >"$run_root/seed-scope.json"
      ROUNDHOUSE_SELFTEST=1 ROUNDHOUSE_CONFIG="$run_root/seed-scope.json" \
        ROUNDHOUSE_SEED_SNAPSHOT="$run_root/snapshot.jsonl" \
        fleet_seed_command >/dev/null 2>&1 ||
        fail "fleet-seed failed with seed_scope $run_seed_scope"
      if [ "$run_seed_scope" = null ]; then
        yq -e '.packages.dependency == null and .packages.unknown == null' "$run_seeded" >/dev/null ||
          fail "a null seed_scope did not default to manual"
      else
        yq -e '.packages.dependency == "enabled" and .packages.unknown == "enabled" and
          .packages."kept-dependency" == "enabled"' "$run_seeded" >/dev/null ||
          fail "seed_scope all did not seed dependencies and unknown packages"
      fi
    done
    rm -f "$run_seeded"
    ROUNDHOUSE_SELFTEST=1 ROUNDHOUSE_CONFIG="$run_root/seed-config.json" \
      ROUNDHOUSE_SEED_SNAPSHOT="$run_root/snapshot.jsonl" \
      fleet_seed_command >/dev/null 2>&1 ||
      fail "fleet-seed failed with machine facts to seed"
    yq -e '.platform == "linux"' "$run_seeded" >/dev/null ||
      fail "seeding did not take platform from config.json — machine-truth still needs a hand-authored host file"
    [ "$(yq -r '(.groups // []) | join(",")' "$run_seeded")" = development,canary ] ||
      fail "seeding did not take groups from config.json"
    # Without the manager list the resolver tries nothing and every enabled
    # package is held as unprovidable on a host whose manager provides it.
    [ "$(yq -r '(.package_managers // []) | join(",")' "$run_seeded")" = apt ] ||
      fail "seeding did not take package_managers from config.json — every package would be held"
    # The run reads the fold from the PUBLISHED tree, so a fact seeded this run
    # only lands next run. Until then the host's own config answers; a fold
    # that states the fact — even as [] — still wins.
    [ "$(ROUNDHOUSE_CONFIG="$run_root/seed-config.json" \
      fleet_run_package_managers '{"packages":{}}' "$run_seed_host")" = apt ] ||
      fail "a fold without package_managers did not fall back to config.json on the first run"
    [ "$(ROUNDHOUSE_CONFIG="$run_root/seed-config.json" \
      fleet_run_package_managers '{"package_managers":["homebrew","winget"]}' \
      "$run_seed_host")" = "homebrew winget" ] ||
      fail "the fold's own package_managers did not win over config.json"
    [ -z "$(ROUNDHOUSE_CONFIG="$run_root/seed-config.json" \
      fleet_run_package_managers '{"package_managers":[]}' "$run_seed_host")" ] ||
      fail "an explicit empty package_managers in the fold was overridden by config.json"
    yq -e '.packages.jq != null' "$run_seeded" >/dev/null ||
      fail "seeding the facts cost the observed surfaces"
    # A fact already in the host file WINS: someone wrote it deliberately and
    # seeding is not the place to relitigate it.
    fleet_record_write "$run_seeded" \
      "$(fleet_record_read "$run_seeded" '{}' | jq -c '.platform = "macos"')"
    ROUNDHOUSE_SELFTEST=1 ROUNDHOUSE_CONFIG="$run_root/seed-config.json" \
      ROUNDHOUSE_SEED_SNAPSHOT="$run_root/snapshot.jsonl" \
      fleet_seed_command >/dev/null 2>&1 ||
      fail "re-seeding failed over a hand-authored fact"
    yq -e '.platform == "macos"' "$run_seeded" >/dev/null ||
      fail "seeding overwrote a hand-authored platform with the config's"
    # …except package_managers, which config.json OWNS. The first seed froze
    # the list and a later edit to config.json (adding npm) never reached the
    # store. Re-seeding refreshes it, in config order, idempotently, and
    # touches no other host's file; a config that states no list keeps it.
    printf 'platform: linux\npackage_managers: [apt]\n' >"$run_store/hosts/other-host.yaml"
    run_other_before=$(cat "$run_store/hosts/other-host.yaml")
    jq -c --arg h "$run_seed_host" \
      '.machines[$h].package_managers = ["linuxbrew","apt","npm"]' \
      "$run_root/seed-config.json" >"$run_root/seed-config-npm.json"
    ROUNDHOUSE_SELFTEST=1 ROUNDHOUSE_CONFIG="$run_root/seed-config-npm.json" \
      ROUNDHOUSE_SEED_SNAPSHOT="$run_root/snapshot.jsonl" \
      fleet_seed_command >"$run_root/seed-refresh.out" 2>&1 ||
      fail "re-seeding failed after a package_managers change in config.json"
    grep -Fq 'package_managers for' "$run_root/seed-refresh.out" ||
      fail "a package_managers refresh that changed the list said nothing"
    [ "$(yq -r '(.package_managers // []) | join(",")' "$run_seeded")" = linuxbrew,apt,npm ] ||
      fail "a package_managers change in config.json did not refresh the host's store fact (or lost config order)"
    yq -e '.platform == "macos" and .packages.jq != null' "$run_seeded" >/dev/null ||
      fail "refreshing package_managers cost a hand-authored fact or an observed surface"
    run_seed_before=$(cat "$run_seeded")
    ROUNDHOUSE_SELFTEST=1 ROUNDHOUSE_CONFIG="$run_root/seed-config-npm.json" \
      ROUNDHOUSE_SEED_SNAPSHOT="$run_root/snapshot.jsonl" \
      fleet_seed_command >"$run_root/seed-refresh.out" 2>&1 ||
      fail "re-seeding an unchanged package_managers failed"
    ! grep -Fq 'package_managers for' "$run_root/seed-refresh.out" ||
      fail "re-seeding an unchanged package_managers claimed a refresh"
    [ "$(cat "$run_seeded")" = "$run_seed_before" ] ||
      fail "re-seeding an unchanged package_managers rewrote the host file"
    [ "$(cat "$run_store/hosts/other-host.yaml")" = "$run_other_before" ] ||
      fail "refreshing package_managers touched another host's file"
    rm -f "$run_store/hosts/other-host.yaml"
    for run_nopm in 'del(.machines[$h].package_managers)' \
      '.machines[$h].package_managers = null'; do
      jq -c --arg h "$run_seed_host" "$run_nopm" \
        "$run_root/seed-config.json" >"$run_root/seed-config-nopm.json"
      ROUNDHOUSE_SELFTEST=1 ROUNDHOUSE_CONFIG="$run_root/seed-config-nopm.json" \
        ROUNDHOUSE_SEED_SNAPSHOT="$run_root/snapshot.jsonl" \
        fleet_seed_command >/dev/null 2>&1 ||
        fail "re-seeding failed with a config that states no package_managers ($run_nopm)"
      [ "$(yq -r '(.package_managers // []) | join(",")' "$run_seeded")" = linuxbrew,apt,npm ] ||
        fail "a config with no package_managers erased the host's stored list ($run_nopm)"
    done
    # A later split file that states the list still wins the fold: the seed
    # must say the refresh is shadowed, never claim it took — even when the
    # list changed ([linuxbrew,apt,npm] -> [apt]).
    mkdir -p "$run_store/hosts/$run_seed_host"
    printf 'package_managers: [homebrew]\n' >"$run_store/hosts/$run_seed_host/zz-split.yaml"
    ROUNDHOUSE_SELFTEST=1 ROUNDHOUSE_CONFIG="$run_root/seed-config.json" \
      ROUNDHOUSE_SEED_SNAPSHOT="$run_root/snapshot.jsonl" \
      fleet_seed_command >"$run_root/seed-refresh.out" 2>&1 ||
      fail "re-seeding failed with a split host file stating package_managers"
    grep -Fq 'does not reach the fold' "$run_root/seed-refresh.out" &&
      ! grep -Fq 'refreshed from config.json' "$run_root/seed-refresh.out" ||
      fail "a refresh shadowed by a split host file was not reported as shadowed"
    rm -rf "$run_store/hosts/$run_seed_host"
    # An EMPTY groups list is a fact, not an absence. The `machine-truth` doctor
    # row compares `.groups // null` on both sides and jq's `//` passes `[]`
    # through, so omitting the field reads as `null` against the config's `[]`
    # and the row fires forever on a correctly configured ungrouped machine.
    cat >"$run_root/seed-nogroups.json" <<JSONC
{"version":1,"machines":{"$run_seed_host":{"platform":"linux","transport":"local",
  "groups":[],"package_managers":[]}}}
JSONC
    rm -f "$run_seeded"
    ROUNDHOUSE_SELFTEST=1 ROUNDHOUSE_CONFIG="$run_root/seed-nogroups.json" \
      ROUNDHOUSE_SEED_SNAPSHOT="$run_root/snapshot.jsonl" \
      fleet_seed_command >/dev/null 2>&1 ||
      fail "fleet-seed refused a machine with no groups to seed"
    # `yq -e '.groups == []'` is NOT usable here: this yq compares sequences by
    # identity, so it reports false for two equal empty lists. Assert the tag
    # and the length, which is what the claim actually is.
    [ "$(yq -r '.groups | tag' "$run_seeded")" = '!!seq' ] &&
      [ "$(yq -r '.groups | length' "$run_seeded")" -eq 0 ] ||
      fail "an empty groups list was dropped instead of seeded; machine-truth would fire forever"
    yq -e '.packages.jq != null' "$run_seeded" >/dev/null ||
      fail "seeding the empty groups list cost the observed surfaces"
    # …and a config that states NO opinion has none invented for it. (The
    # machine stays listed with `transport: local`, because that entry is also
    # how fleet_host_name resolves this machine's own name — drop it and the
    # seed writes a different host file and the assertion below reads a file
    # nothing wrote.)
    cat >"$run_root/seed-silent.json" <<JSONC
{"version":1,"machines":{"$run_seed_host":{"transport":"local"}}}
JSONC
    rm -f "$run_seeded"
    ROUNDHOUSE_SELFTEST=1 ROUNDHOUSE_CONFIG="$run_root/seed-silent.json" \
      ROUNDHOUSE_SEED_SNAPSHOT="$run_root/snapshot.jsonl" \
      fleet_seed_command >/dev/null 2>&1 ||
      fail "fleet-seed refused a machine whose config states no facts"
    [ -f "$run_seeded" ] ||
      fail "the seed wrote a different host file than the fixture expects"
    yq -e '.platform == null and .groups == null and .package_managers == null and
      .packages.jq != null' \
      "$run_seeded" >/dev/null ||
      fail "an unlisted machine had facts invented for it"
    # An ABSENT field and an empty list are different answers, and the doctor
    # row reads them differently — so the two cases above must not collapse.
    [ "$(yq -r '.groups | tag' "$run_seeded")" = '!!null' ] ||
      fail "an unlisted machine seeded a groups value rather than leaving it absent"

    # --- §6.1(b) the push-nudge: outbound only, bounded, and deletable ---
    run_switch='{"policy":{"push_nudge":false}}'
    run_switch_digest=$(fleet_item_digest "$run_switch" policy.push_nudge) ||
      fail "a false switch disappeared from single-item review"
    [ "$(fleet_fold_item_values "$run_switch" | fleet_value_digests)" = \
      "policy.push_nudge $run_switch_digest" ] || fail "batch review lost a false switch"
    mkdir -p "$run_root/bin"
    cat >"$run_root/bin/ssh" <<'STUB'
#!/bin/sh
# Records the nudge and refuses for one named peer, standing in for a host
# that is asleep, travelling, or on a network with no route.
printf '%s\n' "$*" >>"${ROUNDHOUSE_NUDGE_LOG:?}"
case $* in
  *rh-wren*) exit 255 ;;
esac
exit 0
STUB
    chmod +x "$run_root/bin/ssh"
    ROUNDHOUSE_NUDGE_LOG="$run_root/nudge.log"
    export ROUNDHOUSE_NUDGE_LOG
    : >"$ROUNDHOUSE_NUDGE_LOG"
    (
      # Observe peer calls after an otherwise successful publication and
      # after held keys have been removed from the policy fold.
      run_tmp=$run_root/published
      mkdir -p "$run_tmp" "$(fleet_run_state_dir)"
      run_host=vireo run_self_canary=false run_applied_any=false run_wait=0
      run_ledger=unused run_state=clean run_fetched=true run_broken=
      run_mode=fast run_reference=head run_op=op run_operated=false
      run_pre_origin=parent run_layers=$run_root/layers
      fleet_alert_sweep() { :; }
      fleet_heartbeat_local() { :; }
      fleet_liveness_alerts() { :; }
      fleet_heartbeat_publish() { :; }
      fleet_run_publish() { :; }
      fleet_vcs_heads_local() { printf 'head\n'; }
      fleet_vcs_desired_digest() { printf 'digest\n'; }
      fleet_vcs_desired_changed() { return 0; }
      fleet_run_nudge_peer() { printf '%s\n' "$1" >>"$ROUNDHOUSE_NUDGE_LOG"; }
      printf 'policy.push_nudge\n' >"$run_tmp/policy-holds"
      run_fold='{}' fleet_run_finish >/dev/null
      : >"$run_tmp/policy-holds"
      run_fold='{"policy":{"push_nudge":false}}' fleet_run_finish >/dev/null
      run_fold='{"policy":{"push_nudge":"unknown"}}' fleet_run_finish >/dev/null
      [ ! -s "$ROUNDHOUSE_NUDGE_LOG" ] || fail "held or invalid nudge policy contacted a peer"
      run_fold='{}' fleet_run_finish >/dev/null
      grep -qx wren "$ROUNDHOUSE_NUDGE_LOG" || fail "an omitted nudge switch lost its enabled default"
    ) || fail "nudge policy after publication"
    : >"$ROUNDHOUSE_NUDGE_LOG"
    (
      PATH="$run_root/bin:$PATH"
      export PATH
      fleet_run_nudge "$run_store" vireo "$run_root/layers" 1500
    )
    grep -q 'rh-wren' "$ROUNDHOUSE_NUDGE_LOG" ||
      fail "the nudge never reached the peer"
    ! grep -q 'rh-vireo' "$ROUNDHOUSE_NUDGE_LOG" ||
      fail "the pushing host nudged itself"
    # §6.1: the nudge is the peer's trigger, never its pass — a pass inside
    # this ten-second channel is what the watchdog used to kill mid-apply.
    grep -q 'fleet-trigger --fast' "$ROUNDHOUSE_NUDGE_LOG" ||
      fail "the nudge carried something other than \"go look\""
    ! grep -q 'fleet-run' "$ROUNDHOUSE_NUDGE_LOG" ||
      fail "the nudge still runs the peer's pass inside the SSH channel"
    grep -Fqx wren "$(fleet_run_state_dir)/nudge-unreachable" ||
      fail "an unreachable peer was not remembered for the interval"
    # Remembered for ONE interval only, so a peer that comes back is retried.
    : >"$ROUNDHOUSE_NUDGE_LOG"
    (
      PATH="$run_root/bin:$PATH"
      export PATH
      fleet_run_nudge "$run_store" vireo "$run_root/layers" 1500
    )
    ! grep -q 'rh-wren' "$ROUNDHOUSE_NUDGE_LOG" ||
      fail "an unreachable peer was retried inside the same interval"
    : >"$ROUNDHOUSE_NUDGE_LOG"
    (
      PATH="$run_root/bin:$PATH"
      export PATH
      # A zero interval expires the memo immediately, which is the same code
      # path a real interval takes twenty minutes to reach.
      fleet_run_nudge "$run_store" vireo "$run_root/layers" 0
    )
    grep -q 'rh-wren' "$ROUNDHOUSE_NUDGE_LOG" ||
      fail "a peer that came back was never retried"
  )
fi

# --- §7.6/§10.2 the supervised verbs, and the dispatch surface that reaches
# them. Phase 10 landed the mechanics with no way to call them; a verb the CLI
# cannot dispatch is a verb that does not exist, so the table is asserted here
# beside the behaviour.
printf 'verbs: the supervised item-level surface\n'
(
  set -eu
  for verb_name in fleet-review fleet-apply fleet-accept fleet-hold \
    fleet-pending fleet-journal fleet-finding fleet-lock fleet-unlock \
    fleet-set-remote fleet-compact-alerts fleet-disown fleet-prune-seeded \
    fleet-age-evidence fleet-compact-journal; do
    grep -Fq "  roundhouse $verb_name" "$cli" ||
      fail "$verb_name is missing from the usage heredoc"
    grep -Eq "^  $verb_name\)" "$cli" ||
      fail "$verb_name has no dispatch arm"
  done
  # Arity is checked in dispatch, BEFORE the command function runs, so a
  # malformed invocation can never reach a store at all.
  for verb_bad in 'fleet-review one two' 'fleet-apply' 'fleet-apply a b' \
    'fleet-accept' 'fleet-hold only' 'fleet-pending extra' 'fleet-lock extra' \
    'fleet-set-remote' 'fleet-finding one' 'fleet-compact-alerts extra' \
    'fleet-disown' 'fleet-disown --dry-run' 'fleet-disown --bogus x' \
    'fleet-prune-seeded --bogus' 'fleet-prune-seeded --apply extra' \
    'fleet-unlock --force extra' 'fleet-age-evidence --dry-run extra' \
    'fleet-compact-journal --apply extra'; do
    verb_status=0
    # shellcheck disable=SC2086 # the malformed argv under test
    "$cli" $verb_bad >/dev/null 2>&1 || verb_status=$?
    [ "$verb_status" -eq 64 ] ||
      fail "\`roundhouse $verb_bad\` exited $verb_status, not 64"
  done
)

if [ -n "$fleet_fixture_yq" ]; then
  printf 'verbs: review, apply, accept, hold, pending, lock, finding\n'
  (
    set -eu
    PATH=$fleet_fixture_path
    export PATH
    # shellcheck source=/dev/null
    ROUNDHOUSE_LIB_ONLY=1 . "$cli"

    verb_root="$tmp/verbs"
    verb_store="$verb_root/store"
    mkdir -p "$verb_store/hosts" "$verb_store/proposals"
    ROUNDHOUSE_FLEET_STORE=$verb_store
    HOME="$verb_root/home"
    export ROUNDHOUSE_FLEET_STORE HOME
    mkdir -p "$HOME"
    fleet_record_write "$(fleet_identity_path)" '{"name":"vireo"}'
    [ "$(fleet_host_name)" = vireo ] ||
      fail "the fixture host did not resolve through identity.yaml"

    printf '%s\n' 'policy:' '  canary_group: canary' >"$verb_store/fleet.yaml"
    printf '%s\n' 'platform: macos' 'plugins:' '  railyard: enabled' \
      >"$verb_store/hosts/vireo.yaml"
    verb_digest=$(fleet_item_digest "$(fleet_fold "$verb_store" vireo)" \
      plugins.railyard)
    [ -n "$verb_digest" ] || fail "the fixture item resolved to no digest"

    # --- fleet-review: both verdicts through the one writer ---
    fleet_review_command plugins.railyard hold 'the marketplace is down' >/dev/null
    fleet_run_verdict_held plugins.railyard "$verb_digest" ||
      fail "a hold verdict did not bind to the digest under review"
    [ "$(fleet_run_verdict_digest plugins.railyard)" = '' ] ||
      fail "a hold verdict read as a pass"
    # The hold is keyed on the VALUE. A later edit is a value nobody has
    # reviewed, and it must not inherit the refusal.
    ! fleet_run_verdict_held plugins.railyard deadbeef ||
      fail "a hold bound to one digest also held a different one"
    verb_status=0
    fleet_review_command plugins.railyard maybe reason >/dev/null 2>&1 ||
      verb_status=$?
    [ "$verb_status" -eq 64 ] || fail "a third verdict word was accepted"
    verb_status=0
    fleet_review_command plugins.railyard pass '' >/dev/null 2>&1 || verb_status=$?
    [ "$verb_status" -eq 64 ] || fail "a reasonless verdict was accepted"

    # --- fleet-apply: the verdict gate is the point ---
    verb_status=0
    fleet_apply_command plugins.railyard >/dev/null 2>&1 || verb_status=$?
    [ "$verb_status" -eq 65 ] ||
      fail "fleet-apply ran with no passing review (exit $verb_status)"
    fleet_review_command plugins.railyard pass 'reviewed by hand' >/dev/null
    [ "$(fleet_run_verdict_digest plugins.railyard)" = "$verb_digest" ] ||
      fail "the pass verdict did not bind the current digest"
    # A verdict that no longer names the current value fails exactly like an
    # absent one: a stale pass is not a pass.
    fleet_run_verdict_write plugins.railyard stale00000 'yesterday' human pass
    verb_status=0
    fleet_apply_command plugins.railyard >/dev/null 2>&1 || verb_status=$?
    [ "$verb_status" -eq 65 ] || fail "a stale pass verdict authorised an apply"
    fleet_review_command plugins.railyard pass 'reviewed by hand' >/dev/null

    # --- fleet-apply converges a SCALAR tombstone through the same path the
    # run uses (fleet_run_tombstone_converge): the fold knocks `absent` out,
    # so review and apply resolve it through fleet_run_desired.
    printf '%s\n' 'plugins:' '  retired-by-hand: absent' >"$verb_store/fleet.yaml.tomb"
    cat "$verb_store/fleet.yaml" "$verb_store/fleet.yaml.tomb" >"$verb_store/fleet.yaml.new"
    mv "$verb_store/fleet.yaml.new" "$verb_store/fleet.yaml"
    rm -f "$verb_store/fleet.yaml.tomb"
    fleet_review_command plugins.retired-by-hand pass 'retire it' >/dev/null ||
      fail "a scalar tombstone could not be reviewed"
    verb_out=$(CLAUDE_CONFIG_DIR="$HOME/.claude" fleet_apply_command plugins.retired-by-hand) ||
      fail "fleet-apply refused a reviewed scalar tombstone: $verb_out"
    case $verb_out in
      *'satisfied plugins.retired-by-hand'*'converged to absent'*) ;;
      *) fail "fleet-apply did not converge the tombstone through the shared path: $verb_out" ;;
    esac
    [ -n "$(cat "$(fleet_run_tombstone_memo_path plugins.retired-by-hand)" 2>/dev/null)" ] ||
      fail "fleet-apply's tombstone left no converged-digest memo"
    fleet_journal_entries "$verb_store" vireo |
      jq -e -s 'any(.[]; .item == "plugins.retired-by-hand" and .outcome == "satisfied")' >/dev/null ||
      fail "fleet-apply's tombstone journaled no satisfied record"

    # --- fleet-accept: a promotion moves WHERE a value lives, never what it is
    fleet_record_write "$verb_store/proposals/promote-skills-tdd.yaml" \
      '{"proposes":"move","item":"skills.tdd","value":"enabled",
        "from":["vireo","wren"],"to":"fleet.yaml","by":"vireo",
        "evidence":"identical in every enrolled host file","at":"2026-08-07T00:00:00Z"}'
    fleet_record_write "$verb_store/hosts/vireo.yaml" \
      "$(fleet_record_read "$verb_store/hosts/vireo.yaml" '{}' |
        jq -c '.skills.tdd = "enabled"')"
    verb_before=$(fleet_item_digest "$(fleet_fold "$verb_store" vireo)" skills.tdd)
    verb_refuse_promotion() {
      verb_status=0
      fleet_accept_command promote-skills-tdd >/dev/null 2>&1 || verb_status=$?
      [ "$verb_status" -eq "$1" ] &&
        [ -f "$verb_store/proposals/promote-skills-tdd.yaml" ] &&
        ! grep -q 'tdd:' "$verb_store/fleet.yaml" &&
        grep -q 'tdd: enabled' "$verb_store/hosts/vireo.yaml" ||
        fail "fleet-accept did not refuse $2 before writing (exit $verb_status)"
    }
    fleet_record_write "$verb_store/hosts/wren.yaml" '{"skills":{"tdd":"disabled"}}'
    verb_refuse_promotion 65 'a stale value on the last host'
    grep -q 'tdd: disabled' "$verb_store/hosts/wren.yaml" ||
      fail "a stale promotion erased a host edit"
    fleet_record_write "$verb_store/hosts/wren.yaml" '{"platform":"linux"}'
    verb_refuse_promotion 65 'a missing item on a listed host'
    fleet_record_write "$verb_store/hosts/wren/skills.yaml" '{"skills":{"tdd":"enabled"}}'
    fleet_record_write "$verb_store/hosts/finch/packages.yaml" '{"packages":{"jq":"enabled"}}'
    verb_refuse_promotion 65 'a newly enrolled host missing from the proposal'
    rm "$verb_store/hosts/finch/packages.yaml"
    rmdir "$verb_store/hosts/finch"
    fleet_record_write "$verb_store/hosts/wren.yaml" '{"platform":"linux","groups":["dev"]}'
    for verb_layer in groups/dev os/linux fleet/extra; do
      fleet_record_write "$verb_store/$verb_layer.yaml" '{"skills":{"tdd":"absent"}}'
      verb_refuse_promotion 65 "an intervening $verb_layer value"
      rm "$verb_store/$verb_layer.yaml"
    done
    printf 'skills: [broken\n' >"$verb_store/groups/dev.yaml"
    verb_refuse_promotion 65 'an unreadable group layer'
    rm "$verb_store/groups/dev.yaml"
    fleet_lock_command >/dev/null
    verb_refuse_promotion 75 'a held run lock'
    fleet_unlock_command >/dev/null
    fleet_accept_command promote-skills-tdd >/dev/null
    [ ! -f "$verb_store/proposals/promote-skills-tdd.yaml" ] ||
      fail "an accepted proposal was left to be re-offered"
    [ "$(fleet_record_read "$verb_store/fleet.yaml" '{}' |
      jq -r '.skills.tdd')" = enabled ] ||
      fail "the accepted value never reached the target layer"
    [ "$(fleet_record_read "$verb_store/hosts/vireo.yaml" '{}' |
      jq -r '.skills.tdd // "gone"')" = gone ] ||
      fail "the value was left behind in the host file it was promoted out of"
    ! grep -q 'tdd:' "$verb_store/hosts/wren/skills.yaml" ||
      fail "the value was left behind on the split host"
    [ "$(fleet_item_digest "$(fleet_fold "$verb_store" vireo)" skills.tdd)" = \
      "$verb_before" ] ||
      fail "promotion changed the item's digest, so every host would re-review it"
    # Store content reaching a file path: a proposal cannot name a records
    # directory, or anything outside the layer set, and have this verb write it.
    fleet_record_write "$verb_store/proposals/escape.yaml" \
      '{"proposes":"move","item":"skills.x","value":"enabled","from":[],
        "to":"../../../.ssh/authorized_keys","by":"vireo","evidence":"x",
        "at":"2026-08-07T00:00:00Z"}'
    verb_status=0
    fleet_accept_command escape >/dev/null 2>&1 || verb_status=$?
    [ "$verb_status" -eq 65 ] ||
      fail "a proposal naming a non-layer path was accepted (exit $verb_status)"
    [ ! -e "$verb_root/.ssh/authorized_keys" ] ||
      fail "accepting a proposal wrote outside the store"

    # --- fleet-hold and fleet-pending: the fleet-visible half ---
    fleet_hold_command plugins.railyard 'held pending a marketplace fix' >/dev/null
    fleet_pending_command >"$verb_root/pending"
    grep -q 'plugins.railyard' "$verb_root/pending" ||
      fail "the held item never surfaced in fleet-pending"
    [ "$(jq -rs 'length' <"$verb_root/pending")" -ge 1 ] ||
      fail "fleet-pending did not emit JSON lines"
    # §10.4's floor applies to a hold reason like every other replicated field.
    verb_status=0
    fleet_hold_command plugins.railyard \
      'token ghp_0123456789abcdefghij0123456789abcdef' >/dev/null 2>&1 ||
      verb_status=$?
    [ "$verb_status" -eq 65 ] || fail "a hold reason carrying a secret was written"

    # --- fleet-finding: the only mining output that replicates ---
    fleet_finding_command review-noise 'three sessions hit the same stale pin' \
      >/dev/null
    [ "$(find "$verb_store/findings" -name '*-review-noise.yaml' | grep -c .)" -eq 1 ] ||
      fail "the finding did not land under findings/<host>/"
    verb_status=0
    fleet_finding_command leak 'summary' \
      'sk-0123456789abcdefghij0123456789' >/dev/null 2>&1 || verb_status=$?
    [ "$verb_status" -eq 65 ] || fail "a finding quote carrying a secret was written"

    # --- the run-lock: one runner per host, and a second one STOPS ---
    fleet_lock_command >/dev/null
    verb_status=0
    fleet_lock_command >/dev/null 2>&1 || verb_status=$?
    [ "$verb_status" -eq 75 ] ||
      fail "a second run-lock did not exit 75 (exit $verb_status)"
    fleet_unlock_command >/dev/null
    fleet_lock_command >/dev/null ||
      fail "the lock could not be retaken after fleet-unlock"
    fleet_unlock_command >/dev/null
  )
fi
