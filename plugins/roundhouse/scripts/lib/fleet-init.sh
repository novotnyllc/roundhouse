# roundhouse — fleet store bootstrap: the fleet-init / fleet-enroll split.
#
# The split is not stylistic. With `signing.behavior = "own"` and a
# `signing.key` naming a file that does not exist, jj 0.44 does not merely
# fail to sign: `jj git init --colocate` dies with "Internal error: Failed to
# check out the initial commit / … Signing error" and THE REPO IS NEVER
# CREATED (§3.3, reproduced in tests/90-jj-bootstrap.sh). So fleet-init writes
# every pin EXCEPT `[signing]`, leaving a fully operable unsigned store, and
# fleet-enroll writes `[signing]` only after it has MINTED the key. Merging
# them back together, or writing `[signing]` from a helper either one calls,
# destroys the store on first run.
#
# This unit also carries the lifecycle verbs (§7.3a, §7.8, §7.11), because they
# are all the same operation seen from different angles: one ratchet-valid edit
# to `trust/signers.yaml`, signed by a key the file already trusted one commit
# earlier. There is no CA, no certificate and no authority to contact.
#
# Sourced by scripts/roundhouse; carries definitions only.
# shellcheck shell=bash

fleet_jj_pins() {
  # §3.1, minus `[signing]` — see the file header. Every line is a decision
  # traceable to an observed failure; the spec carries the reasoning and this
  # table is its single machine-readable form, written by fleet-init and read
  # back by doctor. `user.email` is absent on purpose: it must equal this
  # host's roster principal, and at fleet-init time no key exists yet.
  #
  # `snapshot.auto-track` and `snapshot.max-new-file-size` are deliberately
  # NOT here: on jj 0.44 the default `auto-track = all()` tracked neither
  # .DS_Store nor *.swp nor *~, so the v1 pins bought nothing.
  #
  # Values are TOML expressions, because that is what `jj config set` takes.
  # `ui.editor` is a COMMAND and must be a TOML string: the bare token `true`
  # types as a boolean and every later jj command in the repo then dies with
  # "Invalid type or value for ui.editor" — which is a bricked store reached
  # by a different road. The three genuine booleans below stay bare.
  cat <<'EOF'
user.name roundhouse-sync
ui.paginate never
ui.editor "true"
ui.conflict-marker-style snapshot
ui.show-cryptographic-signatures true
git.abandon-unreachable-commits false
git.write-change-id-header true
EOF
}

fleet_git_pins() {
  # §3.2 point 3: the colocated .git is pinned hermetic. The owner's global
  # git config signs commits through 1Password's op-ssh-sign, so ANY agent
  # running `git commit` inside the store pops an approval dialog — and §8.4's
  # own premise is that agents shell out to git. These repo-local values win
  # over the global ones. `core.symlinks false` rides along: store content is
  # data, so a symlink in the store materializes as a plain file rather than a
  # link out of it.
  cat <<'EOF'
commit.gpgsign false
tag.gpgsign false
gpg.ssh.program ssh-keygen
core.pager cat
core.editor true
core.symlinks false
EOF
}

fleet_apply_jj_pins() {
  while read -r pin_key pin_value; do
    [ -n "$pin_key" ] || continue
    jj -R "$1" config set --repo "$pin_key" "$pin_value" >/dev/null
  done <<EOF
$(fleet_jj_pins)
EOF
}

fleet_apply_git_pins() {
  while read -r pin_key pin_value; do
    [ -n "$pin_key" ] || continue
    git -C "$1" config "$pin_key" "$pin_value"
  done <<EOF
$(fleet_git_pins)
EOF
}

fleet_pins_drift() {
  # Doctor's rows for §3.1/§3.2 (phase 10): one line per pin whose EFFECTIVE
  # value disagrees with the table, as `<key> <expected> <actual>`. Effective
  # values only — never file contents, because jj 0.44 migrates a written
  # `.jj/repo/config.toml` into ~/.config/jj/repos/<hash>/ and replaces the
  # original with a symlink into $HOME inside the store tree.
  while read -r pin_key pin_value; do
    [ -n "$pin_key" ] || continue
    # `jj config get` answers with the VALUE, so the table's TOML quoting is
    # not part of what comes back.
    pin_expect=${pin_value#\"}
    pin_expect=${pin_expect%\"}
    pin_actual=$(jj -R "$1" config get "$pin_key" 2>/dev/null || true)
    [ "$pin_actual" = "$pin_expect" ] ||
      printf '%s %s %s\n' "$pin_key" "$pin_expect" "${pin_actual:-<unset>}"
  done <<EOF
$(fleet_jj_pins)
EOF
  while read -r pin_key pin_value; do
    [ -n "$pin_key" ] || continue
    pin_actual=$(git -C "$1" config --get "$pin_key" 2>/dev/null || true)
    [ "$pin_actual" = "$pin_value" ] ||
      printf '%s %s %s\n' "$pin_key" "$pin_value" "${pin_actual:-<unset>}"
  done <<EOF
$(fleet_git_pins)
EOF
}

fleet_signing_ready() {
  # Doctor's R4 row (phase 10): `[signing]` present implies the key file it
  # names exists. The moment that stops holding, the next command that has to
  # create a working-copy commit bricks the store — which is the whole reason
  # fleet-init and fleet-enroll are two commands.
  ready_key=$(jj -R "$1" config get signing.key 2>/dev/null || true)
  [ -n "$ready_key" ] || return 0
  [ -f "$ready_key" ] || {
    printf 'roundhouse: signing.key names a file that does not exist: %s\n' \
      "$ready_key" >&2
    return 1
  }
}

# --- the roster, as an editable file ------------------------------------------

fleet_enroll_roster_path() {
  printf '%s/%s\n' "$1" "$fleet_trust_roster_file"
}

fleet_enroll_roster_touch() {
  # An absent roster is not an error at genesis; every other caller has already
  # asserted the store is enrolled.
  mkdir -p "$(dirname "$1")"
  [ -f "$1" ] || printf 'generation: 0\n' >"$1"
}

fleet_enroll_bump() {
  # `generation:` is monotonic, and its whole value is custody (§7.9): in the
  # store it is attacker-controlled by construction — the attacker force-pushing
  # history writes the generation too — so the defence is the host-local
  # high-water mark, not this number. Bumping it is still what makes the
  # high-water mark able to say "backward".
  yq -i -P '.generation = ((.generation // 0) + 1)' "$1"
}

fleet_enroll_block() {
  # fleet_enroll_block <roster> <class> <name> <json-object>
  #
  # One block per machine. `enrolled_by` / `sponsor` are CLEANUP METADATA AND
  # NOTHING ELSE: no verification path ever reads them, and a sponsor's
  # departure cannot invalidate its leaves. Auto-invalidating on sponsor
  # departure would be the retroactive-revocation mistake a third time — one
  # machine's removal cascading into a fleet-wide outage — and in an agent fleet
  # sponsors are rebuilt routinely.
  # Direct path assignment, never `(.x // {} | .y = z)`: measured on yq v4.53,
  # the piped form evaluates the assignment in a detached context and writes
  # back an EMPTY map — so the roster silently loses the block it just added.
  FLEET_ENROLL_CLASS=$2 FLEET_ENROLL_NAME=$3 FLEET_ENROLL_BLOCK=$4 yq -i -P '
    .[strenv(FLEET_ENROLL_CLASS)][strenv(FLEET_ENROLL_NAME)] =
      (strenv(FLEET_ENROLL_BLOCK) | from_json)
  ' "$1"
}

fleet_enroll_clear_join() {
  # A cascade gets its leaf names from the roster. Never follow a redirected
  # joins directory or let a leaf name escape it.
  fleet_host_name_ok "$2" && [ ! -L "$1/joins" ] || return 65
  rm -f "$1/joins/$2.yaml"
}

fleet_enroll_read() {
  # Reject duplicate YAML keys before conversion to JSON can hide an identity.
  yq eval-all -e -o=json -I=0 '
    [.] | select(length == 1) | .[0] | select(tag == "!!map") |
    select([.. | select(tag == "!!map") | keys |
      select(length != (unique | length))] | length == 0)
  ' "$1"
}

fleet_enroll_join_pending() {
  # fleet_enroll_join_pending <store> <name> [request key]
  # A request can be replaced or withdrawn while the SSH proof is in flight.
  # Check both the request and membership again before either side is written.
  [ ! -L "$1/joins" ] && [ -f "$1/joins/$2.yaml" ] && [ ! -L "$1/joins/$2.yaml" ] || return 1
  if [ "$#" -ge 3 ]; then
    join_current=$(fleet_enroll_read "$1/joins/$2.yaml") || return 1
    [ "$join_current" = "$3" ] || return 1
  fi
  join_roster=$(fleet_enroll_read "$(fleet_enroll_roster_path "$1")") || return 1
  jq -es --arg host "$2" --arg key "${4:-}" '
    length == 1 and (.[0] | (.durable | type == "object") and
      all(.durable, .ephemeral, .retired;
        if . == null then true else
          type == "object" and (has($host) | not) and
          ($key == "" or all(.[]; .key != $key))
        end))
  ' <<<"$join_roster" >/dev/null
}

fleet_enroll_retirement_head() {
  # Validate the entire removal set before consuming authority or clearing
  # any join. Rebuilding only replaces the durable target, keeping its leaves.
  local head base roster domain keys key keygen
  head=$(fleet_vcs_heads_local "$1") || return 65
  [[ -n $head && $head != *$'\n'* ]] &&
    fleet_vcs_main_ancestry "$1" "$head" publish || return 65
  base=$(jj -R "$1" log -r "$head & ::@" --no-graph -T commit_id) || return 65
  [ "$base" = "$head" ] || return 65
  [ ! -L "$1/trust" ] && [ ! -L "$1/$fleet_trust_roster_file" ] &&
    [ ! -L "$1/hosts" ] && [ ! -L "$1/joins" ] && [ ! -L "$1/lineage" ] || return 65
  roster=$(fleet_enroll_read "$1/$fleet_trust_roster_file") || return 65
  domain=$(fleet_fleet_domain) || return 65
  keys=$(jq -er --arg host "$2" --arg domain "$domain" --arg mode "$3" '
    . as $r |
    def live($name):
      [$r.durable, $r.ephemeral | objects | select(has($name)) | .[$name]];
    def valid($name):
      live($name) as $blocks | $blocks[0] as $b |
      ($blocks | length == 1) and
      ($b.principal == ($name + "@" + $domain)) and
      (($b | has("domain") | not) or $b.domain == $domain) and
      ($b.key | type == "string" and test("^(ssh-|ecdsa-|sk-)[A-Za-z0-9@._+-]+ [A-Za-z0-9+/]+={0,2}\\z"));
    select(.durable | type == "object") |
    select(.ephemeral == null or (.ephemeral | type == "object")) |
    select(.retired == null or (.retired | type == "object")) |
    select($mode != "rebuild" or (.durable | has($host))) |
    [$host, (if $mode == "remove" then
      (.ephemeral // {} | to_entries[] | select(.value.sponsor == $host) | .key)
      else empty end)] |
    select(length == (unique | length) and all(.[];
      test("^[a-zA-Z0-9._][a-zA-Z0-9._-]*\\z") and . != "." and . != ".." and valid(.))) |
    .[] | live(.)[0].key
  ' <<<"$roster") || return 65
  keygen=$(system_ssh_keygen_path) || return 65
  while IFS= read -r key; do
    "$keygen" -lf - <<<"$key" >/dev/null || return 65
  done <<<"$keys"
  printf '%s\n' "$head"
}

fleet_enroll_retire() {
  # fleet_enroll_retire <roster> <name> <at-commit> [store]
  #
  # Revocation lives IN THE CHAIN, and position in history decides validity: the
  # block moves to `retired:` and the key's PAST commits stay good, because the
  # roster at their own parents still listed it. The KRL is not used here — it
  # is retroactive and total, so revoking a machine that way flips every commit
  # it ever made to `bad` and holds every item resolved from every file those
  # commits touched. On a fleet where any durable host may edit any shared
  # layer, that is a self-inflicted outage only a full re-commit clears.
  # `as $block` binds before the deletes, so the retired entry keeps the key
  # it is retiring. Direct paths for the same reason as fleet_enroll_block.
  FLEET_ENROLL_NAME=$2 yq -e '
    [(.durable[strenv(FLEET_ENROLL_NAME)], .ephemeral[strenv(FLEET_ENROLL_NAME)]) |
      select(. != null)] | (length == 1 and .[0].key != null and .[0].key != "")
  ' "$1" >/dev/null || return 65
  FLEET_ENROLL_NAME=$2 FLEET_ENROLL_AT=$3 yq -i -P '
    (.durable[strenv(FLEET_ENROLL_NAME)] //
      .ephemeral[strenv(FLEET_ENROLL_NAME)]) as $block |
    .retired[strenv(FLEET_ENROLL_NAME)].key = $block.key |
    .retired[strenv(FLEET_ENROLL_NAME)].revoked_at_commit = strenv(FLEET_ENROLL_AT) |
    del(.durable[strenv(FLEET_ENROLL_NAME)]) |
    del(.ephemeral[strenv(FLEET_ENROLL_NAME)])
  ' "$1" || return 1
  [ -z "${4:-}" ] || fleet_enroll_clear_join "$4" "$2"
}

fleet_enroll_cascade() {
  # fleet_enroll_cascade <roster> <departing> <at-commit> [store]
  #
  # Cascade survives as a default ACTION, not a rule: told "remove vireo", the
  # revocation commit also retires vireo's unexpired ephemera in the SAME
  # commit, by default — one explicit, reviewable edit visible in the diff. So
  # "remove vireo but keep its sandboxes running" is different commit content
  # rather than an impossible request.
  #
  # ONE `yq` SELECT, NEVER A GRAPH WALK: leaves cannot sponsor, so the sponsor
  # graph is exactly one hop deep. Revsets answer the commit DAG; this question
  # is not in the DAG and does not need to be.
  local leaves fleet_enroll_leaf
  leaves=$(FLEET_ENROLL_NAME=$2 yq -r '
    (.ephemeral // {}) | to_entries | .[] |
    select(.value.sponsor == strenv(FLEET_ENROLL_NAME)) | .key
  ' "$1") || return 65
  while IFS= read -r fleet_enroll_leaf; do
    [ -n "$fleet_enroll_leaf" ] || continue
    fleet_enroll_retire "$1" "$fleet_enroll_leaf" "$3" "${4:-}" || return 1
  done <<<"$leaves"
}

fleet_enroll_orphans() {
  # An ORPHAN is an `ephemeral:` entry whose `sponsor:` no longer appears in
  # `durable:`. Adoption is safe to be unilateral precisely because it is
  # cosmetic to the security model: it keeps the cleanup queries answerable and
  # nothing else depends on it.
  yq -r '
    (.durable // {} | keys) as $live |
    (.ephemeral // {}) | to_entries | .[] |
    select((.value.sponsor // "") as $s | ($live | contains([$s])) | not) | .key
  ' "$1" 2>/dev/null || true
}

# --- key material -------------------------------------------------------------

fleet_enroll_keygen() {
  # §3.3, and it is the whole of what enrollment does locally: no certificate
  # request, no authority to contact, NO SUDO, no ceremony.
  [ ! -f "$1" ] || return 0
  mkdir -p "$(dirname "$1")"
  chmod 700 "$(dirname "$1")" 2>/dev/null || :
  "$(system_ssh_keygen_path)" -q -t ed25519 -f "$1" -N '' -C '' </dev/null
}

fleet_enroll_proof_write() {
  # fleet_enroll_proof_write <principal> <key> <dest>. Signing the principal in
  # a DEDICATED namespace is what stops a sponsor enrolling a key nobody
  # controls (a typo, or an attacker-supplied blob), and the namespace is what
  # stops the proof being replayed as a commit signature.
  #
  # `ssh-keygen -Y sign` prompts `overwrite (y/n)?` when the .sig already
  # exists — it hung a lab for 120 s — so the destination is removed first and
  # stdin is closed by fleet_run_env.
  rm -f "$3"
  printf '%s' "$1" | "$(system_ssh_keygen_path)" -Y sign \
    -n "$fleet_trust_enroll_namespace" -f "$2" >"$3" 2>/dev/null
}

fleet_enroll_signing_config() {
  # fleet_enroll_signing_config <store> <principal> <key>
  #
  # §3.1's `[signing]` block, written by fleet-enroll and never by fleet-init:
  # with `behavior = "own"` and a `signing.key` naming a file that does not
  # exist, `jj git init --colocate` itself dies and THE REPO IS NEVER CREATED.
  #
  # `allowed-signers` here is the STEADY-STATE default only — it serves signing,
  # which needs a roster at *now*, and any ad-hoc `jj log` a human runs. Every
  # trust decision overrides it per commit (§7.1a). Wiring verification to this
  # value instead would build head-roster verification, which §7.1 opens by
  # calling broken.
  jj -R "$1" config set --repo user.email "$2"
  jj -R "$1" config set --repo signing.backend ssh
  jj -R "$1" config set --repo signing.behavior own
  jj -R "$1" config set --repo signing.key "$3"
  jj -R "$1" config set --repo signing.backends.ssh.program \
    "$(system_ssh_keygen_path)"
  jj -R "$1" config set --repo signing.backends.ssh.allowed-signers \
    "$(fleet_allowed_signers_path)"
  jj -R "$1" config set --repo signing.backends.ssh.revocation-list \
    "$(fleet_trust_root)/krl"
}

fleet_enroll_krl_seed() {
  # A revocation-list path that does not RESOLVE makes ssh-keygen report EVERY
  # signature `bad` — indistinguishable from mass revocation, and it is a typo.
  # So an empty KRL is always a real file.
  fleet_enroll_krl=$(fleet_trust_root)/krl
  [ ! -f "$fleet_enroll_krl" ] || return 0
  mkdir -p "$(dirname "$fleet_enroll_krl")"
  fleet_enroll_ktmp=$(mktemp -d "${TMPDIR:-/tmp}/roundhouse-krl.XXXXXX")
  "$(system_ssh_keygen_path)" -k -f "$fleet_enroll_ktmp/krl" >/dev/null 2>&1 ||
    : >"$fleet_enroll_ktmp/krl"
  safe_output "$fleet_enroll_ktmp/krl" "$fleet_enroll_krl"
  rm -rf "$fleet_enroll_ktmp"
}

fleet_enroll_commit() {
  # fleet_enroll_commit <store> <host> <message> [genesis] — describe @ and
  # move the bookmark. Used by the roster verbs that must publish;
  # the ordinary supervised verbs write into the working copy and stop.
  # A DIVERGED BOOKMARK IS NOT THIS VERB'S TO RESOLVE. `bookmark set main -r @`
  # on a conflicted bookmark picks @ and drops the other head locally; the push
  # then fails non-fast-forward (fails safe) but local `main` is left mangled
  # and the dropped head's content is excluded from every later reconcile.
  local heads origin fleet_enroll_at
  heads=$(fleet_vcs_heads_local "$1") || return 65
  [[ $heads != *$'\n'* ]] || {
    printf 'roundhouse: main is diverged; run `roundhouse fleet-run` to reconcile before a roster edit (§8.2)\n' >&2
    return 65
  }
  jj -R "$1" describe -r @ -m "$3

$(fleet_vcs_trailers "$2" "${ROUNDHOUSE_SESSION:-agent}" 'roster edit, §7.3a' -)" \
    >/dev/null || return 65
  fleet_enroll_at=$(jj -R "$1" log -r @ --no-graph -T 'commit_id') || return 65
  if [ "${4:-}" = genesis ]; then
    # Only the founder may create main without a predecessor.
    origin=$(fleet_vcs_head_origin "$1") || return 65
    [ -z "$heads$origin" ] && [ -n "$fleet_enroll_at" ] || return 65
    jj -R "$1" bookmark create main -r "$fleet_enroll_at" >/dev/null || return 65
  else
    fleet_vcs_advance_main "$1" "$fleet_enroll_at" || return 65
  fi
  printf '%s\n' "$fleet_enroll_at"
}

fleet_host_name_ok() {
  # A host name reaches `rm -rf`, `mkdir -p`, a store-relative path and an SSH
  # destination. ONE predicate for every verb that takes one, because the
  # verb that only ADDS carried this guard while the verb that DELETES did not.
  # `.` and `..` pass the character class and are the two names that matter
  # most: `rm -rf "$store/hosts/."` is the whole directory and `hosts/..` is
  # the store root. They are refused by name, not by pattern.
  #
  # A LEADING `-` is refused for the same class of reason `.`/`..` are: the
  # character class permits `-` (it is legal inside a host name), but a name
  # that STARTS with one reaches `ssh`/`ssh-keygen` as an OPTION rather than a
  # destination — `-oProxyCommand=…` is the near-miss, and even an
  # option-shaped name with no `=` (`-oProxyCommand`) is an argv the fixed
  # trailing slot must never be handed. No real host or IP starts with `-`.
  case ${1:-} in
    '' | . | .. | -* | *[!A-Za-z0-9._-]*) return 1 ;;
  esac
}

fleet_enroll_hours_ok() {
  # Whole hours, or nothing. `fleet_enroll_deadline` used to fall through both
  # `date` spellings to `fleet_now`, so `--ttl 8h` printed "renewed for 8hh",
  # exited 0 and set `valid_before` to NOW — a leaf enrolled already expired,
  # reported as success.
  case ${1:-} in
    '' | *[!0-9]*) return 1 ;;
  esac
}

fleet_enroll_require_enrolled() {
  # Every roster verb below is authorized by THIS host's roster key making the
  # commit ratchet-valid. A host with no key cannot sponsor anything.
  [ -f "$(fleet_signing_key_path)" ] || {
    printf 'roundhouse: this host has no node key; run `roundhouse fleet-enroll` first\n' >&2
    return 69
  }
}

# --- §12 host 1: fleet-init, then fleet-enroll --------------------------------

fleet_store_lineage_ok() {
  # fleet_store_lineage_ok STORE — does this store's PUBLISHED history carry a
  # roster this build can read? Prints the reason it does not.
  #
  # A store id and a roster are the same fact seen twice: §7.5 says the store id
  # IS the genesis commit, and §12 says the genesis commit is the one that
  # writes the roster. A store with history but no readable
  # `trust/signers.yaml` is therefore not "a store mid-setup" — it is a
  # DIFFERENT store's remains, or one written by a build whose layout this one
  # does not share.
  #
  # This is what a leftover v0.5 store looked like from here: a store id
  # existed, no roster did, and both `fleet-init` and `fleet-enroll` read the
  # store id alone and took their "already enrolled, just heal" path. They then
  # healed a store that could never verify anything into looking freshly set
  # up, and every later verb failed somewhere further downstream with a message
  # about the symptom. Refusing here costs one `jj file show` and names the
  # remedy while it is still one command.
  # FAIL CLOSED ON AN UNREADABLE HISTORY, the same trap lib/fleet-doctor.sh's
  # sweep already documents: piping `jj log` straight into `head` reports
  # HEAD's status, so a failed enumeration — unreadable metadata, a bad revset
  # after a version bump, a corrupt store — comes back empty and
  # indistinguishable from "no history", which is the one answer that
  # authorizes everything. Capture jj's own status, and refuse on it.
  lineage_rc=0
  lineage_log=$(jj -R "$1" log \
    -r 'heads(bookmarks(exact:"main")) | present(main@origin)' \
    --no-graph -T 'commit_id ++ "\n"' 2>/dev/null) || lineage_rc=$?
  [ "$lineage_rc" -eq 0 ] || {
    printf 'its history could not be read (jj log exit %s)\n' "$lineage_rc"
    return 1
  }
  lineage_head=$(printf '%s\n' "$lineage_log" | grep . | head -1)
  [ -n "$lineage_head" ] || return 0
  # FAIL CLOSED. This is a preflight whose whole job is refusing a store the
  # build cannot join, so "I could not run the check" must never read as "the
  # check passed" — that would authorize exactly the repository and enrollment
  # mutations it exists to stop.
  lineage_tmp=$(mktemp "${TMPDIR:-/tmp}/roundhouse-lineage.XXXXXX") || {
    printf 'its lineage could not be checked (no writable temporary directory)\n'
    return 1
  }
  fleet_trust_roster_show "$1" "$lineage_head" "$lineage_tmp"
  lineage_reason=
  if [ ! -s "$lineage_tmp" ]; then
    lineage_reason="its published history carries no $fleet_trust_roster_file"
  elif ! yq -e '.generation | tag == "!!int"' "$lineage_tmp" >/dev/null 2>&1; then
    # `generation:` is the roster's whole custody mechanism (§7.9) and the one
    # field every reader needs. A roster without a whole-number generation is a
    # roster this build cannot ratchet against, whatever else it contains.
    lineage_reason="its $fleet_trust_roster_file carries no whole-number \`generation:\`"
  fi
  rm -f "$lineage_tmp"
  [ -n "$lineage_reason" ] || return 0
  printf '%s\n' "$lineage_reason"
  return 1
}

fleet_store_lineage_assert() {
  # The refusal, shared by fleet-init and fleet-enroll so neither can heal into
  # a store the other would have refused.
  lineage_bad=$(fleet_store_lineage_ok "$1") && return 0
  printf 'roundhouse: %s has history but %s — this is not a store this build can join, and healing it would produce one that verifies nothing\n' \
    "$1" "$lineage_bad" >&2
  printf 'roundhouse: move it aside (`mv %s %s.bak`) and re-init: `roundhouse fleet-init` then `roundhouse fleet-enroll` to root a new fleet, or `jj git clone --colocate <remote> %s` to join an existing one\n' \
    "$1" "$1" "$1" >&2
  return 65
}

fleet_init_command() (
  fleet_run_env
  require_yq
  command -v jj >/dev/null 2>&1 || {
    printf 'roundhouse: jj is required for the fleet store (install jj >= 0.43)\n' >&2
    exit 69
  }
  store=$(fleet_store_path)
  if [ ! -d "$store/.jj" ]; then
    # A .git with no .jj is either a foreign clone or a half-move. Both are
    # recoverable by hand and neither is safe to guess at.
    [ ! -e "$store/.git" ] || {
      printf 'roundhouse: %s carries a git repository but no jj repository; clone with `jj git clone --colocate` or move it aside\n' \
        "$store" >&2
      exit 65
    }
    mkdir -p "$store"
    jj git init --colocate "$store" >/dev/null
  fi
  # Same rule as fleet-enroll: the preflight runs BEFORE the writes. Pinning the
  # repo config of a store this command is about to declare unusable leaves the
  # operator a refused store that has nonetheless been reconfigured.
  fleet_store_lineage_assert "$store" || exit $?

  # The repo config is host-local and outside the store, so a clone does not
  # inherit it: fleet-init runs on EVERY host, not just the first (§12).
  fleet_apply_jj_pins "$store"
  fleet_apply_git_pins "$store"

  if [ -n "$(fleet_store_id "$store")" ]; then
    fleet_store_id_assert "$store" || exit 65
  else
    # Rooting a new fleet. The scaffold is WRITTEN, not committed: the roster
    # commit fleet-enroll makes IS the genesis, and a scaffold commit here would
    # become the genesis instead — so `store_id` would name a commit that
    # carries no roster and was signed by nobody.
    fleet_write_store_scaffold "$store"
  fi
  printf 'roundhouse: fleet store initialized at %s\n' "$store"
  printf 'roundhouse: unsigned and store-id-less until `roundhouse fleet-enroll` writes the roster; the roster commit IS the genesis (§12)\n'
)

fleet_enroll_command() (
  # §3.3 step 2 — mint this machine's own keypair and register it. At genesis
  # there is no sponsor and the host writes its own SELF-SIGNED roster; on every
  # other host the roster line is committed BY THE SPONSOR (§7.3a), because a
  # machine cannot enrol itself and that is the ratchet.
  fleet_run_env
  require_jq
  require_yq
  store=$(fleet_store_path)
  [ -d "$store/.jj" ] || {
    printf 'roundhouse: no fleet store at %s; run `roundhouse fleet-init` first\n' \
      "$store" >&2
    exit 69
  }
  # THE PREFLIGHT RUNS BEFORE ANY WRITE. A refusal that has already minted the
  # node key, seeded the KRL and pointed the repository's `[signing]` block at
  # that key leaves the operator a store this build just declared unusable AND
  # configured to sign with a fresh identity — refusing after mutating is worse
  # than not refusing, because the state now looks half-enrolled. A store with
  # no history passes here (there is nothing to disagree with), so genesis is
  # unaffected.
  fleet_store_lineage_assert "$store" || exit $?

  host=$(fleet_host_name)
  principal=$(fleet_principal)
  key=$(fleet_signing_key_path)
  fleet_enroll_keygen "$key"
  fleet_enroll_krl_seed
  fleet_enroll_signing_config "$store" "$principal" "$key"
  fleet_signing_ready "$store" || exit 65

  genesis=$(fleet_store_id "$store")
  if [ -n "$genesis" ]; then
    # Already a store with history. Enrollment is idempotent and is also the
    # heal path, the rename path (§9.1), the reconstitution path (§7.8 C) and
    # the second-identity path for an operated host (§9.2). The roster line
    # itself is the sponsor's to write.
    #
    # …but ONLY for a store this build can actually join, which the preflight
    # above already settled before anything was written: the heal path is keyed
    # on the store id alone, and a store id with no roster behind it is a
    # different store's remains — healing it produces something that looks
    # enrolled and verifies nothing.
    jj -R "$store" new -m '' >/dev/null
    fleet_trust_materialize "$store" \
      "$(fleet_vcs_heads_local "$store" | head -1)" || :
    printf 'roundhouse: %s signs as %s; a durable member must commit its roster line (`roundhouse fleet-add %s` on an enrolled host)\n' \
      "$store" "$principal" "$host"
    printf 'roundhouse: store id %s\n' "$genesis"
    exit 0
  fi

  # Genesis. The self-signed roster is fine because there is no counterparty at
  # genesis to fool. ONE check makes it safe: the genesis roster must list the
  # key that signed it, and a genesis listing anyone else is refused.
  [ -z "$(fleet_identity_get store_id)" ] || {
    printf 'roundhouse: identity.yaml names a store id but %s has no history; clone the fleet store first (§12)\n' \
      "$store" >&2
    exit 65
  }
  # The scaffold in @ was authored before this identity existed, and
  # `behavior = "own"` keys on the commit's AUTHOR — so without re-authoring it
  # the genesis commit lands unsigned and every peer holds it forever.
  jj -R "$store" metaedit --update-author -r @ >/dev/null 2>&1 || :
  roster=$(fleet_enroll_roster_path "$store")
  fleet_enroll_roster_touch "$roster"
  fleet_enroll_block "$roster" durable "$host" "$(jq -cn \
    --arg principal "$principal" \
    --arg key "$(fleet_signer_entry "$key.pub")" --arg at "$(fleet_now)" \
    '{principal:$principal, key:$key, enrolled_by:"genesis",
      channel_auth:"genesis", enrolled_at:$at}')"
  fleet_enroll_bump "$roster"
  genesis=$(fleet_enroll_commit "$store" "$host" \
    "genesis: roster with $principal" genesis) || exit 65
  jj -R "$store" new "$genesis" >/dev/null

  # The genesis roster must list the key that signed it — asserted rather than
  # assumed, because this is the one commit the ratchet cannot check against an
  # earlier point.
  gtmp=$(mktemp -d "${TMPDIR:-/tmp}/roundhouse-genesis.XXXXXX")
  gbad=$(fleet_trust_commit_hold "$store" "$genesis" "$gtmp") || {
    printf 'roundhouse: the genesis commit does not verify against its own roster: %s\n' \
      "$gbad" >&2
    rm -rf "$gtmp"
    exit 65
  }
  rm -rf "$gtmp"
  fleet_trust_materialize "$store" "$genesis" || :
  # §7.5: PIN THE FOUNDER TO ITS OWN GENESIS. Every other host is pinned by its
  # sponsor (fleet-add writes store_id into the sponsored host's identity.yaml);
  # the founder had nobody to pin it, so its `store_id` stayed empty forever —
  # `fleet_store_id_assert` passed vacuously and any parentless commit reached
  # roster_derive's genesis self-verify branch (the earlier P0-2 fix gated only
  # the present-and-different case). Back-fill it now that the genesis commit
  # exists, so host 1 ends pinned exactly like every sponsored host.
  fleet_identity_set store_id "$genesis"
  printf 'roundhouse: enrolled %s as %s\n' "$store" "$principal"
  # store_id is an OUTPUT, reported upward to the orchestrator or into the
  # session transcript — never an input a human pastes, and it cannot be
  # reported until the roster commit exists.
  printf 'roundhouse: store id %s\n' "$genesis"
)

# --- §7.3a A/D: sponsorship, over a channel the fleet already trusts ----------

fleet_enroll_channel_auth() {
  # §7.3a A step 2. The channel is one the fleet ALREADY grants full code
  # execution over — §6.1's push-nudge runs `roundhouse fleet-sync` on peers,
  # `fleet-inventory` and `fleet-update` run commands on every host — so
  # enrollment over it introduces no new trust assumption. Shrinking the TOFU
  # window is opportunistic and never required.
  if "$(system_ssh_keygen_path)" -F "$1" \
    -f "$(fleet_identity_get known_hosts)" >/dev/null 2>&1; then
    printf 'known_hosts\n'
  elif "$(system_ssh_keygen_path)" -F "$1" -f "$HOME/.ssh/known_hosts" \
    >/dev/null 2>&1; then
    printf 'known_hosts\n'
  elif tailscale status --json 2>/dev/null | jq -e --arg h "$1" \
    '[.Peer // {} | .[] | .HostName, .DNSName] | any(. // "" | startswith($h))' \
    >/dev/null 2>&1; then
    printf 'tailscale\n'
  else
    # FIRST CONTACT. It proceeds — the zero-touch requirement forbids a human
    # check and there is no pre-shared secret — but it takes the 72 h soak and a
    # distinct alert class naming tofu on every host. And decisively: the real
    # machine never joins, and a human just asked for it to. This is the
    # most-noticed attack in the design.
    printf 'tofu\n'
  fi
}

fleet_remote_cli_prologue() {
  # A POSIX-sh prologue that resolves THIS PLUGIN'S CLI on the far side of an
  # SSH lane and leaves it in `$rh`, or exits 69 saying why not.
  #
  # PATH is preferred because the maintained launcher performs the same global
  # version selection. With no launcher on PATH, compare every numeric version
  # across both harness caches; glob order is never an executor policy.
  #
  # `fleet-add` used to run a bare `roundhouse …` on the newcomer, but the
  # plugin ships no `roundhouse` on anybody's PATH — skills invoke it through
  # its relative `scripts/roundhouse`. Every host enrolled this way therefore
  # needed a hand-written shim in ~/.local/bin before enrollment would do
  # anything at all, and the sponsor could not see that it had not: the
  # bootstrap call is `|| :`, so a missing CLI looked exactly like success
  # until the key read-back came back empty.
  #
  # PATH first, so a host that DOES ship a launcher keeps using it; then the
  # plugin cache of each harness. POSIX sh with no bashisms and no `local`, and
  # the harness roots are a list rather than a hard-coded pair.
  #
  # Every cached copy participates in one numeric comparison, so 0.10.0 beats
  # 0.9.0 regardless of which harness owns it. The maintained launcher and
  # this fallback intentionally share that rule.
  printf 'rh=$(command -v roundhouse 2>/dev/null) || rh=\n'
  cat <<'SH'
fleet_signing_key_path() {
  if [ -n "${ROUNDHOUSE_FLEET_SIGNING_KEY:-}" ]; then
    printf '%s\n' "$ROUNDHOUSE_FLEET_SIGNING_KEY"
    return
  fi
  printf '%s/.ssh/roundhouse_node_ed25519\n' "$HOME"
}
fleet_remote_ssh_keygen_path() {
  [ -x /usr/bin/ssh-keygen ] || {
    printf '%s\n' 'roundhouse: absolute system ssh-keygen is unavailable on the newcomer' >&2
    return 69
  }
  printf '%s\n' /usr/bin/ssh-keygen
}
if [ -z "$rh" ]; then
  # Login profiles can enable Bash's failglob. The first absent harness cache
  # must not prevent the other cache from being considered.
  shopt -u failglob 2>/dev/null || :
  rh_best=
  rh_best_version=
  rh_version_gt() {
    awk -F. -v left="$1" -v right="$2" '
      function part(version, part_index, pieces) {
        return split(version, pieces, /[.]/) >= part_index ? pieces[part_index] + 0 : 0
      }
      BEGIN {
        for (part_index = 1; part_index <= 4; part_index++) {
          l = part(left, part_index)
          r = part(right, part_index)
          if (l > r) exit 0
          if (l < r) exit 1
        }
        exit 1
      }
    '
  }
  for rh_candidate in "$HOME"/.claude/plugins/cache/*/roundhouse/*/scripts/roundhouse \
    "$HOME"/.codex/plugins/cache/*/roundhouse/*/scripts/roundhouse; do
    [ -x "$rh_candidate" ] || continue
    rh_version=${rh_candidate%/scripts/roundhouse}
    rh_version=${rh_version##*/}
    case $rh_version in
      ''|.*|*.|*..*|*[!0-9.]*) continue ;;
    esac
    if [ -z "$rh_best" ] || rh_version_gt "$rh_version" "$rh_best_version"; then
      rh_best=$rh_candidate
      rh_best_version=$rh_version
    fi
  done
  rh=$rh_best
fi
fleet_store_path() {
  if [ -n "${ROUNDHOUSE_FLEET_STORE:-}" ]; then
    printf '%s\n' "$ROUNDHOUSE_FLEET_STORE"
    return
  fi
  printf '%s/roundhouse/store\n' "${XDG_CONFIG_HOME:-"$HOME/.config"}"
}
fleet_identity_path() {
  printf '%s/identity.yaml\n' "$(dirname "$(fleet_store_path)")"
}
[ -n "$rh" ] || {
  printf 'roundhouse: no roundhouse CLI on this host — not on PATH and no valid plugin cache under ~/.claude or ~/.codex\n' >&2
  exit 69
}
SH
}

fleet_enroll_recipient_tip() (
  # Inspect the whole active line before bootstrap creates a child, and
  # again before moving it. Only empty, undescribed children are disposable.
  tip=$(jj -R "$1" log -r "main@origin & $2::" --no-graph -T 'commit_id ++ "\n"') || exit 70
  case "$tip" in
    ''|*[!0-9a-f]*)
      printf '%s\n' 'roundhouse: fetched origin does not contain a single expected fleet head' >&2
      exit 70 ;;
  esac
  work=$(jj -R "$1" log -r "$tip..@" --no-graph \
    -T 'if(!empty || description, commit_id ++ "\n")') || exit 70
  [ -z "$work" ] || {
    printf '%s\n' 'roundhouse: publish or reconcile unpublished recipient work before enrollment' >&2
    exit 70
  }
  printf '%s\n' "$tip"
)

fleet_enroll_seed_main() (
  tip=$(fleet_enroll_recipient_tip "$1" "$2") || exit 70
  fleet_vcs_advance_main "$1" "$tip" || exit 70
  jj -R "$1" new "$tip" >/dev/null
)

fleet_enroll_seed_host_facts() {
  # Re-adds must restore the roster-coherence anchor before their commit lands.
  # The remote fleet-seed later adds observed items; this small sponsor-side
  # seed is the durable machine truth already present in config.json.
  #
  # package_managers is deliberately NOT seeded here. The newcomer's own
  # fleet-seed refreshes it from its own config.json on every full run; a
  # sponsor-written copy would be redundant at best, and would outlive a
  # newcomer config that states no list.
  seed_store=$1
  seed_host=$2
  seed_file="$seed_store/hosts/$seed_host.yaml"
  seed_facts=$(jq -c --arg host "$seed_host" '
    (.machines[$host] // {}) |
    {} + (if has("platform") then {platform: .platform} else {} end)
       + (if has("groups") then {groups: .groups} else {} end)
  ' "$(config_path)" 2>/dev/null) || seed_facts='{}'
  [ -n "$seed_facts" ] || seed_facts='{}'
  mkdir -p "$(dirname "$seed_file")" || return 1
  seed_existing=$(fleet_record_read "$seed_file" '{}') || return 1
  seed_merged=$(jq -ces --argjson facts "$seed_facts" '
    select(length == 1) | .[0] | objects | $facts * .
  ' <<<"$seed_existing") || return 1
  fleet_record_write "$seed_file" "$seed_merged"
}

fleet_add_command() {
  fleet_enroll_add '' "$@"
}

fleet_enroll_reconciled() {
  local pending
  pending=$(fleet_instance_path store.local/enrollment-pending) || return 75
  if [ -e "$pending" ] || [ -L "$pending" ]; then
    printf 'roundhouse: enrollment pending. Reconcile the working copy, main and main@origin before removing %s\n' \
      "$pending" >&2
    return 75
  fi
}

fleet_enroll_add_cleanup() {
  # Restore only this attempt's writes, including edits that were already
  # present in the sponsor's working copy. The roster was installed last.
  local path failed=false
  if [ "$add_rollback" = true ] && [ "$fleet_vcs_push_started" = false ]; then
    # describe and bookmark set can both have succeeded before a local
    # publication guard refused. Restoring files alone leaves main ahead.
    [ "$add_restore" = false ] || fleet_vcs_op_restore "$add_store" "$add_op" || failed=true
    while [ "$add_installed" -gt 0 ]; do
      add_installed=$((add_installed - 1))
      path=${add_files[$add_installed]}
      if ! fleet_enroll_path_ok "$add_store" "$path"; then
        failed=true
        continue
      fi
      if [ -f "$add_tmp/before/$path" ]; then
        mv -f "$add_tmp/before/$path" "$add_store/$path" || failed=true
      else
        rm -f "$add_store/$path" || failed=true
      fi
    done
    add_rollback=false
  fi
  # A lost reply may mean the grant is already on origin. Leave both sides
  # intact and keep the hold until the operator reconciles them.
  if [ -n "$add_pending" ] && [ "$add_rollback" = false ] && [ "$failed" = false ]; then
    rm -f "$add_pending" || failed=true
  fi
  [ -z "$add_lock" ] || fleet_lock_release "$add_lock" "$fleet_lock_nonce_held" || :
  if [ "$failed" = true ]; then
    printf 'roundhouse: enrollment rollback incomplete, reconcile the files saved under %s before publishing\n' "$add_tmp" >&2
    exit 74
  fi
  [ -z "$add_tmp" ] || rm -rf "$add_tmp"
}

fleet_enroll_path_ok() {
  [ ! -L "$1/${2%%/*}" ] && [ ! -L "$1/${2%/*}" ] && [ ! -L "$1/$2" ] &&
    { [ ! -e "$1/$2" ] || [ -f "$1/$2" ]; }
}

fleet_enroll_stage_files() {
  local path dir
  for path in "${add_files[@]}"; do
    dir=${path%/*}
    fleet_enroll_path_ok "$add_store" "$path" || return 65
    mkdir -p "$add_tmp/before/$dir" "$add_stage/$dir" || return 65
    if [ -e "$add_store/$path" ]; then
      cp -p "$add_store/$path" "$add_tmp/before/$path" &&
        cp -p "$add_tmp/before/$path" "$add_stage/$path" || return 65
    fi
  done
}

fleet_enroll_install_files() {
  local path pending
  # Arm the hold before the first write, while the sponsor lock is held.
  # Snapshot any existing edits before recording the rollback operation.
  pending=$(fleet_instance_path store.local/enrollment-pending) || return 65
  mkdir -p "$(dirname "$pending")" || return 65
  jj -R "$add_store" log -r @ --no-graph -T commit_id >/dev/null || return 65
  add_op=$(fleet_vcs_op_id "$add_store") && [ -n "$add_op" ] || return 65
  (set -C; printf 'host: %s\nstarting_operation: %s\n' "$add_target" "$add_op" >"$pending") ||
    return 75
  add_pending=$pending
  add_installed=0
  add_rollback=true
  for path in "${add_files[@]}"; do
    fleet_enroll_path_ok "$add_store" "$path" || return 65
    if [ -f "$add_tmp/before/$path" ]; then
      cmp -s "$add_tmp/before/$path" "$add_store/$path" || return 65
    else
      [ ! -e "$add_store/$path" ] || return 65
    fi
    add_installed=$((add_installed + 1))
    if [ "$path" = "joins/$add_target.yaml" ]; then
      fleet_enroll_clear_join "$add_store" "$add_target" || return 65
    else
      mkdir -p "$add_store/${path%/*}" &&
        safe_output "$add_stage/$path" "$add_store/$path" || return 65
    fi
  done
}

fleet_enroll_add() (
  # Only the full pass provides a pending join. Explicit adds may re-enrol a
  # retired machine and mint a key, neither of which a join may authorize.
  add_join=$1
  add_rebuild=false
  if [ "$add_join" = rebuild ]; then
    add_rebuild=true
    add_join=
  fi
  add_want=
  shift
  # `roundhouse fleet-add HOST [--ephemeral --job J --ttl HOURS]` — §7.3a A and
  # D. Nothing is run on any other host; no human touches any other host.
  #
  # Enrollment is TWO-SIDED and needs no bearer credential: an enrolled host
  # supplies authorization (its roster key makes the commit ratchet-valid) and
  # the channel supplies identity binding (the key was generated on, and read
  # back from, a machine this host could reach at the name the instruction
  # gave). Neither side alone enrols.
  fleet_run_env
  require_jq
  require_yq
  add_class=durable
  add_job=
  add_ttl=24
  add_target=
  while [ $# -gt 0 ]; do
    case $1 in
      --ephemeral) add_class=ephemeral ;;
      --job)
        shift
        add_job=${1:-}
        ;;
      --ttl)
        shift
        add_ttl=${1:-24}
        ;;
      -*)
        printf 'roundhouse: unknown fleet-add option: %s\n' "$1" >&2
        exit 64
        ;;
      *) add_target=$1 ;;
    esac
    shift
  done
  fleet_host_name_ok "$add_target" || {
    printf 'roundhouse: fleet-add needs a host name: %s\n' "${add_target:-<empty>}" >&2
    exit 64
  }
  fleet_enroll_hours_ok "$add_ttl" || {
    printf 'roundhouse: --ttl takes whole hours: %s\n' "${add_ttl:-<empty>}" >&2
    exit 64
  }
  add_config=$(config_path)
  add_platform=$(jq -r --arg host "$add_target" '.machines[$host].platform // empty' \
    "$add_config" 2>/dev/null) || add_platform=
  add_operated=false
  add_ssh_prologue=$(fleet_remote_cli_prologue)
  if [ "$add_platform" = windows ]; then
    [ "$add_class" = durable ] && add_ssh=$(wsl_interop_alias "$add_config" "$add_target") || {
      printf 'roundhouse: %s needs a configured WSL SSH sibling and durable enrollment\n' "$add_target" >&2
      exit 64
    }
    add_operated=true
    add_ssh_prologue="$add_ssh_prologue
$(declare -f fleet_operated_instance_env)
sibling_store=\$(fleet_store_path)
sibling_key=\$(fleet_signing_key_path)
fleet_operated_instance_env '$add_target' || exit 65
if [ \"\$sibling_store\" = \"\$ROUNDHOUSE_FLEET_STORE\" ] ||
   [ \"\$sibling_store\" -ef \"\$ROUNDHOUSE_FLEET_STORE\" ] ||
   [ \"\$sibling_key\" = \"\$ROUNDHOUSE_FLEET_SIGNING_KEY\" ] ||
   [ \"\$sibling_key\" -ef \"\$ROUNDHOUSE_FLEET_SIGNING_KEY\" ]; then
  printf '%s\\n' 'roundhouse: operated store and key must be separate from the WSL sibling' >&2
  exit 65
fi"
  else
    add_ssh=$(fleet_ssh_destination "$add_target") || {
      printf 'roundhouse: %s resolves to an unusable ssh destination in config.json\n' \
        "$add_target" >&2
      exit 64
    }
  fi
  fleet_enroll_require_enrolled || exit $?
  add_store=$(fleet_store_path)
  # The full pass already holds this lock while it processes joins.
  add_lock=
  add_tmp=
  add_pending=
  add_restore=false
  fleet_vcs_push_started=false
  add_rollback=false
  if [ -z "$add_join" ]; then
    add_lock=$(fleet_lock_path)
    fleet_run_writer_lock_take "$add_lock" fleet-add || exit $?
  fi
  trap 'fleet_enroll_add_cleanup' EXIT
  fleet_lock_signals_exit
  fleet_vcs_store_ready "$add_store" || exit $?
  add_host=$(fleet_host_name)
  fleet_host_name_ok "$add_host" || exit 65
  add_domain=$(fleet_fleet_domain)
  add_principal="$add_target@$add_domain"
  # The principal is interpolated into a remote `sh -c` string below. The host
  # half is validated above; the DOMAIN half comes from identity.yaml, a git
  # config value or `gh api`, none of which this code wrote — so the composed
  # principal is checked before it can reach a shell.
  case $add_domain in
    ''|*[!A-Za-z0-9._-]*)
      printf 'roundhouse: refusing an unusable principal: %s\n' "$add_principal" >&2
      exit 64
      ;;
  esac
  add_roster=$(fleet_enroll_roster_path "$add_store")
  [ ! -L "$add_store/trust" ] && [ ! -L "$add_roster" ] || exit 65
  add_tmp=$(mktemp -d "${TMPDIR:-/tmp}/roundhouse-fleet-add.XXXXXX") || exit 65
  cp -p "$add_roster" "$add_tmp/original.yaml" || exit 65
  fleet_enroll_read "$add_tmp/original.yaml" >"$add_tmp/roster.json" || exit 65
  if [ "$add_rebuild" = true ]; then
    add_head=$(fleet_enroll_retirement_head "$add_store" "$add_target" rebuild) || {
      printf 'roundhouse: cannot verify a live durable member for %s on a single local main\n' "$add_target" >&2
      exit 65
    }
  fi
  if [ -n "$add_join" ]; then
    [ "$add_join" = "$add_store/joins/$add_target.yaml" ] &&
      [ ! -L "$add_store/joins" ] && [ ! -L "$add_join" ] || exit 65
    add_request=$(fleet_enroll_read "$add_join") || exit 65
    add_want=$(jq -ers --arg host "$add_target" --arg principal "$add_principal" \
      --arg address "$add_ssh" '
        select(length == 1) | .[0] |
        select(.host == $host and .principal == $principal and .address == $address) |
        .key | strings | select(test("^(ssh-|ecdsa-|sk-)[A-Za-z0-9@._+-]+ [A-Za-z0-9+/]+={0,2}\\z"))
      ' <<<"$add_request") || exit 65
    fleet_enroll_join_pending "$add_store" "$add_target" "$add_request" "$add_want" || exit 65
  fi
  add_genesis=$(fleet_store_id "$add_store")
  case "$add_genesis" in ''|*[!0-9a-f]*) exit 65 ;; esac
  add_remote=$(jj -R "$add_store" git remote list 2>/dev/null |
    awk '$1 == "origin" { print $2; exit }')
  # The bootstrap is a remote shell string. printf percent-q keeps a validated
  # URL as one argv value even when its URL syntax contains a shell metacharacter.
  add_remote_q=$(printf '%q' "$add_remote")
  # §10.6 AT ENROLLMENT, not one manual step per host afterwards. The sponsor
  # is about to push the newcomer's roster line to this remote and then tell
  # the newcomer to publish to it, so the question "does this remote answer
  # unauthenticated reads" has to be settled BEFORE anything is recorded — a
  # public remote must not acquire a roster line naming a new machine.
  #
  # Refuse and record nothing: no roster edit, no alert, no journal, no
  # identity written on the newcomer. Nothing to unwind.
  if [ -n "$add_remote" ]; then
    add_visibility=$(fleet_remote_visibility_probe "$add_remote")
    [ "${add_visibility%% *}" = true ] || {
      printf 'roundhouse: refusing to enrol %s: the fleet store remote is %s (%s), and nothing has been recorded\n' \
        "$add_target" "${add_visibility#* }" "$add_remote" >&2
      exit 65
    }
  fi

  if [ "$add_class" = ephemeral ]; then
    # §7.3a D. A sandbox is not DISCOVERED over a channel, it is INSTANTIATED
    # by its sponsor — which is why `channel_auth: runtime` is the strongest
    # binding in the system, stronger than known_hosts or tailscale: there is no
    # first-contact window to MITM.
    add_channel=runtime
    fleet_enroll_keygen "$add_tmp/leaf"
    add_pub=$add_tmp/leaf.pub
    add_key=$(fleet_signer_entry "$add_pub") || exit 65
    fleet_enroll_proof_write "$add_principal" "$add_tmp/leaf" "$add_tmp/proof.sig"
  else
    # Check the actual SSH endpoint (the WSL sibling for an operated host)
    # in every session, including the one that first writes the node key.
    add_expected=$(jq -ers --arg host "$add_target" --arg dest "$add_ssh" '
      select(length == 1) | .[0] |
      .machines as $machines | $machines[$host] |
      if .platform == "windows" then $machines[.wsl_interop_via] else . end |
      select(.transport == "ssh" and .ssh_alias == $dest) |
      select(.expected_hostname | type == "string" and test("^[A-Za-z0-9._-]+\\z")) |
      select(.expected_user | type == "string" and test("^[A-Za-z0-9._@-]+\\z")) |
      @sh "expected_hostname=\(.expected_hostname) expected_user=\(.expected_user)"
    ' "$add_config") || {
      printf 'roundhouse: %s needs an SSH destination with expected_hostname and expected_user in config.json\n' "$add_target" >&2
      exit 65
    }
    # Grade the channel for that same transport alias.
    add_channel=$(fleet_enroll_channel_auth "$add_ssh")
    add_ssh_prologue="$add_expected
if ! actual_hostname=\$(hostname) || ! actual_user=\$(id -un) ||
   [ \"\$actual_hostname\" != \"\$expected_hostname\" ] || [ \"\$actual_user\" != \"\$expected_user\" ]; then
  printf '%s\\n' 'roundhouse: SSH target identity does not match configured hostname/user' >&2
  exit 65
fi
$add_ssh_prologue
remote_identity=\$(fleet_identity_path)
[ ! -L \"\$remote_identity\" ] || exit 65
if [ -e \"\$remote_identity\" ]; then
  [ -f \"\$remote_identity\" ] || exit 65
  yq eval-all -e '[.] | select(length == 1) | .[0] |
    select(keys | length == (unique | length)) |
    .store_id == \"$add_genesis\" and .principal == \"$add_principal\" and
    .name == \"$add_target\" and .domain == \"$add_domain\"' \"\$remote_identity\" >/dev/null || {
    printf '%s\\n' 'roundhouse: existing identity.yaml fields do not match this host/store; back it up before re-enrolling' >&2
    exit 65
  }
fi"
    add_preflight="$(declare -f fleet_enroll_recipient_tip)
remote_store=\$(fleet_store_path)
if [ -d \"\$remote_store/.jj\" ]; then
  fleet_enroll_recipient_tip \"\$remote_store\" '$add_genesis' >/dev/null || exit 70
fi"
    add_pub=$add_tmp/leaf.pub
    ssh_run "$add_ssh" "$add_ssh_prologue
set -e
$add_preflight
remote_signing_key=\$(fleet_signing_key_path)
if [ -z '${add_join:+join}' ] && [ ! -f \"\$remote_signing_key\" ]; then
  remote_ssh_keygen=\$(fleet_remote_ssh_keygen_path)
  mkdir -p \"\$(dirname \"\$remote_signing_key\")\"
  \"\$remote_ssh_keygen\" -q -t ed25519 -f \"\$remote_signing_key\" \\
    -N \"\" -C \"\" </dev/null
fi
cat \"\$remote_signing_key.pub\"" >"$add_pub" || exit 69
    add_key=$(fleet_signer_entry "$add_pub") || exit 65
    [ "$(awk 'NF { n++ } END { print n+0 }' "$add_pub")" = 1 ] &&
      [[ $add_key =~ ^(ssh-|ecdsa-|sk-)[A-Za-z0-9@._+-]+\ [A-Za-z0-9+/]+={0,2}$ ]] &&
      { [ -z "$add_join" ] || [ "$add_key" = "$add_want" ]; } || {
      printf 'roundhouse: missing or mismatched node key from %s over the SSH lane\n' "$add_ssh" >&2
      exit 65
    }
    # A later SSH connection must still see the very key being sponsored.
    add_ssh_prologue="$add_ssh_prologue
$(declare -f fleet_signer_entry)
remote_signing_key=\$(fleet_signing_key_path)
[ -f \"\$remote_signing_key\" ] &&
  [ \"\$(fleet_signer_entry \"\$remote_signing_key.pub\")\" = $(printf '%q' "$add_key") ] || exit 65"
    ssh_run "$add_ssh" \
      "$add_ssh_prologue
remote_ssh_keygen=\$(fleet_remote_ssh_keygen_path)
printf '%s' '$add_principal' | \"\$remote_ssh_keygen\" -Y sign -n $fleet_trust_enroll_namespace -f \"\$remote_signing_key\" 2>/dev/null" \
      >"$add_tmp/proof.sig" || {
      printf 'roundhouse: could not obtain the node possession proof from %s\n' "$add_ssh" >&2
      exit 65
    }
  fi

  # The possession proof, verified against the namespace that is NOT `git`. A
  # sponsor watching the key being generated already proves possession; this
  # stops a sponsor enrolling a key nobody controls.
  [ -s "$add_tmp/proof.sig" ] &&
    fleet_trust_proof_verify "$add_principal" "$add_pub" "$add_tmp/proof.sig" || {
    printf 'roundhouse: %s did not produce a valid %s possession proof for %s\n' \
      "$add_target" "$fleet_trust_enroll_namespace" "$add_principal" >&2
    exit 65
  }

  if [ "$add_class" = durable ]; then
    add_keygen=$(system_ssh_keygen_path)
    : >"$add_tmp/sibling.fp" || exit 65
    if [ "$add_operated" = true ]; then
      ssh_run "$add_ssh" "$add_ssh_prologue
\"\$(fleet_remote_ssh_keygen_path)\" -lf \"\$sibling_key.pub\" -E sha256" >"$add_tmp/sibling.fp" || exit 65
      [ -s "$add_tmp/sibling.fp" ] || exit 65
    fi
    # Only an explicit re-add may reuse the target's own key. Rebuilding
    # requires a new identity, including when old retirement evidence exists.
    add_reuse=
    if [ -z "$add_join" ] && [ "$add_rebuild" = false ]; then add_reuse=$add_target; fi
    if ! "$add_keygen" -lf "$add_pub" -E sha256 >"$add_tmp/candidate.fp" ||
      ! jq -r --arg reuse "$add_reuse" '
        (.durable, .ephemeral, .retired) | objects | to_entries[] |
        select(.key != $reuse) | .value.key | strings
      ' "$add_tmp/roster.json" >"$add_tmp/roster.pub"; then
      printf 'roundhouse: could not verify signing key uniqueness for %s; nothing was recorded\n' "$add_target" >&2
      exit 65
    fi
    if [ -s "$add_tmp/roster.pub" ]; then
      "$add_keygen" -lf "$add_tmp/roster.pub" -E sha256 >>"$add_tmp/sibling.fp" || exit 65
    fi
    add_fingerprint=$(awk 'NR == 1 { print $2 }' "$add_tmp/candidate.fp")
    if awk -v key="$add_fingerprint" '$2 == key { found = 1 } END { exit !found }' "$add_tmp/sibling.fp"; then
      printf 'roundhouse: %s reuses a WSL sibling or another fleet principal signing key; nothing was recorded\n' "$add_target" >&2
      exit 65
    fi
  fi

  add_posture=
  if [ "$add_class" = durable ]; then
    [ -z "$add_join" ] ||
      fleet_enroll_join_pending "$add_store" "$add_target" "$add_request" "$add_want" || exit 65
    [ -z "$add_remote" ] || fleet_validate_fetch_url "$add_remote" || {
      printf 'roundhouse: the fleet store remote is unusable; the newcomer was not recorded\n' >&2
      exit 64
    }
    add_bootstrap_rc=0
    add_bootstrap=$(ssh_run "$add_ssh" "$add_ssh_prologue
set -e
$add_preflight
if [ ! -f \"\$remote_identity\" ]; then
  mkdir -p \"\$(dirname \"\$remote_identity\")\"
  printf 'store_id: %s\nprincipal: %s\nname: %s\ndomain: %s\n' \
    '$add_genesis' '$add_principal' '$add_target' '$add_domain' \
    >\"\$remote_identity\"
fi
if [ '$add_operated' = true ]; then
  yq -i '.platform = \"windows\"' \"\$remote_identity\"
fi
if [ ! -d \"\$remote_store/.jj\" ]; then
  [ -n $add_remote_q ] || {
    printf '%s\n' 'roundhouse: no fleet store remote was supplied for bootstrap' >&2
    exit 69
  }
  [ ! -e \"\$remote_store\" ] || {
    printf '%s\n' 'roundhouse: the store path exists but is not a fleet store; move it aside and retry' >&2
    exit 65
  }
  jj git clone --colocate $add_remote_q \"\$remote_store\" >/dev/null
fi
\"\$rh\" fleet-init >/dev/null
\"\$rh\" fleet-enroll >/dev/null 2>&1
[ \"\$(fleet_signer_entry \"\$remote_signing_key.pub\")\" = $(printf '%q' "$add_key") ] || exit 65
" 2>&1) || add_bootstrap_rc=$?
    [ "$add_bootstrap_rc" -eq 0 ] || {
      printf 'roundhouse: bootstrap of %s failed over %s; no roster line was recorded:\n%s\n' \
        "$add_target" "$add_ssh" "$add_bootstrap" >&2
      exit 69
    }
    # An inconclusive visibility probe remains a warning. A changed endpoint
    # or key detected by the prologue must stop the roster write.
    add_posture=$(ssh_run "$add_ssh" "$add_ssh_prologue
\"\$rh\" fleet-verify-remote 2>&1 || exit 1" 2>&1) || {
      [ "$?" -ne 65 ] || exit 65
      add_posture=
    }
  fi

  [ -z "$add_join" ] ||
    fleet_enroll_join_pending "$add_store" "$add_target" "$add_request" "$add_want" || exit 65
  add_now=$(fleet_now)
  add_stage="$add_tmp/next"
  if [ "$add_rebuild" = true ]; then
    add_lineage="lineage/$(date -u +%s)-$add_target-rebuild.yaml"
    add_files=("$add_lineage")
  elif [ "$add_class" = ephemeral ]; then
    add_files=("journal/$add_host/${add_now%%T*}.yaml")
  else
    add_alert=$(fleet_alert_name "roster-change-$add_channel" "roster-$add_target") || exit 65
    add_files=("hosts/$add_target.yaml" "alerts/$add_host/$add_alert")
    case $add_posture in
      *'first push is permitted'*) ;;
      *)
        add_alert=$(fleet_alert_name remote-posture "posture-$add_target") || exit 65
        add_files+=("alerts/$add_host/$add_alert") ;;
    esac
  fi
  add_files+=("joins/$add_target.yaml" "$fleet_trust_roster_file")
  fleet_enroll_stage_files || exit 65
  add_roster=$(fleet_enroll_roster_path "$add_stage")
  cmp -s "$add_tmp/original.yaml" "$add_roster" || exit 65
  fleet_enroll_roster_touch "$add_roster" || exit 65
  if [ "$add_rebuild" = true ]; then
    fleet_enroll_retire "$add_roster" "$add_target" "$add_head" || exit 65
    fleet_record_write "$add_stage/$add_lineage" \
      "$(jq -cn --arg host "$add_target" --arg by "$add_host" \
        --arg at "$add_now" --arg commit "$add_head" \
        '{host:$host, event:"rebuilt", by:$by, at:$at,
          old_key_revoked_at_commit:$commit}')" || exit 65
  fi
  if [ "$add_class" = ephemeral ]; then
    fleet_enroll_block "$add_roster" ephemeral "$add_target" "$(jq -cn \
      --arg principal "$add_principal" \
      --arg key "$add_key" --arg sponsor "$add_host" \
      --arg job "$add_job" --arg channel "$add_channel" --arg after "$add_now" \
      --arg before "$(fleet_enroll_deadline "$add_ttl")" \
      '{principal:$principal, key:$key, sponsor:$sponsor, job:$job,
        channel_auth:$channel, valid_after:$after, valid_before:$before}')" || exit 65
  else
    fleet_enroll_block "$add_roster" durable "$add_target" "$(jq -cn \
      --arg principal "$add_principal" \
      --arg key "$add_key" --arg by "$add_host" \
      --arg channel "$add_channel" --arg at "$add_now" \
      '{principal:$principal, key:$key, enrolled_by:$by,
        channel_auth:$channel, enrolled_at:$at}')" || exit 65
    if [ "$add_rebuild" = true ]; then
      FLEET_ENROLL_TO=$add_target yq -i -P '
        (.durable // {} | keys) as $live |
        with(select(.ephemeral != null);
          (.ephemeral[] | select((.sponsor // "") as $s |
            ($live | contains([$s])) | not) | .sponsor) = strenv(FLEET_ENROLL_TO))
      ' "$add_roster" || exit 65
    elif ! fleet_enroll_seed_host_facts "$add_stage" "$add_target"; then
      printf 'roundhouse: could not seed hosts/%s.yaml for the re-add\n' \
        "$add_target" >&2
      exit 65
    fi
  fi
  fleet_enroll_bump "$add_roster" || exit 65
  add_candidate=$(fleet_enroll_read "$add_roster") || exit 65
  jq -e --slurpfile before "$add_tmp/roster.json" --arg name "$add_target" \
    --arg class "$add_class" --arg principal "$add_principal" --arg key "$add_key" '
      .generation == ($before[0].generation + 1) and
      ([.durable, .ephemeral | objects | select(has($name))] | length == 1) and
      .[$class][$name].principal == $principal and .[$class][$name].key == $key
    ' <<<"$add_candidate" >/dev/null || exit 65
  if [ "$add_rebuild" = true ]; then
    current_head=$(fleet_enroll_retirement_head "$add_store" "$add_target" rebuild) || exit 65
    [ "$current_head" = "$add_head" ] && fleet_enroll_install_files || exit 65
    add_rollback=false
    fleet_alert_write "$add_store" "$add_host" roster-change "roster-rebuild-$add_target" \
      "$add_target rebuilt with a new key over a $add_channel channel; its old key's history stays valid" || :
    printf 'roundhouse: reconstituted %s as %s (working copy — the next run publishes it)\n' \
      "$add_target" "$add_principal"
    exit 0
  fi

  # EVERY roster change alerts on every host, always, and leads the recap. On a
  # five-host fleet this is a two-to-three-times-a-year event: if it fires and
  # the human did not just ask for a machine to be added, THAT is the compromise
  # notification, and it fires within one fast interval. `tofu` gets its own
  # class so the weakest path is the loudest.
  if [ "$add_class" = ephemeral ]; then
    fleet_journal_append "$add_stage" "$add_host" \
      "$(jq -cn --arg item "trust.$add_target" --arg at "$add_now" \
        --arg d "$add_channel" \
        '{item:$item, digest:$d, outcome:"enrolled", at:$at}')" || :
  else
    fleet_alert_write "$add_stage" "$add_host" \
      "roster-change${add_channel:+-$add_channel}" "roster-$add_target" \
      "$add_target enrolled as $add_principal over a $add_channel channel; soak $(fleet_trust_soak_hours "$add_class" "$add_channel")h before its fleet-layer writes land" ||
      :
    case $add_posture in
      *'first push is permitted'*) ;;
      *)
        fleet_alert_write "$add_stage" "$add_host" remote-posture \
          "posture-$add_target" \
          "remote posture for $add_target is unverified over the SSH lane; run fleet-verify-remote before its first fleet-run" ||
          :
        ;;
    esac
  fi

  [ -z "$add_join" ] ||
    fleet_enroll_join_pending "$add_store" "$add_target" "$add_request" "$add_want" || exit 65
  fleet_enroll_install_files || exit $?
  add_restore=true
  add_commit=$(fleet_enroll_commit "$add_store" "$add_host" \
    "enrol $add_target as $add_principal ($add_class, channel_auth $add_channel)") || exit 65
  # ENROLLMENT IS NOT COMPLETE UNTIL THE SPONSOR'S COMMIT IS ON `main@origin`.
  # That is what makes the ancestry property true — a host cannot possess a
  # newcomer's commit without possessing the commit that enrolled it — so
  # additions have no propagation window and no host ever observes `unknown`
  # for a legitimate newcomer. It blocks here and fails loudly.
  fleet_vcs_publish "$add_store" "$add_commit" enrollment || {
    [ "$fleet_vcs_push_started" = true ] || exit 65
    printf 'roundhouse: publication of the enrollment for %s is unconfirmed. Reconcile main and main@origin before retrying\n' \
      "$add_target" >&2
    exit 75
  }
  add_rollback=false

  if [ "$add_class" = durable ]; then
    # fleet-seed writes the newcomer's working copy. It must sit on the
    # published sponsor commit, not on fleet-enroll's pre-enrollment child,
    # or the first fleet-run holds every seeded item as unknown.
    add_commit_q=$(printf '%q' "$add_commit")
    add_seed_rc=0
    add_seed=$(ssh_run "$add_ssh" "$add_ssh_prologue
set -e
remote_store=\$(fleet_store_path)
jj -R \"\$remote_store\" git fetch --remote origin >/dev/null
$(declare -f fleet_vcs_main_ancestry fleet_vcs_advance_main fleet_enroll_recipient_tip fleet_enroll_seed_main)
fleet_enroll_seed_main \"\$remote_store\" $add_commit_q || exit 70
# Windows seeds only in the interactive session through local interop.
if [ '$add_operated' = false ]; then
  \"\$rh\" fleet-seed 2>&1
fi
" 2>&1) || add_seed_rc=$?
    [ "$add_seed_rc" -eq 0 ] || {
      fleet_alert_write "$add_store" "$add_host" bootstrap-seed \
        "seed-$add_target" \
        "$add_target enrollment is published, but its host-side seed could not fetch the enrollment head; run fleet-seed after the next verified fetch" ||
        :
      printf 'roundhouse: %s enrollment is published but host-side seeding failed over %s; run fleet-seed after the enrollment head is fetched:\n%s\n' \
        "$add_target" "$add_ssh" "$add_seed" >&2
      exit 69
    }
  fi

  if [ "$add_class" = ephemeral ]; then
    # Step 2 of D: hand it, over the runtime boundary just created, the remote
    # URL, the store_id and the key. Data, not paste.
    rm -rf "$add_tmp/before" "$add_stage" "$add_tmp/original.yaml" "$add_tmp/roster.json"
    printf '%s\n' "$add_remote" >"$add_tmp/handoff.remote"
    printf 'roundhouse: leaf %s enrolled; hand it over the runtime boundary — remote %s, store_id %s, key %s\n' \
      "$add_target" "${add_remote:-<none>}" "$add_genesis" "$add_tmp/leaf"
    printf 'roundhouse: private key path %s (copy it into the sandbox; it is not stored here)\n' \
      "$add_tmp/leaf"
    add_tmp=
    exit 0
  fi
  # Step 5-7: hand wren the remote URL and store_id over the SAME channel —
  # data, not a paste — and let it clone, check genesis == store_id and ratchet
  # to head on its own.
  # §10.6's posture, established HERE where it can be, rather than left as one
  # manual step per host. `fleet-verify-remote` is a one-time per-host probe
  # that nothing ever self-invoked, so an added host could review and journal
  # but not PUBLISH — its first push hit the first-push gate and stopped. Three
  # hosts sat in exactly that state.
  #
  # The probe runs ON THE NEWCOMER, over the channel that is already
  # authenticated, and not here: posture is host-local by design and keyed on
  # the URL that host resolves. Copying this host's verdict onto that host
  # would be asserting something nobody measured there.
  #
  # The bootstrap cloned the hub history before this roster commit, so the
  # newcomer cannot create a rival genesis. Its identity was checked against
  # the hub store id before cloning, and the posture below is measured on the
  # newcomer itself rather than inferred from the sponsor.
  printf 'roundhouse: enrolled %s as %s over %s (channel_auth %s, store id %s)\n' \
    "$add_target" "$add_principal" "$add_ssh" "$add_channel" "$add_genesis"
  case $add_posture in
    *'first push is permitted'*)
      printf 'roundhouse: %s verified the remote as private; its first fleet-run publishes with no further step\n' \
        "$add_target"
      ;;
    *'no origin remote'*)
      # The fresh-host case, and the honest report of it: enrollment is
      # COMPLETE — the roster line is published and the ratchet is satisfied —
      # and this is what remains between here and its first publish.
      #
      # THE BOOTSTRAP STORE IS IN THE WAY, which is why the first step is a
      # move and not a clone. `fleet-enroll` above ran against a store with no
      # history, so it did what §12 says to do there: it wrote its OWN
      # self-signed genesis. That store is a different fleet from this one, its
      # path is occupied, and `jj git clone` into an occupied path refuses. The
      # node key is at ~/.ssh/roundhouse_node_ed25519, OUTSIDE the store, so
      # moving the store aside costs the newcomer nothing it needs — the key
      # this host just enrolled survives, which is what makes this recoverable
      # rather than a re-add.
      printf 'roundhouse: %s has no fleet store yet — its bootstrap store is its own genesis, not this fleet. On %s: `mv ~/.config/roundhouse/store ~/.config/roundhouse/store.bootstrap`, `jj git clone --colocate %s ~/.config/roundhouse/store`, then `roundhouse fleet-init && roundhouse fleet-enroll && roundhouse fleet-verify-remote`. The node key is outside the store and survives the move.\n' \
        "$add_target" "$add_ssh" "${add_remote:-<remote>}" >&2
      ;;
    *)
      if [ -n "$add_posture" ]; then
        add_posture_reason=probe-refused
      else
        add_posture_reason='<no answer over the ssh lane>'
      fi
      printf 'roundhouse: %s remote posture is unverified over the SSH lane; run fleet-verify-remote before its first fleet-run (%s)\n' \
        "$add_target" "$add_posture_reason" >&2
      ;;
  esac
)

fleet_enroll_deadline() {
  # now + N hours, ISO8601 Z. BSD and GNU date disagree about the flag — and
  # when NEITHER parses this REFUSES rather than falling through to `fleet_now`,
  # which minted an already-expired window and called it success.
  fleet_enroll_hours_ok "${1:-}" || return 1
  date -u -v+"$1"H +%Y-%m-%dT%H:%M:%SZ 2>/dev/null ||
    date -u -d "$1 hours" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null ||
    return 1
}

# --- §7.3a B: told on the newcomer -------------------------------------------

fleet_join_command() (
  # `roundhouse fleet-join REMOTE` — the FALLBACK, and B reduces to A: the hub
  # proves credential possession and carries notification; SSH proves the key
  # belongs to a reachable machine actually running roundhouse.
  #
  # `joins/` is INERT BY CONSTRUCTION — never applied, only read as a hint — so
  # the `unknown`-signed commit this writes is harmless. THE HUB IS THE OUTER
  # BOUNDARY AND NEVER THE AUTHORIZATION: if hub-push alone could enrol, a
  # stolen token would escalate from noisy nuisance to total compromise.
  fleet_run_env
  require_jq
  require_yq
  join_remote=$1
  fleet_validate_fetch_url "$join_remote" || {
    printf 'roundhouse: refusing an unusable store remote: %s\n' "$join_remote" >&2
    exit 64
  }
  join_store=$(fleet_store_path)
  [ -d "$join_store/.jj" ] || {
    printf 'roundhouse: no fleet store at %s; clone it first (`jj git clone --colocate`), then run `roundhouse fleet-init`\n' \
      "$join_store" >&2
    exit 69
  }
  # Step 2: verify genesis == store_id. `jj git clone` performs no check
  # whatsoever on remote content, so this comparison is the only thing standing
  # between this host and a foreign store.
  fleet_store_id_assert "$join_store" || exit 65
  join_host=$(fleet_host_name)
  join_principal=$(fleet_principal)
  join_key=$(fleet_signing_key_path)
  fleet_enroll_keygen "$join_key"
  join_tmp=$(mktemp -d "${TMPDIR:-/tmp}/roundhouse-fleet-join.XXXXXX")
  trap 'rm -rf "$join_tmp"' EXIT HUP INT TERM
  fleet_enroll_proof_write "$join_principal" "$join_key" "$join_tmp/proof.sig"
  mkdir -p "$join_store/joins"
  join_record=$(jq -cn --arg host "$join_host" --arg principal "$join_principal" \
    --arg key "$(fleet_signer_entry "$join_key.pub")" \
    --arg proof "$(tr -d '\n' <"$join_tmp/proof.sig")" \
    --arg address "$(fleet_identity_get address)" --arg at "$(fleet_now)" \
    '{host:$host, principal:$principal, key:$key, proof:$proof,
      address:(if $address == "" then $host else $address end), at:$at}')
  fleet_record_write "$join_store/joins/$join_host.yaml" "$join_record"
  printf 'roundhouse: wrote joins/%s.yaml — it is INERT and never applied; an enrolled host verifies the key over SSH and commits the roster line (§7.3a B)\n' \
    "$join_host"
  printf 'roundhouse: this commit will sign as `unknown`, and that is correct: %s is not trusted yet\n' \
    "$join_host"
)

fleet_enroll_process_joins() {
  # A join is an untrusted hint. Only a new name may use this path, and
  # enrollment must prove the requested key at the configured destination.
  [ -d "$1/joins" ] && [ ! -L "$1/joins" ] || return 0
  for fleet_enroll_join in "$1"/joins/*.yaml; do
    [ -f "$fleet_enroll_join" ] && [ ! -L "$fleet_enroll_join" ] || continue
    fleet_enroll_who=${fleet_enroll_join##*/}
    fleet_enroll_who=${fleet_enroll_who%.yaml}
    fleet_host_name_ok "$fleet_enroll_who" || {
      fleet_alert_write "$1" "$2" join-unverified join-invalid-name \
        "a joins/ file name is not a valid host and was refused, not executed" || :
      continue
    }
    fleet_enroll_join_pending "$1" "$fleet_enroll_who" || continue
    fleet_enroll_add "$fleet_enroll_join" "$fleet_enroll_who" >/dev/null 2>&1 && continue
    case $? in
      74|75)
        # The full pass treats ordinary unverified hints as nonfatal. End
        # that pass here so its normal finish cannot retry an uncertain push.
        printf 'roundhouse: enrollment of %s needs reconciliation before publication\n' "$fleet_enroll_who" >&2
        exit 75 ;;
    esac
    fleet_alert_write "$1" "$2" join-unverified "join-$fleet_enroll_who" \
      "joins/$fleet_enroll_who.yaml could not be verified and enrolled; check the configured SSH identity, address and key" || :
  done
}

# --- §7.3a C / §7.8: removal, renewal, reparenting, reconstitution ------------

fleet_remove_command() (
  # `roundhouse fleet-remove HOST [--burn] [--authority-receipt REF]` — one
  # instruction, no fan-out.
  # Every host, next fetch: the removed host's FUTURE commits verify against a
  # roster-at-parent that no longer lists it and are held; its PAST commits
  # verify against rosters that did list it and stay good. That is why the fleet
  # does not take an outage to cut off one machine.
  fleet_run_env
  require_jq
  require_yq
  remove_target=
  remove_burn=
  remove_receipt=
  while [ $# -gt 0 ]; do
    case $1 in
      --burn)
        [ -z "$remove_burn" ] || {
          printf 'roundhouse: duplicate --burn\n' >&2
          exit 64
        }
        remove_burn=--burn
        ;;
      --authority-receipt)
        shift
        [ -n "${1:-}" ] || {
          printf 'roundhouse: --authority-receipt needs a reference\n' >&2
          exit 64
        }
        [ -z "$remove_receipt" ] || {
          printf 'roundhouse: duplicate --authority-receipt\n' >&2
          exit 64
        }
        remove_receipt=$1
        ;;
      -* )
        printf 'roundhouse: unknown fleet-remove option: %s\n' "$1" >&2
        exit 64
        ;;
      *)
        [ -z "$remove_target" ] || {
          printf 'roundhouse: fleet-remove takes one host name\n' >&2
          exit 64
        }
        remove_target=$1
        ;;
    esac
    shift
  done
  [ -z "$remove_receipt" ] || [ "$remove_burn" = --burn ] || {
    printf 'roundhouse: --authority-receipt is only valid with --burn\n' >&2
    exit 64
  }
  # THE SAME GUARD `fleet_add_command` HAS, on the verb that DELETES. Two `rm`s
  # below build their paths straight from this argument, and dispatch accepts
  # one argument including the empty string: `fleet-remove ''` resolved to
  # `rm -rf "$store/hosts/"` and took every host file in the store, and
  # `fleet-remove ../../SECRET` deleted a sibling directory outside the store
  # entirely. With enough `../` that reaches ~/.ssh and this host's node
  # signing key.
  fleet_host_name_ok "$remove_target" || {
    printf 'roundhouse: fleet-remove needs a host name: %s\n' \
      "${remove_target:-<empty>}" >&2
    exit 64
  }
  fleet_enroll_require_enrolled || exit $?
  remove_store=$(fleet_store_path)
  remove_lock=$(fleet_lock_path)
  fleet_run_writer_lock_take "$remove_lock" fleet-remove || exit $?
  trap 'fleet_lock_release "$remove_lock" "$fleet_lock_nonce_held" || :' EXIT
  fleet_lock_signals_exit
  fleet_vcs_store_ready "$remove_store" || exit $?
  remove_host=$(fleet_host_name)
  remove_roster=$(fleet_enroll_roster_path "$remove_store")
  [ -f "$remove_roster" ] || {
    printf 'roundhouse: no roster at %s\n' "$remove_roster" >&2
    exit 65
  }
  remove_head=$(fleet_enroll_retirement_head "$remove_store" "$remove_target" remove) || {
    printf 'roundhouse: cannot verify %s and its sponsored members against a single local main\n' "$remove_target" >&2
    exit 65
  }
  remove_head_short=${remove_head:0:12}
  [ -z "$remove_receipt" ] ||
    fleet_trust_authority_receipt_verify_and_consume "$remove_receipt" \
      fleet-remove "$remove_target" || exit $?
  fleet_enroll_cascade "$remove_roster" "$remove_target" "$remove_head" "$remove_store" || exit 65
  fleet_enroll_retire "$remove_roster" "$remove_target" "$remove_head" "$remove_store" || exit 65
  fleet_enroll_bump "$remove_roster" || exit 65
  rm -f "$remove_store/hosts/$remove_target.yaml"
  rm -rf "$remove_store/hosts/$remove_target"
  fleet_record_write "$remove_store/lineage/$(date -u +%s)-$remove_target.yaml" \
    "$(jq -cn --arg host "$remove_target" --arg by "$remove_host" \
      --arg at "$(fleet_now)" --arg commit "$remove_head" \
      '{host:$host, event:"retired", by:$by, at:$at,
        revoked_at_commit:$commit}')"
  fleet_alert_write "$remove_store" "$remove_host" roster-change \
    "roster-remove-$remove_target" \
    "$remove_target retired at commit[$remove_head_short] (retirement); its past commits stay valid and its future ones stop verifying everywhere on the next fetch" ||
    :
  printf 'roundhouse: retired %s at %s (working copy — the next run publishes it)\n' \
    "$remove_target" "$remove_head_short"
  case $remove_burn in
    --burn)
      # The KRL survives SOLELY as the emergency lever for "this key's history
      # is itself suspect", and its totality is a feature once it is not the
      # only lever. It is host-local, so this is out-of-band by construction.
      printf 'roundhouse: --burn is the deliberate second lever and is retroactive AND TOTAL — every commit %s ever made flips to `bad`\n' \
        "$remove_target" >&2
      printf 'roundhouse: run `ssh-keygen -k -u -f %s/krl <key.pub>` on every host, then `roundhouse fleet-doctor` on each (§12)\n' \
        "$(fleet_trust_root)" >&2
      ;;
  esac
)

fleet_renew_command() (
  # `roundhouse fleet-renew NAME [HOURS]` — §7.8 B. A stopped container is not a
  # security event and must not become one: the window lapses, every commit it
  # already made stays `good`, and restarting is one field (entry survived
  # pruning) or one block (entry was pruned). Identity continuity is FREE
  # because the key never changed — same principal, same key, same historical
  # commits still verifying — which is why no tombstone mechanism exists.
  fleet_run_env
  require_jq
  require_yq
  renew_name=$1
  renew_hours=${2:-24}
  fleet_host_name_ok "$renew_name" || {
    printf 'roundhouse: fleet-renew needs a member name: %s\n' \
      "${renew_name:-<empty>}" >&2
    exit 64
  }
  fleet_enroll_hours_ok "$renew_hours" || {
    printf 'roundhouse: fleet-renew takes whole hours: %s\n' "$renew_hours" >&2
    exit 64
  }
  fleet_enroll_require_enrolled || exit $?
  renew_store=$(fleet_store_path)
  fleet_vcs_store_ready "$renew_store" || exit $?
  renew_roster=$(fleet_enroll_roster_path "$renew_store")
  FLEET_ENROLL_NAME=$renew_name yq -e \
    '(.ephemeral // {}) | has(strenv(FLEET_ENROLL_NAME))' "$renew_roster" \
    >/dev/null 2>&1 || {
    printf 'roundhouse: %s is not a live ephemeral entry; it was pruned, so re-add the SAME key with `roundhouse fleet-add --ephemeral %s`\n' \
      "$renew_name" "$renew_name" >&2
    exit 65
  }
  FLEET_ENROLL_NAME=$renew_name FLEET_ENROLL_UNTIL=$(fleet_enroll_deadline "$renew_hours") \
    yq -i -P '.ephemeral[strenv(FLEET_ENROLL_NAME)].valid_before = strenv(FLEET_ENROLL_UNTIL)' \
    "$renew_roster"
  fleet_enroll_bump "$renew_roster"
  printf 'roundhouse: renewed %s for %sh (working copy — the next run publishes it)\n' \
    "$renew_name" "$renew_hours"
)

fleet_reparent_command() (
  # `roundhouse fleet-reparent` — §7.8 A. Any durable member may adopt orphans.
  # No coordination, no election, no race that matters: two hosts adopting the
  # same orphans produce a value-level conflict in one YAML field, which §8.3
  # already holds and §8.2b's agent resolves from the commit descriptions.
  fleet_run_env
  require_jq
  require_yq
  fleet_enroll_require_enrolled || exit $?
  reparent_store=$(fleet_store_path)
  fleet_vcs_store_ready "$reparent_store" || exit $?
  reparent_host=$(fleet_host_name)
  reparent_roster=$(fleet_enroll_roster_path "$reparent_store")
  reparent_any=0
  for reparent_leaf in $(fleet_enroll_orphans "$reparent_roster"); do
    FLEET_ENROLL_NAME=$reparent_leaf FLEET_ENROLL_TO=$reparent_host \
      yq -i -P '.ephemeral[strenv(FLEET_ENROLL_NAME)].sponsor = strenv(FLEET_ENROLL_TO)' \
      "$reparent_roster"
    reparent_any=1
    printf 'roundhouse: adopted %s\n' "$reparent_leaf"
  done
  [ "$reparent_any" -eq 1 ] || {
    printf 'roundhouse: no orphans\n'
    exit 0
  }
  fleet_enroll_bump "$reparent_roster"
)

fleet_reconstitute_command() (
  # `roundhouse fleet-reconstitute HOST` — §7.8 C. New hardware means a new key,
  # correctly, and it is ONE COMMIT: the lineage record, the new key, the old
  # entry retired, and the old entry's orphans reparented onto the new one.
  #
  # The old key's history stays valid, the new key starts clean, and THE ORPHANS
  # NEVER LAPSED AT ANY POINT DURING THE REBUILD — the payoff of "sponsorship is
  # not validity". `lineage/` is reused, not invented: a rebuild is a rename
  # with a key change.
  fleet_host_name_ok "$1" || {
    printf 'roundhouse: fleet-reconstitute needs a host name: %s\n' "${1:-<empty>}" >&2
    exit 64
  }
  fleet_enroll_add rebuild "$1"
)

# --- §7.11 checkpoints, re-root, and the aging that rides the full pass -------

fleet_checkpoint_command() (
  # `roundhouse fleet-checkpoint` — an ordinary commit containing one file,
  # RATCHET-VALID LIKE ANYTHING ELSE: signed by a durable member, verified
  # against the roster at its parent. No new trust rule, no new signature type,
  # no quorum. Only durable members may checkpoint and that needs no new
  # enforcement — a checkpoint is a fleet-shared path, which leaves are already
  # refused.
  fleet_run_env
  require_jq
  require_yq
  fleet_enroll_require_enrolled || exit $?
  ckpt_store=$(fleet_store_path)
  fleet_vcs_store_ready "$ckpt_store" || exit $?
  ckpt_host=$(fleet_host_name)
  ckpt_heads=$(fleet_vcs_heads_local "$ckpt_store") || {
    printf 'roundhouse: could not inspect local main before checkpointing\n' >&2
    exit 65
  }
  ckpt_head_count=$(printf '%s\n' "$ckpt_heads" | grep -c . || true)
  [ "$ckpt_head_count" -eq 1 ] || {
    [ "$ckpt_head_count" -gt 1 ] &&
      printf 'roundhouse: local main is conflicted; resolve it before checkpointing\n' >&2 ||
      printf 'roundhouse: local main is absent; initialize or reconcile it before checkpointing\n' >&2
    exit 65
  }
  ckpt_head=$(printf '%s\n' "$ckpt_heads" | head -1)
  ckpt_working_copy_empty=$(jj -R "$ckpt_store" log -r @ --no-graph -T 'empty' 2>/dev/null) || {
    printf 'roundhouse: could not inspect the jj working copy before checkpointing\n' >&2
    exit 65
  }
  [ "$ckpt_working_copy_empty" = true ] || {
    printf 'roundhouse: checkpoint refuses a nonempty jj working copy; publish or reconcile it first\n' >&2
    exit 65
  }
  # `@` may be jj's empty working-copy child on an older line while `main`
  # carries an unpushed local head. Stage the checkpoint on the selected
  # bookmark head before fleet_enroll_commit describes @; otherwise the
  # bookmark move is a backwards/sideways edit and the checkpoint never
  # becomes the tagged commit that fleet-reroot can archive.
  jj -R "$ckpt_store" new "$ckpt_head" >/dev/null || {
    printf 'roundhouse: could not stage the checkpoint on local main %s\n' \
      "$ckpt_head" >&2
    exit 65
  }
  ckpt_tmp=$(mktemp -d "${TMPDIR:-/tmp}/roundhouse-checkpoint.XXXXXX")
  trap 'rm -rf "$ckpt_tmp"' EXIT HUP INT TERM
  fleet_trust_roster_at_head "$ckpt_store" "$ckpt_head" "$ckpt_tmp/roster"
  fleet_run_export "$ckpt_store" "$ckpt_head" "$ckpt_tmp/layers"
  fleet_trust_roster_show "$ckpt_store" "$ckpt_head" "$ckpt_tmp/signers.yaml"
  # `prior_checkpoint` chains the records so a reader can walk backwards
  # without the tags; it is provenance, never a gate.
  ckpt_prior=$(ls "$ckpt_store/checkpoints" 2>/dev/null | LC_ALL=C sort | tail -1)
  ckpt_prior=${ckpt_prior%.yaml}
  [ -z "$ckpt_prior" ] ||
    ckpt_prior=$(yq -r '.covers_through // ""' \
      "$ckpt_store/checkpoints/$ckpt_prior.yaml" 2>/dev/null || printf '')
  ckpt_epoch=$(date -u +%s)
  mkdir -p "$ckpt_store/checkpoints"
  fleet_record_write "$ckpt_store/checkpoints/$ckpt_epoch.yaml" \
    "$(fleet_trust_checkpoint_record \
      "$(fleet_trust_generation "$ckpt_tmp/signers.yaml")" "$ckpt_head" \
      "$ckpt_prior" \
      "sha256:$(sha256_file "$ckpt_tmp/roster")" \
      "sha256:$(fleet_fold "$ckpt_tmp/layers" "$ckpt_host" | sha256_stream)")"
  ckpt_commit=$(fleet_enroll_commit "$ckpt_store" "$ckpt_host" \
    "checkpoint $ckpt_epoch through $ckpt_head") || exit 65
  fleet_vcs_publish "$ckpt_store" "$ckpt_commit" || exit $?
  # CHECKPOINTS ARE TAGS. A bookmark confers no immutability — measured on
  # properly isolated sibling commits, the same rewrite succeeded through a
  # bookmark and was refused through a tag.
  fleet_trust_checkpoint_tag "$ckpt_store" "$ckpt_commit" "$ckpt_epoch" || {
    printf 'roundhouse: the checkpoint commit landed but could not be tagged; it is NOT immutable\n' >&2
    exit 65
  }
  ckpt_tag_ref="refs/tags/rh-checkpoint-$ckpt_epoch"
  ckpt_archive_ref=$(fleet_trust_archive_ref "$(date -u +%Y%m%d)")
  git -C "$ckpt_store" update-ref "$ckpt_archive_ref" "$ckpt_commit" || {
    printf 'roundhouse: the checkpoint tag exists locally but its archive ref could not be created\n' >&2
    exit 65
  }
  jj -R "$ckpt_store" git import >/dev/null 2>&1 || {
    printf 'roundhouse: the checkpoint archive ref could not be imported into jj\n' >&2
    exit 65
  }
  fleet_vcs_publish_refs "$ckpt_store" "$ckpt_commit" \
    "$ckpt_tag_ref" "$ckpt_archive_ref" || exit $?
  printf 'roundhouse: checkpoint %s at %s, tagged rh-checkpoint-%s\n' \
    "$ckpt_epoch" "$ckpt_commit" "$ckpt_epoch"
)

fleet_reroot_command() (
  # `roundhouse fleet-reroot [--authority-receipt REF]` — deliberate and instruction-driven, because it
  # rewrites what every clone starts from.
  #
  # THE ARCHIVE REF IS MANDATORY. A re-root is byte-for-byte indistinguishable
  # from the §7.12.3 rollback attack except by the archive: a host offline
  # across one finds its monotonic reviewed-ref is not an ancestor of the new
  # root, which the rollback rule says to treat as an attack. That behaviour is
  # correct and must not be softened — so the archive is part of the protocol,
  # not hygiene, and this refuses to re-root without publishing one.
  fleet_run_env
  require_jq
  require_yq
  reroot_receipt=
  while [ $# -gt 0 ]; do
    case $1 in
      --authority-receipt)
        shift
        [ -n "${1:-}" ] || {
          printf 'roundhouse: --authority-receipt needs a reference\n' >&2
          exit 64
        }
        [ -z "$reroot_receipt" ] || {
          printf 'roundhouse: duplicate --authority-receipt\n' >&2
          exit 64
        }
        reroot_receipt=$1
        ;;
      *)
        printf 'roundhouse: unknown fleet-reroot option: %s\n' "$1" >&2
        exit 64
        ;;
    esac
    shift
  done
  fleet_enroll_require_enrolled || exit $?
  reroot_store=$(fleet_store_path)
  fleet_vcs_store_ready "$reroot_store" || exit $?
  # Refresh the remote bookmark before choosing the archive input. A stale
  # main@origin can hide a reviewed commit another host pushed after this
  # checkpoint; archiving anyway would strand that host in rollback hold.
  fleet_vcs_fetch "$reroot_store" origin || {
    printf 'roundhouse: could not refresh origin before re-rooting; refusing to publish an archive\n' >&2
    exit 65
  }
  # The working copy and local main are allowed to move after a checkpoint.
  # The immutable tagged commit is the recovery input; selecting it through
  # `heads_local` makes reroot depend on the current WC/bookmark shape and is
  # exactly what breaks §7.11.2 on a diverged store.
  reroot_tag=$(git -C "$reroot_store" for-each-ref --count=1 \
    --sort=-refname --format='%(refname)' 'refs/tags/rh-checkpoint-*' \
    2>/dev/null)
  reroot_head=$(git -C "$reroot_store" rev-parse --verify \
    "$reroot_tag^{commit}" 2>/dev/null) || reroot_head=
  [ -n "$reroot_head" ] || {
    printf 'roundhouse: re-root starts from a tagged checkpoint; run `roundhouse fleet-checkpoint` first (§7.11.2 step 1)\n' >&2
    exit 65
  }
  reroot_origin_heads=$(fleet_vcs_head_origin "$reroot_store")
  reroot_origin_head_count=$(printf '%s\n' "$reroot_origin_heads" |
    grep -c . || true)
  [ "$reroot_origin_head_count" -eq 1 ] || {
    printf 'roundhouse: origin main is absent or conflicted; refusing to re-root\n' >&2
    exit 65
  }
  reroot_origin_head=$(printf '%s\n' "$reroot_origin_heads" | head -1)
  [ -n "$(jj -R "$reroot_store" log \
    -r "$reroot_origin_head & ::$reroot_head" --no-graph \
    -T commit_id 2>/dev/null)" ] || {
    printf 'roundhouse: origin main %s is not covered by checkpoint %s; fetch and checkpoint again before re-rooting\n' \
      "$reroot_origin_head" "$reroot_head" >&2
    exit 65
  }
  # The archive must contain every resolvable reviewed commit on this host. A
  # sibling reviewed line cannot be proved by an archive that ends at this
  # checkpoint, so refuse before consuming authority or mutating refs.
  reroot_reviewed_ref=$(fleet_trust_reviewed_ref)
  if [ -n "$reroot_reviewed_ref" ] &&
    jj -R "$reroot_store" log -r "$reroot_reviewed_ref" --no-graph \
      -T 'commit_id' >/dev/null 2>&1 &&
    [ -z "$(jj -R "$reroot_store" log \
      -r "$reroot_reviewed_ref & ::$reroot_head" --no-graph \
      -T commit_id 2>/dev/null)" ]; then
    printf 'roundhouse: reviewed-ref %s is not in the checkpoint archive; refusing to re-root\n' \
      "$reroot_reviewed_ref" >&2
    exit 65
  fi
  # The archive verifier proves the reviewed-ref -> checkpoint chain. Do not
  # hide a newer reviewed main commit behind an older root; checkpoint that
  # line again. A sibling-diverged main is deliberately allowed below. A
  # conflicted bookmark has multiple possible lines, so it is not a safe
  # reroot input at all; never inspect only one of those heads.
  reroot_main_heads=$(fleet_vcs_heads_local "$reroot_store")
  reroot_main_head_count=$(printf '%s\n' "$reroot_main_heads" |
    grep -c . || true)
  [ "$reroot_main_head_count" -le 1 ] || {
    printf 'roundhouse: local main is conflicted; resolve it before re-rooting\n' >&2
    exit 65
  }
  reroot_main_head=$(printf '%s\n' "$reroot_main_heads" | head -1)
  if [ -n "$reroot_main_head" ] &&
    [ -n "$(jj -R "$reroot_store" log \
      -r "$reroot_head:: & ::$reroot_main_head ~ $reroot_head" \
      --no-graph -T commit_id 2>/dev/null)" ]; then
    printf 'roundhouse: local main advanced beyond checkpoint %s; run fleet-checkpoint again before re-rooting\n' \
      "$reroot_head" >&2
    exit 65
  fi
  [ -z "$reroot_receipt" ] ||
    fleet_trust_authority_receipt_verify_and_consume "$reroot_receipt" \
      fleet-reroot "$reroot_head" || exit $?
  reroot_ref=$(fleet_trust_archive_ref "$(date -u +%Y%m%d)")
  git -C "$reroot_store" update-ref "$reroot_ref" "$reroot_head" || exit 65
  # Publish the archive and assert that the fetched origin main is still the
  # value this preflight covered. The no-op main refspec is intentional: with
  # --atomic, a concurrent main advance rejects the whole transaction and the
  # archive cannot strand a host behind an unseen reviewed commit.
  git -C "$reroot_store" push --atomic \
    --force-with-lease="refs/heads/main:$reroot_origin_head" origin \
    "$reroot_ref:$reroot_ref" \
    "$reroot_origin_head:refs/heads/main" >/dev/null 2>&1 || {
    printf 'roundhouse: the archive ref did not publish; REFUSING to re-root — without it every offline host reads this as a rollback attack and holds\n' >&2
    git -C "$reroot_store" update-ref -d "$reroot_ref" 2>/dev/null || :
    exit 65
  }
  printf 'roundhouse: archived history at %s; new clones start from %s\n' \
    "$reroot_ref" "$reroot_head"
  printf 'roundhouse: store_id for new hosts is now %s (the checkpoint id, §7.11.1)\n' \
    "$reroot_head"
)
