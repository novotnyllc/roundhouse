# roundhouse self-check — §10.4/§10.6/§10.7 against real jj: the private-remote
# gate on posture.yaml, the redaction sweep over a real push range, the hook
# trust gate end to end, symlink detection over the jj tree, and every doctor
# row — clean first, then one broken store per row.
#
# Sourced by scripts/test-roundhouse in a fixed order, after
# tests/90-jj-bootstrap.sh, whose key/roster/KRL fixture generator and real-jj
# gate this section reuses; not a standalone test file.
# shellcheck shell=bash
#
# Six parts, so none nears the 10-minute test cap on a macOS runner: 1 the
# first-push gate, its re-point, the hook gate, the symlink walk and the
# sweep's first two refusals; 2 the rest of the redaction sweep; 3 doctor clean
# and its first broken stores; 4 the rest; 5 the §7 rows fired; 6 the batched
# sweep. Parts 1-5 each build their own fresh fleet (docjj_setup).
# roundhouse-test: parts=6

docjj_root="$tmp/fleet-doctor-jj"
mkdir -p "$docjj_root"

if [ "$real_jj_ok" != true ]; then
  printf '\n'
  printf '========================================================================\n'
  printf 'NOTICE: real-jj guards and doctor block skipped\n'
  printf '  required: jj >= 0.43 and yq   found: jj %s, yq %s\n' \
    "${real_jj_version:-none}" "${real_yq:-none}"
  printf '  §10.4 the sweep, §10.6 the guards and §10.7 doctor are UNVERIFIED.\n'
  printf '========================================================================\n'
  printf '\n'
fi

# --- the fixture every block starts from ------------------------------------
# docjj_setup NAME — a fresh fleet of one host (vireo) under $docjj_root/NAME:
# remote added, host enrolled, fleet and host layers written, the remote's
# visibility NOT yet verified and nothing published. That is the state the
# first-push gate starts from; docjj_publish builds the state it leaves once it
# opens, directly, for the blocks that only need a published store. Defines the
# helpers every block uses.
docjj_setup() {
  PATH="$tmp/bin:$(dirname "$real_jj"):$(dirname "$real_yq"):$PATH"
  export PATH
  # shellcheck source=/dev/null
  ROUNDHOUSE_LIB_ONLY=1 . "$cli"

  rjj="$docjj_root/$1"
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
  # read must run in the SAME XDG root as the write that produced it — which
  # is exactly what doctor's config-pins row depends on.
  export XDG_CONFIG_HOME="$rjj/xdg"
  export HOME="$rjj/home"
  mkdir -p "$HOME"

  rjj_key vireo
  rjj_krl seed.krl
  "$REAL_GIT" init -q --bare -b main "$rjj/remote.git"

  doc="$rjj/vireo/store"
  docjj() {
    env ROUNDHOUSE_FLEET_STORE="$doc" \
      ROUNDHOUSE_FLEET_SIGNING_KEY="$rjj/vireo-key" \
      ROUNDHOUSE_SELFTEST=1 ROUNDHOUSE_TRUST_ROOT="$rjj/vireo" \
      "$@"
  }
  docjj_lib() {
    env ROUNDHOUSE_FLEET_STORE="$doc" \
      ROUNDHOUSE_FLEET_SIGNING_KEY="$rjj/vireo-key" \
      ROUNDHOUSE_SELFTEST=1 ROUNDHOUSE_TRUST_ROOT="$rjj/vireo" \
      bash -c 'ROUNDHOUSE_LIB_ONLY=1 . "$0"; shift; "$@"' "$cli" -- "$@"
  }
  docjj_probe() {
    # The visibility probe is a TEST hook, inert without the suite's own
    # kill-switch: relocating what proves a remote private is relocating a
    # gate, and a stray environment variable must never be able to do that.
    env ROUNDHOUSE_SELFTEST=1 ROUNDHOUSE_FLEET_VISIBILITY_PROBE="$1" \
      ROUNDHOUSE_FLEET_STORE="$doc" \
      ROUNDHOUSE_FLEET_SIGNING_KEY="$rjj/vireo-key" \
      ROUNDHOUSE_SELFTEST=1 ROUNDHOUSE_TRUST_ROOT="$rjj/vireo" \
      "$cli" fleet-verify-remote
  }
  docjj_doctor() {
    # Doctor is READ-ONLY and its exit status is the contract: 0 clean, 1
    # with findings. Both are captured, never asserted from the text alone.
    docjj_status=0
    docjj_rows=$(CODEX_HOME="$HOME/.codex" \
      CODEX_HOOK_SCENARIO=${CODEX_HOOK_SCENARIO:-untrusted} \
      CODEX_HOOK_WRITES_FILE="$rjj/doctor-hook-writes" CODEX_HOOK_ORDER_FILE="$rjj/doctor-hook-writes" \
      docjj "$cli" fleet-doctor 2>&1) || docjj_status=$?
    printf '%s\n' "$docjj_rows"
  }
  docjj_row_ok() {
    printf '%s\n' "$docjj_rows" | grep -qE "^ok +$1 " ||
      fail "doctor row $1 did not pass on a clean store: $(printf '%s\n' "$docjj_rows" | grep -E "$1 " || printf '<absent>')"
  }
  docjj_row_fires() {
    printf '%s\n' "$docjj_rows" | grep -qE "^FINDING +$1 " ||
      fail "doctor row $1 did not fire when it should have"
    [ "$docjj_status" -eq 1 ] ||
      fail "doctor exited $docjj_status with a finding on its $1 row"
  }

  mkdir -p "$rjj/vireo"
  printf 'name: vireo\ndomain: fleet.example.invalid\n' \
    >"$rjj/vireo/identity.yaml"
  docjj "$cli" fleet-init >/dev/null || fail "fleet-init failed"
  jj -R "$doc" git remote add origin "$rjj/remote.git" >/dev/null
  docjj "$cli" fleet-enroll >/dev/null || fail "fleet-enroll failed"

  mkdir -p "$doc/hosts"
  cat >"$doc/fleet.yaml" <<'YAML'
policy:
  fast_interval_minutes: 20
  fast_jitter_minutes: 5
  cadence_hours: 12
  jitter_minutes: 90
plugins:
  ponytail: enabled
hooks:
  commit-guard: enabled
  ponytail/session-start: enabled
YAML
  printf 'platform: macos\ngroups: [development]\nhostname: vireo.invalid\nuser: claire\n' \
    >"$doc/hosts/vireo.yaml"

  docjj_sweep_commit() {
    # One described commit carrying $1 as its description, on top of main.
    printf '%s\n' "$2" >"$doc/hosts/vireo.yaml"
    jj -R "$doc" describe -m "$1" >/dev/null
    jj -R "$doc" bookmark set main \
      -r "$(jj -R "$doc" log -r @ --no-graph -T 'commit_id')" >/dev/null
    jj -R "$doc" new "$(docjj_lib fleet_vcs_heads_local "$doc")" >/dev/null
  }
  docjj_host_yaml='platform: macos
groups: [development]
hostname: vireo.invalid
user: claire
'
  docjj_stage() {
    # One described, trailered commit on main, published only when asked:
    # doctor reads the reviewed ref, which is the local bookmark head.
    jj -R "$doc" describe -m "$1

$(docjj_lib fleet_vcs_trailers vireo scheduled/agent "$1" -)" >/dev/null
    jj -R "$doc" bookmark set main \
      -r "$(jj -R "$doc" log -r @ --no-graph -T 'commit_id')" >/dev/null
    jj -R "$doc" new "$(docjj_lib fleet_vcs_heads_local "$doc")" >/dev/null
  }
  docjj_fleet_yaml() {
    cat >"$doc/fleet.yaml" <<YAML
policy:
  fast_interval_minutes: 20
  fast_jitter_minutes: 5
  cadence_hours: 12
  jitter_minutes: 90
plugins:
  ponytail: enabled
hooks:
  ponytail/session-start: enabled
$1
YAML
  }
}

docjj_publish() {
  # The remote verified private, and the first run published: what the gate
  # leaves once it opens, without replaying its three verdicts.
  docjj_probe 'printf "Permission denied (publickey)\n" >&2; exit 128' >/dev/null ||
    fail "the remote of the fixture fleet did not verify as private"
  docjj "$cli" fleet-run --fast >/dev/null ||
    fail "the first fleet-run on the fixture fleet failed"
}

docjj_approve_plugin() {
  # The ponytail plugin approval this host holds — the stand-in part 1's hook
  # gate explains — so the plugin-delivered hook is trusted.
  docjj_lib fleet_applied_record "$doc" vireo plugins.ponytail sha-pony \
    "$(docjj_lib fleet_now)"
}

docjj_doctor_setup() {
  # The store part 3's clean baseline reads, built directly: published, the
  # plugin-delivered hook trusted, the standalone hook out of the layers.
  docjj_approve_plugin
  docjj_fleet_yaml ''
  docjj_publish
}

docjj_block() {
  # docjj_block NAME BODY-FUNCTION OK-TEXT — one block, in its own subshell
  # over its own fleet, with its own OK line.
  printf 'real-jj: %s (jj %s)\n' "$1" "$real_jj_version"
  (
    set -eu
    fail() {
      printf 'FAIL: real-jj: %s\n' "$*" >&2
      exit 1
    }
    docjj_setup "$1"
    "$2"
    printf 'real-jj: OK (%s)\n' "$3"
  ) || fail "real-jj guards and doctor block failed (see the FAIL: real-jj: line above)"
}

docjj_gates() {
  # --- §10.6 the private-remote first-push gate, BEFORE anything publishes -
  # The logic carries verbatim from v1; only its reads change. The flag lives
  # host-local in store.local/posture.yaml, the remote is read with
  # `jj git remote list`, and "never pushed" is `present(main@origin)` empty
  # — no `git remote get-url`, no `git show-ref`.
  docjj_status=0
  docjj_out=$(docjj "$cli" fleet-run --fast 2>&1) || docjj_status=$?
  [ "$docjj_status" -ne 0 ] ||
    fail "the first push went out with the remote's visibility unverified"
  case $docjj_out in
    *'verified-private remote'*) ;;
    *) fail "the first-push refusal did not say what it wanted: $docjj_out" ;;
  esac
  [ -z "$(jj -R "$doc" log -r 'present(main@origin)' --no-graph -T 'commit_id')" ] ||
    fail "the refused run pushed anyway"

  # A FAILED PROBE IS NOT EVIDENCE OF PRIVACY. Three verdicts, and only one
  # of them opens the gate.
  docjj_status=0
  docjj_probe 'exit 0' >/dev/null 2>&1 || docjj_status=$?
  [ "$docjj_status" -eq 65 ] ||
    fail "a remote answering unauthenticated reads was accepted as private"
  [ "$(docjj_lib fleet_posture_get remote_visibility_reason)" = public ] ||
    fail "the public verdict was not recorded"
  docjj_status=0
  docjj_probe 'printf "could not resolve host\n" >&2; exit 128' >/dev/null 2>&1 ||
    docjj_status=$?
  [ "$docjj_status" -eq 65 ] ||
    fail "an unreachable remote satisfied the first-push gate"
  [ "$(docjj_lib fleet_posture_get remote_visibility_reason)" = probe-inconclusive ] ||
    fail "an inconclusive probe was not recorded as inconclusive"
  docjj_probe 'printf "Permission denied (publickey)\n" >&2; exit 128' >/dev/null ||
    fail "an authentication refusal did not verify the remote as private"
  [ "$(docjj_lib fleet_posture_get remote_visibility_verified)" = true ] ||
    fail "the auth-required verdict did not open the gate"

  docjj_out=$(docjj "$cli" fleet-run --fast) ||
    fail "the run failed once the remote was verified: $docjj_out"
  case $docjj_out in
    *published*) ;;
    *) fail "the run did not publish after the gate opened: $docjj_out" ;;
  esac

  # --- §10.6 a RE-POINT lands the remote, defers the push, re-arms the gate --
  # Both faces of fleet-set-remote in one move. The store has already pushed to
  # origin, so main@origin is non-empty; jj keys that ref by remote NAME, so a
  # re-point to a NEW URL leaves it naming the OLD remote's tip. The old gate
  # read that as "already pushed" and skipped the posture check, publishing to
  # a possibly-public remote ungated; the old set-remote also pushed inline and
  # rolled the remote back on refusal, which is what deadlocked a fresh
  # bootstrap. Now the remote is LANDED, the push DEFERRED, the posture
  # invalidated, and the URL-keyed gate refuses until the new remote is
  # verified.
  "$REAL_GIT" init -q --bare -b main "$rjj/remote2.git"
  # A browser artifact committed and deleted in history still refuses the move.
  docjj_op=$(jj -R "$doc" op log --no-graph -n1 -T 'id.short(16)')
  mkdir -p "$doc/findings/vireo/browser"
  printf 'inert\n' >"$doc/findings/vireo/browser/note.txt"
  docjj_stage 'inert browser artifact'
  rm -r "$doc/findings/vireo/browser"
  docjj_stage 'and it is deleted again'
  docjj_status=0
  docjj_out=$(docjj "$cli" fleet-set-remote "$rjj/remote2.git" 2>&1) || docjj_status=$?
  [ "$docjj_status" -eq 65 ] ||
    fail "fleet-set-remote moved a store whose history held a browser artifact: $docjj_out"
  case $docjj_out in
    *'browser-cookie artifact'*) ;;
    *) fail "the move refusal did not name the artifact: $docjj_out" ;;
  esac
  jj -R "$doc" op restore "$docjj_op" >/dev/null 2>&1 ||
    fail "could not restore the store after the artifact fixture"
  # A prohibited path introduced by the migration commit itself (the working
  # copy the move describes and advances main to) is swept too.
  docjj_op=$(jj -R "$doc" op log --no-graph -n1 -T 'id.short(16)')
  mkdir -p "$doc/findings/vireo/browser"
  printf 'inert\n' >"$doc/findings/vireo/browser/note.txt"
  docjj_status=0
  docjj_out=$(docjj "$cli" fleet-set-remote "$rjj/remote2.git" 2>&1) || docjj_status=$?
  [ "$docjj_status" -eq 65 ] ||
    fail "fleet-set-remote moved a store whose migration commit held a browser artifact: $docjj_out"
  case $docjj_out in
    *'browser-cookie artifact'*) ;;
    *) fail "the migration-commit refusal did not name the artifact: $docjj_out" ;;
  esac
  rm -r "$doc/findings/vireo/browser"
  jj -R "$doc" op restore "$docjj_op" >/dev/null 2>&1 ||
    fail "could not restore the store after the migration-commit fixture"
  docjj_status=0
  docjj_out=$(docjj "$cli" fleet-set-remote "$rjj/remote2.git" 2>&1) || docjj_status=$?
  [ "$docjj_status" -eq 0 ] ||
    fail "fleet-set-remote to a fresh remote failed instead of landing it: $docjj_out"
  case $docjj_out in
    *'nothing pushed yet'*) ;;
    *) fail "fleet-set-remote did not defer the first push: $docjj_out" ;;
  esac
  # jj canonicalizes a local remote path (/var → /private/var on macOS), so
  # compare against the realpath jj actually stores, not the literal.
  [ "$(docjj_lib fleet_remote_url "$doc")" = "$(cd "$rjj/remote2.git" && pwd -P)" ] ||
    fail "fleet-set-remote did not land the new origin URL locally"
  [ -z "$("$REAL_GIT" -C "$rjj/remote2.git" show-ref 2>/dev/null)" ] ||
    fail "fleet-set-remote PUSHED to the new remote instead of deferring the first push"
  # The gate refuses the re-pointed remote even though main@origin is a stale
  # non-empty ref — the skip is closed.
  docjj_status=0
  docjj_lib fleet_first_push_gate "$doc" >/dev/null 2>&1 || docjj_status=$?
  [ "$docjj_status" -eq 65 ] ||
    fail "the URL-keyed gate did not refuse the re-pointed unverified remote (got $docjj_status)"
  # Once the NEW remote is verified, the gate opens for it.
  docjj_probe 'printf "Permission denied (publickey)\n" >&2; exit 128' >/dev/null ||
    fail "verifying the re-pointed remote did not record its posture"
  docjj_status=0
  docjj_lib fleet_first_push_gate "$doc" >/dev/null 2>&1 || docjj_status=$?
  [ "$docjj_status" -eq 0 ] ||
    fail "the gate stayed shut after the new remote was verified (got $docjj_status)"
  # Put origin back so the hook gate below keeps using the original remote.
  jj -R "$doc" git remote set-url origin "$rjj/remote.git" >/dev/null
  docjj_probe 'printf "Permission denied (publickey)\n" >&2; exit 128' >/dev/null || :

  # --- §5.1.3 the hook trust gate, end to end ---
  # Both hooks are enabled in the layers. Neither may run: the standalone one
  # has no trusted source and no install path, and the plugin-delivered one
  # rides a plugin whose approval this host does not hold.
  docjj_journal="$doc/journal/vireo"
  for docjj_hook in 'hooks.commit-guard' 'hooks.ponytail/session-start'; do
    grep -rhq "item: $docjj_hook" "$docjj_journal" ||
      fail "$docjj_hook was never reviewed or journaled"
    [ -z "$(docjj_lib fleet_applied_digest "$doc" vireo "$docjj_hook")" ] ||
      fail "$docjj_hook was applied with no trust behind it"
  done
  grep -rlq . "$doc/alerts/vireo" 2>/dev/null &&
    grep -rhq 'enabled_but_untrusted' "$doc/alerts/vireo" ||
    fail "an untrusted enabled hook was held silently instead of being reported"
  # THE TRANSIENT WINDOW, which is what made `hooks` a held category until the
  # gate existed: nothing was installed and then removed either. The store's
  # own applied record is the only place an install is ever recorded, and a
  # standalone hook has no other side effect to look for.
  ! grep -rhq 'hooks.commit-guard' "$doc/applied" 2>/dev/null ||
    fail "a standalone hook reached applied/ at any point"

  # Approving the plugin approves its hooks (§5.1.3), and "approval this host
  # holds" is this host's own applied record — which an item reaches only by
  # passing this host's review, canary and apply gates. The install itself is
  # stood in for: `claude` is not on a CI runner, and what is under test is
  # the gate's reading of the record rather than the plugin installer.
  docjj_lib fleet_applied_record "$doc" vireo plugins.ponytail sha-pony \
    "$(docjj_lib fleet_now)"
  docjj "$cli" fleet-run --fast >/dev/null ||
    fail "the run failed after the plugin approval landed"
  [ -n "$(docjj_lib fleet_applied_digest "$doc" vireo 'hooks.ponytail/session-start')" ] ||
    fail "a hook riding an approved plugin was still refused"
  [ -z "$(docjj_lib fleet_applied_digest "$doc" vireo hooks.commit-guard)" ] ||
    fail "the standalone hook was trusted alongside the plugin-delivered one"

  # --- §10.6 store-symlink detection, over the TRACKED tree ---
  # Re-implemented: the v1 walk was a raw `git ls-tree -r <status-ref>`, a
  # banned git call against a deleted ref. And the detector must be scoped to
  # the tracked tree, because jj 0.44's own config migration leaves a symlink
  # into $HOME inside `.jj/`.
  ln -s /etc/passwd "$doc/hosts/evil.yaml"
  jj -R "$doc" describe -m "a symlink lands in the tree

$(docjj_lib fleet_vcs_trailers vireo interactive/human 'symlink fixture' -)" >/dev/null
  docjj_head=$(jj -R "$doc" log -r @ --no-graph -T 'commit_id')
  docjj_links=$(docjj_lib fleet_store_symlinks "$doc" "$docjj_head")
  printf '%s\n' "$docjj_links" | grep -Fqx hosts/evil.yaml ||
    fail "the jj-tree symlink walk missed a symlink in the store: $docjj_links"
  printf '%s\n' "$docjj_links" | grep -q '\.jj/' &&
    fail "the symlink walk left the tracked tree and reported jj's own plumbing"
  # The caller-relative trap: `jj file list` without a template prints paths
  # relative to the CALLER's directory, and the walk must not.
  case $docjj_links in
    /* | ../*) fail "the symlink walk reported caller-relative paths: $docjj_links" ;;
  esac
  jj -R "$doc" abandon -r @ >/dev/null
  rm -f "$doc/hosts/evil.yaml"
  jj -R "$doc" new "$(docjj_lib fleet_vcs_heads_local "$doc")" >/dev/null

  # --- §10.4 the redaction sweep, over the range about to be published ---
  # fleet_vcs_trailers does NOT do this: it collapses newlines so the block
  # stays parseable and nothing more. The sweep is the enforcement point.
  docjj_sweep_commit "converge on vireo

roundhouse-host: vireo
roundhouse-session: scheduled/agent
roundhouse-intent: rotate ghp_0123456789abcdefghij
roundhouse-items: -" "$docjj_host_yaml"
  docjj_status=0
  docjj_out=$(docjj "$cli" fleet-run --fast 2>&1) || docjj_status=$?
  [ "$docjj_status" -ne 0 ] ||
    fail "a token quoted into a roundhouse-intent trailer was published"
  case $docjj_out in
    *'secret class'*) ;;
    *) fail "the sweep refusal did not name what it matched: $docjj_out" ;;
  esac
  case $docjj_out in
    *'description line 5'*) ;;
    *) fail "the sweep refusal did not name the line within the description: $docjj_out" ;;
  esac
  case $docjj_out in
    *abandon* | *'op restore'*) ;;
    *) fail "the sweep refusal did not give the recovery command: $docjj_out" ;;
  esac
  # §10.4's own remedy cannot un-publish, so the refusal has to bite before
  # the wire — and nothing may have gone out.
  [ "$(jj -R "$doc" log -r 'present(main@origin)' --no-graph -T 'commit_id')" != \
    "$(docjj_lib fleet_vcs_heads_local "$doc")" ] ||
    fail "the sweep refused after the push rather than before it"

  # The 400-byte cap on replicated free text, on the same walk.
  jj -R "$doc" abandon -r "$(docjj_lib fleet_vcs_heads_local "$doc")" >/dev/null
  jj -R "$doc" bookmark set main \
    -r "$(jj -R "$doc" log -r 'present(main@origin)' --no-graph -T 'commit_id')" >/dev/null
  jj -R "$doc" new "$(docjj_lib fleet_vcs_heads_local "$doc")" >/dev/null
  docjj_long=$(awk 'BEGIN { while (n++ < 401) printf "x" }')
  docjj_sweep_commit "converge on vireo

roundhouse-host: vireo
roundhouse-session: scheduled/agent
roundhouse-intent: $docjj_long
roundhouse-items: -" "$docjj_host_yaml"
  docjj_status=0
  docjj_out=$(docjj "$cli" fleet-run --fast 2>&1) || docjj_status=$?
  [ "$docjj_status" -ne 0 ] ||
    fail "a 401-byte roundhouse-intent trailer was published"
  case $docjj_out in
    *'exceeds 400 bytes'*) ;;
    *) fail "the cap refusal did not say what it capped: $docjj_out" ;;
  esac
}

docjj_sweep() {
  # The rest of the redaction sweep, over a published store with the working
  # copy on main — where part 1's refusals leave it once their commits are
  # dropped.
  docjj_publish
  jj -R "$doc" new "$(docjj_lib fleet_vcs_heads_local "$doc")" >/dev/null

  # …and the other direction, over the same real range: a description that
  # quotes a COMMIT ID THIS STORE CONTAINS publishes. `fleet-checkpoint`'s own
  # description quotes one, and the entropy heuristic read it as single-case
  # hex and refused the guarded publish — which is how a guard teaches people
  # to route around it.
  #
  # The exemption is PROVED, not inferred from shape: a 40-character
  # lowercase-hex credential and a commit id are the same string, so the
  # sweep asks the repository. That is why this fixture quotes a REAL id out
  # of this store rather than a plausible-looking constant, and why the two
  # refusals below still stand.
  docjj_real=$(jj -R "$doc" log -r 'present(main@origin)' --no-graph -T 'commit_id')
  [ "${#docjj_real}" -eq 40 ] ||
    fail "the fixture commit id is not 40 hex: $docjj_real"
  docjj_sweep_commit "checkpoint 3 through $docjj_real

roundhouse-host: vireo
roundhouse-session: scheduled/agent
roundhouse-intent: seal through $docjj_real
roundhouse-items: -" "$docjj_host_yaml
groups: [development]
"
  docjj_out=$(docjj "$cli" fleet-run --fast 2>&1) ||
    fail "the sweep refused a description quoting a commit id this store contains: $docjj_out"
  [ "$(jj -R "$doc" log -r 'present(main@origin)' --no-graph -T 'commit_id')" = \
    "$(docjj_lib fleet_vcs_heads_local "$doc")" ] ||
    fail "the content-address description did not reach the remote"

  # A 40-hex token this store CANNOT resolve is not a content address, and a
  # 64-hex digest has no cheap proof available either. Both still refuse —
  # this is the pair that keeps the exemption from being a hex pass.
  for docjj_notaddr in 8e765ed0c1b24a97ff3d6e5a0b1c2d3e4f506172 \
    9f2c1a4b7e0d3856af91cc42b7e5d80613a4f29cbd75e01834a6c9b2df75e013; do
    jj -R "$doc" abandon -r "$(docjj_lib fleet_vcs_heads_local "$doc")" >/dev/null
    jj -R "$doc" bookmark set main \
      -r "$(jj -R "$doc" log -r 'present(main@origin)' --no-graph -T 'commit_id')" >/dev/null
    jj -R "$doc" new "$(docjj_lib fleet_vcs_heads_local "$doc")" >/dev/null
    docjj_sweep_commit "converge on vireo

roundhouse-host: vireo
roundhouse-session: scheduled/agent
roundhouse-intent: seal through $docjj_notaddr
roundhouse-items: -" "$docjj_host_yaml
groups: [development]
"
    docjj_status=0
    docjj_out=$(docjj "$cli" fleet-run --fast 2>&1) || docjj_status=$?
    [ "$docjj_status" -ne 0 ] ||
      fail "a hex token this store cannot resolve was published as a content address: $docjj_notaddr"
    case $docjj_out in
      *'secret class'*) ;;
      *) fail "the refusal did not name what it matched for $docjj_notaddr: $docjj_out" ;;
    esac
  done
  jj -R "$doc" abandon -r "$(docjj_lib fleet_vcs_heads_local "$doc")" >/dev/null
  jj -R "$doc" bookmark set main \
    -r "$(jj -R "$doc" log -r 'present(main@origin)' --no-graph -T 'commit_id')" >/dev/null
  jj -R "$doc" new "$(docjj_lib fleet_vcs_heads_local "$doc")" >/dev/null

  # A secret CREATED AND THEN DELETED inside the push range. This is the case
  # the sweep exists for and the one a range diff elides: the working tree is
  # clean by the time anything looks at it.
  mkdir -p "$doc/findings/vireo"
  printf 'quote: |\n  export TOKEN=ghp_0123456789abcdefghij\n' \
    >"$doc/findings/vireo/20260807T0914-leak.yaml"
  docjj_sweep_commit "a finding lands

roundhouse-host: vireo
roundhouse-session: scheduled/agent
roundhouse-intent: finding
roundhouse-items: -" "$docjj_host_yaml"
  rm -f "$doc/findings/vireo/20260807T0914-leak.yaml"
  docjj_sweep_commit "and is deleted again

roundhouse-host: vireo
roundhouse-session: scheduled/agent
roundhouse-intent: cleanup
roundhouse-items: -" "$docjj_host_yaml"
  [ ! -f "$doc/findings/vireo/20260807T0914-leak.yaml" ] ||
    fail "the create-then-delete fixture left the file in the tree"
  docjj_status=0
  docjj_out=$(docjj "$cli" fleet-run --fast 2>&1) || docjj_status=$?
  [ "$docjj_status" -ne 0 ] ||
    fail "a secret created and deleted inside the push range was published"
  case $docjj_out in
    *'findings/vireo/20260807T0914-leak.yaml:2'*) ;;
    *) fail "the sweep did not name the file and the line within it: $docjj_out" ;;
  esac

  # Drop both commits from local history the way the refusal says to, and the
  # push succeeds again — a guard that cannot be recovered from is an outage.
  jj -R "$doc" abandon -r "present(main@origin)..heads(bookmarks(exact:\"main\"))" \
    >/dev/null
  jj -R "$doc" bookmark set main \
    -r "$(jj -R "$doc" log -r 'present(main@origin)' --no-graph -T 'commit_id')" >/dev/null
  jj -R "$doc" new "$(docjj_lib fleet_vcs_heads_local "$doc")" >/dev/null
  docjj "$cli" fleet-run --fast >/dev/null ||
    fail "the store did not recover after the swept commits were abandoned"
}

docjj_doctor_clean() {
  # Doctor reads a published store whose plugin-delivered hook is trusted.
  docjj_approve_plugin
  docjj_publish

  # --- §10.7 doctor, clean: every row's NON-FIRING case, in one run ---
  # The standalone hook is a genuine finding, so it comes out of the layers
  # before the baseline and goes back in below as that row's firing case.
  docjj_fleet_yaml ''
  docjj "$cli" fleet-run --fast >/dev/null ||
    fail "the run failed after the standalone hook left the layers"

  # The poll-floor row is READ-ONLY like every other: it reads the remote
  # with `git ls-remote` and never fetches — no ref and no object written,
  # not even the floor's private ref.
  # Doctor never reads that ref, so the clean baseline runs once, after it is
  # deleted and the refs and objects are snapshotted, and is the read-only
  # proof too.
  git -C "$doc" update-ref -d refs/roundhouse/poll-floor/main 2>/dev/null || :
  docjj_refs_before=$(git -C "$doc" for-each-ref --format='%(refname) %(objectname)')
  docjj_objects_before=$(git -C "$doc" count-objects -v | grep -E '^(count|in-pack):')
  docjj_doctor >/dev/null
  [ "$docjj_status" -eq 0 ] ||
    fail "doctor found something on a healthy store: $(printf '%s\n' "$docjj_rows" | grep '^FINDING')"
  for docjj_expect in tools genesis-pin config-pins signing-key trust-roots \
    krl privileged-lane trustd-binary head-signature ratchet-replay monotonicity \
    materialization-digest git-cross-check path-identity roster-coherence \
    roster-lines generation reviewed-ref class-enforcement soak revsets working-copy \
    undescribed conflicts conflict-paths store-symlinks \
    host-local-leak description-sweep findings-sweep trailers poll-floor \
    remote-posture run-lock rewrite-messages banned-keys digest raw-git-push \
    revert-signature canary-overrides ssh-fields chezmoi hooks codex-hooks \
    machine-truth clock; do
    docjj_row_ok "$docjj_expect"
  done
  # No schedule row by default: a natively scheduled host is unchanged.
  ! printf '%s\n' "$docjj_rows" | grep -qE '^(ok|FINDING) +schedule ' ||
    fail "doctor reported a schedule row for a host without scheduler: external"
  # `scheduler: "external"` on this host's own entry is healthy, and says so.
  # (platform and groups as the store's hosts/vireo.yaml has them: machine truth)
  jq '.machines.vireo = {platform: "macos", transport: "local", scheduler: "external",
    groups: ["development"], package_managers: []}' \
    "$ROUNDHOUSE_CONFIG" >"$rjj/external-config.json"
  chmod 600 "$rjj/external-config.json"
  ROUNDHOUSE_CONFIG="$rjj/external-config.json" CODEX_HOOK_SCENARIO=disabled docjj_doctor >/dev/null
  [ "$docjj_status" -eq 0 ] ||
    fail "doctor found something on an externally scheduled host: $(printf '%s\n' "$docjj_rows" | grep '^FINDING')"
  printf '%s\n' "$docjj_rows" | grep -qE '^ok +schedule +externally scheduled \(scheduler: external\)' ||
    fail "doctor did not report the host as externally scheduled: $(printf '%s\n' "$docjj_rows" | grep schedule || printf '<absent>')"
  docjj_row_ok codex-hooks
  [ "$(printf '%s\n' "$docjj_rows" | grep -c '^ok ')" -ge 30 ] ||
    fail "doctor printed fewer than the ~30 rows §10.7 tables"
  [ "$(git -C "$doc" for-each-ref --format='%(refname) %(objectname)')" = "$docjj_refs_before" ] ||
    fail "doctor moved or wrote a git ref"
  [ "$(git -C "$doc" count-objects -v | grep -E '^(count|in-pack):')" = "$docjj_objects_before" ] ||
    fail "doctor wrote git objects (its poll-floor row fetched)"
  printf '%s\n' "$docjj_rows" | grep -qE '^ok +poll-floor .*converged reference' ||
    fail "the poll-floor row did not compare the remote main with the converged reference: $(printf '%s\n' "$docjj_rows" | grep poll-floor)"

  # B-3: a checkpoint record without a jj tag is a normal finding, not an
  # arithmetic error from a two-line `grep -c || printf 0` substitution.
  mkdir -p "$doc/checkpoints"
  printf 'checkpoint: untagged\n' >"$doc/checkpoints/untagged.yaml"
  docjj_status=0
  docjj_doctor >/dev/null || docjj_status=$?
  [ "$docjj_status" -eq 1 ] ||
    fail "an untagged checkpoint record did not produce a doctor finding"
  ! printf '%s\n' "$docjj_rows" | grep -Eq 'integer( expression)? expected' ||
    fail "doctor checkpoint arithmetic emitted an integer error: $docjj_rows"
  printf '%s\n' "$docjj_rows" | grep -qE '^FINDING +checkpoint-tags ' ||
    fail "an untagged checkpoint did not fire checkpoint-tags"
  printf '%s\n' "$docjj_rows" | grep -qE '^FINDING +archive-present ' ||
    fail "a checkpoint without an archive ref did not fire archive-present"
  rm -rf "$doc/checkpoints"

  # --- and one broken store per row that can be broken cheaply ---
  # Each of these was observed to fail silently at some point, which is the
  # only reason any of them exists.

  # §5.1.3: an enabled hook nothing trusts is REPORTED, by name.
  docjj_fleet_yaml '  commit-guard: enabled'
  docjj_stage 'a standalone hook returns'
  CODEX_HOOK_SCENARIO=update docjj_doctor >/dev/null
  docjj_row_fires hooks
  docjj_row_fires codex-hooks
  printf '%s\n' "$docjj_rows" | grep -Eq '^FINDING +codex-hooks .*example@test-market \(1 modified\)' ||
    fail "doctor did not report the enabled Codex plugin and its modified hook count"
  [ ! -e "$rjj/doctor-hook-writes" ] || fail "doctor wrote Codex hook trust or ran plugin add"
  docjj_fleet_yaml ''
  docjj_stage 'and leaves again'

  # §7.1: a typo'd KRL path reports every signature `bad`, and a host that
  # can verify nothing converges everything UNVERIFIED. Both read as an
  # attack when they are a missing file, so the skip is surfaced.
  mv "$rjj/vireo/krl" "$rjj/vireo/krl.away"
  docjj_doctor >/dev/null
  docjj_row_fires signature-skip
  mv "$rjj/vireo/krl.away" "$rjj/vireo/krl"

  # §3.1: the pins, by EFFECTIVE value — never by reading a file jj migrated.
  jj -R "$doc" config set --repo ui.paginate auto
  docjj_doctor >/dev/null
  docjj_row_fires config-pins
  jj -R "$doc" config set --repo ui.paginate never

  # §7.5: the store identity is a COMPARISON. Two fleets pointed at one
  # remote is the threat, and only the host-local expected value tells them
  # apart.
  printf 'name: vireo\ndomain: fleet.example.invalid\nstore_id: not-this-fleet\n' \
    >"$rjj/vireo/identity.yaml"
  docjj_doctor >/dev/null
  docjj_row_fires genesis-pin
  printf 'name: vireo\ndomain: fleet.example.invalid\n' \
    >"$rjj/vireo/identity.yaml"
}

docjj_doctor_broken() {
  docjj_doctor_setup

  # §10.6: a host-local file inside the tracked tree is a copy of this
  # machine's identity on every machine.
  cp "$rjj/vireo/identity.yaml" "$doc/identity.yaml"
  jj -R "$doc" describe -m "leak

$(docjj_lib fleet_vcs_trailers vireo interactive/human 'leak fixture' -)" >/dev/null
  jj -R "$doc" bookmark set main \
    -r "$(jj -R "$doc" log -r @ --no-graph -T 'commit_id')" >/dev/null
  jj -R "$doc" new "$(docjj_lib fleet_vcs_heads_local "$doc")" >/dev/null
  docjj_doctor >/dev/null
  docjj_row_fires host-local-leak
  rm -f "$doc/identity.yaml"

  # §5/§8.2b: a run that stops writing trailers degrades every future
  # conflict to an escalation, and an undescribed ancestor of the bookmark
  # refuses to push forever — the brick that keeps coming back.
  jj -R "$doc" describe -m 'no trailers here' >/dev/null
  jj -R "$doc" bookmark set main \
    -r "$(jj -R "$doc" log -r @ --no-graph -T 'commit_id')" >/dev/null
  jj -R "$doc" new "$(docjj_lib fleet_vcs_heads_local "$doc")" >/dev/null
  docjj_doctor >/dev/null
  docjj_row_fires trailers

  # §14: no DSC record carries schema: or schema_version: — swept grep-wide
  # rather than row by row, because the stale-lock refusal record carried the
  # same two keys and its §10.6 row mentioned only the threshold.
  printf 'schema: roundhouse.something\n' >"$doc/hosts/schema-probe.yaml"
  docjj_doctor >/dev/null
  docjj_row_fires banned-keys
  rm -f "$doc/hosts/schema-probe.yaml"

  # §10.6: the run lock, past a threshold that is TWO FULL CADENCES and never
  # anything derived from the fast interval.
  docjj_lock=$(docjj_lib fleet_lock_path)
  mkdir -p "$docjj_lock"
  printf '{"host":"vireo","pid":1,"started_at":"2000-01-01T00:00:00Z"}\n' \
    >"$docjj_lock/meta.json"
  docjj_doctor >/dev/null
  docjj_row_fires run-lock
  rm -rf "$docjj_lock"
  # …and a FRESH lock whose holder is dead: the same verdict the run takes it
  # over by, reported rather than read as "held, under the threshold".
  sleep 1 &
  docjj_dead=$!
  wait "$docjj_dead" 2>/dev/null || :
  mkdir -p "$docjj_lock"
  jq -cn --arg pid "$docjj_dead" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{host:"vireo",pid:($pid|tonumber),started_at:$at,start_time:"Thu Jan  1 00:00:00 1970",
      command:"bash roundhouse fleet-run",nonce:"deadbeef"}' >"$docjj_lock/meta.json"
  docjj_doctor >/dev/null
  docjj_row_fires run-lock
  rm -rf "$docjj_lock"
  docjj_lock_age_hours() {
    # `docjj_lock_age_hours N` — back-date the lock's meta N hours.
    jq -c --arg at "$(date -u -r $(($(date +%s) - $1 * 3600)) +%Y-%m-%dT%H:%M:%SZ 2>/dev/null ||
      date -u -d "@$(($(date +%s) - $1 * 3600))" +%Y-%m-%dT%H:%M:%SZ)" '.started_at = $at' \
      "$docjj_lock/meta.json" >"$doc.meta.tmp" && mv "$doc.meta.tmp" "$docjj_lock/meta.json"
  }
  # …and a LIVE holder past the pass ceiling, though well under the stale
  # threshold: the next run stops it and takes the lock over, so doctor must
  # say so rather than report it ok (fleet_run_pass_ceiling).
  sleep 300 &
  docjj_live=$!
  docjj_lib fleet_lock_acquire "$docjj_lock" "$docjj_live" ||
    fail "could not take the lock for a live fixture holder"
  docjj_lock_age_hours 3
  docjj_doctor >/dev/null
  docjj_row_fires run-lock
  printf '%s\n' "$docjj_rows" | grep -E '^FINDING +run-lock ' | grep -q 'pass ceiling' ||
    fail "doctor did not report a live lock past the pass ceiling: $(printf '%s\n' "$docjj_rows" | grep run-lock)"
  kill "$docjj_live" 2>/dev/null || :
  wait "$docjj_live" 2>/dev/null || :
  rm -rf "$docjj_lock"
  # …and a run whose top-level shell was KILLed while its process group
  # still works, past the ceiling: live (the run does not take it over), but
  # NOT stoppable, so doctor must not promise the next run will stop it.
  docjj_group=$(fixture_group_holder docjj-group) ||
    fail "the process-group fixture did not start"
  docjj_lib fleet_lock_acquire "$docjj_lock" "$docjj_group" ||
    fail "could not take the lock for a process-group fixture holder"
  kill -KILL "$docjj_group" 2>/dev/null || :
  docjj_tries=0
  while kill -0 "$docjj_group" 2>/dev/null && [ "$docjj_tries" -lt 50 ]; do
    sleep 0.1
    docjj_tries=$((docjj_tries + 1))
  done
  docjj_lock_age_hours 3
  docjj_doctor >/dev/null
  docjj_row_fires run-lock
  printf '%s\n' "$docjj_rows" | grep -E '^FINDING +run-lock ' | grep "process group $docjj_group, its top-level pid gone" |
    grep -q 'cannot prove it is the recorded run' ||
    fail "doctor did not report a KILLed run's working group past the ceiling: $(printf '%s\n' "$docjj_rows" | grep run-lock)"
  fixture_group_kill "$docjj_group" docjj-group
  rm -rf "$docjj_lock"

  # jj#9571: a raw `git push` from the colocated repo bypasses every guard in
  # fleet_vcs_publish, and jj's own refusal is not self-enforcing. Comparing
  # the two sides' commits is not the check — jj auto-imports git refs, so a
  # divergence heals before anything sees it. The configuration that makes a
  # raw push easy does not heal.
  "$REAL_GIT" -C "$doc" config remote.origin.push 'refs/heads/*:refs/heads/*'
  docjj_doctor >/dev/null
  docjj_row_fires raw-git-push
  "$REAL_GIT" -C "$doc" config --unset remote.origin.push
}

docjj_doctor_fired() {
  docjj_doctor_setup

  # --- the §7 rows, FIRED. Every one of these appeared only in the clean
  #     baseline (part 3), which is an assertion a `return 0` also passes.

  # §7.1/§7.3 head-signature, ratchet-replay AND path-identity: an UNSIGNED
  # commit on main, touching a LAYER FILE THAT CARRIES ITEMS.
  #
  # The layer file matters. `fleet_run_signature_holds` emits a hold per ITEM
  # the touched file contributes, so a commit that only rewrites host FACTS
  # (`platform`, `groups`, `hostname`, `user` — all scalars) contributes no
  # items and produces no holds however badly it verifies. That is also why
  # a path-identity violation on an evidence path cannot fire this row: no
  # item resolves from `journal/<h>/`, so there is nothing to hold.
  docjj_fleet_yaml '  unsigned-probe: enabled'
  jj -R "$doc" --config signing.behavior=drop describe -m "unsigned hand edit

$(docjj_lib fleet_vcs_trailers vireo interactive/human 'unsigned fixture' -)" \
    >/dev/null
  jj -R "$doc" bookmark set main \
    -r "$(jj -R "$doc" log -r @ --no-graph -T 'commit_id')" >/dev/null
  jj -R "$doc" new "$(docjj_lib fleet_vcs_heads_local "$doc")" >/dev/null
  docjj_doctor >/dev/null
  docjj_row_fires head-signature
  docjj_row_fires ratchet-replay
  docjj_row_fires path-identity
  jj -R "$doc" abandon -r 'present(main@origin)..heads(bookmarks(exact:"main"))' \
    >/dev/null
  jj -R "$doc" bookmark set main \
    -r "$(jj -R "$doc" log -r 'present(main@origin)' --no-graph -T 'commit_id')" \
    >/dev/null
  jj -R "$doc" new "$(docjj_lib fleet_vcs_heads_local "$doc")" >/dev/null
  docjj_fleet_yaml ''
  docjj_stage 'the unsigned probe leaves the layers'

  # §7.9 materialization-digest: a key appended to the materialized roster is
  # PRECISELY the self-enrollment signature, and the row is the only thing
  # that sees it.
  docjj_signers=$(docjj_lib fleet_allowed_signers_path)
  cp "$docjj_signers" "$rjj/signers.good"
  printf 'attacker@fleet.example.invalid namespaces="git" %s\n' \
    "$(rjj_signer vireo)" >>"$docjj_signers"
  docjj_doctor >/dev/null
  docjj_row_fires materialization-digest
  cp "$rjj/signers.good" "$docjj_signers"
  docjj_doctor >/dev/null
  docjj_row_ok materialization-digest

  # (Its FALSE-POSITIVE side — an ephemeral TTL boundary falling between the
  # materialize and the compare — is asserted directly in
  # tests/91-jj-integrity.sh, where the two instants can be pinned rather
  # than waited for.)
  [ -f "$rjj/vireo/materialized-at" ] ||
    fail "materialize recorded no instant beside the roster, so the compare has none to use"

  # §7.1 monotonicity: a JJ_TIMESTAMP-backdated commit. Its own row, because
  # ratchet-replay deliberately greps the timestamp lines out.
  printf 'probe: backdated\n' >>"$doc/hosts/vireo.yaml"
  JJ_TIMESTAMP='2000-01-01T00:00:00Z' jj -R "$doc" describe -m "backdated

$(docjj_lib fleet_vcs_trailers vireo scheduled/agent 'backdate fixture' -)" \
    >/dev/null
  jj -R "$doc" bookmark set main \
    -r "$(jj -R "$doc" log -r @ --no-graph -T 'commit_id')" >/dev/null
  jj -R "$doc" new "$(docjj_lib fleet_vcs_heads_local "$doc")" >/dev/null
  docjj_doctor >/dev/null
  docjj_row_fires monotonicity
  jj -R "$doc" abandon -r 'present(main@origin)..heads(bookmarks(exact:"main"))' \
    >/dev/null
  jj -R "$doc" bookmark set main \
    -r "$(jj -R "$doc" log -r 'present(main@origin)' --no-graph -T 'commit_id')" \
    >/dev/null
  jj -R "$doc" new "$(docjj_lib fleet_vcs_heads_local "$doc")" >/dev/null

  # §7.1 roster-coherence and soak, over a hand-broken roster: a malformed
  # principal, and a durable member with no `enrolled_at` — the field whose
  # absence used to switch the soak off entirely.
  cp "$doc/trust/signers.yaml" "$rjj/roster.good"
  yq -i -P '.durable.brokenprincipal.principal = "not-a-principal" |
    .durable.brokenprincipal.key = "ssh-ed25519 AAAAbroken"' \
    "$doc/trust/signers.yaml"
  docjj_doctor >/dev/null
  docjj_row_fires roster-coherence
  docjj_row_fires soak
  cp "$rjj/roster.good" "$doc/trust/signers.yaml"

  # §7.1 rule 6 class-enforcement, and the empty class specifically: a class
  # this reader cannot name used to be granted full DURABLE authority, which
  # is exactly what the every-parent intersection produces for a principal
  # whose class disagreed across parents.
  docjj_lib fleet_trust_class_allows '' fleet.yaml &&
    fail "the empty class was granted a fleet-shared layer"
  docjj_lib fleet_trust_class_allows unknown-class trust/signers.yaml &&
    fail "an unrecognised class was permitted to sponsor"
  docjj_lib fleet_trust_class_allows durable fleet.yaml ||
    fail "a durable member was refused a fleet layer"

  # §10.6 run-lock, the OTHER direction: a lock whose meta.json is gone has
  # an unknown age, and reading that as "under the threshold" reported `ok`
  # about the state that wedges every future run on this host forever.
  docjj_lock=$(docjj_lib fleet_lock_path)
  mkdir -p "$docjj_lock"
  docjj_doctor >/dev/null
  docjj_row_fires run-lock
  rm -rf "$docjj_lock"
}

if [ "$real_jj_ok" = true ] && section_part 1; then
  docjj_block gates docjj_gates \
    'first-push gate three verdicts and a re-point, hook gate both delivery forms, symlink walk, sweep over a trailer token and the 400-byte cap'
fi
if [ "$real_jj_ok" = true ] && section_part 2; then
  docjj_block sweep docjj_sweep \
    'sweep over a content address, two hex non-addresses and a create-then-delete'
fi
if [ "$real_jj_ok" = true ] && section_part 3; then
  docjj_block doctor-clean docjj_doctor_clean 'doctor clean and 6 rows fired'
fi
if [ "$real_jj_ok" = true ] && section_part 4; then
  docjj_block doctor-broken docjj_doctor_broken 'doctor broken stores: 5 rows fired'
fi
if [ "$real_jj_ok" = true ] && section_part 5; then
  docjj_block doctor-fired docjj_doctor_fired 'doctor §7 rows: 7 fired, and run-lock without meta'
fi

# --- §10.4 the batched sweep, its memo, and the batched export, against jj ---
#
# The sweep reads a whole range in a few batched jj calls and one awk, and
# remembers the commits it swept clean; the export reads every layer file in
# one `jj file show`. Each is asserted against the per-commit / per-file walk
# it replaced, over a range built to hit the edges, and the memo is asserted
# to FAIL CLOSED: missing, corrupted or differently keyed, it is empty.
if [ "$real_jj_ok" = true ] && section_part 6; then
  printf 'real-jj: batched sweep and export against the per-commit walk (jj %s)\n' \
    "$real_jj_version"
  (
    set -eu
    fail() {
      printf 'FAIL: real-jj: %s\n' "$*" >&2
      exit 1
    }
    PATH="$(dirname "$real_jj"):$(dirname "$real_yq"):$PATH"
    export PATH
    # shellcheck source=/dev/null
    ROUNDHOUSE_LIB_ONLY=1 . "$cli"
    sw="$tmp/sweep-batch"
    mkdir -p "$sw/home"
    printf '[user]\nname = "t"\nemail = "t@example.invalid"\n[ui]\npaginate = "never"\neditor = "true"\n' \
      >"$sw/jj.toml"
    export JJ_CONFIG="$sw/jj.toml" XDG_CONFIG_HOME="$sw/xdg" HOME="$sw/home"
    jj git init "$sw/store" >/dev/null 2>&1 || fail "could not create the sweep fixture"
    ROUNDHOUSE_FLEET_STORE="$sw/store"
    export ROUNDHOUSE_FLEET_STORE
    s="$sw/store"
    sw_commit() { (cd "$s" && jj commit -m "$1" >/dev/null 2>&1); }
    mkdir -p "$s/alerts/h" "$s/findings/h" "$s/hosts"
    printf 'kind: x\ndetail: token ghp_abcdefghij1234567890\n' >"$s/alerts/h/a.yaml"
    sw_commit 'add an alert
roundhouse-intent: fine'
    sw_base=$(jj -R "$s" log -r @- --no-graph -T commit_id)
    printf 'ok: 1\nhash: %s\n' "$sw_base" >"$s/alerts/h/b.yaml"
    printf 'quote: plain\n' >"$s/findings/h/f.yaml"
    sw_commit "quote $sw_base and nothing else
roundhouse-intent: $(awk 'BEGIN { while (n++ < 401) printf "a" }')
roundhouse-host: h"
    rm "$s/alerts/h/a.yaml"
    printf 'kind: y\nk: AbCdEfGhIjKlMnOpQrStUvWxYz012345\n-----BEGIN KEY\n' >"$s/alerts/h/c.yaml"
    sw_commit 'delete one, add one
eyJabc.def.ghi in a description
sk-ABCDEFGHIJKLMNOPQRST'
    printf 'plain: 0123456789abcdef0123456789abcdef01234567\n' >"$s/alerts/h/d.yaml"
    printf 'platform: macos\n' >"$s/hosts/h.yaml"
    sw_commit 'unknown hex 0123456789abcdef0123456789abcdef01234567'
    printf 'kind: z\n' >"$s/alerts/h/e.yaml"
    printf 'quote: |\n  export TOKEN=ghp_0123456789abcdefghij\n' >"$s/findings/h/leak.yaml"
    sw_commit 'a finding lands'
    rm "$s/findings/h/leak.yaml"
    sw_commit 'and is deleted again'
    sw_range='::@- ~ root()'

    fleet_sweep_commits_slow "$s" <<EOF >"$sw/slow"
$(jj -R "$s" log -r "$sw_range" --no-graph -T 'commit_id ++ "\n"')
EOF
    rm -f "$sw/store.run/sweep-clean"
    fleet_sweep_range "$s" "$sw_range" >"$sw/batch"
    [ -s "$sw/slow" ] || fail "the sweep fixture found nothing, so it proves nothing"
    cmp -s "$sw/slow" "$sw/batch" ||
      fail "the batched sweep differs from the per-commit walk: $(diff "$sw/slow" "$sw/batch" | tr '\n' ' ')"
    grep -q 'findings/h/leak.yaml:2 matches' "$sw/batch" ||
      fail "the batched sweep missed a secret created and deleted inside the range"
    grep -q 'exceeds 400 bytes' "$sw/batch" || fail "the batched sweep lost the trailer cap"
    ! grep -q "alerts/h/b.yaml" "$sw/batch" ||
      fail "the batched sweep refused a commit id this repository contains"

    # A file whose last line has no newline: the per-commit `read` loop never
    # saw that line; the batch does. The one difference, in the safe direction.
    printf 'kind: x\ntoken: AKIAABCDEFGHIJKLMNOP' >"$s/alerts/h/nonl.yaml"
    sw_commit 'no final newline'
    sw_nonl=$(jj -R "$s" log -r @- --no-graph -T commit_id)
    fleet_sweep_range "$s" "$sw_nonl" | grep -q 'alerts/h/nonl.yaml:2 matches' ||
      fail "the batched sweep missed a secret on a final line without a newline"

    # --- the memo: remembers clean commits only, and fails closed ---
    sw_memo="$sw/store.run/sweep-clean"
    printf 'quote: nothing to see\n' >"$s/findings/h/clean.yaml"
    sw_commit 'a clean commit'
    sw_clean=$(jj -R "$s" log -r @- --no-graph -T commit_id)
    sw_dirty=$(jj -R "$s" log -r "description(substring:'a finding lands')" --no-graph -T commit_id)
    fleet_sweep_range "$s" "$sw_range" >"$sw/batch1"
    [ -f "$sw_memo" ] || fail "the sweep left no memo"
    grep -qx "$sw_clean" "$sw_memo" || fail "a clean commit was not remembered"
    ! grep -qx "$sw_dirty" "$sw_memo" || fail "a commit with a finding was remembered as clean"
    fleet_sweep_range "$s" "$sw_range" >"$sw/batch2"
    cmp -s "$sw/batch1" "$sw/batch2" || fail "the remembered sweep answered differently"
    # Corrupted: a dirty commit smuggled into the body without its hash.
    printf '%s\n' "$sw_dirty" >>"$sw_memo"
    fleet_sweep_range "$s" "$sw_range" | grep -q 'leak.yaml:2 matches' ||
      fail "a corrupted sweep memo was trusted"
    # …and the same smuggling WITH a correct hash is honoured — which is why
    # the hash is checked and why the memo lives host-local.
    { sed 1d "$sw_memo"; printf '%s\n' "$sw_dirty"; } | LC_ALL=C sort -u |
      fleet_run_memo_write "$sw_memo" "$(fleet_sweep_key)"
    ! fleet_sweep_range "$s" "$sw_range" | grep -q 'leak.yaml:2 matches' ||
      fail "a well-formed memo was not honoured, so the memo saves nothing"
    # A different key (another predicate) is an empty memo.
    sed 1d "$sw_memo" | fleet_run_memo_write "$sw_memo" "not-this-predicate"
    fleet_sweep_range "$s" "$sw_range" | grep -q 'leak.yaml:2 matches' ||
      fail "a memo written under another key was trusted"
    rm -f "$sw_memo"
    fleet_sweep_range "$s" "$sw_range" | grep -q 'leak.yaml:2 matches' ||
      fail "a missing memo did not sweep everything"

    # --- the export: byte-identical to one `jj file show` per file ---
    printf 'skills:\n  x: enabled\nnote: |\n  last line, no newline' >"$s/hosts/h.yaml"
    printf 'platform: macos\n' >"$s/fleet.yaml"
    mkdir -p "$s/definitions"
    printf 'packages: {jj: {homebrew: jj}}\n' >"$s/definitions/tools.yaml"
    sw_commit 'layers'
    sw_layers=$(jj -R "$s" log -r @- --no-graph -T commit_id)
    fleet_run_export "$s" "$sw_layers" "$sw/export"
    for sw_f in hosts/h.yaml fleet.yaml definitions/tools.yaml; do
      jj -R "$s" file show -r "$sw_layers" "root:$sw_f" >"$sw/one"
      cmp -s "$sw/one" "$sw/export/$sw_f" ||
        fail "the batched export of $sw_f is not byte-identical to jj file show"
    done
    [ ! -e "$sw/export/alerts" ] || fail "the export carried a non-layer path"

    # --- the publish-path rejection of cookie-sync artifacts (inert fixtures) ---
    # Inert placeholder bytes under each prohibited path, each created and then
    # deleted in a later commit: the walk is per commit, so it must still refuse.
    sw_pre=$(jj -R "$s" log -r @- --no-graph -T commit_id)
    mkdir -p "$s/findings/h/keys" "$s/findings/h/browser/Default" "$s/findings/h/Default"
    printf 'inert\n' >"$s/findings/h/keys/peer.json"
    printf 'inert\n' >"$s/findings/h/browser/Default/note.txt"
    printf 'inert\n' >"$s/findings/h/Default/Cookies"
    printf 'inert\n' >"$s/findings/h/Default/Cookies-journal"
    printf 'inert\n' >"$s/findings/h/cookies.sqlite"
    sw_commit 'inert cookie-sync artifact fixtures'
    rm -r "$s/findings/h/keys" "$s/findings/h/browser" "$s/findings/h/Default" \
      "$s/findings/h/cookies.sqlite"
    sw_commit 'and they are deleted again'
    sw_range_art="$sw_pre..@-"
    sw_art=$(fleet_sweep_prohibited_paths "$s" "$sw_range_art")
    for sw_f in findings/h/keys/peer.json findings/h/browser/Default/note.txt \
      findings/h/Default/Cookies findings/h/Default/Cookies-journal findings/h/cookies.sqlite; do
      printf '%s\n' "$sw_art" | grep -q " $sw_f is a browser-cookie artifact" ||
        fail "the publish gate did not refuse $sw_f"
    done
    # Ordinary evidence files are not refused.
    sw_ok=$(fleet_sweep_prohibited_paths "$s" "$sw_pre")
    [ -z "$sw_ok" ] || fail "the artifact check refused ordinary store files: $sw_ok"
    # The gate itself refuses and says why.
    sw_gate_rc=0
    sw_gate_out=$(fleet_sweep_gate "$s" '@-' 2>&1) || sw_gate_rc=$?
    [ "$sw_gate_rc" -eq 65 ] || fail "fleet_sweep_gate did not refuse a cookie artifact (rc $sw_gate_rc)"
    case $sw_gate_out in *'browser-cookie artifact'*) ;; *) fail "the gate refusal did not name the artifact: $sw_gate_out" ;; esac
  ) || fail "real-jj batched sweep block failed (see the FAIL: real-jj: line above)"
fi
