# Sourced. Owns the pane (herdr or Rex) running the hunk viewer.

hhr_viewer_cmd() {
  printf 'hunk patch %s/combined.patch --agent-context %s/agent-context.json --agent-notes --watch' "$1" "$1"
}

# Which herdr hosts this session, so the pane primitives below know which CLI to drive:
#   tui - the herdr terminal multiplexer (`herdr` server). It sets HERDR_ENV=1 in its panes.
#   app - the herdr desktop app. Its terminals run in herdr-core, which sets
#         HC_TERMINAL_ID; the window is driven with `herdr-app`, the terminals with `hc`.
#   rex - the Rex terminal. It sets REX_BLOCK, the block (pane) this session runs in.
# Empty when none is present, which every caller treats as "no pane, silently".
# The TUI wins when several are set: a herdr TUI running inside another terminal owns
# the pane this session actually sits in.
hhr_pane_backend() {
  if [ "${HERDR_ENV:-}" = 1 ] && command -v herdr >/dev/null 2>&1; then
    echo tui
  elif [ -n "${REX_BLOCK:-}" ] && command -v rex >/dev/null 2>&1; then
    echo rex
  elif [ -n "${HC_TERMINAL_ID:-}" ] && command -v herdr-app >/dev/null 2>&1 \
       && command -v hc >/dev/null 2>&1; then
    echo app
  fi
}

# Desktop app: pane IDs (what $dir/pane stores) and terminal IDs (what `hc` talks to)
# are different things, so map between them through `herdr-app ls`.
hhr_app_terminal_of() {
  herdr-app ls 2>/dev/null \
    | jq -r --arg p "$1" '[.. | objects | select(.pane? == $p) | .terminal][0] // empty' 2>/dev/null
}

hhr_app_pane_of() {
  herdr-app ls 2>/dev/null \
    | jq -r --arg t "$1" '[.. | objects | select(.terminal? == $t) | .pane][0] // empty' 2>/dev/null
}

hhr_pane_alive() {
  [ -n "$1" ] || return 1
  case "$(hhr_pane_backend)" in
    tui) herdr pane list 2>/dev/null | jq -e --arg p "$1" '[.result.panes[].pane_id] | index($p)' >/dev/null 2>&1 ;;
    app) [ -n "$(hhr_app_terminal_of "$1")" ] ;;
    rex) rex block inspect "$1" --json >/dev/null 2>&1 ;;
    *)   return 1 ;;
  esac
}

# Desktop app: prints "<width> <height>" of this session's pane, in character cells.
# hc only resizes a terminal while it is on screen. In a hidden tab the size is whatever
# it last was - half a tab if a since-closed pane sat beside it, or 120x40 if it was
# never shown - and a pane split by that size lands below a wide session. A session alone
# in its tab fills the tab once shown, so measure a full tab instead: no terminal is
# bigger than that, and the biggest one in the window has filled it. A session sharing
# its tab keeps its own size, which is the best that can be known.
hhr_app_pane_size() {
  terms="$HC_TERMINAL_ID"
  shown=$(herdr-app status 2>/dev/null | jq -r '.tab // empty' 2>/dev/null)
  if [ -n "$shown" ]; then
    # Terminals on other machines ("box/t7") are skipped: asking them is a network trip.
    others=$(herdr-app ls 2>/dev/null | jq -r --arg t "$HC_TERMINAL_ID" --arg shown "$shown" '
      ([.. | objects | select(.terminals?) | select(any(.terminals[]; .terminal == $t))][0]) as $own
      | select($own != null and $own.id != $shown and ($own.terminals | length) == 1)
      | .. | objects | .terminal? | strings | select(contains("/") | not)' 2>/dev/null)
    [ -n "$others" ] && terms="$others"
  fi
  for t in $terms; do
    hc get "$t" --json </dev/null 2>/dev/null | jq -r '"\(.cols // 0) \(.rows // 0)"' 2>/dev/null
  done | awk '$1 > w { w = $1 } $2 > h { h = $2 } END { print (w ? w : 120), (h ? h : 40) }'
}

# Rex: prints "<width> <height>" of this session's block, in character cells.
# Rex has the same stale-size hazard as the desktop app (see hhr_app_pane_size), but does
# not say which session is on screen. It does not need to: a block alone in its window
# fills it, so the biggest block shown by the same app is the right size either way.
# "owner" is the app that last sized a block. A block without one kept its size from some
# earlier window, so it is never used as a reference.
hhr_rex_pane_size() {
  others=""
  # "<session> <window> <owner>" - empty when no app has sized this block.
  own=$(rex block inspect "$REX_BLOCK" --json 2>/dev/null | jq -r '
    select(.session_id and .block.window_id and .block.owner)
    | "\(.session_id) \(.block.window_id) \(.block.owner)"' 2>/dev/null)
  if [ -n "$own" ]; then
    own_session=${own%% *}; owner=${own##* }
    own_window=${own#* }; own_window=${own_window%% *}
    count=$(rex block ls -s "$own_session" --json 2>/dev/null \
      | jq -r --arg w "$own_window" '[.blocks[] | select(.window_id == $w)] | length' 2>/dev/null)
    if [ "$count" = 1 ]; then
      others=$(rex session ls --json 2>/dev/null | jq -r '.sessions[].session_id' 2>/dev/null \
        | while read -r s; do
            rex block ls -s "$s" --json </dev/null 2>/dev/null \
              | jq -r --arg s "$s" --arg o "$owner" \
                  '.blocks[] | select(.owner == $o) | "\($s) \(.block_id)"' 2>/dev/null
          done)
    fi
  fi
  {
    rex block call -b "$REX_BLOCK" size </dev/null 2>/dev/null
    # -s is required: with REX_BLOCK set, rex finds only blocks of that block's session.
    printf '%s\n' "$others" | while read -r s b; do
      [ -n "$b" ] || continue
      rex block call -s "$s" -b "$b" size </dev/null 2>/dev/null
    done
  } | jq -r '"\(.columns // 0) \(.rows // 0)"' 2>/dev/null | awk '$1 > w { w = $1 } $2 > h { h = $2 } END { print (w ? w : 120), (h ? h : 40) }'
}

# Prints "<width> <height>" of this session's pane, in character cells.
hhr_pane_size() {
  case "$(hhr_pane_backend)" in
    tui) herdr pane layout --current 2>/dev/null \
           | jq -r '"\(.result.layout.area.width // 120) \(.result.layout.area.height // 40)"' 2>/dev/null ;;
    app) hhr_app_pane_size ;;
    rex) hhr_rex_pane_size ;;
  esac
}

# Splits this session's pane in direction $1 without moving focus; prints the new pane ID.
hhr_pane_split() {
  case "$(hhr_pane_backend)" in
    tui)
      herdr pane split --current --direction "$1" --cwd "$PWD" --no-focus 2>/dev/null \
        | jq -r '.result.pane.pane_id // empty'
      ;;
    app)
      # Split this session's own pane, not whichever pane has focus: the person may be
      # looking at another space. The new terminal starts in the split pane's working
      # directory (the project, where Claude runs), never in the state dir.
      own=$(hhr_app_pane_of "$HC_TERMINAL_ID")
      [ -n "$own" ] || return 0
      focused=$(herdr-app status 2>/dev/null | jq -r '.focused_pane // empty' 2>/dev/null)
      new=$(herdr-app do pane.split --direction "$1" --pane "$own" 2>/dev/null \
            | jq -r '.pane // empty' 2>/dev/null)
      [ -n "$new" ] || return 0
      # pane.split has no --no-focus: it focuses the new pane. Give focus back so the
      # person keeps typing where they were.
      if [ -n "$focused" ] && [ "$focused" != "$new" ]; then
        herdr-app do pane.focus --pane "$focused" >/dev/null 2>&1 || true
      fi
      printf '%s\n' "$new"
      ;;
    rex)
      # Anchor on this session's own block, not the focused one: the person may be
      # looking at another tab. Rex calls the lower side "below", herdr "down".
      case "$1" in down) side=below ;; *) side="$1" ;; esac
      rex split -b "$REX_BLOCK" --split "$side" --focus=false --cwd "$PWD" --label hunk --json 2>/dev/null \
        | jq -r '.block_ids[0] // empty' 2>/dev/null
      ;;
  esac
}

# Types command $2 into pane $1 and presses Enter.
hhr_pane_run() {
  case "$(hhr_pane_backend)" in
    tui) herdr pane run "$1" "$2" >/dev/null 2>&1 || true ;;
    app)
      t=$(hhr_app_terminal_of "$1")
      [ -n "$t" ] && { hc send "$t" "$2" >/dev/null 2>&1 || true; }
      ;;
    # rex send and send-key fall back to REX_BLOCK - the Claude pane - when -b is
    # empty, so an empty pane ID must never reach them.
    rex)
      [ -n "$1" ] && { rex send -b "$1" "$2" >/dev/null 2>&1 && rex send-key -b "$1" enter >/dev/null 2>&1 || true; }
      ;;
  esac
  return 0
}

# Presses key $2 in pane $1.
hhr_pane_keys() {
  case "$(hhr_pane_backend)" in
    tui) herdr pane send-keys "$1" "$2" >/dev/null 2>&1 || true ;;
    app)
      t=$(hhr_app_terminal_of "$1")
      [ -n "$t" ] && { hc keys "$t" "$2" >/dev/null 2>&1 || true; }
      ;;
    rex) [ -n "$1" ] && { rex send-key -b "$1" "$2" >/dev/null 2>&1 || true; } ;;
  esac
  return 0
}

hhr_pane_close() {
  case "$(hhr_pane_backend)" in
    tui) herdr pane close "$1" >/dev/null 2>&1 || true ;;
    app) herdr-app do pane.close --pane "$1" >/dev/null 2>&1 || true ;;
    rex) [ -n "$1" ] && { rex block close "$1" >/dev/null 2>&1 || true; } ;;
  esac
  return 0
}

# Quits the viewer, closes its pane, and forgets both. `pane close` on a live TUI can
# leave the process running, so the viewer is quit first. Leaves shown.patch alone: what
# happens to that record depends on why the pane is being closed, so callers decide.
hhr_pane_dismiss() {
  dir="$1"
  [ -f "$dir/pane" ] || return 0
  pane=$(cat "$dir/pane" 2>/dev/null) || pane=
  if [ -n "$pane" ] && [ -n "$(hhr_pane_backend)" ]; then
    hhr_pane_keys "$pane" q
    hhr_pane_close "$pane"
  fi
  rm -f "$dir/pane"
  return 0
}

hhr_patch_mtime() {
  stat -f %m "$1/combined.patch" 2>/dev/null || stat -c %Y "$1/combined.patch" 2>/dev/null || echo 0
}

# Snapshot combined.patch as "what the pane is currently displaying". A full copy, not
# a timestamp: `stat`'s mtime is second-resolution, so two patch rewrites inside the
# same wall-clock second are indistinguishable by mtime even though their content
# differs - the same failure mode `cmp -s` already exists to dodge in patch.sh (see its
# header comment on why a hash isn't used either). combined.patch is capped at
# HHR_MAX_PATCH_BYTES (5MB, see patch.sh), so the extra copy is bounded - do not
# "optimise" this back to a timestamp or hash; that reintroduces the same-second bug.
#
# A silently-failed write here is worse than a slow one: without shown.patch,
# hhr_pane_ensure can never reach the close-acknowledgment branch, so a closed pane
# reopens forever with no visible cause. Write through a same-directory tmp file and
# `mv` into place (atomic - no reader ever sees a partial shown.patch), and if either
# step fails, leave a breadcrumb on disk instead of swallowing it: hooks must stay
# silent on stdout, but "silent" must not mean "undiagnosable".
hhr_mark_shown() {
  dir="$1"
  tmp="$dir/.shown.patch.tmp.$$"
  if cp "$dir/combined.patch" "$tmp" 2>/dev/null && mv "$tmp" "$dir/shown.patch" 2>/dev/null; then
    # A pane is on screen again, so its next disappearance is the user's doing.
    rm -f "$dir/.shown-patch-error" "$dir/closed-at-session-end" 2>/dev/null
    return 0
  fi
  rm -f "$tmp" 2>/dev/null
  printf 'mark_shown failed at %s\n' "$(date +%s 2>/dev/null || echo 0)" >> "$dir/.shown-patch-error" 2>/dev/null || true
  return 1
}

hhr_pane_ensure() {
  dir="$1"
  [ -n "$(hhr_pane_backend)" ] || return 0
  command -v hunk >/dev/null 2>&1 || return 0
  [ -s "$dir/combined.patch" ] || return 0

  if [ -f "$dir/pane" ] && hhr_pane_alive "$(cat "$dir/pane")"; then
    # A pane can exist but be an empty shell if the hunk process inside it already
    # exited (crash, `q`, `hunk session` reaped). A live patch session is the signal
    # the viewer is actually running, so check that before trusting the pane.
    if [ -n "$(hhr_session_id "$dir")" ]; then
      hhr_mark_shown "$dir" || true
      return 0
    fi
    hhr_pane_restart "$dir"
    hhr_mark_shown "$dir" || true
    return 0
  fi

  # The pane is gone. An identical shown.patch means nothing landed since the close:
  # the user closed it deliberately. A different (or missing) shown.patch means either
  # new content landed or the pane has never been opened, so fall through and (re)open
  # it.
  if [ -f "$dir/shown.patch" ] && cmp -s "$dir/combined.patch" "$dir/shown.patch"; then
    # Unless cleanup.sh closed it: a resumed session (`claude --resume` keeps the session
    # id, so this state dir) has nothing new to show, but the user never dismissed this
    # work either. Stay closed without acknowledging; the next change shows all of it.
    [ -e "$dir/closed-at-session-end" ] && return 0
    # Closing the pane means "I have reviewed this; don't show it to me again". The
    # close is only detected here, one refresh later than it actually happened - but
    # the caller (refresh.sh) already rebuilt combined.patch just before calling us, so
    # an exact content match against shown.patch proves nothing landed between the
    # close and this detection: the snapshot taken right now is identical to one taken
    # at the moment of the close. Acknowledge it exactly like /hunk-live-review:hunk-baseline does, then
    # regenerate the patch and sidecar so disk state matches the new (empty) baseline,
    # and drop shown.patch since it no longer describes anything that was ever
    # displayed.
    #
    # No lock here: hhr_reset_repo_baselines/hhr_build_patch/hhr_build_sidecar are safe
    # to call unlocked because refresh.sh already holds the state-dir lock for the
    # whole duration of this call - locking again would deadlock against ourselves.
    hhr_reset_repo_baselines "$dir"
    hhr_build_patch "$dir"
    hhr_build_sidecar "$dir"
    rm -f "$dir/shown.patch"
    return 0
  fi

  # Split the long side so neither pane becomes unusably narrow.
  size=$(hhr_pane_size)
  w=${size% *} h=${size#* }
  if [ "$w" -gt $((h * 3)) ] 2>/dev/null; then direction=right; else direction=down; fi

  # Split with the PROJECT directory, never the per-session state dir: state dirs are
  # cleaned up independently of pane lifetime, and a pane whose cwd is later deleted
  # becomes a permanently broken shell ("the current working directory was deleted").
  # hhr_viewer_cmd only ever emits absolute paths, so the pane's cwd doesn't matter
  # to the command it runs.
  pane=$(hhr_pane_split "$direction")
  [ -n "$pane" ] || return 0
  printf '%s' "$pane" > "$dir/pane"
  hhr_pane_run "$pane" "$(hhr_viewer_cmd "$dir")"
  hhr_mark_shown "$dir" || true
  return 0
}

# Restarting hunk loses the reviewer's place, so read the selected file and hunk from
# the live session first and navigate the new session back to it. Best effort: a
# viewer that already exited has no session to read, and a file that has since left
# the patch cannot be navigated to - both just start at the top, as before.
hhr_pane_restart() {
  dir="$1"
  [ -f "$dir/pane" ] || return 0
  pane=$(cat "$dir/pane")
  old_sid="$(hhr_session_id "$dir")"
  pos=
  if [ -n "$old_sid" ]; then
    pos=$(hunk session context "$old_sid" --json 2>/dev/null \
          | jq -r '.context | select(.selectedFile.path != null)
                   | "\(.selectedFile.path)\t\((.selectedHunk.index // 0) + 1)"' 2>/dev/null) || pos=
  fi
  # pane run types into whatever occupies the pane, so the TUI must be quit first.
  hhr_pane_keys "$pane" q
  sleep 1
  hhr_pane_run "$pane" "$(hhr_viewer_cmd "$dir")"
  [ -n "$pos" ] || return 0
  tries=0
  while [ "$tries" -lt 20 ]; do
    sid="$(hhr_session_id "$dir")"
    if [ -n "$sid" ] && [ "$sid" != "$old_sid" ]; then
      hunk session navigate "$sid" --file "${pos%%	*}" --hunk "${pos#*	}" >/dev/null 2>&1 || true
      return 0
    fi
    tries=$((tries + 1))
    sleep 0.25
  done
  return 0
}

hhr_session_id() {
  # Match on sourceLabel, not cwd: cwd is the pane's cwd (now the project dir, not
  # this state dir - see hhr_pane_ensure), but sourceLabel is the patch path exactly
  # as passed on the command line, which hhr_viewer_cmd builds from this same $1.
  command -v hunk >/dev/null 2>&1 || return 0
  hunk session list --json 2>/dev/null \
    | jq -r --arg l "$1/combined.patch" '.sessions[] | select(.sourceLabel == $l) | .sessionId' 2>/dev/null | head -1
}
