# roundhouse self-check — the run driver end to end against real jj: the poll
# floor's three states, edit -> propagate -> apply, a conflict the run's own
# agent resolves and publishes, and a revert that is re-reviewed rather than
# matched against a stale verdict.
#
# Sourced by scripts/test-roundhouse in a fixed order, after
# tests/90-jj-bootstrap.sh, whose key/roster/KRL fixture generator and real-jj
# gate this section reuses; not a standalone test file.
# shellcheck shell=bash
#
# Part 1 is the two-host story; parts 2-3 the independent one-host scenarios;
# parts 4-6 the §7.12.3 reviewed-ref scenarios; part 7 plugin currency and
# part 8 authorization across fetches and retries; each
# on its own fresh fleet. Split so no unit nears the 10-minute test cap on a
# macOS runner.
# roundhouse-test: parts=8

runjj_root="$tmp/fleet-run-jj"
mkdir -p "$runjj_root"

if [ "$real_jj_ok" != true ]; then
  printf '\n'
  printf '========================================================================\n'
  printf 'NOTICE: real-jj run block skipped\n'
  printf '  required: jj >= 0.43 and yq   found: jj %s, yq %s\n' \
    "${real_jj_version:-none}" "${real_yq:-none}"
  printf '  §6 propagation, §8.2b resolution and §10.8 rollback are UNVERIFIED.\n'
  printf '========================================================================\n'
  printf '\n'
elif section_part 1; then
  printf 'real-jj: §6 propagation, §8.2b resolution, §10.8 rollback (jj %s)\n' \
    "$real_jj_version"
  (
    set -eu
    fail() {
      printf 'FAIL: real-jj: %s\n' "$*" >&2
      exit 1
    }
    # The ssh stub must still win when a real yq lives beside a real ssh
    # (/usr/bin on Linux runners): a directory holding only the stub, first.
    mkdir -p "$tmp/ssh-stub-only" && ln -sf "$tmp/bin/ssh" "$tmp/ssh-stub-only/ssh"
    PATH="$tmp/ssh-stub-only:$(dirname "$real_jj"):$(dirname "$real_yq"):$PATH"
    export PATH
    # shellcheck source=/dev/null
    ROUNDHOUSE_LIB_ONLY=1 . "$cli"

    rjj="$runjj_root/real"
    mkdir -p "$rjj"
    cat >"$rjj/jj-config.toml" <<'TOML'
[user]
name = "roundhouse selfcheck"
email = "roundhouse-selfcheck@example.invalid"
[ui]
paginate = "never"
editor = "true"
TOML
    export JJ_CONFIG="$rjj/jj-config.toml"
    # jj 0.44 migrates `--repo` config out of the store, so every effective
    # read must run in the SAME XDG root as the write that produced it.
    export XDG_CONFIG_HOME="$rjj/xdg"
    export HOME="$rjj/home"
    mkdir -p "$HOME"

    rjj_key vireo
    rjj_key wren
    rjj_krl seed.krl

    "$REAL_GIT" init -q --bare -b main "$rjj/remote.git"

    runjj() {
      # One roundhouse invocation as one host. The store path places the
      # instance; every host-local file follows it.
      runjj_host=$1
      shift
      env ROUNDHOUSE_FLEET_STORE="$rjj/$runjj_host/store" \
        ROUNDHOUSE_FLEET_SIGNING_KEY="$rjj/$runjj_host-key" \
        ROUNDHOUSE_SELFTEST=1 ROUNDHOUSE_TRUST_ROOT="$rjj/$runjj_host" \
        "$@"
    }
    runjj_identity() {
      # §12: identity.yaml is the host's own name, host-local and outside the
      # store. Two instances on one machine are two identity files, which is
      # what makes "run it twice" genuinely the same code (R5).
      mkdir -p "$rjj/$1"
      printf 'name: %s\ndomain: fleet.example.invalid\n' "$1" \
        >"$rjj/$1/identity.yaml"
    }
    runjj_lib() {
      # The same environment, for a helper read rather than a command.
      runjj_host=$1
      shift
      env ROUNDHOUSE_FLEET_STORE="$rjj/$runjj_host/store" \
        ROUNDHOUSE_FLEET_SIGNING_KEY="$rjj/$runjj_host-key" \
        ROUNDHOUSE_SELFTEST=1 ROUNDHOUSE_TRUST_ROOT="$rjj/$runjj_host" \
        bash -c 'ROUNDHOUSE_LIB_ONLY=1 . "$0"; shift; "$@"' "$cli" -- "$@"
    }

    # --- host 1 roots the fleet ---
    runjj_identity vireo
    runjj_identity wren
    runjj vireo "$cli" fleet-init >/dev/null || fail "fleet-init failed on vireo"
    vireo="$rjj/vireo/store"
    jj -R "$vireo" git remote add origin "$rjj/remote.git" >/dev/null
    runjj vireo "$cli" fleet-enroll >/dev/null || fail "fleet-enroll failed on vireo"
    # wren is sponsored by vireo, the way `fleet-add` does it over the SSH lane:
    # a roster line committed BY THE SPONSOR. The channel step is not
    # reproducible in CI, but the roster edit — the only part the ratchet reads
    # — is exactly this.
    rjj_roster "$vireo/trust/signers.yaml" 2 vireo:durable wren:durable
    # §10.6: no FIRST push to a remote whose visibility is unverified. The gate
    # and its three-way verdict are tested in tests/94-jj-doctor.sh; here the
    # verb runs once so the run path is exercised end to end, through the same
    # test hook a real host can never reach.
    env ROUNDHOUSE_SELFTEST=1 \
      ROUNDHOUSE_FLEET_VISIBILITY_PROBE='printf "Permission denied (publickey)\n" >&2; exit 128' \
      ROUNDHOUSE_FLEET_STORE="$rjj/vireo/store" "$cli" fleet-verify-remote >/dev/null ||
      fail "fleet-verify-remote did not accept an authentication refusal as private"

    mkdir -p "$vireo/hosts"
    cat >"$vireo/fleet.yaml" <<'YAML'
policy:
  fast_interval_minutes: 20
  fast_jitter_minutes: 5
  cadence_hours: 12
  jitter_minutes: 90
config_files:
  ~/.claude/settings.json:
    keys:
      env.DISABLE_TELEMETRY: managed
hooks:
  commit-guard: enabled
YAML
    printf 'platform: macos\ngroups: [development]\nhostname: vireo.invalid\nuser: claire\n' \
      >"$vireo/hosts/vireo.yaml"
    printf 'platform: macos\ngroups: [development]\nhostname: wren.invalid\nuser: claire\n' \
      >"$vireo/hosts/wren.yaml"

    runjj_out=$(runjj vireo "$cli" fleet-run --fast) ||
      fail "the first fleet-run on a fresh fleet failed: $runjj_out"
    case $runjj_out in
      *published*) ;;
      *) fail "the first run did not publish: $runjj_out" ;;
    esac

    # §5.1.3: hooks fold, resolve, review and JOURNAL — and are never applied.
    # "The gate is coming" is not a gate.
    runjj_journal="$vireo/journal/vireo"
    grep -rhq 'item: hooks.commit-guard' "$runjj_journal" ||
      fail "an enabled hook was never reviewed or journaled"
    grep -rh -A2 'item: hooks.commit-guard' "$runjj_journal" | grep -q 'outcome: held' ||
      fail "an enabled hook was applied instead of held (§5.1.3)"
    grep -rhq 'outcome: alive' "$runjj_journal" ||
      fail "the run wrote no §10.1 liveness heartbeat"

    # --- CHARACTERIZATION: where convergence evidence is PUBLISHED (§2) ---
    # Asserted, not assumed, because a plan proposed relocating it. The v2
    # design deleted `host/<name>` branches outright and replaced them with
    # host-keyed PATHS on the one `main` bookmark — the same single-writer
    # guarantee (§7.3's path->identity table enforces it) without a branch
    # checkout that can strand the store. So evidence on `main` is the DESIGN,
    # not a hub leak, and this pins it: the day the topology is deliberately
    # changed, this fixture is the one that says so out loud.
    # See docs/specs/2026-08-10-dsc-scaling.md for the bounding mitigation
    # (journal compaction/TTL) that addresses the growth this shape implies.
    runjj_published=$(jj -R "$vireo" file list \
      -r "$(fleet_vcs_heads_local "$vireo")" -T 'path ++ "\n"')
    printf '%s\n' "$runjj_published" | grep -q "^journal/vireo/" ||
      fail "the hub's convergence journal is not on the published main tree"
    [ -z "$(jj -R "$vireo" bookmark list -a -T 'name ++ "\n"' 2>/dev/null |
      grep '^host/' || true)" ] ||
      fail "a host/<name> bookmark exists; §2 of the v2 design deleted that topology"

    # §5's rendered aliases and the include line that makes them reachable.
    grep -Fq 'Host rh-wren' "$HOME/.ssh/config.d/roundhouse" ||
      fail "the run rendered no ssh aliases from hosts/*.yaml"
    [ "$(head -1 "$HOME/.ssh/config")" = "Include $HOME/.ssh/config.d/roundhouse" ] ||
      fail "the rendered aliases are not included from ~/.ssh/config"

    # §8.1's invariant, and the state every run must end in: @ is an EMPTY
    # child of main, described by nothing. Never a bare `jj new -m ''` — an
    # undescribed ancestor of the bookmark refuses to push forever.
    runjj_shape=$(jj -R "$vireo" log -r @ --no-graph \
      -T 'if(empty,"empty","dirty") ++ " " ++ if(description,"described","undescribed") ++ " " ++ parents.map(|p| p.commit_id()).join(",")')
    [ "$runjj_shape" = "empty undescribed $(fleet_vcs_heads_local "$vireo")" ] ||
      fail "the run did not end with @ an empty child of the published main: $runjj_shape"

    # --- §6.1(a)/§6.4: the poll floor's states ---
    # 1. fully published + empty @ -> the true no-op, and it says what it cost.
    runjj_out=$(runjj vireo "$cli" fleet-run --fast) ||
      fail "the no-op run failed"
    case $runjj_out in
      *'nothing new on the remote'*'no convergence pass'*) ;;
      *) fail "a settled store did not short-circuit at the poll floor: $runjj_out" ;;
    esac
    # The floor's fetch moves no jj-visible ref: main@origin is what the last
    # full pass gated, and the next one gates everything after it (§7.7).
    "$REAL_GIT" -C "$vireo" rev-parse --verify --quiet \
      refs/roundhouse/poll-floor/main >/dev/null ||
      fail "the poll floor did not fetch into its private ref"
    # A heartbeat that is owed is work: only a pass that reaches the end
    # publishes one (§6.3), so the floor must not exit past it.
    runjj_hb="$rjj/vireo/store.run/heartbeat.json"
    cp "$runjj_hb" "$runjj_hb.saved"
    rm -f "$runjj_hb"
    ! runjj_lib vireo fleet_run_poll_floor "$vireo" ||
      fail "the poll floor exited while a published heartbeat was owed"
    mv "$runjj_hb.saved" "$runjj_hb"
    # …and so is an item waiting on canary evidence, which arrives as records.
    : >"$rjj/vireo/store.run/canary-waiting"
    ! runjj_lib vireo fleet_run_poll_floor "$vireo" ||
      fail "the poll floor exited while an item waited on canary evidence"
    rm -f "$rjj/vireo/store.run/canary-waiting"
    # …and so is a retry owed: a failed apply or transiently unreadable gate
    # input, or a host-local verdict nothing on the remote carries.
    : >"$rjj/vireo/store.run/retry-owed"
    ! runjj_lib vireo fleet_run_poll_floor "$vireo" ||
      fail "the poll floor exited while a retry was owed"
    rm -f "$rjj/vireo/store.run/retry-owed"
    runjj vireo "$cli" fleet-review hooks.commit-guard hold 'probe' >/dev/null ||
      fail "fleet-review could not record a verdict"
    [ -e "$rjj/vireo/store.run/retry-owed" ] ||
      fail "a host-local fleet-review verdict did not make the next pass owed"
    rm -f "$rjj/vireo/store.run/retry-owed" "$rjj/vireo/store.run/verdicts/hooks.commit-guard.yaml"
    # The comparison base is the converged REFERENCE's desired state.
    [ -s "$rjj/vireo/store.run/converged-desired" ] ||
      fail "the publishing pass recorded no converged desired-state digest"
    runjj_lib vireo fleet_run_poll_floor "$vireo" ||
      fail "the poll floor did not exit on a settled store after the probes"
    # 2. a dirty @ is work to publish, even with an unchanged remote.
    printf '# a pending hand edit\n' >>"$vireo/fleet.yaml"
    ! runjj_lib vireo fleet_run_poll_floor "$vireo" ||
      fail "the poll floor exited on a dirty working copy"
    runjj vireo "$cli" fleet-run --fast >/dev/null ||
      fail "the run that publishes a pending hand edit failed"
    # 3. committed but unpushed: `ls-remote` still matches, and rev 5's
    #    remote-only check exited here and left the edit unpublished forever.
    printf '# a second edit\n' >>"$vireo/fleet.yaml"
    jj -R "$vireo" describe -m 'local commit, not pushed' >/dev/null
    jj -R "$vireo" bookmark set main \
      -r "$(jj -R "$vireo" log -r @ --no-graph -T 'commit_id')" >/dev/null
    jj -R "$vireo" new "$(fleet_vcs_heads_local "$vireo")" >/dev/null
    ! runjj_lib vireo fleet_run_poll_floor "$vireo" ||
      fail "the poll floor exited with a committed-but-unpushed edit (§6.1a, all three conditions)"
    runjj vireo "$cli" fleet-run --fast >/dev/null ||
      fail "the run that publishes an unpushed commit failed"

    # --- host 2 clones and converges: the edit story, end to end ---
    jj git clone --colocate --config ui.editor='"true"' \
      --config ui.paginate=never "$rjj/remote.git" "$rjj/wren/store" >/dev/null 2>&1 ||
      fail "could not clone the fleet store for the second host"
    wren="$rjj/wren/store"
    runjj wren "$cli" fleet-init >/dev/null || fail "fleet-init failed on wren"
    runjj wren "$cli" fleet-enroll >/dev/null || fail "fleet-enroll failed on wren"
    # §10.6: posture is host-local — wren verifies its own cloned remote as
    # private before its first push, exactly as vireo did above (the join flow
    # runs this; the test-hook probe stands in for the unreproducible channel).
    env ROUNDHOUSE_SELFTEST=1 \
      ROUNDHOUSE_FLEET_VISIBILITY_PROBE='printf "Permission denied (publickey)\n" >&2; exit 128' \
      ROUNDHOUSE_FLEET_STORE="$rjj/wren/store" "$cli" fleet-verify-remote >/dev/null ||
      fail "wren could not verify its cloned remote as private"
    runjj wren "$cli" fleet-run --fast >/dev/null ||
      fail "the second host could not converge on the published state"
    grep -rhq 'item: config_files' "$wren/journal/wren" ||
      fail "the second host reviewed none of the published items"
    [ -n "$(fleet_applied_digest "$wren" wren 'config_files.~/.claude/settings.json')" ] ||
      fail "wren recorded no ownership for an item it converged (§10.3)"

    # A host-layer edit that does not reach the other host is the LAYERING
    # working, not a failure: vireo's own file is not wren's business.
    printf 'platform: macos\ngroups: [development]\nhostname: vireo.invalid\nuser: claire\nskills:\n  ponytail-audit: enabled\n' \
      >"$vireo/hosts/vireo.yaml"
    runjj vireo "$cli" fleet-run --fast >/dev/null ||
      fail "vireo could not publish its host-layer edit"
    runjj wren "$cli" fleet-run --fast >/dev/null ||
      fail "wren could not converge after a host-layer edit elsewhere"
    [ -z "$(fleet_applied_digest "$wren" wren skills.ponytail-audit)" ] ||
      fail "a host-layer edit on vireo reached wren"

    # --- §8.2/§8.2b: a real divergence the run's own agent resolves ---
    # vireo publishes a shared-layer edit; wren has already committed its own,
    # unpushed. Both sides are agent-authored, so rule 2 does not escalate,
    # and only vireo's value is recorded applied by a PEER — which is exactly
    # rule 4's "exactly one side qualifies".
    runjj_fleet_yaml() {
      # The shared layer, rewritten whole: appending a second top-level key
      # would exercise §7.7's duplicate-key row by accident. The contested item
      # is a `config_files` entry because that is a category the apply layer
      # actually converges — an item nothing can apply is never recorded in
      # `applied/`, and §8.2b rule 4 reads exactly that record.
      cat >"$1" <<YAML
policy:
  fast_interval_minutes: 20
  fast_jitter_minutes: 5
  cadence_hours: 12
  jitter_minutes: 90
config_files:
  ~/.claude/settings.json:
    keys:
      env.DISABLE_TELEMETRY: managed
$2
hooks:
  commit-guard: enabled
YAML
    }
    runjj_fleet_yaml "$vireo/fleet.yaml" '  ~/.codex/config.toml:
    keys:
      model: managed'
    # DESCRIBED AGENT-AUTHORED, the same way wren's side is below. Leaving the
    # edit in the working copy makes §8.2 step 1 describe it as
    # `hand edit on vireo` / `interactive/human` — so this side would read as
    # HUMAN and rule 2 would (correctly) escalate before rule 4 was ever
    # consulted. The comment above has always said both sides are
    # agent-authored; until rule 2 could see a side's trailers at all, nothing
    # held the fixture to it.
    jj -R "$vireo" describe -m "converge on vireo

$(fleet_vcs_trailers vireo scheduled/agent 'vireo edit' 'config_files.~/.codex/config.toml')" >/dev/null
    jj -R "$vireo" bookmark set main \
      -r "$(jj -R "$vireo" log -r @ --no-graph -T 'commit_id')" >/dev/null
    jj -R "$vireo" new "$(fleet_vcs_heads_local "$vireo")" >/dev/null
    runjj vireo "$cli" fleet-run --fast >/dev/null ||
      fail "vireo could not publish the contested edit"

    runjj_fleet_yaml "$wren/fleet.yaml" '  ~/.codex/config.toml:
    keys:
      model: unmanaged'
    jj -R "$wren" describe -m "converge on wren

$(fleet_vcs_trailers wren scheduled/agent 'wren edit' 'config_files.~/.codex/config.toml')" >/dev/null
    jj -R "$wren" bookmark set main \
      -r "$(jj -R "$wren" log -r @ --no-graph -T 'commit_id')" >/dev/null
    jj -R "$wren" new "$(fleet_vcs_heads_local "$wren")" >/dev/null

    runjj_out=$(runjj wren "$cli" fleet-run --fast) ||
      fail "the run failed on a conflicted bookmark: $runjj_out"
    [ "$(fleet_vcs_heads_local "$wren" | grep -c .)" -eq 1 ] ||
      fail "the conflicted bookmark was never resolved back to one head"
    [ -z "$(fleet_vcs_conflicted "$wren" "$(fleet_vcs_heads_local "$wren")")" ] ||
      fail "the published head is still conflicted (§8.4)"
    grep -rhq 'outcome: resolved' "$wren/journal/wren" ||
      fail "the agent resolution wrote no §5 resolved record"
    # yq quotes the value because the rationale carries a colon.
    grep -rhq "resolution: 'rule 4:" "$wren/journal/wren" ||
      fail "the resolution did not name the ladder rule that decided it"
    # The value that won is the one a peer is actually carrying.
    yq -e '.config_files["~/.codex/config.toml"].keys.model == "managed"' \
      "$wren/fleet.yaml" >/dev/null ||
      fail "the resolution did not land the winning side's value in the working copy"
    # §10.4/§8.4: history may contain a commit that WAS conflicted and was
    # resolved in place; it may never contain a published conflicted tree.
    [ -z "$(fleet_vcs_git_conflict_paths "$wren" "$(fleet_vcs_heads_local "$wren")")" ] ||
      fail "a materialized conflict path reached the published git tree"

    # --- §10.1: the canary gate blocks, and its liveness term is why ---
    # vireo joins the canary group, then publishes something new. wren must
    # WAIT: there is no canary evidence for that digest at any age.
    printf 'platform: macos\ngroups: [development, canary]\nhostname: vireo.invalid\nuser: claire\nskills:\n  ponytail-audit: enabled\n' \
      >"$vireo/hosts/vireo.yaml"
    runjj vireo "$cli" fleet-run --fast >/dev/null ||
      fail "vireo could not publish its canary membership"
    runjj_fleet_yaml "$vireo/fleet.yaml" '  ~/.codex/config.toml:
    keys:
      model: managed
  ~/.gitconfig:
    keys:
      user.name: managed'
    runjj vireo "$cli" fleet-run --fast >/dev/null ||
      fail "vireo could not publish the canary-gated item"
    runjj_out=$(runjj wren "$cli" fleet-run --fast) ||
      fail "wren's run failed while an item waited on the canary"
    case $runjj_out in
      *'no canary evidence'*) ;;
      *) fail "a non-canary host applied an item with no canary evidence: $runjj_out" ;;
    esac
    [ -z "$(fleet_applied_digest "$wren" wren 'config_files.~/.gitconfig')" ] ||
      fail "the canary gate let an unwitnessed item through"

    # --- §10.8: rollback is a signed revert through the ordinary gates ---
    runjj_before=$(yq -o=json -I=0 '.config_files' "$vireo/fleet.yaml")
    runjj_bad=$(fleet_vcs_heads_local "$vireo")
    runjj_out=$(runjj vireo "$cli" fleet-rollback 'config_files.~/.gitconfig') ||
      fail "fleet-rollback failed: $runjj_out"
    # The published head is the run'"'"'s own record commit; the revert sits under
    # it, which is §6 step 6'"'"'s order and not an accident.
    runjj_head=$(fleet_vcs_heads_local "$vireo")
    runjj_revert=
    for runjj_c in $(jj -R "$vireo" log -r "$runjj_bad..$runjj_head" \
      --no-graph -T 'commit_id ++ "\n"'); do
      if jj -R "$vireo" log -r "$runjj_c" --no-graph -T 'description' |
        grep -q '^roundhouse-reverts: '; then
        runjj_revert=$runjj_c
        break
      fi
    done
    [ -n "$runjj_revert" ] ||
      fail "no commit in the published range carries a roundhouse-reverts trailer"
    # …and it CONVERGED onto the MOVED remote. wren advanced main@origin at line
    # 307, so vireo's bare `fleet-rollback` pushed against a stale tracking ref
    # and hit jj's concurrent-move (stale-info) rejection — the routine race the
    # §6.1 fetch→converge→publish cycle absorbs. A bare publisher never fetched,
    # so fleet_vcs_publish fetches, reconciles the revert onto wren's head and
    # re-publishes ONCE (never a force). The proof it did not silently swallow
    # the rejection nor blindly force: local main matches main@origin, and the
    # revert is an ancestor of what actually reached the remote.
    [ "$(fleet_vcs_heads_local "$vireo")" = "$(fleet_vcs_head_origin "$vireo")" ] ||
      fail "the rollback did not converge onto the moved remote (main != main@origin)"
    [ -n "$(jj -R "$vireo" log -r "$runjj_revert & ::present(main@origin)" \
      --no-graph -T 'commit_id')" ] ||
      fail "the reverted change never reached the moved remote head after the concurrent move"
    # The content returns exactly, and the change id is NEW — which is the
    # measurement that makes the revert-signature predicate necessary.
    yq -e '.config_files["~/.gitconfig"] == null' "$vireo/fleet.yaml" >/dev/null ||
      fail "the revert did not restore the prior content: $runjj_before"
    # The revert reversed the LAYER and left this run'"'"'s evidence alone: a
    # whole-commit reverse would delete journal records peers already saw and
    # make the host disown what it installed (§10.3).
    grep -rhq 'outcome: alive' "$vireo/journal/vireo" ||
      fail "the rollback reversed the journal along with the layer edit"
    [ "$(jj -R "$vireo" log -r "$runjj_revert" --no-graph -T 'change_id')" != \
      "$(jj -R "$vireo" log -r "$runjj_bad" --no-graph -T 'change_id')" ] ||
      fail "the revert reused the reverted change's id"
    jj -R "$vireo" log -r "$runjj_revert" --no-graph -T 'description' |
      grep -q '^roundhouse-reverts: ' ||
      fail "the revert commit carries no roundhouse-reverts trailer"
    grep -rhq 'outcome: reverted' "$vireo/journal/vireo" ||
      fail "the rollback journaled no reverted record"

    # `--now` is the ONLY canary bypass in the design, so it is bound rather
    # than being a flag that turns a gate off: it is refused for anything that
    # is not a verified revert this host previously applied and withdrew.
    runjj_fleet_yaml "$vireo/fleet.yaml" '  ~/.codex/config.toml:
    keys:
      model: managed
  ~/.ssh/config:
    keys:
      Compression: managed'
    runjj vireo "$cli" fleet-run --fast >/dev/null ||
      fail "vireo could not publish the forward change"
    runjj_status=0
    runjj_out=$(runjj vireo "$cli" fleet-rollback 'config_files.~/.ssh/config' --now 2>&1) ||
      runjj_status=$?
    [ "$runjj_status" -eq 65 ] ||
      fail "--now accelerated a change this host never applied and withdrew (got $runjj_status)"
    case $runjj_out in
      *refused*) ;;
      *) fail "the --now refusal did not say what it refused: $runjj_out" ;;
    esac

    # --- §10.1: `satisfied` IS canary evidence; `held` still is not ---
    # THE BUG THIS REPRODUCES: an item in a category with no state-alignment
    # verb (B-3 — agents, mcp_servers, projects) can never produce an `applied`
    # record on ANY host. The canary gate accepted only `applied`, so every
    # non-canary host waited on evidence that could not exist, forever, while
    # the canary itself journaled the item as `held` — indistinguishable in an
    # audit from an item a gate refused.
    #
    # A new GROUP layer rather than another fleet.yaml rewrite: both hosts are
    # in `development`, wren has no copy of this file, so it propagates with no
    # contest and this fixture cannot be read as a conflict-resolution test.
    # `canary_wait_hours: 0` because the soak is not what is under test here —
    # tests/72-records.sh owns the wait, the withdrawal and the liveness term.
    mkdir -p "$vireo/groups"
    cat >"$vireo/groups/development.yaml" <<'YAML'
policy:
  canary_wait_hours: 0
mcp_servers:
  context7: enabled
YAML
    runjj vireo "$cli" fleet-run --fast >/dev/null ||
      fail "the canary could not publish the no-apply-path item"
    # The canary records it SATISFIED, not held: no-op-because-correct is a
    # different fact from no-op-because-blocked and the journal says which.
    grep -rh -A2 'item: mcp_servers.context7' "$vireo/journal/vireo" |
      grep -q 'outcome: satisfied' ||
      fail "the canary journaled no satisfied outcome for an item with no apply verb"
    ! grep -rh -A2 'item: mcp_servers.context7' "$vireo/journal/vireo" |
      grep -q 'outcome: held' ||
      fail "the canary still journaled held for an already-satisfied item"

    # The new zero-hour wait would let the same pass use fresh evidence.
    # A host-local refusal at that digest must take effect before the gate.
    runjj_lib wren fleet_run_verdict_write policy.canary_wait_hours \
      "$(fleet_item_digest "$(fleet_fold "$vireo" wren)" policy.canary_wait_hours)" \
      pending human hold
    runjj_out=$(runjj wren "$cli" fleet-run --fast) ||
      fail "the held canary policy run failed: $runjj_out"
    fleet_journal_entries "$wren" wren | jq -es '
      any(.[]; .item == "mcp_servers.context7" and .outcome == "held") and
      all(.[]; .item != "mcp_servers.context7" or .outcome != "satisfied")' >/dev/null ||
      fail "a held zero-hour wait released a downstream item: $runjj_out"
    runjj wren "$cli" fleet-review policy.canary_wait_hours pass approved >/dev/null
    runjj_out=$(runjj wren "$cli" fleet-run --fast) ||
      fail "wren's run failed on the satisfied item"
    case $runjj_out in
      *'wait  mcp_servers.context7'*)
        fail "the downstream host is still waiting on canary evidence that can never exist: $runjj_out"
        ;;
    esac
    grep -rh -A2 'item: mcp_servers.context7' "$wren/journal/wren" |
      grep -q 'outcome: satisfied' ||
      fail "the downstream host never converged the satisfied item"

    # …and the other half, which is what keeps this from being a false green:
    # a genuinely BLOCKED item on the canary still blocks downstream. The
    # standalone hook is held by §5.1.3's trust gate on every host, so its
    # journal record stays `held` and wren must keep waiting on it.
    grep -rh -A2 'item: hooks.commit-guard' "$vireo/journal/vireo" |
      grep -q 'outcome: held' ||
      fail "the blocked item stopped journaling held"
    case $runjj_out in
      *'wait  hooks.commit-guard'*) ;;
      *) fail "a downstream host stopped waiting on an item the canary could not apply: $runjj_out" ;;
    esac

    # --- §6.4: peers' record commits no longer defeat the floor ---
    # Settle vireo, then let wren publish a pass whose commit carries only
    # records (it is waiting on canary evidence, so it journals `held`).
    runjj vireo "$cli" fleet-run --fast >/dev/null ||
      fail "vireo could not settle before the floor probes"
    runjj vireo "$cli" fleet-run --fast >/dev/null ||
      fail "vireo could not settle before the floor probes"
    runjj_lib vireo fleet_run_poll_floor "$vireo" ||
      fail "vireo was not settled at the poll floor before the record-only probe"
    runjj_converged=$(cat "$rjj/vireo/store.run/converged")
    runjj_nudges="$rjj/nudges.log"
    : >"$runjj_nudges"
    SSH_COMMAND_LOG=$runjj_nudges runjj wren "$cli" fleet-run --fast >/dev/null ||
      fail "wren could not publish its record-only pass"
    # §6.1: a records-only publish nudges nobody — two hosts waiting on one
    # canary would otherwise nudge each other every pass for the whole wait.
    ! grep -q 'fleet-trigger' "$runjj_nudges" ||
      fail "a records-only publish nudged a peer"
    runjj_remote=$("$REAL_GIT" -C "$vireo" ls-remote origin refs/heads/main |
      awk '{ print $1; exit }')
    [ "$runjj_remote" != "$runjj_converged" ] ||
      fail "wren's pass published nothing, so the record-only probe proves nothing"
    # shellcheck disable=SC2046 # the desired-state roots, one pathspec each
    [ -z "$("$REAL_GIT" -C "$vireo" fetch --quiet --refmap= origin \
      "+refs/heads/main:refs/selfcheck/probe" 2>&1 && "$REAL_GIT" -C "$vireo" \
      diff --name-only "$runjj_converged" refs/selfcheck/probe -- \
      $(fleet_vcs_desired_roots))" ] ||
      fail "wren's probe commit touched desired state, so it is not record-only"
    runjj_origin_before=$(fleet_vcs_head_origin "$vireo")
    runjj_out=$(runjj vireo "$cli" fleet-run --fast) ||
      fail "vireo's run after a peer's record-only commit failed"
    case $runjj_out in
      *'record-only commit(s) on the remote'*'no convergence pass'*) ;;
      *) fail "a peer's record-only commit defeated the poll floor (§6.4): $runjj_out" ;;
    esac
    [ "$(fleet_vcs_head_origin "$vireo")" = "$runjj_origin_before" ] ||
      fail "the poll floor moved main@origin, dropping the skipped commits out of the next pass's §7.7 range"
    # §6.3: the same record-only commit IS work when it can end a silence.
    # Had vireo's last scan found wren silent, wren's journal in it is the
    # recovery that would otherwise leave the stale-host alert standing.
    runjj_live="$rjj/vireo/store.run/liveness.json"
    [ -s "$runjj_live" ] || fail "the converging pass recorded no stale-host scan state"
    cp "$runjj_live" "$runjj_live.saved"
    runjj_live_set() { jq -c "$1" "$runjj_live.saved" >"$runjj_live"; }
    runjj_live_set '.watch = ["wren"]'
    ! runjj_lib vireo fleet_run_poll_floor "$vireo" ||
      fail "the poll floor sat out a silent peer's record-only commit (its stale-host alert would outlive the recovery)"
    # A watched peer the new commits do not touch is not work…
    runjj_live_set '.watch = ["no-such-peer"]'
    runjj_lib vireo fleet_run_poll_floor "$vireo" ||
      fail "a watched peer with no new journal kept the poll floor open"
    # …and neither is time, until a heard peer ages out of the window.
    runjj_live_set '.due = 0'
    ! runjj_lib vireo fleet_run_poll_floor "$vireo" ||
      fail "the poll floor exited past a due stale-host scan (a peer could go stale unalerted)"
    mv "$runjj_live.saved" "$runjj_live"
    # A desired-state change from a peer DOES defeat it, and the next pass
    # converges on it.
    printf '# a peer edit to a shared layer\n' >>"$wren/groups/development.yaml"
    # The fixture ssh cannot reach a real peer, so an earlier nudge may have
    # parked vireo in the one-interval unreachable memo; clear it.
    rm -f "$rjj/wren/store.run/nudge-unreachable"
    runjj_wren_out=$(SSH_COMMAND_LOG=$runjj_nudges runjj wren "$cli" fleet-run --fast 2>&1) ||
      fail "wren could not publish its layer edit: $runjj_wren_out"
    grep -q 'rh-vireo.*fleet-trigger --fast' "$runjj_nudges" ||
      fail "a publish that changed desired state nudged nobody (nudges: $(cat "$runjj_nudges"); memo: $(cat "$rjj/wren/store.run/nudge-unreachable" 2>&1); pass: $(printf '%s\n' "$runjj_wren_out" | grep -v '^Working copy\|^Parent commit\|^Moved' | tail -15))"
    ! runjj_lib vireo fleet_run_poll_floor "$vireo" ||
      fail "the poll floor exited past a peer's layer edit"
    runjj vireo "$cli" fleet-run --fast >/dev/null ||
      fail "vireo could not converge on the peer's layer edit"
    grep -Fq '# a peer edit to a shared layer' "$vireo/groups/development.yaml" ||
      fail "vireo's pass did not converge on the peer's layer edit"
    runjj vireo "$cli" fleet-run --fast >/dev/null || :
    runjj_lib vireo fleet_run_poll_floor "$vireo" ||
      fail "vireo did not settle at the poll floor after converging"

    # A fetched head that does not descend from what this host converged on
    # is a re-root or a rollback: the full pass's archive check, never the
    # floor's to sit out. (Last, because it rewrites the shared remote.)
    runjj_orphan="$rjj/orphan"
    "$REAL_GIT" init -q -b main "$runjj_orphan"
    for runjj_root in $(fleet_vcs_desired_roots); do
      [ ! -e "$vireo/$runjj_root" ] || cp -R "$vireo/$runjj_root" "$runjj_orphan/"
    done
    "$REAL_GIT" -C "$runjj_orphan" add -A
    "$REAL_GIT" -C "$runjj_orphan" -c user.name=x -c user.email=x@example.invalid \
      -c commit.gpgsign=false commit -qm 'unrelated history'
    # Same desired state, so only the ancestry check can refuse it.
    [ "$(fleet_vcs_desired_digest "$runjj_orphan" HEAD)" = \
      "$(cat "$rjj/vireo/store.run/converged-desired")" ] ||
      fail "the unrelated head differs in desired state, so it does not isolate the ancestry check"
    "$REAL_GIT" -C "$runjj_orphan" push -q --force "$rjj/remote.git" main:main ||
      fail "could not stage an unrelated remote head"
    ! runjj_lib vireo fleet_run_poll_floor "$vireo" ||
      fail "the poll floor exited on a remote head that does not descend from the converged one"

    printf 'real-jj: OK (poll floor states incl. record-only peers, propagate and apply, hooks held, rule-4 resolution, canary gate, satisfied-is-evidence, revert and --now binding)\n'
  ) || fail "real-jj run block failed (see the FAIL: real-jj: line above)"
fi

# --- the P0 scenarios: one block and one OK line each -------------------------
# Each builds its own fresh one-host fleet, so none depends on the order above
# or on another's leftovers, and a sibling change to one scenario touches only
# its own block.
p0jj_setup() {
  # p0jj_setup NAME — a fresh fleet of one host (vireo) under
  # $runjj_root/p0-NAME with a private remote, a verified posture, the fleet
  # and host layers the scenarios read, and its first run published. Defines
  # the helpers the scenarios use: runjj, runjj_lib; sets rjj and vireo.
  mkdir -p "$tmp/ssh-stub-only" && ln -sf "$tmp/bin/ssh" "$tmp/ssh-stub-only/ssh"
  PATH="$tmp/ssh-stub-only:$(dirname "$real_jj"):$(dirname "$real_yq"):$PATH"
  export PATH
  # shellcheck source=/dev/null
  ROUNDHOUSE_LIB_ONLY=1 . "$cli"
  rjj="$runjj_root/p0-$1"
  mkdir -p "$rjj"
  cat >"$rjj/jj-config.toml" <<'TOML'
[user]
name = "roundhouse selfcheck"
email = "roundhouse-selfcheck@example.invalid"
[ui]
paginate = "never"
editor = "true"
TOML
  export JJ_CONFIG="$rjj/jj-config.toml"
  export XDG_CONFIG_HOME="$rjj/xdg"
  export HOME="$rjj/home"
  mkdir -p "$HOME"
  rjj_key vireo
  rjj_krl seed.krl
  "$REAL_GIT" init -q --bare -b main "$rjj/remote.git"
  runjj() {
    runjj_host=$1
    shift
    env ROUNDHOUSE_FLEET_STORE="$rjj/$runjj_host/store" \
      ROUNDHOUSE_FLEET_SIGNING_KEY="$rjj/$runjj_host-key" \
      ROUNDHOUSE_SELFTEST=1 ROUNDHOUSE_TRUST_ROOT="$rjj/$runjj_host" \
      "$@"
  }
  runjj_lib() {
    runjj_host=$1
    shift
    env ROUNDHOUSE_FLEET_STORE="$rjj/$runjj_host/store" \
      ROUNDHOUSE_FLEET_SIGNING_KEY="$rjj/$runjj_host-key" \
      ROUNDHOUSE_SELFTEST=1 ROUNDHOUSE_TRUST_ROOT="$rjj/$runjj_host" \
      bash -c 'ROUNDHOUSE_LIB_ONLY=1 . "$0"; shift; "$@"' "$cli" -- "$@"
  }
  mkdir -p "$rjj/vireo"
  printf 'name: vireo\ndomain: fleet.example.invalid\n' >"$rjj/vireo/identity.yaml"
  runjj vireo "$cli" fleet-init >/dev/null || fail "fleet-init failed on vireo"
  vireo="$rjj/vireo/store"
  jj -R "$vireo" git remote add origin "$rjj/remote.git" >/dev/null
  runjj vireo "$cli" fleet-enroll >/dev/null || fail "fleet-enroll failed on vireo"
  env ROUNDHOUSE_SELFTEST=1 \
    ROUNDHOUSE_FLEET_VISIBILITY_PROBE='printf "Permission denied (publickey)\n" >&2; exit 128' \
    ROUNDHOUSE_FLEET_STORE="$vireo" "$cli" fleet-verify-remote >/dev/null ||
    fail "fleet-verify-remote did not accept an authentication refusal as private"
  mkdir -p "$vireo/hosts" "$vireo/groups"
  cat >"$vireo/fleet.yaml" <<'YAML'
policy:
  canary_wait_hours: 0
config_files:
  ~/.claude/settings.json:
    keys:
      env.DISABLE_TELEMETRY: managed
YAML
  printf 'platform: macos\ngroups: [development, canary]\nhostname: vireo.invalid\nuser: claire\n' \
    >"$vireo/hosts/vireo.yaml"
  runjj vireo "$cli" fleet-run --fast >/dev/null ||
    fail "the first fleet-run on the $1 fleet failed"
}

p0jj_block() {
  # p0jj_block NAME SCENARIO-FUNCTION OK-TEXT — one scenario, in its own
  # subshell over its own fleet, with its own OK line.
  (
    set -eu
    fail() {
      printf 'FAIL: real-jj: %s\n' "$*" >&2
      exit 1
    }
    p0jj_setup "$1"
    "$2"
    printf 'real-jj: OK (%s)\n' "$3"
  ) || fail "real-jj $1 block failed (see the FAIL: real-jj: line above)"
}

p0jj_tombstone() {
  # --- §3.4: a tombstone uninstalls, inside the cap, and then goes quiet ---
  # The scalar form, which the fold knocks out: it reaches the run only
  # through the tombstone read, and the installed record names its one
  # marketplace. Disabled, so the live-session deferral does not apply.
  mkdir -p "$HOME/.claude/plugins"
  printf '{"version":2,"plugins":{"retired@test-market":[{"scope":"user","version":"1.0.0"}]}}\n' \
    >"$HOME/.claude/plugins/installed_plugins.json"
  printf '{"retired@test-market":false}\n' >"$rjj/plugin-enabled.json"
  : >"$rjj/plugin-actions"
  runjj_dev_group() {
    cat >"$vireo/groups/development.yaml" <<YAML
policy:
  canary_wait_hours: 0
  max_removals_per_run: $1
  max_removal_fraction: 1
mcp_servers:
  context7: enabled
plugins:
  retired: absent
YAML
  }
  runjj_tomb_run() {
    runjj vireo env CLAUDE_CONFIG_DIR="$HOME/.claude" \
      CLAUDE_PLUGIN_ENABLED_FILE="$rjj/plugin-enabled.json" \
      CLAUDE_PLUGIN_ACTION_LOG="$rjj/plugin-actions" "$cli" fleet-run --fast
  }
  runjj_tomb_count() {
    grep -rh -A2 'item: plugins.retired' "$vireo/journal/vireo" 2>/dev/null |
      grep -c 'outcome:' || true
  }
  # Over the cap, the uninstall is a removal like any other and holds.
  runjj_dev_group 0
  runjj_out=$(runjj_tomb_run) || fail "the capped tombstone run failed: $runjj_out"
  case $runjj_out in
    *'hold  plugins.retired — the removal set is over the cap'*) ;;
    *) fail "a tombstone uninstall was not counted toward the removal cap: $runjj_out" ;;
  esac
  jq -e '.plugins["retired@test-market"]' "$HOME/.claude/plugins/installed_plugins.json" \
    >/dev/null || fail "a capped tombstone uninstalled anyway"
  [ -f "$vireo/alerts/vireo/removal-cap.yaml" ] ||
    fail "the capped run raised no removal-cap alert"
  runjj_dev_group 5
  # A permissive cap under review cannot authorize either kind of removal.
  fleet_applied_record "$vireo" vireo packages.gone old
  fleet_applied_record "$vireo" vireo plugins.retired installed
  runjj vireo "$cli" fleet-review policy.max_removals_per_run hold pending >/dev/null
  runjj_still_owned() {
    [ "$(fleet_applied_digest "$vireo" vireo packages.gone)" = old ] &&
      [ "$(fleet_applied_digest "$vireo" vireo plugins.retired)" = installed ] &&
      ! grep -q '^uninstall ' "$rjj/plugin-actions" ||
      fail "$1 allowed a prune or a tombstone uninstall: $runjj_out"
  }
  runjj_out=$(runjj_tomb_run) || fail "the held policy run failed: $runjj_out"
  runjj_still_owned 'a held removal policy'
  runjj vireo "$cli" fleet-review policy.max_removals_per_run pass approved >/dev/null

  # A failed fetch still permits local convergence, never disposal of owned items.
  mv "$rjj/remote.git" "$rjj/remote.away"
  runjj_out=$(runjj_tomb_run) || fail "the offline run failed: $runjj_out"
  mv "$rjj/remote.away" "$rjj/remote.git"
  case $runjj_out in
    *'converged from last known'*) ;;
    *) fail "the offline run did not exercise failed fetch: $runjj_out" ;;
  esac
  runjj_still_owned 'a failed fetch'
  runjj_alive_count() {
    grep -rh 'outcome: alive' "$vireo/journal/vireo" 2>/dev/null | grep -c . || true
  }
  runjj_alive_before=$(runjj_alive_count)
  runjj_out=$(runjj_tomb_run) || fail "the tombstone run failed: $runjj_out"
  case $runjj_out in
    *'applied plugins.retired (uninstalled)'*) ;;
    *) fail "the tombstone did not uninstall the plugin: $runjj_out" ;;
  esac
  # A pass whose only change is a tombstone APPLIED something, and publishes
  # the heartbeat that evidence owes (a canary's downstream waits on it).
  [ "$(runjj_alive_count)" -gt "$runjj_alive_before" ] ||
    fail "a pass whose only change was a tombstone published no heartbeat"
  grep -Fqx 'uninstall retired@test-market' "$rjj/plugin-actions" ||
    fail "the tombstone did not go through claude plugin uninstall"
  [ -z "$(fleet_applied_digest "$vireo" vireo packages.gone)" ] ||
    fail "the online pass did not resume pruning"
  # The cap no longer holds anything, so its CONDITION alert is cleared.
  [ ! -e "$vireo/alerts/vireo/removal-cap.yaml" ] ||
    fail "the removal-cap alert outlived its condition"
  ! jq -e '.plugins["retired@test-market"]' \
    "$HOME/.claude/plugins/installed_plugins.json" >/dev/null ||
    fail "the uninstalled plugin is still recorded as installed"
  grep -rh -A2 'item: plugins.retired' "$vireo/journal/vireo" |
    grep -q 'outcome: applied' || fail "the uninstall journaled no applied record"
  [ -z "$(fleet_applied_digest "$vireo" vireo plugins.retired)" ] ||
    fail "a tombstone was recorded as owned in applied/"
  # Converged: the next working pass says nothing more about it.
  runjj_tomb_before=$(runjj_tomb_count)
  printf '# another edit\n' >>"$vireo/fleet.yaml"
  runjj_tomb_run >/dev/null || fail "the pass after the uninstall failed"
  [ "$(runjj_tomb_count)" = "$runjj_tomb_before" ] ||
    fail "a converged tombstone journaled again on the next pass"
}

p0jj_takeover() {
  # --- §6.3: a dead holder's lock is taken over by the next run ---
  # The wedge itself: a lock a dead pre-nonce run left behind, aged far past
  # the stale threshold. The age check used to run first and refuse it
  # forever; the holder check runs first now.
  runjj_lock="$rjj/vireo/store.lock"
  sleep 1 &
  runjj_dead=$!
  wait "$runjj_dead" 2>/dev/null || :
  mkdir -p "$runjj_lock"
  printf '{"host":"vireo","pid":%s,"started_at":"2000-01-01T00:00:00Z"}\n' \
    "$runjj_dead" >"$runjj_lock/meta.json"
  runjj_out=$(runjj vireo "$cli" fleet-run --fast 2>&1) ||
    fail "a run refused a lock whose holder is dead: $runjj_out"
  case $runjj_out in
    *'took over the run lock'*) ;;
    *) fail "the takeover was not reported: $runjj_out" ;;
  esac
  [ ! -d "$runjj_lock" ] ||
    fail "the run did not release the lock it took over"
  jj -R "$vireo" file list -r "$(fleet_vcs_heads_local "$vireo")" \
    -T 'path ++ "\n"' | grep -qx 'alerts/vireo/lock-takeover.yaml' ||
    fail "the takeover alert was not published"
}

p0jj_compaction() {
  # --- §6.4: the one-time alert compaction, published ---
  runjj_alerts="$vireo/alerts/vireo"
  mkdir -p "$runjj_alerts"
  for runjj_n in $(seq 1 40); do
    printf 'kind: integrity\nhost: vireo\nitems: [plugins.p%s]\ndetail: held %s\nat: "2026-08-%02dT00:00:00Z"\n' \
      "$((runjj_n % 4))" "$runjj_n" "$((runjj_n % 28 + 1))" \
      >"$runjj_alerts/202608$(printf %02d $((runjj_n % 28 + 1)))T00$(printf %02d "$runjj_n")-integrity-p$runjj_n.yaml"
  done
  runjj vireo "$cli" fleet-run --fast >/dev/null ||
    fail "vireo could not publish the stamped alert fixture"
  # Refused while the working copy carries an edit that is not a record.
  printf '# an unpublished layer edit\n' >>"$vireo/fleet.yaml"
  runjj_status=0
  runjj_out=$(runjj vireo "$cli" fleet-compact-alerts 2>&1) || runjj_status=$?
  [ "$runjj_status" -eq 65 ] ||
    fail "compaction published over an operator's unpublished layer edit (got $runjj_status): $runjj_out"
  runjj vireo "$cli" fleet-run --fast >/dev/null ||
    fail "vireo could not publish the pending layer edit"
  runjj_out=$(runjj vireo "$cli" fleet-compact-alerts) ||
    fail "fleet-compact-alerts failed: $runjj_out"
  case $runjj_out in
    *'published the compaction'*) ;;
    *) fail "the compaction did not publish: $runjj_out" ;;
  esac
  [ "$(fleet_vcs_heads_local "$vireo")" = "$(fleet_vcs_head_origin "$vireo")" ] ||
    fail "the compaction is not on the remote"
  runjj_tree=$(jj -R "$vireo" file list -r "$(fleet_vcs_head_origin "$vireo")" \
    -T 'path ++ "\n"')
  ! printf '%s\n' "$runjj_tree" | grep -Eq '^alerts/vireo/[0-9]{8}T[0-9]{4}-' ||
    fail "stamped alert files survived the published compaction"
  [ "$(printf '%s\n' "$runjj_tree" | grep -c '^alerts/vireo/integrity--plugins\.p')" -eq 4 ] ||
    fail "the compaction did not leave one keyed file per (kind, item)"
  [ -z "$(jj -R "$vireo" log -r @ --no-graph -T 'if(empty,"","dirty")')" ] ||
    fail "the compaction did not leave @ an empty child of main"
  runjj_out=$(runjj vireo "$cli" fleet-compact-alerts) ||
    fail "a second compaction failed: $runjj_out"
  case $runjj_out in
    *'nothing to publish'*) ;;
    *) fail "a second compaction was not a no-op: $runjj_out" ;;
  esac
}

p0jj_disown() {
  # --- §8.2 P0: fleet-disown releases host-only ownership without a prune ---
  runjj_hostonly='config_files.~/.hostonly'
  # A tombstone the disown dry run can name (see below), in a shared layer.
  mkdir -p "$vireo/groups"
  printf 'plugins:\n  retired: absent\n' >"$vireo/groups/development.yaml"
  runjj_outcomes() {
    for runjj_day in "$vireo/journal/vireo"/*.yaml; do
      FLEET_ITEM=$1 yq -r '.[] | select(.item == strenv(FLEET_ITEM)) | .outcome' \
        "$runjj_day"
    done
  }
  printf 'platform: macos\ngroups: [development, canary]\nhostname: vireo.invalid\nuser: claire\nskills:\n  ponytail-audit: enabled\nconfig_files:\n  ~/.hostonly:\n    keys:\n      a: managed\n' \
    >"$vireo/hosts/vireo.yaml"
  runjj vireo "$cli" fleet-run --fast >/dev/null ||
    fail "vireo could not apply its host-only item"
  [ -n "$(fleet_applied_digest "$vireo" vireo "$runjj_hostonly")" ] ||
    fail "the host-only fixture item was never owned"
  runjj_out=$(runjj vireo "$cli" fleet-disown --host-only --dry-run) ||
    fail "fleet-disown --dry-run failed: $runjj_out"
  case $runjj_out in
    *"disown $runjj_hostonly "*) ;;
    *) fail "the dry run did not select the host-only item: $runjj_out" ;;
  esac
  case $runjj_out in
    *'disown config_files.~/.claude/settings.json'*)
      fail "the dry run selected an item the fleet layer asks for: $runjj_out" ;;
  esac
  [ -n "$(fleet_applied_digest "$vireo" vireo "$runjj_hostonly")" ] ||
    fail "a dry-run disown changed applied/"
  # An owned item that is TOMBSTONED is not left installed: the dry run says
  # its tombstone will uninstall it.
  fleet_applied_record "$vireo" vireo plugins.retired d-retired
  runjj_out=$(runjj vireo "$cli" fleet-disown --dry-run plugins.retired) ||
    fail "the tombstoned disown dry run failed: $runjj_out"
  case $runjj_out in
    *'will be uninstalled by its tombstone'*) ;;
    *) fail "the dry run did not say a tombstoned item will be uninstalled: $runjj_out" ;;
  esac
  fleet_applied_forget "$vireo" vireo plugins.retired
  runjj_status=0
  runjj vireo "$cli" fleet-disown plugins.never-owned >/dev/null 2>&1 ||
    runjj_status=$?
  [ "$runjj_status" -eq 65 ] ||
    fail "disowning an item this host does not own was not refused (got $runjj_status)"
  runjj_out=$(runjj vireo "$cli" fleet-disown --host-only) ||
    fail "fleet-disown failed: $runjj_out"
  case $runjj_out in
    *'published the disown'*) ;;
    *) fail "the disown did not publish: $runjj_out" ;;
  esac
  [ -z "$(fleet_applied_digest "$vireo" vireo "$runjj_hostonly")" ] ||
    fail "the disowned item is still owned"
  [ -n "$(fleet_applied_digest "$vireo" vireo 'config_files.~/.claude/settings.json')" ] ||
    fail "the disown released an item the fleet layer still asks for"
  runjj_outcomes "$runjj_hostonly" | grep -qx disowned ||
    fail "the disown journaled no disowned record"
  [ "$(fleet_vcs_heads_local "$vireo")" = "$(fleet_vcs_head_origin "$vireo")" ] ||
    fail "the disown is not on the remote"
  # Retiring the host layer now changes nothing: no prune, no `reverted`.
  printf 'platform: macos\ngroups: [development, canary]\nhostname: vireo.invalid\nuser: claire\nskills:\n  ponytail-audit: enabled\n' \
    >"$vireo/hosts/vireo.yaml"
  runjj_out=$(runjj vireo "$cli" fleet-run --fast) ||
    fail "the run after retiring the host-only item failed: $runjj_out"
  case $runjj_out in
    *"prune $runjj_hostonly"*) fail "a disowned item was pruned: $runjj_out" ;;
  esac
  ! runjj_outcomes "$runjj_hostonly" | grep -qx reverted ||
    fail "a disowned item was journaled reverted"
}

p0jj_publication() {
  # Even a full pass must leave the malformed host layer for the operator.
  # Check the actual bare remote as well as both local bookmark views.
  runjj_main=$(fleet_vcs_heads_local "$vireo")
  runjj_layer="$vireo/hosts/vireo.yaml"
  cp "$runjj_layer" "$rjj/good"
  printf 'packages: [unfinished\n' >"$rjj/broken"
  cp "$rjj/broken" "$runjj_layer"
  runjj_out=$(runjj vireo "$cli" fleet-run --full 2>&1) ||
    fail "fallback to the last good main failed: $runjj_out"
  assert_contains "$runjj_out" 'converged from the last good main; publication held'
  cmp -s "$rjj/broken" "$runjj_layer" || fail "fallback rewrote the broken layer"
  grep -q 'hosts/vireo.yaml' "$vireo/alerts/vireo/layer-parse.yaml" ||
    fail "fallback did not keep a local parse alert"
  [ "$(fleet_vcs_heads_local "$vireo")" = "$runjj_main" ] &&
    [ "$(fleet_vcs_head_origin "$vireo")" = "$runjj_main" ] &&
    [ "$("$REAL_GIT" -C "$rjj/remote.git" rev-parse refs/heads/main)" = "$runjj_main" ] ||
    fail "fallback promoted or published a malformed layer"
  cp "$rjj/good" "$runjj_layer"
  printf '# repaired\n' >>"$runjj_layer"
  runjj vireo "$cli" fleet-run --fast >/dev/null || fail "the repaired edit did not publish"
  "$REAL_GIT" -C "$rjj/remote.git" show main:hosts/vireo.yaml | grep -qx '# repaired' ||
    fail "the remote lacks the repaired edit"
  [ ! -e "$vireo/alerts/vireo/layer-parse.yaml" ] || fail "the parse alert did not clear"

  # jj 0.48 accepts this sideways move. Refuse it even when the candidate
  # would be a fast-forward of origin but would drop a local-only commit.
  runjj_origin=$(fleet_vcs_head_origin "$vireo")
  jj -R "$vireo" new "$runjj_origin" -m 'local only' >/dev/null
  jj -R "$vireo" bookmark set main -r @ >/dev/null
  runjj_main=$(fleet_vcs_heads_local "$vireo")
  jj -R "$vireo" new "$runjj_main-" >/dev/null
  printf 'orphan: probe\n' >"$vireo/orphan-probe.yaml"
  runjj_status=0
  runjj_out=$(runjj_lib vireo fleet_run_publish "$vireo" vireo interactive/human \
    'a publish from a stale head' 'orphan-probe' 'stale-head probe' 2>&1) ||
    runjj_status=$?
  [ "$runjj_status" -eq 65 ] ||
    fail "a sideways move did not fail with 65 (got $runjj_status): $runjj_out"
  case $runjj_out in
    *'could not move main to the new commit'*'nothing published'*) ;;
    *) fail "a refused bookmark move was not reported: $runjj_out" ;;
  esac
  [ "$(fleet_vcs_heads_local "$vireo")" = "$runjj_main" ] ||
    fail "main moved although the publish failed"
  [ "$(fleet_vcs_head_origin "$vireo")" = "$runjj_origin" ] ||
    fail "the remote moved although the publish failed"
  [ -f "$vireo/orphan-probe.yaml" ] || fail "the refused edit was lost"

  # The sponsor and the recipient must both preserve unpublished main.
  jj -R "$vireo" new "$runjj_origin" >/dev/null
  printf '# sibling roster edit\n' >>"$vireo/trust/signers.yaml"
  runjj_status=0
  runjj_out=$(runjj_lib vireo fleet_enroll_commit "$vireo" vireo 'sibling roster edit' \
    2>"$rjj/roster-err") || runjj_status=$?
  [ "$runjj_status" -eq 65 ] && [ -z "$runjj_out" ] &&
    grep -q 'could not move main' "$rjj/roster-err" &&
    [ "$(fleet_vcs_heads_local "$vireo")" = "$runjj_main" ] &&
    grep -qx '# sibling roster edit' "$vireo/trust/signers.yaml" ||
    fail "a sibling roster edit displaced local main or reported success"
  runjj_status=0
  runjj_lib vireo fleet_enroll_seed_main "$vireo" "$runjj_origin" 2>"$rjj/seed-err" ||
    runjj_status=$?
  [ "$runjj_status" -eq 70 ] && [ "$(fleet_vcs_heads_local "$vireo")" = "$runjj_main" ] &&
    grep -qx '# sibling roster edit' "$vireo/trust/signers.yaml" ||
    fail "re-enrollment reset local main or replaced the working copy"

  # Even a descendant of both tips is unsafe if the push would send a
  # different commit by bookmark name.
  jj -R "$vireo" new "$runjj_main" -m 'unbookmarked' >/dev/null
  runjj_candidate=$(jj -R "$vireo" log -r @ --no-graph -T commit_id)
  runjj_status=0
  runjj_lib vireo fleet_vcs_publish "$vireo" "$runjj_candidate" 2>"$rjj/publish-err" ||
    runjj_status=$?
  [ "$runjj_status" -eq 65 ] || fail "a different bookmark tip passed the publish guard"
  # A failed ancestry query can still have written a plausible answer.
  (
    jj() { printf '%s\n' "$runjj_candidate"; return 1; }
    ! fleet_vcs_main_ancestry "$vireo" "$runjj_candidate" advance
  ) || fail "a failed jj read was accepted as proof of ancestry"

  # Conversely, a local fast-forward off an old main must not drop origin.
  jj -R "$vireo" bookmark set main --allow-backwards -r "$runjj_origin-" >/dev/null
  runjj_base=$(fleet_vcs_heads_local "$vireo")
  jj -R "$vireo" new "$runjj_base" >/dev/null
  printf 'stale: true\n' >"$vireo/stale.yaml"
  runjj_status=0
  runjj_lib vireo fleet_run_publish "$vireo" vireo interactive/human stale - \
    2>"$rjj/publish-err" || runjj_status=$?
  [ "$runjj_status" -eq 65 ] && [ "$(fleet_vcs_heads_local "$vireo")" = "$runjj_base" ] ||
    fail "a local fast-forward dropping main@origin moved the bookmark"
  runjj_status=0
  runjj_lib vireo fleet_vcs_publish "$vireo" "$runjj_base" 2>"$rjj/publish-err" ||
    runjj_status=$?
  [ "$runjj_status" -eq 65 ] || fail "a rewind passed the direct publish guard"
  [ "$("$REAL_GIT" -C "$rjj/remote.git" rev-parse refs/heads/main)" = "$runjj_origin" ] ||
    fail "a refused publication moved the bare remote"
}

p0jj_prune_seeded() {
  prune_host=$(runjj_lib vireo fleet_host_name)
  prune_host_file="$vireo/hosts/$prune_host.yaml"
  prune_applied=$(fleet_applied_path "$vireo" "$prune_host")
  prune_config="$rjj/prune-config.json"
  prune_snapshot="$rjj/prune-snapshot.jsonl"
  prune_main=$(fleet_vcs_heads_local "$vireo")
  prune_at=$(fleet_now)
  mkdir -p "$vireo/hosts/$prune_host" "$vireo/os" "$vireo/definitions" "$rjj/no-package-manager"
  cat >"$rjj/no-package-manager/brew" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >>"$ROUNDHOUSE_TEST_PRUNE_PACKAGE_CALLS"
exit 99
STUB
  chmod +x "$rjj/no-package-manager/brew"
  PATH="$rjj/no-package-manager:$PATH"
  ROUNDHOUSE_TEST_PRUNE_PACKAGE_CALLS="$rjj/package-manager-called"
  export PATH ROUNDHOUSE_TEST_PRUNE_PACKAGE_CALLS
  jq -cn --arg host "$prune_host" '
    {version:1,machines:{($host):{platform:"macos",transport:"local",package_managers:["homebrew"]}}}
  ' >"$prune_config"
  # Keep the baseline config item desired alongside the packages.
  cat >"$vireo/fleet.yaml" <<'YAML'
policy:
  canary_wait_hours: 0
  max_removals_per_run: 100
  max_removal_fraction: 1
packages:
  shared-fleet: enabled
config_files:
  ~/.claude/settings.json:
    keys:
      env.DISABLE_TELEMETRY: managed
YAML
  printf 'packages:\n  shared-group: enabled\n' >"$vireo/groups/development.yaml"
  printf 'packages:\n  shared-os: enabled\n' >"$vireo/os/macos.yaml"
  printf 'packages:\n  split-only: enabled\n' >"$vireo/hosts/$prune_host/split.yaml"
  printf 'platform: macos\npackages:\n  dependency-1: enabled\n' >"$vireo/hosts/wren.yaml"
  printf 'items: {}\n' >"$vireo/applied/wren.yaml"
  mkdir -p "$vireo/journal/wren"
  printf '[]\n' >"$vireo/journal/wren/2001-02-01.yaml"
  printf 'packages: {}\n' >"$vireo/definitions/packages.yaml"
  cat >"$prune_host_file" <<'YAML'
platform: macos
groups: [development, canary]
package_managers: [homebrew]
packages:
  shared-fleet: enabled
  shared-group: enabled
  shared-os: enabled
  split-only: enabled
  unowned: enabled
  manual-present: enabled
  mixed-manual: enabled
  mixed-unknown: enabled
  unknown-null: enabled
  unknown-key: enabled
  uninstalled: enabled
  npm-only: enabled
  fnm-only: enabled
  disabled-form: disabled
  pinned-form: {version: v1}
  absent-form: absent
  "wild*card": enabled
  wildXcard: enabled
YAML
  for prune_idx in $(seq 1 101); do
    printf '  dependency-%s: enabled\n' "$prune_idx"
  done >>"$prune_host_file"
  # More than the cap's absolute term, plus shared, split-only and unowned
  # candidates. Construct applied in one batch to keep the test fast.
  prune_owned=$(jq -cn '
    [range(1;102) | "dependency-\(.)"] + ["shared-fleet","shared-group","shared-os","split-only","mixed-manual"]')
  fleet_record_write "$prune_applied" \
    "$(fleet_record_read "$prune_applied" '{}' | jq -c --argjson owned "$prune_owned" --arg at "$prune_at" '
      reduce $owned[] as $name (.;
        .items["packages."+$name] = {digest:("digest-"+$name),at:$at})
    ')"
  fleet_journal_append "$vireo" "$prune_host" \
    "$(jq -cn --arg at "$prune_at" '
      {item:"packages.mixed-manual",digest:"digest-mixed-manual",outcome:"applied",at:$at}
    ')"
  prune_state=$(fleet_journal_state_path "$vireo")
  mkdir -p "$(dirname "$prune_state")"
  printf 'packages.%s\037digest-%s\037applied\037%s\037\n' \
    dependency-1 dependency-1 "$prune_at" mixed-manual mixed-manual "$prune_at" >"$prune_state"
  jq -cn '
    def package($name;$manual): {kind:"package",status:"present",data:{name:$name,manual:$manual}};
    (range(1;102) | package("dependency-\(.)";false)),
    (["shared-fleet","shared-group","shared-os","split-only","unowned","mixed-manual",
      "mixed-unknown","unknown-key","disabled-form","pinned-form","absent-form",
      "wild*card"][] | package(.;false)),
    package("manual-present";true),
    package("wildXcard";true),
    package("mixed-manual";true),
    package("mixed-unknown";null),
    package("unknown-null";null),
    (package("unknown-key";null) | del(.data.manual)),
    (package("uninstalled";false) | .status = "absent"),
    (package("dependency-1";true) | .status = "absent"),
    (package("npm-only";false) | .id = "npm:npm-only"),
    (package("fnm-only";false) | .data.manager = "fnm")
  ' >"$prune_snapshot"

  prune_cli() {
    runjj vireo env ROUNDHOUSE_CONFIG="$prune_config" \
      ROUNDHOUSE_SEED_SNAPSHOT="$prune_snapshot" "$cli" "$@"
  }
  prune_checksums() (
    cd "$vireo" || exit 1
    find . \( -name .jj -o -name .git \) -prune -o -type f -print | LC_ALL=C sort |
      while IFS= read -r prune_file; do shasum "$prune_file"; done
  )
  prune_unrelated() {
    awk -v host="$prune_host" '
      $2 != "./hosts/"host".yaml" && $2 != "./applied/"host".yaml" &&
        index($2, "./journal/"host"/") != 1
    ' "$1"
  }
  prune_checksums >"$rjj/before-prune"
  prune_lock="$vireo.lock"
  sleep 300 &
  prune_holder=$!
  runjj_lib vireo fleet_lock_acquire "$prune_lock" "$prune_holder"
  prune_preview_status=0
  prune_out=$(prune_cli fleet-prune-seeded 2>&1) || prune_preview_status=$?
  prune_status=0
  prune_cli fleet-prune-seeded --apply >"$rjj/prune.err" 2>&1 || prune_status=$?
  kill "$prune_holder" 2>/dev/null || :
  wait "$prune_holder" 2>/dev/null || :
  rm -rf "$prune_lock"
  [ "$prune_preview_status" -eq 0 ] ||
    fail "fleet-prune-seeded preview waited for the run lock: $prune_out"
  [ "$prune_status" -eq 75 ] ||
    fail "fleet-prune-seeded --apply accepted a live run lock (exit $prune_status): $(cat "$rjj/prune.err")"
  for prune_count in 'host entries: 119' 'candidates: 107' 'kept as manual: 3' \
    'kept as unknown: 6' 'kept as not-the-seeded-form: 3' 'wanted by shared layers: 3' \
    'applied records to forget: 101'; do
    printf '%s\n' "$prune_out" | grep -Fq "$prune_count" ||
      fail "fleet-prune-seeded preview omitted $prune_count: $prune_out"
  done
  case $prune_out in
    *dependency-1*|*shared-group*|*mixed-manual*) fail "the default preview printed package names: $prune_out" ;;
  esac
  prune_out=$(prune_cli fleet-prune-seeded --list) ||
    fail "fleet-prune-seeded --list failed: $prune_out"
  assert_contains "$prune_out" dependency-101
  assert_contains "$prune_out" shared-group
  prune_out=$(runjj vireo env ROUNDHOUSE_CONFIG="$prune_config" PRUNE_FIXTURE="$prune_snapshot" \
    bash -c 'set -eu
      ROUNDHOUSE_LIB_ONLY=1 . "$0"
      collect_command() {
        [ "$#" -eq 6 ] && [ "$1 $3 $4 $5" = "--target --section packages --output" ] &&
          [ "$2" = "$(fleet_host_name)" ] || return 64
        cp "$PRUNE_FIXTURE" "$6" || return 1
        return 2
      }
      fleet_prune_seeded_command' "$cli") ||
    fail "fleet-prune-seeded refused usable records from a partial collection: $prune_out"
  assert_contains "$prune_out" 'candidates: 107'
  prune_checksums >"$rjj/after-prune"
  cmp -s "$rjj/before-prune" "$rjj/after-prune" ||
    fail "preview, list or lock refusal changed the working copy"

  cp "$prune_config" "$rjj/default-prune-config.json"
  jq --arg host "$prune_host" '.machines[$host].seed_scope = "all"' \
    "$rjj/default-prune-config.json" >"$prune_config"
  prune_status=0
  prune_out=$(prune_cli fleet-prune-seeded --apply 2>&1) || prune_status=$?
  [ "$prune_status" -eq 64 ] ||
    fail "fleet-prune-seeded accepted seed_scope all (exit $prune_status): $prune_out"
  assert_contains "$prune_out" seed_scope
  mv "$rjj/default-prune-config.json" "$prune_config"
  mv "$prune_snapshot" "$rjj/saved-prune-snapshot.jsonl"
  prune_status=0
  prune_out=$(prune_cli fleet-prune-seeded --apply 2>&1) || prune_status=$?
  [ "$prune_status" -eq 65 ] ||
    fail "fleet-prune-seeded accepted a missing snapshot (exit $prune_status): $prune_out"
  mv "$rjj/saved-prune-snapshot.jsonl" "$prune_snapshot"
  prune_checksums >"$rjj/after-prune"
  cmp -s "$rjj/before-prune" "$rjj/after-prune" ||
    fail "seed_scope or snapshot refusal changed the working copy"

  cp "$prune_host_file" "$rjj/seeded-host.yaml"
  printf 'packages: [broken\n' >"$prune_host_file"
  prune_checksums >"$rjj/malformed-prune"
  prune_status=0
  prune_out=$(prune_cli fleet-prune-seeded --apply 2>&1) || prune_status=$?
  [ "$prune_status" -eq 65 ] ||
    fail "fleet-prune-seeded accepted malformed host YAML (exit $prune_status): $prune_out"
  prune_checksums >"$rjj/after-prune"
  cmp -s "$rjj/malformed-prune" "$rjj/after-prune" ||
    fail "malformed-YAML refusal changed the working copy"
  cp "$rjj/seeded-host.yaml" "$prune_host_file"

  prune_status=0
  prune_out=$(runjj vireo env ROUNDHOUSE_CONFIG="$prune_config" \
    ROUNDHOUSE_SEED_SNAPSHOT="$prune_snapshot" PRUNE_HOST_FILE="$prune_host_file" bash -c '
      set -eu
      ROUNDHOUSE_LIB_ONLY=1 . "$0"
      mv() {
        # Remove the staging file to make this host-file rename fail.
        [ "${3:-}" != "$PRUNE_HOST_FILE" ] || rm -f "$2"
        command mv "$@"
      }
      fleet_prune_seeded_command --apply' "$cli" 2>&1) || prune_status=$?
  [ "$prune_status" -eq 65 ] ||
    fail "fleet-prune-seeded accepted a failed host-file write (exit $prune_status): $prune_out"
  assert_contains "$prune_out" 'could not write seeded prune records'
  cmp -s "$rjj/seeded-host.yaml" "$prune_host_file" ||
    fail "a failed host-file write changed the host layer"
  fleet_record_read "$prune_applied" '{}' | jq -e '
    [.items | keys[] | select(startswith("packages."))] ==
      ["packages.mixed-manual","packages.shared-fleet","packages.shared-group","packages.shared-os","packages.split-only"]
  ' >/dev/null || fail "the host write failed before ownership was forgotten, or wanted ownership was lost"
  fleet_journal_entries "$vireo" "$prune_host" | jq -es '
    any(.[]; .item == "packages.mixed-manual" and .outcome == "applied") and
    ([.[] | select(.outcome == "disowned")] |
      (length == 101) and
      ([.[].item] | sort) == ([range(1;102) | "packages.dependency-\(.)"] | sort) and
      all(.[]; .digest == ("digest-" + (.item | ltrimstr("packages.")))))
  ' >/dev/null || fail "the host write failed before the journal recorded the forgotten items"
  [ "$(cut -d "$fleet_run_sep" -f1 "$prune_state")" = packages.mixed-manual ] ||
    fail "seeded prune did not forget only the disowned journal state"
  prune_checksums >"$rjj/after-failed-prune"

  prune_out=$(prune_cli fleet-prune-seeded --apply) || fail "fleet-prune-seeded retry failed: $prune_out"
  assert_contains "$prune_out" 'removed 107 host entries, forgot 0 applied records'
  assert_contains "$prune_out" 'working copy only — the next run publishes them'
  [ "$(fleet_vcs_heads_local "$vireo")" = "$prune_main" ] &&
    [ "$(fleet_vcs_head_origin "$vireo")" = "$prune_main" ] ||
    fail "fleet-prune-seeded published its edits"
  [ ! -e "$prune_lock" ] || fail "fleet-prune-seeded left the run lock behind"
  prune_checksums >"$rjj/after-prune"
  diff -u <(prune_unrelated "$rjj/before-prune") <(prune_unrelated "$rjj/after-prune") ||
    fail "fleet-prune-seeded changed files outside the host layer or its own records"
  diff -u <(awk -v path="./hosts/$prune_host.yaml" '$2 != path' "$rjj/after-failed-prune") \
    <(awk -v path="./hosts/$prune_host.yaml" '$2 != path' "$rjj/after-prune") ||
    fail "retrying fleet-prune-seeded rewrote files other than the host layer"
  prune_remaining=$(fleet_record_read "$prune_host_file" '{}')
  printf '%s\n' "$prune_remaining" | jq -e '
    .packages == {
      "manual-present":"enabled","mixed-manual":"enabled","mixed-unknown":"enabled",
      "unknown-null":"enabled","unknown-key":"enabled","uninstalled":"enabled",
      "npm-only":"enabled","fnm-only":"enabled","disabled-form":"disabled",
      "pinned-form":{version:"v1"},"absent-form":"absent",
      "wildXcard":"enabled"}
  ' >/dev/null || fail "fleet-prune-seeded removed a deliberate or unproven entry, or left a candidate"

  # The ordinary run computes prunes as applied item IDs missing from its
  # full item universe, then passes that set to the unchanged cap function.
  prune_fold=$(fleet_fold "$vireo" "$prune_host")
  fleet_run_item_digests "$prune_fold" "$vireo" >"$rjj/prune-values"
  fleet_record_read "$prune_applied" '{}' | jq -r '(.items // {}) | keys[]' |
    LC_ALL=C awk 'FILENAME == ARGV[1] { present[$1] = 1; next }
      $0 != "" && !($0 in present) { print "prune " $0 }' "$rjj/prune-values" - \
    >"$rjj/next-prunes"
  [ ! -s "$rjj/next-prunes" ] ||
    fail "the next run would prune items after fleet-prune-seeded: $(cat "$rjj/next-prunes")"
  [ -z "$(fleet_run_removals_over "$rjj/next-prunes" \
    "$(fleet_applied_count "$vireo" "$prune_host")" "$prune_fold")" ] &&
    [ ! -e "$vireo/alerts/$prune_host/removal-cap.yaml" ] ||
    fail "fleet-prune-seeded left a removal-cap condition or alert"

  prune_out=$(prune_cli fleet-prune-seeded --apply) ||
    fail "the second fleet-prune-seeded --apply failed: $prune_out"
  assert_contains "$prune_out" 'nothing to prune'
  prune_checksums >"$rjj/after-repeat"
  cmp -s "$rjj/after-prune" "$rjj/after-repeat" ||
    fail "the second fleet-prune-seeded wrote again"
  prune_cli fleet-seed >/dev/null || fail "re-seeding after fleet-prune-seeded failed"
  fleet_record_read "$prune_host_file" '{}' |
    jq -e --argjson before "$prune_remaining" '.packages == $before.packages' >/dev/null ||
    fail "default fleet-seed changed the pruned package map"
  [ ! -e "$ROUNDHOUSE_TEST_PRUNE_PACKAGE_CALLS" ] ||
    fail "fleet-prune-seeded invoked a package manager: $(cat "$ROUNDHOUSE_TEST_PRUNE_PACKAGE_CALLS")"
}

p0jj_abort() {
  # --- an abort mid-apply still lands the queued records ---
  # The loop queues applied/ and journal writes (one batch per pass). A pass
  # that dies after an item applied — errexit here; a signal the same way —
  # must still record it as owned and journal it, or the next pass sees an
  # installed item nobody owns.
  runjj_abort_a='config_files.~/.abort-a'
  runjj_abort_outcomes() {
    for runjj_day in "$vireo/journal/vireo"/*.yaml; do
      [ -f "$runjj_day" ] || continue
      FLEET_ITEM=$1 yq -r '.[] | select(.item == strenv(FLEET_ITEM)) | .outcome' \
        "$runjj_day"
    done
  }
  printf 'platform: macos\ngroups: [development, canary]\nhostname: vireo.invalid\nuser: claire\nconfig_files:\n  ~/.abort-a:\n    keys:\n      a: managed\n  ~/.abort-b:\n    keys:\n      b: managed\n' \
    >"$vireo/hosts/vireo.yaml"
  runjj_status=0
  runjj_out=$(runjj vireo env ROUNDHOUSE_FLEET_TEST_ABORT_AFTER_APPLY="$runjj_abort_a" \
    "$cli" fleet-run --fast 2>&1) || runjj_status=$?
  [ "$runjj_status" -ne 0 ] || fail "the pass did not abort after $runjj_abort_a applied: $runjj_out"
  case $runjj_out in
    *"self-test abort after applying $runjj_abort_a"*) ;;
    *) fail "the abort hook did not fire: $runjj_out" ;;
  esac
  [ -n "$(fleet_applied_digest "$vireo" vireo "$runjj_abort_a")" ] ||
    fail "an item applied before the abort was not recorded in applied/ (the queued batch was lost)"
  runjj_abort_outcomes "$runjj_abort_a" | grep -qx applied ||
    fail "an item applied before the abort was not journaled (the queued batch was lost)"
  [ ! -e "$vireo.lock" ] || fail "the aborted run left its lock behind"
  # The next run converges what is left and publishes.
  runjj vireo "$cli" fleet-run --fast >/dev/null ||
    fail "the run after an aborted pass did not converge"
}

p0jj_aging() {
  # --- §7.11.3: evidence aging, previewed, then published ---
  mkdir -p "$vireo/journal/vireo"
  cat >"$vireo/journal/vireo/2001-01-01.yaml" <<'YAML'
- {item: plugins.q, digest: q1, outcome: held, at: "2001-01-01T01:00:00Z"}
- {outcome: unreachable, source: none, at: "2001-01-01T02:00:00Z"}
YAML
  runjj vireo "$cli" fleet-run --fast >/dev/null ||
    fail "vireo could not publish the old journal fixture"
  runjj_out=$(runjj vireo "$cli" fleet-age-evidence --dry-run) ||
    fail "fleet-age-evidence --dry-run failed: $runjj_out"
  case $runjj_out in
    *'dry run'*'journal/vireo: 2 of '*'(1 day files removed'*) ;;
    *) fail "the aging dry run did not report the trim: $runjj_out" ;;
  esac
  [ -f "$vireo/journal/vireo/2001-01-01.yaml" ] || fail "the aging dry run changed the journal"
  runjj_out=$(runjj vireo "$cli" fleet-age-evidence) ||
    fail "fleet-age-evidence failed: $runjj_out"
  case $runjj_out in
    *'published the evidence aging'*) ;;
    *) fail "the evidence aging did not publish: $runjj_out" ;;
  esac
  ! jj -R "$vireo" file list -r "$(fleet_vcs_head_origin "$vireo")" -T 'path ++ "\n"' |
    grep -qx 'journal/vireo/2001-01-01.yaml' ||
    fail "the aged day file is still on the remote"
  grep -rhq 'outcome: alive' "$vireo/journal/vireo" ||
    fail "aging removed the newest heartbeat"
}

p0jj_compact_journal() {
  # --- fleet-compact-journal: a dry run unless told otherwise ---
  mkdir -p "$vireo/journal/vireo"
  cat >"$vireo/journal/vireo/2001-02-01.yaml" <<'YAML'
- {item: plugins.q, digest: q1, outcome: held, at: "2001-02-01T01:00:00Z"}
- {item: plugins.q, digest: q1, outcome: held, at: "2001-02-01T01:20:00Z"}
- {item: plugins.q, digest: q1, outcome: held, at: "2001-02-01T01:40:00Z"}
- {item: config_files.p, digest: p1, outcome: applied, at: "2001-02-01T01:40:00Z"}
- {item: config_files.p, digest: p1, outcome: applied, at: "2001-02-01T01:50:00Z"}
- {item: mcp_servers.r, digest: r1, outcome: satisfied, at: "2001-02-01T01:50:00Z"}
- {item: mcp_servers.r, digest: r1, outcome: satisfied, at: "2001-02-01T02:00:00Z"}
YAML
  runjj vireo "$cli" fleet-run --fast >/dev/null ||
    fail "vireo could not publish the repeated-outcome fixture"
  runjj_sum=$(shasum <"$vireo/journal/vireo/2001-02-01.yaml")
  runjj_out=$(runjj vireo "$cli" fleet-compact-journal) ||
    fail "fleet-compact-journal failed: $runjj_out"
  case $runjj_out in
    *'dry run, nothing changed'*'1 of '*' records are repeats of an unchanged outcome'*'held 1, applied 0, satisfied 0'*) ;;
    *) fail "the compaction did not default to a dry run that reports the repeats: $runjj_out" ;;
  esac
  [ "$(shasum <"$vireo/journal/vireo/2001-02-01.yaml")" = "$runjj_sum" ] ||
    fail "fleet-compact-journal changed the journal without --apply"
  runjj_out=$(runjj vireo "$cli" fleet-compact-journal --apply) ||
    fail "fleet-compact-journal --apply failed: $runjj_out"
  case $runjj_out in
    *'published the journal compaction'*) ;;
    *) fail "the journal compaction did not publish: $runjj_out" ;;
  esac
  [ "$(yq -r 'length' "$vireo/journal/vireo/2001-02-01.yaml")" -eq 6 ] ||
    fail "fleet-compact-journal --apply did not drop only the interior repeat"
}

p0jj_verb_refusals() {
  # fleet_run_verb_begin's refusals, against a real store: a diverged main
  # (two bookmark heads), a run holding the lock, and an unpublished layer
  # edit. Each refuses BEFORE anything is written, and leaves no lock behind.
  runjj_lock="$rjj/vireo/store.lock"
  runjj_status=0
  runjj vireo bash -c 'ROUNDHOUSE_LIB_ONLY=1 . "$0"
    fleet_vcs_heads_local() { printf "%s\n" one two; }
    fleet_run_verb_begin "$ROUNDHOUSE_FLEET_STORE" vireo fleet-disown' "$cli" \
    2>"$rjj/verb-err" || runjj_status=$?
  [ "$runjj_status" -eq 65 ] && grep -q 'main is diverged' "$rjj/verb-err" ||
    fail "a publishing verb did not refuse a diverged main (got $runjj_status): $(cat "$rjj/verb-err")"
  [ ! -d "$runjj_lock" ] || fail "the diverged-main refusal left a lock"
  sleep 300 &
  runjj_holder=$!
  runjj_lib vireo fleet_lock_acquire "$runjj_lock" "$runjj_holder"
  runjj_status=0
  runjj vireo "$cli" fleet-disown --host-only 2>"$rjj/verb-err" >/dev/null ||
    runjj_status=$?
  kill "$runjj_holder" 2>/dev/null || :
  wait "$runjj_holder" 2>/dev/null || :
  rm -rf "$runjj_lock"
  [ "$runjj_status" -eq 75 ] && grep -q 'retry when it finishes' "$rjj/verb-err" ||
    fail "a publishing verb did not wait for a live run's lock (got $runjj_status): $(cat "$rjj/verb-err")"
  printf '# an unpublished layer edit\n' >>"$vireo/fleet.yaml"
  runjj_status=0
  runjj vireo "$cli" fleet-disown --host-only 2>"$rjj/verb-err" >/dev/null ||
    runjj_status=$?
  [ "$runjj_status" -eq 65 ] && grep -q 'unpublished edits (fleet.yaml)' "$rjj/verb-err" ||
    fail "a publishing verb published over a foreign working-copy edit (got $runjj_status): $(cat "$rjj/verb-err")"
  [ ! -d "$runjj_lock" ] || fail "the foreign-edit refusal left its lock behind"
}

# --- §7.12.3: reviewed-ref records only what this host SAW PUBLISHED ---------
# A run materializes before it publishes, so an older build that recorded the
# materialized head could leave the mark on a local reconcile no remote has:
# once that commit was abandoned, or origin moved past its base, every later
# head was its sibling and every pass refused. The fixtures below are the two
# shapes seen on real hosts (mac-studio, iris-wsl), the migration off the old
# rule, and the attacks the gate exists for, which must still hold.
p0jj_ratchet_init() {
  # Defines the scenario helpers over the fresh fleet p0jj_setup just built.
  rjj_key wren
  runjj_ref() { runjj_lib vireo fleet_trust_reviewed_ref; }
  runjj_unpub="$vireo/alerts/vireo/materialization--reviewed-ref-unpublished.yaml"
  # A second writer on the hub. One enrolled key in this fleet, so the peer
  # signs as vireo from its own clone; all the gate cares about is that origin
  # moved.
  jj git clone --colocate --config ui.editor='"true"' \
    --config ui.paginate=never "$rjj/remote.git" "$rjj/peer" >/dev/null 2>&1 ||
    fail "could not clone the hub for the peer writer"
  runjj_peer="$rjj/peer"
  jj -R "$runjj_peer" config set --repo user.email vireo@fleet.example.invalid
  jj -R "$runjj_peer" config set --repo signing.behavior '"own"'
  jj -R "$runjj_peer" config set --repo signing.backend '"ssh"'
  jj -R "$runjj_peer" config set --repo signing.key "$rjj/vireo-key"
  runjj_peer_push() {
    # runjj_peer_push N [BASE] — one signed shared-layer commit on the hub, on
    # main@origin or on BASE (a sideways move: a divergent origin).
    jj -R "$runjj_peer" git fetch >/dev/null 2>&1
    jj -R "$runjj_peer" new "${2:-main@origin}" >/dev/null 2>&1
    printf 'policy:\n  canary_wait_hours: 0\n# peer edit %s\n' "$1" \
      >"$runjj_peer/groups/canary.yaml"
    jj -R "$runjj_peer" describe -m "peer edit $1" >/dev/null 2>&1
    jj -R "$runjj_peer" bookmark set main --allow-backwards -r @ >/dev/null 2>&1
    jj -R "$runjj_peer" git push --bookmark main >/dev/null 2>&1 ||
      fail "the peer could not push edit $1"
    jj -R "$runjj_peer" log -r main@origin --no-graph -T 'commit_id'
  }
  runjj_drop_local() {
    # Every local commit above main@origin goes, and main is reset onto it:
    # §10.4's recovery, or a killed run's leftovers simply abandoned.
    jj -R "$vireo" abandon -r "main@origin..($1 | @)" >/dev/null 2>&1 ||
      fail "could not abandon the local work"
    jj -R "$vireo" bookmark set main --allow-backwards -r main@origin >/dev/null
    jj -R "$vireo" new main@origin >/dev/null
  }
  runjj_host_edit() {
    printf 'platform: macos\ngroups: [development, canary]\nhostname: vireo.invalid\nuser: claire\n# %s\n' \
      "$1" >"$vireo/hosts/vireo.yaml"
  }
  runjj_local_commit() {
    # runjj_local_commit BASE TEXT [SIGNER] -> a commit on BASE no remote has.
    jj -R "$vireo" new "$1" >/dev/null
    if [ -n "${3:-}" ]; then
      jj -R "$vireo" config set --repo user.email "$3@fleet.example.invalid"
      jj -R "$vireo" config set --repo signing.key "$rjj/$3-key"
    fi
    runjj_host_edit "$2"
    jj -R "$vireo" describe -m "$2" >/dev/null
    jj -R "$vireo" log -r @ --no-graph -T commit_id
    if [ -n "${3:-}" ]; then
      jj -R "$vireo" config set --repo user.email vireo@fleet.example.invalid
      jj -R "$vireo" config set --repo signing.key "$rjj/vireo-key"
    fi
  }
  runjj_legacy_state() {
    # The trust state an OLDER build left: <commit> as the mark, and the
    # one-field materialized-at that marks the format as legacy.
    printf '%s\n' "$1" >"$rjj/vireo/reviewed-ref"
    runjj_lib vireo fleet_now >"$rjj/vireo/materialized-at"
  }
  runjj_run() {
    # runjj_run — a converging pass (--full): these scenarios are about what a
    # pass that materializes does to the ratchet, and a fast pass rightly
    # stops at the poll floor when only records moved on the remote.
    runjj_status=0
    runjj_out=$(runjj vireo "$cli" fleet-run --full 2>&1) || runjj_status=$?
  }
}

p0jj_ratchet_wedge() {
  # mac-studio's shape: the hub is unreachable for one pass, which reconciles,
  # materializes and cannot publish — a killed run's exact leftovers — and
  # those leftovers are then abandoned while origin moves on.
  p0jj_ratchet_init
  #    The steady state first: after a publishing pass the mark is the head it
  #    PUSHED (fleet_trust_advance_published), which is published by definition.
  runjj_host_edit 'a published pass'
  runjj_run
  [ "$runjj_status" -eq 0 ] || fail "the steady-state pass failed: $runjj_out"
  runjj_published=$(fleet_vcs_head_origin "$vireo")
  [ "$(runjj_ref)" = "$runjj_published" ] ||
    fail "after a publishing pass, reviewed-ref is not the pushed head (got '$(runjj_ref)', want $runjj_published)"
  mv "$rjj/remote.git" "$rjj/remote.away"
  runjj_host_edit 'a pass that never publishes'
  runjj_run
  mv "$rjj/remote.away" "$rjj/remote.git"
  runjj_local=$(fleet_vcs_heads_local "$vireo")
  runjj_rendered=$(runjj_lib vireo fleet_trust_materialized_rev)
  #    THE PROPERTY: the materialized head is local work no remote has, and the
  #    mark did not follow it there; materialized-at records it for the drift
  #    compare.
  [ -n "$runjj_rendered" ] && [ "$runjj_rendered" != "$runjj_published" ] &&
    [ -n "$(jj -R "$vireo" log -r "$runjj_rendered & ::$runjj_local" --no-graph -T commit_id)" ] &&
    [ -z "$(jj -R "$vireo" log -r "$runjj_rendered & ::main@origin" --no-graph -T commit_id)" ] ||
    fail "the unreachable-hub pass did not materialize unpublished local work (rendered '$runjj_rendered')"
  [ "$(runjj_ref)" = "$runjj_published" ] ||
    fail "reviewed-ref advanced to a commit no remote has (got $(runjj_ref), published $runjj_published)"
  [ -z "$(runjj_lib vireo fleet_trust_materialization_drift "$vireo")" ] ||
    fail "rendering at local work read as roster drift"
  runjj_drop_local "$runjj_local"
  runjj_peer_push 1 >/dev/null
  runjj_run
  [ "$runjj_status" -eq 0 ] ||
    fail "REGRESSION: abandoned materialized local work while origin moved on wedged the host (got $runjj_status): $runjj_out"
  case $runjj_out in
    *published*) ;;
    *) fail "the pass after the abandoned local work did not publish: $runjj_out" ;;
  esac
  [ "$(runjj_ref)" = "$(fleet_vcs_head_origin "$vireo")" ] ||
    fail "reviewed-ref is not the head this pass published"
  [ ! -e "$runjj_unpub" ] || fail "a healthy pass left the reviewed-ref alert"
  #    Advancing the mark on a push must not move the drift compare: with a
  #    one-field materialized-at, the rendered revision is known only through
  #    reviewed-ref, so it is written into materialized-at first.
  runjj_rendered=$(runjj_lib vireo fleet_trust_materialized_rev)
  printf '%s\n' "$runjj_rendered" >"$rjj/vireo/reviewed-ref"
  runjj_lib vireo fleet_now >"$rjj/vireo/materialized-at"
  runjj_pushed=$(runjj_peer_push 2)
  jj -R "$vireo" git fetch >/dev/null 2>&1
  runjj_lib vireo fleet_trust_advance_published "$vireo" "$runjj_pushed"
  [ "$(runjj_ref)" = "$runjj_pushed" ] &&
    [ "$(runjj_lib vireo fleet_trust_materialized_rev)" = "$runjj_rendered" ] ||
    fail "advancing a legacy-format mark moved the drift compare off the rendered revision"
}

p0jj_ratchet_legacy() {
  # MIGRATION, provable, in both shapes seen on real hosts. An older build
  # recorded the rendered head itself; a host upgraded while wedged holds that
  # mark today. Its gap is this host's own signed work and the op log shows
  # origin never dropping anything, so it is re-anchored and the pass runs.
  p0jj_ratchet_init
  #    mac-studio as it stood when upgraded: the mark's commit was abandoned.
  runjj_legacy=$(runjj_local_commit main@origin 'a reconcile an older build materialized')
  runjj_legacy_state "$runjj_legacy"
  runjj_drop_local "$runjj_legacy"
  runjj_peer_push 1 >/dev/null
  runjj_run
  [ "$runjj_status" -eq 0 ] ||
    fail "MIGRATION (mac-studio): a legacy mark on own abandoned work was not re-anchored (got $runjj_status): $runjj_out"
  [ "$(runjj_ref)" = "$(fleet_vcs_head_origin "$vireo")" ] ||
    fail "the migrated mark is not the published head"
  #    iris-wsl exactly: the mark is a local reconcile on the published head,
  #    and main was NOT reset — it names an unpublished local converge, a
  #    SIBLING of the mark on the same base, which every pass had to keep
  #    holding. Nothing is abandoned; the held converge finally publishes.
  runjj_base=$(fleet_vcs_head_origin "$vireo")
  runjj_mark=$(runjj_local_commit "$runjj_base" 'reconcile vireo (materialized, never pushed)')
  runjj_converge=$(runjj_local_commit "$runjj_base" 'converge on vireo (never pushed)')
  jj -R "$vireo" bookmark set main -r "$runjj_converge" >/dev/null
  jj -R "$vireo" new "$runjj_converge" >/dev/null
  runjj_legacy_state "$runjj_mark"
  runjj_peer_push 2 >/dev/null
  runjj_run
  [ "$runjj_status" -eq 0 ] ||
    fail "MIGRATION (iris-wsl): a legacy mark beside an unpublished converge stayed wedged (got $runjj_status): $runjj_out"
  [ -n "$(jj -R "$vireo" log -r "$runjj_converge & ::main@origin" --no-graph -T commit_id)" ] ||
    fail "the held local converge never published after the re-anchor"
  [ "$(runjj_ref)" = "$(fleet_vcs_head_origin "$vireo")" ] ||
    fail "the iris-wsl mark was not re-anchored on the published head"
}

p0jj_ratchet_unprovable() {
  # MIGRATION, unprovable, and the recovery it names works. The gap holds a
  # commit this host did not sign — something only the remote could have
  # supplied, which origin has since dropped: hold, alert, doctor row.
  p0jj_ratchet_init
  runjj_foreign=$(runjj_local_commit main@origin 'a commit only the remote could have supplied' wren)
  runjj_legacy_state "$runjj_foreign"
  runjj_drop_local "$runjj_foreign"
  runjj_anchor=$(fleet_vcs_head_origin "$vireo")
  runjj_peer_push 1 >/dev/null
  runjj_run
  [ "$runjj_status" -eq 65 ] ||
    fail "MIGRATION: a legacy mark whose gap holds a peer's commit was re-anchored (got $runjj_status): $runjj_out"
  case $runjj_out in
    *'not provably local-only work (a commit not signed by this host is missing from origin)'*) ;;
    *) fail "the unprovable-migration refusal does not say why: $runjj_out" ;;
  esac
  [ -f "$runjj_unpub" ] ||
    fail "the unprovable reviewed-ref raised no keyed alert (the host-stuck state is silent)"
  runjj_detail=$(yq -r '.detail' "$runjj_unpub")
  case $runjj_detail in
    *"commit[${runjj_foreign:0:12}]"*"Newest published ancestor: commit[${runjj_anchor:0:12}]"*fleet-doctor*) ;;
    *) fail "the alert does not name the mark, its newest published ancestor and the doctor: $runjj_detail" ;;
  esac
  [ "$(runjj_ref)" = "$runjj_foreign" ] || fail "a refused pass moved reviewed-ref"
  runjj_doctor=$(PATH="$tmp/bin:$PATH" CODEX_HOME="$HOME/.codex" \
    CODEX_HOOK_SCENARIO=not-installed runjj vireo "$cli" fleet-doctor 2>&1) || :
  printf '%s\n' "$runjj_doctor" | grep -E '^FINDING +reviewed-ref ' | grep -Fq 're-point: r=$(jj -R' ||
    fail "the doctor does not show the stuck reviewed-ref with its re-point command: $(printf '%s\n' "$runjj_doctor" | grep reviewed-ref)"
  #    The operator's recovery, run exactly as the refusal printed it.
  runjj_cmd=$(printf '%s\n' "$runjj_out" | sed -n 's/.*If origin was not rewound, re-point: \(.*\); refusing to materialize.*/\1/p' | head -1)
  [ -n "$runjj_cmd" ] || fail "the refusal printed no re-point command: $runjj_out"
  (cd "$rjj" && eval "$runjj_cmd") || fail "the printed re-point command failed: $runjj_cmd"
  [ "$(runjj_ref)" = "$runjj_anchor" ] ||
    fail "the printed re-point command did not re-point reviewed-ref at the named ancestor"
  runjj_run
  [ "$runjj_status" -eq 0 ] || fail "the pass after the printed recovery still refused: $runjj_out"
  [ ! -e "$runjj_unpub" ] || fail "the reviewed-ref alert outlived its condition"
}

p0jj_ratchet_rewind() {
  # A REWOUND ORIGIN STILL REFUSES. The hub is force-rewound to an earlier
  # published head and this host's main follows it (a reset onto main@origin,
  # the layer-parse fallback).
  p0jj_ratchet_init
  runjj_host_edit 'published before the rewind'
  runjj_run
  [ "$runjj_status" -eq 0 ] || fail "the pre-rewind pass failed: $runjj_out"
  runjj_held=$(runjj_ref)
  runjj_old=$(jj -R "$vireo" log -r "::$runjj_held ~ $runjj_held" --no-graph \
    --limit 1 -T commit_id)
  "$REAL_GIT" -C "$rjj/remote.git" update-ref refs/heads/main "$runjj_old"
  jj -R "$vireo" bookmark set main --allow-backwards -r "$runjj_old" >/dev/null
  jj -R "$vireo" new "$runjj_old" >/dev/null
  #    A mark this build wrote: a plain refusal, with the keyed alert.
  runjj_run
  [ "$runjj_status" -eq 65 ] ||
    fail "REWIND: a host following a rewound origin materialized (got $runjj_status): $runjj_out"
  case $runjj_out in
    *"reviewed-ref $runjj_held is not on main@origin"*) ;;
    *) fail "the rewind refusal does not name the mark origin dropped: $runjj_out" ;;
  esac
  [ -f "$runjj_unpub" ] || fail "the rewind raised no keyed alert"
  [ "$(runjj_ref)" = "$runjj_held" ] || fail "a rewound origin moved reviewed-ref backward"
  #    The same mark in the LEGACY format: the migration is considered, and its
  #    gap is all this host's own work, so signature alone would pass it. The op
  #    log is what remembers that origin once held more.
  runjj_legacy_state "$runjj_held"
  runjj_run
  [ "$runjj_status" -eq 65 ] ||
    fail "REWIND (legacy): the migration re-anchored past a rewind (got $runjj_status): $runjj_out"
  case $runjj_out in
    *'main@origin once held'*'which origin no longer has'*) ;;
    *) fail "the legacy rewind refusal does not name what origin dropped: $runjj_out" ;;
  esac
  [ "$(runjj_ref)" = "$runjj_held" ] || fail "a rewound origin moved the legacy mark"
}

p0jj_ratchet_diverge() {
  # A DIVERGENT ORIGIN STILL REFUSES, including one forked from BELOW this
  # host's latest push. The host published A and then B on top of it; the hub
  # is force-pushed to D, forked from A, which drops B. A mark left at the
  # FETCHED head (A) would still be an ancestor of D and accept it; the mark
  # advances to the pushed head, so D is refused.
  p0jj_ratchet_init
  runjj_host_edit 'A'
  runjj_run
  [ "$runjj_status" -eq 0 ] || fail "the pass publishing A failed: $runjj_out"
  runjj_a=$(fleet_vcs_head_origin "$vireo")
  runjj_host_edit 'B'
  runjj_run
  [ "$runjj_status" -eq 0 ] || fail "the pass publishing B failed: $runjj_out"
  runjj_b=$(fleet_vcs_head_origin "$vireo")
  [ "$runjj_b" != "$runjj_a" ] && [ "$(runjj_ref)" = "$runjj_b" ] ||
    fail "the mark did not advance to the pushed head B (got $(runjj_ref), A $runjj_a, B $runjj_b)"
  runjj_d=$(runjj_peer_push D "$runjj_a")
  [ -z "$(jj -R "$runjj_peer" log -r "$runjj_b & ::$runjj_d" --no-graph -T commit_id)" ] ||
    fail "the fixture's D is not forked from below B"
  jj -R "$vireo" git fetch >/dev/null 2>&1
  jj -R "$vireo" bookmark set main --allow-backwards -r "$runjj_d" >/dev/null
  jj -R "$vireo" new "$runjj_d" >/dev/null
  runjj_host_edit 'a pass on the divergent line'
  runjj_run
  [ "$runjj_status" -eq 65 ] ||
    fail "DIVERGENCE: a head forked from below this host's push was materialized (got $runjj_status): $runjj_out"
  case $runjj_out in
    *"reviewed-ref $runjj_b is not on main@origin"*) ;;
    *) fail "the divergence refusal does not name the pushed mark: $runjj_out" ;;
  esac
  [ "$(runjj_ref)" = "$runjj_b" ] || fail "a divergent origin moved reviewed-ref"
}

p0jj_catchup() {
  # --- §7.11.2: the catch-up had the same wedge, and the same cure ---
  # A host offline across a re-root looks its reviewed-ref up in the archive. A
  # legacy mark over its OWN never-published reconcile is in no archive, so
  # step 3 refused every pass across the re-root. It is re-anchored by the same
  # two proofs, with the archive counted as published; an unprovable one keeps
  # the refusal.
  p0jj_ratchet_init
  runjj_published=$(fleet_vcs_head_origin "$vireo")
  "$REAL_GIT" -C "$vireo" update-ref refs/roundhouse/archive/20261001 "$runjj_published"
  # The re-root, as fleet-reroot lays it down: a new parentless root carrying
  # the checkpoint's roster, signed by a key that roster trusts.
  jj -R "$vireo" file show -r "$runjj_published" root:trust/signers.yaml \
    >"$rjj/checkpoint-roster.yaml"
  jj -R "$vireo" new 'root()' >/dev/null
  mkdir -p "$vireo/trust"
  cp "$rjj/checkpoint-roster.yaml" "$vireo/trust/signers.yaml"
  printf 'policy:\n  canary_wait_hours: 0\n' >"$vireo/fleet.yaml"
  jj -R "$vireo" describe -m 're-root on the checkpointed state' >/dev/null
  runjj_newroot=$(jj -R "$vireo" log -r @ --no-graph -T commit_id)
  jj -R "$vireo" new main@origin >/dev/null
  #    Unprovable first: the dropped mark was signed by a peer.
  runjj_foreign=$(runjj_local_commit main@origin 'a reconcile that never reached the hub' wren)
  runjj_legacy_state "$runjj_foreign"
  runjj_drop_local "$runjj_foreign"
  runjj_status=0
  runjj_out=$(runjj_lib vireo fleet_trust_catch_up "$vireo" "$runjj_newroot") ||
    runjj_status=$?
  [ "$runjj_status" -ne 0 ] ||
    fail "CATCH-UP: a peer-signed mark absent from the archive was adopted across a re-root"
  case $runjj_out in
    *'absent from the archive'*'not provably local-only work'*) ;;
    *) fail "the catch-up refusal does not say why the mark is unprovable: $runjj_out" ;;
  esac
  [ "$(runjj_ref)" = "$runjj_foreign" ] || fail "a refused catch-up moved reviewed-ref"
  #    Provable: this host's own work atop what the archive holds.
  runjj_own=$(runjj_local_commit main@origin 'a reconcile of its own that never reached the hub')
  runjj_legacy_state "$runjj_own"
  runjj_drop_local "$runjj_own"
  runjj_out=$(runjj_lib vireo fleet_trust_catch_up "$vireo" "$runjj_newroot") ||
    fail "CATCH-UP: a legacy mark on this host's own unpublished work wedged the re-root: $runjj_out"
  [ -z "$runjj_out" ] || fail "the re-anchored catch-up printed a hold reason: $runjj_out"
  [ "$(runjj_ref)" = "$runjj_newroot" ] ||
    fail "the catch-up did not advance reviewed-ref to the new root"
}

p0jj_plugins() {
  # --- plugins are always current: no canary, and the fast pass sees upstream ---
  # mac-mini, live: a full pass logged `wait plugins.compound-engineering — no
  # canary evidence` for every third-party plugin and Claude Code stayed a
  # release behind on three hosts. A plugin's digest never moves with its
  # upstream, so a new release could never earn canary evidence of its own.
  # Here vireo is NOT a canary and its canary (wren) has never run: an
  # ordinary item waits, the plugin applies — and when the marketplace's
  # upstream moves, the poll floor sees it and the same fast pass updates
  # both the fleet's plugin item and a plugin the fleet does not own.
  printf 'platform: macos\ngroups: [development]\nhostname: vireo.invalid\nuser: claire\n' \
    >"$vireo/hosts/vireo.yaml"
  printf 'platform: macos\ngroups: [development, canary]\nhostname: wren.invalid\nuser: claire\n' \
    >"$vireo/hosts/wren.yaml"
  runjj_sha_a=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  runjj_sha_b=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  runjj_sha_c=cccccccccccccccccccccccccccccccccccccccc
  runjj_catalog() {
    jq -cn --arg v "$1" --arg sha "$2" '{available: [
      {pluginId: "widget@test-market", version: $v, source: {source: "git", sha: $sha}},
      {pluginId: "gadget@test-market", version: $v, source: {source: "git", sha: $sha}}]}' \
      >"$rjj/catalog.json"
  }
  runjj_catalog 1.0.0 "$runjj_sha_a"
  # The marketplace's upstream: a real repository, so the probe's
  # `git ls-remote` answers offline.
  "$REAL_GIT" init -q --bare -b main "$rjj/market.git"
  "$REAL_GIT" init -q -b main "$rjj/market-work"
  runjj_market_commit() {
    "$REAL_GIT" -C "$rjj/market-work" -c user.name=x -c user.email=x@example.invalid \
      -c commit.gpgsign=false commit -q --allow-empty -m "$1"
    "$REAL_GIT" -C "$rjj/market-work" push -q "$rjj/market.git" main
  }
  runjj_market_commit 'release 1.0.0'
  mkdir -p "$HOME/.claude/plugins"
  jq -n --arg url "$rjj/market.git" \
    '{"test-market": {source: {source: "git", url: $url}}}' \
    >"$HOME/.claude/plugins/known_marketplaces.json"
  # gadget is installed and is not a fleet item; widget is the fleet's.
  printf '{"version":2,"plugins":{"gadget@test-market":[{"scope":"user","version":"1.0.0","gitCommitSha":"%s"}]}}\n' \
    "$runjj_sha_a" >"$HOME/.claude/plugins/installed_plugins.json"
  printf '{"widget@test-market":false,"gadget@test-market":true}\n' >"$rjj/plugin-enabled.json"
  : >"$rjj/plugin-actions"
  : >"$rjj/market-updates"
  cat >"$vireo/groups/development.yaml" <<'YAML'
mcp_servers:
  context7: enabled
plugins:
  widget:
    state: disabled
    marketplace: test-market
YAML
  runjj_plugin_env() {
    runjj vireo env CLAUDE_CONFIG_DIR="$HOME/.claude" \
      CLAUDE_PLUGIN_CATALOG_FILE="$rjj/catalog.json" \
      CLAUDE_PLUGIN_ENABLED_FILE="$rjj/plugin-enabled.json" \
      CLAUDE_PLUGIN_ACTION_LOG="$rjj/plugin-actions" \
      CLAUDE_INSTALL_MARKER="$rjj/plugin-installs" \
      CLAUDE_MARKETPLACE_UPDATE_MARKER="$rjj/market-updates" "$@"
  }
  runjj_installed_sha() {
    jq -r --arg id "$1" '.plugins[$id][] | select(.scope == "user") | .gitCommitSha' \
      "$HOME/.claude/plugins/installed_plugins.json"
  }
  runjj_out=$(runjj_plugin_env "$cli" fleet-run --fast) ||
    fail "the plugin run failed: $runjj_out"
  case $runjj_out in
    *'wait  mcp_servers.context7 — no canary evidence'*) ;;
    *) fail "an ordinary item stopped waiting on canary evidence: $runjj_out" ;;
  esac
  case $runjj_out in
    *'wait  plugins.widget'*) fail "a plugin waited on canary evidence: $runjj_out" ;;
    *'applied plugins.widget'*) ;;
    *) fail "the plugin did not apply on a non-canary host: $runjj_out" ;;
  esac
  [ "$(runjj_installed_sha widget@test-market)" = "$runjj_sha_a" ] ||
    fail "the plugin was not installed at the catalog identity"
  grep -Fqx test-market "$rjj/market-updates" ||
    fail "a marketplace this host had never refreshed was not refreshed by the fast pass"

  # A new upstream release: the marketplace moves, the desired state does not,
  # and the canary still has no evidence for anything. The pass's own probe
  # sees the move (the floor stayed open for the waiting item), refreshes the
  # marketplace before the loop, and both plugins follow it.
  runjj_market_commit 'release 1.1.0'
  runjj_catalog 1.1.0 "$runjj_sha_b"
  : >"$rjj/market-updates"
  runjj_out=$(runjj_plugin_env "$cli" fleet-run --fast) ||
    fail "the upstream-moved run failed: $runjj_out"
  case $runjj_out in
    *'wait  plugins.widget'*) fail "a new upstream plugin release waited on the canary: $runjj_out" ;;
    *'applied plugins.widget'*) ;;
    *) fail "the plugin item did not follow its upstream: $runjj_out" ;;
  esac
  case $runjj_out in
    *'update plugin gadget@test-market (claude)'*) ;;
    *) fail "an installed plugin the fleet does not own was not updated: $runjj_out" ;;
  esac
  grep -Fqx test-market "$rjj/market-updates" ||
    fail "the moved marketplace was not refreshed before the item loop"
  [ "$(runjj_installed_sha widget@test-market)" = "$runjj_sha_b" ] ||
    fail "the fleet's plugin is not at the new upstream identity"
  [ "$(runjj_installed_sha gadget@test-market)" = "$runjj_sha_b" ] ||
    fail "the unowned plugin is not at the new upstream identity"
  grep -Fqx 'update widget@test-market' "$rjj/plugin-actions" ||
    fail "the installed plugin item was not updated through the manager's update verb"

  # The poll floor asks too. Make vireo a canary again and drop the waiting
  # item, so nothing but an upstream move can keep the floor open.
  printf 'platform: macos\ngroups: [development, canary]\nhostname: vireo.invalid\nuser: claire\n' \
    >"$vireo/hosts/vireo.yaml"
  cat >"$vireo/groups/development.yaml" <<'YAML'
plugins:
  widget:
    state: disabled
    marketplace: test-market
YAML
  runjj_floor() {
    runjj_plugin_env bash -c 'ROUNDHOUSE_LIB_ONLY=1 . "$0"; fleet_run_poll_floor "$1"' \
      "$cli" "$vireo"
  }
  runjj_plugin_env "$cli" fleet-run --fast >/dev/null || fail "the settling run failed"
  runjj_plugin_env "$cli" fleet-run --fast >/dev/null || fail "the settling run failed"
  runjj_floor ||
    fail "the poll floor did not exit on a settled store with an unmoved marketplace"
  runjj_market_commit 'release 1.2.0'
  runjj_catalog 1.2.0 "$runjj_sha_c"
  ! runjj_floor ||
    fail "the poll floor exited past a plugin marketplace whose upstream moved"
  runjj_out=$(runjj_plugin_env "$cli" fleet-run --fast) ||
    fail "the floor-detected run failed: $runjj_out"
  case $runjj_out in
    *'no convergence pass'*) fail "the fast pass sat out a moved marketplace: $runjj_out" ;;
  esac
  [ "$(runjj_installed_sha widget@test-market)" = "$runjj_sha_c" ] &&
    [ "$(runjj_installed_sha gadget@test-market)" = "$runjj_sha_c" ] ||
    fail "the floor-detected fast pass did not bring both plugins to the new release"
  # The upstream head is remembered: the next floor is quiet again.
  runjj_plugin_env "$cli" fleet-run --fast >/dev/null || fail "the run after the update failed"
  runjj_floor ||
    fail "the poll floor kept re-refreshing a marketplace it had already caught up with"
}

p0jj_authorization() {
  p0jj_ratchet_init
  auth_mark=$rjj/vireo/store.run/authorized
  [ -s "$auth_mark" ] || fail "the first clean pass did not authorize the bootstrap"
  cp "$auth_mark" "$rjj/bootstrap"
  auth_start() {
    jj -R "$runjj_peer" git fetch >/dev/null 2>&1 &&
      jj -R "$runjj_peer" config set --repo user.email "$1@fleet.example.invalid" &&
      jj -R "$runjj_peer" config set --repo signing.key "$rjj/$1-key" &&
      jj -R "$runjj_peer" new main@origin >/dev/null 2>&1 || fail "could not write as $1"
  }
  auth_push() {
    jj -R "$runjj_peer" describe -m "$1" >/dev/null 2>&1 &&
      jj -R "$runjj_peer" bookmark set main -r @ >/dev/null 2>&1 &&
      jj -R "$runjj_peer" git push --bookmark main >/dev/null 2>&1 || fail "could not publish $1"
  }
  auth_run() {
    : >"$rjj/vireo/store.run/retry-owed"
    auth_rc=0
    auth_out=$(runjj vireo "$cli" fleet-run --fast 2>&1) || auth_rc=$?
    [ "$auth_rc" -eq "$1" ] && printf '%s\n' "$auth_out" | grep -Fq "$2" ||
      fail "expected $1 and '$2', got $auth_rc: $auth_out"
  }
  auth_outcomes() {
    fleet_journal_entries "$vireo" vireo | jq -r --arg i "mcp_servers.$1" 'select(.item == $i) | .outcome'
  }

  # Each disputed edit has a good signature. One author lacks a hosts/
  # entry, one is a leaf, and one is still soaking.
  for actor in outsider leaf fresh; do rjj_key "$actor"; done
  auth_start vireo
  rjj_roster "$runjj_peer/trust/signers.yaml" 2 vireo:durable wren:durable \
    outsider:durable leaf:ephemeral fresh:durable
  yq -i ".durable.fresh.enrolled_at = \"$(fleet_now)\"" "$runjj_peer/trust/signers.yaml"
  for actor in leaf fresh wren; do
    printf 'platform: macos\ngroups: [canary]\n' >"$runjj_peer/hosts/$actor.yaml"
  done
  mkdir -p "$runjj_peer/fleet"
  printf 'mcp_servers:\n  sibling: enabled\n' >"$runjj_peer/fleet/leaf.yaml"
  printf 'mcp_servers:\n  owned: enabled\n' >"$runjj_peer/fleet/owned.yaml"
  fleet_applied_record "$runjj_peer" vireo mcp_servers.owned prior
  auth_push 'enroll the test signers'
  for actor in outsider leaf fresh; do
    auth_start "$actor"
    if [ "$actor" = leaf ]; then
      printf '  leaf: enabled\n' >>"$runjj_peer/fleet/leaf.yaml"
      rm "$runjj_peer/fleet/owned.yaml"
    else
      printf 'mcp_servers:\n  %s: enabled\n' "$actor" >"$runjj_peer/fleet/$actor.yaml"
    fi
    auth_push "denied edit by $actor"
    [ "$actor" != leaf ] || auth_delete=$(fleet_vcs_head_origin "$runjj_peer")
  done
  # A process stopped just after fetch. The privileged-lane fixture then
  # advances reviewed-ref past all three edits, independently of §7.3.
  fleet_vcs_fetch "$vireo" origin >/dev/null 2>&1 || fail "could not pre-fetch the denied edits"
  # A failed path read must reach fleet-run's refusal branch even though
  # the caller captures the verifier's output and tests its exit status.
  mkdir -p "$rjj/fail-diff"
  cat >"$rjj/fail-diff/jj" <<'SH'
#!/bin/sh
case " $* " in
  *" diff -r $DENIED_REV --name-only "*) exit 1 ;;
  *"parents($DELETE_REV) ~ root()"*) exit 1 ;;
esac
exec "$REAL_JJ" "$@"
SH
  chmod +x "$rjj/fail-diff/jj"
  DENIED_REV=$(fleet_vcs_head_origin "$vireo") REAL_JJ=$real_jj PATH="$rjj/fail-diff:$PATH" \
    auth_run 65 'could not verify paths'
  DELETE_REV=$auth_delete REAL_JJ=$real_jj PATH="$rjj/fail-diff:$PATH" \
    auth_run 65 'could not verify paths'
  [ "$(fleet_applied_digest "$vireo" vireo mcp_servers.owned)" = prior ] &&
    [ -z "$(auth_outcomes owned)" ] || fail "a failed parent read released a denied deletion"
  cmp -s "$auth_mark" "$rjj/bootstrap" || fail "an incomplete walk advanced authorization"
  export ROUNDHOUSE_TRUSTD="$script_dir/roundhouse-trustd" ROUNDHOUSE_TRUSTD_FIXTURE=1
  for pass in first retry; do
    if [ "$pass" = retry ]; then
      auth_start vireo
      yq -i '.mcp_servers.sibling = "disabled"' "$runjj_peer/fleet/leaf.yaml"
      printf 'platform: macos\n' >"$runjj_peer/hosts/outsider.yaml"
      auth_push 'enroll outsider and edit only the sibling'
    fi
    auth_run 0 published
    [ -f "$rjj/vireo/privileged" ] && [ "$(runjj_ref)" = "$(fleet_vcs_head_origin "$vireo")" ] ||
      fail "trustd did not advance its published mark on $pass"
    cmp -s "$auth_mark" "$rjj/bootstrap" || fail "$pass retired a denied edit"
    for actor in outsider leaf fresh; do
      [ "$(auth_outcomes "$actor" | sort -u)" = held ] || fail "$pass accepted $actor"
    done
    [ "$(auth_outcomes sibling | tail -1)" = satisfied ] || fail "$pass held the untouched sibling"
  done
  unset ROUNDHOUSE_TRUSTD ROUNDHOUSE_TRUSTD_FIXTURE
  auth_start vireo
  rm -f "$runjj_peer/fleet/outsider.yaml" "$runjj_peer/fleet/fresh.yaml"
  yq -i '.mcp_servers.leaf = "disabled"' "$runjj_peer/fleet/leaf.yaml"
  printf 'mcp_servers:\n  owned: enabled\n' >"$runjj_peer/fleet/owned.yaml"
  auth_push 'durable signer repairs disputed values'
  auth_run 0 published
  [ "$(auth_outcomes leaf | tail -1)" = satisfied ] && ! cmp -s "$auth_mark" "$rjj/bootstrap" ||
    fail "an authorized replacement did not clear the denial"

  # Race a bare publisher against a forged canary record. Its digest and
  # timing would suffice if the consumer read just the journal bytes.
  auth_start vireo
  yq -i '.groups = ["development"]' "$runjj_peer/hosts/vireo.yaml"
  printf 'mcp_servers:\n  probe: enabled\n' >"$runjj_peer/fleet/probe.yaml"
  auth_digest=$(fleet_item_digest "$(fleet_fold "$runjj_peer" vireo)" mcp_servers.probe)
  auth_entry=$(jq -cn --arg at "$(fleet_now)" --arg d "$auth_digest" \
    '{item:"mcp_servers.probe", digest:$d, outcome:"satisfied", at:$at}')
  fleet_journal_append "$runjj_peer" wren "$auth_entry" || fail "could not stage the canary record"
  fleet_canary_gate "$runjj_peer" mcp_servers.probe "$auth_digest" 0 "$(fleet_now)" wren ||
    fail "the fixture does not exercise positive canary evidence"
  auth_push 'wrong journal owner'
  auth_remote=$(fleet_vcs_head_origin "$runjj_peer")
  printf '# concurrent local work\n' >"$vireo/groups/development.yaml"
  jj -R "$vireo" describe -m 'concurrent local work' >/dev/null
  auth_local=$(jj -R "$vireo" log -r @ --no-graph -T commit_id)
  jj -R "$vireo" bookmark set main -r "$auth_local" >/dev/null
  jj -R "$vireo" new "$auth_local" >/dev/null
  auth_rc=0
  auth_out=$(runjj_lib vireo fleet_vcs_publish "$vireo" "$auth_local" 2>&1) || auth_rc=$?
  [ "$auth_rc" -eq 65 ] && printf '%s\n' "$auth_out" | grep -Fq 'not fully authorized' &&
    [ "$(fleet_vcs_head_origin "$vireo")" = "$auth_remote" ] &&
    [ "$("$REAL_GIT" -C "$rjj/remote.git" rev-parse main)" = "$auth_remote" ] ||
    fail "stale-push recovery published unverified records: $auth_out"
  auth_run 65 journal/wren/
  auth_start wren
  fleet_journal_append "$runjj_peer" wren "$(jq -cn --arg at "$(fleet_now)" '{outcome:"alive",at:$at}')"
  auth_push 'owner heartbeat leaves the false record in place'
  auth_run 65 journal/wren/
  [ -z "$(auth_outcomes probe)" ] || fail "the forged canary record reached convergence"
  auth_start wren
  rm -f "$runjj_peer"/journal/wren/*.yaml
  auth_push 'withdraw the false record'
  auth_start wren
  fleet_journal_append "$runjj_peer" wren "$auth_entry"
  auth_push 'real canary evidence'
  auth_run 0 published
  [ "$(auth_outcomes probe | tail -1)" = satisfied ] || fail "the owner could not repair canary evidence"

  auth_sha=1234567890123456789012345678901234567890
  jq -n --arg sha "$auth_sha" '{sha:$sha,version:"9.9.9",updated_by:"wren"}' >"$rjj/pin"
  auth_start vireo
  fleet_applied_record "$runjj_peer" wren plugins.roundhouse "$auth_sha"
  auth_push 'wrong applied owner'
  for pass in first retry; do
    auth_run 65 applied/wren.yaml
    auth_rc=0
    auth_out=$(runjj vireo "$cli" fleet-adopt-pin roundhouse "$rjj/pin" 2>/dev/null) || auth_rc=$?
    [ "$auth_rc" -eq 65 ] && printf '%s\n' "$auth_out" | jq -e '.adopted == false' >/dev/null ||
      fail "$pass adopted a pin on another host's signature"
  done
  auth_start wren
  rm -f "$runjj_peer/applied/wren.yaml"
  auth_push 'withdraw the false pin'
  auth_start wren
  fleet_applied_record "$runjj_peer" wren plugins.roundhouse "$auth_sha"
  auth_push 'owner attests to the pin'
  auth_run 0 published
  # Exercise the advisory command's own walk without a checkpoint.
  rm -f "$auth_mark"
  runjj vireo "$cli" fleet-adopt-pin roundhouse "$rjj/pin" | jq -e '.adopted == true' >/dev/null ||
    fail "a reviewed owner-signed pin was not adopted"
  auth_dirty=abcdefabcdefabcdefabcdefabcdefabcdefabcd
  fleet_applied_record "$vireo" wren plugins.roundhouse "$auth_dirty"
  jq -n --arg sha "$auth_dirty" '{sha:$sha,version:"9.9.9",updated_by:"wren"}' >"$rjj/pin"
  auth_rc=0
  runjj vireo "$cli" fleet-adopt-pin roundhouse "$rjj/pin" >/dev/null 2>&1 || auth_rc=$?
  [ "$auth_rc" -eq 65 ] || fail "an unsigned working-copy record authorized a pin"
}

if [ "$real_jj_ok" = true ] && section_part 8; then
  p0jj_block authorization p0jj_authorization \
    'authorization outlives fetch, trustd and recovery; canary and pin evidence require the owner'
fi
if [ "$real_jj_ok" = true ] && section_part 2; then
  p0jj_block prune-seeded p0jj_prune_seeded 'seeded dependency prune: preview, bulk disown, no prune after'
  p0jj_block tombstone p0jj_tombstone 'capped tombstone uninstall, then silent'
  p0jj_block takeover p0jj_takeover 'dead-holder lock takeover, alerted and published'
  p0jj_block compaction p0jj_compaction \
    'alert compaction refused over a layer edit, published, idempotent'
  p0jj_block disown p0jj_disown 'host-only disown: dry run, refusal, publish, no prune after'
  p0jj_block publication p0jj_publication 'malformed layers stay local and publication preserves both main tips'
fi
if [ "$real_jj_ok" = true ] && section_part 3; then
  p0jj_block aging p0jj_aging 'evidence aging previewed by --dry-run, then published'
  p0jj_block compact-journal p0jj_compact_journal \
    'journal compaction: dry run by default, --apply publishes'
  p0jj_block abort p0jj_abort 'a pass aborted mid-apply still lands its queued applied/ and journal records'
  p0jj_block verbs p0jj_verb_refusals \
    'publishing verbs refuse a diverged main, a live lock and a foreign edit'
fi
if [ "$real_jj_ok" = true ] && section_part 4; then
  p0jj_block ratchet-wedge p0jj_ratchet_wedge \
    'mac-studio: abandoned materialized local work never wedges reviewed-ref'
  p0jj_block ratchet-legacy p0jj_ratchet_legacy \
    'legacy marks re-anchored when proved: mac-studio and iris-wsl shapes'
fi
if [ "$real_jj_ok" = true ] && section_part 5; then
  p0jj_block ratchet-unprovable p0jj_ratchet_unprovable \
    'unprovable legacy mark held, alerted, doctored, and the printed re-point recovers it'
  p0jj_block ratchet-rewind p0jj_ratchet_rewind \
    'a rewound origin refused, in the current and the legacy format'
fi
if [ "$real_jj_ok" = true ] && section_part 6; then
  p0jj_block ratchet-diverge p0jj_ratchet_diverge \
    'an origin forked from below the pushed head refused'
  p0jj_block catchup p0jj_catchup \
    'catch-up across a re-root: legacy local mark re-anchored when proved, refused when not'
fi
if [ "$real_jj_ok" = true ] && section_part 7; then
  p0jj_block plugins p0jj_plugins \
    'plugins skip the canary; the fast pass follows a moved marketplace, owned and not'
fi
