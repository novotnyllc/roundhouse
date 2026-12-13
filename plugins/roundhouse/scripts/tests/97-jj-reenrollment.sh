# roundhouse self-check — re-enrollment over a live-shaped SSH lane.
#
# Sourced by scripts/test-roundhouse in a fixed order; not standalone.
# shellcheck shell=bash

if [ "$real_jj_ok" != true ]; then
  printf 'NOTICE: real-jj re-enrollment fixture skipped\n'
else
  printf 'real-jj: retire, re-add, bootstrap, verify, and run\n'
  (
    set -eu
    # The fixture calls the same library predicates as the live CLI path.
    # Source the command in library-only mode before inspecting the hub store.
    ROUNDHOUSE_LIB_ONLY=1 . "$cli"
    fail() {
      printf 'FAIL: real-jj: %s\n' "$*" >&2
      exit 1
    }

    reenroll_root="$tmp/reenrollment"
    hub_home="$reenroll_root/hub"
    node_home="$reenroll_root/mac-studio"
    hub_store="$hub_home/.config/roundhouse/store"
    hub_remote="$reenroll_root/hub.git"
    node_store="$node_home/.config/roundhouse-custom/store"
    node_identity="$node_home/.config/roundhouse-custom/identity.yaml"
    mkdir -p "$hub_home/.config/roundhouse" "$hub_home/.ssh" \
      "$node_home/.config/roundhouse" "$node_home/.ssh"
    # A login profile may enable failglob. The remote CLI resolver must still
    # skip the absent Claude cache and select the valid Codex cache.
    printf '%s\n' 'shopt -s failglob' >"$node_home/.bash_profile"

    # The fake SSH transport executes the exact remote shell produced by
    # ssh_run, but keeps the two host-local roots disjoint. It also gives the
    # second probe the observed live failure: no answer over the SSH lane.
    cat >"$tmp/bin/ssh" <<'SH'
#!/usr/bin/env bash
set -eu
reenroll_remote_command=
reenroll_destination=
for reenroll_arg; do
  reenroll_destination=$reenroll_remote_command
  reenroll_remote_command=$reenroll_arg
done
printf '%s\n' "$reenroll_destination" >>"$ROUNDHOUSE_REENROLL_LOG"
[ -z "${ROUNDHOUSE_REENROLL_EXPECT_DEST:-}" ] ||
  [ "$reenroll_destination" = "$ROUNDHOUSE_REENROLL_EXPECT_DEST" ] || exit 1
export HOME="$ROUNDHOUSE_REENROLL_NODE_HOME"
export XDG_CONFIG_HOME="$HOME/.config"
export ROUNDHOUSE_CONFIG="$HOME/.config/roundhouse/config.json"
export ROUNDHOUSE_FLEET_STORE="$HOME/.config/roundhouse-custom/store"
export ROUNDHOUSE_FLEET_SIGNING_KEY="$HOME/.ssh/roundhouse_node_ed25519"
export ROUNDHOUSE_TRUST_ROOT="$HOME/.config/roundhouse"
export PATH="$ROUNDHOUSE_REENROLL_NODE_BIN:$PATH"
export SHELL=/bin/bash
case "$reenroll_remote_command" in
  *fleet-verify-remote*)
    export ROUNDHOUSE_FLEET_VISIBILITY_PROBE='exit 1'
    ;;
  *)
    export ROUNDHOUSE_FLEET_VISIBILITY_PROBE='printf Authentication >&2; exit 1'
    ;;
esac
exec /bin/bash -c "$reenroll_remote_command"
SH
    chmod 755 "$tmp/bin/ssh"

    # The remote prologue must resolve this cache copy, not a command on the
    # sponsor's PATH. The wrapper is only transport plumbing; the bytes are the
    # candidate CLI under test.
    node_bin="$node_home/.codex/plugins/cache/test/roundhouse/0.7.5/scripts"
    mkdir -p "$node_bin"
    cat >"$node_bin/roundhouse" <<'SH'
#!/usr/bin/env bash
if [ "$1" = fleet-enroll ] && [ -n "${ROUNDHOUSE_REENROLL_FAIL_ENROLL:-}" ]; then
  : >"$ROUNDHOUSE_REENROLL_FAIL_ENROLL"
  exit 65
fi
exec "$ROUNDHOUSE_REENROLL_CLI" "$@"
SH
    chmod 755 "$node_bin/roundhouse"

    PATH="$tmp/bin:$(dirname "$real_jj"):$(dirname "$real_yq"):$PATH"
    export PATH
    export HOME="$hub_home"
    export XDG_CONFIG_HOME="$hub_home/.config"
    export ROUNDHOUSE_CONFIG="$reenroll_root/config.json"
    export ROUNDHOUSE_FLEET_STORE="$hub_store"
    export ROUNDHOUSE_FLEET_SIGNING_KEY="$hub_home/.ssh/roundhouse_node_ed25519"
    export ROUNDHOUSE_TRUST_ROOT="$hub_home/.config/roundhouse"
    export ROUNDHOUSE_SELFTEST=1
    export ROUNDHOUSE_REENROLL_CLI="$cli"
    export ROUNDHOUSE_REENROLL_NODE_HOME="$node_home"
    export ROUNDHOUSE_REENROLL_LOG="$reenroll_root/ssh.log"
    export ROUNDHOUSE_REENROLL_EXPECT_DEST=station-ssh
    export ROUNDHOUSE_REENROLL_NODE_BIN="$(dirname "$real_jj"):$tmp/bin:/usr/bin:/bin"

    cat >"$ROUNDHOUSE_CONFIG" <<'JSON'
{"version":1,"machines":{"hub":{"platform":"macos","transport":"local","groups":["durable"],"package_managers":["homebrew"]},"mac-studio":{"ssh_alias":"station-ssh","platform":"macos","transport":"ssh","groups":["durable"]}}}
JSON
    printf 'name: hub\ndomain: fleet.example.invalid\n' \
      >"$hub_home/.config/roundhouse/identity.yaml"
    (
      export ROUNDHOUSE_TRUSTD="${cli%/*}/roundhouse-trustd"
      printf 'platform: windows\n' >>"$(fleet_identity_path)"
      fleet_run_env
      [ "$(fleet_trust_root)" = "$ROUNDHOUSE_TRUST_ROOT" ] &&
        [ "$(fleet_trust_privileged)" = "$ROUNDHOUSE_TRUSTD" ] ||
        fail "identity platform changed the ordinary trust root or disabled trustd"
    )
    printf 'name: hub\ndomain: fleet.example.invalid\n' \
      >"$hub_home/.config/roundhouse/identity.yaml"

    # Hub genesis and a published checkpoint-shaped baseline.
    "$cli" fleet-init >/dev/null
    "$cli" fleet-enroll >/dev/null
    reenroll_genesis=$(fleet_store_id "$hub_store")
    [ -n "$reenroll_genesis" ] || fail "hub genesis was not created"
    "$real_git" init -q --bare -b main "$hub_remote"
    jj -R "$hub_store" git remote add origin "$hub_remote"
    "$REAL_GIT" -C "$hub_store" push -q origin main
    jj -R "$hub_store" bookmark track main@origin >/dev/null
    reenroll_remote_url=$(fleet_remote_url "$hub_store")
    mkdir -p "$hub_home/.config/roundhouse/store.local"
    cat >"$hub_home/.config/roundhouse/store.local/posture.yaml" <<YAML
remote_visibility_verified: true
remote_visibility_reason: auth-required
remote_visibility_url: $reenroll_remote_url
YAML
    export ROUNDHOUSE_FLEET_VISIBILITY_PROBE='printf Authentication >&2; exit 1'
    # Model the durable hub itself as an enrolled host before checkpointing;
    # lineage and alert paths are host-owned, so the sponsor must be present in
    # the host membership set when the re-enrolled peer verifies the history.
    fleet_enroll_seed_host_facts "$hub_store" hub
    # The sponsor seeds the roster anchor only; the manager list is the host's
    # own fleet-seed's to write, from its own config.json.
    yq -e '.platform == "macos" and .package_managers == null' \
      "$hub_store/hosts/hub.yaml" >/dev/null ||
      fail "the sponsor-side seed wrote package_managers, which only the host's own seed owns"
    reenroll_hub_seed=$(fleet_enroll_commit "$hub_store" hub 'seed hub host facts')
    fleet_vcs_publish "$hub_store" "$reenroll_hub_seed"
    jj -R "$hub_store" new "$reenroll_hub_seed" >/dev/null
    "$cli" fleet-checkpoint >/dev/null
    reenroll_checkpoint_tag=$(git -C "$hub_store" tag --list 'rh-checkpoint-*' | head -1)
    [ -n "$reenroll_checkpoint_tag" ] || fail "hub checkpoint tag was not created"
    reenroll_archive_ref=$(fleet_trust_archive_ref "$(date -u +%Y%m%d)")
    "$REAL_GIT" ls-remote --exit-code "$hub_remote" "refs/tags/$reenroll_checkpoint_tag" >/dev/null ||
      fail "hub checkpoint tag was not published"
    "$REAL_GIT" ls-remote --exit-code "$hub_remote" "$reenroll_archive_ref" >/dev/null ||
      fail "hub checkpoint archive ref was not published"
    cat >"$node_home/.config/roundhouse/config.json" <<'JSON'
{"version":1,"machines":{"mac-studio":{"platform":"macos","transport":"local","groups":["durable"]}}}
JSON
    mkdir -p "$(dirname "$node_identity")"

    # A fresh identity file is sponsor-written, so only the native machine
    # identity can catch a stale SSH alias before even the key is minted.
    cp "$hub_store/trust/signers.yaml" "$reenroll_root/before-add"
    for mismatch in missing hostname user; do
      jq --arg hostname "$(hostname)" --arg user "$(id -un)" --arg mismatch "$mismatch" '
        .machines["mac-studio"] |=
          (if $mismatch == "missing" then . else
            .expected_hostname = (if $mismatch == "hostname" then "other-host" else $hostname end) |
            .expected_user = (if $mismatch == "user" then "other-user" else $user end)
          end)' "$ROUNDHOUSE_CONFIG" >"$reenroll_root/mismatch.json"
      if ROUNDHOUSE_CONFIG="$reenroll_root/mismatch.json" "$cli" fleet-add mac-studio >/dev/null 2>&1; then
        fail "fresh enrollment accepted $mismatch identity"
      fi
      [ ! -e "$node_home/.ssh/roundhouse_node_ed25519" ] && [ ! -e "$node_identity" ] &&
        [ ! -e "$node_store" ] && [ ! -e "$hub_store/hosts/mac-studio.yaml" ] &&
        cmp -s "$hub_store/trust/signers.yaml" "$reenroll_root/before-add" ||
        fail "fresh enrollment wrote before refusing $mismatch identity"
    done
    jq --arg hostname "$(hostname)" --arg user "$(id -un)" '
      .machines["mac-studio"] += {expected_hostname:$hostname,expected_user:$user}
    ' "$ROUNDHOUSE_CONFIG" >"$reenroll_root/verified.json"
    export ROUNDHOUSE_CONFIG="$reenroll_root/verified.json"

    # A join can nominate only the configured endpoint, under its own name
    # and principal. Even there, the request cannot mint or substitute a key.
    (
      join_home=$reenroll_root/joiner
      cp -R "$node_home" "$join_home"
      export ROUNDHOUSE_REENROLL_NODE_HOME="$join_home"
      export ROUNDHOUSE_REENROLL_EXPECT_DEST=joiner-ssh
      jq '.machines.joiner = (.machines["mac-studio"] | .ssh_alias = "joiner-ssh")' \
        "$ROUNDHOUSE_CONFIG" >"$reenroll_root/join-config.json"
      export ROUNDHOUSE_CONFIG="$reenroll_root/join-config.json"
      printf '%s\n' '{"version":1,"machines":{"joiner":{"platform":"macos","transport":"local"}}}' \
        >"$join_home/.config/roundhouse/config.json"
      join_key="$join_home/.ssh/roundhouse_node_ed25519"
      join_identity="$join_home/.config/roundhouse-custom/identity.yaml"
      join_path="$hub_store/joins/joiner.yaml"
      mkdir -p "$hub_store/joins"
      join_request='{"host":"joiner","principal":"joiner@fleet.example.invalid","address":"joiner-ssh","key":"ssh-ed25519 AAAAfake"}'
      : >"$ROUNDHOUSE_REENROLL_LOG"
      for field in host principal address; do
        jq --arg field "$field" '.[$field] = "other"' <<<"$join_request" >"$join_path"
        fleet_enroll_process_joins "$hub_store" hub
        [ ! -s "$ROUNDHOUSE_REENROLL_LOG" ] || fail "join with mismatched $field reached SSH"
      done
      jq --arg key "$(fleet_signer_entry "$ROUNDHOUSE_FLEET_SIGNING_KEY.pub")" \
        '.key = $key' <<<"$join_request" >"$join_path"
      fleet_enroll_process_joins "$hub_store" hub
      [ ! -s "$ROUNDHOUSE_REENROLL_LOG" ] || fail "join reusing an active key reached SSH"
      printf '%s\n' "$join_request" >"$join_path"
      fleet_enroll_process_joins "$hub_store" hub
      [ ! -f "$join_key" ] || fail "an unverified join minted a node key"
      fleet_enroll_keygen "$join_key"
      fleet_enroll_process_joins "$hub_store" hub
      [ ! -e "$join_identity" ] && [ -f "$join_path" ] &&
        cmp -s "$hub_store/trust/signers.yaml" "$reenroll_root/before-add" ||
        fail "join with mismatched key reached bootstrap or enrollment"
      join_public=$(fleet_signer_entry "$join_key.pub")
      jq --arg key "$join_public" '.key = $key' <<<"$join_request" >"$join_path"

      # A proof belongs to one outstanding request and one node key. Replace
      # each in turn after signing, before the next connection can bootstrap.
      for changed in request key; do
        (
          ssh() {
            "$tmp/bin/ssh" "$@" || return $?
            case "${!#}" in
              *'-Y sign -n roundhouse-enroll'*)
                if [ "$changed" = request ]; then
                  printf '%s\n' "$join_request" >"$join_path"
                else
                  cp "$ROUNDHOUSE_FLEET_SIGNING_KEY.pub" "$join_key.pub"
                fi
                : >"$reenroll_root/swapped-$changed"
                ;;
            esac
          }
          fleet_enroll_process_joins "$hub_store" hub
        )
        [ -f "$reenroll_root/swapped-$changed" ] && [ -f "$join_path" ] &&
          [ ! -e "$join_identity" ] &&
          cmp -s "$hub_store/trust/signers.yaml" "$reenroll_root/before-add" ||
          fail "join with replaced $changed reached bootstrap or enrollment"
        printf '%s\n' "$join_public" >"$join_key.pub"
        jq --arg key "$join_public" '.key = $key' <<<"$join_request" >"$join_path"
      done
      # A full pass continues after an unverified hint. Fail once during
      # preparation and once after installation, then publish as it would.
      printf 'groups: [durable]\n# local edit\n' >"$hub_store/hosts/joiner.yaml"
      cp "$hub_store/hosts/joiner.yaml" "$reenroll_root/before-facts"
      cp "$join_path" "$reenroll_root/before-join"
      for failure in facts commit; do
        (
          case $failure in
            facts) fleet_enroll_seed_host_facts() { : >"$reenroll_root/failed-facts"; return 1; } ;;
            commit) fleet_enroll_commit() { : >"$reenroll_root/failed-commit"; return 65; } ;;
          esac
          fleet_enroll_process_joins "$hub_store" hub
        )
        [ -f "$reenroll_root/failed-$failure" ] &&
          cmp -s "$join_path" "$reenroll_root/before-join" &&
          cmp -s "$hub_store/hosts/joiner.yaml" "$reenroll_root/before-facts" &&
          cmp -s "$hub_store/trust/signers.yaml" "$reenroll_root/before-add" ||
          fail "a failed $failure step left partial enrollment or lost working-copy edits"
      done
      fleet_run_publish "$hub_store" hub scheduled/agent 'join failure' -
      "$REAL_GIT" -C "$hub_remote" show main:trust/signers.yaml >"$reenroll_root/after-failure"
      cmp -s "$reenroll_root/before-add" "$reenroll_root/after-failure" ||
        fail "the pass published a grant after enrollment failed"

      # A refusal before jj git push must undo the bookmark move as well as
      # the files. Keep a sponsor edit in @ across that rollback.
      printf '# pending sponsor edit\n' >>"$hub_store/hosts/hub.yaml"
      before_wc=$(jj -R "$hub_store" log -r @ --no-graph -T commit_id)
      before_main=$(fleet_vcs_heads_local "$hub_store")
      mv "$(fleet_posture_path)" "$reenroll_root/posture"
      refused=0
      fleet_enroll_add "$join_path" joiner >"$reenroll_root/refused" 2>&1 || refused=$?
      mv "$reenroll_root/posture" "$(fleet_posture_path)"
      [ "$refused" -eq 65 ] && grep -q 'first push requires' "$reenroll_root/refused" &&
        [ "$(fleet_vcs_heads_local "$hub_store")" = "$before_main" ] &&
        [ "$(jj -R "$hub_store" log -r @ --no-graph -T commit_id)" = "$before_wc" ] &&
        cmp -s "$join_path" "$reenroll_root/before-join" &&
        cmp -s "$hub_store/trust/signers.yaml" "$reenroll_root/before-add" ||
        fail "pre-push refusal stranded enrollment or lost sponsor work: $(cat "$reenroll_root/refused")"
      fleet_run_publish "$hub_store" hub scheduled/agent 'after refusal' -
      "$REAL_GIT" -C "$hub_remote" show main:trust/signers.yaml >"$reenroll_root/after-refusal"
      cmp -s "$reenroll_root/before-add" "$reenroll_root/after-refusal" ||
        fail "a later publication carried the refused grant"

      # Exercise the real run loop, join, commit and publication path. Fail
      # once, leaving the next push free to succeed if a retry slips through.
      for fault in push rollback; do
        before_main=$(fleet_vcs_heads_local "$hub_store")
        before_op=$(fleet_vcs_op_id "$hub_store")
        (
          fleet_schedule_check() { printf 'pass\n' >>"$reenroll_root/$fault-passes"; }
          fleet_run_reap_cask_temp() { :; }
          if [ "$fault" = push ]; then
            jj() {
              if [ "$*" = "-R $hub_store git push --bookmark main" ] &&
                [ ! -e "$reenroll_root/push-failed" ]; then
                : >"$reenroll_root/push-failed"
                fleet_trigger_stamp
                return 1
              fi
              "$real_jj" "$@"
            }
          else
            fleet_first_push_gate() { return 65; }
            fleet_vcs_op_restore() { : >"$reenroll_root/rollback-failed"; return 1; }
            eval "join_release() $(declare -f fleet_lock_release | tail -n +2)"
            fleet_lock_release() { fleet_trigger_stamp; join_release "$@"; }
          fi
          errexit_capture held fleet_run_command --full >"$reenroll_root/$fault-run" 2>&1
          [ "$held" -eq 75 ] && [ -f "$reenroll_root/$fault-failed" ] &&
            [ "$(cat "$reenroll_root/$fault-passes")" = pass ] && [ ! -e "$(fleet_lock_path)" ] ||
            fail "run retried or missed $fault hold ($held): $(cat "$reenroll_root/$fault-run")"
        )
        if [ "$fault" = push ]; then
          stranded=$(fleet_vcs_heads_local "$hub_store")
          [ "$stranded" != "$before_main" ] &&
            [ "$(jj -R "$hub_store" file show -r "$stranded" root:trust/signers.yaml |
              yq -r '.durable.joiner.key')" = "$join_public" ] ||
            fail "an uncertain push lost the local grant needed for reconciliation"
          held=0
          fleet_vcs_publish "$hub_store" "$stranded" >/dev/null 2>&1 || held=$?
          [ "$held" -eq 75 ] || fail "standalone publication bypassed the enrollment hold"
        fi
        held=0
        "$cli" fleet-run --fast >"$reenroll_root/$fault-next" 2>&1 || held=$?
        [ "$held" -eq 75 ] && [ "$("$REAL_GIT" -C "$hub_remote" rev-parse main)" = "$before_main" ] ||
          fail "next run lost $fault hold ($held): $(cat "$reenroll_root/$fault-next")"
        # The bare remote still names the pre-attempt commit. Reconcile the
        # local operation before explicitly clearing the hold and retrying.
        fleet_vcs_op_restore "$hub_store" "$before_op"
        cmp -s "$hub_store/trust/signers.yaml" "$reenroll_root/before-add" &&
          cmp -s "$join_path" "$reenroll_root/before-join" || fail "could not reconcile $fault"
        rm "$(fleet_instance_path store.local/enrollment-pending)"
      done
      fleet_enroll_process_joins "$hub_store" hub
      [ ! -e "$join_path" ] && [ -f "$join_identity" ] &&
        [ "$(yq -r '.durable.joiner.key' "$hub_store/trust/signers.yaml")" = "$join_public" ] ||
        fail "matching join did not consume the request and enroll the verified key"
    )

    # First add proves the new bootstrap against a host with no identity and
    # no store. The remote probe is intentionally inconclusive;
    # fleet-add must record the posture warning rather than arm a surprise
    # first push.
    reenroll_first=$("$cli" fleet-add mac-studio 2>&1) || {
      printf '%s\n' "$reenroll_first" >&2
      fail "initial live-shaped add failed"
    }
    [ -d "$node_store/.jj" ] || fail "initial add did not clone the hub store"
    [ -f "$hub_store/hosts/mac-studio.yaml" ] ||
      fail "initial add did not seed hosts/mac-studio.yaml"
    grep -Fqx 'domain: fleet.example.invalid' "$node_identity" ||
      fail "fresh bootstrap did not persist the pinned fleet domain"
    printf '%s\n' "$reenroll_first" | grep -Fq 'unverified over the SSH lane' ||
      fail "initial add did not guide the operator after an inconclusive posture probe"

    # The bookmark is aligned, but the working copy contains unpublished
    # content. Neither bootstrap nor the post-fetch move may leave it behind,
    # even after an empty enrollment child has been created on top of it.
    printf 'unpublished\n' >"$node_store/local-edit"
    node_tip=$(fleet_vcs_head_origin "$node_store")
    for position in edited child; do
      [ "$position" = edited ] || jj -R "$node_store" new >/dev/null
      node_before=$(jj -R "$node_store" log -r @ --no-graph -T commit_id)
      if [ "$position" = edited ] && "$cli" fleet-add mac-studio >/dev/null 2>&1; then
        fail "bootstrap moved off the edited working copy"
      fi
      if fleet_enroll_seed_main "$node_store" "$node_tip" >/dev/null 2>&1; then
        fail "seeding abandoned unpublished work ($position)"
      fi
      [ "$(jj -R "$node_store" log -r @ --no-graph -T commit_id)" = "$node_before" ] &&
        [ "$(cat "$node_store/local-edit")" = unpublished ] ||
        fail "recipient working-copy contents changed ($position)"
    done

    # Retire through the real verb, then wipe only the remote store. Identity
    # survives, matching the mac-studio failure; the next add is the sanctioned
    # re-enrollment rather than a hand-edited reviewed ref.
    fleet_enroll_keygen "$reenroll_root/leaf"
    fleet_enroll_block "$hub_store/trust/signers.yaml" ephemeral leaf "$(jq -cn \
      --arg key "$(fleet_signer_entry "$reenroll_root/leaf.pub")" \
      '{key:$key, principal:"leaf@fleet.example.invalid", sponsor:"mac-studio"}')"
    for state in active retired; do
      for member in mac-studio leaf; do
        jq -cn --arg host "$member" --arg key "$(fleet_signer_entry "$node_home/.ssh/roundhouse_node_ed25519.pub")" \
          '{host:$host, principal:($host+"@fleet.example.invalid"), address:"station-ssh", key:$key}' \
          >"$hub_store/joins/$member.yaml"
      done
      (
        fleet_enroll_add() { : >"$reenroll_root/replayed"; }
        fleet_enroll_process_joins "$hub_store" hub
      )
      [ ! -e "$reenroll_root/replayed" ] || fail "a join replay reached enrollment for an $state member"
      # The receipt stub marks any attempt to spend the one-use authority.
      # Validate the target and every leaf before the first destructive step.
      (
        fleet_trust_authority_receipt_verify_and_consume() { : >"$reenroll_root/consumed"; }
        roster="$hub_store/trust/signers.yaml"
        cp "$roster" "$reenroll_root/$state-roster"
        for invalid in pending mismatched duplicate malformed leaf ambiguous diverged repeated; do
          if [ "$state" = active ]; then
            [ "$invalid" != repeated ] || continue
          else
            [ "$invalid" = repeated ] || continue
          fi
          cp "$reenroll_root/$state-roster" "$roster"
          case $invalid in
            pending) yq -i 'del(.durable["mac-studio"])' "$roster" ;;
            mismatched) yq -i '.durable["mac-studio"].principal = "mac-studio@other.invalid"' "$roster" ;;
            duplicate) yq -i '.ephemeral["mac-studio"] = .durable["mac-studio"]' "$roster" ;;
            malformed) yq -i '.durable["mac-studio"].key = "ssh-ed25519 AAAAfake"' "$roster" ;;
            leaf) yq -i '.ephemeral.leaf.principal = "other@fleet.example.invalid"' "$roster" ;;
            ambiguous) printf '\n---\n{}\n' >>"$roster" ;;
          esac
          cp "$roster" "$reenroll_root/rejected"
          if (
            if [ "$invalid" = diverged ]; then
              fleet_vcs_heads_local() { printf 'first\nsecond\n'; }
            fi
            fleet_remove_command mac-studio --burn --authority-receipt fixture
          ) >/dev/null 2>&1; then
            fail "retirement accepted $invalid membership"
          fi
          [ ! -e "$reenroll_root/consumed" ] && cmp -s "$roster" "$reenroll_root/rejected" &&
            [ -f "$hub_store/joins/mac-studio.yaml" ] && [ -f "$hub_store/joins/leaf.yaml" ] &&
            { [ "$state" = retired ] || { [ -f "$hub_store/hosts/mac-studio.yaml" ] &&
              [ ! -d "$hub_store/lineage" ]; }; } ||
            fail "rejected retirement ($invalid) changed a file or spent authority"
        done
        cp "$reenroll_root/$state-roster" "$roster"
      )
      if [ "$state" = active ]; then
        "$cli" fleet-remove mac-studio >/dev/null
        [ ! -e "$hub_store/joins/mac-studio.yaml" ] && [ ! -e "$hub_store/joins/leaf.yaml" ] ||
          fail "retirement left a sponsor or cascaded leaf join behind"
      fi
    done
    rm "$hub_store/joins/leaf.yaml"
    [ ! -e "$hub_store/hosts/mac-studio.yaml" ] ||
      fail "retire left the durable host layer behind"
    mv "$node_store" "$node_store.wiped"
    [ -f "$node_identity" ] ||
      fail "the re-enrollment fixture lost identity.yaml while wiping the store"

    # A preserved store id is not enough: stale name/principal fields would
    # make the host sign under one identity while the sponsor records another.
    printf 'name: old-mac-studio\ndomain: fleet.example.invalid\nstore_id: %s\nprincipal: old-mac-studio@fleet.example.invalid\n' \
      "$reenroll_genesis" >"$node_identity"
    stale_identity_status=0
    stale_identity_out=$("$cli" fleet-add mac-studio 2>&1) ||
      stale_identity_status=$?
    [ "$stale_identity_status" -eq 69 ] ||
      fail "re-add accepted a preserved identity with stale name/principal"
    [ ! -d "$node_store/.jj" ] ||
      fail "identity mismatch cloned the store before refusing enrollment"
    printf '%s\n' '---' >>"$node_identity"
    printf 'name: mac-studio\ndomain: fleet.example.invalid\nstore_id: %s\nprincipal: mac-studio@fleet.example.invalid\n' \
      "$reenroll_genesis" >>"$node_identity"
    if "$cli" fleet-add mac-studio >/dev/null 2>&1 || [ -e "$node_store" ]; then
      fail "re-add accepted conflicting identity documents"
    fi

    # A preserved identity must also carry the same pinned domain. Missing or
    # stale domain data must refuse before the wiped store can be cloned.
    printf 'name: mac-studio\nstore_id: %s\nprincipal: mac-studio@fleet.example.invalid\n' \
      "$reenroll_genesis" >"$node_identity"
    domain_identity_status=0
    domain_identity_out=$("$cli" fleet-add mac-studio 2>&1) ||
      domain_identity_status=$?
    [ "$domain_identity_status" -eq 69 ] ||
      fail "re-add accepted a preserved identity with no pinned domain"
    [ ! -d "$node_store/.jj" ] ||
      fail "domain mismatch cloned the store before refusing enrollment"
    printf 'name: mac-studio\ndomain: fleet.example.invalid\nstore_id: %s\nprincipal: mac-studio@fleet.example.invalid\n' \
      "$reenroll_genesis" >"$node_identity"

    reenroll_second=$("$cli" fleet-add mac-studio 2>&1) || {
      printf '%s\n' "$reenroll_second" >&2
      fail "re-add did not bootstrap the wiped store from the hub"
    }
    [ ! -e "$hub_store/joins/mac-studio.yaml" ] || fail "explicit re-add left a stale join behind"
    [ -d "$node_store/.jj" ] || fail "re-add did not clone the published hub history"
    [ -f "$hub_store/hosts/mac-studio.yaml" ] ||
      fail "re-add did not seed hosts/mac-studio.yaml"
    grep -Fqx "store_id: $reenroll_genesis" \
      "$node_identity" ||
      fail "re-add overwrote the host identity with a foreign store id"
    reenroll_origin_head=$(jj -R "$node_store" log -r 'main@origin' \
      --no-graph -T 'commit_id')
    reenroll_seed_parent=$(jj -R "$node_store" log -r '@-' \
      --no-graph -T 'commit_id')
    [ "$reenroll_seed_parent" = "$reenroll_origin_head" ] ||
      fail "re-add seeded the working copy before the published enrollment head"

    # The host-side sequence is now exercised on the actual cloned store:
    # join is inert but must be accepted, and the verify/run path must remain
    # fail-closed until the remote is measured.
    node_join_status=0
    node_join_out=$(HOME="$node_home" XDG_CONFIG_HOME="$node_home/.config" \
      ROUNDHOUSE_CONFIG="$node_home/.config/roundhouse/config.json" \
      ROUNDHOUSE_FLEET_STORE="$node_store" \
      ROUNDHOUSE_FLEET_SIGNING_KEY="$node_home/.ssh/roundhouse_node_ed25519" \
      ROUNDHOUSE_TRUST_ROOT="$node_home/.config/roundhouse" \
      ROUNDHOUSE_SELFTEST=1 ROUNDHOUSE_FLEET_VISIBILITY_PROBE='exit 1' \
      "$cli" fleet-join "$reenroll_remote_url" 2>&1) || node_join_status=$?
    [ "$node_join_status" -eq 0 ] || {
      printf '%s\n' "$node_join_out" >&2
      fail "on-host fleet-join refused the cloned, checkpoint-anchored store"
    }
    node_verify_status=0
    node_verify_out=$(HOME="$node_home" XDG_CONFIG_HOME="$node_home/.config" \
      ROUNDHOUSE_CONFIG="$node_home/.config/roundhouse/config.json" \
      ROUNDHOUSE_FLEET_STORE="$node_store" \
      ROUNDHOUSE_FLEET_SIGNING_KEY="$node_home/.ssh/roundhouse_node_ed25519" \
      ROUNDHOUSE_TRUST_ROOT="$node_home/.config/roundhouse" \
      ROUNDHOUSE_SELFTEST=1 ROUNDHOUSE_FLEET_VISIBILITY_PROBE='exit 1' \
      "$cli" fleet-verify-remote 2>&1) || node_verify_status=$?
    [ "$node_verify_status" -ne 0 ] || fail "inconclusive remote posture unexpectedly opened the first-push gate"
    printf '%s\n' "$node_verify_out" | grep -Fq 'inconclusive' ||
      fail "verify-remote did not explain the no-answer posture"
    node_verify_ok=$(HOME="$node_home" XDG_CONFIG_HOME="$node_home/.config" \
      ROUNDHOUSE_CONFIG="$node_home/.config/roundhouse/config.json" \
      ROUNDHOUSE_FLEET_STORE="$node_store" \
      ROUNDHOUSE_FLEET_SIGNING_KEY="$node_home/.ssh/roundhouse_node_ed25519" \
      ROUNDHOUSE_TRUST_ROOT="$node_home/.config/roundhouse" \
      ROUNDHOUSE_SELFTEST=1 ROUNDHOUSE_FLEET_VISIBILITY_PROBE='printf Authentication >&2; exit 1' \
      "$cli" fleet-verify-remote 2>&1) || {
      printf '%s\n' "$node_verify_ok" >&2
      fail "a later successful remote posture verification could not open the gate"
    }
    node_run_status=0
    node_run_out=$(HOME="$node_home" XDG_CONFIG_HOME="$node_home/.config" \
      ROUNDHOUSE_CONFIG="$node_home/.config/roundhouse/config.json" \
      ROUNDHOUSE_FLEET_STORE="$node_store" \
      ROUNDHOUSE_FLEET_SIGNING_KEY="$node_home/.ssh/roundhouse_node_ed25519" \
      ROUNDHOUSE_TRUST_ROOT="$node_home/.config/roundhouse" \
      ROUNDHOUSE_SELFTEST=1 ROUNDHOUSE_FLEET_VISIBILITY_PROBE='printf Authentication >&2; exit 1' \
      "$cli" fleet-run 2>&1) || node_run_status=$?
    [ "$node_run_status" -eq 0 ] || {
      printf '%s\n' "$node_run_out" >&2
      fail "re-enrolled host could not complete fleet-run after the hub re-add"
    }

    # Reuse the enrolled newcomer as the WSL sibling for a second identity.
    # Its SSH alias differs from both config names, and the stub refuses any
    # other destination for the rest of the test.
    jq '.machines["mac-studio"] |= (.platform = "wsl" | .ssh_alias = "wsl-station") |
        .machines["native-win"] = {platform:"windows", transport:"codex-remote-control",
          expected_hostname:"windows-host", expected_user:"windows-user",
          codex_host:"fixture-windows", wsl_interop_via:"mac-studio", groups:["durable"]} |
        .machines["invalid-win"] = {platform:"windows", wsl_interop_via:"hub"}' \
      "$ROUNDHOUSE_CONFIG" >"$reenroll_root/operated.json"
    export ROUNDHOUSE_CONFIG="$reenroll_root/operated.json"
    export ROUNDHOUSE_REENROLL_EXPECT_DEST=wsl-station
    operated_root="$node_home/.config/roundhouse-native-win"
    operated_key="$node_home/.ssh/roundhouse_node_native-win_ed25519"
    sibling_key="$node_home/.ssh/roundhouse_node_ed25519"
    sibling_tip=$(jj -R "$node_store" log -r @ --no-graph -T 'commit_id')
    cp "$node_identity" "$reenroll_root/sibling-identity"
    cp "$sibling_key.pub" "$reenroll_root/sibling-key.pub"
    cp "$node_home/.config/roundhouse/krl" "$reenroll_root/sibling-krl"

    refused_tip=$(jj -R "$hub_store" log -r main --no-graph -T 'commit_id')
    refused_status=0
    "$cli" fleet-add invalid-win >/dev/null 2>&1 || refused_status=$?
    [ "$refused_status" -eq 64 ] &&
      [ "$(jj -R "$hub_store" log -r main --no-graph -T 'commit_id')" = "$refused_tip" ] &&
      [ ! -e "$node_home/.ssh/roundhouse_node_invalid-win_ed25519" ] ||
      fail "invalid Windows interop sibling did not refuse before enrollment"

    cp "$hub_store/trust/signers.yaml" "$reenroll_root/roster-before-copy"
    jq '.machines["mac-studio"].expected_user = "other-wsl-user"' \
      "$ROUNDHOUSE_CONFIG" >"$reenroll_root/wrong-sibling.json"
    refused_status=0
    ROUNDHOUSE_CONFIG="$reenroll_root/wrong-sibling.json" "$cli" fleet-add native-win \
      >/dev/null 2>&1 || refused_status=$?
    [ "$refused_status" -eq 69 ] && [ ! -e "$operated_key" ] && [ ! -e "$operated_root" ] &&
      cmp -s "$hub_store/trust/signers.yaml" "$reenroll_root/roster-before-copy" ||
      fail "operated enrollment did not verify the WSL sibling before key creation"
    for copied_key in "$sibling_key" "$ROUNDHOUSE_FLEET_SIGNING_KEY"; do
      cp "$copied_key" "$operated_key"
      printf '%s changed-comment\n' "$(fleet_signer_entry "$copied_key.pub")" >"$operated_key.pub"
      refused_status=0
      refused_out=$("$cli" fleet-add native-win 2>&1) || refused_status=$?
      [ "$refused_status" -eq 65 ] &&
        printf '%s\n' "$refused_out" | grep -Fq 'reuses a WSL sibling or another fleet principal signing key' &&
        cmp -s "$hub_store/trust/signers.yaml" "$reenroll_root/roster-before-copy" &&
        [ "$(jj -R "$hub_store" log -r main --no-graph -T 'commit_id')" = "$refused_tip" ] &&
        [ ! -e "$operated_root" ] && [ ! -e "$hub_store/hosts/native-win.yaml" ] ||
        fail "copied key was not refused before enrollment: $refused_out"
    done
    rm "$operated_key" "$operated_key.pub"

    operated_add=$("$cli" fleet-add native-win 2>&1) || {
      printf '%s\n' "$operated_add" >&2
      fail "operated enrollment failed"
    }
    printf '%s\n' "$operated_add" | grep -Fq 'enrolled native-win as native-win@fleet.example.invalid over wsl-station' ||
      fail "operated enrollment did not retain the Windows principal over the sibling alias"
    [ -d "$operated_root/store/.jj" ] && [ -f "$operated_key" ] &&
      [ -f "$node_home/.config/roundhouse/krl" ] &&
      ! cmp -s "$operated_key.pub" "$sibling_key.pub" ||
      fail "operated enrollment did not create a separate store and key with ordinary trust resolution"
    yq -e '.platform == "windows" and .name == "native-win" and .principal == "native-win@fleet.example.invalid"' \
      "$operated_root/identity.yaml" >/dev/null ||
      fail "operated identity did not persist its host name and principal"
    yq -e '.durable["native-win"].principal == "native-win@fleet.example.invalid"' \
      "$hub_store/trust/signers.yaml" >/dev/null &&
      yq -e '.platform == "windows"' "$hub_store/hosts/native-win.yaml" >/dev/null ||
      fail "sponsor did not publish the operated durable member and host facts"
    cmp -s "$reenroll_root/sibling-identity" "$node_identity" &&
      cmp -s "$reenroll_root/sibling-key.pub" "$sibling_key.pub" &&
      cmp -s "$reenroll_root/sibling-krl" "$node_home/.config/roundhouse/krl" &&
      [ "$(jj -R "$node_store" log -r @ --no-graph -T 'commit_id')" = "$sibling_tip" ] ||
      fail "operated enrollment changed the sibling's identity, key, trust root, or store"
    [ ! -e "$operated_root/store/applied/native-win.yaml" ] ||
      fail "operated enrollment collected evidence through the sibling's SSH session"

    # A failed native observation can publish a hold, signed by the Windows
    # member itself. The fixture drive is missing, so WSL must supply no evidence.
    jj -R "$hub_store" new main >/dev/null
    yq -i '.plugins.widget = {"state":"enabled","marketplace":"fixture-market"}' \
      "$hub_store/hosts/native-win.yaml"
    operated_desired=$(fleet_enroll_commit "$hub_store" hub 'set Windows fixture item')
    fleet_vcs_publish "$hub_store" "$operated_desired"

    (
      # A replacement has a fresh home on the configured SSH alias. A failed
      # bootstrap leaves a readable public key, which alone grants no authority.
      replacement="$reenroll_root/replacement"
      mkdir -p "$replacement/.config/roundhouse" "$replacement/.ssh"
      cp -R "$node_home/.codex" "$replacement/.codex"
      cp "$node_home/.config/roundhouse/config.json" "$replacement/.config/roundhouse/"
      export ROUNDHOUSE_REENROLL_NODE_HOME="$replacement"
      roster="$hub_store/trust/signers.yaml"
      fleet_enroll_keygen "$reenroll_root/orphan"
      fleet_enroll_block "$roster" ephemeral orphan "$(jq -cn \
        --arg key "$(fleet_signer_entry "$reenroll_root/orphan.pub")" \
        '{key:$key, principal:"orphan@fleet.example.invalid", sponsor:"departed"}')"
      old_key=$(yq -r '.durable["mac-studio"].key' "$roster")
      old_generation=$(yq -r '.generation' "$roster")
      old_head=$(fleet_vcs_heads_local "$hub_store")
      cp "$roster" "$reenroll_root/before-rebuild"
      printf 'pending\n' >"$hub_store/joins/mac-studio.yaml"
      replacement_pub="$replacement/.ssh/roundhouse_node_ed25519.pub"
      if ROUNDHOUSE_CONFIG="$reenroll_root/wrong-sibling.json" "$cli" fleet-reconstitute mac-studio >/dev/null 2>&1; then
        fail "reconstitution accepted the wrong user"
      fi
      [ ! -e "$replacement_pub" ] || fail "reconstitution minted a key before checking the SSH user"
      (
        ssh() {
          case "${!#}" in
            *'-Y sign -n roundhouse-enroll'*) printf 'invalid proof\n' ;;
            *) "$tmp/bin/ssh" "$@" ;;
          esac
        }
        if fleet_reconstitute_command mac-studio >/dev/null 2>&1; then
          fail "reconstitution accepted a failed possession proof"
        fi
      )
      [ -f "$replacement_pub" ] && [ ! -e "$replacement/.config/roundhouse-custom/identity.yaml" ] ||
        fail "the possession proof did not gate replacement bootstrap"
      if ROUNDHOUSE_REENROLL_FAIL_ENROLL="$reenroll_root/bootstrap-failed" \
        "$cli" fleet-reconstitute mac-studio >/dev/null 2>&1; then
        fail "reconstitution used the key from a failed bootstrap"
      fi
      [ -f "$reenroll_root/bootstrap-failed" ] && [ -s "$replacement_pub" ] &&
        [ -f "$hub_store/joins/mac-studio.yaml" ] &&
        cmp -s "$roster" "$reenroll_root/before-rebuild" &&
        [ -z "$(find "$hub_store/lineage" -name '*-rebuild.yaml')" ] ||
        fail "reconstitution changed enrollment evidence before successful bootstrap"
      "$cli" fleet-reconstitute mac-studio >/dev/null
      [ "$(yq -r '.durable["mac-studio"].key' "$roster")" = "$(fleet_signer_entry "$replacement_pub")" ] &&
        [ "$(yq -r '.retired["mac-studio"].key' "$roster")" = "$old_key" ] &&
        [ "$(yq -r '.ephemeral.orphan.sponsor' "$roster")" = mac-studio ] &&
        [ "$(yq -r '.generation' "$roster")" = "$((old_generation + 1))" ] &&
        [ "$(fleet_vcs_heads_local "$hub_store")" = "$old_head" ] &&
        [ ! -e "$hub_store/joins/mac-studio.yaml" ] &&
        [ -n "$(find "$hub_store/lineage" -name '*-mac-studio-rebuild.yaml')" ] ||
        fail "verified rebuild did not make a single unpublished roster transition"
    )

    jq 'del(.machines["invalid-win"])' "$ROUNDHOUSE_CONFIG" >"$reenroll_root/operated-run.json"
    chmod 600 "$reenroll_root/operated-run.json"
    operated_status=0
    (
      export HOME="$node_home" XDG_CONFIG_HOME="$node_home/.config"
      export ROUNDHOUSE_CONFIG="$reenroll_root/operated-run.json"
      export ROUNDHOUSE_FLEET_STORE="$operated_root/store" ROUNDHOUSE_FLEET_SIGNING_KEY="$operated_key"
      export ROUNDHOUSE_FLEET_OPERATOR_STORE="$node_store" ROUNDHOUSE_TRUST_ROOT="$node_home/.config/roundhouse"
      export ROUNDHOUSE_TRUST_ROOT="$node_home/.config/roundhouse"
      export ROUNDHOUSE_INTEROP_ROOT="$reenroll_root/missing-drive"
      "$cli" fleet-verify-remote >/dev/null
      "$cli" fleet-run --fast
    ) >"$reenroll_root/operated-run.log" 2>&1 || operated_status=$?
    [ "$operated_status" -eq 2 ] || {
      cat "$reenroll_root/operated-run.log" >&2
      fail "operated fleet-run did not report failed native interop (status $operated_status)"
    }
    grep -Fq 'WSL interop drive root is unavailable' "$reenroll_root/operated-run.log" &&
      grep -Fq 'native Windows observation is unknown' "$reenroll_root/operated-run.log" &&
      [ ! -e "$operated_root/store/applied/native-win.yaml" ] ||
      fail "failed native interop did not leave all Windows observations unknown: $(cat "$reenroll_root/operated-run.log")"
    grep -rq 'outcome: held' "$operated_root/store/journal/native-win" ||
      fail "operated instance recorded no held outcome in its own journal"
    journal_commit=$("$REAL_GIT" -C "$hub_remote" log -1 --format=%H main -- journal/native-win/)
    journal_principal=native-win@fleet.example.invalid
    printf '%s %s\n' "$journal_principal" "$(fleet_signer_entry "$operated_key.pub")" \
      >"$reenroll_root/operated-allowed-signers"
    [ -n "$journal_commit" ] &&
      [ "$("$REAL_GIT" -C "$hub_remote" show -s --format=%ce "$journal_commit")" = "$journal_principal" ] &&
      "$REAL_GIT" -C "$hub_remote" -c gpg.ssh.allowedSignersFile="$reenroll_root/operated-allowed-signers" \
        verify-commit "$journal_commit" >/dev/null 2>&1 ||
      fail "published operated journal was not signed by the Windows principal and second key"
  )
fi
