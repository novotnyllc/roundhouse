# roundhouse — the controller side of the local privilege lane.
#
# Every Linux and WSL host is lane-capable by default: after one OS approval
# per host (`roundhouse privilege-enroll HOST`), privileged apt work reaches
# the host's root side through an owner-only queue over the host's ordinary
# transport (local shell or SSH as the user). No CA, no certificates, no
# dedicated request account. macOS and native Windows report `unsupported`
# in this version: their lanes are designed in the spec and arrive in a
# follow-up. Design: docs/specs/2026-10-01-hands-off-privilege-lane.md.
#
# Sourced by scripts/roundhouse; carries definitions only.
# shellcheck shell=bash

lane_actions_for_platform() {
  # The actions a sealed lane plan may carry: the apt catalog on linux and
  # wsl, nothing anywhere else in this version (the helper's own catalog is
  # the same list; section 16 checks they agree).
  case $1 in
    linux | wsl) printf '%s\n' apt.update-metadata.v1 apt.upgrade-package.v1 \
      apt.install-package-version.v1 apt.autoremove.v1 lane.probe.v1 ;;
    *) return 1 ;;
  esac
}
lane_platform_note() {
  # lane_platform_note PLATFORM -> why a platform has no lane in this version.
  case $1 in
    macos | windows) printf 'the privilege lane covers linux and wsl in this version; %s follows in a later release' "$1" ;;
    *) printf 'the machine is absent from inventory or on an unsupported platform' ;;
  esac
}

# lane_host_local=true makes every lane function treat TARGET as this host's
# own helper after checking local policy: the scheduled run on a host
# seals and applies against itself. It is set in exactly one place,
# lane_host_apply, and only inside that function's subshell — that scoping
# is what keeps it from leaking into any other command. Never export it.
lane_host_local=false

# lane_route TARGET -> legacy | local | disabled | unsupported. The legacy
# CA/SFTP lane is selected only by an explicit `automation_transport`.
lane_route() {
  if [ "$lane_host_local" = true ]; then printf 'local\n'; return; fi
  jq -r --arg target "$1" '
    .machines[$target] as $m |
    if $m == null then "unsupported"
    elif ($m.privilege_broker.automation_transport // null) != null then "legacy"
    elif ($m.privilege_lane // "enabled") == "disabled" then "disabled"
    elif ($m.platform | IN("linux","wsl")) then "local"
    else "unsupported" end' "$(config_path)"
}

# A host may run without a controller inventory. A present inventory still
# owns the opt-out, even when the scheduler got its managers from the store.
lane_inventory_absent() {
  local path
  [ -z "${ROUNDHOUSE_CONFIG:-}" ] || return 1
  path=$(config_path) || return 1
  [ ! -e "$path" ] && [ ! -L "$path" ] || return 1
  # An unsearchable parent also makes -e and -L fail. Require a reachable
  # ancestor of the missing default path before treating it as optional.
  while [ ! -e "$path" ] && [ ! -L "$path" ]; do
    case $path in
      /*) path=${path%/*}; path=${path:-/} ;;
      */*) path=${path%/*} ;;
      *) path=. ;;
    esac
  done
  [ -d "$path" ] && [ -x "$path" ]
}
lane_scheduled_route() (
  lane_host_local=false
  if lane_inventory_absent; then printf 'local\n'; exit; fi
  config=$(config_path)
  if [ ! -f "$config" ] || [ ! -r "$config" ] || ! (check_mutation_config) >/dev/null 2>&1; then
    printf 'invalid_config\n'; exit
  fi
  lane_route "$1"
)

# lane_transport TARGET -> "local" | "ssh ALIAS" | "unavailable REASON".
lane_transport() {
  if [ "$lane_host_local" = true ]; then printf 'local\n'; return; fi
  lane_platform=$(jq -r --arg target "$1" '.machines[$target].platform // empty' "$(config_path)")
  lane_kind=$(jq -r --arg target "$1" '.machines[$target].transport // empty' "$(config_path)")
  case $lane_platform:$lane_kind in
    macos:* | windows:*) printf 'unavailable unsupported_platform\n' ;;
    *:local) printf 'local\n' ;;
    *:ssh)
      lane_alias=$(fleet_ssh_destination "$1") || { printf 'unavailable invalid_ssh_alias\n'; return; }
      printf 'ssh %s\n' "$lane_alias"
      ;;
    *) printf 'unavailable unsupported_transport\n' ;;
  esac
}

# Only a scheduled host without a default inventory can supply its own
# endpoint. Pin its native identity too, so recovery checks the same login.
lane_endpoint() {
  local host user
  if [ "$lane_host_local" = true ] && lane_inventory_absent; then
    host=$(hostname) && user=$(id -un) || return 1
    printf '%s|%s\n' "$host" "$user"
  else
    jq -er --arg t "$1" '.machines[$t] |
      select((.expected_hostname | length) > 0 and (.expected_user | length) > 0) |
      [.expected_hostname,.expected_user] | join("|")' "$(config_path)"
  fi
}

# Resolve through the current inventory, but never follow a reassigned
# transport or endpoint. The transport we return is the one we checked.
lane_bound_transport() {
  local target tr endpoint
  target=$(jq -er .target "$1") || return 1
  tr=$(lane_transport "$target") && endpoint=$(lane_endpoint "$target") || return 1
  case $tr in local|ssh\ *) ;; *) return 1 ;; esac
  jq -e --arg tr "$tr" --arg endpoint "$endpoint" '.lane_binding |
    .transport == $tr and .endpoint == $endpoint' "$1" >/dev/null || return 1
  printf '%s\n' "$tr"
}

# lane_remote_sh TRANSPORT SCRIPT: run SCRIPT with /bin/sh on the target.
# stdin and stdout pass through; the return status is the script's.
lane_remote_sh() {
  case $1 in
    local) sh -c "$2" ;;
    ssh\ *) ssh_run "${1#* }" "$2" ;;
    *) return 69 ;;
  esac
}

# The command the TARGET runs for one lane verb. Hosts resolve the installed
# plugin's helper through the `roundhouse` launcher on their PATH; the local
# host uses this checkout's copy.
lane_posix_helper_script() {
  # lane_posix_helper_script TRANSPORT -> shell text that sets $lane_helper.
  case $1 in
    local) printf 'lane_helper=%s\n' "$(lane_quote "$script_dir/privilege-lane-posix")" ;;
    *) printf '%s\n' 'lane_helper=$(roundhouse privilege-lane-path 2>/dev/null) || { printf "privilege-lane: roundhouse is not on the remote PATH\n" >&2; exit 69; }' ;;
  esac
}
lane_quote() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }
# lane_status_raw TARGET OUTPUT TRANSPORT: the host's own `lane-status|1` record into
# OUTPUT. Prints nothing; the return status is the host's.
lane_status_raw() {
  local lane_target=$1 lane_out=$2 lane_tr=$3 lane_script lane_rc
  case $lane_tr in
    unavailable\ *)
      printf '%s\n' 'lane-status|1' "state|${lane_tr#* }" "platform|$(jq -r --arg t "$lane_target" '.machines[$t].platform' "$(config_path)")" \
        'host-id|-' 'owner-uid|-' 'owner-name|-' 'lane-version|-' 'lane-sha256|-' 'plugin-root|-' \
        "detail|${lane_tr#* }" 'next-command|-' 'end-status|' >"$lane_out"
      return 75
      ;;
    *) lane_script="$(lane_posix_helper_script "$lane_tr"); exec \"\$lane_helper\" status" ;;
  esac
  lane_rc=0
  lane_remote_sh "$lane_tr" "$lane_script" </dev/null >"$lane_out" 2>"$lane_out.err" || lane_rc=$?
  if ! lane_record_valid "$lane_out" lane-status "$lane_rc"; then
    printf '%s\n' 'lane-status|1' 'state|unreachable' 'platform|-' 'host-id|-' 'owner-uid|-' 'owner-name|-' \
      'lane-version|-' 'lane-sha256|-' 'plugin-root|-' \
      "detail|$(tr '\n' ' ' <"$lane_out.err" | cut -c1-300 | tr -d '|')" 'next-command|-' 'end-status|' >"$lane_out"
    rm -f "$lane_out.err"
    return 70
  fi
  rm -f "$lane_out.err"
  return "$lane_rc"
}
lane_record_valid() {
  # lane_record_valid FILE HEADER: printable ASCII, LF-terminated, bounded,
  # the expected header and an `end-…|` trailer.
  [ -s "$1" ] && [ "$(wc -c <"$1")" -le 16384 ] || return 1
  [ "$(LC_ALL=C tr -d '\012\040-\176' <"$1" | wc -c)" -eq 0 ] || return 1
  [ "$(sed -n 1p "$1")" = "$2|1" ] || return 1
  case $2 in
    lane-status|lane-enrollment) ;;
    *) tail -n 1 "$1" | grep -Eq '^(end-[a-z-]+\||result-sha256\|(-|[0-9a-f]{64}))$'; return ;;
  esac
  # Check order and cardinality before taking any field by name. Enrollment
  # refusals from the SSH guard have no platform or installed identity.
  jq -Rse --argjson rc "${3:-0}" '
    def identity:
      (.platform | IN("linux","wsl")) and
      (.["host-id"] | test("^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")) and
      (.["owner-uid"] | test("^(0|[1-9][0-9]{0,18})$")) and
      (.["owner-name"] | test("^[A-Za-z0-9_][A-Za-z0-9._-]{0,63}$")) and
      (.["lane-version"] | test("^[0-9]{1,6}\\.[0-9]{1,6}\\.[0-9]{1,6}$")) and
      (.["lane-sha256"] | test("^[0-9a-f]{64}$")) and
      (.["plugin-root"] | . == "-" or (test("^/[A-Za-z0-9._/@-]+$") and (split("/") | index("..") == null)));
    split("\n") as $lines | ($lines[:-1] | map(split("|"))) as $rows |
    ($rows | map(.[0])) as $keys |
    ($rows | map({key:.[0],value:.[1]}) | from_entries) as $r |
    $lines[-1] == "" and all($rows[]; length == 2) and
    ($r | if has("lane-status") then
      $keys == ["lane-status","state","platform","host-id","owner-uid","owner-name","lane-version",
        "lane-sha256","plugin-root","detail","next-command","end-status"] and .["end-status"] == "" and
      ([.state,$rc] | IN(["ready",0],["drifted",74],["unsupported",69],["needs_one_time_approval",75])) and
      (.state != "ready" or (identity and .detail == "-" and .["next-command"] == "-"))
    elif .state == "enrolled" then
      $keys == ["lane-enrollment","state","reason","platform","host-id","owner-uid","owner-name","lane-version",
        "lane-sha256","plugin-root","canary","end-enrollment"] and .["end-enrollment"] == "" and
      identity and .reason == "one_time_approval_complete" and
      (.canary | test("^dispatch-grant,negative-argument:(isolated|broad-sudo-present),probe-completed$"))
    else
      ($keys | IN(["lane-enrollment","state","reason","end-enrollment"],
                  ["lane-enrollment","state","reason","platform","end-enrollment"])) and
      .["end-enrollment"] == "" and (.state | IN("failed","needs_one_time_approval")) and
      (.reason | test("^[a-z0-9_]+$"))
    end)' "$1" >/dev/null 2>&1
}
lane_field() {
  # lane_field FILE NAME -> value of the first `NAME|value` line, or `-`.
  lane_value=$(awk -F '|' -v name="$2" '$1 == name { print substr($0, length(name) + 2); exit }' "$1")
  printf '%s\n' "${lane_value:--}"
}

# lane_status_command TARGET OUTPUT: JSON status for the controller and the
# skills. States: ready, needs_one_time_approval, disabled, legacy,
# unsupported, drifted, unreachable.
lane_status_command() (
  target=$1
  output=$2
  require_jq
  [ "$lane_host_local" = true ] || validate_config_file
  route=$(lane_route "$target")
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/roundhouse-lane-status.XXXXXX")
  trap 'rm -rf "$tmp"' EXIT HUP INT TERM
  platform=-
  [ "$lane_host_local" = true ] || platform=$(jq -r --arg t "$target" '.machines[$t].platform // "-"' "$(config_path)")
  tr=$(lane_transport "$target")
  state=$route
  detail=-
  raw=$tmp/status
  : >"$raw"
  case $route in
    local)
      lane_status_raw "$target" "$raw" "$tr" || :
      state=$(lane_field "$raw" state)
      detail=$(lane_field "$raw" detail)
      # The host's own report wins when config has no platform for it.
      [ "$platform" != - ] || platform=$(lane_field "$raw" platform)
      # An alias that resolves to a host enrolled under another name would
      # run the operation on that other host: drift, never ready.
      if [ "$(lane_field "$raw" host-id)" != - ] && [ "$(lane_field "$raw" host-id)" != "$target" ]; then
        state=drifted
        detail="the host is enrolled as $(lane_field "$raw" host-id), not $target; the transport resolves to another machine"
      fi
      ;;
    legacy) detail='an explicit privilege_broker.automation_transport route is configured; the local lane is not used' ;;
    disabled) detail='privilege_lane is disabled for this machine' ;;
    *) detail=$(lane_platform_note "$platform") ;;
  esac
  next=-
  case $state in
    needs_one_time_approval | drifted) next="roundhouse privilege-enroll $target" ;;
  esac
  jq -S -n --arg target "$target" --arg platform "$platform" --arg route "$route" \
    --arg transport "$tr" --arg state "$state" --arg detail "$detail" \
    --arg next "$next" --arg host_id "$(lane_field "$raw" host-id)" \
    --arg owner "$(lane_field "$raw" owner-uid)" \
    --arg version "$(lane_field "$raw" lane-version)" --arg sha "$(lane_field "$raw" lane-sha256)" \
    --arg actions "$(lane_actions_for_platform "$platform" 2>/dev/null | tr '\n' ' ')" '
    {schema:"roundhouse.privilege-lane-status",schema_version:1,target:$target,platform:$platform,
     route:$route,transport:$transport,state:$state,detail:$detail,next_command:$next,
     host_id:$host_id,owner:$owner,lane_version:$version,lane_sha256:$sha,
     actions:($actions | split(" ") | map(select(length > 0)))}' >"$tmp/status.json"
  safe_output "$tmp/status.json" "$output"
  trap - EXIT HUP INT TERM
  rm -rf "$tmp"
  case $state in
    ready) exit 0 ;;
    needs_one_time_approval | disabled | legacy) exit 75 ;;
    unsupported) exit 69 ;;
    *) exit 74 ;;
  esac
)

# lane_readiness_snapshot TARGET OUTPUT: the lane's state as an inventory
# snapshot carrying one privilege_broker/readiness record, so
# `privilege-status` keeps its file format for lane hosts.
lane_readiness_snapshot() (
  target=$1
  output=$2
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/roundhouse-lane-readiness.XXXXXX")
  trap 'rm -rf "$tmp"' EXIT HUP INT TERM
  endpoint=$(lane_endpoint "$target" 2>/dev/null) || endpoint=-
  lane_status_command "$target" "$tmp/status.json" >/dev/null 2>&1 || :
  observed=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  jq -c --arg schema "$schema" --argjson schema_version "$schema_version" \
    --arg endpoint "$endpoint" --arg snapshot_id "lane-$(date -u +%Y%m%dT%H%M%SZ)-$$" --arg observed "$observed" '
    . as $s |
    {schema:$schema,schema_version:$schema_version,snapshot_id:$snapshot_id,host_id:$s.target,
     kind:"privilege_broker",id:"readiness",observed_at:$observed,
     status:(if $s.state == "ready" then "present" elif $s.state == "unreachable" then "unavailable" else "partial" end),
     confidence:"high",
     data:{lifecycle_status:$s.state,transport:"local-lane",platform_adapter:"local-privilege-lane-v1",
       broker_ready:($s.state == "ready"),action_context_ready:($s.state == "ready"),
       platform:$s.platform,route:$s.route,lane_version:$s.lane_version,lane_sha256:$s.lane_sha256,
       host_id:$s.host_id,owner:$s.owner,actions:$s.actions,
       lane_transport:$s.transport,lane_endpoint:$endpoint,
       detail:$s.detail,next_command:$s.next_command},
     evidence:[{source:"privilege-lane",method:"status"}],errors:[]}' "$tmp/status.json" >"$tmp/readiness.jsonl"
  validate_file "$tmp/readiness.jsonl"
  safe_output "$tmp/readiness.jsonl" "$output"
  trap - EXIT HUP INT TERM
  rm -rf "$tmp"
)

# privilege_enroll_command TARGET: the one approval. Never asks for, relays or
# stores a password; without a terminal it reports the exact command instead.
privilege_enroll_command() (
  target=$1
  require_jq
  check_mutation_config || exit $?
  route=$(lane_route "$target")
  case $route in
    local) ;;
    legacy)
      printf 'roundhouse: %s configures the legacy privilege_broker.automation_transport route; remove it to use the hands-off lane\n' "$target" >&2
      exit 69
      ;;
    disabled) printf 'roundhouse: privilege_lane is disabled for %s\n' "$target" >&2; exit 69 ;;
    *)
      printf 'roundhouse: %s: %s\n' "$target" \
        "$(lane_platform_note "$(jq -r --arg t "$target" '.machines[$t].platform // "-"' "$(config_path)")")" >&2
      exit 69
      ;;
  esac
  tr=$(lane_transport "$target")
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/roundhouse-lane-enroll.XXXXXX")
  trap 'rm -rf "$tmp"' EXIT HUP INT TERM
  case $tr in
    unavailable\ *)
      lane_report_pending "$target" "${tr#* }" "${tr#* }"
      exit 75
      ;;
    local)
      lane_enroll_identity_check "$target" "$tr" || exit $?
      if fleet_test_hook "${ROUNDHOUSE_LANE_ENROLL_COMMAND:-}"; then
        sh -c "$ROUNDHOUSE_LANE_ENROLL_COMMAND" "lane-enroll" "$target" >"$tmp/out" 2>"$tmp/err" || rc=$?
      elif [ -t 0 ] && [ -t 1 ]; then
        /usr/bin/sudo -p "Roundhouse one-time approval for $target (your sudo password): " \
          "$script_dir/privilege-lane-posix" enroll --host-id "$target" --owner "$lane_eic_expected_user" \
          >"$tmp/out" 2>"$tmp/err" || rc=$?
      else
        lane_report_pending "$target" needs_one_time_approval \
          "run from a terminal: roundhouse privilege-enroll $target (one sudo password prompt)"
        exit 75
      fi
      lane_report_enrollment "$target" "$tmp/out" "$tmp/err" "${rc:-0}"
      ;;
    ssh\ *)
      alias=${tr#* }
      lane_enroll_identity_check "$target" "$tr" || exit $?
      if fleet_test_hook "${ROUNDHOUSE_LANE_ENROLL_COMMAND:-}"; then
        sh -c "$ROUNDHOUSE_LANE_ENROLL_COMMAND" "lane-enroll" "$target" >"$tmp/out" 2>"$tmp/err" || rc=$?
      elif [ -t 0 ] && [ -t 1 ]; then
        # The remote half is constant text run by the login shell, exactly
        # as ssh_run does it, so the launcher's ~/.local/bin is on PATH and
        # `roundhouse privilege-lane-path` resolves. -t forwards the
        # terminal for sudo's prompt, which sudo prints on the pty — that
        # is ssh's stdout — so the output is copied to stderr for the owner
        # and kept for the record; lane_report_enrollment cuts the record
        # out from its header line. $target matches ^[A-Za-z0-9._-]+$.
        lane_enroll_program=$(lane_enroll_ssh_program "$target" "$lane_eic_expected_host" "$lane_eic_expected_user")
        ssh -t -o BatchMode=no -o RequestTTY=yes -o RemoteCommand=none -o ConnectTimeout=10 "$alias" \
          "if [ -z \"\${SHELL:-}\" ] || [ ! -x \"\$SHELL\" ]; then printf 'roundhouse: configured login shell is unavailable\\n' >&2; exit 69; fi; exec \"\$SHELL\" -lc $(lane_quote "$lane_enroll_program")" \
          2>"$tmp/err" | tee "$tmp/out" >&2 && rc=${PIPESTATUS[0]} || rc=${PIPESTATUS[0]}
      else
        lane_report_pending "$target" needs_one_time_approval \
          "run from a terminal: roundhouse privilege-enroll $target (one sudo password prompt over ssh $alias)"
        exit 75
      fi
      lane_report_enrollment "$target" "$tmp/out" "$tmp/err" "${rc:-0}"
      ;;
  esac
)
lane_enroll_ssh_program() {
  # Repeat the check inside the session that would actually prompt for sudo.
  cat <<EOF
if ! lane_host=\$(hostname) || ! lane_user=\$(id -un) ||
   [ "\$lane_host" != $(lane_quote "$2") ] || [ "\$lane_user" != $(lane_quote "$3") ]; then
  printf '%s\n' 'lane-enrollment|1' 'state|failed' 'reason|identity_mismatch' 'end-enrollment|'
  exit 65
fi
lane_helper=\$(roundhouse privilege-lane-path) || exit 69
if ! capability=\$("\$lane_helper" request --check-binding) || [ "\$capability" != 'lane-binding|2' ]; then
  printf '%s\n' 'lane-enrollment|1' 'state|failed' 'reason|helper_upgrade_required' 'end-enrollment|'
  exit 69
fi
sudo -p $(lane_quote "Roundhouse one-time approval for $1 (your sudo password): ") "\$lane_helper" enroll --host-id $(lane_quote "$1") --owner $(lane_quote "$3")
EOF
}
lane_enroll_identity_check() {
  # lane_enroll_identity_check TARGET TRANSPORT: the host at the other end
  # of the transport must answer as the configured expected_hostname and
  # expected_user before anything is enrolled under TARGET's name. The
  # identity record is written from the controller's --host-id, so an alias
  # that lands on the wrong machine would otherwise enroll that machine as
  # TARGET and every later status check would agree with it. Status 0 when
  # the identity matches; otherwise the failed enrollment record and 65.
  lane_eic_expected_host=$(jq -r --arg t "$1" '.machines[$t].expected_hostname // empty' "$(config_path)")
  lane_eic_expected_user=$(jq -r --arg t "$1" '.machines[$t].expected_user // empty' "$(config_path)")
  lane_eic_reason=
  if [ -z "$lane_eic_expected_host" ] || [ -z "$lane_eic_expected_user" ]; then
    lane_eic_reason=identity_unverifiable
    lane_eic_detail="config.json has no expected_hostname/expected_user for $1; set both before enrolling"
  else
    lane_eic_answer=$(lane_remote_sh "$2" 'hostname && id -un' </dev/null 2>/dev/null) || lane_eic_answer=
    lane_eic_host=$(sed -n 1p <<<"$lane_eic_answer")
    lane_eic_user=$(sed -n 2p <<<"$lane_eic_answer")
    if [ -z "$lane_eic_host" ] || [ -z "$lane_eic_user" ]; then
      lane_eic_reason=identity_unverifiable
      lane_eic_detail="$2 did not answer the identity probe"
    elif [ "$lane_eic_answer" != "$(printf '%s\n%s' "$lane_eic_expected_host" "$lane_eic_expected_user")" ]; then
      lane_eic_reason=identity_mismatch
      lane_eic_detail="$2 answers as $lane_eic_user@$lane_eic_host; config expects $lane_eic_expected_user@$lane_eic_expected_host"
    fi
  fi
  [ -n "$lane_eic_reason" ] || return 0
  jq -S -n --arg target "$1" --arg reason "$lane_eic_reason" --arg detail "$lane_eic_detail" '
    {schema:"roundhouse.privilege-enrollment",schema_version:1,target:$target,state:"failed",
     reason:$reason,detail:$detail,next_command:"-",
     credential_handling:"never_requests_or_relays_a_password_or_administrator_credential"}'
  printf 'roundhouse: %s: enrollment refused: %s\n' "$1" "$lane_eic_detail" >&2
  return 65
}
lane_report_pending() {
  # lane_report_pending TARGET STATE DETAIL — the human-facing one-time step.
  jq -S -n --arg target "$1" --arg state "$2" --arg detail "$3" '
    {schema:"roundhouse.privilege-enrollment",schema_version:1,target:$target,state:$state,
     detail:$detail,next_command:("roundhouse privilege-enroll " + $target),
     credential_handling:"never_requests_or_relays_a_password_or_administrator_credential"}'
  printf 'roundhouse: %s: %s — %s\n' "$1" "$2" "$3" >&2
}
lane_report_enrollment() {
  # lane_report_enrollment TARGET OUT ERR RC: translate the host's
  # lane-enrollment record into the controller's JSON and exit status. A
  # forced pty (ssh -t) turns LF into CRLF and echoes the sudo prompt ahead
  # of the record, so the record is cut out from its header line first.
  local version=- sha=- canary=-
  sed -n -e $'s/\r$//' -e '/^lane-enrollment|1$/,$p' "$2" >"$2.record"
  if [ "$(tail -c 1 "$2" | wc -l)" -eq 1 ] && lane_record_valid "$2.record" lane-enrollment; then
    mv -f "$2.record" "$2"
    version=$(lane_field "$2" lane-version)
    sha=$(lane_field "$2" lane-sha256)
    canary=$(lane_field "$2" canary)
    state=$(lane_field "$2" state)
    reason=$(lane_field "$2" reason)
    if [ "$state" = enrolled ]; then
      if [ "$(lane_field "$2" host-id)" != "$1" ] || [ "$(lane_field "$2" owner-name)" != "$lane_eic_expected_user" ]; then
        state=failed; reason=identity_mismatch
      elif [ "$4" -ne 0 ]; then
        state=failed; reason=enrollment_outcome_unknown
      fi
    fi
  else
    state=failed
    rm -f "$2.record"
    reason=$(tr '\n' ' ' <"$3" | cut -c1-300)
    [ "$4" -ne 0 ] || reason=invalid_enrollment_record
    [ -n "$reason" ] || reason="exit status $4"
  fi
  jq -S -n --arg target "$1" --arg state "$state" --arg reason "$reason" \
    --arg version "$version" --arg sha "$sha" --arg canary "$canary" '
    {schema:"roundhouse.privilege-enrollment",schema_version:1,target:$target,state:$state,
     reason:$reason,lane_version:$version,lane_sha256:$sha,canary:$canary,
     next_command:(if $state == "enrolled" then "-" else ("roundhouse privilege-enroll " + $target) end),
     credential_handling:"never_requests_or_relays_a_password_or_administrator_credential"}'
  case $state in
    enrolled) return 0 ;;
    failed)
      case $reason in
        identity_mismatch) return 65 ;;
        helper_upgrade_required) return 69 ;;
        *) return 74 ;;
      esac ;;
    needs_one_time_approval) return 75 ;;
    *) return 74 ;;
  esac
}

# lane_result_valid PLAN INDEX FILE EXIT [live]. A live
# requester can also report withdrawal, replay or a pending result without
# a root receipt. A lookup always requires the complete published receipt.
lane_result_valid() {
  local digest
  lane_record_valid "$3" lane-result || return 1
  digest=$(head -n 20 "$3" | sha256_stream) || return 1
  jq -Rse --slurpfile plans "$1" --argjson i "$2" --argjson rc "$4" \
    --arg mode "${5:-lookup}" --arg digest "$digest" '
    $plans[0] as $p | $p.operations[$i] as $op |
    def hash: test("^[0-9a-f]{64}$");
    def optional_hash: . == "-" or hash;
    split("\n") as $lines |
    ($lines[:-1] | map(split("|"))) as $rows |
    ($rows | map({key:.[0],value:.[1]}) | from_entries) as $r |
    $lines[-1] == "" and all($rows[]; length == 2) and
    ($rows | map(.[0])) == ["lane-result","request-id","host-id","plan-id","plan-sha256",
      "operation-index","action-id","package","version","state","reason","native-exit",
      "pre-state-sha256","post-state-sha256","started-at","finished-at","lane-version",
      "lane-sha256","request-sha256","end-result","result-sha256"] and
    $r["end-result"] == "" and $r["request-id"] == $op.request_id and
    $r["host-id"] == $p.target and $r["plan-id"] == $p.plan_id and
    $r["plan-sha256"] == $p.plan_digest.value and $r["operation-index"] == ($i|tostring) and
    $r["action-id"] == $op.id and $r.package == $op.package and $r.version == $op.version and
    ($r.reason | test("^[a-z0-9_]+$")) and ($r["native-exit"] | test("^(-|[0-9]+)$")) and
    ([$r["started-at"],$r["finished-at"]] | all(test("^[0-9]+$"))) and
    ([$r["pre-state-sha256"],$r["post-state-sha256"],$r["request-sha256"]] | all(optional_hash)) and
    ($r["lane-version"] | test("^[0-9]+\\.[0-9]+\\.[0-9]+$")) and
    ($r["lane-sha256"] | hash) and $p.lane_binding.lane_sha256 == $r["lane-sha256"] and
    (if $r["result-sha256"] == "-" then
       $mode == "live" and ([$r.state,$rc,$r.reason] |
         IN(["rejected",75,"lane_dispatch_unavailable"], ["rejected",65,"replayed_request"],
            ["partial",71,"claimed_result_pending_use_result_lookup"]))
     else
       ($r["request-sha256"] | hash) and ($digest | hash) and $r["result-sha256"] == $digest and
       ([$r.state,$rc] | IN(["completed",0],["rejected",65],["failed",70],["partial",71])) and
       ($r.state != "completed" or $r["native-exit"] == "0")
     end)' "$3" >/dev/null 2>&1
}

# lane_submit PLAN INDEX OUTPUT TRANSPORT. The request helper checks the
# sealed enrollment and OS identity inside the actual session.
lane_submit() {
  local tr=$4 args script rc=0 reason state=rejected
  case $tr in
    unavailable\ *) reason="lane_${tr#* }"; rc=75 ;;
    *)
      args=$(jq -er --argjson i "$2" '
        .operations[$i] as $op | .lane_binding as $b |
        ([.target,$b.owner,$b.platform,$b.lane_sha256] | join("|")) as $lane |
        [$op.id, $op.package, $op.version, $op.source, "-", "--plan-id", .plan_id,
         "--plan-sha256", .plan_digest.value, "--operation-index", ($i|tostring),
         "--request-id", $op.request_id, "--expect-lane", $lane, "--expect-endpoint", $b.endpoint] | @sh' "$1") || return 70
      script="$(lane_posix_helper_script "$tr")
if ! capability=\$(\"\$lane_helper\" request --check-binding) || [ \"\$capability\" != 'lane-binding|2' ]; then
  printf '%s\n' 'lane-not-submitted|incompatible_request_helper'
  exit 75
fi
exec \"\$lane_helper\" request $args"
      lane_remote_sh "$tr" "$script" </dev/null >"$3" 2>"$3.err" || rc=$?
      if lane_result_valid "$1" "$2" "$3" "$rc" live; then return "$rc"; fi
      if [ "$rc" -eq 75 ] && printf 'lane-not-submitted|identity_mismatch\n' | cmp -s - "$3"; then
        reason=identity_mismatch
      elif [ "$rc" -eq 75 ] && printf 'lane-not-submitted|incompatible_request_helper\n' | cmp -s - "$3"; then
        reason=incompatible_request_helper
      elif [ "$rc" -eq 64 ] && printf 'lane-not-submitted|invalid_request\n' | cmp -s - "$3"; then
        reason=invalid_request
      else
        # A lost or malformed reply cannot tell us whether root claimed the work.
        state=partial; reason=lane_outcome_unknown_use_result_lookup; rc=71
      fi
      ;;
  esac
  jq -r --argjson i "$2" --arg state "$state" --arg reason "$reason" '
    .operations[$i] as $op | "lane-result|1", "request-id|\($op.request_id)", "host-id|\(.target)",
    "plan-id|\(.plan_id)", "plan-sha256|\(.plan_digest.value)", "operation-index|\($i)",
    "action-id|\($op.id)", "package|\($op.package)", "version|\($op.version)", "state|\($state)",
    "reason|\($reason)", "native-exit|-", "pre-state-sha256|-", "post-state-sha256|-",
    "started-at|\(now|floor)", "finished-at|\(now|floor)", "lane-version|-", "lane-sha256|-",
    "request-sha256|-", "end-result|", "result-sha256|-"' "$1" >"$3" || return 70
  return "$rc"
}

# lane_candidate TARGET PACKAGE -> "INSTALLED CANDIDATE" as the host's
# owner-side apt view reports it (`-` for unknown), through the lane helper.
lane_candidate() {
  lane_cand_tr=$(lane_transport "$1")
  case $lane_cand_tr in
    unavailable\ *) return 75 ;;
    local | ssh\ *) lane_cand_script="$(lane_posix_helper_script "$lane_cand_tr"); exec \"\$lane_helper\" candidate $(lane_quote "$2")" ;;
    *) return 70 ;;
  esac
  lane_cand_out=$(mktemp "${TMPDIR:-/tmp}/roundhouse-lane-candidate.XXXXXX")
  if ! lane_remote_sh "$lane_cand_tr" "$lane_cand_script" </dev/null >"$lane_cand_out" 2>/dev/null ||
    ! lane_record_valid "$lane_cand_out" lane-candidate || [ "$(lane_field "$lane_cand_out" package)" != "$2" ]; then
    rm -f "$lane_cand_out"
    return 70
  fi
  printf '%s %s\n' "$(lane_field "$lane_cand_out" installed)" "$(lane_field "$lane_cand_out" candidate)"
  rm -f "$lane_cand_out"
}
# lane_fresh_snapshot TARGET PLAN-OR-DRAFT OUTPUT: the target's lane readiness
# record plus a fresh package record for every upgrade the plan names — the
# exact inputs the precondition digest is computed over, observed now.
lane_fresh_snapshot() {
  lane_fs_target=$1
  lane_fs_plan=$2
  lane_fs_out=$3
  lane_readiness_snapshot "$lane_fs_target" "$lane_fs_out" >/dev/null 2>&1 || return 70
  lane_fs_id=$(jq -r '.snapshot_id' "$lane_fs_out")
  lane_fs_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  while IFS=$'\t' read -r lane_fs_action lane_fs_package; do
    [ "$lane_fs_action" = apt.upgrade-package.v1 ] || continue
    lane_fs_versions=$(lane_candidate "$lane_fs_target" "$lane_fs_package") || continue
    jq -cn --arg schema "$schema" --argjson schema_version "$schema_version" --arg s "$lane_fs_id" \
      --arg host "$lane_fs_target" --arg at "$lane_fs_at" --arg manager apt \
      --arg name "$lane_fs_package" --arg installed "${lane_fs_versions%% *}" --arg candidate "${lane_fs_versions##* }" '
      {schema:$schema,schema_version:$schema_version,snapshot_id:$s,host_id:$host,kind:"package",
       id:($manager + ":" + $name),observed_at:$at,status:"present",confidence:"high",
       data:{manager:$manager,name:$name,installed_version:(if $installed == "-" then null else $installed end),
         candidate_version:(if $candidate == "-" then null else $candidate end),
         update_available:($candidate != "-" and $candidate != $installed)},
       evidence:[{source:"privilege-lane",method:"candidate"}],errors:[]}' >>"$lane_fs_out"
  done <<EOF
$(jq -r '.operations[] | [.id, .package] | @tsv' "$lane_fs_plan")
EOF
  validate_file "$lane_fs_out"
}

# --- sealed lane plans (schema 5) ---------------------------------------------
plan_is_lane() {
  # plan_is_lane FILE: a sealed lane plan (schema 5) or a lane draft. The one
  # test every plan verb dispatches on.
  jq -e '(.schema_version == 5 or (has("schema_version") | not)) and .lane == "local"' "$1" >/dev/null 2>&1
}
# A lane draft names the target, `lane: "local"`, and semantic operations
# with their package/version/source. Sealing binds every operation to a
# fresh request id, to the target's lane readiness record and, for
# upgrades, to the snapshot's candidate version; verification recomputes
# that binding from a fresh snapshot before submission.
lane_draft_valid() {
  jq -e '
    type == "object" and (keys | sort) == (["domain","lane","operations","target"] | sort) and
    .lane == "local" and .domain == "updates" and
    (.target | type == "string" and test("^[A-Za-z0-9._-]+$")) and
    (.operations | type == "array" and length >= 1 and length <= 32) and
    ([.operations[] |
      type == "object" and (keys | sort) == (["id","kind","package","source","type","version"] | sort) and
      .type == "semantic-action" and .kind == "privileged_action" and
      (.id | type == "string" and test("^[a-z]+\\.[a-z0-9-]+\\.v[0-9]+$")) and
      (.package | type == "string" and (. == "-" or test("^[A-Za-z0-9][A-Za-z0-9._+-]{0,255}(:[a-z0-9-]{1,16})?$"))) and
      (.version | type == "string" and (. == "-" or test("^[A-Za-z0-9][A-Za-z0-9.+:~_-]{0,127}$"))) and
      (.source == "-")
    ] | all)' "$1" >/dev/null 2>&1
}
lane_plan_precondition() {
  # lane_plan_precondition PLAN-OR-DRAFT SNAPSHOT -> digest over the target's
  # lane readiness record and the package records the operations depend on.
  jq -cS -n --slurpfile plan "$1" --slurpfile records "$2" '
    $plan[0] as $p |
    [$p.operations[] | select(.id == "apt.upgrade-package.v1") | {manager:"apt", package:.package}] as $deps |
    [$records[] | select(.host_id == $p.target) |
      if .kind == "privilege_broker" and .id == "readiness" then
        {kind,id,status,data:(.data | del(.detail,.next_command))}
      elif .kind == "package" and (. as $r | any($deps[]; ($r.id == (.manager + ":" + .package)))) then
        {kind,id,status,installed_version:.data.installed_version,candidate_version:.data.candidate_version}
      else empty end
    ] | sort_by(.kind,.id)' | sha256_stream
}
# Keep the binding available after expiry, when the original snapshot and
# even the helper that produced the receipt may no longer be available.
lane_snapshot_binding() {
  jq -csSe --arg target "$1" '
    map(select(.host_id == $target and .kind == "privilege_broker" and .id == "readiness")) |
    select(length == 1) | .[0].data |
    select(.lifecycle_status == "ready" and .host_id == $target and
      (.owner | test("^[0-9]+$")) and (.platform | IN("linux","wsl")) and
      (.lane_sha256 | test("^[0-9a-f]{64}$")) and
      (.lane_transport | . == "local" or startswith("ssh ")) and
      (.lane_endpoint | test("^[^|\\n]+\\|[^|\\n]+$"))) |
    {transport:.lane_transport, endpoint:.lane_endpoint, owner, platform, lane_sha256}
  ' "$2"
}
lane_preconditions_match() {
  local binding
  binding=$(lane_snapshot_binding "$(jq -r .target "$1")" "$2") || return 1
  jq -e --argjson binding "$binding" --arg precondition "$(lane_plan_precondition "$1" "$2")" '
    .lane_binding == $binding and .precondition.value == $precondition' "$1" >/dev/null
}
lane_snapshot_supports_draft() {
  # lane_snapshot_supports_draft DRAFT SNAPSHOT: the lane is ready on the
  # target and every upgrade names the candidate the snapshot observed.
  jq -e -n --slurpfile draft "$1" --slurpfile records "$2" '
    $draft[0] as $d |
    ([$records[] | select(.host_id == $d.target and .kind == "privilege_broker" and .id == "readiness" and
      .data.transport == "local-lane" and .data.lifecycle_status == "ready")] | length == 1) and
    ([$records[] | select(.host_id == $d.target and .kind == "privilege_broker" and .id == "readiness")][0].data.actions as $actions |
      [$d.operations[] | .id as $a | $actions | index($a) != null] | all) and
    ([$d.operations[] | select(.id == "apt.upgrade-package.v1") |
      ("apt:" + .package) as $pid | .version as $v |
      any($records[]; .host_id == $d.target and .kind == "package" and .id == $pid and .data.candidate_version == $v)
    ] | all)' >/dev/null 2>&1
}
seal_lane_plan() (
  # seal_lane_plan DRAFT SNAPSHOT OUTPUT — a subshell body: it exits on
  # refusal, so callers (the CLI verb and lane_host_apply) get a status.
  draft=$1
  snapshot=$2
  output=$3
  lane_draft_valid "$draft" || { printf 'roundhouse: invalid lane plan draft\n' >&2; exit 64; }
  validate_file "$snapshot"
  target=$(jq -r '.target' "$draft")
  [ "$(lane_route "$target")" = local ] || { printf 'roundhouse: %s is not on the local privilege lane\n' "$target" >&2; exit 69; }
  # The platform the snapshot's readiness record observed, not a config guess.
  platform=$(jq -r --arg t "$target" 'select(.host_id == $t and .kind == "privilege_broker" and .id == "readiness") | .data.platform' "$snapshot" | head -n 1)
  while IFS= read -r action; do
    lane_actions_for_platform "$platform" | grep -Fqx "$action" || {
      printf 'roundhouse: %s is not a lane action on %s\n' "$action" "$platform" >&2
      exit 64
    }
  done <<EOF
$(jq -r '.operations[].id' "$draft")
EOF
  lane_snapshot_supports_draft "$draft" "$snapshot" || {
    printf 'roundhouse: the snapshot does not show a ready lane on %s with every candidate version present\n' "$target" >&2
    exit 65
  }
  binding=$(lane_snapshot_binding "$target" "$snapshot") || {
    printf 'roundhouse: inventory the lane endpoint and helper again before sealing\n' >&2
    exit 65
  }
  work=$(mktemp -d "${TMPDIR:-/tmp}/roundhouse-lane-seal.XXXXXX")
  trap 'rm -rf "$work"' EXIT HUP INT TERM
  created=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  expires=$(date -u -v+1H +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '+1 hour' +%Y-%m-%dT%H:%M:%SZ)
  : >"$work/ids"
  count=$(jq '.operations | length' "$draft")
  i=0
  while [ "$i" -lt "$count" ]; do
    printf 'request-%s\n' "$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')" >>"$work/ids"
    i=$((i + 1))
  done
  jq -S --arg created "$created" --arg expires "$expires" --arg precondition "$(lane_plan_precondition "$draft" "$snapshot")" \
    --argjson binding "$binding" --rawfile ids "$work/ids" '
    ($ids | split("\n") | map(select(length > 0))) as $ids |
    {schema:"roundhouse.plan",schema_version:5,lane:"local",domain:.domain,target:.target,
     required_section:"packages",created_at:$created,expires_at:$expires,lane_binding:$binding,
     precondition:{algorithm:"sha256",value:$precondition},
     operations:[.operations | to_entries[] | .value + {request_id:$ids[.key]}]}' "$draft" >"$work/unsealed.json"
  digest=$(jq -cS 'del(.plan_id,.plan_digest)' "$work/unsealed.json" | sha256_stream)
  jq -S --arg id "plan-$(printf '%s' "$digest" | cut -c1-16)" --arg digest "$digest" \
    '. + {plan_id:$id,plan_digest:{algorithm:"sha256",value:$digest}}' "$work/unsealed.json" >"$work/plan.json"
  safe_output "$work/plan.json" "$output"
  trap - EXIT HUP INT TERM
  rm -rf "$work"
)
lane_plan_check() {
  # lane_plan_check PLAN: shape, integrity and freshness of a sealed lane
  # plan — what a submission requires.
  lane_plan_integrity_check "$1" || return $?
  [ "$(jq -r '.expires_at | fromdateiso8601' "$1")" -gt "$(date -u +%s)" ] || {
    printf 'roundhouse: lane plan has expired; seal a fresh one\n' >&2
    return 65
  }
}
lane_plan_integrity_check() {
  # lane_plan_integrity_check PLAN: shape and integrity only. A lookup reads
  # a published result and never resubmits, so an expired plan still names
  # the request ids whose outcomes the host keeps for seven days.
  jq -e '
    .schema == "roundhouse.plan" and .schema_version == 5 and .lane == "local" and
    (.plan_id | type == "string" and test("^plan-[0-9a-f]{16}$")) and
    (.plan_digest.algorithm == "sha256") and (.plan_digest.value | test("^[0-9a-f]{64}$")) and
    (.precondition.algorithm == "sha256") and (.precondition.value | test("^[0-9a-f]{64}$")) and
    (.expires_at | type == "string" and fromdateiso8601 > 0) and
    (.operations | type == "array" and length >= 1 and length <= 32) and
    ([.operations[] | .request_id | type == "string" and test("^request-[0-9a-f]{32}$")] | all) and
    ([.operations[].request_id] | unique | length) == (.operations | length)' "$1" >/dev/null 2>&1 || {
    printf 'roundhouse: not a sealed lane plan\n' >&2
    return 64
  }
  jq -e '.lane_binding | (.owner | test("^[0-9]+$")) and (.lane_sha256 | test("^[0-9a-f]{64}$"))
    and (.platform | IN("linux","wsl")) and (.endpoint | test("^[^|\\n]+\\|[^|\\n]+$"))' "$1" >/dev/null 2>&1 || {
    printf 'roundhouse: missing lane binding; reconcile any pending request before sealing new work\n' >&2
    return 65
  }
  expected=$(jq -cS 'del(.plan_id,.plan_digest)' "$1" | sha256_stream)
  [ "$expected" = "$(jq -r '.plan_digest.value' "$1")" ] &&
    [ "$(jq -r '.plan_id' "$1")" = "plan-$(printf '%s' "$expected" | cut -c1-16)" ] || {
    printf 'roundhouse: lane plan integrity check failed\n' >&2
    return 65
  }
}
verify_lane_plan() {
  # verify_lane_plan PLAN SNAPSHOT: the fresh snapshot must reproduce the
  # sealed precondition digest exactly.
  lane_plan_check "$1" || return $?
  validate_file "$2"
  lane_preconditions_match "$1" "$2" || {
    printf 'roundhouse: lane plan preconditions drifted; re-inventory and seal again\n' >&2
    return 65
  }
  printf 'roundhouse: lane plan %s preconditions verified\n' "$(jq -r '.plan_id' "$1")"
}
apply_lane_plan() (
  # apply_lane_plan PLAN PLAN-ID OUTPUT: submit every operation in order and
  # write one inventory `operation` record per submission. A subshell body:
  # it exits with the worst operation status.
  plan=$1
  confirmation=$2
  output=$3
  # Use one private snapshot of the plan for preflight and all requests.
  [ "$lane_host_local" = true ] || check_mutation_config || exit $?
  check_private_owned_file "$plan" "lane apply plan" || exit $?
  work=$(mktemp -d "${TMPDIR:-/tmp}/roundhouse-lane-apply.XXXXXX") || exit 74
  trap 'rm -rf "$work"' EXIT HUP INT TERM
  cp "$plan" "$work/plan.json" || exit 74
  plan=$work/plan.json
  lane_plan_check "$plan" || exit $?
  [ "$confirmation" = "$(jq -r '.plan_id' "$plan")" ] || {
    printf 'roundhouse: apply confirmation must equal the sealed plan ID\n' >&2
    exit 64
  }
  target=$(jq -r '.target' "$plan")
  lane_bound_transport "$plan" >/dev/null || {
    printf 'roundhouse: lane endpoint drifted since sealing; re-inventory and seal again\n' >&2
    exit 65
  }
  # The whole sealed precondition — readiness AND every package the plan
  # depends on — observed again now, never a readiness-only shortcut.
  lane_fresh_snapshot "$target" "$plan" "$work/fresh.jsonl" >/dev/null 2>&1 || exit 65
  [ -s "$work/fresh.jsonl" ] && lane_preconditions_match "$plan" "$work/fresh.jsonl" || {
    printf 'roundhouse: lane preconditions drifted since sealing (readiness or package versions); re-inventory and seal again\n' >&2
    exit 65
  }
  snapshot_id=$(date -u +%Y%m%dT%H%M%SZ)-$$
  run_id=$(jq -r '.plan_id' "$plan")
  : >"$work/records.jsonl"
  worst=0
  index=0
  count=$(jq '.operations | length' "$plan")
  while [ "$index" -lt "$count" ]; do
    action=$(jq -r --argjson i "$index" '.operations[$i].id' "$plan") || exit 65
    tr=$(lane_bound_transport "$plan") || exit 65
    if [ "$lane_host_local" = true ]; then
      # The fleet run lock serializes these single-operation requests.
      # Persist the recovery handle before a crash could lose the reply.
      [ "$count" -eq 1 ] && [ "$(lane_scheduled_route "$target")" = local ] || exit 75
      safe_output "$plan" "$lane_ha_pending" || exit 74
    else
      [ "$(lane_route "$target")" = local ] || exit 75
    fi
    rc=0
    lane_submit "$plan" "$index" "$work/result.$index" "$tr" || rc=$?
    [ -s "$work/result.$index" ] || exit 71
    state=$(lane_field "$work/result.$index" state)
    reason=$(lane_field "$work/result.$index" reason)
    if [ "$lane_host_local" = true ]; then
      case $reason in
        lane_outcome_unknown_use_result_lookup|claimed_result_pending_use_result_lookup)
          printf 'roundhouse: pending result for %s in %s\n' "$(lane_field "$work/result.$index" request-id)" "$lane_ha_pending" >&2 ;;
        *) rm -f "$lane_ha_pending" || exit 74 ;;
      esac
    fi
    case $state in
      completed) op_status=completed ;;
      partial) op_status=partial ;;
      rejected) op_status=blocked ;;
      *) op_status=failed ;;
    esac
    jq -cn --arg schema "$schema" --argjson schema_version "$schema_version" --arg snapshot_id "$snapshot_id" \
      --arg host "$target" --arg action "$action" --arg observed "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      --arg run_id "$run_id" --arg state "$state" --arg reason "$reason" --arg op_status "$op_status" \
      --arg request "$(lane_field "$work/result.$index" request-id)" --argjson index "$index" \
      --rawfile record "$work/result.$index" --argjson rc "$rc" '
      {schema:$schema,schema_version:$schema_version,snapshot_id:$snapshot_id,host_id:$host,kind:"operation",
       id:("lane:" + ($index | tostring) + ":" + $action),observed_at:$observed,
       status:(if $state == "completed" then "present" elif $state == "partial" then "partial" else "unavailable" end),
       confidence:(if $state == "partial" then "unknown" else "high" end),
       data:{run_id:$run_id,host_id:$host,scope:["packages"],phase:"apply",operation_status:$op_status,
         transport:"local-lane",operation_index:$index,action_id:$action,request_id:$request,
         state:$state,reason:$reason,exit_status:$rc,
         result_record:($record | split("\n") | map(select(length > 0)))},
       evidence:[{source:"privilege-lane",method:"request"}],errors:[]}' >>"$work/records.jsonl"
    [ "$rc" -le "$worst" ] || worst=$rc
    # Stop at the first non-completed operation: later operations may depend
    # on it, and the caller recovers with lookup-privilege-result.
    [ "$rc" -eq 0 ] || break
    index=$((index + 1))
  done
  validate_file "$work/records.jsonl" || exit 74
  safe_output "$work/records.jsonl" "$output" || exit 74
  trap - EXIT HUP INT TERM
  rm -rf "$work"
  exit "$worst"
)
lookup_lane_result() (
  # Lookup is read-only and also works after expiry. Preserve any existing
  # output on transport failure, mismatched receipt or malformed response.
  work=$(mktemp -d "${TMPDIR:-/tmp}/roundhouse-lane-lookup.XXXXXX") || exit 74
  trap 'rm -rf "$work"' EXIT HUP INT TERM
  cp "$1" "$work/plan.json" || exit 74
  lane_plan_integrity_check "$work/plan.json" || exit $?
  request=$(jq -r --argjson i "$2" '.operations[$i].request_id // empty' "$work/plan.json")
  [ -n "$request" ] || { printf 'roundhouse: operation index %s is not in the plan\n' "$2" >&2; exit 64; }
  tr=$(lane_bound_transport "$work/plan.json") || exit 71
  endpoint=$(jq -er '.lane_binding.endpoint' "$work/plan.json") || exit 71
  owner=$(jq -er '.lane_binding.owner' "$work/plan.json") || exit 71
  script="lane_host=\$(hostname) && lane_user=\$(id -un) && lane_uid=\$(id -u) || exit 71
[ \"\$lane_host|\$lane_user\" = $(lane_quote "$endpoint") ] && [ \"\$lane_uid\" = $(lane_quote "$owner") ] || exit 71
$(lane_posix_helper_script "$tr"); exec \"\$lane_helper\" result $(lane_quote "$request")"
  rc=0
  lane_remote_sh "$tr" "$script" </dev/null >"$work/result" 2>/dev/null || rc=$?
  lane_result_valid "$work/plan.json" "$2" "$work/result" "$rc" || {
    printf 'roundhouse: no verified lane result for %s\n' "$request" >&2
    exit 71
  }
  safe_output "$work/result" "$3" || exit 74
  exit "$rc"
)

# --- fleet-run: the host-local path --------------------------------------------
# The scheduled run calls these on the host it runs on. When the lane is
# enrolled the work goes through it; otherwise the caller keeps its hold and
# the run raises the one-time-approval alert exactly once per host.
lane_local_status() (
  local tmp raw state
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/roundhouse-lane-local.XXXXXX") || exit 74
  trap 'rm -rf "$tmp"' EXIT HUP INT TERM
  raw=$tmp/status
  lane_status_raw "$1" "$raw" local || :
  state=$(lane_field "$raw" state)
  if [ "$1" != - ] && [ "$state" = ready ] && [ "$(lane_field "$raw" host-id)" != "$1" ]; then state=drifted; fi
  printf '%s|%s|%s|%s\n' "$state" "$(lane_field "$raw" lane-version)" "$(lane_field "$raw" lane-sha256)" "$(lane_field "$raw" detail)"
)
lane_local_state() {
  local route report target=${1:-$(fleet_host_name)}
  route=$(lane_scheduled_route "$target") || route=invalid_config
  if [ "$route" != local ]; then printf '%s\n' "$route"; return; fi
  report=$(lane_local_status "$target") || report=unreachable
  printf '%s\n' "${report%%|*}"
}
lane_host_apply() {
  # lane_host_apply HOST OPERATIONS-JSON — the scheduled run's only way to
  # reach its own lane: a sealed plan, verified and applied with the same
  # precondition rechecks the controller path uses. OPERATIONS-JSON is the
  # draft's operations array. Status 0 only when every operation completed;
  # the apply records are discarded (the lane's own journal is the record).
  # Seal from a fresh snapshot, then apply, which observes the whole
  # precondition again right before it submits (verify would only compare
  # the snapshot the plan was just sealed from with itself). Refusals keep
  # their stderr, and a non-completed operation prints the host's reason, so
  # an unattended log line says what happened.
  (
    lane_host_local=true
    lane_ha_tmp=$(mktemp -d "${TMPDIR:-/tmp}/roundhouse-lane-host.XXXXXX") || exit 74
    trap 'rm -rf "$lane_ha_tmp"' EXIT HUP INT TERM
    [ "$(lane_scheduled_route "$1")" = local ] || exit 75
    lane_ha_pending=$(fleet_run_state_dir)/lane-pending.json
    mkdir -p "${lane_ha_pending%/*}" || exit 74
    if [ -e "$lane_ha_pending" ] || [ -L "$lane_ha_pending" ]; then
      check_private_owned_file "$lane_ha_pending" "pending lane plan" || exit 74
      jq -e --arg host "$1" '.target == $host and (.operations|length) == 1' "$lane_ha_pending" >/dev/null || exit 74
      lane_ha_rc=0
      lookup_lane_result "$lane_ha_pending" 0 "$lane_ha_tmp/result" || lane_ha_rc=$?
      [ -s "$lane_ha_tmp/result" ] || {
        printf 'roundhouse: unresolved lane request in %s; holding new work\n' "$lane_ha_pending" >&2
        exit 71
      }
      # A past refresh settles the old request. This pass still needs its
      # own refresh before choosing candidates from the package cache.
      lane_ha_same=$(jq --argjson ops "$2" '.operations[0].id != "apt.update-metadata.v1" and
        (.operations | map(del(.request_id))) == $ops' "$lane_ha_pending") || exit 74
      rm -f "$lane_ha_pending" || exit 74
      if [ "$lane_ha_rc" -ne 0 ]; then
        printf 'roundhouse: recovered lane failure: %s\n' "$(lane_field "$lane_ha_tmp/result" reason)" >&2
        exit "$lane_ha_rc"
      fi
      [ "$lane_ha_same" != true ] || exit 0
    fi
    jq -cn --arg host "$1" --argjson ops "$2" '{domain:"updates",target:$host,lane:"local",operations:$ops}' \
      >"$lane_ha_tmp/draft.json"
    lane_fresh_snapshot "$1" "$lane_ha_tmp/draft.json" "$lane_ha_tmp/snapshot.jsonl" >/dev/null 2>&1 ||
      { printf 'roundhouse: lane: this host did not answer a status probe\n' >&2; exit 70; }
    seal_lane_plan "$lane_ha_tmp/draft.json" "$lane_ha_tmp/snapshot.jsonl" "$lane_ha_tmp/plan.json" >/dev/null || exit 65
    chmod 600 "$lane_ha_tmp/plan.json"
    lane_ha_rc=0
    apply_lane_plan "$lane_ha_tmp/plan.json" "$(jq -r '.plan_id' "$lane_ha_tmp/plan.json")" "$lane_ha_tmp/apply.jsonl" >/dev/null || lane_ha_rc=$?
    [ "$lane_ha_rc" -eq 0 ] || [ ! -s "$lane_ha_tmp/apply.jsonl" ] ||
      jq -r 'select(.data.state != "completed") | "roundhouse: lane: \(.data.action_id) \(.data.state): \(.data.reason)"' \
        "$lane_ha_tmp/apply.jsonl" | head -n 1 >&2
    exit "$lane_ha_rc"
  )
}
lane_operation_json() {
  # lane_operation_json ACTION PACKAGE VERSION SOURCE -> one draft operation.
  jq -cn --arg id "$1" --arg package "${2:--}" --arg version "${3:--}" --arg source "${4:--}" \
    '{type:"semantic-action",kind:"privileged_action",id:$id,package:$package,version:$version,source:$source}'
}
lane_package_hold_detail() {
  # lane_package_hold_detail ITEM HOST MANAGER -> the alert text for a held
  # package: names the one-time approval only when apt is the manager that
  # would provide it and the lane is not ready; the ordinary "no manager"
  # text otherwise (an npm or Homebrew hold, or a package no manager on the
  # host resolves, is never an apt problem).
  local state
  if [ "${3:-none}" = apt ] && command -v apt-get >/dev/null 2>&1 && state=$(lane_local_state "$2") && [ "$state" != ready ]; then
    case $state in
      disabled|legacy|invalid_config|unsupported)
        printf 'local privilege lane unavailable for %s on %s: %s\n' "$1" "$2" "$state"; return ;;
    esac
    printf 'apt needs the local privilege lane for %s on %s: run `roundhouse privilege-enroll %s` once (a single sudo prompt); scheduled runs never prompt\n' \
      "$1" "$2" "$2"
  else
    printf 'no package manager on this host can provide %s\n' "$1"
  fi
}
fleet_readiness_lane_row() {
  # fleet_readiness_lane_row HOST — the `privilege-lane` readiness row. A
  # host that has not yet had its one approval is PENDING, not a finding:
  # ordinary work proceeds without it. An enrolled lane that is broken is a
  # finding.
  lane_row_route=$(lane_route "$1")
  case $lane_row_route in
    legacy) fleet_readiness_row "$1" privilege-lane ok 'legacy automation_transport route configured'; return 0 ;;
    disabled) fleet_readiness_row "$1" privilege-lane ok 'disabled by configuration'; return 0 ;;
    local) ;;
    *)
      # Not a finding and not pending: nothing on this host is waiting for
      # the lane, and nothing is broken. The row says which platforms the
      # lane covers so the absence is explained, not silent.
      fleet_readiness_row "$1" privilege-lane ok \
        "not yet supported: $(lane_platform_note "$(jq -r --arg t "$1" '.machines[$t].platform // "-"' "$(config_path)")")"
      return 0
      ;;
  esac
  lane_row_tmp=$(mktemp "${TMPDIR:-/tmp}/roundhouse-lane-row.XXXXXX")
  lane_status_command "$1" "$lane_row_tmp" >/dev/null 2>&1 || :
  lane_row_state=$(jq -r '.state // "unreachable"' "$lane_row_tmp" 2>/dev/null || printf unreachable)
  lane_row_detail=$(jq -r '.detail // "-"' "$lane_row_tmp" 2>/dev/null || printf -- -)
  lane_row_version=$(jq -r '.lane_version // "-"' "$lane_row_tmp" 2>/dev/null || printf -- -)
  rm -f "$lane_row_tmp"
  case $lane_row_state in
    ready) fleet_readiness_row "$1" privilege-lane ok "enrolled, lane $lane_row_version" ;;
    needs_one_time_approval)
      printf 'PENDING  %-24s %-18s %s\n' "$1" privilege-lane \
        "$lane_row_state: run \`roundhouse privilege-enroll $1\` once" ;;
    unreachable)
      # Not a finding: ordinary work proceeds without the lane, and an
      # unreachable probe (no roundhouse on the remote PATH yet, a sleeping
      # host) is what the `tools`/`roundhouse` rows already report.
      printf 'PENDING  %-24s %-18s %s\n' "$1" privilege-lane \
        "$lane_row_state: $lane_row_detail" ;;
    *) fleet_readiness_row "$1" privilege-lane finding "$lane_row_state: $lane_row_detail" ;;
  esac
}
fleet_doctor_lane_row() {
  # fleet_doctor_lane_row — this host's lane, from its own status helper.
  local lane_doctor_state lane_doctor_version lane_doctor_sha lane_doctor_detail
  IFS='|' read -r lane_doctor_state lane_doctor_version lane_doctor_sha lane_doctor_detail <<<"$(lane_local_status -)"
  case ${lane_doctor_state:-unreachable} in
    ready) fleet_doctor_row ok privilege-lane "enrolled, lane $lane_doctor_version $(printf '%s' "$lane_doctor_sha" | cut -c1-12)" ;;
    needs_one_time_approval) fleet_doctor_row ok privilege-lane 'not enrolled; privileged package work holds until `roundhouse privilege-enroll` runs once' ;;
    unsupported) fleet_doctor_row ok privilege-lane 'not yet supported on this platform (the lane covers linux and wsl in this version)' ;;
    unreachable) fleet_doctor_row finding privilege-lane 'the lane helper printed no status; the installed plugin is damaged' ;;
    *) fleet_doctor_row finding privilege-lane "${lane_doctor_state}: ${lane_doctor_detail:--}" ;;
  esac
}
lane_fleet_run_apt() {
  # lane_fleet_run_apt STORE HOST PACKAGE APT-NAME HOLD-DIR — the full
  # cadence's apt arm: refresh metadata once per pass, upgrade the package to
  # the candidate apt-cache reports, or hold with the one-time-approval
  # alert (raised once per pass, keyed so it clears after the approval).
  lane_fra_store=$1
  lane_fra_host=$2
  lane_fra_package=$3
  lane_fra_name=$4
  lane_fra_hold_dir=$5
  local lane_fra_state
  lane_fra_state=$(lane_local_state "$lane_fra_host")
  case $lane_fra_state in
    disabled|legacy|invalid_config|unsupported)
      printf '  hold  packages.%s — local privilege lane unavailable: %s\n' "$lane_fra_package" "$lane_fra_state"
      return 0 ;;
  esac
  if [ "$lane_fra_state" != ready ]; then
    printf '  hold  packages.%s — apt needs the local privilege lane; run: roundhouse privilege-enroll %s\n' \
      "$lane_fra_package" "$lane_fra_host"
    [ "${lane_fleet_apt_alerted:-false}" = true ] && return 0
    lane_fleet_apt_alerted=true
    lane_fleet_apt_alert privilege-lane-needs-one-time-approval \
      "$(lane_package_hold_detail "packages.$lane_fra_package" "$lane_fra_host" apt)"
    return 0
  fi
  # Metadata refresh once per pass, then the upgrade: each a sealed plan
  # against this host, verified and applied with the full precondition
  # recheck — never an ad-hoc request.
  # A refresh that did not complete holds every apt upgrade this pass: a
  # candidate read from a stale cache is not a candidate. The failure is
  # reported once, and the flag is set only by a completed refresh.
  if [ "${lane_fleet_apt_refresh_failed:-false}" = true ]; then
    printf '  hold  packages.%s — apt metadata refresh did not complete this pass\n' "$lane_fra_package"
    return 0
  fi
  lane_fra_err=$(mktemp "${TMPDIR:-/tmp}/roundhouse-lane-apt.XXXXXX")
  if [ "${lane_fleet_apt_refreshed:-false}" != true ]; then
    if lane_host_apply "$lane_fra_host" "[$(lane_operation_json apt.update-metadata.v1)]" </dev/null 2>"$lane_fra_err"; then
      lane_fleet_apt_refreshed=true
    else
      lane_fleet_apt_refresh_failed=true
      lane_fra_why=$(tr '\n' ' ' <"$lane_fra_err" | cut -c1-200)
      printf 'roundhouse: lane apt metadata refresh did not complete; apt upgrades hold this pass: %s\n' "$lane_fra_why" >&2
      printf '  hold  packages.%s — apt metadata refresh did not complete this pass\n' "$lane_fra_package"
      # An enrolled lane that cannot complete its work is a standing
      # condition the owner must see, not a line in a scheduled run's log.
      lane_fleet_apt_alert privilege-lane-apt-refresh-failed \
        "apt metadata refresh through the privilege lane did not complete on $lane_fra_host: ${lane_fra_why:-no reason reported}"
      rm -f "$lane_fra_err"
      return 0
    fi
  fi
  lane_fra_record=$("$script_dir/privilege-lane-posix" candidate "$lane_fra_name" 2>/dev/null) || { rm -f "$lane_fra_err"; return 0; }
  lane_fra_installed=$(awk -F '|' '$1 == "installed" { print $2; exit }' <<<"$lane_fra_record")
  lane_fra_candidate=$(awk -F '|' '$1 == "candidate" { print $2; exit }' <<<"$lane_fra_record")
  [ "$lane_fra_installed" != - ] && [ "$lane_fra_candidate" != - ] && [ "$lane_fra_installed" != "$lane_fra_candidate" ] || { rm -f "$lane_fra_err"; return 0; }
  if ! lane_host_apply "$lane_fra_host" "[$(lane_operation_json apt.upgrade-package.v1 "$lane_fra_name" "$lane_fra_candidate")]" </dev/null 2>"$lane_fra_err"; then
    lane_fra_why=$(tr '\n' ' ' <"$lane_fra_err" | cut -c1-200)
    printf 'roundhouse: lane apt upgrade of %s to %s did not complete: %s\n' "$lane_fra_name" "$lane_fra_candidate" "$lane_fra_why" >&2
    lane_fleet_apt_alert "privilege-lane-apt-upgrade-failed-$(printf '%s' "$lane_fra_package" | tr './' '--')" \
      "apt upgrade of $lane_fra_name to $lane_fra_candidate through the privilege lane did not complete on $lane_fra_host: ${lane_fra_why:-no reason reported}"
  fi
  rm -f "$lane_fra_err"
}
lane_fleet_apt_alert() {
  # lane_fleet_apt_alert SLUG DETAIL — a keyed `privilege-lane` alert for the
  # package lane_fleet_run_apt is working on, through the pass ledger when
  # there is one (so it clears on the first pass where the condition is
  # gone) and straight to the store otherwise.
  if [ -n "$lane_fra_hold_dir" ]; then
    fleet_alert_raise "$lane_fra_hold_dir/alert-ledger" "$lane_fra_store" "$lane_fra_host" privilege-lane \
      "$1" "$2" "packages.$lane_fra_package" || :
  else
    fleet_alert_write "$lane_fra_store" "$lane_fra_host" privilege-lane "$1" "$2" "packages.$lane_fra_package" || :
  fi
}
