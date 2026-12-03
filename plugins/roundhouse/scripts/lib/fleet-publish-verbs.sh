# roundhouse — the supervised verbs that PUBLISH: fleet-compact-alerts and
# fleet-disown.
#
# Every other supervised verb writes into the working copy and stops (the
# block above fleet_review_command in lib/fleet-run.sh says why). These two
# exist only to change replicated records, so each takes the run lock, refuses
# a diverged main or a working copy carrying anything but this host's own
# records (fleet_run_verb_begin), and commits through the same publish path the
# run uses.
#
# fleet-prune-seeded is the one verb here that leaves its write for the next run to publish.
#
# Sourced by scripts/roundhouse; carries definitions only.
# shellcheck shell=bash

fleet_run_wc_foreign_paths() {
  # fleet_run_wc_foreign_paths STORE HOST — the paths @ changes that are NOT
  # HOST's own records (journal/<h>/, alerts/<h>/, findings/<h>/,
  # applied/<h>.yaml, upstreams/<id>/<h>.yaml), one per line; silence when @
  # is clean or carries only those. Exit 65 when @ cannot be read. Which paths
  # are a host's own is fleet_vcs_path_owner's table, through its one-pass
  # form fleet_vcs_host_record_filter.
  fleet_run_wc_names=$(cd "$1" && jj diff -r @ --name-only 2>/dev/null) || return 65
  printf '%s\n' "$fleet_run_wc_names" | fleet_vcs_host_record_filter "$2"
}

fleet_run_verb_begin() {
  # fleet_run_verb_begin STORE HOST VERB — the preamble of a supervised verb
  # that PUBLISHES rather than leaving its write for the next run: the store
  # is this fleet's, main is one head, the run lock is this verb's, and @
  # carries nothing but this host's own records — so the commit it publishes
  # says what the verb did and nothing an operator was still editing. Sets
  # `fleet_run_verb_nonce` for the caller's release trap.
  fleet_vcs_store_ready "$1" || return $?
  [ "$(fleet_vcs_heads_local "$1" | grep -c .)" -eq 1 ] || {
    printf 'roundhouse: main is diverged; reconcile before %s (§8.2)\n' "$3" >&2
    return 65
  }
  fleet_run_verb_rc=0
  fleet_run_lock_take "$1" "$2" "$(fleet_lock_path)" || fleet_run_verb_rc=$?
  case $fleet_run_verb_rc in
    0) ;;
    10)
      printf 'roundhouse: a run holds %s; %s waits for it — retry when it finishes\n' \
        "$(fleet_lock_path)" "$3" >&2
      return 75
      ;;
    *) return "$fleet_run_verb_rc" ;;
  esac
  fleet_run_verb_nonce=$fleet_lock_nonce_held
  fleet_run_verb_foreign=$(fleet_run_wc_foreign_paths "$1" "$2") || {
    fleet_lock_release "$(fleet_lock_path)" "$fleet_run_verb_nonce" || :
    printf 'roundhouse: could not read the working copy; %s refused\n' "$3" >&2
    return 65
  }
  [ -z "$fleet_run_verb_foreign" ] || {
    fleet_lock_release "$(fleet_lock_path)" "$fleet_run_verb_nonce" || :
    printf 'roundhouse: the working copy carries unpublished edits (%s); run `roundhouse fleet-run` first so this commit carries only %s\n' \
      "$(printf '%s\n' "$fleet_run_verb_foreign" | head -3 | tr '\n' ' ' | sed 's/ $//')" \
      "$3" >&2
    return 65
  }
}

fleet_age_evidence_command() (
  # `roundhouse fleet-age-evidence [--dry-run]` — the full pass's evidence
  # aging (fleet_records_age), run by hand. `--dry-run` prints what it
  # would trim and changes nothing: the first real pass after the journal
  # aging fix trims every record past retention that nothing still reads, so
  # an operator can see the counts before the scheduled pass does it. The
  # real form publishes like the other verbs here.
  fleet_run_env
  require_jq
  require_yq
  age_verb_dry=false
  case ${1:-} in
    '') ;;
    --dry-run) age_verb_dry=true ;;
    *)
      printf 'roundhouse: unknown fleet-age-evidence option: %s\n' "$1" >&2
      exit 64
      ;;
  esac
  age_verb_store=$(fleet_store_path)
  age_verb_host=$(fleet_host_name)
  age_verb_days=$(fleet_records_retention_days "$(fleet_fold "$age_verb_store" "$age_verb_host")")
  if [ "$age_verb_dry" = true ]; then
    fleet_vcs_store_ready "$age_verb_store" || exit $?
    printf 'roundhouse: retention %s days\n' "$age_verb_days"
    fleet_records_age "$age_verb_store" "$age_verb_host" "$age_verb_days" \
      --dry-run || exit 65
    exit 0
  fi
  fleet_run_verb_begin "$age_verb_store" "$age_verb_host" fleet-age-evidence ||
    exit $?
  age_verb_lock=$(fleet_lock_path)
  # A signal ends the verb (fleet_lock_signals_exit): one stopped past the
  # pass ceiling must not carry on without its lock.
  trap 'fleet_lock_release "$age_verb_lock" "$fleet_run_verb_nonce" || :' EXIT
  fleet_lock_signals_exit
  fleet_records_age "$age_verb_store" "$age_verb_host" "$age_verb_days" ||
    exit 65
  if [ "$(jj -R "$age_verb_store" log -r @ --no-graph -T 'if(empty,"y","n")')" = y ]; then
    printf 'roundhouse: nothing to publish\n'
    exit 0
  fi
  fleet_run_publish "$age_verb_store" "$age_verb_host" interactive/human \
    "age evidence past ${age_verb_days} days on $age_verb_host (§7.11.3)" - \
    "age evidence on $age_verb_host" || exit $?
  printf 'roundhouse: published the evidence aging\n'
)

fleet_compact_journal_command() (
  # `roundhouse fleet-compact-journal [--apply]` — drop repeats of unchanged
  # held, applied and satisfied outcomes (fleet_journal_compact). DRY RUN BY
  # DEFAULT: with no option it prints what it would drop and the bytes it
  # would save, and changes nothing. `--apply` rewrites THIS host's day files
  # and publishes like the other verbs here. Never scheduled.
  fleet_run_env
  require_jq
  require_yq
  compact_verb_apply=false
  case ${1:-} in
    '') ;;
    --apply) compact_verb_apply=true ;;
    *)
      printf 'roundhouse: unknown fleet-compact-journal option: %s\n' "$1" >&2
      exit 64
      ;;
  esac
  compact_verb_store=$(fleet_store_path)
  compact_verb_host=$(fleet_host_name)
  if [ "$compact_verb_apply" != true ]; then
    fleet_vcs_store_ready "$compact_verb_store" || exit $?
    fleet_journal_compact "$compact_verb_store" "$compact_verb_host" || exit 65
    exit 0
  fi
  fleet_run_verb_begin "$compact_verb_store" "$compact_verb_host" fleet-compact-journal ||
    exit $?
  compact_verb_lock=$(fleet_lock_path)
  # A signal ends the verb (fleet_lock_signals_exit), as it does for the other
  # lock-owning verbs.
  trap 'fleet_lock_release "$compact_verb_lock" "$fleet_run_verb_nonce" || :' EXIT
  fleet_lock_signals_exit
  fleet_journal_compact "$compact_verb_store" "$compact_verb_host" --apply || exit 65
  if [ "$(jj -R "$compact_verb_store" log -r @ --no-graph -T 'if(empty,"y","n")')" = y ]; then
    printf 'roundhouse: nothing to publish\n'
    exit 0
  fi
  fleet_run_publish "$compact_verb_store" "$compact_verb_host" interactive/human \
    "compact repeated outcomes in the journal on $compact_verb_host" - \
    "compact journal on $compact_verb_host" || exit $?
  printf 'roundhouse: published the journal compaction\n'
)

fleet_compact_alerts_command() (
  # `roundhouse fleet-compact-alerts` — §6.4's one-time collapse of THIS host's
  # stamped alert files (alerts/<this host>/ only) to one keyed file per
  # (kind, item), keeping the latest record each key wrote. It PUBLISHES, through
  # the same fleet_run_publish/fleet_vcs_publish path the run uses (first-push
  # gate, redaction sweep, conflict guards), because the point is to take the
  # deletions off every peer's tree, and it holds the run lock while it works.
  # Idempotent: a second invocation finds one file per key and publishes
  # nothing.
  fleet_run_env
  require_jq
  require_yq
  compact_store=$(fleet_store_path)
  compact_host=$(fleet_host_name)
  fleet_run_verb_begin "$compact_store" "$compact_host" fleet-compact-alerts ||
    exit $?
  compact_lock=$(fleet_lock_path)
  compact_tmp=$(mktemp -d "${TMPDIR:-/tmp}/roundhouse-compact-alerts.XXXXXX")
  trap 'fleet_lock_release "$compact_lock" "$fleet_run_verb_nonce" || :; rm -rf "$compact_tmp"' EXIT
  fleet_lock_signals_exit
  compact_counts=$(fleet_alerts_compact "$compact_store" "$compact_host" \
    "$compact_tmp") || {
    printf 'roundhouse: alert compaction failed; nothing published\n' >&2
    exit 65
  }
  # shellcheck disable=SC2086 # three counts, one per word
  set -- $compact_counts
  printf 'roundhouse: alerts/%s: %s keyed file(s) written, %s file(s) removed, %s left in place (unreadable or not alert-shaped)\n' \
    "$compact_host" "${1:-0}" "${2:-0}" "${3:-0}"
  if [ "$(jj -R "$compact_store" log -r @ --no-graph -T 'if(empty,"y","n")')" = y ]; then
    printf 'roundhouse: nothing to publish\n'
    exit 0
  fi
  fleet_run_publish "$compact_store" "$compact_host" interactive/human \
    "compact alerts/$compact_host to one file per alert (§6.4)" - \
    "compact alerts on $compact_host" || exit $?
  printf 'roundhouse: published the compaction\n'
)

fleet_disown_shared_fold() (
  # `fleet_disown_shared_fold LAYERDIR HOST` — HOST's fold WITHOUT its own
  # host tier: what the fleet, its platform and its groups want for it. An
  # item this host owns that is absent here exists only because the host's
  # own layer (often a machine snapshot) asked for it — the set `fleet-disown
  # --host-only` selects. The host file is still READ, because its facts pick
  # the os/ and groups/ tiers.
  # FAILS when the host's layer list cannot be resolved (a malformed host
  # file): an empty fold here would make every owned item look host-only.
  shared_layers=$(fleet_layer_files "$1" "$2") || exit 65
  shared_layers=$(printf '%s\n' "$shared_layers" |
    awk -v flat="$1/hosts/$2.yaml" -v dir="$1/hosts/$2/" \
      '$0 != flat && index($0, dir) != 1')
  [ -n "$shared_layers" ] || exit 65
  IFS='
'
  set -f
  # shellcheck disable=SC2086 # deliberate word splitting over the file list
  fleet_fold_files $shared_layers
)

fleet_disown_host_only() {
  # fleet_disown_host_only STORE HOST -> the items in applied/<HOST>.yaml that
  # nothing but HOST's own layer asks for: applied, and absent from the item
  # universe of the fold without the host tier (definitions items included,
  # since they come from no host layer at all). One per line, sorted.
  # Each input is resolved FIRST, so a failure aborts the selection instead
  # of being masked inside a process substitution.
  host_only_fold=$(fleet_disown_shared_fold "$1" "$2") || {
    printf 'roundhouse: fleet-disown --host-only cannot resolve the layers for %s; nothing selected\n' "$2" >&2
    return 65
  }
  host_only_owned=$(fleet_record_read "$(fleet_applied_path "$1" "$2")" '{}' |
    jq -r '(.items // {}) | keys[]' | LC_ALL=C sort -u) || return 65
  host_only_wanted=$(fleet_run_item_digests "$host_only_fold" "$1" |
    awk '{ print $1 }' | LC_ALL=C sort -u) || return 65
  LC_ALL=C comm -23 <(printf '%s\n' "$host_only_owned" | sed '/^$/d') \
    <(printf '%s\n' "$host_only_wanted" | sed '/^$/d')
}

fleet_disown_command() (
  # `roundhouse fleet-disown [--dry-run] [--host-only] [ITEM...]` — §8.2 P0's
  # one-shot release of ownership. Each item leaves applied/<this host>.yaml
  # through fleet_applied_forget and is journaled `disowned`: it is NOT
  # uninstalled, NOT counted against the removal cap (nothing is removed), and
  # NOT journaled `reverted` (nothing was withdrawn). It becomes unmanaged —
  # neither removed nor spread — which is what retiring a host-layer machine
  # snapshot needs: without this, deleting the snapshot reads as one removal
  # per item it carried, and the cap holds the lot.
  #
  # `--host-only` selects every owned item that only this host's own layer
  # asks for (fleet_disown_host_only). `--dry-run` prints the selection and
  # changes nothing. A real disown takes the run lock and publishes, like
  # fleet-compact-alerts.
  disown_dry=false
  disown_host_only=false
  disown_named=
  while [ $# -gt 0 ]; do
    case $1 in
      --dry-run) disown_dry=true ;;
      --host-only) disown_host_only=true ;;
      -*)
        printf 'roundhouse: unknown fleet-disown option: %s\n' "$1" >&2
        exit 64
        ;;
      *)
        fleet_item_split "$1" >/dev/null || {
          printf 'roundhouse: %s is not an item id (<category>.<name>)\n' "$1" >&2
          exit 64
        }
        disown_named="$disown_named$1
"
        ;;
    esac
    shift
  done
  [ "$disown_host_only" = true ] || [ -n "$disown_named" ] || {
    printf 'roundhouse: fleet-disown needs --host-only or at least one item\n' >&2
    exit 64
  }
  # Usage is settled BEFORE any runtime dependency is probed, so a malformed
  # invocation is a usage error (64) on every host, with or without yq.
  fleet_run_env
  require_jq
  require_yq
  disown_store=$(fleet_store_path)
  disown_host=$(fleet_host_name)
  if [ "$disown_dry" = true ]; then
    fleet_vcs_store_ready "$disown_store" || exit $?
  else
    fleet_run_verb_begin "$disown_store" "$disown_host" fleet-disown || exit $?
    disown_lock=$(fleet_lock_path)
    trap 'fleet_lock_release "$disown_lock" "$fleet_run_verb_nonce" || :' EXIT
    fleet_lock_signals_exit
  fi
  disown_selection=$(
    printf '%s' "$disown_named"
    [ "$disown_host_only" != true ] ||
      fleet_disown_host_only "$disown_store" "$disown_host"
  ) || exit 65
  disown_selection=$(printf '%s\n' "$disown_selection" | grep . | LC_ALL=C sort -u || true)
  # A named item this host does not own has nothing to disown, and silently
  # skipping it would let a typo read as done.
  disown_unowned=
  while IFS= read -r disown_item; do
    [ -n "$disown_item" ] || continue
    [ -n "$(fleet_applied_digest "$disown_store" "$disown_host" "$disown_item")" ] ||
      disown_unowned="$disown_unowned $disown_item"
  done <<EOF
$disown_selection
EOF
  [ -z "$disown_unowned" ] || {
    printf 'roundhouse: not in applied/%s.yaml, so not owned here:%s\n' \
      "$disown_host" "$disown_unowned" >&2
    exit 65
  }
  disown_count=$(printf '%s\n' "$disown_selection" | grep -c . || true)
  if [ "$disown_dry" = true ]; then
    printf 'roundhouse: would disown %s item(s) from applied/%s.yaml (no longer managed; left installed unless tombstoned):\n' \
      "$disown_count" "$disown_host"
  else
    printf 'roundhouse: disowning %s item(s) from applied/%s.yaml (no longer managed; left installed unless tombstoned):\n' \
      "$disown_count" "$disown_host"
  fi
  disown_fold=$(fleet_fold "$disown_store" "$disown_host")
  disown_universe=$(fleet_run_item_digests "$disown_fold" "$disown_store" |
    awk '{ print $1 }')
  # A tombstoned item is not left installed for long: disowning forgets the
  # record, and the tombstone still uninstalls what it finds.
  disown_tombstoned=$(fleet_run_tombstone_items \
    "$(fleet_run_desired "$disown_store" "$disown_host")")
  while IFS= read -r disown_item; do
    [ -n "$disown_item" ] || continue
    disown_note=
    if printf '%s\n' "$disown_tombstoned" | grep -Fqx -- "$disown_item"; then
      disown_note='  (tombstoned: it will be uninstalled by its tombstone)'
    elif printf '%s\n' "$disown_universe" | grep -Fqx -- "$disown_item"; then
      disown_note='  (still in the layers: the next run adopts it again)'
    fi
    printf '  disown %s %s%s\n' "$disown_item" \
      "$(fleet_applied_digest "$disown_store" "$disown_host" "$disown_item")" "$disown_note"
  done <<EOF
$disown_selection
EOF
  [ "$disown_dry" != true ] || exit 0
  [ "$disown_count" -gt 0 ] || {
    printf 'roundhouse: nothing to disown\n'
    exit 0
  }
  disown_now=$(fleet_now)
  while IFS= read -r disown_item; do
    [ -n "$disown_item" ] || continue
    disown_digest=$(fleet_applied_digest "$disown_store" "$disown_host" "$disown_item")
    fleet_applied_forget "$disown_store" "$disown_host" "$disown_item" || {
      printf 'roundhouse: could not update applied/%s.yaml for %s; nothing published\n' \
        "$disown_host" "$disown_item" >&2
      exit 65
    }
    fleet_journal_append "$disown_store" "$disown_host" \
      "$(jq -cn --arg item "$disown_item" --arg d "$disown_digest" --arg at "$disown_now" \
        '{item:$item,digest:$d,outcome:"disowned",at:$at}')" || :
  done <<EOF
$disown_selection
EOF
  fleet_run_publish "$disown_store" "$disown_host" interactive/human \
    "disown $disown_count item(s) on $disown_host (§8.2 P0)" \
    "$(printf '%s\n' "$disown_selection" | tr '\n' ' ')" \
    "disown on $disown_host" || exit $?
  printf 'roundhouse: published the disown\n'
)

fleet_prune_seeded_write() {
  # Verify each record before advancing to the next prune write.
  if [ ! -L "$1" ] && [ ! -L "${1%/*}" ] && { [ ! -e "$1" ] || [ -f "$1" ]; } &&
    fleet_record_write "$1" "$2" &&
    { printf '%s\n' "$2"; fleet_record_read "$1"; } | jq -se 'length == 2 and .[0] == .[1]' >/dev/null; then
    return 0
  fi
  printf 'roundhouse: could not write seeded prune records to %s\n' "$1" >&2
  return 65
}

fleet_prune_seeded_command() (
  prune_apply=false prune_list=false prune_tmp= prune_nonce=
  for prune_arg; do
    case $prune_arg in
      --apply) prune_apply=true ;;
      --list) prune_list=true ;;
      *) printf 'roundhouse: unknown fleet-prune-seeded option: %s\n' "$prune_arg" >&2; exit 64 ;;
    esac
  done
  fleet_run_env
  require_jq
  require_yq
  prune_store=$(fleet_store_path)
  prune_host=$(fleet_host_name)
  fleet_host_name_ok "$prune_host" || exit 65
  prune_machine=$(jq -c --arg host "$prune_host" '.machines[$host] // {}' "$(config_path)") || exit 65
  if printf '%s\n' "$prune_machine" | jq -e '.seed_scope == "all"' >/dev/null; then
    printf 'roundhouse: fleet-prune-seeded refuses seed_scope all; re-seeding would restore the dependencies\n' >&2
    exit 64
  fi
  fleet_vcs_store_ready "$prune_store" || exit $?
  trap '[ -z "$prune_tmp" ] || rm -rf "$prune_tmp"
        [ -z "$prune_nonce" ] || fleet_lock_release "$prune_lock" "$prune_nonce" || :' EXIT
  fleet_lock_signals_exit
  if [ "$prune_apply" = true ]; then
    prune_lock=$(fleet_lock_path)
    prune_lock_rc=0
    fleet_lock_take "$prune_lock" "$(fleet_run_stale_after "$prune_store" "$prune_host")" ||
      prune_lock_rc=$?
    case $prune_lock_rc in
      0|11) prune_nonce=$fleet_lock_nonce_held ;;
      10) printf 'roundhouse: a run holds %s; retry fleet-prune-seeded when it finishes\n' "$prune_lock" >&2; exit 75 ;;
      *) exit "$prune_lock_rc" ;;
    esac
    prune_heads=$(fleet_vcs_heads_local "$prune_store") || exit 65
    [ "$(printf '%s\n' "$prune_heads" | grep -c .)" -eq 1 ] || {
      printf 'roundhouse: fleet-prune-seeded requires a single main head\n' >&2
      exit 65
    }
  fi

  prune_host_file="$prune_store/hosts/$prune_host.yaml"
  prune_host_doc=$(fleet_record_read "$prune_host_file" '{}') || exit 65
  prune_tmp=$(mktemp -d "${TMPDIR:-/tmp}/roundhouse-prune-seeded.XXXXXX") || exit 65
  prune_snapshot="$prune_tmp/snapshot.jsonl"
  if fleet_test_hook "${ROUNDHOUSE_SEED_SNAPSHOT:-}"; then
    cp "$ROUNDHOUSE_SEED_SNAPSHOT" "$prune_snapshot" || exit 65
  else
    printf '%s\n' "$prune_machine" | jq -e '.transport == "local"' >/dev/null || {
      printf 'roundhouse: fleet-prune-seeded requires a local collector for this host\n' >&2
      exit 65
    }
    prune_collect_rc=0
    (collect_command --target "$prune_host" --section packages --output "$prune_snapshot" >/dev/null) ||
      prune_collect_rc=$?
    [ "$prune_collect_rc" -eq 0 ] || [ "$prune_collect_rc" -eq 2 ] || exit 65
  fi
  [ -f "$prune_snapshot" ] || exit 65

  prune_classified=$(jq -cse --slurpfile records "$prune_snapshot" "
      def present_packages: $fleet_seed_package_records;
    "'
      if length == 1 and (.[0] | type == "object" and
        (.packages == null or (.packages | type == "object"))) then .[0]
      else error("expected one host mapping with a packages map") end |
      (reduce ($records | present_packages) as $r ({};
        .[$r.data.name] |= (
          if . == "manual" or $r.data.manual == true then "manual"
          elif . == "unknown" or $r.data.manual != false then "unknown"
          else "candidate" end))) as $live |
      (.packages // {}) | to_entries |
      reduce .[] as $entry ({};
        (if $entry.value == "enabled" then $live[$entry.key] // "unknown"
         else "other" end) as $class | .[$class] += [$entry.key])
    ' <<<"$prune_host_doc") || exit 65
  prune_candidates=$(jq -c '.candidate // []' <<<"$prune_classified")
  prune_count=$(jq 'length' <<<"$prune_candidates")
  prune_shared_count=0 prune_forget='[]'
  if [ "$prune_count" -gt 0 ]; then
    prune_edit=$(jq -ce --argjson names "$prune_candidates" \
      'delpaths($names | map(["packages", .]))' <<<"$prune_host_doc") || exit 65
    prune_layers=$(fleet_layer_files "$prune_store" "$prune_host") || exit 65
    prune_after_layers=() prune_shared_layers=()
    while IFS= read -r prune_layer; do
      case $prune_layer in
        "$prune_host_file") prune_after_layers+=(-) ;;
        "$prune_store/hosts/$prune_host/"*) prune_after_layers+=("$prune_layer") ;;
        *) prune_after_layers+=("$prune_layer"); prune_shared_layers+=("$prune_layer") ;;
      esac
    done <<<"$prune_layers"
    prune_after_fold=$(fleet_fold_files "${prune_after_layers[@]}" <<<"$prune_edit") || exit 65
    prune_shared_fold=$(fleet_fold_files ${prune_shared_layers[@]+"${prune_shared_layers[@]}"}) || exit 65
    prune_after=$(fleet_fold_item_values "$prune_after_fold") || exit 65
    prune_shared=$(fleet_fold_item_values "$prune_shared_fold") || exit 65
    prune_applied=$(fleet_applied_path "$prune_store" "$prune_host")
    prune_applied_doc=$(fleet_record_read "$prune_applied" '{}') || exit 65
    prune_selection=$(jq -cse --argjson names "$prune_candidates" --arg after "$prune_after" \
      --arg shared "$prune_shared" '
      def items: split("\n") | map(split("\t")[0]);
      if length == 1 and (.[0] | type == "object" and
        (.items == null or (.items | type == "object"))) then .[0]
      else error("expected one applied mapping with an items map") end |
      (.items // {}) as $owned |
      ($after | items) as $wanted |
      ($shared | items) as $shared_wanted |
      ($names | map("packages." + .)) as $candidates |
      {shared: [$candidates[] | select(. as $id |
          ($shared_wanted | index($id)) and ($wanted | index($id)))] | length,
       forget: [($candidates - $wanted)[] | select(. as $id | $owned | has($id))]}
      ' <<<"$prune_applied_doc") || exit 65
    prune_shared_count=$(jq '.shared' <<<"$prune_selection")
    prune_forget=$(jq -c '.forget' <<<"$prune_selection")
  fi
  prune_forget_count=$(jq 'length' <<<"$prune_forget")
  jq -r --argjson shared "$prune_shared_count" --argjson forget "$prune_forget_count" '
    "roundhouse: host entries: \([.[][]] | length)\n" +
    "  candidates: \((.candidate // []) | length)\n" +
    "  kept as manual: \((.manual // []) | length)\n" +
    "  kept as unknown: \((.unknown // []) | length)\n" +
    "  kept as not-the-seeded-form: \((.other // []) | length)\n" +
    "  wanted by shared layers: \($shared)\n" +
    "  applied records to forget: \($forget)"
    ' <<<"$prune_classified"
  [ "$prune_list" = false ] || jq -r 'sort[] | "  prune packages." + .' <<<"$prune_candidates"
  if [ "$prune_count" -eq 0 ]; then
    printf 'roundhouse: nothing to prune\n'
    exit 0
  fi
  [ "$prune_apply" = true ] || exit 0

  # Journal first so a failure forgetting ownership can still be retried.
  # Edit the host last so an interrupted prune cannot schedule removals.
  if [ "$prune_forget_count" -gt 0 ]; then
    prune_now=$(fleet_now) || exit 65
    prune_journal=$(fleet_journal_path "$prune_store" "$prune_host" "$prune_now")
    [ ! -L "$prune_store/journal" ] || exit 65
    prune_journal_doc=$(fleet_record_read "$prune_journal" '[]') || exit 65
    prune_journal_edit=$(jq -cse --arg at "$prune_now" --argjson names "$prune_forget" \
      --slurpfile applied <(printf '%s\n' "$prune_applied_doc") '
      def disowned($id):
        {item:$id, digest:$applied[0].items[$id].digest, outcome:"disowned", at:$at} |
        if (.digest | type) == "string" then . else error("missing applied digest") end;
      if length == 1 and (.[0] | type == "array") then .[0]
      else error("expected one journal array") end |
      reduce $names[] as $id (.;
        disowned($id) as $row | ([.[] | select(.item == $id)] | last) as $last |
        if $last.outcome == "disowned" and $last.digest == $row.digest
        then . else . + [$row] end)
      ' <<<"$prune_journal_doc") || exit 65
    prune_applied_edit=$(jq -ce --argjson names "$prune_forget" \
      'delpaths($names | map(["items", .]))' <<<"$prune_applied_doc") || exit 65
    # Forget queued-outcome history first, as a direct journal append does.
    prune_items=$(jq -r '.[]' <<<"$prune_forget") || exit 65
    while IFS= read -r prune_item; do
      fleet_journal_state_forget "$prune_store" "$prune_item" || exit 65
    done <<<"$prune_items"
    fleet_prune_seeded_write "$prune_journal" "$prune_journal_edit" || exit $?
    fleet_prune_seeded_write "$prune_applied" "$prune_applied_edit" || exit $?
  fi
  fleet_prune_seeded_write "$prune_host_file" "$prune_edit" || exit $?
  printf 'roundhouse: removed %s host entries, forgot %s applied records (working copy only — the next run publishes them)\n' \
    "$prune_count" "$prune_forget_count"
)
