# roundhouse self-check — plugins are always current (lib/fleet-plugins.sh):
# the read-only upstream probe, the Codex marketplace refresh and its
# hook-preserving updates, and the Claude refresh's handling of plugins the
# fleet does not own.
#
# Every upstream is a local repository, every manager a stub; nothing here
# reaches the network or a real harness. The run-level story (a non-canary host
# applying a plugin with no canary evidence, the poll floor seeing a moved
# marketplace) is tests/93-jj-run.sh's `plugins` scenario.
#
# Sourced by scripts/test-roundhouse in a fixed order; not a
# standalone test file. See that driver for why.
# shellcheck shell=bash

if [ -n "$fleet_fixture_yq" ]; then
  printf 'plugin currency: upstream probe, Codex refresh, unowned Claude updates\n'
  (
    set -eu
    PATH=$fleet_fixture_path
    export PATH
    # shellcheck source=/dev/null
    ROUNDHOUSE_LIB_ONLY=1 . "$cli"

    pc="$tmp/plugin-currency"
    rm -rf "$pc"
    mkdir -p "$pc/store" "$pc/home/.claude/plugins" "$pc/bin"
    ROUNDHOUSE_FLEET_STORE="$pc/store"
    HOME="$pc/home"
    CLAUDE_CONFIG_DIR="$HOME/.claude"
    export ROUNDHOUSE_FLEET_STORE HOME CLAUDE_CONFIG_DIR
    pc_git() {
      "$REAL_GIT" -c user.name=x -c user.email=x@example.invalid \
        -c commit.gpgsign=false -c tag.gpgsign=false "$@"
    }
    pc_upstream() {
      # pc_upstream NAME -> a bare upstream with one commit on main
      pc_git init -q --bare -b main "$pc/$1.git"
      pc_git init -q -b main "$pc/$1-work"
      pc_commit "$1" 'first'
    }
    pc_commit() {
      pc_git -C "$pc/$1-work" commit -q --allow-empty -m "$2"
      pc_git -C "$pc/$1-work" push -q "$pc/$1.git" main
      pc_git -C "$pc/$1-work" rev-parse HEAD
    }

    # --- the upstream head: read-only, by branch, peeled tag or HEAD ---
    pc_upstream heads >/dev/null
    pc_head=$(pc_git -C "$pc/heads-work" rev-parse HEAD)
    pc_git -C "$pc/heads-work" tag -a v1 -m 'release v1'
    pc_git -C "$pc/heads-work" push -q "$pc/heads.git" v1
    [ "$(fleet_plugins_remote_head "$pc/heads.git" '')" = "$pc_head" ] ||
      fail "the upstream head at HEAD was not read"
    [ "$(fleet_plugins_remote_head "$pc/heads.git" main)" = "$pc_head" ] ||
      fail "the upstream head of a branch was not read"
    [ "$(fleet_plugins_remote_head "$pc/heads.git" v1)" = "$pc_head" ] ||
      fail "an annotated tag was not peeled to the commit it names"
    # A ref naming BOTH a branch and an annotated tag is the branch, as
    # `git clone --branch` resolves it.
    pc_git -C "$pc/heads-work" tag -a twin -m 'a tag named like the branch'
    pc_git -C "$pc/heads-work" push -q "$pc/heads.git" twin
    pc_git -C "$pc/heads-work" checkout -q -b twin-work
    pc_git -C "$pc/heads-work" commit -q --allow-empty -m 'the branch moves on'
    pc_git -C "$pc/heads-work" push -q "$pc/heads.git" twin-work:refs/heads/twin
    pc_twin_branch=$(pc_git -C "$pc/heads-work" rev-parse HEAD)
    [ "$(fleet_plugins_remote_head "$pc/heads.git" twin)" = "$pc_twin_branch" ] ||
      fail "a ref naming a branch and a tag resolved to the tag, not the branch"
    ! fleet_plugins_remote_head "$pc/heads.git" nope >/dev/null ||
      fail "a ref the upstream does not have answered a head"
    ! fleet_plugins_remote_head "$pc/missing.git" '' >/dev/null 2>&1 ||
      fail "an unreachable upstream answered a head"
    for pc_bad in '-uhttps://x' 'has space' ''; do
      ! fleet_plugins_remote_head "$pc_bad" '' >/dev/null 2>&1 ||
        fail "an option-shaped or empty upstream URL was passed to git: $pc_bad"
    done
    ! fleet_plugins_remote_head "$pc/heads.git" '--upload-pack=x' >/dev/null 2>&1 ||
      fail "an option-shaped ref was passed to git"

    # --- Claude sources: only marketplaces with an installed plugin ---
    pc_upstream claude-up >/dev/null
    jq -n --arg url "$pc/claude-up.git" '{
      "git-market": {source: {source: "git", url: $url}, installLocation: "/nowhere"},
      "gh-market": {source: {source: "github", repo: "owner/repo", ref: "stable"}},
      "dir-market": {source: {source: "directory", path: "/somewhere"}},
      "idle-market": {source: {source: "git", url: $url}}}' \
      >"$HOME/.claude/plugins/known_marketplaces.json"
    printf '%s\n' '{"version":2,"plugins":{
      "a@git-market":[{"scope":"user","version":"1"}],
      "b@gh-market":[{"scope":"user","version":"1"}],
      "c@dir-market":[{"scope":"user","version":"1"}],
      "d@idle-market":[{"scope":"project","version":"1"}]}}' \
      >"$HOME/.claude/plugins/installed_plugins.json"
    us=$(printf '\037')
    fleet_plugins_claude_sources | tr "$us" '|' | LC_ALL=C sort >"$pc/sources"
    printf '%s\n' "claude|gh-market|https://github.com/owner/repo.git|stable|" \
      "claude|git-market|$pc/claude-up.git||/nowhere" >"$pc/sources.want"
    cmp -s "$pc/sources" "$pc/sources.want" ||
      fail "the Claude marketplace sources were wrong: $(tr '\n' ' ' <"$pc/sources")"

    # --- the probe: moved against the head this host last refreshed at ---
    # Only the local upstream is probed from here on: a GitHub source would be
    # a network call.
    printf '%s\n' '{"version":2,"plugins":{"a@git-market":[{"scope":"user","version":"1"}]}}' \
      >"$HOME/.claude/plugins/installed_plugins.json"
    pc_claude_head=$(pc_git -C "$pc/claude-up-work" rev-parse HEAD)
    fleet_plugins_probe ||
      fail "a marketplace this host never refreshed did not read as moved"
    [ "$fleet_plugins_probed" = true ] || fail "the probe did not say it ran"
    [ "$(printf '%s' "$fleet_plugins_moved" | tr "$us" '|')" = \
      "claude|git-market|$pc_claude_head|/nowhere" ] ||
      fail "the probe's moved line was wrong: $fleet_plugins_moved"
    fleet_plugins_memo_write claude git-market attempted "$pc_claude_head"
    ! fleet_plugins_probe ||
      fail "an upstream at the head this host refreshed at read as moved: $fleet_plugins_moved"
    pc_claude_head=$(pc_commit claude-up 'a release')
    fleet_plugins_probe || fail "an upstream that moved did not read as moved"
    case $fleet_plugins_moved in
      *"$pc_claude_head"*) ;;
      *) fail "the probe did not report the new upstream head: $fleet_plugins_moved" ;;
    esac
    # Unreachable is "not known to have moved", never "moved": it must not
    # keep every fast pass open while the network is down.
    jq --arg url "$pc/gone.git" '."git-market".source.url = $url' \
      "$HOME/.claude/plugins/known_marketplaces.json" >"$pc/known.next"
    mv "$pc/known.next" "$HOME/.claude/plugins/known_marketplaces.json"
    ! fleet_plugins_probe || fail "an unreachable upstream read as moved"

    # --- Codex: Roundhouse only TRIGGERS Codex's own marketplace sync ---
    # Codex syncs its Git marketplaces, and reinstalls what is installed from
    # them, in the background whenever an app server starts. Roundhouse never
    # upgrades or reinstalls a Codex plugin: it holds an app server open until
    # Codex records the probed head, and remembers the head only then.
    cat >"$pc/bin/codex" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = app-server ] && [ "${2:-}" = --stdio ]; then
  printf 'app-server\n' >>"$PC_CODEX_LOG"
  while IFS= read -r req; do
    id=$(printf '%s\n' "$req" | jq -r '.id // empty')
    case $(printf '%s\n' "$req" | jq -r '.method // empty') in
      initialize)
        # The sync runs in the background, announces nothing, and is cut off
        # when the app server is closed before it finishes, as Codex's is. It
        # records the marketplace revision (and its catalog) FIRST, and only
        # then — PC_CODEX_REINSTALL_DELAY seconds later — reinstalls the
        # pinned plugin at that revision's catalog SHA.
        server=$$
        [ ! -s "$PC_CODEX_SYNC_TO" ] || (sleep 1
          kill -0 "$server" 2>/dev/null || exit 0
          rev=$(cat "$PC_CODEX_SYNC_TO")
          # Codex's own marketplace clone: a plain `git clone` found on PATH.
          # A failed clone records nothing, as Codex's does.
          [ -z "${PC_CODEX_CLONE_SRC:-}" ] || git -c safe.bareRepository=explicit \
            clone -q "$PC_CODEX_CLONE_SRC" "$PC_CODEX_CLONE_DEST" >/dev/null 2>&1 || exit 0
          pc_catalog_dir=$PC_CODEX_ROOT/${PC_CODEX_CATALOG_DIR:-.agents/plugins}
          mkdir -p "$pc_catalog_dir"
          jq -n --arg rev "$rev" '{name: "novotnyllc", plugins: [
            {name: "demo", source: {source: "git-subdir", url: "https://example.invalid/demo.git", path: "plugins/demo", sha: $rev}},
            {name: "loose", source: {source: "url", url: "https://example.invalid/loose.git"}},
            {name: "inrepo", source: "./plugins/inrepo"}]}' \
            >"$pc_catalog_dir/marketplace.json"
          # The in-repo plugin changes contents at this revision WITHOUT a
          # version bump.
          mkdir -p "$PC_CODEX_ROOT/plugins/inrepo/.codex-plugin"
          printf '%s\n' '{"name":"inrepo","version":"1"}' \
            >"$PC_CODEX_ROOT/plugins/inrepo/.codex-plugin/plugin.json"
          printf '%s\n' "$rev" >"$PC_CODEX_ROOT/plugins/inrepo/README.md"
          jq -n --arg rev "$rev" '{source_type: "git", revision: $rev}' \
            >"$PC_CODEX_ROOT/.codex-marketplace-install.json"
          sleep "${PC_CODEX_REINSTALL_DELAY:-0}"
          kill -0 "$server" 2>/dev/null || exit 0
          jq --arg rev "$rev" '(.installed[] | select(.name == "demo") | .source.sha) = $rev' \
            "$PC_CODEX_INSTALLED" >"$PC_CODEX_INSTALLED.next" &&
            mv "$PC_CODEX_INSTALLED.next" "$PC_CODEX_INSTALLED"
          sleep "${PC_CODEX_INREPO_DELAY:-0}"
          kill -0 "$server" 2>/dev/null || exit 0
          rm -rf "$CODEX_HOME/plugins/cache/novotnyllc/inrepo/1"
          mkdir -p "$CODEX_HOME/plugins/cache/novotnyllc/inrepo"
          cp -R "$PC_CODEX_ROOT/plugins/inrepo" "$CODEX_HOME/plugins/cache/novotnyllc/inrepo/1") \
          >/dev/null 2>&1 </dev/null &
        if [ -n "${PC_CODEX_WARNING:-}" ]; then
          jq -cn --arg name "$PC_CODEX_WARNING" '{method:"warning",params:{threadId:null,
            message:("Codex could not update marketplace `" + $name + "`: git clone marketplace source timed out after 30s: fixture")}}'
        fi
        if [ "${PC_CODEX_WARNING_BURST:-}" = 1 ]; then
          for warning in $(seq 1 20); do
            jq -cn --arg n "$warning" '{method:"warning",params:{threadId:null,
              message:("unrelated warning " + $n)}}'
          done
        fi
        jq -cn --argjson id "$id" '{id:$id,result:{}}'
        ;;
    esac
  done
  exit 0
fi
case "$*" in
  'plugin marketplace list --json')
    if [ "${PC_CODEX_MARKETS_BROKEN:-}" = 1 ]; then
      printf '%s\n' 'Error: failed to load marketplace(s):' \
        '- `dotnet-agent-skills` at …/.tmp/marketplaces/dotnet-agent-skills: marketplace root does not contain a supported manifest' >&2
      exit 1
    fi
    cat "$PC_CODEX_MARKETS"; exit 0 ;;
  'plugin list --json'*)
    [ "${PC_CODEX_LIST_LOG:-}" != 1 ] || printf '%s\n' "$*" >>"$PC_CODEX_LOG"
    if [ "${4:-}" = -m ]; then
      if [ "${PC_CODEX_OLD:-}" = 1 ]; then
        printf "error: unexpected argument '-m' found\n" >&2
        exit 2
      fi
      if [ "${PC_CODEX_SCOPE_FAIL:-}" = 1 ]; then
        printf '%s\n' 'Error: failed to load configured marketplace snapshot(s)' >&2
        exit 1
      fi
      jq --arg name "$5" '{installed: [.installed[] | select(.marketplaceName == $name)]}' \
        "$PC_CODEX_INSTALLED"
    elif [ "${PC_CODEX_BROKEN:-}" = 1 ]; then
      printf '%s\n' 'Error: failed to load configured marketplace snapshot(s):' \
        '- `dotnet-agent-skills` at …/.tmp/marketplaces/dotnet-agent-skills: marketplace root does not contain a supported manifest' >&2
      exit 1
    else
      cat "$PC_CODEX_INSTALLED"
    fi
    exit 0 ;;
esac
# Roundhouse must never drive Codex's own updates.
printf 'FORBIDDEN %s\n' "$*" >>"$PC_CODEX_LOG"
exit 64
SH
    chmod +x "$pc/bin/codex"
    pc_upstream codex-up >/dev/null
    pc_codex_head=$(pc_git -C "$pc/codex-up-work" rev-parse HEAD)
    mkdir -p "$pc/codex-root"
    export PC_CODEX_MARKETS="$pc/codex-markets.json" PC_CODEX_LOG="$pc/codex.log" \
      PC_CODEX_SYNC_TO="$pc/codex-sync-to" PC_CODEX_ROOT="$pc/codex-root" \
      PC_CODEX_INSTALLED="$pc/codex-installed.json" CODEX_HOME="$pc/codex-sync-home"
    mkdir -p "$CODEX_HOME/plugins/cache/novotnyllc/inrepo/1/.codex-plugin"
    printf '%s\n' '{"name":"inrepo","version":"1"}' \
      >"$CODEX_HOME/plugins/cache/novotnyllc/inrepo/1/.codex-plugin/plugin.json"
    printf 'old\n' >"$CODEX_HOME/plugins/cache/novotnyllc/inrepo/1/README.md"
    # demo is pinned (waited on until reinstalled); loose is an unpinned
    # remote entry with no identity in the catalog — disabled here, so the
    # marketplace can be confirmed; enabled below, it leaves it unconfirmed.
    printf '%s\n' '{"installed":[
      {"pluginId":"demo@novotnyllc","name":"demo","marketplaceName":"novotnyllc","version":"1","installed":true,"enabled":true,"source":{"source":"git-subdir","sha":"old"}},
      {"pluginId":"loose@novotnyllc","name":"loose","marketplaceName":"novotnyllc","version":"1","installed":true,"enabled":false,"source":{"source":"url"}},
      {"pluginId":"inrepo@novotnyllc","name":"inrepo","marketplaceName":"novotnyllc","version":"1","installed":true,"enabled":true,"source":{"source":"local"}}]}' \
      >"$PC_CODEX_INSTALLED"
    jq -n --arg root "$pc/codex-root" --arg url "$pc/codex-up.git" '{marketplaces: [
      {name: "novotnyllc", root: $root, marketplaceSource: {sourceType: "git", source: $url}},
      {name: "openai-bundled", root: "/bundled", marketplaceSource: {sourceType: "local", source: "/bundled"}}]}' \
      >"$PC_CODEX_MARKETS"
    (
      PATH="$pc/bin:$PATH"
      # Local and remote-catalog marketplaces advance with Codex itself.
      [ "$(fleet_plugins_codex_markets | tr "$us" '|')" = \
        "novotnyllc|$pc/codex-up.git||$pc/codex-root" ] ||
        fail "the Codex Git marketplaces were wrong: $(fleet_plugins_codex_markets)"
      # Full pass: Codex syncs to the upstream head; the head is remembered.
      printf '%s\n' "$pc_codex_head" >"$PC_CODEX_SYNC_TO"
      : >"$PC_CODEX_LOG"
      pc_out=$(fleet_plugins_refresh "$pc/store" vireo '{}' '{}' full "$pc")
      [ "$(cat "$PC_CODEX_LOG")" = app-server ] ||
        fail "the pass did more than start Codex's own sync: $(tr '\n' ';' <"$PC_CODEX_LOG")"
      [ "$(fleet_plugins_memo_read codex novotnyllc attempted)" = "$pc_codex_head" ] ||
        fail "a Codex sync that reached the upstream head was not remembered: $pc_out"
      # The probe now reads Codex as current.
      ! fleet_plugins_probe ||
        fail "a marketplace Codex had synced still read as moved: $fleet_plugins_moved"
      # Upstream moves; Codex's sync does not get there this pass: nothing is
      # remembered, so the next pass asks again, and the pass says so.
      pc_codex_head=$(pc_commit codex-up 'a release')
      : >"$PC_CODEX_SYNC_TO"
      : >"$PC_CODEX_LOG"
      fleet_plugins_probe || fail "a moved Codex marketplace did not read as moved"
      pc_out=$(ROUNDHOUSE_CODEX_SYNC_WAIT_MS=1500 \
        fleet_plugins_refresh "$pc/store" vireo '{}' '{}' fast "$pc")
      [ "$(cat "$PC_CODEX_LOG")" = app-server ] ||
        fail "the fast pass did more than start Codex's own sync: $(tr '\n' ';' <"$PC_CODEX_LOG")"
      [ "$(fleet_plugins_memo_read codex novotnyllc attempted)" != "$pc_codex_head" ] ||
        fail "a Codex sync that never happened was remembered as done"
      case $pc_out in
        *'hold  marketplace novotnyllc (codex) — Codex did not sync it'*) ;;
        *) fail "a Codex sync that did not reach the head was not reported: $pc_out" ;;
      esac
      # The next fast pass, with Codex reaching it, remembers it.
      printf '%s\n' "$pc_codex_head" >"$PC_CODEX_SYNC_TO"
      fleet_plugins_probe || fail "an unsynced Codex marketplace stopped reading as moved"
      fleet_plugins_refresh "$pc/store" vireo '{}' '{}' fast "$pc" >/dev/null
      [ "$(fleet_plugins_memo_read codex novotnyllc attempted)" = "$pc_codex_head" ] ||
        fail "a fast-pass Codex sync was not remembered"
      # A marketplace too big to clone within Codex's 30s limit: here a full
      # clone fails ("early EOF") and only a partial one (--filter=blob:none)
      # finishes. Roundhouse's app server must make Codex's own clone partial,
      # or the marketplace is held for good; ROUNDHOUSE_CODEX_FULL_CLONE=1
      # leaves Codex's clone alone and shows the hold.
      (
        mkdir -p "$pc/gitbin" "$pc/shim-tmp"
        cat >"$pc/gitbin/git" <<SH
#!/usr/bin/env bash
case " \$* " in
  *' clone '*)
    printf '%s\\n' "\$*" >>"\$PC_GIT_LOG"
    case " \$* " in
      *' --filter=blob:none '*) ;;
      *) printf '%s\\n' 'fatal: early EOF' >&2; exit 128 ;;
    esac ;;
esac
exec "$REAL_GIT" "\$@"
SH
        chmod +x "$pc/gitbin/git"
        pc_git --git-dir="$pc/codex-up.git" config uploadpack.allowFilter true
        pc_codex_head=$(pc_commit codex-up 'a marketplace too big for a full clone')
        printf '%s\n' "$pc_codex_head" >"$PC_CODEX_SYNC_TO"
        printf 'novotnyllc%s%s%s%s\n' "$us" "$pc_codex_head" "$us" "$pc/codex-root" \
          >"$pc/sync-targets"
        PATH="$pc/gitbin:$PATH"
        TMPDIR="$pc/shim-tmp"
        export PATH TMPDIR PC_GIT_LOG="$pc/git-clones.log" \
          PC_CODEX_CLONE_SRC="file://$pc/codex-up.git" PC_CODEX_CLONE_DEST="$pc/codex-cloned"
        rm -rf "$PC_CODEX_CLONE_DEST"
        : >"$PC_GIT_LOG"
        pc_out=$(ROUNDHOUSE_CODEX_FULL_CLONE=1 ROUNDHOUSE_CODEX_SYNC_WAIT_MS=2500 \
          fleet_plugins_codex_sync "$pc/sync-targets")
        grep -Fq 'clone' "$PC_GIT_LOG" && ! grep -Fq 'filter' "$PC_GIT_LOG" ||
          fail "the opt-out did not leave Codex's clone alone: $(cat "$PC_GIT_LOG")"
        [ "$(fleet_plugins_memo_read codex novotnyllc attempted)" != "$pc_codex_head" ] ||
          fail "a marketplace whose full clone failed was remembered as synced"
        case $pc_out in
          *'hold  marketplace novotnyllc (codex) — Codex did not sync it'*) ;;
          *) fail "a marketplace too big to clone was not held: $pc_out" ;;
        esac
        rm -rf "$PC_CODEX_CLONE_DEST"
        : >"$PC_GIT_LOG"
        pc_out=$(ROUNDHOUSE_CODEX_SYNC_WAIT_MS=5000 \
          fleet_plugins_codex_sync "$pc/sync-targets")
        grep -Fq -- '-c safe.bareRepository=explicit clone --filter=blob:none' "$PC_GIT_LOG" ||
          fail "Codex's marketplace clone was not made partial: $(cat "$PC_GIT_LOG")"
        [ "$(pc_git -C "$PC_CODEX_CLONE_DEST" config remote.origin.partialclonefilter)" = blob:none ] ||
          fail "the marketplace clone is not a partial clone"
        [ "$(pc_git -C "$PC_CODEX_CLONE_DEST" rev-parse HEAD)" = "$pc_codex_head" ] ||
          fail "the partial clone did not reach the wanted revision"
        [ "$(fleet_plugins_memo_read codex novotnyllc attempted)" = "$pc_codex_head" ] ||
          fail "a marketplace Codex cloned partially was not remembered: $pc_out"
        [ -z "$(ls -A "$pc/shim-tmp")" ] || fail "the git shim directory was left behind"
      )
      # One startup syncs every marketplace. A slow root missing its
      # deadline must not discard the result for a fast root that finished.
      (
        pc_codex_head=$(pc_commit codex-up 'one fast marketplace')
        printf '%s\n' "$pc_codex_head" >"$PC_CODEX_SYNC_TO"
        mkdir -p "$pc/codex-slow"
        jq --arg root "$pc/codex-slow" '.marketplaces += [{name: "slow", root: $root}]' \
          "$PC_CODEX_MARKETS" >"$pc/markets.next"
        mv "$pc/markets.next" "$PC_CODEX_MARKETS"
        printf 'novotnyllc%s%s%s%s\nslow%s%s%s%s\n' \
          "$us" "$pc_codex_head" "$us" "$pc/codex-root" \
          "$us" "$pc_codex_head" "$us" "$pc/codex-slow" >"$pc/sync-targets"
        # Capture the real bound while keeping the helper and watchdog real.
        eval "pc_$(declare -f run_bounded)"
        run_bounded() {
          # The shell's deadline must leave the helper time to report roots.
          printf '%s %s\n' "$1" "$ROUNDHOUSE_CODEX_SYNC_WAIT_MS" >"$pc/sync-bound"
          if [ "${pc_capture_only:-false}" = true ]; then
            printf '{"missing":[],"unconfirmed":[]}\n'
            return 0
          fi
          pc_run_bounded "$@"
        }
        : >"$PC_CODEX_LOG"
        pc_out=$(ROUNDHOUSE_CODEX_SYNC_WAIT_MS=2500 fleet_plugins_codex_sync "$pc/sync-targets")
        [ "$(cat "$PC_CODEX_LOG")" = app-server ] || fail "sync started more than one app server"
        [ "$(fleet_plugins_memo_read codex novotnyllc attempted)" = "$pc_codex_head" ] ||
          fail "a slow marketplace prevented a finished marketplace from being remembered: $pc_out"
        [ "$(fleet_plugins_memo_read codex slow attempted)" != "$pc_codex_head" ] ||
          fail "a marketplace that missed the deadline was remembered"
        case $pc_out in
          *'hold  marketplace slow (codex) — Codex did not sync it'*) ;;
          *) fail "the slow marketplace was not held: $pc_out" ;;
        esac
        read -r pc_bound pc_wait <"$pc/sync-bound"
        [ "$pc_wait" -eq 2500 ] && [ "$((pc_bound * 1000))" -gt "$pc_wait" ] &&
          [ "$pc_bound" -le "$(run_bounded_seconds install)" ] ||
          fail "the outer sync bound did not exceed the effective wait inside the install ceiling"
        pc_capture_only=true fleet_plugins_codex_sync "$pc/sync-targets" >/dev/null
        read -r pc_bound pc_wait <"$pc/sync-bound"
        [ "$pc_wait" -eq 180000 ] && [ "$((pc_bound * 1000))" -gt "$pc_wait" ] ||
          fail "the default sync wait was not 180s inside a longer outer bound"
        pc_capture_only=true ROUNDHOUSE_CODEX_SYNC_WAIT_MS=1800000 \
          fleet_plugins_codex_sync "$pc/sync-targets" >/dev/null
        read -r pc_bound pc_wait <"$pc/sync-bound"
        [ "$pc_bound" -eq "$(run_bounded_seconds install)" ] &&
          [ "$((pc_bound * 1000))" -gt "$pc_wait" ] ||
          fail "an oversized sync wait did not leave overhead inside the install ceiling"
        jq 'del(.marketplaces[] | select(.name == "slow"))' "$PC_CODEX_MARKETS" >"$pc/markets.next"
        mv "$pc/markets.next" "$PC_CODEX_MARKETS"
      )
      # A configured marketplace without a snapshot breaks the whole list,
      # but scoped listings still let a completed sibling be remembered.
      (
        : >"$PC_CODEX_SYNC_TO"
        jq --arg root "$pc/codex-broken" '.marketplaces += [{name: "dotnet-agent-skills", root: $root}]' \
          "$PC_CODEX_MARKETS" >"$pc/markets.next"
        mv "$pc/markets.next" "$PC_CODEX_MARKETS"
        pc_good_head=$(fleet_plugins_codex_revision "$pc/codex-root")
        printf 'novotnyllc%s%s%s%s\ndotnet-agent-skills%s%s%s%s\n' \
          "$us" "$pc_good_head" "$us" "$pc/codex-root" \
          "$us" "$pc_good_head" "$us" "$pc/codex-broken" >"$pc/sync-targets"
        rm -f "$(fleet_plugins_memo_path codex novotnyllc attempted)"
        : >"$PC_CODEX_LOG"
        pc_out=$(PC_CODEX_BROKEN=1 PC_CODEX_LIST_LOG=1 ROUNDHOUSE_CODEX_SYNC_WAIT_MS=1000 \
          fleet_plugins_codex_sync "$pc/sync-targets" "$pc/codex-sync-held")
        grep -Fqx 'plugin list --json -m novotnyllc' "$PC_CODEX_LOG" &&
          ! grep -Fqx 'plugin list --json' "$PC_CODEX_LOG" ||
          fail "sync used the broken whole listing instead of the scoped listing"
        [ "$(fleet_plugins_memo_read codex novotnyllc attempted)" = "$pc_good_head" ] ||
          fail "a broken marketplace made a completed sibling pending: $pc_out"
        [ "$(cat "$pc/codex-sync-held")" = dotnet-agent-skills ] ||
          fail "a broken marketplace was not held alone: $pc_out"
        case $pc_out in
          *'  codex sync: '*"$pc/codex-broken"*'revision mismatch'*) ;;
          *) fail "the helper's missing-root reason did not reach pass output: $pc_out" ;;
        esac
        # Both the post-update approval and steady-state check stop before
        # their first per-plugin query for a marketplace held by this sync.
        fleet_run_codex_sync_holds=$pc/codex-sync-held
        pc_saved_codex_home=${CODEX_HOME-}
        export CODEX_HOME=$pc/held-codex-home
        mkdir -p "$CODEX_HOME/plugins/cache/dotnet-agent-skills/demo"
        # A Claude-only plugin from the held marketplace (no Codex copy) is
        # not held: the ownership check finds nothing for Codex to settle.
        pc_status=0
        pc_out=$(PC_CODEX_LIST_LOG=1 fleet_run_approve_plugin_hooks claudeonly@dotnet-agent-skills "$pc_good_head") ||
          pc_status=$?
        [ "$pc_status" -eq 0 ] && case $pc_out in *'did not sync this pass'*) false ;; *) true ;; esac ||
          fail "a Claude-only plugin was held by its marketplace's Codex sync (got $pc_status): $pc_out"
        # Nor is a copy disabled in Codex: it runs no hooks.
        mkdir -p "$CODEX_HOME/plugins/cache/dotnet-agent-skills/off"
        printf '[plugins."off@dotnet-agent-skills"]\nenabled = false\n\n[plugins."demo@dotnet-agent-skills"]\nenabled = true\n' \
          >"$CODEX_HOME/config.toml"
        for pc_check in fleet_run_approve_plugin_hooks fleet_run_codex_hooks_settled; do
          pc_out=$(PC_CODEX_LIST_LOG=1 "$pc_check" off@dotnet-agent-skills "$pc_good_head" 2>&1) || :
          case $pc_out in *'did not sync this pass'*)
            fail "a plugin disabled in Codex was held by its marketplace's Codex sync in $pc_check: $pc_out" ;;
          esac
        done
        fleet_run_codex_sync_skipped=false
        for pc_check in fleet_run_approve_plugin_hooks fleet_run_codex_hooks_settled; do
          : >"$PC_CODEX_LOG"
          pc_status=0
          pc_out=$(PC_CODEX_LIST_LOG=1 "$pc_check" demo@dotnet-agent-skills "$pc_good_head") ||
            pc_status=$?
          [ "$pc_status" -eq 74 ] && [ ! -s "$PC_CODEX_LOG" ] &&
            [ "$pc_out" = '  hold  plugin demo@dotnet-agent-skills (codex) — marketplace dotnet-agent-skills did not sync this pass; skipped' ] ||
            fail "a held marketplace paid a per-plugin query in $pc_check (got $pc_status): $pc_out $(cat "$PC_CODEX_LOG")"
        done
        # The item loop preserves its transient hold and journal, without
        # adding a second generic hold line after the specific skip reason.
        (
          fleet_run_runtime_hold() { printf '%s\n' "$2" >"$pc/skipped-hold"; }
          fleet_run_journal_queue() { printf '%s\n' "$5" >"$pc/skipped-journal"; }
          pc_status=0
          PC_CODEX_LIST_LOG=1 fleet_run_approve_plugin_hooks demo@dotnet-agent-skills \
            "$pc_good_head" || pc_status=$?
          [ "$pc_status" -eq 74 ] || fail "a skipped plugin lost its transient status"
          fleet_run_apply_held "$pc/store" vireo '{}' plugins.demo plugins digest \
            "$pc_status" "$pc" now '{}'
        ) >"$pc/skipped-output"
        [ "$(wc -l <"$pc/skipped-output")" -eq 1 ] &&
          grep -Fqx '  hold  plugin demo@dotnet-agent-skills (codex) — marketplace dotnet-agent-skills did not sync this pass; skipped' \
            "$pc/skipped-output" &&
          [ "$(cat "$pc/skipped-hold")" = 'apply status 74' ] &&
          [ "$(cat "$pc/skipped-journal")" = held ] ||
          fail "a skipped plugin lost its hold or journal, or printed duplicate hold lines"
        if [ -n "$pc_saved_codex_home" ]; then export CODEX_HOME=$pc_saved_codex_home; else unset CODEX_HOME; fi
        # A warning has no response id. Once Codex gives up, the helper must
        # return the root as missing without paying the ten-second wait.
        pc_status=0
        pc_started=$SECONDS
        pc_out=$(PC_CODEX_WARNING=dotnet-agent-skills ROUNDHOUSE_CODEX_SYNC_WAIT_MS=10000 \
          node "$script_dir/codex-plugin-hooks.mjs" sync \
          "$pc/codex-broken" "$pc_good_head" 2>"$pc/sync-warning") || pc_status=$?
        [ "$pc_status" -eq 75 ] && [ "$((SECONDS - pc_started))" -lt 6 ] &&
          [ "$(printf '%s\n' "$pc_out" | jq -c '.missing')" = "[\"$pc/codex-broken\"]" ] ||
          fail "a no-id clone warning did not end the target wait early (got $pc_status): $pc_out"
        grep -Fq 'could not update marketplace `dotnet-agent-skills`' "$pc/sync-warning" ||
          fail "the clone warning was not written to stderr"
        # Failure state survives eviction from the bounded warning log.
        pc_status=0
        pc_started=$SECONDS
        pc_out=$(PC_CODEX_WARNING=dotnet-agent-skills PC_CODEX_WARNING_BURST=1 \
          ROUNDHOUSE_CODEX_SYNC_WAIT_MS=10000 node "$script_dir/codex-plugin-hooks.mjs" sync \
          "$pc/codex-broken" "$pc_good_head" 2>"$pc/sync-warning") || pc_status=$?
        [ "$pc_status" -eq 75 ] && [ "$((SECONDS - pc_started))" -lt 6 ] &&
          [ "$(printf '%s\n' "$pc_out" | jq -c '.missing')" = "[\"$pc/codex-broken\"]" ] ||
          fail "evicting the clone warning made its target wait again (got $pc_status): $pc_out"
        [ "$(grep -c '^warning:' "$pc/sync-warning")" -eq 20 ] ||
          fail "the app-server warning log was not bounded to twenty entries"
        # Older Codex rejects -m: the successful whole listing remains usable.
        pc_out=$(PC_CODEX_OLD=1 node "$script_dir/codex-plugin-hooks.mjs" sync \
          "$pc/codex-root" "$pc_good_head") || fail "the old-Codex listing fallback failed: $pc_out"
        [ "$(printf '%s\n' "$pc_out" | jq -r '.synced')" -eq 1 ] ||
          fail "the old-Codex fallback did not confirm the root: $pc_out"
        jq 'del(.marketplaces[] | select(.name == "dotnet-agent-skills"))' "$PC_CODEX_MARKETS" \
          >"$pc/markets.next"
        mv "$pc/markets.next" "$PC_CODEX_MARKETS"
      )
      # A failed marketplace listing can name only direct Codex snapshot
      # roots; a successful scoped listing must still prove the good one.
      (
        : >"$PC_CODEX_SYNC_TO"
        pc_good_root=$CODEX_HOME/.tmp/marketplaces/good
        pc_broken_root=$CODEX_HOME/.tmp/marketplaces/dotnet-agent-skills
        pc_outside_root=$pc/outside/good
        mkdir -p "$(dirname "$pc_good_root")" "$(dirname "$pc_outside_root")"
        cp -R "$pc/codex-root" "$pc_good_root"
        cp -R "$pc/codex-root" "$pc_outside_root"
        pc_good_head=$(fleet_plugins_codex_revision "$pc_good_root")
        jq '.installed = [.installed[0] | .pluginId = "demo@good" |
          .marketplaceName = "good"]' "$PC_CODEX_INSTALLED" >"$pc/fallback-installed.json"
        export PC_CODEX_INSTALLED="$pc/fallback-installed.json" \
          PC_CODEX_MARKETS_BROKEN=1 PC_CODEX_BROKEN=1 PC_CODEX_LIST_LOG=1
        pc_status=0
        pc_out=$(codex plugin list --json 2>"$pc/fallback-list-error") || pc_status=$?
        [ "$pc_status" -eq 1 ] &&
          grep -Fq 'Error: failed to load configured marketplace snapshot(s):' "$pc/fallback-list-error" ||
          fail "the fallback fixture's unscoped plugin listing did not fail"
        : >"$PC_CODEX_LOG"
        pc_status=0
        pc_out=$(ROUNDHOUSE_CODEX_SYNC_WAIT_MS=1000 node "$script_dir/codex-plugin-hooks.mjs" sync \
          "$pc_good_root" "$pc_good_head" "$pc_broken_root" "$pc_good_head" \
          "$pc_outside_root" "$pc_good_head") || pc_status=$?
        [ "$pc_status" -eq 75 ] &&
          [ "$pc_out" = "{\"synced\":1,\"missing\":[\"$pc_broken_root\",\"$pc_outside_root\"],\"unconfirmed\":[]}" ] ||
          fail "failed marketplace listing did not isolate the good snapshot (got $pc_status): $pc_out"
        grep -Fqx 'plugin list --json -m good' "$PC_CODEX_LOG" &&
          ! grep -Fqx 'plugin list --json' "$PC_CODEX_LOG" ||
          fail "snapshot fallback did not prove the good marketplace with its scoped listing"
        printf 'good%s%s%s%s\ndotnet-agent-skills%s%s%s%s\noutside%s%s%s%s\n' \
          "$us" "$pc_good_head" "$us" "$pc_good_root" \
          "$us" "$pc_good_head" "$us" "$pc_broken_root" \
          "$us" "$pc_good_head" "$us" "$pc_outside_root" >"$pc/fallback-targets"
        rm -f "$(fleet_plugins_memo_path codex good attempted)"
        pc_out=$(ROUNDHOUSE_CODEX_SYNC_WAIT_MS=1000 \
          fleet_plugins_codex_sync "$pc/fallback-targets" "$pc/fallback-held")
        [ "$(fleet_plugins_memo_read codex good attempted)" = "$pc_good_head" ] &&
          [ -z "$(fleet_plugins_memo_read codex dotnet-agent-skills attempted)" ] &&
          [ -z "$(fleet_plugins_memo_read codex outside attempted)" ] ||
          fail "failed marketplace listing remembered the wrong sync heads: $pc_out"
        [ "$(cat "$pc/fallback-held")" = "$(printf 'dotnet-agent-skills\noutside\n')" ] ||
          fail "failed marketplace listing did not hold only the broken and outside roots: $pc_out"
      )
      # Per-plugin queries isolate the healthy marketplace too. Both readers
      # share its cached listing, and invalidation discards that scoped entry.
      (
        jq '.installed = [.installed[0] | .pluginId = "demo@good" |
          .marketplaceName = "good" | .enabled = false]' "$PC_CODEX_INSTALLED" >"$pc/good.json"
        export PC_CODEX_INSTALLED="$pc/good.json" PC_CODEX_BROKEN=1 PC_CODEX_LIST_LOG=1
        fleet_run_apply_ctx=$pc/list-cache
        mkdir -p "$fleet_run_apply_ctx"
        : >"$PC_CODEX_LOG"
        fleet_run_approve_plugin_hooks demo@good "$pc_codex_head" &&
          fleet_run_codex_hooks_settled demo@good "$pc_codex_head" ||
          fail "a healthy marketplace's per-plugin approval or settlement was held"
        [ "$(cat "$PC_CODEX_LOG")" = 'plugin list --json -m good' ] ||
          fail "per-plugin queries did not share the healthy scoped listing"
        fleet_run_cli_invalidate
        fleet_run_codex_record demo@good >/dev/null || fail "the scoped record could not be reread"
        [ "$(wc -l <"$PC_CODEX_LOG")" -eq 2 ] ||
          fail "Codex cache invalidation left the per-marketplace listing cached"
        fleet_run_cli_invalidate
        : >"$PC_CODEX_LOG"
        pc_status=0
        PC_CODEX_SCOPE_FAIL=1 fleet_run_codex_record demo@good >/dev/null || pc_status=$?
        [ "$pc_status" -eq 74 ] &&
          [ "$(cat "$PC_CODEX_LOG")" = 'plugin list --json -m good' ] ||
          fail "a failed scoped snapshot used the global fallback or lost its transient hold"
        : >"$PC_CODEX_LOG"
        unset PC_CODEX_BROKEN
        pc_out=$(PC_CODEX_OLD=1 fleet_run_codex_record_state demo@good '') ||
          fail "the older CLI's per-plugin fallback failed"
        [ "$pc_out" = match ] &&
          [ "$(grep -Fxc 'plugin list --json -m good' "$PC_CODEX_LOG")" -eq 1 ] &&
          [ "$(grep -Fxc 'plugin list --json' "$PC_CODEX_LOG")" -eq 1 ] ||
          fail "the older CLI's per-plugin fallback did not try each listing once"
      )
      # Sync diagnostics are advisory, bounded and redacted even when the
      # helper fails. Keep the watchdog real in the other fixtures.
      (
        run_bounded() {
          for pc_line in $(seq 1 30); do
            printf 'diagnostic %s %0300d\n' "$pc_line" 0 >&2
          done
          printf '%s\n' 'https://u:p@example.invalid ghp_plantedSecret Bearer plantedBearer github_pat_plantedPat sk-plantedKey xoxb-plantedSlack' >&2
          printf '{"synced":0,"missing":["%s"],"unconfirmed":[]}\n' "$pc/codex-root"
          return 75
        }
        printf 'novotnyllc%s%s%s%s\n' "$us" "$pc_codex_head" "$us" "$pc/codex-root" >"$pc/sync-targets"
        fleet_plugins_codex_sync "$pc/sync-targets" >"$pc/sync-diagnostics"
        sed -n 's/^  codex sync: //p' "$pc/sync-diagnostics" >"$pc/sync-diagnostic-body"
        [ -s "$pc/sync-diagnostic-body" ] &&
          [ "$(wc -l <"$pc/sync-diagnostic-body")" -le 20 ] &&
          [ "$(wc -c <"$pc/sync-diagnostic-body")" -le 4096 ] ||
          fail "helper stderr did not reach pass output within its bounds"
        ! grep -Eq 'ghp_|https://u:p@|plantedBearer|github_pat_|sk-planted|xoxb-' "$pc/sync-diagnostics" ||
          fail "helper diagnostics exposed planted credentials"
        grep -Fq 'https://***@example.invalid' "$pc/sync-diagnostics" ||
          fail "helper diagnostics did not redact URL userinfo"
      )
      # Codex records the revision before it reinstalls: a sync whose
      # reinstall is still running at the deadline is NOT done. Nothing is
      # remembered and the pass says so; a slower reinstall inside the
      # deadline is waited for.
      pc_codex_head=$(pc_commit codex-up 'a slow release')
      printf '%s\n' "$pc_codex_head" >"$PC_CODEX_SYNC_TO"
      pc_status=0
      pc_out=$(PC_CODEX_REINSTALL_DELAY=6 ROUNDHOUSE_CODEX_SYNC_WAIT_MS=2500 \
        node "$script_dir/codex-plugin-hooks.mjs" sync "$pc/codex-root" "$pc_codex_head") ||
        pc_status=$?
      [ "$pc_status" -eq 75 ] ||
        fail "a sync reported done while the plugin was still being reinstalled (got $pc_status): $pc_out"
      [ "$(jq -r '.installed[] | select(.name == "demo") | .source.sha' "$PC_CODEX_INSTALLED")" != \
        "$pc_codex_head" ] || fail "the slow-reinstall fixture reinstalled inside the deadline"
      pc_out=$(PC_CODEX_REINSTALL_DELAY=6 ROUNDHOUSE_CODEX_SYNC_WAIT_MS=2500 \
        fleet_plugins_refresh "$pc/store" vireo '{}' '{}' full "$pc")
      [ "$(fleet_plugins_memo_read codex novotnyllc attempted)" != "$pc_codex_head" ] ||
        fail "a sync whose reinstall had not finished was remembered as done"
      pc_out=$(PC_CODEX_REINSTALL_DELAY=2 \
        node "$script_dir/codex-plugin-hooks.mjs" sync "$pc/codex-root" "$pc_codex_head") ||
        fail "a sync whose reinstall finished inside the deadline failed: $pc_out"
      [ "$(jq -r '.installed[] | select(.name == "demo") | .source.sha' "$PC_CODEX_INSTALLED")" = \
        "$pc_codex_head" ] || fail "sync returned before the plugin was reinstalled"
      # An in-repo plugin whose contents changed WITHOUT a version bump is
      # done only when its installed tree is byte-identical to the clone's:
      # the same version is not proof the reinstall finished.
      pc_codex_head=$(pc_commit codex-up 'same version, new contents')
      printf '%s\n' "$pc_codex_head" >"$PC_CODEX_SYNC_TO"
      pc_status=0
      pc_out=$(PC_CODEX_INREPO_DELAY=6 ROUNDHOUSE_CODEX_SYNC_WAIT_MS=2500 \
        node "$script_dir/codex-plugin-hooks.mjs" sync "$pc/codex-root" "$pc_codex_head") ||
        pc_status=$?
      [ "$pc_status" -eq 75 ] ||
        fail "a sync reported done while an in-repo plugin was still being reinstalled (got $pc_status): $pc_out"
      [ "$(cat "$CODEX_HOME/plugins/cache/novotnyllc/inrepo/1/README.md")" != "$pc_codex_head" ] ||
        fail "the slow in-repo fixture reinstalled inside the deadline"
      pc_out=$(PC_CODEX_INREPO_DELAY=2 \
        node "$script_dir/codex-plugin-hooks.mjs" sync "$pc/codex-root" "$pc_codex_head") ||
        fail "an in-repo reinstall inside the deadline was not waited for: $pc_out"
      [ "$(cat "$CODEX_HOME/plugins/cache/novotnyllc/inrepo/1/README.md")" = "$pc_codex_head" ] ||
        fail "sync returned before the in-repo plugin was reinstalled"
      ! grep -q FORBIDDEN "$PC_CODEX_LOG" ||
        fail "Roundhouse drove a Codex upgrade or install: $(tr '\n' ';' <"$PC_CODEX_LOG")"
    )
    # A Windows task passes the resolved Codex executable, as approve/update
    # take it: sync starts exactly that one, not the `codex` on PATH (here,
    # the fixture's stub, which never writes this log).
    pc_codex_head=$(pc_commit codex-up 'another release')
    printf '%s\n' "$pc_codex_head" >"$PC_CODEX_SYNC_TO"
    : >"$PC_CODEX_LOG"
    pc_out=$(node "$script_dir/codex-plugin-hooks.mjs" sync \
      --codex-executable "$pc/bin/codex" "$pc/codex-root" "$pc_codex_head") ||
      fail "sync with an explicit Codex executable failed: $pc_out"
    [ "$(cat "$PC_CODEX_LOG")" = app-server ] && [ "$pc_out" = '{"synced":1,"missing":[],"unconfirmed":[]}' ] ||
      fail "sync did not start the named Codex executable: $pc_out $(tr '\n' ';' <"$PC_CODEX_LOG")"
    # An ENABLED unpinned remote install has no identity to wait on: the root
    # syncs but is UNCONFIRMED, the server is held open for its grace, and the
    # pass does not remember the head, so the next pass syncs it again.
    jq '(.installed[] | select(.name == "loose") | .enabled) = true' "$PC_CODEX_INSTALLED" \
      >"$PC_CODEX_INSTALLED.tmp" && mv "$PC_CODEX_INSTALLED.tmp" "$PC_CODEX_INSTALLED"
    pc_status=0
    pc_out=$(ROUNDHOUSE_CODEX_UNCONFIRMED_GRACE_MS=200 node "$script_dir/codex-plugin-hooks.mjs" sync \
      --codex-executable "$pc/bin/codex" "$pc/codex-root" "$pc_codex_head") || pc_status=$?
    [ "$pc_status" -eq 0 ] &&
      [ "$(printf '%s' "$pc_out" | jq -c '[.synced, .missing, .unconfirmed]')" = "[1,[],[\"$pc/codex-root\"]]" ] ||
      fail "an enabled unpinned install did not leave the root unconfirmed (got $pc_status): $pc_out"
    (
      PATH="$pc/bin:$PATH"
      pc_codex_head=$(pc_commit codex-up 'an unpinned release')
      printf '%s\n' "$pc_codex_head" >"$PC_CODEX_SYNC_TO"
      fleet_plugins_probe || fail "a moved Codex marketplace did not read as moved"
      pc_out=$(ROUNDHOUSE_CODEX_UNCONFIRMED_GRACE_MS=200 \
        fleet_plugins_refresh "$pc/store" vireo '{}' '{}' fast "$pc")
      [ "$(fleet_plugins_memo_read codex novotnyllc attempted)" != "$pc_codex_head" ] ||
        fail "an unconfirmed Codex sync was remembered as done: $pc_out"
      # ...but it is not HELD: the marketplace reached its head, so its
      # plugins' Codex work still runs this pass, and the log says why.
      printf 'novotnyllc%s%s%s%s\n' "$us" "$pc_codex_head" "$us" "$pc/codex-root" >"$pc/unconfirmed-targets"
      pc_out=$(ROUNDHOUSE_CODEX_UNCONFIRMED_GRACE_MS=200 \
        fleet_plugins_codex_sync "$pc/unconfirmed-targets" "$pc/unconfirmed-held")
      [ ! -s "$pc/unconfirmed-held" ] ||
        fail "an unconfirmed Codex marketplace was held for this pass: $pc_out"
      case $pc_out in
        *'  sync  marketplace novotnyllc (codex) — at '*'unpinned plugin cannot be confirmed'*) ;;
        *) fail "an unconfirmed Codex marketplace did not say why it is not remembered: $pc_out" ;;
      esac
      case $pc_out in
        *'  codex sync: '*"$pc/codex-root: unconfirmed"*"wanted $pc_codex_head"*) ;;
        *) fail "the helper's per-root result did not reach pass output: $pc_out" ;;
      esac
      [ "$(fleet_plugins_memo_read codex novotnyllc attempted)" != "$pc_codex_head" ] ||
        fail "an unconfirmed Codex sync was remembered as done: $pc_out"
    )
    jq '(.installed[] | select(.name == "loose") | .enabled) = false' "$PC_CODEX_INSTALLED" \
      >"$PC_CODEX_INSTALLED.tmp" && mv "$PC_CODEX_INSTALLED.tmp" "$PC_CODEX_INSTALLED"
    # #97: an ENABLED install the refreshed catalog no longer lists (removed
    # or renamed upstream) has no identity to wait on either: UNCONFIRMED,
    # never current, so its head is not remembered and fast passes retry.
    jq '.installed += [{pluginId: "gone@novotnyllc", name: "gone", marketplaceName: "novotnyllc",
      version: "1", installed: true, enabled: true, source: {source: "git-subdir", sha: "old"}}]' \
      "$PC_CODEX_INSTALLED" >"$PC_CODEX_INSTALLED.tmp" && mv "$PC_CODEX_INSTALLED.tmp" "$PC_CODEX_INSTALLED"
    pc_status=0
    pc_out=$(ROUNDHOUSE_CODEX_UNCONFIRMED_GRACE_MS=200 node "$script_dir/codex-plugin-hooks.mjs" sync \
      --codex-executable "$pc/bin/codex" "$pc/codex-root" "$(cat "$PC_CODEX_SYNC_TO")") || pc_status=$?
    [ "$pc_status" -eq 0 ] &&
      [ "$(printf '%s' "$pc_out" | jq -c '[.missing, .unconfirmed]')" = "[[],[\"$pc/codex-root\"]]" ] ||
      fail "an enabled install with no catalog entry left the root current, not unconfirmed (got $pc_status): $pc_out"
    jq 'del(.installed[] | select(.name == "gone"))' "$PC_CODEX_INSTALLED" \
      >"$PC_CODEX_INSTALLED.tmp" && mv "$PC_CODEX_INSTALLED.tmp" "$PC_CODEX_INSTALLED"
    # Codex reads other catalog layouts too: a marketplace whose catalog is
    # `.claude-plugin/marketplace.json` alone is confirmed, not left missing.
    rm -rf "$pc/codex-root/.agents"
    pc_status=0
    pc_out=$(PC_CODEX_CATALOG_DIR=.claude-plugin ROUNDHOUSE_CODEX_SYNC_WAIT_MS=8000 \
      node "$script_dir/codex-plugin-hooks.mjs" sync --codex-executable "$pc/bin/codex" \
      "$pc/codex-root" "$(cat "$PC_CODEX_SYNC_TO")") || pc_status=$?
    [ "$pc_status" -eq 0 ] && [ "$(printf '%s' "$pc_out" | jq -c '.missing')" = '[]' ] ||
      fail "a marketplace with a .claude-plugin catalog was left missing (got $pc_status): $pc_out"
    rm -rf "$pc/codex-root/.claude-plugin"

    # The run hands the refresh its whole desired universe (fleet_run_desired:
    # the fold plus tombstones), not the bare fold, which drops `absent`.
    cli_function_body fleet_run_pass | tr -d '\\\n' |
      grep -Fq '"$run_mode" "$run_tmp" "$run_desired"' ||
      fail "the pass does not name its tombstones to the plugin refresh"
    # On conflicted heads the fold is the first head's alone, so the refresh
    # (and its in-place updates of plugins it reads as unowned) waits for the
    # resolution rather than run past another head's hold.
    cli_function_body fleet_run_pass | tr -d '\\\n' |
      grep -Eq 'if \[ "\$run_state" = conflicted \]; then +printf .  hold  plugins — conflicted heads.*else +fleet_plugins_refresh' ||
      fail "the pass refreshes plugins on conflicted heads, past another head's hold"

    # --- Claude: plugins the fleet does not own are updated in place ---
    pc_sha_a=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
    pc_sha_b=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
    # DESIRED is the fold plus its tombstones (`retired: absent`): a
    # tombstone whose uninstall is held is still the fleet's, not an
    # unowned plugin to update. A definition is a fleet item too.
    pc_fold='{"plugins":{"widget":{"state":"enabled","marketplace":"m"},"bare":"enabled","qual@m":"enabled","retired":{"state":"absent","marketplace":"m"}}}'
    pc_defs='{"plugins":{"defined":{"marketplace":"m"}}}'
    fleet_plugins_owned "$pc_fold" "$pc_defs" | LC_ALL=C sort >"$pc/owned"
    printf '%s\n' 'id qual@m' 'id retired@m' 'id widget@m' 'name bare' 'name defined' \
      >"$pc/owned.want"
    cmp -s "$pc/owned" "$pc/owned.want" ||
      fail "the fleet's own plugins were not named: $(tr '\n' ';' <"$pc/owned")"
    jq -n --arg a "$pc_sha_a" '{version: 2, plugins: (
      ["widget", "bare", "qual", "gadget", "current", "retired", "defined"] |
      map({key: "\(.)@m", value: [{scope: "user", version: "1.0.0", gitCommitSha: $a}]}) |
      from_entries)}' >"$HOME/.claude/plugins/installed_plugins.json"
    jq -n --arg a "$pc_sha_a" --arg b "$pc_sha_b" '{available: ((
      ["widget", "bare", "qual", "gadget", "retired", "defined"] |
      map({pluginId: "\(.)@m", version: "1.1.0", source: {source: "git", sha: $b}})) +
      [{pluginId: "current@m", version: "1.0.0", source: {source: "git", sha: $a}}])}' \
      >"$pc/catalog.json"
    : >"$pc/actions"
    fleet_run_marketplace_repair_reset
    pc_out=$(CLAUDE_PLUGIN_CATALOG_FILE="$pc/catalog.json" CLAUDE_PLUGIN_ACTION_LOG="$pc/actions" \
      fleet_plugins_claude_update_unowned "$pc_defs" m "$pc/owned") ||
      fail "a marketplace whose unowned plugins all converged did not report converged: $pc_out"
    [ "$(cat "$pc/actions")" = 'update gadget@m' ] ||
      fail "the unowned update touched a fleet item or a current plugin: $(tr '\n' ';' <"$pc/actions")"
    case $pc_out in
      *'update plugin gadget@m (claude)'*) ;;
      *) fail "the unowned update was not reported: $pc_out" ;;
    esac
    [ "$(jq -r '.plugins["gadget@m"][0].gitCommitSha' \
      "$HOME/.claude/plugins/installed_plugins.json")" = "$pc_sha_b" ] ||
      fail "the unowned plugin did not reach the catalog identity"
    # An update the manager claims and does not deliver is a hold, not done.
    jq --arg a "$pc_sha_a" '.plugins["gadget@m"][0].gitCommitSha = $a' \
      "$HOME/.claude/plugins/installed_plugins.json" >"$pc/installed.next"
    mv "$pc/installed.next" "$HOME/.claude/plugins/installed_plugins.json"
    pc_status=0
    pc_out=$(CLAUDE_PLUGIN_CATALOG_FILE="$pc/catalog.json" CLAUDE_INSTALL_SKIP_RECORD=1 \
      fleet_plugins_claude_update_unowned "$pc_defs" m "$pc/owned") || pc_status=$?
    [ "$pc_status" -ne 0 ] ||
      fail "an unowned update that did not converge reported the marketplace converged"
    case $pc_out in
      *'hold  plugin gadget@m — claude plugin update did not reach the catalog identity'*) ;;
      *) fail "a no-op update read as done: $pc_out" ;;
    esac
    # The pass remembers a Claude marketplace's head only once every update
    # from it converged: a failed one leaves it unremembered, so the next
    # fast pass retries instead of waiting for another upstream commit.
    pc_claude_head=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
    rm -f "$(fleet_plugins_memo_path claude m attempted)"
    pc_moved="claude${us}m${us}$pc_claude_head$us"
    (
      fleet_plugins_probed=true fleet_plugins_moved="$pc_moved
"
      CLAUDE_PLUGIN_CATALOG_FILE="$pc/catalog.json" CLAUDE_INSTALL_SKIP_RECORD=1 \
        fleet_plugins_refresh "$pc/store" vireo '{}' '{}' fast "$pc" >/dev/null
      [ -z "$(fleet_plugins_memo_read claude m attempted)" ] ||
        fail "a marketplace whose unowned update failed was remembered as caught up"
      CLAUDE_PLUGIN_CATALOG_FILE="$pc/catalog.json" \
        fleet_plugins_refresh "$pc/store" vireo '{}' '{}' fast "$pc" >/dev/null
      [ "$(fleet_plugins_memo_read claude m attempted)" = "$pc_claude_head" ] ||
        fail "a marketplace whose unowned updates all converged was not remembered"
    )
    # #97: a STANDING hold (here an unowned plugin whose catalog entry is
    # gone upstream) still remembers the head, or every fast pass would
    # refresh a marketplace only a change elsewhere can unblock. A TRANSIENT
    # one (the marketplace list failing once the refresh ran) does not.
    jq 'del(.available[] | select(.pluginId == "gadget@m"))' "$pc/catalog.json" \
      >"$pc/catalog-gone.json"
    mkdir -p "$pc/mlist-bin"
    cat >"$pc/mlist-bin/claude" <<SH
#!/usr/bin/env bash
case "\${1:-} \${2:-} \${3:-}" in
  'plugin marketplace list') [ ! -e "$pc/mlist-updated" ] || exit 1 ;;
  'plugin marketplace update') [ -z "\${PC_MLIST_FAIL:-}" ] || : >"$pc/mlist-updated" ;;
esac
exec "$(command -v claude)" "\$@"
SH
    chmod +x "$pc/mlist-bin/claude"
    pc_claude_head=cccccccccccccccccccccccccccccccccccccccc
    pc_moved="claude${us}m${us}$pc_claude_head$us"
    (
      fleet_plugins_probed=true fleet_plugins_moved="$pc_moved
"
      PATH="$pc/mlist-bin:$PATH"
      rm -f "$(fleet_plugins_memo_path claude m attempted)" "$pc/mlist-updated"
      fleet_run_marketplace_repair_reset
      pc_out=$(PC_MLIST_FAIL=1 CLAUDE_PLUGIN_CATALOG_FILE="$pc/catalog-gone.json" \
        fleet_plugins_refresh "$pc/store" vireo '{}' '{}' fast "$pc")
      [ -z "$(fleet_plugins_memo_read claude m attempted)" ] ||
        fail "a marketplace whose unowned update held transiently was remembered: $pc_out"
      rm -f "$pc/mlist-updated"
      fleet_run_marketplace_repair_reset
      pc_out=$(CLAUDE_PLUGIN_CATALOG_FILE="$pc/catalog-gone.json" \
        fleet_plugins_refresh "$pc/store" vireo '{}' '{}' fast "$pc")
      case $pc_out in
        *'hold  plugin gadget@m — installed marketplace identity unavailable'*) ;;
        *) fail "the gone catalog entry did not hold: $pc_out" ;;
      esac
      [ "$(fleet_plugins_memo_read claude m attempted)" = "$pc_claude_head" ] ||
        fail "a marketplace whose only hold is standing was not remembered: $pc_out"
    )
    # The unowned update refuses a cache it cannot seal: an existing root
    # that is a symlink holds (standing), it is never read as sealed.
    jq --arg a "$pc_sha_a" '.plugins["gadget@m"][0].gitCommitSha = $a' \
      "$HOME/.claude/plugins/installed_plugins.json" >"$pc/installed.next"
    mv "$pc/installed.next" "$HOME/.claude/plugins/installed_plugins.json"
    mkdir -p "$pc/elsewhere" "$HOME/.claude/plugins/cache/m"
    ln -s "$pc/elsewhere" "$HOME/.claude/plugins/cache/m/gadget"
    fleet_run_marketplace_repair_reset
    pc_status=0
    pc_out=$(CLAUDE_PLUGIN_CATALOG_FILE="$pc/catalog.json" \
      fleet_plugins_claude_update_unowned "$pc_defs" m "$pc/owned" 2>&1) || pc_status=$?
    [ "$pc_status" -eq 75 ] ||
      fail "an unowned update into a symlinked cache root did not hold as standing (got $pc_status): $pc_out"
    case $pc_out in
      *'hold  plugin gadget@m — its updated cache cannot be sealed'*) ;;
      *) fail "the unsealable unowned cache was not named: $pc_out" ;;
    esac
    rm -f "$HOME/.claude/plugins/cache/m/gadget"

    # --- the Claude cache seal (lib/host.sh) ---
    # #87/#84: the seal fails closed. An absent root is nothing to seal; a
    # root that is a symlink or not a directory refuses; a link inside the
    # tree is accepted only when its whole chain ends inside it; a tree the
    # closing scan cannot traverse refuses; and the directories above the
    # root, up to the harness home, are sealed too.
    pc_seal="$HOME/.claude/plugins/cache/sealm/sealp"
    plugin_cache_seal_permissions sealp@sealm ||
      fail "an absent plugin cache did not read as nothing to seal"
    mkdir -p "$HOME/.claude/plugins/cache/sealm"
    printf 'x\n' >"$pc_seal"
    ! plugin_cache_seal_permissions sealp@sealm 2>/dev/null ||
      fail "a plugin cache root that is a file was read as sealed"
    rm -f "$pc_seal"
    mkdir -p "$pc_seal/1/hooks" "$pc/seal-outside"
    printf '{}\n' >"$pc_seal/1/hooks/hooks.json"
    printf '{}\n' >"$pc/seal-outside/hooks.json"
    chmod -R g+w "$HOME/.claude/plugins/cache/sealm"
    chmod g+w "$HOME/.claude" "$HOME/.claude/plugins" "$HOME/.claude/plugins/cache"
    ln -s hooks/hooks.json "$pc_seal/1/inside.json"
    ln -s 1/hooks "$pc_seal/dirlink"
    plugin_cache_seal_permissions sealp@sealm 2>/dev/null ||
      fail "a plugin cache with only internal links was refused"
    [ -z "$(find "$HOME/.claude/plugins/cache/sealm" "$HOME/.claude/plugins/cache" \
      "$HOME/.claude/plugins" "$HOME/.claude" -maxdepth 0 \( -perm -020 -o -perm -002 \) -print)" ] &&
      [ -z "$(find "$pc_seal" ! -type l \( -perm -020 -o -perm -002 \) -print)" ] ||
      fail "the seal left the plugin cache or a directory above it group-writable"
    ln -s "$pc/seal-outside/hooks.json" "$pc_seal/1/hooks/extra.json"
    ! plugin_cache_seal_permissions sealp@sealm 2>/dev/null ||
      fail "a plugin cache with a symlink leaving the tree was read as sealed"
    rm -f "$pc_seal/1/hooks/extra.json"
    ln -s ../../sealp/1/../.. "$pc_seal/1/up"
    ! plugin_cache_seal_permissions sealp@sealm 2>/dev/null ||
      fail "a plugin cache with a link resolving above the tree was read as sealed"
    rm -f "$pc_seal/1/up"
    ln -s missing.json "$pc_seal/1/hooks/dangling.json"
    ! plugin_cache_seal_permissions sealp@sealm 2>/dev/null ||
      fail "a plugin cache with a dangling symlink was read as sealed"
    rm -f "$pc_seal/1/hooks/dangling.json"
    if [ "$(id -u)" -ne 0 ]; then
      mkdir -p "$pc_seal/1/private"
      chmod 000 "$pc_seal/1/private"
      ! plugin_cache_seal_permissions sealp@sealm 2>/dev/null ||
        fail "a plugin cache the closing scan could not traverse was read as sealed"
      chmod 700 "$pc_seal/1/private"
    fi
    mv "$pc_seal" "$pc/seal-real"
    ln -s "$pc/seal-real" "$pc_seal"
    ! plugin_cache_seal_permissions sealp@sealm 2>/dev/null ||
      fail "a plugin cache root that is a symlink was read as sealed"
    rm -f "$pc_seal"
    rm -rf "$HOME/.claude/plugins/cache/sealm" "$pc/seal-real"

    # --- the fleet's own plugins: source-verified approval of Codex's copy ---
    # The item loop updates Claude's copy; automatic approval reads Codex's.
    # Codex here models hook trust by hash (a hook is trusted only while its
    # current hash is the one trust was written for) and its startup sync: a
    # `pending` version is installed the moment an app server starts.
    mkdir -p "$pc/hooks-bin" "$pc/hooks-state"
    cat >"$pc/hooks-bin/codex" <<'SH'
#!/usr/bin/env bash
st=$PC_HOOKS_STATE
ver=$(cat "$st/version")
if [ "${1:-}" = app-server ] && [ "${2:-}" = --stdio ]; then
  # PC app-server-fail: the app server dies before answering, as a crashed
  # or timed-out one does.
  [ ! -e "$st/app-server-fail" ] || exit 1
  if [ -s "$st/pending" ]; then
    cat "$st/pending" >"$st/version"
    rm -f "$st/pending"
    printf 'codex-sync\n' >>"$st/log"
  fi
  ver=$(cat "$st/version")
  while IFS= read -r req; do
    method=$(printf '%s\n' "$req" | jq -r '.method // empty')
    id=$(printf '%s\n' "$req" | jq -r '.id // empty')
    case $method in
      initialize) jq -cn --argjson id "$id" '{id:$id,result:{}}' ;;
      hooks/list)
        cwd=$(printf '%s\n' "$req" | jq -r '.params.cwds[0]')
        # PC advance-at: Codex reinstalls the copy at `newer` on the Nth
        # listing, as its background sync can at any moment.
        lists=$(( $(cat "$st/lists" 2>/dev/null || echo 0) + 1 ))
        printf '%s\n' "$lists" >"$st/lists"
        if [ "$lists" = "$(cat "$st/advance-at" 2>/dev/null)" ]; then
          printf '%s\n' newer >"$st/version"
          printf 'codex-advance\n' >>"$st/log"
        fi
        ver=$(cat "$st/version")
        current="sha256:$ver"
        # Codex 0.171/0.172 hash a command hook that runs a plugin script as
        # `sha256:<command>/sha256:<script>` (impeccable's hooks do).
        [ ! -e "$st/compound" ] || current="sha256:$ver/sha256:script-$ver"
        trusted=$(cat "$st/trusted" 2>/dev/null || :)
        status=untrusted
        [ -z "$trusted" ] || status=modified
        [ "$trusted" != "$current" ] || status=trusted
        jq -cn --argjson id "$id" --arg cwd "$cwd" --arg h "$current" --arg s "$status" \
          --argjson none "$([ -e "$st/nohooks" ] && echo true || echo false)" \
          '{id:$id,result:{data:[{cwd:$cwd,warnings:[],errors:[],hooks:(if $none then [] else [{
            key:"widget@m:hooks/hooks.json:stop:0:0",pluginId:"widget@m",
            currentHash:$h,trustStatus:$s,enabled:true}] end)}]}}'
        # PC advance-after: Codex reinstalls the copy right AFTER answering
        # the Nth listing — between that listing and the trust write.
        if [ "$lists" = "$(cat "$st/advance-after" 2>/dev/null)" ]; then
          if [ -f "$st/source-after" ]; then
            cp "$st/source-after" "$st/source"
          else
            printf '%s\n' newer >"$st/version"
          fi
          printf 'codex-advance\n' >>"$st/log"
        fi
        ;;
      config/batchWrite)
        # Codex keeps a compound hash as trusted_hash + trusted_content_hash.
        printf '%s\n' "$req" | jq -r '[.params.edits[].value] | join("/")' >"$st/trusted"
        printf '%s\n' "$req" | jq -r '[.params.edits[].keyPath | split(".") | last] | join(" ")' >"$st/trusted-fields"
        printf 'trust %s\n' "$(cat "$st/trusted")" >>"$st/log"
        jq -cn --argjson id "$id" '{id:$id,result:{}}'
        ;;
    esac
  done
  exit 0
fi
case "$*" in
  'plugin list --json'*)
    printf '%s\n' "$*" >>"$st/list-log"
    if [ "${4:-}" = -m ]; then
      if [ -e "$st/old-cli" ]; then
        printf "error: unexpected argument '-m' found\n" >&2
        exit 2
      fi
      [ "$5" = m ] || { printf '{"installed":[]}\n'; exit 0; }
    elif [ -e "$st/broken-list" ]; then
      printf '%s\n' 'Error: failed to load configured marketplace snapshot(s)' >&2
      exit 1
    fi
    jq -cn --arg v "$(cat "$st/record-version" 2>/dev/null || printf '%s' "$ver")" \
      --arg sha "$(cat "$st/sha-$ver")" \
      --argjson src "$(cat "$st/source")" --argjson on "$(cat "$st/enabled")" '{installed:[{
      pluginId:"widget@m",name:"widget",marketplaceName:"m",version:$v,
      installed:true,enabled:$on,
      source:($src + (if $src.source == "local" or $sha == "" then {} else {sha:$sha} end))}]}'
    ;;
  'plugin marketplace list --json') cat "$st/markets" ;;
  'plugin add widget@m --json')
    printf '%s\n' new >"$st/version"
    printf 'codex-add widget@m\n' >>"$st/log"
    ;;
  *) exit 64 ;;
esac
SH
    chmod +x "$pc/hooks-bin/codex"
    pc_hooks_reset() {
      printf '%s\n' old >"$pc/hooks-state/version"
      printf '%s\n' "$pc_sha_a" >"$pc/hooks-state/sha-old"
      printf '%s\n' "$pc_sha_b" >"$pc/hooks-state/sha-new"
      printf '%s\n' sha256:old >"$pc/hooks-state/trusted"
      printf '%s\n' true >"$pc/hooks-state/enabled"
      printf '%s\n' '{"source":"git","url":"https://example.invalid/widget.git"}' \
        >"$pc/hooks-state/source"
      printf '%s\n' '{"marketplaces":[]}' >"$pc/hooks-state/markets"
      rm -f "$pc/hooks-state/pending" "$pc/hooks-state/lists" "$pc/hooks-state/advance-at" \
        "$pc/hooks-state/advance-after" "$pc/hooks-state/source-after" "$pc/hooks-state/record-version" \
        "$pc/hooks-state/nohooks" "$pc/hooks-state/app-server-fail" \
        "$pc/hooks-state/broken-list" "$pc/hooks-state/old-cli" "$pc/hooks-state/compound"
      : >"$pc/hooks-state/list-log"
      pc_claude_markets=
      printf '%s\n' cccccccccccccccccccccccccccccccccccccccc >"$pc/hooks-state/sha-newer"
      : >"$pc/hooks-state/log"
      jq -n --arg a "$pc_sha_a" '{version: 2, plugins: {"widget@m":
        [{scope: "user", version: "1.0.0", gitCommitSha: $a}]}}' \
        >"$HOME/.claude/plugins/installed_plugins.json"
      jq -n --arg b "$pc_sha_b" '{available: [{pluginId: "widget@m", version: "1.1.0",
        source: {source: "git", url: "https://example.invalid/widget.git", sha: $b}}]}' \
        >"$pc/hooks-catalog.json"
      printf '%s\n' '{"widget@m":true}' >"$pc/hooks-enabled.json"
      # The installed trees: Claude's verified install at the new SHA, and
      # Codex's copies by version (`new` is byte-identical to Claude's).
      rm -rf "$pc/claude-installs" "$pc/codex-home"
      for pc_tree in "$pc/claude-installs/widget@m/1.1.0" \
        "$pc/codex-home/plugins/cache/m/widget/new"; do
        mkdir -p "$pc_tree/hooks"
        printf '%s\n' '{"hooks":{"Stop":[{"command":"echo new"}]}}' >"$pc_tree/hooks/hooks.json"
        printf 'widget 1.1.0\n' >"$pc_tree/README.md"
      done
      mkdir -p "$pc/codex-home/plugins/cache/m/widget/old/hooks"
      printf '%s\n' '{"hooks":{"Stop":[{"command":"echo old"}]}}' \
        >"$pc/codex-home/plugins/cache/m/widget/old/hooks/hooks.json"
    }
    pc_hooks_apply() {
      CLAUDE_PLUGIN_MARKETPLACE_FILE="$pc_claude_markets" \
      CODEX_HOME="$pc/codex-home" CLAUDE_INSTALL_PATH_ROOT="$pc/claude-installs" \
        PATH="$pc/hooks-bin:$PATH" PC_HOOKS_STATE="$pc/hooks-state" \
        CLAUDE_PLUGIN_CATALOG_FILE="$pc/hooks-catalog.json" \
        CLAUDE_PLUGIN_ENABLED_FILE="$pc/hooks-enabled.json" \
        CLAUDE_INSTALL_MARKER="$pc/hooks-installs" \
        fleet_run_apply_item "$pc/store" vireo '{}' plugins.widget \
          '{"state":"enabled","marketplace":"m"}' '' >"$pc/hooks-out" 2>"$pc/hooks-err"
    }
    pc_codex_held() {
      # A Codex hook refusal holds the Codex hooks, not the Claude item: the
      # apply succeeds and the hold is logged for the Codex part alone.
      [ "$pc_status" -eq 0 ] &&
        grep -q '^  hold  Codex hooks for widget@m (codex) — not approved' "$pc/hooks-out"
    }
    # Codex's copy is NOT at the expected SHA (it has not synced yet, or its
    # catalog pins the same repository to another revision). The run never
    # reinstalls it: nothing is installed, NO trust at all is written, and
    # the item holds saying why, for the next pass to retry.
    pc_hooks_reset
    fleet_run_marketplace_repair_reset
    pc_status=0
    pc_hooks_apply || pc_status=$?
    pc_codex_held && [ ! -s "$pc/hooks-state/log" ] &&
      [ "$(cat "$pc/hooks-state/version")" = old ] &&
      [ "$(cat "$pc/hooks-state/trusted")" = sha256:old ] ||
      fail "a Codex copy at another revision was reinstalled or had trust written (got $pc_status): $(tr '\n' ';' <"$pc/hooks-state/log")"
    grep -q "Codex has not synced to $pc_sha_b yet; the next pass retries" "$pc/hooks-err" ||
      fail "the hold did not say Codex has not synced yet: $(tr '\n' ';' <"$pc/hooks-err")"
    # The Claude item is applied, so later passes skip it while its identity
    # matches: the Codex debt is remembered and asked for again every pass
    # (fleet_run_codex_hooks_retry) until Codex's hooks settle.
    pc_owed=$(fleet_run_codex_hooks_owed_path plugins.widget)
    [ "$(cat "$pc_owed" 2>/dev/null)" = "widget@m $pc_sha_b" ] ||
      fail "a scoped Codex hook refusal was not remembered as owed: $(cat "$pc_owed" 2>/dev/null)"
    (
      fleet_run_codex_hooks_settled() { printf '%s %s\n' "$1" "$2" >>"$pc/settled-calls"; return 75; }
      fleet_run_plugin_enabled() { printf '%s\n' "${PC_CLAUDE_ENABLED:-true}"; }
      : >"$pc/settled-calls"
      # Never for an item now desired disabled, nor one Claude has disabled:
      # the debt is dropped and Codex is not asked.
      fleet_run_codex_hooks_retry plugins.widget disabled widget@m >/dev/null
      [ ! -s "$pc/settled-calls" ] && [ ! -e "$pc_owed" ] ||
        fail "a Codex debt was retried or kept for an item desired disabled"
      printf '%s\n' "widget@m $pc_sha_b" >"$pc_owed"
      PC_CLAUDE_ENABLED=false fleet_run_codex_hooks_retry plugins.widget enabled widget@m >/dev/null
      [ ! -s "$pc/settled-calls" ] && [ ! -e "$pc_owed" ] ||
        fail "a Codex debt was retried or kept for a plugin Claude has disabled"
      printf '%s\n' "widget@m $pc_sha_b" >"$pc_owed"
      fleet_run_codex_hooks_retry plugins.widget enabled widget@replacement >/dev/null
      [ ! -s "$pc/settled-calls" ] && [ ! -e "$pc_owed" ] ||
        fail "a Codex debt was retried or kept for a marketplace no longer in the plan"
      printf '%s\n' "widget@m $pc_sha_b" >"$pc_owed"
      pc_out=$(fleet_run_codex_hooks_retry plugins.widget enabled widget@m) || fail "the Codex retry failed the item"
      [ "$(cat "$pc/settled-calls")" = "widget@m $pc_sha_b" ] && [ -f "$pc_owed" ] &&
        printf '%s\n' "$pc_out" | grep -q '^  hold  Codex hooks for widget@m (codex)' ||
        fail "a still-refused Codex retry was not asked, kept and logged: $pc_out"
      # A check that could not run (74) keeps the debt and owes a retry
      # (exit 1: the caller keeps the poll floor open); a standing refusal
      # (75, above) owes none, so fast passes stay fast.
      fleet_run_codex_hooks_settled() { return 74; }
      ! fleet_run_codex_hooks_retry plugins.widget enabled widget@m >/dev/null && [ -f "$pc_owed" ] ||
        fail "a Codex retry that could not run did not keep its debt and owe a retry"
      PC_CLAUDE_ENABLED=unknown
      fleet_run_plugin_enabled() { return 74; }
      ! fleet_run_codex_hooks_retry plugins.widget enabled widget@m >/dev/null && [ -f "$pc_owed" ] ||
        fail "an unreadable Claude state dropped the Codex debt or owed no retry"
      fleet_run_plugin_enabled() { printf '%s\n' true; }
      fleet_run_codex_hooks_settled() { printf '%s\n' settled >>"$pc/settled-calls"; return 0; }
      fleet_run_codex_hooks_retry plugins.widget enabled widget@m >/dev/null
      [ ! -e "$pc_owed" ] || fail "a settled Codex retry kept its debt"
      : >"$pc/settled-calls"
      fleet_run_codex_hooks_retry plugins.widget enabled widget@m >/dev/null
      [ ! -s "$pc/settled-calls" ] || fail "a plugin that owes Codex nothing was asked again"
    ) || exit 1
    # Codex already at the expected bytes, hooks unchanged upstream: the copy
    # is left alone (no reinstall) and approval passes as it is.
    pc_hooks_reset
    fleet_run_marketplace_repair_reset
    printf '%s\n' new >"$pc/hooks-state/version"
    printf '%s\n' sha256:new >"$pc/hooks-state/trusted"
    pc_status=0
    pc_hooks_apply || pc_status=$?
    [ "$pc_status" -eq 0 ] ||
      fail "a Codex copy already at the expected bytes was held (got $pc_status)"
    ! grep -q codex-add "$pc/hooks-state/log" ||
      fail "a Codex copy already at the expected bytes was reinstalled: $(tr '\n' ';' <"$pc/hooks-state/log")"
    # #87: a Claude cache that is ALREADY current (Claude or the user updated
    # it under umask 002) skips the update, and used to skip the seal with
    # it: the item converged with its hooks group-writable. It is sealed on
    # that path too, with the directories above it (#84).
    pc_hooks_reset
    fleet_run_marketplace_repair_reset
    printf '%s\n' new >"$pc/hooks-state/version"
    printf '%s\n' sha256:new >"$pc/hooks-state/trusted"
    jq -n --arg b "$pc_sha_b" '{version: 2, plugins: {"widget@m":
      [{scope: "user", version: "1.1.0", gitCommitSha: $b}]}}' \
      >"$HOME/.claude/plugins/installed_plugins.json"
    pc_claude_cache="$HOME/.claude/plugins/cache/m/widget"
    rm -rf "$pc_claude_cache"
    mkdir -p "$pc_claude_cache/1.1.0/hooks"
    printf '{}\n' >"$pc_claude_cache/1.1.0/hooks/hooks.json"
    chmod -R g+w "$HOME/.claude/plugins/cache/m"
    : >"$pc/hooks-installs"
    pc_status=0
    pc_hooks_apply || pc_status=$?
    [ "$pc_status" -eq 0 ] && [ ! -s "$pc/hooks-installs" ] ||
      fail "an already-current plugin did not converge without an update (got $pc_status): $(tr '\n' ';' <"$pc/hooks-err")"
    [ -z "$(find "$HOME/.claude/plugins/cache/m" ! -type l \( -perm -020 -o -perm -002 \) -print)" ] ||
      fail "an already-current plugin converged with its cache group-writable"
    # #97: on the update path, an existing cache root that is a symlink is a
    # cache the seal cannot vouch for: the item holds (standing) instead of
    # carrying on as if it were sealed.
    pc_hooks_reset
    fleet_run_marketplace_repair_reset
    printf '%s\n' new >"$pc/hooks-state/version"
    printf '%s\n' sha256:new >"$pc/hooks-state/trusted"
    rm -rf "$pc_claude_cache" "$pc/claude-cache-real"
    mkdir -p "$pc/claude-cache-real/1.1.0"
    ln -s "$pc/claude-cache-real" "$pc_claude_cache"
    pc_status=0
    pc_hooks_apply || pc_status=$?
    # A Claude-side hold (the seal), not a Codex one: the item itself holds.
    [ "$pc_status" -eq 75 ] ||
      fail "an update into a symlinked cache root did not hold (got $pc_status)"
    grep -q 'is a symlink, not a directory, or owned by another user' "$pc/hooks-err" ||
      fail "the symlinked cache root hold did not say why: $(tr '\n' ';' <"$pc/hooks-err")"
    rm -f "$pc_claude_cache"
    rm -rf "$pc/claude-cache-real"
    # #97: automatic approval that fails TRANSIENTLY (the app server died or
    # timed out) is 74, which owes a retry; only the helper's refusals are
    # 75. Otherwise the marketplace head, already remembered, leaves the
    # changed hooks untrusted until the full cadence.
    pc_hooks_reset
    fleet_run_marketplace_repair_reset
    printf '%s\n' new >"$pc/hooks-state/version"
    : >"$pc/hooks-state/app-server-fail"
    pc_status=0
    pc_hooks_apply || pc_status=$?
    [ "$pc_status" -eq 74 ] && [ "$(cat "$pc/hooks-state/trusted")" = sha256:old ] ||
      fail "a transient automatic approval failure did not hold as transient (got $pc_status): $(tr '\n' ';' <"$pc/hooks-err")"
    fleet_run_hold_owes_retry "$pc_status" false ||
      fail "a transient approval hold owes no retry"
    # #87/#84: an explicit approve seals Codex's cache, and the directories
    # above it, before its first hook listing...
    pc_hooks_reset
    printf '%s\n' new >"$pc/hooks-state/version"
    chmod -R g+w "$pc/codex-home/plugins/cache"
    pc_status=0
    (cd "$pc" && CODEX_HOME="$pc/codex-home" PATH="$pc/hooks-bin:$PATH" \
      PC_HOOKS_STATE="$pc/hooks-state" node "$script_dir/codex-plugin-hooks.mjs" \
      approve widget@m >/dev/null 2>"$pc/hooks-err") || pc_status=$?
    [ "$pc_status" -eq 0 ] && [ "$(cat "$pc/hooks-state/trusted")" = sha256:new ] ||
      fail "an explicit approve failed (got $pc_status): $(tr '\n' ';' <"$pc/hooks-err")"
    [ -z "$(find "$pc/codex-home/plugins/cache" -perm -g+w -print -quit)" ] ||
      fail "an explicit approve trusted a group-writable Codex cache without sealing it"
    # A compound hook hash (Codex 0.171's shape for a hook that runs a plugin
    # script) is valid metadata: status reads it and approve trusts it as is.
    pc_hooks_reset
    printf '%s\n' new >"$pc/hooks-state/version"
    : >"$pc/hooks-state/compound"
    pc_status=0
    pc_hs=$(cd "$pc" && CODEX_HOME="$pc/codex-home" PATH="$pc/hooks-bin:$PATH" \
      PC_HOOKS_STATE="$pc/hooks-state" node "$script_dir/codex-plugin-hooks.mjs" \
      status widget@m 2>"$pc/hooks-err") || pc_status=$?
    [ "$pc_status" -eq 0 ] && [ "$(printf '%s' "$pc_hs" | jq -c '[.hooks, .modified]')" = '[1,1]' ] ||
      fail "a compound hook hash was rejected by status (got $pc_status): $pc_hs $(tr '\n' ';' <"$pc/hooks-err")"
    pc_status=0
    (cd "$pc" && CODEX_HOME="$pc/codex-home" PATH="$pc/hooks-bin:$PATH" \
      PC_HOOKS_STATE="$pc/hooks-state" node "$script_dir/codex-plugin-hooks.mjs" \
      approve widget@m >/dev/null 2>"$pc/hooks-err") || pc_status=$?
    [ "$pc_status" -eq 0 ] && [ "$(cat "$pc/hooks-state/trusted")" = sha256:new/sha256:script-new ] &&
      [ "$(cat "$pc/hooks-state/trusted-fields")" = 'trusted_hash trusted_content_hash' ] ||
      fail "a compound hook hash was not approved as Codex stores it (got $pc_status): $(cat "$pc/hooks-state/trusted-fields" 2>/dev/null) $(tr '\n' ';' <"$pc/hooks-err")"
    rm -f "$pc/hooks-state/compound"
    # ...and an entry it cannot tighten (immutable) is a STANDING refusal (75),
    # not a transient one every fast pass would retry. chflags is macOS/BSD.
    if command -v chflags >/dev/null 2>&1; then
      pc_hooks_reset
      printf '%s\n' new >"$pc/hooks-state/version"
      pc_locked=$pc/codex-home/plugins/cache/m/widget/new/README.md
      chmod g+w "$pc_locked" && chflags uchg "$pc_locked"
      pc_status=0
      (cd "$pc" && CODEX_HOME="$pc/codex-home" PATH="$pc/hooks-bin:$PATH" \
        PC_HOOKS_STATE="$pc/hooks-state" node "$script_dir/codex-plugin-hooks.mjs" \
        approve widget@m >/dev/null 2>"$pc/hooks-err") || pc_status=$?
      chflags nouchg "$pc_locked"
      [ "$pc_status" -eq 75 ] && [ "$(cat "$pc/hooks-state/trusted")" = sha256:old ] ||
        fail "an unsealable Codex cache entry did not refuse as a standing hold (got $pc_status): $(tr '\n' ';' <"$pc/hooks-err")"
    fi
    # ...and refuses (75), writing nothing, when the cache holds a symlink
    # that leaves it: its target is bytes the seal never touched.
    pc_hooks_reset
    printf '%s\n' new >"$pc/hooks-state/version"
    printf '{}\n' >"$pc/seal-target.json"
    ln -s "$pc/seal-target.json" "$pc/codex-home/plugins/cache/m/widget/new/hooks/extra.json"
    pc_status=0
    (cd "$pc" && CODEX_HOME="$pc/codex-home" PATH="$pc/hooks-bin:$PATH" \
      PC_HOOKS_STATE="$pc/hooks-state" node "$script_dir/codex-plugin-hooks.mjs" \
      approve widget@m >/dev/null 2>"$pc/hooks-err") || pc_status=$?
    [ "$pc_status" -eq 75 ] && [ "$(cat "$pc/hooks-state/trusted")" = sha256:old ] ||
      fail "an explicit approve trusted a Codex cache with a symlink leaving it (got $pc_status)"
    grep -q 'symlink leaves the plugin tree' "$pc/hooks-err" ||
      fail "the escaping-symlink refusal did not say why: $(tr '\n' ';' <"$pc/hooks-err")"
    # Codex already advanced the copy AND its hooks changed upstream (they
    # read `modified` against the old trusted hash), from the verified source
    # at the expected SHA, its installed tree byte-identical to Claude's
    # verified install: automatic approval CARRIES the existing trust to the
    # new hash, and the item applies. No reinstall.
    pc_hooks_reset
    fleet_run_marketplace_repair_reset
    printf '%s\n' new >"$pc/hooks-state/version"
    # Group-writable, as umask 002 leaves it: the copy is sealed before its
    # bytes count as verified.
    chmod -R g+w "$pc/codex-home/plugins/cache/m/widget"
    pc_status=0
    pc_hooks_apply || pc_status=$?
    [ "$pc_status" -eq 0 ] && [ "$(cat "$pc/hooks-state/trusted")" = sha256:new ] &&
      ! grep -q codex-add "$pc/hooks-state/log" ||
      fail "a byte-verified advanced copy's changed hook was not carried to its new hash (got $pc_status): $(tr '\n' ';' <"$pc/hooks-err")"
    [ -z "$(find "$pc/codex-home/plugins/cache/m/widget" -perm -g+w -print -quit)" ] ||
      fail "automatic approval trusted a group-writable Codex cache without sealing it"
    # A missing sibling snapshot must not hold a healthy plugin's apply or
    # the helper's installedRecord checks while carrying changed hook trust.
    pc_hooks_reset
    fleet_run_marketplace_repair_reset
    printf '%s\n' new >"$pc/hooks-state/version"
    : >"$pc/hooks-state/broken-list"
    pc_hooks_apply || fail "a healthy plugin was held by a sibling snapshot: $(cat "$pc/hooks-err")"
    [ "$(cat "$pc/hooks-state/trusted")" = sha256:new ] &&
      ! grep -Fqx 'plugin list --json' "$pc/hooks-state/list-log" ||
      fail "healthy plugin approval did not carry trust using scoped listings"
    # Hookless approval uses pluginInstalled; older Codex gets one fallback.
    for pc_listing in broken-list old-cli; do
      pc_hooks_reset
      : >"$pc/hooks-state/nohooks"
      : >"$pc/hooks-state/$pc_listing"
      (cd "$pc" && CODEX_HOME="$pc/codex-home" PATH="$pc/hooks-bin:$PATH" \
        PC_HOOKS_STATE="$pc/hooks-state" node "$script_dir/codex-plugin-hooks.mjs" \
        approve widget@m >"$pc/hooks-out" 2>"$pc/hooks-err") ||
        fail "hookless approval failed with $pc_listing: $(cat "$pc/hooks-err")"
      [ "$(jq -r '.approved' "$pc/hooks-out")" -eq 0 ] &&
        [ "$(grep -Fxc 'plugin list --json -m m' "$pc/hooks-state/list-log")" -eq 1 ] ||
        fail "hookless approval did not use one scoped listing with $pc_listing"
      if [ "$pc_listing" = old-cli ]; then
        [ "$(grep -Fxc 'plugin list --json' "$pc/hooks-state/list-log")" -eq 1 ] ||
          fail "hookless approval did not fall back exactly once for older Codex"
      else
        ! grep -Fqx 'plugin list --json' "$pc/hooks-state/list-log" ||
          fail "hookless approval fell back for a broken snapshot"
      fi
    done
    # ...and the trust written is tied to the bytes verified: Codex
    # reinstalling the copy between the verification and the write (here,
    # on the helper's re-listing inside its one session) refuses with 75 and
    # writes nothing — revision B is never trusted on revision A's proof.
    pc_hooks_reset
    fleet_run_marketplace_repair_reset
    printf '%s\n' new >"$pc/hooks-state/version"
    printf '%s\n' 2 >"$pc/hooks-state/advance-at"
    pc_status=0
    pc_hooks_apply || pc_status=$?
    pc_codex_held && [ "$(cat "$pc/hooks-state/trusted")" = sha256:old ] &&
      ! grep -q '^trust' "$pc/hooks-state/log" ||
      fail "trust was written after Codex advanced the copy under the check (got $pc_status): $(tr '\n' ';' <"$pc/hooks-state/log")"
    grep -q 'changed under the trust check' "$pc/hooks-err" ||
      fail "the refusal did not say the hooks changed under the check: $(tr '\n' ';' <"$pc/hooks-err")"
    # ...and again when Codex reinstalls it after that last listing, right
    # before the write: the identity and tree are checked once more.
    pc_hooks_reset
    fleet_run_marketplace_repair_reset
    printf '%s\n' new >"$pc/hooks-state/version"
    printf '%s\n' 2 >"$pc/hooks-state/advance-after"
    pc_status=0
    pc_hooks_apply || pc_status=$?
    pc_codex_held && [ "$(cat "$pc/hooks-state/trusted")" = sha256:old ] &&
      ! grep -q '^trust' "$pc/hooks-state/log" ||
      fail "trust was written after Codex advanced the copy past the last listing (got $pc_status): $(tr '\n' ';' <"$pc/hooks-state/log")"
    # An approval refused because Codex had not synced is RETRIED: Claude is
    # current by the next pass, so only a steady-state check finds it. Pass
    # one holds; Codex syncs; pass two approves and the item applies.
    pc_hooks_reset
    fleet_run_marketplace_repair_reset
    pc_status=0
    pc_hooks_apply || pc_status=$?
    pc_codex_held || fail "an unsynced Codex copy did not hold the first pass (got $pc_status)"
    printf '%s\n' new >"$pc/hooks-state/version"
    : >"$pc/hooks-state/log"
    fleet_run_marketplace_repair_reset
    pc_status=0
    pc_hooks_apply || pc_status=$?
    [ "$pc_status" -eq 0 ] && [ "$(cat "$pc/hooks-state/trusted")" = sha256:new ] ||
      fail "the next pass did not retry the approval once Codex synced (got $pc_status): $(tr '\n' ';' <"$pc/hooks-err")"
    ! grep -q codex-add "$pc/hooks-state/log" || fail "the retry reinstalled Codex's copy"
    # ...a ONE-BYTE local edit in Codex's tree is not the verified bytes.
    pc_hooks_reset
    fleet_run_marketplace_repair_reset
    printf '%s\n' new >"$pc/hooks-state/version"
    printf 'widget 1.1.1\n' >"$pc/codex-home/plugins/cache/m/widget/new/README.md"
    pc_status=0
    pc_hooks_apply || pc_status=$?
    pc_codex_held && [ "$(cat "$pc/hooks-state/trusted")" = sha256:old ] ||
      fail "a locally edited Codex copy had its modified hook trusted (got $pc_status)"
    grep -q "differs byte-for-byte from Claude's verified install" "$pc/hooks-err" ||
      fail "the refusal did not name the byte mismatch: $(tr '\n' ';' <"$pc/hooks-err")"
    # ...an identical symlink that LEAVES the plugin root is not verified bytes:
    # the same link text can resolve to different files in each install.
    pc_hooks_reset
    fleet_run_marketplace_repair_reset
    printf '%s\n' new >"$pc/hooks-state/version"
    printf '%s\n' '{"hooks":{"Stop":[{"command":"echo elsewhere"}]}}' >"$pc/outside-hooks.json"
    for pc_tree in "$pc/claude-installs/widget@m/1.1.0" "$pc/codex-home/plugins/cache/m/widget/new"; do
      ln -s "$pc/outside-hooks.json" "$pc_tree/hooks/extra.json"
    done
    pc_status=0
    pc_hooks_apply || pc_status=$?
    pc_codex_held && [ "$(cat "$pc/hooks-state/trusted")" = sha256:old ] &&
      ! grep -q '^trust' "$pc/hooks-state/log" ||
      fail "a Codex copy with a symlink escaping the plugin root had its modified hook trusted (got $pc_status)"
    # ...and so is one that escapes INDIRECTLY, through an excluded marker.
    pc_hooks_reset
    fleet_run_marketplace_repair_reset
    printf '%s\n' new >"$pc/hooks-state/version"
    for pc_tree in "$pc/claude-installs/widget@m/1.1.0" "$pc/codex-home/plugins/cache/m/widget/new"; do
      ln -s "$pc" "$pc_tree/.in_use"
      ln -s ../.in_use/outside-hooks.json "$pc_tree/hooks/extra.json"
    done
    pc_status=0
    pc_hooks_apply || pc_status=$?
    pc_codex_held && [ "$(cat "$pc/hooks-state/trusted")" = sha256:old ] &&
      ! grep -q '^trust' "$pc/hooks-state/log" ||
      fail "a symlink escaping through an excluded marker had its modified hook trusted (got $pc_status)"
    # ...or into a nested `.git`, which the comparison skips at every depth.
    pc_hooks_reset
    fleet_run_marketplace_repair_reset
    printf '%s\n' new >"$pc/hooks-state/version"
    pc_n=0
    for pc_tree in "$pc/claude-installs/widget@m/1.1.0" "$pc/codex-home/plugins/cache/m/widget/new"; do
      pc_n=$((pc_n + 1))
      mkdir -p "$pc_tree/vendor/.git"
      printf '%s\n' "{\"hooks\":{\"Stop\":[{\"command\":\"echo $pc_n\"}]}}" >"$pc_tree/vendor/.git/hooks.json"
      ln -s ../vendor/.git/hooks.json "$pc_tree/hooks/extra.json"
    done
    pc_status=0
    pc_hooks_apply || pc_status=$?
    pc_codex_held && [ "$(cat "$pc/hooks-state/trusted")" = sha256:old ] &&
      ! grep -q '^trust' "$pc/hooks-state/log" ||
      fail "a symlink into a nested .git had its modified hook trusted (got $pc_status)"
    for pc_link_case in contained reentry version-root; do
      pc_hooks_reset
      fleet_run_marketplace_repair_reset
      printf '%s\n' new >"$pc/hooks-state/version"
      pc_codex_tree="$pc/codex-home/plugins/cache/m/widget/new"
      pc_claude_tree="$pc/claude-installs/widget@m/1.1.0"
      if [ "$pc_link_case" = contained ]; then
        for pc_tree in "$pc_claude_tree" "$pc_codex_tree"; do
          ln -s hooks "$pc_tree/inside"
          ln -s inside/hooks.json "$pc_tree/alias"
        done
        pc_hooks_apply && [ "$(cat "$pc/hooks-state/trusted")" = sha256:new ] ||
          fail "a contained symlink chain was refused: $(cat "$pc/hooks-err")"
        continue
      fi
      if [ "$pc_link_case" = reentry ]; then
        for pc_tree in "$pc_claude_tree" "$pc_codex_tree"; do
          mkdir -p "$pc_tree/alternative"
          printf 'different target\n' >"$pc_tree/alternative/README.md"
          ln -s ../bridge/README.md "$pc_tree/alias"
        done
        ln -s 1.1.0 "${pc_claude_tree%/*}/bridge"
        ln -s new/alternative "${pc_codex_tree%/*}/bridge"
      else
        mv "$pc_codex_tree" "${pc_codex_tree%/*}/saved"
        ln -s saved "$pc_codex_tree"
      fi
      pc_status=0
      pc_hooks_apply || pc_status=$?
      pc_codex_held && ! grep -q '^trust' "$pc/hooks-state/log" &&
        grep -q 'is not byte-identical to the verified tree' "$pc/hooks-err" ||
        fail "the automatic approval did not reject $pc_link_case: $(cat "$pc/hooks-err")"
    done
    # ...a hook that was NEVER trusted is not carried over: no new grants.
    pc_hooks_reset
    fleet_run_marketplace_repair_reset
    printf '%s\n' new >"$pc/hooks-state/version"
    : >"$pc/hooks-state/trusted"
    pc_status=0
    pc_hooks_apply || pc_status=$?
    pc_codex_held && [ ! -s "$pc/hooks-state/trusted" ] ||
      fail "automatic approval granted trust to a never-trusted hook (got $pc_status)"
    # ...and with no Claude install at that SHA there is nothing to compare.
    pc_hooks_reset
    fleet_run_marketplace_repair_reset
    printf '%s\n' new >"$pc/hooks-state/version"
    rm -rf "$pc/claude-installs"
    pc_status=0
    pc_hooks_apply || pc_status=$?
    pc_codex_held && [ "$(cat "$pc/hooks-state/trusted")" = sha256:old ] ||
      fail "a modified hook was trusted with no Claude install to compare against (got $pc_status)"
    grep -q 'no Claude install of widget@m' "$pc/hooks-err" ||
      fail "the refusal did not name the missing Claude install: $(tr '\n' ';' <"$pc/hooks-err")"
    # --- an IN-MARKETPLACE plugin: Codex records `source: local`, no SHA ---
    # Its identity is its path inside the verified Codex marketplace root and
    # its bytes, never a SHA comparison that cannot match.
    pc_local_setup() {
      pc_hooks_reset
      fleet_run_marketplace_repair_reset
      jq -n --arg b "$pc_sha_b" '{available: [{pluginId: "widget@m", version: "1.1.0",
        source: {source: "relative", path: "./plugins/widget", sha: $b}}]}' >"$pc/hooks-catalog.json"
      printf '%s\n' '[{"name":"m","source":"github","repo":"owner/mkt"}]' >"$pc/claude-markets.json"
      pc_claude_markets="$pc/claude-markets.json"
      printf '%s\n' '{"marketplaces":[{"name":"m","root":"/codex/m","marketplaceSource":{"sourceType":"git","source":"https://github.com/Owner/mkt.git"}}]}' \
        >"$pc/hooks-state/markets"
      printf '%s\n' '{"source":"local","path":"/codex/m/plugins/widget"}' >"$pc/hooks-state/source"
      printf '%s\n' new >"$pc/hooks-state/version"
    }
    # ...converged with NO hooks is not held, now or on the next pass.
    pc_local_setup
    : >"$pc/hooks-state/nohooks"
    pc_status=0
    pc_hooks_apply || pc_status=$?
    [ "$pc_status" -eq 0 ] ||
      fail "an in-repo plugin with no hooks was held (got $pc_status): $(tr '\n' ';' <"$pc/hooks-err")"
    pc_status=0
    pc_hooks_apply || pc_status=$?
    [ "$pc_status" -eq 0 ] ||
      fail "a converged in-repo plugin with no hooks was held on the next pass (got $pc_status): $(tr '\n' ';' <"$pc/hooks-err")"
    # ...with modified hooks and a byte-identical tree: approved.
    pc_local_setup
    pc_status=0
    pc_hooks_apply || pc_status=$?
    [ "$pc_status" -eq 0 ] && [ "$(cat "$pc/hooks-state/trusted")" = sha256:new ] ||
      fail "an in-repo plugin's byte-verified modified hook was not carried (got $pc_status): $(tr '\n' ';' <"$pc/hooks-err")"
    # ...with a one-byte edit in Codex's copy: refused, nothing written.
    pc_local_setup
    printf 'widget 1.1.1\n' >"$pc/codex-home/plugins/cache/m/widget/new/README.md"
    pc_status=0
    pc_hooks_apply || pc_status=$?
    pc_codex_held && [ "$(cat "$pc/hooks-state/trusted")" = sha256:old ] ||
      fail "an edited in-repo Codex copy had its modified hook trusted (got $pc_status)"
    grep -q "differs byte-for-byte" "$pc/hooks-err" ||
      fail "the in-repo refusal did not name the byte mismatch: $(tr '\n' ';' <"$pc/hooks-err")"
    # Codex can record a Git source and ref without the installed SHA.
    pc_git_no_sha() {
      pc_hooks_reset
      fleet_run_marketplace_repair_reset
      printf '%s\n' new >"$pc/hooks-state/version"
      printf '%s\n' '{"source":"git","url":"https://example.invalid/widget.git","ref":"main"}' \
        >"$pc/hooks-state/source"
      : >"$pc/hooks-state/sha-new"
    }
    pc_git_no_sha
    pc_hooks_apply && [ "$(cat "$pc/hooks-state/trusted")" = sha256:new ] ||
      fail "a SHA-less Git copy matching Claude's source and bytes was refused: $(cat "$pc/hooks-err")"
    printf '%s\n' sha256:old >"$pc/hooks-state/trusted"
    pc_hooks_apply && [ "$(cat "$pc/hooks-state/trusted")" = sha256:new ] ||
      fail "steady-state settlement did not carry trust for a verified SHA-less Git copy: $(cat "$pc/hooks-err")"

    for pc_bad_copy in bytes source version source-race; do
      pc_git_no_sha
      case $pc_bad_copy in
        bytes) printf 'local edit\n' >>"$pc/codex-home/plugins/cache/m/widget/new/README.md" ;;
        source) printf '%s\n' '{"source":"git","url":"https://example.invalid/impostor.git"}' \
          >"$pc/hooks-state/source" ;;
        version) printf '%s\n' 'new/../new' >"$pc/hooks-state/record-version" ;;
        source-race)
          printf '%s\n' 2 >"$pc/hooks-state/advance-after"
          printf '%s\n' '{"source":"git","url":"https://example.invalid/impostor.git"}' \
            >"$pc/hooks-state/source-after"
          ;;
      esac
      pc_status=0
      pc_hooks_apply || pc_status=$?
      pc_codex_held && ! grep -q '^trust' "$pc/hooks-state/log" ||
        fail "an unsafe SHA-less Git copy ($pc_bad_copy) was approved: $(cat "$pc/hooks-err")"
    done
    pc_hooks_fixture() {
      CODEX_HOME="$pc/codex-home" PATH="$pc/hooks-bin:$PATH" \
        PC_HOOKS_STATE="$pc/hooks-state" CLAUDE_PLUGIN_ENABLED_FILE="$pc/hooks-enabled.json" \
        CLAUDE_PLUGIN_CATALOG_FILE="$pc/hooks-catalog.json" "$@"
    }
    pc_hooks_retry() { pc_hooks_fixture fleet_run_codex_hooks_retry plugins.widget enabled widget@m; }
    for pc_hook_state in trusted nohooks; do
      pc_git_no_sha
      pc_hooks_apply || fail "could not install the verified Claude copy"
      : >"$pc/hooks-state/log"
      rm -f "$pc/hooks-state/lists"
      printf '%s\n' old >"$pc/hooks-state/version"
      printf '%s\n' sha256:old >"$pc/hooks-state/trusted"
      [ "$pc_hook_state" != nohooks ] || : >"$pc/hooks-state/nohooks"
      printf '%s\n' "widget@m $pc_sha_b" >"$pc_owed"
      pc_out=$(pc_hooks_retry 2>"$pc/hooks-err") || fail "a stale clean copy failed the retry"
      [ -f "$pc_owed" ] && grep -q 'Codex has not synced' "$pc/hooks-err" ||
        fail "a stale ($pc_hook_state) copy cleared its debt: $pc_out"

      printf '%s\n' new >"$pc/hooks-state/version"
      printf '%s\n' sha256:new >"$pc/hooks-state/trusted"
      pc_readme="$pc/codex-home/plugins/cache/m/widget/new/README.md"
      printf 'local edit\n' >>"$pc_readme"
      pc_out=$(pc_hooks_retry 2>"$pc/hooks-err") || fail "an unverified clean copy failed the retry"
      [ -f "$pc_owed" ] && grep -q 'differs byte-for-byte' "$pc/hooks-err" ||
        fail "an unverified ($pc_hook_state) SHA-less copy cleared its debt: $pc_out"
      cp "$pc/claude-installs/widget@m/1.1.0/README.md" "$pc_readme"
      pc_out=$(pc_hooks_retry) || fail "a settled ($pc_hook_state) SHA-less Git copy returned a hold"
      [ -z "$pc_out" ] && [ ! -e "$pc_owed" ] && [ ! -s "$pc/hooks-state/log" ] &&
        [ "$(cat "$pc/hooks-state/lists")" -eq 3 ] ||
        fail "a settled ($pc_hook_state) SHA-less Git copy was written or kept its debt: $pc_out"
    done
    pc_hooks_reset
    printf '%s\n' new >"$pc/hooks-state/version"
    printf '%s\n' sha256:new >"$pc/hooks-state/trusted"
    printf '%s\n' 1 >"$pc/hooks-state/advance-after"
    printf '%s\n' "widget@m $pc_sha_b" >"$pc_owed"
    pc_status=0
    pc_hooks_fixture fleet_run_codex_hooks_settled widget@m "$pc_sha_b" plugins.widget \
      2>"$pc/hooks-err" || pc_status=$?
    [ "$pc_status" -eq 75 ] && [ -f "$pc_owed" ] && grep -q 'changed during status' "$pc/hooks-err" ||
      fail "a clean status during a copy change settled the debt (status $pc_status)"

    : >"$pc/hooks-state/app-server-fail"
    pc_status=0
    pc_hooks_fixture fleet_run_codex_hooks_settled widget@m "$pc_sha_b" plugins.widget || pc_status=$?
    [ "$pc_status" -eq 74 ] && [ -f "$pc_owed" ] || fail "a failed status lost its transient hold or debt"
    (
      printf '%s\n' '#!/bin/sh' 'printf "%s\n" '\''{"modified":-1,"untrusted":0}'\''' >"$pc/bad-status"
      chmod +x "$pc/bad-status"
      fleet_node_path() { printf '%s\n' "$pc/bad-status"; }
      pc_status=0
      pc_hooks_fixture fleet_run_codex_hooks_settled widget@m "$pc_sha_b" plugins.widget || pc_status=$?
      [ "$pc_status" -eq 75 ] && [ -f "$pc_owed" ] || fail "invalid status counts lost their standing hold or debt"
    ) || exit 1
    pc_git_no_sha
    printf '%s\n' false >"$pc/hooks-state/enabled"
    printf '%s\n' "widget@m $pc_sha_b" >"$pc_owed"
    pc_out=$(pc_hooks_retry) || fail "retrying a Codex-disabled copy returned a hold"
    [ -z "$pc_out" ] && [ ! -e "$pc_owed" ] && [ ! -e "$pc/hooks-state/lists" ] &&
      [ ! -s "$pc/hooks-state/log" ] ||
      fail "a Codex-disabled copy was queried for hooks, written or kept its debt: $pc_out"

    # The plan sweep also drops debt for items that will never reach retry.
    for pc_item in widget off absent unmanaged; do
      : >"$(fleet_run_codex_hooks_owed_path "plugins.$pc_item")"
    done
    awk -v OFS="$fleet_run_sep" 'BEGIN {
      print "pass", "plugins.widget", "", "", "", "", "", "enabled"
      print "pass", "plugins.off", "", "", "", "", "", "disabled"
      print "pass", "plugins.absent", "", "", "", "", "", "absent"
    }' >"$pc/hooks-plan"
    pc_owed_dir=${pc_owed%/*}
    pc_newline_owed=$pc_owed_dir/plugins.stray$'\n'outside-owed
    : >"$pc_newline_owed"
    : >"$pc/outside-owed"
    (cd "$pc" && fleet_run_codex_hooks_prune "$pc/hooks-plan") || exit 1
    [ ! -e "$pc_newline_owed" ] && [ -f "$pc/outside-owed" ] ||
      fail "the plan sweep split a newline in an owed path"
    [ -f "$pc_owed" ] ||
      fail "the plan sweep dropped an enabled plugin's owed approval"
    for pc_item in off absent unmanaged; do
      [ ! -e "$(fleet_run_codex_hooks_owed_path "plugins.$pc_item")" ] ||
        fail "the plan sweep kept an owed approval for $pc_item"
    done
    rm -f "$pc_owed"
    (
      fleet_run_state_dir() { printf '%s\n' "$pc/symlink-owed-state"; }
      mkdir -p "$pc/symlink-owed-state" "$pc/other-owed"
      ln -s "$pc/other-owed" "$pc/symlink-owed-state/codex-hooks-owed"
      : >"$pc/other-owed/plugins.unmanaged"
      fleet_run_codex_hooks_prune "$pc/hooks-plan"
      [ -f "$pc/other-owed/plugins.unmanaged" ] || fail "the plan sweep followed a symlinked owed directory"
    ) || exit 1
    # The helper's update NEVER reports trust it did not carry: when Codex's
    # startup sync advances the copy under its snapshot (trusted hooks then
    # read modified), it says so and fails, and writes nothing.
    pc_hooks_reset
    printf '%s\n' new >"$pc/hooks-state/pending"
    pc_status=0
    pc_err=$(cd "$pc" && PATH="$pc/hooks-bin:$PATH" PC_HOOKS_STATE="$pc/hooks-state" \
      node "$script_dir/codex-plugin-hooks.mjs" update widget@m 2>&1 >/dev/null) || pc_status=$?
    [ "$pc_status" -ne 0 ] ||
      fail "the hook helper reported an update after Codex advanced the copy under its snapshot"
    case $pc_err in
      *'Codex advanced widget@m before the trust snapshot'*) ;;
      *) fail "the hook helper did not say Codex advanced the copy: $pc_err" ;;
    esac
    [ "$(cat "$pc/hooks-state/trusted")" = sha256:old ] &&
      ! grep -q '^trust\|codex-add' "$pc/hooks-state/log" ||
      fail "the hook helper carried or wrote trust after Codex advanced the copy: $(tr '\n' ';' <"$pc/hooks-state/log")"
    # The same ID registered in Codex from ANOTHER source: the helper would
    # install those bytes and re-trust their hooks before the identity check
    # refused, and a hold undoes neither. Refused before anything runs.
    pc_hooks_reset
    fleet_run_marketplace_repair_reset
    printf '%s\n' '{"source":"git","url":"https://example.invalid/impostor.git"}' \
      >"$pc/hooks-state/source"
    pc_status=0
    pc_hooks_apply || pc_status=$?
    pc_codex_held ||
      fail "a Codex copy from another source was approved (got $pc_status)"
    [ ! -s "$pc/hooks-state/log" ] && [ "$(cat "$pc/hooks-state/version")" = old ] &&
      [ "$(cat "$pc/hooks-state/trusted")" = sha256:old ] ||
      fail "a Codex copy from another source was refreshed or re-trusted: $(tr '\n' ';' <"$pc/hooks-state/log")"
    # A Codex registration someone DISABLED is never reinstalled (that would
    # re-enable it) and has no hooks to approve; the Claude item still applies.
    pc_hooks_reset
    fleet_run_marketplace_repair_reset
    printf '%s\n' false >"$pc/hooks-state/enabled"
    pc_status=0
    pc_hooks_apply || pc_status=$?
    [ "$pc_status" -eq 0 ] ||
      fail "a disabled Codex copy held the Claude plugin item (got $pc_status)"
    [ ! -s "$pc/hooks-state/log" ] && [ "$(cat "$pc/hooks-state/version")" = old ] ||
      fail "a disabled Codex copy was reinstalled or re-trusted: $(tr '\n' ';' <"$pc/hooks-state/log")"
    # An in-marketplace (relative) catalog entry: the two marketplaces must be
    # the same repository, and the record that path under the Codex root.
    pc_hooks_reset
    fleet_run_marketplace_repair_reset
    jq -n --arg b "$pc_sha_b" '{available: [{pluginId: "widget@m", version: "1.1.0",
      source: {source: "relative", path: "./plugins/widget", sha: $b}}]}' \
      >"$pc/hooks-catalog.json"
    printf '%s\n' '[{"name":"m","source":"github","repo":"owner/mkt"}]' >"$pc/claude-markets.json"
    pc_relative() {
      # pc_relative CODEX-MARKET-URL RECORD-PATH -> fleet_run_codex_source_ok's status
      jq -n --arg u "$1" '{marketplaces: [{name: "m", root: "/codex/m",
        marketplaceSource: {sourceType: "git", source: $u}}]}' >"$pc/hooks-state/markets"
      jq -n --arg p "$2" '{source: "local", path: $p}' >"$pc/hooks-state/source"
      PATH="$pc/hooks-bin:$PATH" PC_HOOKS_STATE="$pc/hooks-state" \
        CLAUDE_PLUGIN_CATALOG_FILE="$pc/hooks-catalog.json" \
        CLAUDE_PLUGIN_MARKETPLACE_FILE="$pc/claude-markets.json" \
        fleet_run_codex_source_ok widget@m
    }
    pc_relative https://github.com/Owner/mkt.git /codex/m/plugins/widget/ ||
      fail "an in-marketplace Codex copy from the same repository was refused"
    ! pc_relative https://github.com/attacker/mkt.git /codex/m/plugins/widget ||
      fail "an in-marketplace Codex copy from another repository was accepted"
    ! pc_relative https://github.com/owner/mkt.git /codex/m/plugins/other ||
      fail "an in-marketplace Codex copy at another path was accepted"
    # Codex's catalog may name the plugin by repository instead (last30days:
    # `./` in Claude's, its repository URL in Codex's). The record is then a
    # repository source: accepted only for that same repository at that path.
    pc_relative_repo() {
      # pc_relative_repo RECORD-SOURCE-JSON -> fleet_run_codex_source_ok's status
      jq -n '{marketplaces: [{name: "m", root: "/codex/m",
        marketplaceSource: {sourceType: "git", source: "https://github.com/owner/mkt.git"}}]}' \
        >"$pc/hooks-state/markets"
      printf '%s\n' "$1" >"$pc/hooks-state/source"
      PATH="$pc/hooks-bin:$PATH" PC_HOOKS_STATE="$pc/hooks-state" \
        CLAUDE_PLUGIN_CATALOG_FILE="$pc/hooks-catalog.json" \
        CLAUDE_PLUGIN_MARKETPLACE_FILE="$pc/claude-markets.json" \
        fleet_run_codex_source_ok widget@m
    }
    pc_relative_repo '{"source":"git-subdir","url":"https://github.com/Owner/mkt.git","path":"plugins/widget/"}' ||
      fail "a Codex copy of the same repository and path, by repository source, was refused"
    ! pc_relative_repo '{"source":"git","url":"https://github.com/owner/mkt.git"}' ||
      fail "a Codex copy of the whole marketplace repository passed for a plugin in a subdirectory"
    ! pc_relative_repo '{"source":"git-subdir","url":"https://github.com/attacker/mkt.git","path":"plugins/widget"}' ||
      fail "a Codex copy from another repository, by repository source, was accepted"
    ! pc_relative_repo '{"source":"git-subdir","url":"https://example.invalid/owner/mkt.git","path":"plugins/widget"}' ||
      fail "a Codex copy from another host was accepted as the GitHub marketplace repository"
    jq -n --arg b "$pc_sha_b" '{available: [{pluginId: "widget@m", version: "1.1.0",
      source: {source: "relative", path: "./", sha: $b}}]}' >"$pc/hooks-catalog.json"
    pc_relative_repo '{"source":"git","url":"https://github.com/owner/mkt.git"}' ||
      fail "a root plugin (./) whose Codex copy names its repository URL was refused"
    pc_relative_repo '{"source":"url","url":"https://github.com/owner/mkt/"}' ||
      fail "a root plugin whose Codex copy names its repository with a trailing slash was refused"
    ! pc_relative_repo '{"source":"git","url":"https://github.com/owner/other.git"}' ||
      fail "a root plugin whose Codex copy names another repository was accepted"
    # Disabled: the Codex copy and its hook trust are never touched.
    pc_hooks_reset
    fleet_run_marketplace_repair_reset
    printf '%s\n' '{"widget@m":false}' >"$pc/hooks-enabled.json"
    pc_owed=$(fleet_run_codex_hooks_owed_path plugins.widget)
    mkdir -p "${pc_owed%/*}" && printf '%s\n' "widget@m $pc_sha_b" >"$pc_owed"
    PATH="$pc/hooks-bin:$PATH" PC_HOOKS_STATE="$pc/hooks-state" \
      CLAUDE_PLUGIN_CATALOG_FILE="$pc/hooks-catalog.json" \
      CLAUDE_PLUGIN_ENABLED_FILE="$pc/hooks-enabled.json" \
      CLAUDE_INSTALL_MARKER="$pc/hooks-installs" \
      fleet_run_apply_item "$pc/store" vireo '{}' plugins.widget \
        '{"state":"disabled","marketplace":"m"}' '' >/dev/null 2>&1 ||
      fail "a disabled fleet plugin update failed"
    [ ! -s "$pc/hooks-state/log" ] &&
      [ "$(cat "$pc/hooks-state/trusted")" = sha256:old ] ||
      fail "a disabled desired state refreshed the Codex copy or its hook trust: $(tr '\n' ';' <"$pc/hooks-state/log")"
    [ ! -e "$pc_owed" ] || fail "a disabled apply kept an owed Codex hook approval"
  )
fi
