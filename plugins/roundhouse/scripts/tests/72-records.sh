# roundhouse self-check — §5 and §10 record shapes: journal, ownership,
# alerts, proposals, lineage, upstreams, the canary gate and the removal caps.
#
# Every shape here is evidence, never authorization. The fixtures are pure
# file state, so the arithmetic that decides whether a machine uninstalls
# something is exercised without a repository anywhere near it.
#
# Sourced by scripts/test-roundhouse in a fixed order; not a
# standalone test file. See that driver for why.
# shellcheck shell=bash

if [ -n "$fleet_fixture_yq" ]; then
  printf 'records: §5 shapes, §10 ownership, canary, caps\n'
  (
    set -eu
    PATH=$fleet_fixture_path
    export PATH
    # shellcheck source=/dev/null
    ROUNDHOUSE_LIB_ONLY=1 . "$cli"

    rec_store="$tmp/records/store"
    mkdir -p "$rec_store"

    # --- §5 journal/<host>/<date>.yaml ---
    rec_entry() { jq -cn --args '$ARGS.positional | {
      item: .[0], digest: .[1], outcome: .[2], at: .[3]}' "$@"; }

    fleet_journal_append "$rec_store" vireo \
      "$(jq -cn '{item: "plugins.railyard", digest: "4f1c9a02e8",
        outcome: "applied", change: "qpvuntsmwlqt", commit: "8a3f19c4bb21",
        at: "2026-08-07T09:14:02Z"}')" ||
      fail "a well-formed journal entry was refused"
    fleet_journal_append "$rec_store" vireo \
      "$(rec_entry skills.legal b71e held 2026-08-07T09:14:05Z)" ||
      fail "a held journal entry was refused"
    rec_journal="$rec_store/journal/vireo/2026-08-07.yaml"
    [ -f "$rec_journal" ] ||
      fail "the journal file was not named for the record's own date"
    [ "$(fleet_journal_entries "$rec_store" vireo | grep -c .)" -eq 2 ] ||
      fail "the journal did not append"

    # --- THE ONE-BYTE TRUNCATION, which was signed and pushed to every peer ---
    # Every caller composes its argument as `fleet_record_read … | jq …` inside
    # a command substitution, and this program sets no `pipefail`. When yq
    # fails on an unparsable or conflict-markered file, jq reads empty stdin,
    # prints nothing and exits 0 — and `printf '' | yq -P -p=json` SUCCEEDS
    # too, so the writer's own error branch never fired and safe_output
    # atomically installed a one-byte file over the record. Measured: a
    # 122-byte journal became 1 byte, rc 0.
    #
    # `ui.conflict-marker-style = snapshot` is pinned and `journal/` sits
    # outside fleet_run_layer_path, so nothing else validates these files —
    # and the conflicted path is exactly where the run writes `held` records.
    rec_conflicted="$rec_store/journal/wren/2026-08-07.yaml"
    mkdir -p "$(dirname "$rec_conflicted")"
    cat >"$rec_conflicted" <<'YAML'
<<<<<<< Conflict 1 of 1
- item: plugins.ponytail
  digest: aaaa
=======
- item: plugins.ponytail
  digest: bbbb
>>>>>>> side #2
YAML
    rec_size=$(wc -c <"$rec_conflicted" | tr -d ' ')
    rec_rc=0
    fleet_journal_append "$rec_store" wren \
      "$(rec_entry plugins.ponytail cccc applied 2026-08-07T10:00:00Z)" \
      2>/dev/null || rec_rc=$?
    [ "$rec_rc" -ne 0 ] ||
      fail "appending to an unparsable journal reported success"
    [ "$(wc -c <"$rec_conflicted" | tr -d ' ')" -eq "$rec_size" ] ||
      fail "an unparsable journal was TRUNCATED by the writer rather than refused"

    # …and READING that conflicted day-file is signalled, not silently skipped.
    # §10.1 canary condition 2 ("nothing withdrew it") is a claim about the WHOLE
    # journal, and a `held`/`reverted` record lands in exactly the conflicted
    # file; skipping it read clean off the files that parse. A parseable applied
    # record for the same host would otherwise satisfy the gate on its own.
    printf '%s\n' '- {item: plugins.ponytail, digest: cccc, outcome: applied, at: 2020-01-01T00:00:00Z}' \
      >"$rec_store/journal/wren/2020-01-01.yaml"
    rec_rc=0
    fleet_journal_entries "$rec_store" wren >/dev/null 2>&1 || rec_rc=$?
    [ "$rec_rc" -ne 0 ] ||
      fail "the journal reader silently skipped an unparsable day-file"
    # the canary gate over wren FAILS CLOSED: partial evidence cannot promote.
    ! fleet_canary_gate "$rec_store" plugins.ponytail cccc 0 \
      2026-08-07T10:00:00Z wren 2>/dev/null ||
      fail "the canary gate promoted on a host with an unreadable day-file"

    # Losing applied/<h>.yaml makes the host disown everything roundhouse
    # installed — §5 calls that record "the ONLY thing that makes a removal
    # legal" — so the same guard is asserted on the ownership record.
    rec_applied=$(fleet_applied_path "$rec_store" corvid)
    mkdir -p "$(dirname "$rec_applied")"
    printf 'items: {a: {digest: x}}\n:::not yaml\n' >"$rec_applied"
    rec_size=$(wc -c <"$rec_applied" | tr -d ' ')
    rec_rc=0
    fleet_applied_record "$rec_store" corvid plugins.b bbbb 2026-08-07T10:00:00Z \
      2>/dev/null || rec_rc=$?
    [ "$rec_rc" -ne 0 ] ||
      fail "recording into an unparsable applied/<h>.yaml reported success"
    [ "$(wc -c <"$rec_applied" | tr -d ' ')" -eq "$rec_size" ] ||
      fail "an unparsable applied/<h>.yaml was truncated rather than refused"
    rm -f "$rec_applied" "$rec_conflicted"

    # The writer refuses an EMPTY value outright, which is the shape every one
    # of the above collapses to.
    rec_rc=0
    fleet_record_write "$rec_store/empty-probe.yaml" '' 2>/dev/null || rec_rc=$?
    [ "$rec_rc" -ne 0 ] ||
      fail "the record writer accepted an empty document"
    [ ! -f "$rec_store/empty-probe.yaml" ] ||
      fail "the record writer created a file for an empty document"
    # It is a human-first YAML document, not a JSON blob in a .yaml file.
    grep -Fq -- '- item: plugins.railyard' "$rec_journal" ||
      fail "the journal was not written as a YAML sequence"

    # `alive` is a run-level heartbeat with NO item, written once per
    # completed run. §10.1's liveness term needs it.
    fleet_journal_append "$rec_store" vireo \
      "$(jq -cn '{outcome: "alive", at: "2026-08-07T09:20:00Z"}')" ||
      fail "an alive heartbeat was refused"
    ! fleet_journal_append "$rec_store" vireo \
      "$(jq -cn '{outcome: "alive", item: "plugins.railyard", at: "2026-08-07T09:21:00Z"}')" \
      2>/dev/null || fail "an alive heartbeat carrying an item was accepted"

    # `outcome: unreachable` with `source: none` is §6/convergence.md's
    # dark-run record: the remote could not be reached, the host converged from
    # last known and fetched nothing. Run-level like the heartbeat — no item.
    fleet_journal_append "$rec_store" vireo \
      "$(jq -cn '{outcome: "unreachable", source: "none", at: "2026-08-07T09:22:00Z"}')" ||
      fail "a source: none dark-run record was refused"
    ! fleet_journal_append "$rec_store" vireo \
      "$(jq -cn '{outcome: "unreachable", at: "2026-08-07T09:23:00Z"}')" 2>/dev/null ||
      fail "an unreachable record with no source was accepted"
    ! fleet_journal_append "$rec_store" vireo \
      "$(jq -cn '{outcome: "unreachable", source: "none", item: "plugins.x", at: "2026-08-07T09:24:00Z"}')" \
      2>/dev/null || fail "an unreachable record carrying an item was accepted"

    # `outcome: resolved` names BOTH parents by change id, plus the resolution
    # commit whose description carries the rationale.
    rec_resolved=$(jq -cn '{item: "plugins.railyard", digest: "9c14ab77e2",
      outcome: "resolved",
      sides: [{change: "knzkquxztzss", host: "vireo", session: "scheduled/agent",
               at: "2026-08-07T08:02:11Z"},
              {change: "nzqoyoprnokz", host: "wren", session: "scheduled/agent",
               at: "2026-08-07T08:14:47Z"}],
      resolution: "qpvuntsmwlqt", at: "2026-08-07T09:14:09Z"}')
    fleet_journal_append "$rec_store" vireo "$rec_resolved" ||
      fail "a resolution record was refused"
    ! fleet_journal_append "$rec_store" vireo \
      "$(printf '%s\n' "$rec_resolved" | jq -c 'del(.sides[1])')" 2>/dev/null ||
      fail "a resolution record naming only one side was accepted"
    ! fleet_journal_append "$rec_store" vireo \
      "$(printf '%s\n' "$rec_resolved" | jq -c 'del(.resolution)')" 2>/dev/null ||
      fail "a resolution record with no resolution commit was accepted"

    # The three fields rev 1 published and this design moved to store.run/.
    for rec_banned in signer layers held_reason schema schema_version; do
      ! fleet_journal_append "$rec_store" vireo \
        "$(rec_entry plugins.x d1 applied 2026-08-07T09:30:00Z |
          jq -c --arg k "$rec_banned" '.[$k] = "x"')" 2>/dev/null ||
        fail "a journal entry carrying $rec_banned was accepted"
    done
    ! fleet_journal_append "$rec_store" vireo \
      "$(rec_entry plugins.x d1 wibble 2026-08-07T09:30:00Z)" 2>/dev/null ||
      fail "a journal entry with an unknown outcome was accepted"
    # `disowned` (fleet-disown) is item-and-digest evidence like `reverted`,
    # but an ownership fact rather than a withdrawal.
    fleet_journal_append "$rec_store" vireo \
      "$(rec_entry plugins.x d1 disowned 2026-08-07T09:31:00Z)" ||
      fail "a disowned journal entry was refused"
    ! fleet_journal_append "$rec_store" vireo \
      "$(jq -cn '{outcome: "disowned", at: "2026-08-07T09:32:00Z"}')" 2>/dev/null ||
      fail "a disowned entry naming no item was accepted"

    # NO schema keys anywhere, in the records or in the code that writes them.
    ! grep -rqE '^\s*schema(_version)?:' "$rec_store" ||
      fail "a replicated record carries a schema key"
    ! grep -hvE '^ *#' "$(dirname -- "$cli")/lib/fleet-records.sh" \
      "$(dirname -- "$cli")/lib/fleet-alerts.sh" |
      grep -qE '(^|[^a-z_])schema(_version)?:' ||
      fail "the records unit emits a schema key"

    # --- §10.3 applied/<host>.yaml and the five ownership rows ---
    fleet_applied_record "$rec_store" vireo plugins.ponytail 91ac33 \
      2026-08-06T09:14:12Z
    fleet_applied_record "$rec_store" vireo plugins.railyard 4f1c9a02e8 \
      2026-08-07T09:14:12Z
    [ "$(fleet_applied_digest "$rec_store" vireo plugins.ponytail)" = 91ac33 ] ||
      fail "the ownership record did not read back"
    [ "$(fleet_applied_count "$rec_store" vireo)" -eq 2 ] ||
      fail "the ownership record miscounted the applied set"
    grep -Fq 'plugins.ponytail:' "$(fleet_applied_path "$rec_store" vireo)" ||
      fail "the ownership record is not a hand-editable YAML map"
    fleet_applied_forget "$rec_store" vireo plugins.ponytail
    [ -z "$(fleet_applied_digest "$rec_store" vireo plugins.ponytail)" ] ||
      fail "forgetting an item left it in the ownership record"

    [ "$(fleet_ownership_action yes no no na)" = adopt ] ||
      fail "row 1 (in layers, unowned, absent) is not adopt"
    # Row 2, the one rev 1 omitted: the state a HOST REINSTALL produces.
    [ "$(fleet_ownership_action yes no yes yes)" = adopt-in-place ] ||
      fail "row 2 with a matching digest is not a silent adopt in place"
    [ "$(fleet_ownership_action yes no yes no)" = adopt-in-place-review ] ||
      fail "row 2 with a mismatching digest does not go to review"
    [ "$(fleet_ownership_action yes yes yes yes)" = nothing ] ||
      fail "an item already applied at the desired digest is not left alone"
    [ "$(fleet_ownership_action yes yes yes no)" = changed ] ||
      fail "a changed digest does not go to review"
    [ "$(fleet_ownership_action no yes yes na)" = prune ] ||
      fail "an item that left the layers is not a prune candidate"
    # The row with a body count attached: never touch what was never ours.
    [ "$(fleet_ownership_action no no yes na)" = untouched ] ||
      fail "software roundhouse never installed was not left alone"

    # --- §10.3 the removal caps, whichever is smaller ---
    # 20 applied, fraction 0.25 -> 5, per-run 5: the two agree.
    fleet_removal_cap 5 20 5 0.25 >/dev/null ||
      fail "a removal set exactly at the cap was held"
    ! fleet_removal_cap 6 20 5 0.25 >/dev/null 2>&1 ||
      fail "a removal set over the count cap was allowed"
    # 8 applied, fraction 0.25 -> 2: the FRACTION binds, not the count.
    [ "$(fleet_removal_cap 2 8 5 0.25)" = 2 ] ||
      fail "the smaller of the two caps did not bind"
    ! fleet_removal_cap 3 8 5 0.25 >/dev/null 2>&1 ||
      fail "a removal set over the fraction cap was allowed"
    # 100 applied, fraction 0.25 -> 25: the COUNT binds.
    [ "$(fleet_removal_cap 5 100 5 0.25)" = 5 ] ||
      fail "the count cap did not bind on a large applied set"
    # Neither catches a one-line deletion, and nothing should: that is a
    # legitimate edit and its defence is apply-time review naming the item.
    fleet_removal_cap 1 100 5 0.25 >/dev/null ||
      fail "a one-line deletion was held by a blast-radius cap"

    # --- one tagged removal list, one over-cap rule, applied per tag ---
    # Prunes keep both terms; tombstone uninstalls are capped by count alone
    # (a host that owns little must not hold every tombstone forever), and a
    # tag over its cap holds whole without touching the other tag.
    rec_removals="$tmp/records/removals"
    printf 'prune plugins.a\nprune plugins.b\nuninstall plugins.t1\nuninstall plugins.t2\n' \
      >"$rec_removals"
    [ -z "$(fleet_run_removals_over "$rec_removals" 8 \
      '{"policy":{"max_removals_per_run":5,"max_removal_fraction":0.25}}')" ] ||
      fail "a removal set within both caps was held"
    # 2 owned × 0.25 = 0: the prunes hold, the uninstalls (2 <= 5) do not.
    [ "$(fleet_run_removals_over "$rec_removals" 2 \
      '{"policy":{"max_removals_per_run":5,"max_removal_fraction":0.25}}' | tr '\n' ' ')" = \
      'prune plugins.a prune plugins.b ' ] ||
      fail "the fraction term held tombstone uninstalls, or failed to hold the prunes"
    # max 1: both tags are over, each held whole.
    [ "$(fleet_run_removals_over "$rec_removals" 100 \
      '{"policy":{"max_removals_per_run":1,"max_removal_fraction":1}}' | grep -c .)" -eq 4 ] ||
      fail "a tag over the per-run count was not held whole"
    printf 'prune plugins.a\nuninstall plugins.t1\nuninstall plugins.t2\n' >"$rec_removals"
    [ "$(fleet_run_removals_over "$rec_removals" 100 \
      '{"policy":{"max_removals_per_run":1,"max_removal_fraction":1}}' | tr '\n' ' ')" = \
      'uninstall plugins.t1 uninstall plugins.t2 ' ] ||
      fail "over-cap tombstones cleared a prune set that was within its own cap"

    # --- §7.11.3 alert aging (the alert shapes are section 80) ---
    # Evidence aging leaves a KEYED alert alone: its `at` is first-seen and
    # never bumped, so aging by it would delete a still-open condition. The
    # legacy stamped form still ages.
    rec_aging="$tmp/records/aging"
    rm -rf "$rec_aging"
    mkdir -p "$rec_aging/alerts/vireo"
    printf 'kind: removal-cap\nat: "2001-01-01T00:00:00Z"\n' \
      >"$rec_aging/alerts/vireo/removal-cap.yaml"
    printf 'kind: removal-cap\nat: "2001-01-01T00:00:00Z"\n' \
      >"$rec_aging/alerts/vireo/20010101T0000-removal-cap.yaml"
    # An EVENT alert, keyed or not, and a kind no table lists still age.
    printf 'kind: lock-takeover\nat: "2001-01-01T00:00:00Z"\n' \
      >"$rec_aging/alerts/vireo/lock-takeover.yaml"
    printf 'kind: some-future-kind\nat: "2001-01-01T00:00:00Z"\n' \
      >"$rec_aging/alerts/vireo/some-future-kind.yaml"
    fleet_records_age "$rec_aging" vireo 90 >/dev/null
    [ -f "$rec_aging/alerts/vireo/removal-cap.yaml" ] ||
      fail "evidence aging deleted a keyed CONDITION alert by its first-seen time"
    [ ! -f "$rec_aging/alerts/vireo/20010101T0000-removal-cap.yaml" ] ||
      fail "evidence aging stopped aging stamped alerts"
    [ ! -f "$rec_aging/alerts/vireo/lock-takeover.yaml" ] &&
      [ ! -f "$rec_aging/alerts/vireo/some-future-kind.yaml" ] ||
      fail "an event alert, or an unlisted kind, did not age out"

    # --- §7.11.3 journal aging: per record, never what something still reads ---
    rec_jage="$tmp/records/journal-aging"
    rm -rf "$rec_jage"
    mkdir -p "$rec_jage/journal/vireo" "$rec_jage/journal/wren"
    # 2001-01: the ONLY canary evidence for plugins.p (old, applied twice), a
    # withdrawal of nothing that matters, ordinary chatter, and liveness.
    cat >"$rec_jage/journal/vireo/2001-01-01.yaml" <<'YAML'
- {item: plugins.p, digest: d1, outcome: applied, at: "2001-01-01T00:00:00Z"}
- {item: plugins.q, digest: q1, outcome: held, at: "2001-01-01T01:00:00Z"}
- {outcome: alive, at: "2001-01-01T02:00:00Z"}
YAML
    cat >"$rec_jage/journal/vireo/2001-01-02.yaml" <<'YAML'
- {item: plugins.p, digest: d1, outcome: applied, at: "2001-01-02T00:00:00Z"}
- {item: plugins.p, digest: d1, outcome: applied, at: "2001-01-02T01:00:00Z"}
- {outcome: alive, at: "2001-01-02T02:00:00Z"}
YAML
    cat >"$rec_jage/journal/vireo/2001-01-03.yaml" <<'YAML'
- {item: plugins.r, digest: r1, outcome: held, at: "2001-01-03T00:00:00Z"}
- {outcome: alive, at: "2001-01-03T01:00:00Z"}
- {outcome: unreachable, source: none, at: "2001-01-03T02:00:00Z"}
YAML
    cat >"$rec_jage/journal/vireo/2001-01-04.yaml" <<'YAML'
- {item: plugins.s, digest: s1, outcome: applied, at: "2001-01-04T00:00:00Z"}
- {item: plugins.s, digest: s2, outcome: applied, at: "2001-01-04T01:00:00Z"}
- {outcome: alive, at: "2001-01-04T02:00:00Z"}
YAML
    cp "$rec_jage/journal/vireo/2001-01-01.yaml" "$rec_jage/journal/wren/2001-01-01.yaml"
    rec_jnow=$(fleet_now)
    fleet_canary_gate "$rec_jage" plugins.p d1 24 "$rec_jnow" vireo ||
      fail "the fixture's canary evidence did not pass the gate to begin with"
    rec_jrevert=$(fleet_run_is_revert "$rec_jage" vireo plugins.s s1 && echo yes || echo no)
    rec_jbefore=$(cat "$rec_jage"/journal/vireo/*.yaml | shasum)
    rec_jdry=$(fleet_records_age "$rec_jage" vireo 90 --dry-run) ||
      fail "the journal aging dry run failed"
    [ "$(cat "$rec_jage"/journal/vireo/*.yaml | shasum)" = "$rec_jbefore" ] ||
      fail "the aging dry run changed the journal"
    case $rec_jdry in
      *'dry run'*'journal/vireo: 7 of 12 records past retention (1 day files removed, 2 rewritten)'*) ;;
      *) fail "the aging dry run did not report the trim: $rec_jdry" ;;
    esac
    fleet_records_age "$rec_jage" vireo 90 >/dev/null ||
      fail "journal aging failed"
    # The canary's ONLY evidence is past retention, and the downstream gate
    # still passes: its oldest and newest applied records are load-bearing.
    fleet_canary_gate "$rec_jage" plugins.p d1 24 "$rec_jnow" vireo ||
      fail "aging removed the canary evidence a downstream host gates on"
    [ "$(fleet_run_is_revert "$rec_jage" vireo plugins.s s1 && echo yes || echo no)" = \
      "$rec_jrevert" ] || fail "aging changed the revert signature's answer"
    # Ordinary old records are gone: the middle applied, a held with no
    # evidence after it, the older heartbeats, the unreachable record.
    [ "$(yq -r '[.[] | select(.item == "plugins.p")] | length' \
      "$rec_jage/journal/vireo/2001-01-02.yaml")" -eq 1 ] ||
      fail "aging kept the middle applied record, or lost the newest"
    ! grep -q 'plugins.q' "$rec_jage/journal/vireo/2001-01-01.yaml" ||
      fail "aging kept an old held record nothing reads"
    # A day file left with nothing is removed.
    [ ! -e "$rec_jage/journal/vireo/2001-01-03.yaml" ] ||
      fail "a day file left empty by aging was not removed"
    grep -q 'outcome: alive' "$rec_jage/journal/vireo/2001-01-04.yaml" ||
      fail "aging removed the newest heartbeat"
    # Idempotent, and this host's own journal only.
    rec_jafter=$(cat "$rec_jage"/journal/vireo/*.yaml | shasum)
    case $(fleet_records_age "$rec_jage" vireo 90) in
      *'journal/vireo: 0 of '*) ;;
      *) fail "a second aging pass found more to trim" ;;
    esac
    [ "$(cat "$rec_jage"/journal/vireo/*.yaml | shasum)" = "$rec_jafter" ] ||
      fail "a second aging pass changed the journal"
    cmp -s "$rec_jage/journal/wren/2001-01-01.yaml" "$rec_jage/journal/vireo/2001-01-01.yaml" &&
      fail "the peer fixture is not the original"
    [ "$(yq -r 'length' "$rec_jage/journal/wren/2001-01-01.yaml")" -eq 3 ] ||
      fail "aging touched another host's journal"
    # An unreadable day file stops journal aging outright: the load-bearing
    # set is decided over the whole history, so nothing is aged while any
    # part of it is unreadable.
    cat >"$rec_jage/journal/vireo/2001-01-05.yaml" <<'YAML'
- {item: plugins.t, digest: t1, outcome: applied, at: "2001-01-05T00:00:00Z"}
YAML
    printf -- '- {item: plugins.t, outcome: held, at: "2001-01-06T00:00:00Z"\n' \
      >"$rec_jage/journal/vireo/2001-01-06.yaml"
    rec_jbad_before=$(cat "$rec_jage"/journal/vireo/*.yaml | shasum)
    if fleet_records_age "$rec_jage" vireo 90 >/dev/null 2>&1; then
      fail "journal aging proceeded over an unreadable day file"
    fi
    [ "$(cat "$rec_jage"/journal/vireo/*.yaml | shasum)" = "$rec_jbad_before" ] ||
      fail "journal aging changed the journal while a day file was unreadable"
    rm -f "$rec_jage/journal/vireo/2001-01-05.yaml" "$rec_jage/journal/vireo/2001-01-06.yaml"
    # A batch that holds one unreadable file is re-read file by file, and the
    # records yq printed before it failed are NOT kept as well: each file is
    # read once, and aging counts and removes each record once.
    rec_batch="$tmp/records/batch"
    rm -rf "$rec_batch"
    mkdir -p "$rec_batch/findings/vireo"
    for rec_n in 1 2 3 4 5 6; do
      printf 'summary: old %s\nat: "2001-01-01T00:00:00Z"\n' "$rec_n" \
        >"$rec_batch/findings/vireo/a$rec_n.yaml"
    done
    printf 'summary: [unterminated\n' >"$rec_batch/findings/vireo/m-bad.yaml"
    fleet_records_read_dir "$rec_batch/findings/vireo" "$rec_batch/read"
    [ "$(grep -c . "$rec_batch/read")" -eq 7 ] &&
      [ -z "$(jq -r '.file' "$rec_batch/read" | sort | uniq -d)" ] ||
      fail "a batch with one unreadable file was read twice: $(grep -c . "$rec_batch/read") lines for 7 files"
    case $(fleet_records_age "$rec_batch" vireo 90 2>&1) in
      *'findings/vireo: 6 of 7 removed'*) ;;
      *) fail "aging a batch with one unreadable file miscounted its records" ;;
    esac
    [ "$(find "$rec_batch/findings/vireo" -name '*.yaml' | grep -c .)" -eq 1 ] &&
      [ -f "$rec_batch/findings/vireo/m-bad.yaml" ] ||
      fail "aging removed an unreadable finding, or kept an aged one"
    # The window comes from policy.evidence_retention_days, floored at 7.
    [ "$(fleet_records_retention_days '{"policy":{"evidence_retention_days":30}}')" = 30 ] ||
      fail "retention did not read policy.evidence_retention_days"
    [ "$(fleet_records_retention_days '{"policy":{"evidence_retention_days":2}}')" = 7 ] ||
      fail "retention below the floor was not raised to 7"
    [ "$(fleet_records_retention_days '{"evidence_retention_days":30}')" = 90 ] ||
      fail "a root-level retention key was read instead of policy"
    [ "$(fleet_records_retention_days '{}')" = 90 ] || fail "retention default is not 90"
    # Efficiency is structural: batched reads, one plan.
    cli_function_body fleet_records_age | grep -q 'fleet_records_read_dir' ||
      fail "evidence aging no longer reads its directories in batches"

    # --- §10.4 the redaction floor, on alerts and findings alike ---
    # A quote that trips the floor is REFUSED, not silently redacted: §10.4's
    # own remedy explicitly cannot un-publish.
    for rec_secret in 'token ghp_abcdefghijklmnopqrstuvwxyz0123' \
      'key -----BEGIN OPENSSH PRIVATE KEY-----'; do
      ! fleet_alert_write "$rec_store" vireo leak leaky "$rec_secret" 2>/dev/null ||
        fail "a secret class reached a replicated record: $rec_secret"
    done
    ! fleet_finding_write "$rec_store" vireo leaky 'summary' \
      'export KEY=sk-abcdefghijklmnop0123' 2>/dev/null ||
      fail "a secret class reached a replicated finding quote"
    # ...and the 400-byte cap on every replicated free-text field.
    rec_long=$(printf 'a%.0s' $(seq 1 401))
    ! fleet_alert_write "$rec_store" vireo verbose wordy "$rec_long" 2>/dev/null ||
      fail "a replicated field over 400 bytes was accepted"
    fleet_alert_write "$rec_store" vireo terse fits "$(printf 'a%.0s' $(seq 1 400))" ||
      fail "a replicated field exactly at the 400-byte cap was refused"
    fleet_finding_write "$rec_store" vireo clean 'the plugin update landed cleanly' ||
      fail "a clean finding was refused"

    # --- §10.2 proposals and unanimity ---
    fleet_proposal_unanimous '[{"host":"vireo","value":"enabled"},
      {"host":"wren","value":"enabled"},{"host":"iris-wsl","value":"enabled"}]' ||
      fail "an item with an identical value on every enrolled host was not unanimous"
    ! fleet_proposal_unanimous '[{"host":"vireo","value":"enabled"},
      {"host":"wren","value":"enabled"},{"host":"iris-wsl","value":"disabled"}]' ||
      fail "a disagreement was promoted"
    # A host that does not carry the item at all is not agreement.
    ! fleet_proposal_unanimous '[{"host":"vireo","value":"enabled"},
      {"host":"wren","value":"enabled"},{"host":"iris-wsl","value":null}]' ||
      fail "a host with no opinion counted toward unanimity"
    ! fleet_proposal_unanimous '[{"host":"vireo","value":"enabled"}]' ||
      fail "a one-host fleet produced a promotion proposal"

    fleet_proposal_write "$rec_store" promote-ponytail-to-fleet plugins.ponytail \
      '"enabled"' fleet.yaml vireo 'identical value on all 3 enrolled hosts since 2026-07-14' \
      hosts/vireo.yaml hosts/iris-wsl.yaml hosts/wren.yaml ||
      fail "a proposal was refused"
    rec_proposal="$rec_store/proposals/promote-ponytail-to-fleet.yaml"
    [ "$(yq -r '.item' "$rec_proposal")" = plugins.ponytail ] &&
      [ "$(yq -r '.from | length' "$rec_proposal")" -eq 3 ] &&
      [ "$(yq -r '.to' "$rec_proposal")" = fleet.yaml ] ||
      fail "the proposal did not name the item, its sources and its destination"
    # Re-seeding UPSERTS and never removes.
    fleet_proposal_write "$rec_store" promote-ponytail-to-fleet plugins.ponytail \
      '"enabled"' fleet.yaml wren 'identical value on all 4 enrolled hosts' \
      hosts/vireo.yaml hosts/iris-wsl.yaml hosts/wren.yaml hosts/mac-mini.yaml
    [ "$(yq -r '.from | length' "$rec_proposal")" -eq 4 ] ||
      fail "re-seeding did not upsert the proposal in place"
    [ "$(find "$rec_store/proposals" -name '*.yaml' | grep -c .)" -eq 1 ] ||
      fail "re-seeding wrote a second proposal for the same content"

    # --- §9.1 lineage: rename AND retirement, transitively ---
    fleet_lineage_write "$rec_store" renamed macbook-pro vireo vireo \
      'Read this file before reusing a name.' ||
      fail "a rename record was refused"
    [ "$(fleet_lineage_current "$rec_store" macbook-pro)" = vireo ] ||
      fail "a rename did not resolve to the current name"
    fleet_lineage_write "$rec_store" renamed vireo kestrel kestrel
    [ "$(fleet_lineage_current "$rec_store" macbook-pro)" = kestrel ] ||
      fail "a transitive rename chain did not resolve"
    fleet_lineage_write "$rec_store" retired kestrel kestrel ||
      fail "a retirement record was refused"
    [ "$(fleet_lineage_current "$rec_store" macbook-pro)" = retired ] ||
      fail "a retirement at the end of a rename chain was not reported"
    [ "$(fleet_lineage_current "$rec_store" wren)" = wren ] ||
      fail "a host that was never renamed did not resolve to itself"
    # A rename with nothing to rename TO is not a rename.
    ! fleet_lineage_write "$rec_store" renamed orphan orphan 2>/dev/null ||
      fail "a rename record with no destination was accepted"
    ! fleet_lineage_write "$rec_store" vanished orphan orphan 2>/dev/null ||
      fail "an unknown lineage event was accepted"

    # --- §10.5 upstream freshness ---
    [ -z "$(fleet_upstream_freshness "$rec_store" claude-marketplace)" ] ||
      fail "an upstream nobody has checked reported a freshness"
    fleet_upstream_write "$rec_store" claude-marketplace vireo sha256:3b1f9c
    fleet_upstream_write "$rec_store" claude-marketplace wren sha256:99aa11
    [ "$(find "$rec_store/upstreams/claude-marketplace" -name '*.yaml' | grep -c .)" -eq 2 ] ||
      fail "upstream freshness is not one file per host per upstream"
    rec_fresh=$(fleet_upstream_freshness "$rec_store" claude-marketplace)
    printf '%s\n' "$rec_fresh" | grep -qE '^[0-9]{4}-[0-9]{2}-[0-9]{2}T' ||
      fail "upstream freshness is not max(updated_at) across the directory"
    # Hand-written older stamps: the maximum wins, and nothing takes a turn.
    #
    # Compared against VIREO'S OWN stamp, read back from its record, not against
    # the max captured above. Both writes are stamped from the wall clock at
    # second granularity, so when they straddle a second boundary the captured
    # max is WREN's stamp — and overwriting wren then legitimately lowers the
    # maximum to vireo's, failing an assertion that had nothing to do with the
    # behaviour under test. That made this fixture fail on roughly the fraction
    # of runs where the two writes land in different seconds.
    rec_vireo_at=$(yq -r '.updated_at' \
      "$rec_store/upstreams/claude-marketplace/vireo.yaml")
    fleet_record_write "$rec_store/upstreams/claude-marketplace/wren.yaml" \
      '{"updated_at":"2020-01-01T00:00:00Z","result":"sha256:old"}'
    [ "$(fleet_upstream_freshness "$rec_store" claude-marketplace)" = \
      "$rec_vireo_at" ] ||
      fail "an older per-host record moved the fleet's freshness backwards"

    # --- §5 policy, read from the store rather than from the box ---
    rec_fold=$(printf '%s' '{"policy":{"canary_wait_hours":48,"cadence_hours":6}}')
    [ "$(fleet_policy_get "$rec_fold" canary_wait_hours)" = 48 ] ||
      fail "the folded policy did not win over the default"
    [ "$(fleet_policy_get "$rec_fold" canary_group)" = canary ] ||
      fail "a policy key the store does not state did not fall back to the default"
    [ "$(fleet_policy_get '{"policy":{"push_nudge":false}}' push_nudge || printf true)" = false ] &&
      [ "$(fleet_policy_get '{}' push_nudge || printf true)" = true ] ||
      fail "push_nudge did not distinguish explicit false from an omitted switch"
    [ "$(fleet_policy_get '{}' max_removals_per_run)" = 5 ] &&
      [ "$(fleet_policy_get '{}' max_removal_fraction)" = 0.25 ] ||
      fail "the removal caps have no default"
    ! fleet_policy_get '{}' no_such_policy_key >/dev/null 2>&1 ||
      fail "an unknown policy key answered instead of failing"
    # Canary policy tampering: the reviewed source is the folded fleet.yaml at
    # R, so a local config that deletes the group or zeroes the wait cannot
    # weaken the gate on the box being gated.
    printf '%s\n' '{"version":1,"machines":{},"sync":{"canary_wait_hours":0}}' \
      >"$tmp/records/tamper.json"
    [ "$(ROUNDHOUSE_CONFIG="$tmp/records/tamper.json" \
      fleet_policy_get '{}' canary_wait_hours)" = 24 ] ||
      fail "a host-local config changed the canary policy"

    # --- §10.1 the canary gate and its liveness term ---
    rec_canary_store="$tmp/records/canary"
    rec_canary_reset() {
      rm -rf "$rec_canary_store"
      mkdir -p "$rec_canary_store"
      fleet_journal_append "$rec_canary_store" canary-1 \
        "$(rec_entry plugins.ponytail 91ac33 applied 2026-08-06T09:00:00Z)"
    }
    # 1 + 2 + 3: applied long enough ago, never withdrawn, still publishing.
    rec_canary_reset
    fleet_journal_append "$rec_canary_store" canary-1 \
      "$(jq -cn '{outcome: "alive", at: "2026-08-07T10:00:00Z"}')"
    fleet_canary_gate "$rec_canary_store" plugins.ponytail 91ac33 24 \
      2026-08-07T12:00:00Z canary-1 ||
      fail "a healthy canary did not release the item"
    # (1) not long enough ago yet.
    ! fleet_canary_gate "$rec_canary_store" plugins.ponytail 91ac33 24 \
      2026-08-06T18:00:00Z canary-1 ||
      fail "the canary wait was not enforced"
    # A different digest is a different thing.
    ! fleet_canary_gate "$rec_canary_store" plugins.ponytail deadbeef 24 \
      2026-08-07T12:00:00Z canary-1 ||
      fail "the canary gate released an item at a digest no canary applied"
    # (2) a later hold or revert withdraws it.
    for rec_withdrawal in held reverted; do
      rec_canary_reset
      fleet_journal_append "$rec_canary_store" canary-1 \
        "$(rec_entry plugins.ponytail 91ac33 "$rec_withdrawal" 2026-08-06T20:00:00Z)"
      fleet_journal_append "$rec_canary_store" canary-1 \
        "$(jq -cn '{outcome: "alive", at: "2026-08-07T10:00:00Z"}')"
      ! fleet_canary_gate "$rec_canary_store" plugins.ponytail 91ac33 24 \
        2026-08-07T12:00:00Z canary-1 ||
        fail "a canary that later $rec_withdrawal the item still released it"
    done
    # A canary that later DISOWNED the item withdrew nothing: the bytes were
    # not rejected, the host only stopped managing them.
    rec_canary_reset
    fleet_journal_append "$rec_canary_store" canary-1 \
      "$(rec_entry plugins.ponytail 91ac33 disowned 2026-08-06T20:00:00Z)"
    fleet_journal_append "$rec_canary_store" canary-1 \
      "$(jq -cn '{outcome: "alive", at: "2026-08-07T10:00:00Z"}')"
    fleet_canary_gate "$rec_canary_store" plugins.ponytail 91ac33 24 \
      2026-08-07T12:00:00Z canary-1 ||
      fail "a canary's disown read as a withdrawal of its evidence"
    # (3) the two silences condition 3 exists for. A canary that applied the
    # item and was WRECKED by it satisfies (1) and (2) and must still block.
    rec_canary_reset
    ! fleet_canary_gate "$rec_canary_store" plugins.ponytail 91ac33 24 \
      2026-08-07T12:00:00Z canary-1 ||
      fail "a canary that applied an item and stopped journaling released it"
    # ...and so does one that went publication-silent from an unrelated
    # conflict, which is precisely the state §8.4 mandates: its last record
    # predates the wait elapsing.
    rec_canary_reset
    fleet_journal_append "$rec_canary_store" canary-1 \
      "$(rec_entry skills.tdd aa11 applied 2026-08-06T10:00:00Z)"
    ! fleet_canary_gate "$rec_canary_store" plugins.ponytail 91ac33 24 \
      2026-08-07T12:00:00Z canary-1 ||
      fail "a publication-silent canary released the item on stale evidence"
    # Any record at all after the wait is liveness — it need not be the item.
    fleet_journal_append "$rec_canary_store" canary-1 \
      "$(rec_entry skills.tdd bb22 applied 2026-08-07T11:00:00Z)"
    fleet_canary_gate "$rec_canary_store" plugins.ponytail 91ac33 24 \
      2026-08-07T12:00:00Z canary-1 ||
      fail "an unrelated later record did not satisfy the liveness term"
    # One healthy canary is enough, and a silent one does not veto it.
    fleet_journal_append "$rec_canary_store" canary-2 \
      "$(rec_entry plugins.ponytail 91ac33 applied 2026-08-06T09:00:00Z)"
    fleet_canary_gate "$rec_canary_store" plugins.ponytail 91ac33 24 \
      2026-08-07T12:00:00Z canary-2 canary-1 ||
      fail "a healthy canary did not release the item alongside a silent one"
    # No canary has ever seen it: nothing to promote on.
    ! fleet_canary_gate "$rec_canary_store" plugins.brand-new ff00 24 \
      2026-08-07T12:00:00Z canary-1 canary-2 ||
      fail "an item no canary ever applied was released"

    # --- `satisfied` IS evidence; `held` is not, and the pair is the fix ---
    # An item in a category with no state-alignment verb (B-3) can never
    # produce an `applied` record on any host, so gating peers on one deadlocks
    # it forever and buys nothing — the peer would no-op identically.
    rec_sat_store="$tmp/records/canary-satisfied"
    rm -rf "$rec_sat_store"
    mkdir -p "$rec_sat_store"
    fleet_journal_append "$rec_sat_store" canary-1 \
      "$(rec_entry mcp_servers.context7 5a7b satisfied 2026-08-06T09:00:00Z)" ||
      fail "a satisfied journal entry was refused as not evidence-shaped"
    fleet_journal_append "$rec_sat_store" canary-1 \
      "$(jq -cn '{outcome: "alive", at: "2026-08-07T10:00:00Z"}')"
    fleet_canary_gate "$rec_sat_store" mcp_servers.context7 5a7b 24 \
      2026-08-07T12:00:00Z canary-1 ||
      fail "a satisfied canary record did not release the item"
    # It is still keyed on the digest, and still withdrawable: `satisfied` buys
    # the item nothing `applied` would not have bought it.
    ! fleet_canary_gate "$rec_sat_store" mcp_servers.context7 deadbeef 24 \
      2026-08-07T12:00:00Z canary-1 ||
      fail "a satisfied record released the item at a digest no canary saw"
    fleet_journal_append "$rec_sat_store" canary-1 \
      "$(rec_entry mcp_servers.context7 5a7b held 2026-08-06T20:00:00Z)"
    ! fleet_canary_gate "$rec_sat_store" mcp_servers.context7 5a7b 24 \
      2026-08-07T12:00:00Z canary-1 ||
      fail "a later hold did not withdraw a satisfied record"
    # And the property that keeps this from being a false green: an item the
    # canary genuinely could not apply journals `held` and still blocks.
    rm -rf "$rec_sat_store"
    mkdir -p "$rec_sat_store"
    fleet_journal_append "$rec_sat_store" canary-1 \
      "$(rec_entry plugins.railyard 91ac33 held 2026-08-06T09:00:00Z)"
    fleet_journal_append "$rec_sat_store" canary-1 \
      "$(jq -cn '{outcome: "alive", at: "2026-08-07T10:00:00Z"}')"
    ! fleet_canary_gate "$rec_sat_store" plugins.railyard 91ac33 24 \
      2026-08-07T12:00:00Z canary-1 ||
      fail "an item the canary could not apply was released as canary evidence"

    # --- the LATEST clean run of evidence, not the first record ---
    # mac-mini, live: the canary's journal for one item read applied, applied,
    # held, applied. The gate timed its wait from the FIRST applied and
    # rejected any hold after it, so that one transient hold voided the
    # evidence for as long as the journal kept it and every downstream host
    # waited forever. A clean apply after the hold is a new run that can pass.
    rec_run_store="$tmp/records/canary-latest"
    rec_run_reset() {
      rm -rf "$rec_run_store"
      mkdir -p "$rec_run_store"
      for rec_run_e in 'applied 2026-09-01T04:55:00Z' 'applied 2026-09-01T04:57:00Z' \
        'held 2026-09-01T05:22:00Z' 'applied 2026-09-01T05:50:00Z'; do
        fleet_journal_append "$rec_run_store" canary-1 \
          "$(rec_entry skills.tdd 0c7d "${rec_run_e% *}" "${rec_run_e#* }")"
      done
      fleet_journal_append "$rec_run_store" canary-1 \
        "$(jq -cn '{outcome: "alive", at: "2026-09-02T06:00:00Z"}')"
    }
    rec_run_reset
    fleet_canary_gate "$rec_run_store" skills.tdd 0c7d 24 2026-09-02T06:30:00Z canary-1 ||
      fail "a clean applied record after an earlier hold did not release the item"
    # The soak is the clean run's own: 24h after the FIRST applied (04:55) but
    # not after the one that followed the hold (05:50) is still a wait.
    ! fleet_canary_gate "$rec_run_store" skills.tdd 0c7d 24 2026-09-02T05:30:00Z canary-1 ||
      fail "the wait was timed from evidence a later hold withdrew"
    # A hold or revert AFTER the latest applied still withdraws it, at any
    # digest — the canary refused the item.
    for rec_withdrawal in held reverted; do
      rec_run_reset
      fleet_journal_append "$rec_run_store" canary-1 \
        "$(rec_entry skills.tdd other "$rec_withdrawal" 2026-09-01T07:00:00Z)"
      ! fleet_canary_gate "$rec_run_store" skills.tdd 0c7d 24 2026-09-02T06:30:00Z canary-1 ||
        fail "a $rec_withdrawal after the latest applied record did not withdraw it"
    done
    # A record journaled on every pass (`satisfied`, B-3) does not restart the
    # soak: the run is timed from its first record, not its newest.
    rm -rf "$rec_run_store"
    mkdir -p "$rec_run_store"
    for rec_run_at in 2026-09-01T00:00:00Z 2026-09-01T08:00:00Z 2026-09-01T16:00:00Z \
      2026-09-01T23:00:00Z; do
      fleet_journal_append "$rec_run_store" canary-1 \
        "$(rec_entry mcp_servers.context7 5a7b satisfied "$rec_run_at")"
    done
    fleet_journal_append "$rec_run_store" canary-1 \
      "$(jq -cn '{outcome: "alive", at: "2026-09-02T00:30:00Z"}')"
    fleet_canary_gate "$rec_run_store" mcp_servers.context7 5a7b 24 \
      2026-09-02T01:00:00Z canary-1 ||
      fail "a satisfied record repeated every pass restarted the canary soak"

    # --- evidence keyed on the resolved upstream identity ---
    # The digest names the desired VALUE; evidence about last week's upstream
    # release is not evidence about this one.
    rm -rf "$rec_run_store"
    mkdir -p "$rec_run_store"
    fleet_journal_append "$rec_run_store" canary-1 \
      "$(jq -cn '{item: "skills.tdd", digest: "d1", identity: "v1", outcome: "applied",
        at: "2026-09-01T00:00:00Z"}')"
    fleet_journal_append "$rec_run_store" canary-1 \
      "$(jq -cn '{outcome: "alive", at: "2026-09-02T01:00:00Z"}')"
    fleet_canary_gate --identity v1 "$rec_run_store" skills.tdd d1 24 \
      2026-09-02T02:00:00Z canary-1 ||
      fail "evidence at the gated upstream identity did not release the item"
    ! fleet_canary_gate --identity v2 "$rec_run_store" skills.tdd d1 24 \
      2026-09-02T02:00:00Z canary-1 ||
      fail "evidence at an older upstream identity released a newer one"
    ! fleet_canary_gate "$rec_run_store" skills.tdd d1 24 \
      2026-09-02T02:00:00Z canary-1 ||
      fail "identity-bound evidence released an identity-less gate"
    fleet_journal_append "$rec_run_store" canary-1 \
      "$(rec_entry skills.tdd d1 applied 2026-09-01T00:00:00Z)"
    ! fleet_canary_gate --identity v2 "$rec_run_store" skills.tdd d1 24 \
      2026-09-02T02:00:00Z canary-1 ||
      fail "identity-less evidence released an identity-bound gate"

    # --- plugins are always current: never canary-gated ---
    for rec_item in plugins.compound-engineering plugins.impeccable@impeccable \
      definitions.plugins.last30days; do
      fleet_canary_exempt "$rec_item" || fail "$rec_item waits on canary evidence"
    done
    for rec_item in skills.tdd mcp_servers.context7 packages.git \
      definitions.packages.git config_files.x pluginsx.y ''; do
      ! fleet_canary_exempt "$rec_item" || fail "${rec_item:-<empty>} skipped the canary gate"
    done

    # --- aging keeps the record the gate times the clean run from ---
    rec_jrun="$tmp/records/journal-aging-run"
    rm -rf "$rec_jrun"
    mkdir -p "$rec_jrun/journal/vireo"
    cat >"$rec_jrun/journal/vireo/2001-01-01.yaml" <<'YAML'
- {item: skills.t, digest: t1, outcome: applied, at: "2001-01-01T00:00:00Z"}
- {item: skills.t, digest: t1, outcome: held, at: "2001-01-01T01:00:00Z"}
- {item: skills.t, digest: t1, outcome: applied, at: "2001-01-01T02:00:00Z"}
- {item: skills.t, digest: t1, outcome: applied, at: "2001-01-01T03:00:00Z"}
YAML
    cat >"$rec_jrun/journal/vireo/2001-01-02.yaml" <<'YAML'
- {item: skills.t, digest: t1, outcome: applied, at: "2001-01-02T00:00:00Z"}
- {outcome: alive, at: "2001-01-02T01:00:00Z"}
YAML
    fleet_records_age "$rec_jrun" vireo 90 >/dev/null || fail "journal aging failed"
    grep -q '2001-01-01T02:00:00Z' "$rec_jrun/journal/vireo/2001-01-01.yaml" ||
      fail "aging removed the first record of the clean run the canary gate times from"
    ! grep -q '2001-01-01T03:00:00Z' "$rec_jrun/journal/vireo/2001-01-01.yaml" ||
      fail "aging kept a record nothing reads"
  )
fi

# --- the run's batched bookkeeping answers exactly what the per-item calls did ---
#
# fleet-run reviews every item every run, and its bookkeeping used to cost
# seconds per item. The batch forms (lib/fleet-fold.sh, lib/fleet-run.sh,
# lib/fleet-trust.sh) are each DEFINED as "what the one-item call prints", so
# each is asserted here against that call over fixtures built to hit the
# edges: dotted names, false/null values, number forms, malformed journal
# entries, multi-document records, symlinked destinations.
if [ -n "$fleet_fixture_yq" ]; then
  printf 'records: batched run bookkeeping equals the per-item calls\n'
  (
    set -eu
    PATH=$fleet_fixture_path
    export PATH
    # shellcheck source=/dev/null
    ROUNDHOUSE_LIB_ONLY=1 . "$cli"
    bat="$tmp/batch-equivalence"
    mkdir -p "$bat/store"
    ROUNDHOUSE_FLEET_STORE="$bat/store"
    export ROUNDHOUSE_FLEET_STORE

    # --- digests: fleet_fold_item_values | fleet_value_digests ---
    bat_fold='{"plugins":{"a":"enabled","b":{"state":"enabled","marketplace":"m"},
      "c.d":{"x":12.0},"e":false,"f":null,"g":"absent"},"skills":{"ü-name":"enabled",
      "s/t":{"source":"https://x/y"}},"packages":{"n":12,"m":{"version":"1.0",
      "nested":{"z":[1,2.5,{"k":"v\n---\nw"}]}}},"platform":"macos","groups":["g"],
      "policy":{"cadence_hours":12.0,"canary_group":"canary"},"weird.cat":{"x":1}}'
    bat_fold=$(printf '%s\n' "$bat_fold" | jq -c .)
    fleet_items "$bat_fold" | while IFS= read -r bat_item; do
      bat_digest=$(fleet_item_digest "$bat_fold" "$bat_item") || continue
      printf '%s %s\n' "$bat_item" "$bat_digest"
    done >"$bat/digests.one"
    fleet_fold_item_values "$bat_fold" | fleet_value_digests >"$bat/digests.batch"
    [ -s "$bat/digests.one" ] || fail "the digest fixture produced no items"
    cmp -s "$bat/digests.one" "$bat/digests.batch" ||
      fail "batched fold digests differ from fleet_item_digest: $(diff "$bat/digests.one" "$bat/digests.batch" | head -3)"

    bat_defs='{"packages":{"jj":{"homebrew":"jj","winget":"jj-vcs.jj"},"x.y":{"apt":"x"},
      "off":false},"plugins":{"p":{"marketplace":"mk"}},"skills":"not-a-map"}'
    bat_defs=$(printf '%s\n' "$bat_defs" | jq -c .)
    fleet_definition_items "$bat_defs" | while IFS= read -r bat_item; do
      bat_cat=${bat_item#definitions.}
      bat_cat=${bat_cat%%.*}
      bat_value=$(fleet_definition_entry "$bat_defs" "$bat_cat" "${bat_item#"definitions.$bat_cat."}")
      [ -n "$bat_value" ] || continue
      bat_digest=$(printf '%s\n' "$bat_value" | fleet_value_digest "$bat_item") || continue
      printf '%s %s\n' "$bat_item" "$bat_digest"
    done >"$bat/defdigests.one"
    fleet_definition_item_values "$bat_defs" | fleet_value_digests >"$bat/defdigests.batch"
    cmp -s "$bat/defdigests.one" "$bat/defdigests.batch" ||
      fail "batched definition digests differ from the per-item loop"

    # --- package resolution: fleet_resolve_packages vs fleet_resolve_package ---
    bat_pdefs='{"packages":{
      "plain":{},
      "str":{"homebrew":"brew-name","winget":"Win.Name"},
      "obj":{"homebrew":{"name":"o2","cask":true,"version":null}},
      "gone":{"homebrew":"unavailable","winget":"unavailable"},
      "fleetver":{"version":"1.2","winget":"W.V"},
      "brewver":{"homebrew":{"version":"3"}},
      "aptver":{"apt":{"name":"a","version":"9"}},
      "scoopver":{"version":"5"},
      "npmdecl":{"npm":"pkg"},
      "npmoff":{"npm":"unavailable","homebrew":"h"},
      "falsever":{"version":false},
      "numname":{"homebrew":{"name":42}},
      "notmap":"x"}}'
    bat_pdefs=$(printf '%s\n' "$bat_pdefs" | jq -c .)
    printf '%s\n' plain str obj gone fleetver brewver aptver scoopver npmdecl \
      npmoff falsever numname notmap absent >"$bat/pkgs"
    for bat_managers in "homebrew npm" "npm homebrew" "winget" "apt homebrew" \
      "scoop winget" ""; do
      fleet_resolve_packages "$bat_pdefs" "$bat_managers" <"$bat/pkgs" >"$bat/resolved"
      while IFS='	' read -r bat_name bat_json; do
        # shellcheck disable=SC2086 # the manager list, as the run passes it
        bat_one=$(fleet_resolve_package "$bat_pdefs" "$bat_name" $bat_managers) || :
        [ "$(printf '%s\n' "$bat_one" | jq -cS .)" = "$(printf '%s\n' "$bat_json" | jq -cS .)" ] ||
          fail "batched resolution of $bat_name [$bat_managers] differs: $bat_json vs $bat_one"
      done <"$bat/resolved"
      # What it leaves to the per-package resolver is exactly what needs it.
      for bat_slow in npmdecl notmap; do
        ! grep -q "^$bat_slow	" "$bat/resolved" ||
          fail "the batch resolved $bat_slow, which only the per-package resolver may"
      done
      case " $bat_managers " in
        *' homebrew '*)
          case $bat_managers in
            homebrew*) ! grep -q '^brewver	' "$bat/resolved" ||
              fail "the batch decided a Homebrew version pin without asking brew" ;;
          esac
          ;;
      esac
    done

    # fleet_packages_pinned is fleet_package_pinned over a list.
    bat_pin_defs='{"packages":{"a":{"version":"1"},"b":{"homebrew":{"version":"2"}},
      "c":{"homebrew":"c"},"d":{"version":false},"e":{"winget":{"version":null}},
      "f":"x","g":{"version":0}}}'
    bat_pin_defs=$(printf '%s\n' "$bat_pin_defs" | jq -c .)
    printf '%s\n' a b c d e f g absent | fleet_packages_pinned "$bat_pin_defs" >"$bat/pinned.batch"
    for bat_name in a b c d e f g absent; do
      ! fleet_package_pinned "$bat_pin_defs" "$bat_name" || printf '%s\n' "$bat_name"
    done >"$bat/pinned.one"
    cmp -s "$bat/pinned.one" "$bat/pinned.batch" ||
      fail "fleet_packages_pinned differs from fleet_package_pinned: $(tr '\n' ' ' <"$bat/pinned.batch")"

    # --- the canary gate: fleet_run_canary_passing vs fleet_canary_gate ---
    bat_cs="$bat/canary-store"
    mkdir -p "$bat_cs/journal/c1" "$bat_cs/journal/c2" "$bat_cs/journal/c3" "$bat_cs/journal/c4"
    cat >"$bat_cs/journal/c1/2026-08-01.yaml" <<'YAML'
- {item: packages.a, digest: d1, outcome: applied, at: "2026-08-01T00:00:00Z"}
- {item: packages.b, digest: d2, outcome: satisfied, at: "2026-08-01T00:00:00Z"}
- {item: packages.c, digest: d3, outcome: applied, at: "2026-08-01T00:00:00Z"}
- {item: packages.c, digest: d3, outcome: held, at: "2026-08-01T05:00:00Z"}
- {item: packages.d, digest: d4, outcome: applied, at: "2026-08-02T12:00:00Z"}
- {item: packages.i, digest: d8, outcome: applied, at: "2026-08-01T00:00:00Z"}
- {item: packages.i, digest: d8, outcome: held, at: "2026-08-01T01:00:00Z"}
- {item: packages.i, digest: d8, outcome: applied, at: "2026-08-01T02:00:00Z"}
- {item: packages.i, digest: d8, outcome: satisfied, at: "2026-08-02T23:00:00Z"}
- {item: packages.j, digest: d9, outcome: applied, at: "2026-08-01T00:00:00Z"}
- {item: packages.j, digest: zz, outcome: reverted, at: "2026-08-01T03:00:00Z"}
- {item: packages.k, digest: d10, identity: v1, outcome: applied, at: "2026-08-01T00:00:00Z"}
YAML
    cat >"$bat_cs/journal/c1/2026-08-03.yaml" <<'YAML'
- {outcome: alive, at: "2026-08-03T00:00:00Z"}
YAML
    # c2: one entry carries an unparsable `at`, which errs condition 3 for
    # every item this canary is asked about.
    cat >"$bat_cs/journal/c2/2026-08-01.yaml" <<'YAML'
- {item: packages.e, digest: d5, outcome: applied, at: "2026-08-01T00:00:00Z"}
- {item: packages.z, digest: zz, outcome: applied, at: "yesterday"}
- {outcome: alive, at: "2026-08-03T00:00:00Z"}
YAML
    # c3: an unparsable day file makes the whole canary partial.
    cat >"$bat_cs/journal/c3/2026-08-01.yaml" <<'YAML'
- {item: packages.f, digest: d6, outcome: applied, at: "2026-08-01T00:00:00Z"}
- {outcome: alive, at: "2026-08-03T00:00:00Z"}
YAML
    printf '%s\n' '- [unclosed' >"$bat_cs/journal/c3/2026-08-02.yaml"
    # c4: a non-object entry errs every item's read of this canary.
    cat >"$bat_cs/journal/c4/2026-08-01.yaml" <<'YAML'
- {item: packages.g, digest: d7, outcome: applied, at: "2026-08-01T00:00:00Z"}
- "a bare string"
- {outcome: alive, at: "2026-08-03T00:00:00Z"}
YAML
    us=$(printf '\037')
    for bat_pair in packages.a:d1 packages.b:d2 packages.c:d3 packages.d:d4 \
      packages.e:d5 packages.f:d6 packages.g:d7 packages.a:other packages.none:x \
      packages.i:d8 packages.j:d9 packages.k:d10; do
      printf 'converge%s%s%s%s\n' "$us" "${bat_pair%%:*}" "$us" "${bat_pair#*:}"
    done >"$bat/plan"
    printf 'held%spackages.h%s\n' "$us" "$us" >>"$bat/plan"
    for bat_wait in 24 1 0; do
      fleet_run_canary_passing "$bat_cs" "$bat_wait" 2026-08-03T01:00:00Z "$bat/plan" \
        c1 c2 c3 c4 | tr "$us" ' ' | LC_ALL=C sort >"$bat/canary.batch"
      awk -F"$us" '$1 == "converge" { print $2, $3 }' "$bat/plan" |
        while read -r bat_item bat_digest; do
          ! fleet_canary_gate "$bat_cs" "$bat_item" "$bat_digest" "$bat_wait" \
            2026-08-03T01:00:00Z c1 c2 c3 c4 || printf '%s %s\n' "$bat_item" "$bat_digest"
        done | LC_ALL=C sort >"$bat/canary.one"
      cmp -s "$bat/canary.one" "$bat/canary.batch" ||
        fail "batched canary verdicts (wait $bat_wait) differ: $(diff "$bat/canary.one" "$bat/canary.batch" | tr '\n' ' ')"
    done
    grep -q 'packages.a d1' "$bat/canary.one" ||
      fail "the canary fixture never released anything, so it proves nothing"
    grep -q 'packages.i d8' "$bat/canary.one" ||
      fail "the canary fixture's clean run after a hold was never released, so it proves nothing"

    # --- the journal parse cache: the same entries and the same status ---
    for bat_host in c1 c3; do
      bat_rc_one=0
      fleet_journal_entries "$bat_cs" "$bat_host" >"$bat/entries.one" 2>/dev/null || bat_rc_one=$?
      for bat_pass in cold warm; do
        bat_rc_batch=0
        fleet_run_journal_entries "$bat_cs" "$bat_host" >"$bat/entries.batch" 2>/dev/null ||
          bat_rc_batch=$?
        cmp -s "$bat/entries.one" "$bat/entries.batch" ||
          fail "cached journal read of $bat_host ($bat_pass) differs from fleet_journal_entries"
        { [ "$bat_rc_one" -eq 0 ] && [ "$bat_rc_batch" -eq 0 ]; } ||
          { [ "$bat_rc_one" -ne 0 ] && [ "$bat_rc_batch" -ne 0 ]; } ||
          fail "cached journal read of $bat_host ($bat_pass) changed the partial-read status"
      done
    done
    # Warm, the read is served from the cache: no parser runs at all.
    mkdir -p "$bat/noyq"
    printf '#!/bin/sh\nexit 97\n' >"$bat/noyq/yq"
    chmod +x "$bat/noyq/yq"
    fleet_journal_entries "$bat_cs" c1 >"$bat/entries.one"
    (PATH="$bat/noyq:$PATH" fleet_run_journal_entries "$bat_cs" c1) >"$bat/entries.batch" ||
      fail "a warm journal read still needed the parser"
    cmp -s "$bat/entries.one" "$bat/entries.batch" ||
      fail "a warm journal read was not served from the cache"
    bat_jcache="$bat/store.run/journal-cache/c1"
    [ -n "$(ls "$bat_jcache"/*.jsonl 2>/dev/null)" ] ||
      fail "the journal parse was not cached"
    [ -z "$(ls "$bat/store.run/journal-cache/c3" 2>/dev/null | grep 2026-08-02)" ] ||
      fail "an unparsable day file's partial parse was cached"
    # A changed day file is a different key; a corrupted cache entry is a
    # miss, never an answer.
    printf '%s\n' '- {item: packages.a, digest: d1, outcome: reverted, at: "2026-08-03T00:30:00Z"}' \
      >>"$bat_cs/journal/c1/2026-08-03.yaml"
    for bat_f in "$bat_jcache"/*.jsonl; do
      printf '%s\n' '{"item":"forged","outcome":"applied"}' >"$bat_f"
    done
    fleet_journal_entries "$bat_cs" c1 >"$bat/entries.one"
    fleet_run_journal_entries "$bat_cs" c1 >"$bat/entries.batch"
    cmp -s "$bat/entries.one" "$bat/entries.batch" ||
      fail "a changed day file or a corrupted cache entry was served from the cache"
    ! grep -q forged "$bat/entries.batch" ||
      fail "a corrupted journal cache entry was served"

    # --- the item plan: one line per verdict, the per-item answers ---
    bat_ps="$bat/store"
    mkdir -p "$bat_ps/applied" "$bat_ps/journal/h1" "$bat/store.run/verdicts"
    cat >"$bat_ps/applied/h1.yaml" <<'YAML'
items:
  plugins.a: {digest: da, at: "2026-08-01T00:00:00Z"}
  packages.n: {digest: old, at: "2026-08-01T00:00:00Z"}
  skills.bad: notamap
YAML
    cat >"$bat_ps/journal/h1/2026-08-01.yaml" <<'YAML'
- {item: packages.n, digest: dn, outcome: applied, at: "2026-08-01T00:00:00Z"}
- {item: packages.n, digest: old, outcome: applied, at: "2026-08-01T01:00:00Z"}
- {item: plugins.a, digest: da, outcome: applied, at: "2026-08-01T00:00:00Z"}
- {item: plugins.a, digest: da, outcome: reverted, at: "2026-08-01T02:00:00Z"}
- {item: plugins.a, digest: da, outcome: applied, at: "2026-08-01T03:00:00Z"}
- {outcome: alive, at: "2026-08-01T04:00:00Z"}
YAML
    printf 'item: packages.n\nverdict: hold\ndigest: dn\n' >"$bat/store.run/verdicts/packages.n.yaml"
    printf 'item: plugins.b\nverdict: hold\ndigest: other\n' >"$bat/store.run/verdicts/plugins.b.yaml"
    printf 'verdict: hold\ndigest: db\n---\nverdict: hold\ndigest: db\n' \
      >"$bat/store.run/verdicts/plugins.c.yaml"
    printf 'item: plugins.a\nverdict: pass\ndigest: da\n' >"$bat/store.run/verdicts/plugins.a.yaml"
    bat_pfold='{"plugins":{"a":"enabled","b":{"state":"disabled"},"c":{"marketplace":"m"},
      "t":"en\tabled"},"packages":{"n":"enabled"},"skills":{"s":12,"bad":"enabled"}}'
    bat_pfold=$(printf '%s\n' "$bat_pfold" | jq -c .)
    cat >"$bat/verdicts" <<'EOF'
converge packages.n dn
converge plugins.a da
converge plugins.b db
converge plugins.c db
converge plugins.t dt
converge skills.bad dbad
converge skills.s ds
held skills.gone
EOF
    printf 'plugins.b  first hold reason\nplugins.b second\nskills.s\n' >"$bat/sigholds"
    fleet_run_item_plan "$bat_ps" h1 "$bat_pfold" "$bat/verdicts" "$bat/sigholds" \
      >"$bat/plan.batch" 2>/dev/null
    [ "$(grep -c . "$bat/plan.batch")" -eq 8 ] || fail "the plan lost or gained a line"
    while IFS="$us" read -r bat_v bat_i bat_d bat_val bat_app bat_rh bat_rv bat_state bat_hold; do
      [ "$bat_val" = "$(fleet_item_value "$bat_pfold" "$bat_i" 2>/dev/null || :)" ] ||
        fail "plan value of $bat_i differs from fleet_item_value"
      [ "$bat_app" = "$(fleet_applied_digest "$bat_ps" h1 "$bat_i" 2>/dev/null || :)" ] ||
        fail "plan applied digest of $bat_i differs from fleet_applied_digest"
      bat_want=0
      [ -z "$bat_d" ] || ! fleet_run_verdict_held "$bat_i" "$bat_d" || bat_want=1
      [ "$bat_rh" = "$bat_want" ] || fail "plan review hold of $bat_i differs from fleet_run_verdict_held"
      bat_want=0
      [ -z "$bat_d" ] || ! fleet_run_is_revert "$bat_ps" h1 "$bat_i" "$bat_d" || bat_want=1
      [ "$bat_rv" = "$bat_want" ] || fail "plan revert flag of $bat_i differs from fleet_run_is_revert"
      [ "$bat_hold" = "$(awk -v item="$bat_i" '$1 == item { $1 = ""; print; exit }' "$bat/sigholds")" ] ||
        fail "plan hold of $bat_i differs from the sighold lookup"
      bat_state_one=$(fleet_run_state_of "$bat_val")
      case $bat_state_one in
        enabled | disabled) [ "$bat_state" = "$bat_state_one" ] ||
          fail "plan state of $bat_i differs from fleet_run_state_of" ;;
        *) case $bat_state in enabled | disabled)
          fail "plan state of $bat_i reads as a known state where fleet_run_state_of does not" ;; esac ;;
      esac
    done <"$bat/plan.batch"
    # An unreadable verdict file sends the whole plan down the per-item path,
    # which must give the same plan.
    printf 'not: [valid\n' >"$bat/store.run/verdicts/skills.s.yaml"
    fleet_run_item_plan "$bat_ps" h1 "$bat_pfold" "$bat/verdicts" "$bat/sigholds" \
      >"$bat/plan.slow" 2>/dev/null
    rm -f "$bat/store.run/verdicts/skills.s.yaml"
    cmp -s "$bat/plan.batch" "$bat/plan.slow" ||
      fail "the per-item fallback plan differs from the batched plan: $(diff "$bat/plan.batch" "$bat/plan.slow" | tr "$us" '|' | head -4 | tr '\n' ' ')"
    awk -F"$us" '$2 == "packages.n" && $7 == 1 { found = 1 } END { exit !found }' \
      "$bat/plan.batch" || fail "the fixture never exercised a revert"
    awk -F"$us" '$2 == "packages.n" && $6 == 1 { found = 1 } END { exit !found }' \
      "$bat/plan.batch" || fail "the fixture never exercised a review hold"

    # A failed writer can leave a valid first row and omit enabled plugins.
    (
      awk() {
        if [ "$1" = '-F\t' ]; then
          command awk "$@" | head -n 1
          return 42
        fi
        command awk "$@"
      }
      bat_owed=$(fleet_run_codex_hooks_owed_path plugins.a)
      mkdir -p "${bat_owed%/*}"
      : >"$bat_owed"
      bat_plan_status=0
      if fleet_run_item_plan "$bat_ps" h1 "$bat_pfold" "$bat/verdicts" "$bat/sigholds" \
        >"$bat/plan.partial"; then
        fleet_run_codex_hooks_prune "$bat/plan.partial"
      else
        bat_plan_status=$?
      fi
      [ "$(wc -l <"$bat/plan.partial")" -eq 1 ] && [ "$bat_plan_status" -eq 42 ] && [ -f "$bat_owed" ] ||
        fail "a partial plan hid the writer's error or pruned an enabled plugin's debt"
      rm -f "$bat_owed"
    ) || exit 1

    # Ubuntu's Python yq first on PATH (iris-wsl's systemd unit): the batch
    # reads must still use the SELECTED yq. xargs execs its command and never
    # sees the exported `yq` function, so a bare `xargs yq` ran the decoy,
    # failed, and sent the plan down the per-item path — a yq per journal day
    # per item, which grows with the items. The decoy answers `--version` as
    # Python yq does and fails everything else; the selected yq is counted.
    mkdir -p "$bat/yq-decoy" "$bat/yq-selected"
    printf '#!/bin/sh\n[ "$1" = --version ] && { echo "yq 3.4.3"; exit 0; }\necho "$*" >>"%s"\nexit 2\n' \
      "$bat/yq-decoy.log" >"$bat/yq-decoy/yq"
    printf '#!/bin/sh\necho . >>"%s"\nexec "%s" "$@"\n' \
      "$bat/yq-selected.log" "${ROUNDHOUSE_YQ:-$(type -P yq)}" >"$bat/yq-selected/yq"
    chmod +x "$bat/yq-decoy/yq" "$bat/yq-selected/yq"
    : >"$bat/yq-decoy.log"
    : >"$bat/yq-selected.log"
    (
      unset -f yq
      unset ROUNDHOUSE_YQ
      PATH="$bat/yq-decoy:$bat/yq-selected:$PATH"
      select_mikefarah_yq
      : >"$bat/yq-selected.log"
      fleet_run_item_plan "$bat_ps" h1 "$bat_pfold" "$bat/verdicts" "$bat/sigholds" \
        >"$bat/plan.decoy" 2>/dev/null
      grep -c . "$bat/yq-selected.log" >"$bat/yq-plan-calls" || :
      printf 'packages.n\tdn\nplugins.b\tdb\n' | fleet_run_review_holds >"$bat/holds.decoy" ||
        fail "fleet_run_review_holds failed its batch read behind a Python yq"
    ) || exit 1
    [ ! -s "$bat/yq-decoy.log" ] ||
      fail "a batch read exec'd PATH's Python yq instead of the selected one: $(head -1 "$bat/yq-decoy.log")"
    cmp -s "$bat/plan.batch" "$bat/plan.decoy" ||
      fail "the plan behind a Python yq differs from the plan without it"
    [ "$(cat "$bat/holds.decoy")" = packages.n ] ||
      fail "fleet_run_review_holds behind a Python yq answered: $(tr '\n' ' ' <"$bat/holds.decoy")"
    # The call-count guard: the batch plan's yq reads are a fixed handful
    # (applied/, the verdict files, each journal day), never one per item.
    bat_yq_calls=$(cat "$bat/yq-plan-calls")
    [ "$bat_yq_calls" -lt "$(grep -c . "$bat/verdicts")" ] ||
      fail "the plan ran $bat_yq_calls yq calls for $(grep -c . "$bat/verdicts") verdicts: it went per item"

    # --- the held set: fleet_run_items_held vs fleet_run_item_is_held ---
    printf 'held packages.v\nconverge packages.w dw\n' >"$bat/held-verdicts"
    printf '%s\t%s\n' packages.n dn plugins.b db plugins.c db packages.v '' \
      packages.w dw plugins.b '' definitions.packages.x '' >"$bat/held-items"
    printf 'definitions.packages.x  refused\n' >"$bat/held-holds"
    for bat_h in "$bat/held-holds" "$bat/no-such-holds" ''; do
      for bat_vd in "$bat/held-verdicts" "$bat/no-such-verdicts" ''; do
        fleet_run_items_held "$bat_h" "$bat_vd" <"$bat/held-items" >"$bat/held.batch"
        while IFS='	' read -r bat_i bat_d; do
          ! fleet_run_item_is_held "$bat_i" "$bat_d" "$bat_h" "$bat_vd" ||
            printf '%s\n' "$bat_i"
        done <"$bat/held-items" >"$bat/held.one"
        cmp -s "$bat/held.one" "$bat/held.batch" ||
          fail "fleet_run_items_held differs from fleet_run_item_is_held (holds=$bat_h verdicts=$bat_vd)"
      done
    done

    # --- batched records: the files fleet_record_write writes, byte for byte ---
    mkdir -p "$bat/rec-one" "$bat/rec-batch"
    bat_records() {
      printf '%s%s%s\n' "$1/a.yaml" "$us" '{"item":"a","reason":"x\n---\ny","n":12.0}'
      printf '%s%s%s\n' "$1/nested/dir/b.yaml" "$us" '{"item":"b: c","digest":"0755"}'
      printf '%s%s%s\n' "$1/a.yaml" "$us" '{"item":"a","second":true}'
      printf '%s%s%s\n' "$1/.dot.yaml" "$us" '{"yes":"no"}'
    }
    bat_records "$bat/rec-one" | while IFS="$us" read -r bat_path bat_json; do
      fleet_record_write "$bat_path" "$bat_json"
    done
    bat_records "$bat/rec-batch" | fleet_run_records_batch
    diff -r "$bat/rec-one" "$bat/rec-batch" >/dev/null ||
      fail "batched records differ from fleet_record_write's"
    [ "$(t_mode "$bat/rec-batch/a.yaml")" = 600 ] || fail "a batched record is not owner-only"
    [ -z "$(find "$bat/rec-batch" -name '.roundhouse.*')" ] ||
      fail "the batched writer left a staging directory behind"
    # A symlinked destination is refused exactly where the one-by-one writes
    # would have reached it: what precedes it lands, nothing after it does.
    mkdir -p "$bat/rec-link"
    ln -s "$bat/elsewhere" "$bat/rec-link/b.yaml"
    bat_link_rc=0
    {
      printf '%s%s%s\n' "$bat/rec-link/a.yaml" "$us" '{"a":1}'
      printf '%s%s%s\n' "$bat/rec-link/b.yaml" "$us" '{"b":1}'
      printf '%s%s%s\n' "$bat/rec-link/c.yaml" "$us" '{"c":1}'
    } | (fleet_run_records_batch) 2>/dev/null || bat_link_rc=$?
    [ "$bat_link_rc" -eq 64 ] || fail "a symlinked record destination was not refused (rc $bat_link_rc)"
    [ -f "$bat/rec-link/a.yaml" ] && [ ! -e "$bat/rec-link/c.yaml" ] && [ ! -e "$bat/elsewhere" ] ||
      fail "the symlink refusal did not land at the symlink's position"

    # --- the Homebrew snapshot only ever skips a provable no-op install ---
    mkdir -p "$bat/brewbin"
    cat >"$bat/brewbin/brew" <<'SH'
#!/bin/sh
case "$*" in
  'list --formula -1') printf 'jq\nwget\nnode@24\n' ;;
  'list --cask -1') printf 'firefox\n' ;;
  'outdated --json=v2')
    [ -z "${BAT_BREW_FAIL:-}" ] || exit 1
    printf '{"formulae":[{"name":"user/tap/wget"}],"casks":[]}\n' ;;
  *) exit 2 ;;
esac
SH
    chmod +x "$bat/brewbin/brew"
    (
      PATH="$bat/brewbin:$PATH"
      ! fleet_run_brew_current homebrew jq false || fail "a brew skip happened outside the run loop"
      fleet_run_apply_context_open "$bat/ctx" '{}' homebrew
      fleet_run_brew_current homebrew jq false || fail "an installed, current formula was not skipped"
      fleet_run_brew_current homebrew node@24 false || fail "an installed pinned formula was not skipped"
      ! fleet_run_brew_current homebrew wget false ||
        fail "a formula brew reports outdated (by its tap name) was skipped"
      fleet_run_brew_current homebrew firefox true || fail "an installed, current cask was not skipped"
      ! fleet_run_brew_current homebrew firefox false || fail "a cask was skipped as a formula"
      ! fleet_run_brew_current homebrew absent false || fail "an absent formula was skipped"
      ! fleet_run_brew_current homebrew user/tap/jq false || fail "a tap-qualified name was skipped"
      ! fleet_run_brew_current npm jq false || fail "a non-Homebrew install was skipped"
      fleet_run_apply_context_close
      BAT_BREW_FAIL=1
      export BAT_BREW_FAIL
      fleet_run_apply_context_open "$bat/ctx2" '{}' homebrew
      ! fleet_run_brew_current homebrew jq false ||
        fail "a failed outdated query still let an install be skipped"
      fleet_run_apply_context_close
    ) || exit 1

    # --- the sweep's one-awk predicate IS fleet_quote_is_secret, line by line ---
    # fleet_sweep_predicate_awk (lib/fleet-doctor.sh) is a twin of the shell
    # predicate. Over every class, both sides of every length and boundary
    # rule, and the 40-hex exemption shape: `S` (or `C`, which without a store
    # proves nothing) exactly when fleet_quote_is_secret says secret.
    bat_secret_rep() { printf "%${2}s" '' | tr ' ' "$1"; }
    {
      for bat_pfx in ghp_ gho_ ghu_ ghs_ ghr_ github_pat_ glpat- xoxb- xoxp-; do
        printf '%s%s\n' "$bat_pfx" "$(bat_secret_rep a 7)" "$bat_pfx" "$(bat_secret_rep a 8)"
        printf 'x%s%s\n' "$bat_pfx" "$(bat_secret_rep a 8)"
        printf -- '-%s%s\n' "$bat_pfx" "$(bat_secret_rep a 8)"
        printf ' %s%s-_9\n' "$bat_pfx" "$(bat_secret_rep Z 8)"
      done
      printf 'sk-%s\n' "$(bat_secret_rep a 15)" "$(bat_secret_rep a 16)" "$(bat_secret_rep 9 16)"
      printf 'xsk-%s\n_sk-%s\n' "$(bat_secret_rep a 16)" "$(bat_secret_rep a 16)"
      printf 'AKIA%s\n' "$(bat_secret_rep A 15)" "$(bat_secret_rep A 16)" "$(bat_secret_rep 7 16)"
      printf 'xAKIA%s\n AKIA%s\n' "$(bat_secret_rep A 16)" "$(bat_secret_rep a 16)"
      printf '%s\n' '-----BEGIN OPENSSH PRIVATE KEY-----' 'eyJ.x' 'eyJa.b.c' 'x eyJ.a.' 'eyJ..'
      for bat_len in 31 32 33 39 40 41 64; do
        bat_secret_rep a "$bat_len"; printf '\n'
        printf '%s1\n' "$(bat_secret_rep a $((bat_len - 1)))"
        printf '%sB\n' "$(bat_secret_rep a $((bat_len - 1)))"
        printf '%s9\n' "$(bat_secret_rep F $((bat_len - 1)))"
        printf '%s_\n' "$(bat_secret_rep 0 $((bat_len - 1)))"
        printf 'path/%s1/x\n' "$(bat_secret_rep c $((bat_len - 1)))"
        printf 'a-%s1-b\n' "$(bat_secret_rep d $((bat_len - 1)))"
      done
      printf '%s\n' 0123456789abcdef0123456789abcdef01234567 \
        '0123456789abcdef0123456789abcdef01234567 0123456789ABCDEF0123456789abcdef01234567' \
        'commit 0123456789abcdef0123456789abcdef01234567 and aB1aB1aB1aB1aB1aB1aB1aB1aB1aB1aB1aB1' \
        'roundhouse-intent: fast convergence' 'store.run/roster.7f3a2c9e1b04d55a' \
        kxrntvmqzuwstrpqwxrwprquoloswvxymn 'token ghr_ABCdef1234567890abcdef' \
        'the plugin update landed cleanly on mac-mini' '' ' ' 'é ghp_ü12345678'
    } >"$bat/secret-corpus"
    awk '{ printf "%d\t%s\n", NR, $0 }' "$bat/secret-corpus" |
      LC_ALL=C awk "$fleet_sweep_predicate_awk" | cut -f1 >"$bat/secret-awk"
    bat_n=0
    : >"$bat/secret-shell"
    while IFS= read -r bat_line; do
      bat_n=$((bat_n + 1))
      ! fleet_quote_is_secret "$bat_line" || printf '%s\n' "$bat_n" >>"$bat/secret-shell"
    done <"$bat/secret-corpus"
    [ "$(wc -l <"$bat/secret-shell")" -gt 40 ] || fail "the secret corpus exercised too few secrets"
    diff "$bat/secret-shell" "$bat/secret-awk" >"$bat/secret-diff" ||
      fail "the sweep's awk predicate disagrees with fleet_quote_is_secret on corpus lines: $(sed -n 's/^[<>] //p' "$bat/secret-diff" | while read -r n; do sed -n "${n}p" "$bat/secret-corpus"; done | head -5)"

    # --- the signature walk asks identity and class once per OWNER ---
    # fleet_run_signature_commit memoizes both answers on fleet_vcs_path_owner;
    # that is sound only while neither predicate looks at more of the path.
    printf '%s\n' vireo heron >"$bat/owner-hosts"
    for bat_owner_path in hosts/vireo.yaml applied/vireo.yaml findings/vireo/a.yaml \
      findings/vireo/b/c.yaml alerts/vireo/x.yaml journal/vireo/2026-01-01.yaml \
      hosts/heron.yaml applied/heron.yaml alerts/heron/y.yaml fleet.yaml \
      groups/canary.yaml os/macos.yaml definitions/jq.yaml definitions/node.yaml \
      proposals/a.yaml proposals/b/c.yaml joins/a.yaml joins/b.yaml trust/signers.yaml \
      checkpoints/x.yaml lineage/y.yaml README.md .gitignore; do
      bat_owner='?'
      ! fleet_vcs_path_owner "$bat_owner_path" >/dev/null 2>&1 || bat_owner=$fleet_vcs_owner_of
      for bat_principal in vireo@fleet.example.invalid heron@fleet.example.invalid unknown; do
        bat_identity=1
        fleet_vcs_path_identity_ok "$bat_owner_path" "$bat_principal" "$bat/owner-hosts" \
          2>/dev/null || bat_identity=0
        printf '%s %s identity %s\n' "$bat_owner" "$bat_principal" "$bat_identity"
      done
      for bat_class in durable ephemeral ''; do
        bat_allowed=1
        fleet_trust_class_allows "$bat_class" "$bat_owner_path" 2>/dev/null || bat_allowed=0
        printf '%s class:%s allows %s\n' "$bat_owner" "$bat_class" "$bat_allowed"
      done
    done >"$bat/owner-answers"
    # One answer per (owner, question): two paths with one owner never differ.
    [ "$(awk '{ k = $1 " " $2 " " $3 } !(k in a) { a[k] = $4; next } a[k] != $4 { print; bad = 1 }
      END { exit bad }' "$bat/owner-answers")" = "" ] ||
      fail "the identity or class rule answers differently for two paths with one owner; the per-owner memo in fleet_run_signature_commit is unsound"
    # …and an owner the PATH spells with the memo's own separators is never a
    # memo key: `alerts/*=1|y=1|w/…` must not plant an answer for `*`.
    for bat_forged in '*=1|y=1|w' '*=1|y' 'a|b' 'x=1' 'a*' '' 'a b'; do
      fleet_run_owner_memo_key "$bat_forged"
      [ -z "$fleet_run_memo_owner" ] ||
        fail "a forged owner '$bat_forged' became a memo key"
    done
    for bat_safe in '*' '+' '?' vireo mac-mini a.b_c@d; do
      fleet_run_owner_memo_key "$bat_safe"
      [ "$fleet_run_memo_owner" = "$bat_safe" ] ||
        fail "a plain owner '$bat_safe' was not memoized"
    done
  ) || exit 1
fi

if [ -n "$fleet_fixture_yq" ]; then
  printf 'records: queued outcomes are journaled on changes and daily, and the journal compacts\n'
  (
    set -eu
    PATH=$fleet_fixture_path
    export PATH
    # shellcheck source=/dev/null
    ROUNDHOUSE_LIB_ONLY=1 . "$cli"
    held="$tmp/held-retention"
    rm -rf "$held"
    mkdir -p "$held/store" "$held/store.run"
    ROUNDHOUSE_FLEET_STORE="$held/store"
    export ROUNDHOUSE_FLEET_STORE
    held_day1="$held/store/journal/vireo/2026-12-01.yaml"
    held_day2="$held/store/journal/vireo/2026-12-02.yaml"
    held_pass() {
      # held_pass AT ITEM DIGEST OUTCOME [REASON]... — one pass queues each
      # group of four-or-five fields given as separate words "item,digest,outcome,reason".
      held_at=$1
      shift
      fleet_run_batch_open "$held/batch"
      for held_entry in "$@"; do
        IFS=, read -r held_item held_digest held_outcome held_reason <<EOT
$held_entry
EOT
        fleet_run_journal_queue "$held/store" vireo "$held_item" "$held_digest" \
          "$held_outcome" "$held_at" ${held_reason:+"$held_reason"}
      done
      fleet_run_batch_close "$held/store" vireo
    }
    held_count() { yq -r "[.[] | select(.item == \"$2\" and .outcome == \"$3\")] | length" "$1"; }

    # Each repeatable outcome uses the last written tuple, independently of
    # other items. Exercise the filter directly in append order.
    for retention_outcome in held applied satisfied; do
      case $retention_outcome in applied) retention_other=satisfied ;; *) retention_other=applied ;; esac
      retention_state="$held/filter-state"
      rm -f "$retention_state"
      printf 'a%s01%s%s%s2026-12-01T00:00:00Z%s\n' \
        "$fleet_run_sep" "$fleet_run_sep" "$retention_outcome" "$fleet_run_sep" "$fleet_run_sep" \
        >"$retention_state"
      while read -r retention_digest retention_result retention_at; do
        printf 'a%s%s%s%s%s%s\n' "$fleet_run_sep" "$retention_digest" \
          "$fleet_run_sep" "$retention_result" "$fleet_run_sep" "$retention_at"
      done >"$held/filter-queue" <<EOF
01 $retention_outcome 2026-12-01T00:10:00Z
1 $retention_outcome 2026-12-01T00:20:00Z
1 $retention_other 2026-12-01T00:30:00Z
1 $retention_outcome 2026-12-01T00:40:00Z
1 $retention_outcome 2026-12-02T00:00:00Z
1 $retention_outcome 2026-12-02T00:10:00Z
1 reverted 2026-12-02T00:20:00Z
1 reverted 2026-12-02T00:30:00Z
1 $retention_outcome 2026-12-02T00:40:00Z
EOF
      fleet_journal_state_filter "$retention_state" "$held/filter-queue" \
        "$held/filter-kept" "$held/filter-next"
      sed -n '2,5p;7,9p' "$held/filter-queue" >"$held/filter-expected"
      cmp -s "$held/filter-kept" "$held/filter-expected" ||
        fail "the journal filter kept the wrong transitions for $retention_outcome"
      [ "$(cut -d "$fleet_run_sep" -f 4 "$held/filter-next")" = 2026-12-02T00:40:00Z ] ||
        fail "the journal filter lost the latest written $retention_outcome"
    done

    # --- an unchanged hold writes nothing, a changed one writes one ---
    printf 'legacy state\n' >"$held/store.run/held-journaled"
    held_pass 2026-12-01T10:00:00Z a,d1,held,canary b,d1,held,verdict
    [ "$(yq -r 'length' "$held_day1")" -eq 2 ] || fail "the first pass did not journal both holds"
    [ -f "$held/store.run/journal-state" ] && [ ! -e "$held/store.run/held-journaled" ] ||
      fail "the journal filter did not replace the old host-local state"
    held_sum=$(shasum <"$held_day1")
    held_pass 2026-12-01T10:20:00Z a,d1,held,canary b,d1,held,verdict
    held_pass 2026-12-01T10:40:00Z a,d1,held,canary b,d1,held,verdict
    [ "$(shasum <"$held_day1")" = "$held_sum" ] ||
      fail "an unchanged hold wrote a record on a later pass"
    held_pass 2026-12-01T11:00:00Z a,d2,held,canary b,d1,held,verdict
    [ "$(held_count "$held_day1" a held)" -eq 2 ] && [ "$(held_count "$held_day1" b held)" -eq 1 ] ||
      fail "a changed digest did not write exactly its own record"
    held_pass 2026-12-01T11:20:00Z a,d2,held,canary b,d1,held,integrity
    [ "$(held_count "$held_day1" b held)" -eq 2 ] || fail "a changed reason did not write a record"
    # The record is what it always was: nothing but item, digest, outcome, at.
    [ "$(yq -r '[.[] | keys | sort | join(",")] | unique | join(";")' "$held_day1")" = "at,digest,item,outcome" ] ||
      fail "a held record carries a field it never had"

    # --- any other outcome ends the hold: the next held is a change again ---
    held_pass 2026-12-01T12:00:00Z a,d2,applied b,d1,held,integrity
    held_pass 2026-12-01T12:20:00Z a,d2,held,canary b,d1,held,integrity
    [ "$(held_count "$held_day1" a held)" -eq 3 ] && [ "$(held_count "$held_day1" b held)" -eq 2 ] ||
      fail "a hold after an applied was dropped as a repeat, or an unchanged one was written"
    fleet_journal_append "$held/store" vireo \
      '{"item":"b","digest":"d1","outcome":"applied","at":"2026-12-01T12:40:00Z"}'
    held_pass 2026-12-01T13:00:00Z b,d1,held,integrity
    [ "$(held_count "$held_day1" b held)" -eq 3 ] ||
      fail "a hold after a directly appended applied was dropped as a repeat"
    fleet_journal_append "$held/store" vireo \
      '{"item":"b","digest":"d1","outcome":"held","at":"2026-12-01T13:10:00Z"}'
    held_pass 2026-12-01T13:20:00Z a,d2,held,canary b,d1,held,integrity
    [ "$(held_count "$held_day1" a held)" -eq 3 ] && [ "$(held_count "$held_day1" b held)" -eq 5 ] ||
      fail "a directly appended hold did not clear just its own cache entry"

    # --- the heartbeat: the first hold of each day is written ---
    held_pass 2026-12-02T00:10:00Z a,d2,held,canary b,d1,held,integrity
    held_pass 2026-12-02T00:30:00Z a,d2,held,canary b,d1,held,integrity
    [ "$(yq -r 'length' "$held_day2")" -eq 2 ] ||
      fail "the daily heartbeat did not write one record per held item, once"
    held_pass 2026-12-02T23:50:00Z a,d2,held,canary b,d1,held,integrity
    [ "$(yq -r 'length' "$held_day2")" -eq 2 ] || fail "a third pass the same day wrote again"

    # --- losing the state costs one record per held item, never a missing one ---
    rm -f "$held/store.run/journal-state"
    held_pass 2026-12-02T23:55:00Z a,d2,held,canary b,d1,held,integrity
    [ "$(yq -r 'length' "$held_day2")" -eq 4 ] || fail "a lost hold state did not rewrite the holds once"
    held_pass 2026-12-02T23:58:00Z a,d2,held,canary b,d1,held,integrity
    [ "$(yq -r 'length' "$held_day2")" -eq 4 ] || fail "the hold state was not rebuilt"
    printf 'corrupt state\n' >>"$held/store.run/journal-state"
    held_pass 2026-12-02T23:59:00Z a,d2,held,canary b,d1,held,integrity
    [ "$(yq -r 'length' "$held_day2")" -eq 6 ] ||
      fail "a corrupt journal state did not write all queued rows"

    # --- compaction: dry run by default, and the journal reads the same ---
    old="$held/old"
    mkdir -p "$old/journal/oldhost" "$old/journal/peer"
    cat >"$old/journal/oldhost/2026-11-01.yaml" <<'YAML'
- {item: plugins.p, digest: d1, outcome: held, at: "2026-11-01T00:00:00Z"}
- {item: plugins.p, digest: d1, outcome: held, at: "2026-11-01T00:20:00Z"}
- {item: plugins.p, digest: d1, outcome: applied, at: "2026-11-01T02:00:00Z"}
- {item: plugins.q, digest: q1, outcome: applied, at: "2026-11-01T02:00:00Z"}
- {item: plugins.p, digest: d1, outcome: applied, at: "2026-11-01T02:10:00Z"}
- {item: plugins.p, digest: d1, outcome: applied, at: "2026-11-01T02:20:00Z", detail: fixture}
- {item: plugins.p, digest: d1, outcome: applied, at: "2026-11-01T02:30:00Z", detail: fixture}
- {item: plugins.t, digest: t1, outcome: satisfied, at: "2026-11-01T02:40:00Z"}
- {item: plugins.t, digest: t1, outcome: satisfied, at: "2026-11-01T02:45:00Z"}
- {item: plugins.t, digest: t1, outcome: satisfied, at: "2026-11-01T02:50:00Z"}
- {item: plugins.r, digest: r1, outcome: held, at: "2026-11-01T03:00:00Z"}
- {item: plugins.r, digest: r2, outcome: held, at: "2026-11-01T03:20:00Z"}
- {item: plugins.e, digest: a, outcome: applied, at: "2026-11-01T08:00:00Z"}
- {item: plugins.e, digest: a, outcome: applied, at: "2026-11-01T08:30:00Z"}
- {item: plugins.q, digest: q1, outcome: held, at: "2026-11-01T09:00:00Z"}
- {item: plugins.q, digest: q1, outcome: held, at: "2026-11-01T09:30:00Z"}
- {item: plugins.q, digest: q1, outcome: held, at: "2026-11-01T11:00:00Z"}
- {item: plugins.q, digest: q1, outcome: applied, at: "2026-11-01T10:00:00Z"}
- {item: plugins.e, digest: a, outcome: applied, at: "2026-11-01T10:00:00Z"}
- {outcome: alive, at: "2026-11-01T13:00:00Z"}
YAML
    cat >"$old/journal/oldhost/2026-11-02.yaml" <<'YAML'
- {item: plugins.r, digest: r2, outcome: held, at: "2026-11-02T00:00:00Z"}
- {item: plugins.r, digest: r2, outcome: held, at: "2026-11-02T00:10:00Z"}
- {item: plugins.r, digest: r2, outcome: held, at: "2026-11-02T00:20:00Z"}
- {item: plugins.s, digest: s1, outcome: held, identity: x, at: "2026-11-02T00:20:00Z"}
- {item: plugins.s, digest: s1, outcome: held, identity: x, at: "2026-11-02T00:40:00Z"}
- {item: plugins.s, digest: s1, outcome: held, at: "2026-11-02T00:50:00Z"}
- {item: plugins.s, digest: s1, outcome: held, at: "2026-11-02T01:00:00Z"}
- {outcome: alive, at: "2026-11-02T05:00:00Z"}
YAML
    cat >"$old/journal/peer/2026-11-01.yaml" <<'YAML'
- {item: plugins.e, digest: b, outcome: applied, at: "2026-11-01T09:00:00Z"}
YAML
    old_peer_sum=$(shasum <"$old/journal/peer/2026-11-01.yaml")
    printf '%s\n' oldhost peer >"$old/hosts"
    fleet_journal_entries "$old" oldhost | jq -Sc '
      select(.at != "2026-11-01T02:45:00Z" and .at != "2026-11-01T08:30:00Z" and
        .at != "2026-11-01T09:30:00Z" and .at != "2026-11-02T00:10:00Z")' >"$held/compact-expected"
    old_rule5_side() {
      jq -cn --arg value "$1" --arg at "$(fleet_run_journal_at "$old" plugins.e "$1" "$old/hosts")" \
        '{grounded:{value:$value,journal_at:$at},asserted:{session:"scheduled/agent"}}'
    }
    old_rule5() {
      fleet_run_evidence plugins.e 1500 "$(old_rule5_side a)" "$(old_rule5_side b)" |
        fleet_resolve_decide | jq -r '"\(.verdict) \(.rule)"'
    }
    [ "$(old_rule5)" = 'mine 5' ] || fail "the later observation did not win Rule 5 before compaction"
    # A 10:00 application appended after the 11:00 withdrawal must still hold.
    old_gates() {
      for old_probe in "plugins.p d1" "plugins.q q1"; do
        # shellcheck disable=SC2086 # item and digest
        if fleet_canary_gate "$old" $old_probe 1 2026-11-01T13:00:00Z oldhost; then printf 'pass '; else printf 'hold '; fi
      done
    }
    old_gate_before=$(old_gates)
    [ "$old_gate_before" = 'pass hold ' ] || fail "the compaction fixture does not exercise the canary gate: $old_gate_before"
    printf 'cached outcome\n' >"$held/store.run/journal-state"
    old_sum=$(cat "$old"/journal/*/*.yaml | shasum)
    old_dry=$(fleet_journal_compact "$old" oldhost) || fail "the compaction dry run failed"
    [ "$(cat "$old"/journal/*/*.yaml | shasum)" = "$old_sum" ] ||
      fail "the compaction dry run changed the journal"
    [ "$(cat "$held/store.run/journal-state")" = 'cached outcome' ] ||
      fail "the compaction dry run changed the journal cache"
    case $old_dry in
      *'dry run, nothing changed'*'journal/oldhost: 4 of 28 records are repeats of an unchanged outcome (held 2, applied 1, satisfied 1); 2 day files rewritten'*) ;;
      *) fail "the compaction dry run did not report what it would drop: $old_dry" ;;
    esac
    case $old_dry in *' saved'*) ;; *) fail "the compaction dry run did not report the bytes saved" ;; esac
    # A day file that does not parse stops it before anything is written.
    printf -- '- {item: plugins.t, outcome: held, at: "2026-11-03T00:00:00Z"\n' \
      >"$old/journal/oldhost/2026-11-03.yaml"
    ! fleet_journal_compact "$old" oldhost --apply >/dev/null 2>&1 ||
      fail "compaction proceeded over an unreadable day file"
    rm -f "$old/journal/oldhost/2026-11-03.yaml"
    [ "$(cat "$old"/journal/*/*.yaml | shasum)" = "$old_sum" ] ||
      fail "an unreadable day file changed the journal"
    fleet_journal_compact "$old" oldhost --apply >/dev/null || fail "compaction failed"
    [ ! -e "$held/store.run/journal-state" ] || fail "compaction kept a stale journal cache"
    fleet_journal_entries "$old" oldhost | jq -Sc . >"$held/compact-actual"
    cmp -s "$held/compact-expected" "$held/compact-actual" ||
      fail "compaction changed append order or dropped more than the interior records"
    [ "$(old_rule5)" = 'mine 5' ] || fail "compaction changed the winner of Rule 5"
    [ "$(old_gates)" = "$old_gate_before" ] || fail "compaction changed the canary gate's answer"
    [ "$(shasum <"$old/journal/peer/2026-11-01.yaml")" = "$old_peer_sum" ] ||
      fail "compaction touched another host's journal"
    case $(fleet_journal_compact "$old" oldhost) in
      *'journal/oldhost: 0 of 24 records'*) ;;
      *) fail "a second compaction found more to drop" ;;
    esac
  ) || exit 1
fi
