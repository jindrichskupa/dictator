#!/bin/sh
# Called by Antigravity CLI (agy) hooks with one argument: running, done, or
# start (SessionStart, reported as running).
#
# agy reads a JSON object from every hook's stdout, so this prints {} first, on
# every path, and exits 0. Sessions dictator did not start have no DICTATOR_ID
# and are left alone, as in dict-status.sh.
printf '{}\n'
[ -n "${DICTATOR_ID:-}" ] || exit 0
[ -n "${1:-}" ] || exit 0

state=$1
[ "$state" = start ] && state=running
# The payload carries the conversation id, which agy cannot be told up front.
# start and done read it: SessionStart does not always fire, and Stop also
# catches a switched conversation. Never from a terminal, and never on running:
# a hook that waits on stdin would stall every prompt until agy's timeout.
case $1 in start|done)
  cid=''
  [ -t 0 ] || cid=$(jq -r '.conversationId // empty' 2>/dev/null)
  # The id becomes part of a shell command line on resume: ids only.
  case $cid in *[!A-Za-z0-9_-]*) cid='' ;; esac
  if [ -n "$cid" ]; then
    root=${DICTATOR_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/dictator}
    mkdir -p "$root/state" 2>/dev/null \
      && printf '%s\n' "$cid" > "$root/state/$DICTATOR_ID.session" 2>/dev/null
  fi ;;
esac
"$(dirname "$0")/dict-status.sh" "$state" >/dev/null 2>&1
exit 0
