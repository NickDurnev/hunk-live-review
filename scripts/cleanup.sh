#!/bin/sh
# SessionEnd: close the pane this session opened. Without this, every session that
# ever ran a viewer leaves a pane behind. SessionEnd has roughly a 1.5-second total
# budget across all hooks, so this stays deliberately minimal: no sleep, no retries,
# one jq call, and every path exits 0 whether or not herdr/hunk are even installed.
set -e
here="$(dirname "$0")"
. "$here/common.sh"
. "$here/pane.sh"

payload=$(cat)
hhr_have jq || exit 0

session=$(printf '%s' "$payload" | hhr_json_get session_id)
[ -n "$session" ] || exit 0

# Read-only: never mkdir here (hhr_state_dir would), a torn-down session has nothing
# left to create.
dir="$(hhr_state_root)/$session"
# Keep `shown.patch`: `claude --resume` continues this session under the same id, and
# without that record its first quiet turn reopens the pane on work already shown. The
# marker tells hhr_pane_ensure that the plugin closed this pane, not the user, so the
# work must not be acknowledged as reviewed.
[ -f "$dir/pane" ] && : > "$dir/closed-at-session-end"
hhr_pane_dismiss "$dir"
exit 0
