#!/usr/bin/env zsh
# Run from the repository root:  zsh test/dict_test.sh
set -u

DICT_ROOT=${0:A:h:h}
# Running the suite from inside a dictator session would otherwise leak that
# session's id into the hook tests, which check what happens without one.
unset DICTATOR_ID
# Without it every path below would fall back to the real registry.
DICTATOR_STATE=$(mktemp -d) && [[ -d $DICTATOR_STATE ]] \
  || { print -ru2 -- 'dict_test: no temporary state directory, refusing to run'; exit 1 }
export DICTATOR_STATE
# The user's own ~/.config/dictator/config must not steer the suite.
export XDG_CONFIG_HOME=$DICTATOR_STATE/xdg-empty
# Its own socket, so a stray kill in here can never reach a real tmux server.
export DICTATOR_SOCKET=dictator-test-$$
CONFSOCK=dict-conf-$$
# kill-server does not remove the socket file, and one per run adds up: this
# suite had left ninety of them behind in the tmux socket directory.
SOCKDIR=${TMUX_TMPDIR:-/tmp}/tmux-$(id -u)
trap 'command tmux -L "$DICTATOR_SOCKET" kill-server 2>/dev/null
      command tmux -L "$CONFSOCK" kill-server 2>/dev/null
      rm -f "$SOCKDIR/$DICTATOR_SOCKET" "$SOCKDIR/$CONFSOCK"
      rm -rf "$DICTATOR_STATE"' EXIT

source $DICT_ROOT/dictator.plugin.zsh

integer PASS=0 FAIL=0
t()  { print -r -- ""; print -r -- "── $1" }
ok() { (( PASS++ )); print -r -- "  ok   $1" }
no() { (( FAIL++ )); print -r -- "  FAIL $1"; print -r -- "       want: $2"; print -r -- "       got:  $3" }
eq() { [[ "$2" == "$3" ]] && ok "$1" || no "$1" "$2" "$3" }
fails() { local desc=$1; shift; "$@" >/dev/null 2>&1 && no "$desc" 'non-zero exit' 'zero exit' || ok "$desc" }

t 'registry round-trip'
_dict_add '{"id":"a-1","title":"first","dir":"/tmp","tmux":"dict-a-1","note":""}'
_dict_add '{"id":"a-2","title":"second","dir":"/tmp","tmux":"dict-a-2","note":""}'
eq 'two entries stored'  2        "$(_dict_all | wc -l | tr -d ' ')"
eq 'get by id'           'second' "$(_dict_get a-2 | jq -r .title)"
_dict_set a-1 note 'hello'
eq 'note updated'        'hello'  "$(_dict_get a-1 | jq -r .note)"
eq 'sibling untouched'   'second' "$(_dict_get a-2 | jq -r .title)"
_dict_remove a-1
eq 'entry removed'       1        "$(_dict_all | wc -l | tr -d ' ')"
fails 'get on missing id returns non-zero' _dict_get a-1

t 'malformed registry line'
print -r -- 'this is not json' >> "$(_dict_registry)"
eq 'malformed line skipped' 1 "$(_dict_all 2>/dev/null | wc -l | tr -d ' ')"
_dict_all 2>&1 >/dev/null | grep -q 'malformed' \
  && ok 'malformed line is reported' || no 'malformed line is reported' 'a warning' 'silence'

t 'status files'
_dict_status_set a-2 waiting
eq 'status word read back' 'waiting' "$(_dict_status_get a-2)"
fails 'missing status returns non-zero' _dict_status_get nope

t 'slug'
eq 'slug of a title' 'fix-billing-rounding' "$(_dict_slug 'Fix: Billing  Rounding!')"
# A dot would make tmux read the rest of the name as a pane index.
eq 'slug of a typed id'  'v1-2-hotfix' "$(_dict_slug 'v1.2 HOTFIX')"
eq 'slug of pure junk'   ''            "$(_dict_slug '...')"

t 'free id'
eq 'untaken id is returned as is' 'a-9' "$(_dict_free_id a-9)"
eq 'taken id gets a suffix'       'a-2-2' "$(_dict_free_id a-2)"
_dict_add '{"id":"a-2-2","title":"dup","dir":"/tmp","tmux":"dict-a-2-2","note":""}'
eq 'suffix counts up past the taken one' 'a-2-3' "$(_dict_free_id a-2)"
_dict_remove a-2-2

t 'reload'
# Reload must not care what the calling shell has done to its options: this one
# turns off bare_glob_qual, which makes the (N) in the function's own glob
# literal and used to end reload with "no matches found".
(
  unsetopt bareglobqual
  dict-reload >/dev/null 2>&1
) && ok 'reload survives exotic glob options' \
  || no 'reload survives exotic glob options' 'reloaded' 'failed'
# ... and it really did put the functions back.
whence -w dict-where >/dev/null 2>&1 && ok 'reload leaves the functions loaded' \
  || no 'reload leaves the functions loaded' 'defined' 'missing'
# The dispatcher lives in the plugin file, not functions/: reload must redefine it.
dict() { print stale }
dict-reload >/dev/null 2>&1
[[ "$(dict bogus 2>&1)" == *'unknown command'* ]] && ok 'reload redefines the dispatcher' \
  || no 'reload redefines the dispatcher' 'fresh dict' 'stale dict'
eq 'reload does not grow fpath' 1 ${#${(M)fpath:#$DICTATOR_HOME/functions}}

t 'require'
fails 'missing command detected' _dict_require definitely-not-a-real-command
_dict_require jq && ok 'present command accepted' || no 'present command accepted' 0 1

t 'status hook'
HOOK=$DICT_ROOT/hooks/dict-status.sh

DICTATOR_ID=h-1 $HOOK running
eq 'hook writes running'  'running' "$(_dict_status_get h-1)"
DICTATOR_ID=h-1 $HOOK waiting
eq 'hook overwrites'      'waiting' "$(_dict_status_get h-1)"
DICTATOR_ID=h-1 $HOOK done
eq 'hook writes done'     'done'    "$(_dict_status_get h-1)"

# No DICTATOR_ID means the session is not ours: write nothing, succeed anyway.
BEFORE=$(ls $DICTATOR_STATE/state/ | wc -l | tr -d ' ')
$HOOK running; eq 'no id still exits 0' 0 $?
eq 'no id wrote nothing' "$BEFORE" "$(ls $DICTATOR_STATE/state/ | wc -l | tr -d ' ')"

# A hook that fails would block Claude Code, so it must exit 0 even when misused.
DICTATOR_ID=h-1 $HOOK; eq 'missing argument still exits 0' 0 $?

t 'agy hook'
# agy wants JSON on stdout from every hook, whatever happens.
AGY=$DICT_ROOT/hooks/dict-agy.sh
eq 'start prints {}'       '{}' "$(print -r -- '{"conversationId":"C9"}' | DICTATOR_ID=h-agy $AGY start)"
eq 'start writes running'  'running' "$(_dict_status_get h-agy)"
eq 'start keeps the conversation id' 'C9' "$(<$DICTATOR_STATE/state/h-agy.session)"
eq 'done prints {}'        '{}' "$(print -r -- '{}' | DICTATOR_ID=h-agy $AGY done)"
eq 'done writes done'      'done' "$(_dict_status_get h-agy)"
eq 'garbage stdin still {}' '{}' "$(print -r -- 'not json' | DICTATOR_ID=h-agy $AGY start)"
eq 'garbage keeps the id'  'C9' "$(<$DICTATOR_STATE/state/h-agy.session)"
eq 'empty stdin still {}'  '{}' "$(DICTATOR_ID=h-agy $AGY running </dev/null)"
BEFORE=$(ls $DICTATOR_STATE/state/ | wc -l | tr -d ' ')
eq 'not ours: still {}'    '{}' "$(print -r -- '{"conversationId":"X"}' | $AGY start)"
eq 'not ours: nothing written' "$BEFORE" "$(ls $DICTATOR_STATE/state/ | wc -l | tr -d ' ')"
print -r -- '{}' | DICTATOR_ID=h-agy $AGY >/dev/null; eq 'missing argument exits 0' 0 $?
# SessionStart does not always fire; Stop carries the id too, and catches a switched conversation.
print -r -- '{"conversationId":"C10"}' | DICTATOR_ID=h-agy $AGY done >/dev/null
eq 'done keeps the conversation id' 'C10' "$(<$DICTATOR_STATE/state/h-agy.session)"
# Only start and done read stdin: an agy that keeps it open must not stall every prompt.
SECONDS=0; DICTATOR_ID=h-agy $AGY running >/dev/null < <(sleep 3)
(( SECONDS < 2 )) && ok 'running does not wait for stdin' || no 'running does not wait for stdin' '<2s' "${SECONDS}s"
# The id ends up in a shell command line: anything but an id is dropped.
print -r -- '{"conversationId":"x'"'"'; touch pwn; #"}' | DICTATOR_ID=h-bad $AGY start >/dev/null
[[ -f $DICTATOR_STATE/state/h-bad.session ]] && no 'a hostile id is not kept' 'absent' "$(<$DICTATOR_STATE/state/h-bad.session)" \
  || ok 'a hostile id is not kept'

t 'derived state'
GONE=$DICTATOR_STATE/gone
mkdir -p $GONE
_dict_add "{\"id\":\"s-orphan\",\"title\":\"t\",\"dir\":\"$DICTATOR_STATE/never-existed\",\"tmux\":\"dict-s-orphan\",\"created\":\"$(_dict_now)\",\"note\":\"\"}"
_dict_add "{\"id\":\"s-dead\",\"title\":\"t\",\"dir\":\"$GONE\",\"tmux\":\"dict-s-dead\",\"created\":\"$(_dict_now)\",\"note\":\"\"}"
eq 'missing directory is orphan' 'orphan' "$(_dict_state_of s-orphan)"
eq 'no tmux session is dead'     'dead'   "$(_dict_state_of s-dead)"
fails 'unknown id returns non-zero' _dict_state_of s-nope

# A real tmux session, created and destroyed for this assertion only.
_dict_tmux new-session -d -s dict-s-live -c $GONE 2>/dev/null
_dict_add "{\"id\":\"s-live\",\"title\":\"t\",\"dir\":\"$GONE\",\"tmux\":\"dict-s-live\",\"created\":\"$(_dict_now)\",\"note\":\"\"}"
eq 'live session with no status is unknown' 'unknown' "$(_dict_state_of s-live)"
_dict_status_set s-live waiting
eq 'live session reports hook status'       'waiting' "$(_dict_state_of s-live)"
_dict_tmux kill-session -t '=dict-s-live' 2>/dev/null
eq 'killed session becomes dead'            'dead'    "$(_dict_state_of s-live)"

t 'age'
eq 'fresh timestamp is minutes' '0m' "$(_dict_age "$(_dict_now)")"
eq 'garbage timestamp'          '?'  "$(_dict_age 'not-a-date')"

t 'ls'
# One line per session, no header row.
eq 'ls lists every id' 4 "$(dict-ls | wc -l | tr -d ' ')"
dict-ls | grep -q 's-dead' && ok 'ls mentions s-dead' || no 'ls mentions s-dead' 'match' 'no match'
eq 'ls emits no escape codes when piped' 0 "$(dict-ls | grep -c $'\e' | tr -d ' ')"
# The root is stripped first; what is left is the identity.
eq 'label strips the Work root'  'acme/api' "$(_dict_repo_label $HOME/Work/acme/api)"
eq 'label keeps three at most'   'contoso/cms/backend' \
   "$(_dict_repo_label $HOME/Src/gitlab.com/contoso/cms/backend)"
# 34 characters is over the 28 cap, so it drops to the last component alone.
eq 'label falls back when long'  'repo' \
   "$(_dict_repo_label $HOME/Src/host/a-very-long-organisation-name/repo)"
eq 'repo label of a bare name'   'api'     "$(_dict_repo_label /api)"
eq 'long titles are truncated'             40        "${#$(_dict_trunc 'x123456789012345678901234567890123456789012345678901234567890' 40)}"

t 'repository discovery'
FAKE=$DICTATOR_STATE/fake
mkdir -p $FAKE/work/client/project/.git
mkdir -p $FAKE/src/github.com/org/repo/.git
mkdir -p $FAKE/work/client/not-a-repo
DICTATOR_ROOTS=($FAKE/work $FAKE/src)

eq 'finds depth-2 repo' 1 "$(_dict_repos --refresh | grep -c 'work/client/project$' | tr -d ' ')"
eq 'finds depth-4 repo' 1 "$(_dict_repos          | grep -c 'src/github.com/org/repo$' | tr -d ' ')"
eq 'ignores plain dirs' 0 "$(_dict_repos          | grep -c 'not-a-repo' | tr -d ' ')"
eq 'result is cached'   2 "$(wc -l < $DICTATOR_STATE/repos.cache | tr -d ' ')"

# A worktree has .git as a *file*, not a directory, and must still be found.
mkdir -p $FAKE/work/client/wt
print -r -- 'gitdir: /elsewhere' > $FAKE/work/client/wt/.git
eq 'finds worktree checkouts' 1 "$(_dict_repos --refresh | grep -c 'work/client/wt$' | tr -d ' ')"

# Regression: a shell with bare_glob_qual off took the (N/) that filtered the
# roots literally, decided no root existed, and wrote an empty cache — the
# repository picker came up with nothing in it.
eq 'a rescan survives exotic glob options' 3 \
   "$( (unsetopt bareglobqual; _dict_repos --refresh) 2>/dev/null | grep -c . | tr -d ' ')"

# Regression: zsh does no word splitting, so a "${VAR:-a b}" default would
# collapse both roots into one bogus element and silently find nothing.
eq 'default roots are two separate paths' 2 \
   "$(DICTATOR_ROOTS=() _dict_roots | wc -l | tr -d ' ')"

t 'customer'
CROOTS=($HOME/Src $HOME/Work)
DICTATOR_CUSTOMERS=( Src/gitlab.acme.io ACME  Src/gitlab.acme.io/infra/teas TEAS )
eq 'prefix match'                  ACME    "$(_dict_customer $HOME/Src/gitlab.acme.io/app/api $CROOTS)"
eq 'longest prefix wins'           TEAS    "$(_dict_customer $HOME/Src/gitlab.acme.io/infra/teas/tf $CROOTS)"
eq 'the prefix itself matches'     ACME    "$(_dict_customer $HOME/Src/gitlab.acme.io $CROOTS)"
eq 'prefix must end at a /'        org     "$(_dict_customer $HOME/Src/gitlab.acme.iox/org/x $CROOTS)"
eq 'host path falls back to org'   globex  "$(_dict_customer $HOME/Src/github.com/globex/web $CROOTS)"
eq 'plain path falls back to first dir' initech "$(_dict_customer $HOME/Work/initech/api $CROOTS)"
eq 'outside every root'            opt "$(_dict_customer /opt/elsewhere/x $CROOTS)"
eq 'empty path'                    '-'     "$(_dict_customer '' $CROOTS)"
_dict_customer $HOME/Src/gitlab.acme.io/app >/dev/null $CROOTS
eq 'REPLY carries it without a fork' ACME "$REPLY"
DICTATOR_CUSTOMERS=()
eq 'no map at all still works'     globex  "$(_dict_customer $HOME/Src/github.com/globex/web $CROOTS)"
# The config is sourced inside a function: the map must still land globally,
# and a config that does not even parse must cost the map, not the listing.
CFGDIR=$DICTATOR_STATE/xdg
mkdir -p $CFGDIR/dictator
print -r -- 'DICTATOR_CUSTOMERS=( Src/gitlab.acme.io FROMCFG )' > $CFGDIR/dictator/config
eq 'config map is read' FROMCFG \
   "$(XDG_CONFIG_HOME=$CFGDIR; _dict_config; _dict_customer $HOME/Src/gitlab.acme.io/a $CROOTS)"
print -r -- 'this is not zsh (' > $CFGDIR/dictator/config
eq 'broken config falls back' globex \
   "$(XDG_CONFIG_HOME=$CFGDIR; DICTATOR_CUSTOMERS=(); _dict_config 2>/dev/null; _dict_customer $HOME/Src/github.com/globex/web $CROOTS)"
# A config whose last command returns non-zero worked fine: no warning.
print -r -- '[[ -d /nonexistent ]] && DICTATOR_ROOTS+=(/nonexistent)' > $CFGDIR/dictator/config
eq 'a false last line is not a failure' '' "$(XDG_CONFIG_HOME=$CFGDIR; _dict_config 2>&1)"
# ${x:?} aborts whatever sources it — it must not take the command down.
print -r -- 'print -r -- ${dict_test_unset:?}' > $CFGDIR/dictator/config
eq 'an aborting config is survived' 'survived' "$(XDG_CONFIG_HOME=$CFGDIR; _dict_config 2>/dev/null; print -r -- survived)"
(XDG_CONFIG_HOME=$CFGDIR; _dict_config 2>&1) | grep -q 'dict:' && ok 'an aborting config is reported' \
  || no 'an aborting config is reported' 'dict: …' 'silence'
# typeset -A in the config would be local to the function that sources it.
print -r -- 'typeset -A DICTATOR_CUSTOMERS=( Src/gitlab.acme.io TYPESET )' > $CFGDIR/dictator/config
eq 'a typeset map in the config still counts' TYPESET \
   "$(XDG_CONFIG_HOME=$CFGDIR; _dict_config; _dict_customer $HOME/Src/gitlab.acme.io/a $CROOTS)"
print -r -- 'DICTATOR_CUSTOMERS=( ~/Src/gitlab.acme.io TILDE  Src/gitlab.b.io/ SLASH )' > $CFGDIR/dictator/config
eq 'a ~ key matches'           TILDE "$(XDG_CONFIG_HOME=$CFGDIR; _dict_config; _dict_customer $HOME/Src/gitlab.acme.io/a $CROOTS)"
eq 'a trailing / key matches'  SLASH "$(XDG_CONFIG_HOME=$CFGDIR; _dict_config; _dict_customer $HOME/Src/gitlab.b.io/a $CROOTS)"
# One warning per listing, not one per session.
print -r -- 'print -r -- ${dict_test_unset:?}' > $CFGDIR/dictator/config
eq 'a listing warns once' 1 \
   "$( (XDG_CONFIG_HOME=$CFGDIR; _dict_tmux() { : }; _dict_cards >/dev/null) 2>&1 | grep -c 'dict:' | tr -d ' ')"
DICTATOR_CUSTOMERS=()

t 'worktree creation'
REPO=$DICTATOR_STATE/repo
mkdir -p $REPO
git -C $REPO init -q
git -C $REPO config user.email t@t; git -C $REPO config user.name t
print -r -- x > $REPO/f; git -C $REPO add f; git -C $REPO commit -qm init

WT=$(_dict_worktree_add $REPO wt-1)
eq 'worktree path returned' "$DICTATOR_STATE/worktrees/repo/wt-1" "$WT"
[[ -d $WT ]] && ok 'worktree exists on disk' || no 'worktree exists on disk' 'directory' 'missing'
eq 'branch created' 'wt-1' "$(git -C $WT rev-parse --abbrev-ref HEAD)"

# Second call for the same id must fail rather than clobber the first.
fails 'duplicate worktree refused' _dict_worktree_add $REPO wt-1

# An existing branch is checked out rather than re-created.
git -C $REPO branch wt-2
WT2=$(_dict_worktree_add $REPO wt-2)
eq 'existing branch reused' 'wt-2' "$(git -C $WT2 rev-parse --abbrev-ref HEAD)"

fails 'non-repo refused' _dict_worktree_add $FAKE/work/client/not-a-repo wt-3

t 'worktree restore'
WTR=$DICTATOR_STATE/worktrees/restore/wt-r
_dict_add "{\"id\":\"wt-r\",\"title\":\"t\",\"repo\":\"$REPO\",\"dir\":\"$WTR\",\"tmux\":\"dict-wt-r\",\"worktree\":true,\"branch\":\"wt-r-branch\",\"created\":\"$(_dict_now)\",\"note\":\"\"}"
_dict_worktree_restore wt-r >/dev/null
eq 'missing branch is recreated' 'wt-r-branch' "$(git -C $WTR branch --show-current)"
fails 'existing directory refused' _dict_worktree_restore wt-r
git -C $WTR -c user.name=t -c user.email=t@t commit -q --allow-empty -m 'kept work'
# Deleted behind git's back: the repository still has it registered.
rm -rf $WTR
_dict_worktree_restore wt-r >/dev/null
eq 'existing branch keeps its commits' 'kept work' "$(git -C $WTR log -1 --format=%s)"
rm -rf $WTR
git -C $REPO worktree prune
git -C $REPO worktree add -q $DICTATOR_STATE/elsewhere wt-r-branch
fails 'branch in use elsewhere refused' _dict_worktree_restore wt-r
[[ ! -e $WTR ]] && ok 'refusal leaves nothing behind' || no 'refusal leaves nothing behind' 'absent' 'present'
git -C $REPO worktree remove --force $DICTATOR_STATE/elsewhere
# dict sw end to end, minus the dialog and the tmux client.
sw_orphan() (   # $1 = exit status of the confirmation
  local answer=$1
  _dict_confirm() { return $answer }
  _dict_revive() { print -r -- "revived $1" }
  _dict_tmux() { [[ $1 != has-session ]] }
  dict-sw wt-r 2>&1
)
sw_orphan 1 >/dev/null
[[ ! -e $WTR ]] && ok 'dict sw: no leaves it alone' || no 'dict sw: no leaves it alone' 'absent' 'present'
SW_OUT=$(sw_orphan 0)
[[ -d $WTR ]] && ok 'dict sw: yes recreates it' || no 'dict sw: yes recreates it' 'present' "$SW_OUT"
eq 'dict sw: and revives the session' 1 "$(print -r -- $SW_OUT | grep -c '^revived wt-r$' | tr -d ' ')"
git -C $REPO worktree remove --force $WTR 2>/dev/null
_dict_set wt-r worktree false
fails 'non-worktree session refused' _dict_worktree_restore wt-r
_dict_remove wt-r

t 'picker lines'
LINES_OUT=$(DICT_PICK_LINES_ONLY=1 _dict_pick 2>/dev/null)
eq 'one line per session' 4 "$(print -r -- $LINES_OUT | wc -l | tr -d ' ')"
# The id rides in a hidden \x1f field so the visible layout can change freely.
eq 'hidden first field is the id' 's-dead' \
   "$(print -r -- $LINES_OUT | grep 's-dead' | cut -d $'\x1f' -f1)"
print -r -- $LINES_OUT | grep 's-dead' | cut -d $'\x1f' -f2 | grep -q 'dead' \
  && ok 'display carries the state' || no 'display carries the state' 'dead' 'missing'

# a-2, s-dead and s-live are dead; s-orphan is orphan and must not appear.
LINES_OUT=$(DICT_PICK_LINES_ONLY=1 _dict_pick --only dead 2>/dev/null)
eq 'filter by state'      3 "$(print -r -- $LINES_OUT | wc -l | tr -d ' ')"
eq 'filter excludes orphan' 0 "$(print -r -- $LINES_OUT | grep -c 's-orphan' | tr -d ' ')"
fails 'filter with no matches returns non-zero' _dict_pick --only running

# A query is matched by fzf, not by us, so what is asserted here is that the
# query reaches the picker instead of being mistaken for a flag.
eq 'a query still lists every candidate' 4 \
   "$(DICT_PICK_LINES_ONLY=1 _dict_pick s-dead 2>/dev/null | wc -l | tr -d ' ')"
# --action names the dialog and the enter key; its value must not be swallowed
# as the query, nor leave the option loop mid-list.
eq 'action verb is consumed as a flag' 3 \
   "$(DICT_PICK_LINES_ONLY=1 _dict_pick --action revive --only dead 2>/dev/null | wc -l | tr -d ' ')"
eq 'action verb combines with multi' 4 \
   "$(DICT_PICK_LINES_ONLY=1 _dict_pick --multi --action remove 2>/dev/null | wc -l | tr -d ' ')"

t 'row order'
# Own state and a stubbed tmux, so the sessions the suite already holds stay
# out of it. Newest created on top, whatever the state or the last activity:
# a list that reshuffles on every hook is one you cannot find things in.
row_order() (
  export DICTATOR_STATE=$(mktemp -d "$DICTATOR_STATE/order.XXXXXX") || exit 1
  mkdir -p $DICTATOR_STATE/state
  _dict_tmux() { print -rl -- dict-{waiting,running,done} }
  local id dir c
  for id c in running 02 dead 05 waiting 01 orphan 03 done 04; do
    dir=$DICTATOR_STATE; [[ $id == orphan ]] && dir=$DICTATOR_STATE/gone
    _dict_add "{\"id\":\"$id\",\"title\":\"t\",\"dir\":\"$dir\",\"tmux\":\"dict-$id\",\"created\":\"2026-01-${c}T00:00:00Z\",\"note\":\"\"}"
  done
  # The oldest session was the most recently active: it must not move up.
  print -r -- 'waiting 2026-09-01T00:00:00Z' > $DICTATOR_STATE/state/waiting.status
  print -r -- 'running 2026-02-01T00:00:00Z' > $DICTATOR_STATE/state/running.status
  print -r -- 'done 2026-02-01T00:00:00Z'    > $DICTATOR_STATE/state/done.status
  _dict_rows plain | cut -d $'\x1f' -f1 | tr '\n' ' '
)
eq 'newest created first, state and activity ignored' \
   'dead done orphan running waiting ' "$(row_order)"

# Kanban order: customer (case-insensitive), then phase with no phase last,
# then the state order above. The customer comes from the repo path.
kanban_order() (
  export DICTATOR_STATE=$(mktemp -d "$DICTATOR_STATE/kanban.XXXXXX") || exit 1
  export XDG_CONFIG_HOME=$DICTATOR_STATE/noconfig
  mkdir -p $DICTATOR_STATE/state
  DICTATOR_ROOTS=($HOME/Src)
  DICTATOR_CUSTOMERS=()
  _dict_tmux() { print -rl -- dict-{b-review,a-none,a-doing,a-new-wait,b-new} }
  local id cust phase
  for id cust phase in b-review Beta review  a-none alpha ''  a-new-dead alpha new \
                       a-doing alpha doing  a-new-wait alpha new  b-new Beta new; do
    _dict_add "$(jq -nc --arg id $id --arg d $DICTATOR_STATE --arg r $HOME/Src/gitlab.x.io/$cust/repo --arg p "$phase" \
      '{id:$id,title:"t",repo:$r,dir:$d,tmux:("dict-"+$id),created:"2026-01-01T00:00:00Z",note:"",phase:$p}')"
  done
  print -r -- 'done 2026-05-01T00:00:00Z'    > $DICTATOR_STATE/state/b-review.status
  print -r -- 'waiting 2026-05-01T00:00:00Z' > $DICTATOR_STATE/state/a-none.status
  print -r -- 'running 2026-05-01T00:00:00Z' > $DICTATOR_STATE/state/a-doing.status
  print -r -- 'waiting 2026-05-01T00:00:00Z' > $DICTATOR_STATE/state/a-new-wait.status
  print -r -- 'ended 2026-05-01T00:00:00Z'   > $DICTATOR_STATE/state/b-new.status
  case $1 in
    ids)  _dict_cards '' '' kanban | cut -d $'\x1f' -f1 | tr '\n' ' ' ;;
    ids-blocked) _dict_set a-doing phase blocked; _dict_set a-doing id a-blocked
          _dict_cards '' '' kanban | cut -d $'\x1f' -f1 | tr '\n' ' ' ;;
    card) _dict_cards '' '' newest | grep '^a-doing'$'\x1f' ;;
    rows) _dict_rows plain '' '' kanban | cut -d $'\x1f' -f1 | tr '\n' ' ' ;;
    customer) _dict_cards '' '' kanban Beta | cut -d $'\x1f' -f1 | tr '\n' ' ' ;;
    cycle) local o=$DICTATOR_STATE/order i; print -r -- kanban > $o
          for i in 1 2 3; do
            print -rn -- "$(_dict_pick_customer $o switch)[$(_dict_pick_reload $o | cut -d $'\x1f' -f1 | tr '\n' ' ')]"
          done ;;
    show) _dict_rows plain | cut -d $'\x1f' -f2 ;;
  esac
)
eq 'kanban: customer, phase, then newest' \
   'a-new-wait a-new-dead a-doing a-none b-new b-review ' "$(kanban_order ids)"
eq 'a customer filter keeps only their sessions' 'b-new b-review ' "$(kanban_order customer)"
eq 'the picker steps through customers and back to all' \
   ' switch · customer: alpha [a-new-wait a-new-dead a-doing a-none ] switch · customer: Beta [b-new b-review ] switch · customer: all [a-new-wait a-new-dead a-doing a-none b-new b-review ]' \
   "$(kanban_order cycle)"
eq 'kanban: blocked after review, before no phase' 'a-new-wait a-new-dead a-blocked a-none b-new b-review ' \
   "$(kanban_order ids-blocked)"
# Locale collation ignores the separator, so a customer whose name is a prefix
# of another's (acme, acme-ops) would be split in two around it.
prefix_order() (
  export DICTATOR_STATE=$(mktemp -d "$DICTATOR_STATE/prefix.XXXXXX") || exit 1
  export XDG_CONFIG_HOME=$DICTATOR_STATE/noconfig LC_ALL=en_US.UTF-8
  mkdir -p $DICTATOR_STATE/state
  DICTATOR_ROOTS=($HOME/Src)
  DICTATOR_CUSTOMERS=()
  _dict_tmux() { : }
  local id cust phase
  for id cust phase in a-rev acme review  o-new acme-ops new  a-new acme new  b-new acme1 new; do
    _dict_add "$(jq -nc --arg id $id --arg d $DICTATOR_STATE --arg r $HOME/Src/gitlab.x.io/$cust/repo --arg p "$phase" \
      '{id:$id,title:"t",repo:$r,dir:$d,tmux:("dict-"+$id),created:"2026-01-01T00:00:00Z",note:"",phase:$p}')"
  done
  _dict_cards '' '' kanban | cut -d $'\x1f' -f1 | tr '\n' ' '
)
eq 'a customer stays together whatever the locale' 'a-new a-rev o-new b-new ' "$(prefix_order)"
eq 'rows follow the same kanban order' \
   'a-new-wait a-new-dead a-doing a-none b-new b-review ' "$(kanban_order rows)"
eq 'a card carries id, state, phase, customer, title' \
   $'a-doing\x1frunning\x1fdoing\x1falpha\x1ft' "$(kanban_order card | cut -d $'\x1f' -f1-5)"
kanban_order show | grep -q 'running  doing ' && ok 'a row shows the phase next to the state' \
  || no 'a row shows the phase next to the state' 'running  doing' "$(kanban_order show | grep running)"
kanban_order show | grep 'waiting' | grep -q ' – ' && ok 'no phase shows a dash' \
  || no 'no phase shows a dash' '–' "$(kanban_order show | grep waiting)"
kanban_order show | grep -q ' alpha ' && ok 'a row shows the customer' \
  || no 'a row shows the customer' alpha "$(kanban_order show | head -1)"

t 'board'
BOARD=$(DICT_BOARD_DUMP=1 dict-board 2>&1)
eq 'board has the phase columns, blocked last' 'NEW PLANNING DOING REVIEW BLOCKED' \
   "$(print -r -- $BOARD | head -1 | sed -E 's/ \([0-9]+\)//g' | tr -s ' ' | sed 's/^ //;s/ $//')"
# The suite's sessions have no phase yet; the – column counts them all.
eq 'board counts sessions without a phase' "$(_dict_cards | grep -c $'\x1f–\x1f' | tr -d ' ')" \
   "$(print -r -- $BOARD | sed -n 's/.*no phase (\([0-9]*\)).*/\1/p')"
dict-phase s-dead doing >/dev/null
DICT_BOARD_DUMP=1 dict-board 2>&1 | grep -q 'DOING (1)' && ok 'board counts a phase' \
  || no 'board counts a phase' 'DOING (1)' "$(DICT_BOARD_DUMP=1 dict-board 2>&1 | head -1)"
DICT_BOARD_DUMP=1 dict-board 2>&1 | grep -q $'^doing\ts-dead\t' && ok 'board lists the card in its column' \
  || no 'board lists the card in its column' 'doing s-dead' "$(DICT_BOARD_DUMP=1 dict-board 2>&1)"
_dict_set s-dead phase ''

t 'view'
# DICTATOR_VIEW picks what a bare `dict sw` (prefix S) opens. An id or a query
# always means the picker: the board's own enter is `dict sw <id>`.
# The stubs write to a file: the picker's stdout is captured by dict-sw itself.
VF=$DICTATOR_STATE/view.out
viewed() ( : > $VF
  dict-board() { print -r -- board >> $VF }; _dict_pick() { print -r -- picker >> $VF; return 1 }
  "$@" >/dev/null 2>&1; print -r -- $(<$VF) )
eq 'board view, bare sw opens the board'  board  "$(DICTATOR_VIEW=board viewed dict-sw)"
eq 'board view, a query opens the picker' picker "$(DICTATOR_VIEW=board viewed dict-sw some-query)"
eq 'picker view opens the picker'         picker "$(DICTATOR_VIEW=picker viewed dict-sw)"
eq 'no view set opens the picker'         picker "$(unset DICTATOR_VIEW; viewed dict-sw)"
# The config is where people will set it, and popups only read the config.
mkdir -p $DICTATOR_STATE/xdgview/dictator
print -r -- 'DICTATOR_VIEW=board' > $DICTATOR_STATE/xdgview/dictator/config
eq 'the view is read from the config' board \
   "$(XDG_CONFIG_HOME=$DICTATOR_STATE/xdgview; unset DICTATOR_VIEW; viewed dict-sw)"

t 'picker tracking'
# Global --track pins the cursor to a row while typing: the best match is not
# focused and the list jumps. Only a phase key should follow its row.
PF=$DICTATOR_STATE/fzf.args
fzfargs=$( _dict_fzf() { print -rl -- "$@" > $PF; cat >/dev/null }
  _dict_pick --kanban-keys >/dev/null 2>&1; print -r -- "$(<$PF)" )
print -r -- $fzfargs | grep -qx -- --track && no 'no global --track' 'absent' 'present' \
  || ok 'no global --track'
print -r -- $fzfargs | grep -q '^right:track-current+' && ok 'phase key tracks its row once' \
  || no 'phase key tracks its row once' 'right:track-current+…' "$(print -r -- $fzfargs | grep '^right:')"

t 'where'
# The row for one session, id stripped, in the layout `dict ls` uses.
WHERE=$(dict-where s-dead 2>/dev/null)
print -r -- "$WHERE" | grep -q 's-dead' && ok 'where names the session' \
  || no 'where names the session' 's-dead' "$WHERE"
print -r -- "$WHERE" | grep -q $'\x1f' && no 'where drops the hidden id field' 'no \\x1f' 'field present' \
  || ok 'where drops the hidden id field'
# In a session it takes the id from the environment, prefixed or not.
eq 'where reads DICTATOR_ID'      "$WHERE" "$(DICTATOR_ID=s-dead dict-where 2>/dev/null)"
eq 'where accepts the tmux name'  "$WHERE" "$(dict-where dict-s-dead 2>/dev/null)"
fails 'where on an unknown id fails' dict-where nope-nope

t 'preview target'
# The picker's preview once silently showed "(not running)" for live sessions
# because capture-pane was handed a session target instead of a pane target.
_dict_tmux new-session -d -s dict-prev-1 -c $GONE 2>/dev/null
sleep 1
_dict_tmux capture-pane -pt '=dict-prev-1:' >/dev/null 2>&1 \
  && ok 'capture-pane accepts the target the preview uses' \
  || no 'capture-pane accepts the target the preview uses' 'rc=0' 'rc!=0'
# The form without the trailing colon is what was broken; keep it documented.
_dict_tmux capture-pane -pt '=dict-prev-1' 2>&1 | grep -q "can't find pane" \
  && ok 'session target without a colon is rejected by tmux' \
  || no 'session target without a colon is rejected by tmux' "can't find pane" 'accepted'
_dict_tmux kill-session -t '=dict-prev-1' 2>/dev/null

t 'help'
HELP=$(dict-help)
eq 'help mentions every command' 10 \
   "$(for c in new ls sw up cd note rename rm prune reload; do print -r -- $HELP | grep -c "dict $c" ; done | grep -vc '^0$')"
eq 'help mentions the prefix keys' 1 "$(print -r -- $HELP | grep -c 'prefix N')"
eq 'help mentions every state' 6 \
   "$(print -r -- $HELP | grep -cE '(running|waiting|done|ended|dead|orphan) ')"
eq 'help is plain when piped' 0 "$(dict-help | grep -c $'\e' | tr -d ' ')"

t 'cd'
eq 'cd moves the shell' "$GONE" "$(cd /tmp; dict-cd s-dead >/dev/null 2>&1; print -r -- $PWD)"
fails 'cd into a missing directory fails' dict-cd s-orphan

t 'transcript lookup'
export CLAUDE_CONFIG_DIR=$DICTATOR_STATE/claude
mkdir -p $CLAUDE_CONFIG_DIR/projects/-some-slug-abc123
print -r -- '{}' > $CLAUDE_CONFIG_DIR/projects/-some-slug-abc123/11111111-2222-3333-4444-555555555555.jsonl
_dict_transcript_exists 11111111-2222-3333-4444-555555555555 && ok 'existing transcript found' \
  || no 'existing transcript found' 0 1
fails 'missing transcript not found' _dict_transcript_exists 99999999-0000-0000-0000-000000000000

t 'revive'
_dict_add "{\"id\":\"r-1\",\"title\":\"revive me\",\"repo\":\"$GONE\",\"dir\":\"$GONE\",\"tmux\":\"dict-r-1\",\"claude_session\":\"11111111-2222-3333-4444-555555555555\",\"worktree\":false,\"branch\":\"-\",\"created\":\"$(_dict_now)\",\"note\":\"\"}"
eq 'starts out dead' 'dead' "$(_dict_state_of r-1)"

DICT_REVIVE_DRY_RUN=1 _dict_revive r-1 > $DICTATOR_STATE/cmd
eq 'resumes by session id' 'claude --resume 11111111-2222-3333-4444-555555555555' "$(<$DICTATOR_STATE/cmd)"

_dict_set r-1 claude_session 99999999-0000-0000-0000-000000000000
DICT_REVIVE_DRY_RUN=1 _dict_revive r-1 2>/dev/null > $DICTATOR_STATE/cmd
eq 'falls back to a fresh conversation' 'claude' "$(<$DICTATOR_STATE/cmd)"

fails 'unknown id refused'       _dict_revive r-nope
fails 'orphan directory refused' _dict_revive s-orphan

# The real thing: create it, confirm it lives, kill it.
_dict_revive r-1 >/dev/null 2>&1
eq 'revived session is alive' 'running' "$(_dict_state_of r-1)"
eq 'DICTATOR_ID is in the session environment' 'DICTATOR_ID=r-1' \
   "$(_dict_tmux show-environment -t '=dict-r-1' DICTATOR_ID 2>/dev/null)"
eq 'reviving a live session is a no-op' 'dict: r-1 is already running' "$(_dict_revive r-1)"
_dict_tmux kill-session -t '=dict-r-1' 2>/dev/null

t 'agents'
TU=11111111-2222-3333-4444-555555555555   # has a transcript, see above
eq 'claude new takes the id'       "claude --session-id $TU" "$(_dict_agent claude cmd new $TU)"
eq 'claude new without an id'      'claude'                  "$(_dict_agent claude cmd new '')"
eq 'claude resumes a transcript'   "claude --resume $TU"     "$(_dict_agent claude cmd resume $TU)"
fails 'claude cannot resume without a transcript' _dict_agent claude cmd resume 99999999-0000-0000-0000-000000000000
eq 'agy new'                       'agy'                     "$(_dict_agent agy cmd new '')"
eq 'agy resumes a conversation'    'agy --conversation C1'   "$(_dict_agent agy cmd resume C1)"
fails 'agy cannot resume without an id' _dict_agent agy cmd resume ''
eq 'agy stores no id up front'     ''                        "$(_dict_agent agy session)"
_dict_agent claude session | grep -qE '^[0-9a-f]{8}-([0-9a-f]{4}-){3}[0-9a-f]{12}$' \
  && ok 'claude stores a lowercase uuid' || no 'claude stores a lowercase uuid' uuid "$(_dict_agent claude session)"
eq 'unknown agent is claude'       "claude --session-id $TU" "$(_dict_agent nope cmd new $TU)"
eq 'no agent is claude'            "claude --session-id $TU" "$(_dict_agent '' cmd new $TU)"
eq 'DICTATOR_PROGRAM replaces the binary' '/x/probe --conversation C1' \
   "$(DICTATOR_PROGRAM=/x/probe _dict_agent agy cmd resume C1)"
# Installed = an agent file plus its binary on PATH. claude first, then by name.
AB=$DICTATOR_STATE/agentbin; mkdir -p $AB/both $AB/agy
for b in claude agy; do print '#!/bin/sh' > $AB/both/$b; chmod +x $AB/both/$b; done
cp $AB/both/agy $AB/agy/agy
eq 'installed agents, claude first' 'claude agy' "$(PATH=$AB/both:/usr/bin:/bin _dict_agents | tr '\n' ' ' | sed 's/ $//')"
eq 'an agent without its binary is left out' 'claude' "$(PATH=/usr/bin:/bin _dict_agents)"
# claude is the default and may be an alias that only the launch shell
# (zsh -ic) resolves, so it is listed even when PATH has no claude.
eq 'claude listed without its binary on PATH' 'claude agy' "$(PATH=$AB/agy:/usr/bin:/bin _dict_agents | tr '\n' ' ' | sed 's/ $//')"

t 'new by agent'
FZ=$DICTATOR_STATE/fzf.called
eq 'one agent installed: no dialog' 'claude' \
   "$(rm -f $FZ; _dict_fzf() { : > $FZ; head -1 }; PATH=/usr/bin:/bin _dict_pick_agent)"
[[ -f $FZ ]] && no 'one agent installed: fzf not run' 'not run' 'run' || ok 'one agent installed: fzf not run'
eq 'several agents: claude is first, enter takes it' 'claude' \
   "$(_dict_fzf() { head -1 }; PATH=$AB/both:/usr/bin:/bin _dict_pick_agent)"
# The whole dialog with its prompts stubbed: what lands in the registry and
# what tmux is asked to run.
TA=$DICTATOR_STATE/tmux.args
newas() ( unset TMUX; local choice=$1
  _dict_repos() { : }; _dict_fzf() { cat >/dev/null; print -r -- $GONE }
  _dict_pick_agent() { print -r -- $choice }
  _dict_ask() { [[ $1 == title ]] && print -r -- "$choice work" || print -r -- $3 }
  _dict_confirm() { return 1 }
  _dict_tmux() { print -r -- "$*" >> $TA }
  : > $TA; dict-new >/dev/null 2>&1 )
newas agy; eq 'new agy: agent stored' 'agy' "$(_dict_get agy-work | jq -r .agent)"
eq 'new agy: no id up front' '' "$(_dict_get agy-work | jq -r .session)"
grep -q 'new-session.* agy' $TA && ! grep -q -- '--session-id' $TA && ok 'new agy: launches agy' \
  || no 'new agy: launches agy' 'agy, no --session-id' "$(<$TA)"
newas claude; NU=$(_dict_get claude-work | jq -r .session)
eq 'new claude: agent stored' 'claude' "$(_dict_get claude-work | jq -r .agent)"
grep -q -- "claude --session-id $NU" $TA && [[ -n $NU ]] && ok 'new claude: launched with the stored id' \
  || no 'new claude: launched with the stored id' "claude --session-id $NU" "$(<$TA)"
eq 'new records drop claude_session' 'null' "$(_dict_get claude-work | jq -r .claude_session)"

t 'revive by agent'
_dict_add "{\"id\":\"ag-1\",\"title\":\"t\",\"repo\":\"$GONE\",\"dir\":\"$GONE\",\"tmux\":\"dict-ag-1\",\"agent\":\"agy\",\"session\":\"\",\"created\":\"$(_dict_now)\",\"note\":\"\"}"
eq 'agy without a conversation id starts fresh' 'agy' "$(DICT_REVIVE_DRY_RUN=1 _dict_revive ag-1 2>/dev/null)"
print -r -- C1 > $DICTATOR_STATE/state/ag-1.session
eq 'agy resumes the id its hook wrote' 'agy --conversation C1' "$(DICT_REVIVE_DRY_RUN=1 _dict_revive ag-1 2>/dev/null)"
_dict_add "{\"id\":\"ag-2\",\"title\":\"t\",\"repo\":\"$GONE\",\"dir\":\"$GONE\",\"tmux\":\"dict-ag-2\",\"agent\":\"claude\",\"session\":\"$TU\",\"created\":\"$(_dict_now)\",\"note\":\"\"}"
eq 'claude resumes from the session field' "claude --resume $TU" "$(DICT_REVIVE_DRY_RUN=1 _dict_revive ag-2 2>/dev/null)"

eq 'an agy row says so after the repository' 1 "$(_dict_rows plain | grep '^ag-1'$'\x1f' | grep -c ' · agy ')"
eq 'a claude row has no agent tag' 0 "$(_dict_rows plain | grep '^ag-2'$'\x1f' | grep -c ' · claude')"

_dict_add "{\"id\":\"ag-3\",\"title\":\"t\",\"repo\":\"$GONE\",\"dir\":\"$GONE\",\"tmux\":\"dict-ag-3\",\"agent\":\"\",\"session\":\"$TU\",\"created\":\"$(_dict_now)\",\"note\":\"\"}"
eq 'an empty agent is claude' "claude --resume $TU" "$(DICT_REVIVE_DRY_RUN=1 _dict_revive ag-3 2>/dev/null)"
eq 'an empty agent gets no tag' 0 "$(_dict_rows plain | grep '^ag-3'$'\x1f' | grep -c ' · ')"
eq 'an empty session with an empty agent starts claude' 'claude' \
   "$(_dict_set ag-3 session ''; DICT_REVIVE_DRY_RUN=1 _dict_revive ag-3 2>/dev/null)"

t 'adopt'
ADIR=$DICTATOR_STATE/elsewhere
mkdir -p $ADIR
git -C $ADIR init -q
AU=aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee
print -r -- '{"type":"x"}' > $CLAUDE_CONFIG_DIR/projects/-some-slug-abc123/$AU.jsonl
print -r -- "{\"cwd\":\"$ADIR\"}" >> $CLAUDE_CONFIG_DIR/projects/-some-slug-abc123/$AU.jsonl
eq 'adopt resumes the given session' "claude --resume $AU" \
   "$(DICT_REVIVE_DRY_RUN=1 dict-adopt ${(U)AU} 'Adopted Work' 2>/dev/null)"
eq 'adopted in its original directory' "$ADIR" "$(_dict_get adopted-work | jq -r .dir)"
eq 'adopt stores the agent and session' "claude $AU" "$(_dict_get adopted-work | jq -r '"\(.agent) \(.session)"')"
eq 'an adopted conversation is no longer offered' 0 "$(_dict_recent 100 | grep -c "^$AU")"
eq 'adopted worktree is never ours'    false   "$(_dict_get adopted-work | jq -r .worktree)"
eq 'adopted session starts new'        new     "$(_dict_get adopted-work | jq -r .phase)"
fails 'adopting twice refused'      dict-adopt $AU 'again'
fails 'non-uuid refused'            dict-adopt 'nope; rm -rf /' x
fails 'unknown transcript refused'  dict-adopt 99999999-0000-0000-0000-000000000000 x
DICT_PICK_LINES_ONLY=1 dict-adopt > $DICTATOR_STATE/recent
grep -q "^$AU"$'\x1f' $DICTATOR_STATE/recent && no 'adopted session leaves the picker' absent present \
  || ok 'adopted session leaves the picker'
_dict_remove adopted-work
DICT_PICK_LINES_ONLY=1 dict-adopt > $DICTATOR_STATE/recent
grep -q "^$AU"$'\x1f' $DICTATOR_STATE/recent && ok 'picker offers a free conversation' \
  || no 'picker offers a free conversation' present absent
print -r -- '{"type":"user","message":{"content":"fix the login"}}' >> $CLAUDE_CONFIG_DIR/projects/-some-slug-abc123/$AU.jsonl
print -r -- '{"type":"user","message":{"content":"<system-reminder>x</system-reminder>"}}' >> $CLAUDE_CONFIG_DIR/projects/-some-slug-abc123/$AU.jsonl
print -r -- '{"type":"assistant","message":{"content":[{"type":"tool_use"},{"type":"text","text":"done"}]}}' >> $CLAUDE_CONFIG_DIR/projects/-some-slug-abc123/$AU.jsonl
eq 'preview shows the conversation, not the plumbing' $'▶ you\nfix the login\n\n◀ claude\ndone' \
   "$(_dict_transcript_view $AU | sed $'s/\e\\[[0-9;]*m//g')"

t 'note'
dict-note s-dead 'waiting on review'
eq 'note stored'  'waiting on review'  "$(_dict_get s-dead | jq -r .note)"
dict-note s-dead 'now something else'
eq 'note replaced' 'now something else' "$(_dict_get s-dead | jq -r .note)"
fails 'note on unknown id fails' dict-note s-nope 'x'
fails 'note with no id fails'    dict-note

t 'rename'
dict-rename s-dead 'a better name' >/dev/null
eq 'title replaced' 'a better name' "$(_dict_get s-dead | jq -r .title)"
# Everything the id addresses must survive a retitle.
eq 'id unchanged'    's-dead'      "$(_dict_get s-dead | jq -r .id)"
eq 'tmux unchanged'  'dict-s-dead' "$(_dict_get s-dead | jq -r .tmux)"
eq 'note unchanged'  'now something else' "$(_dict_get s-dead | jq -r .note)"
# Multiple words arrive as one title, not just the first.
dict-rename s-dead one two three >/dev/null
eq 'the whole argument list is the title' 'one two three' "$(_dict_get s-dead | jq -r .title)"
eq 'sibling untouched' 't' "$(_dict_get s-orphan | jq -r .title)"
fails 'rename on unknown id fails' dict-rename s-nope 'x'
dict-rename s-dead 'a better name' >/dev/null

t 'phase'
eq 'no phase reads as dash'       '–'        "$(_dict_phase_of s-dead)"
eq 'set by name'                  'planning' "$(dict-phase s-dead planning)"
eq 'stored in the registry'       'planning' "$(_dict_get s-dead | jq -r .phase)"
eq 'next'                         'doing'    "$(dict-phase s-dead next)"
dict-phase s-dead review >/dev/null
eq 'next stops at review'         'review'   "$(dict-phase s-dead next)"
dict-phase s-dead new >/dev/null
eq 'prev stops at new'            'new'      "$(dict-phase s-dead prev)"
eq 'no argument prints it'        'new'      "$(dict-phase s-dead)"
fails 'unknown phase refused'     dict-phase s-dead done
eq 'refusal left it alone'        'new'      "$(_dict_phase_of s-dead)"
fails 'unknown id refused'        dict-phase nope-1 next
fails 'empty id refused'          dict-phase '' next
# prefix < and > run outside the session's environment and know only its tmux
# name; an id that itself starts with dict- must still win over the stripping.
eq 'the tmux name is accepted'    'review'   "$(dict-phase dict-s-dead review)"
_dict_add '{"id":"dict-x","title":"t","dir":"/tmp","tmux":"dict-dict-x","note":""}'
eq 'an id starting with dict- is itself' 'new' "$(dict-phase dict-x new)"
eq 'and its tmux name strips once'       'planning' "$(dict-phase dict-dict-x planning)"
_dict_remove dict-x
dict-phase s-dead new >/dev/null
fails 'unknown id has no phase'   _dict_phase_of nope-1
# The registry is all a phase touches: a session with no tmux and no directory
# can still be moved.
eq 'orphan can be moved'          'new'      "$(dict-phase s-orphan next)"
eq 'prev from no phase stays put' '–'        "$(dict-phase a-2 prev)"
eq 'and writes nothing'           'null'     "$(_dict_get a-2 | jq -r .phase)"
_dict_set s-orphan phase bogus
eq 'unknown stored value is dash' '–'        "$(_dict_phase_of s-orphan)"
eq 'next from an unknown value'   'new'      "$(dict-phase s-orphan next)"
eq 'title survives a phase change' 'a better name' "$(_dict_get s-dead | jq -r .title)"

# blocked is a side track, not a step: it toggles, and leaving it returns to
# the phase the work was in.
dict-phase s-dead doing >/dev/null
eq 'block'                          'blocked' "$(dict-phase s-dead blocked)"
eq 'blocked reads back'             'blocked' "$(_dict_phase_of s-dead)"
eq 'blocking again unblocks'        'doing'   "$(dict-phase s-dead blocked)"
dict-phase s-dead blocked >/dev/null
eq 'next on a blocked card unblocks' 'doing'  "$(dict-phase s-dead next)"
dict-phase s-dead blocked >/dev/null
eq 'prev on a blocked card unblocks' 'doing'  "$(dict-phase s-dead prev)"
dict-phase s-dead blocked >/dev/null
eq 'naming a phase leaves blocked'  'review'  "$(dict-phase s-dead review)"
eq 'and forgets where it was'       'review'  "$(dict-phase s-dead next)"
dict-phase s-dead blocked >/dev/null; dict-phase s-dead blocked >/dev/null
eq 'unblock after a named phase returns there' 'review' "$(_dict_phase_of s-dead)"
# Blocking work that never had a phase brings it back to none.
eq 'block from no phase'            'blocked' "$(dict-phase a-2 blocked)"
eq 'unblock to no phase'            '–'       "$(dict-phase a-2 blocked)"
_dict_set a-2 phase ''
dict-phase s-dead new >/dev/null

t 'worktree safety'
# A clean worktree whose commits are all on main is safe to delete.
git -C $REPO branch -M main 2>/dev/null
WT3=$(_dict_worktree_add $REPO wt-clean)
fails 'clean worktree has no work' _dict_worktree_has_work $WT3

# Uncommitted changes must stop the deletion.
print -r -- 'edited' > $WT3/f
_dict_worktree_has_work $WT3 && ok 'dirty worktree has work' \
  || no 'dirty worktree has work' 'yes' 'no'

# So must a commit that exists nowhere else.
git -C $WT3 add f; git -C $WT3 commit -qm 'local only'
_dict_worktree_has_work $WT3 && ok 'unmerged commit counts as work' \
  || no 'unmerged commit counts as work' 'yes' 'no'

# A directory that is not a repository at all is the undeterminable case,
# and undeterminable must mean "keep it".
_dict_worktree_has_work $GONE && ok 'undeterminable counts as work' \
  || no 'undeterminable counts as work' 'yes' 'no'

t 'last activity'
_dict_add "{\"id\":\"act-1\",\"title\":\"t\",\"repo\":\"$GONE\",\"dir\":\"$GONE\",\"tmux\":\"dict-act-1\",\"worktree\":false,\"branch\":\"-\",\"created\":\"2020-01-01T00:00:00Z\",\"note\":\"\"}"
eq 'falls back to created when no status file' 1577836800 \
   "$(_dict_last_activity act-1 '2020-01-01T00:00:00Z')"
_dict_status_set act-1 done
# The status file was just written, so activity must be recent, not 2020.
(( $(_dict_last_activity act-1 '2020-01-01T00:00:00Z') > $(date -u +%s) - 60 )) \
  && ok 'status file mtime wins over created' \
  || no 'status file mtime wins over created' 'recent' 'old'

t 'rm'
_dict_add "{\"id\":\"d-1\",\"title\":\"delete me\",\"repo\":\"$GONE\",\"dir\":\"$GONE\",\"tmux\":\"dict-d-1\",\"claude_session\":\"\",\"worktree\":false,\"branch\":\"-\",\"created\":\"$(_dict_now)\",\"note\":\"\"}"
_dict_status_set d-1 done
_dict_forget d-1 >/dev/null
fails 'entry gone from registry' _dict_get d-1
[[ -f $(_dict_status_file d-1) ]] && no 'status file removed' 'absent' 'present' || ok 'status file removed'
# An id comes back with the same title; it must not inherit an old conversation.
print -r -- OLD > $DICTATOR_STATE/state/d-2.session
_dict_add "{\"id\":\"d-2\",\"title\":\"t\",\"repo\":\"$GONE\",\"dir\":\"$GONE\",\"tmux\":\"dict-d-2\",\"agent\":\"agy\",\"session\":\"\",\"worktree\":false,\"branch\":\"-\",\"created\":\"$(_dict_now)\",\"note\":\"\"}"
_dict_forget d-2 >/dev/null
[[ -f $DICTATOR_STATE/state/d-2.session ]] && no 'session file removed' 'absent' 'present' || ok 'session file removed'
fails 'rm on unknown id fails' dict-rm d-nope

# Ordering, not cosmetics: `dict rm` runs in a popup owned by a client that may
# be sitting in the session being removed, and the kill can take that popup
# down. Everything that must outlive the kill therefore happens before it — a
# live session that is forgotten leaves no entry behind even if the run stops
# at the kill.
_dict_tmux new-session -d -s dict-d-live -c $GONE 2>/dev/null
_dict_add "{\"id\":\"d-live\",\"title\":\"forget me while running\",\"repo\":\"$GONE\",\"dir\":\"$GONE\",\"tmux\":\"dict-d-live\",\"claude_session\":\"\",\"worktree\":false,\"branch\":\"-\",\"created\":\"$(_dict_now)\",\"note\":\"\"}"
_dict_forget d-live >/dev/null
fails 'a running session leaves no entry' _dict_get d-live
_dict_tmux has-session -t '=dict-d-live' 2>/dev/null \
  && no 'the tmux session is gone too' 'absent' 'present' \
  || ok 'the tmux session is gone too'

# A worktree with work survives being forgotten: the record goes, the code stays.
_dict_add "{\"id\":\"wt-clean\",\"title\":\"keep my work\",\"repo\":\"$REPO\",\"dir\":\"$WT3\",\"tmux\":\"dict-wt-clean\",\"claude_session\":\"\",\"worktree\":true,\"branch\":\"wt-clean\",\"created\":\"$(_dict_now)\",\"note\":\"\"}"
_dict_forget wt-clean >/dev/null
fails 'entry forgotten' _dict_get wt-clean
[[ -d $WT3 ]] && ok 'worktree with work is left on disk' \
  || no 'worktree with work is left on disk' 'present' 'deleted'

t 'prune candidates'
# act-1 was just touched, so a 7-day sweep must not offer it.
eq 'freshly touched is not stale' 0 "$(_dict_stale 7 | grep -c '^act-1$' | tr -d ' ')"

# Age it by rewriting the status file's mtime to 30 days ago.
touch -t $(date -u -v-30d +%Y%m%d%H%M) "$(_dict_status_file act-1)"
eq 'old and not alive is stale'   1 "$(_dict_stale 7  | grep -c '^act-1$' | tr -d ' ')"
eq 'a longer window spares it'    0 "$(_dict_stale 60 | grep -c '^act-1$' | tr -d ' ')"

# A live session is never a candidate, however old its record.
_dict_tmux new-session -d -s dict-alive-1 -c $GONE 2>/dev/null
_dict_add "{\"id\":\"alive-1\",\"title\":\"t\",\"repo\":\"$GONE\",\"dir\":\"$GONE\",\"tmux\":\"dict-alive-1\",\"worktree\":false,\"branch\":\"-\",\"created\":\"2020-01-01T00:00:00Z\",\"note\":\"\"}"
_dict_status_set alive-1 running
touch -t $(date -u -v-30d +%Y%m%d%H%M) "$(_dict_status_file alive-1)"
eq 'a running session is never stale' 0 "$(_dict_stale 7 | grep -c '^alive-1$' | tr -d ' ')"
_dict_tmux kill-session -t '=dict-alive-1' 2>/dev/null
eq 'once dead it becomes stale'       1 "$(_dict_stale 7 | grep -c '^alive-1$' | tr -d ' ')"

t 'kill keeps the record'
_dict_tmux new-session -d -s dict-k-1 -c $GONE 2>/dev/null
_dict_add "{\"id\":\"k-1\",\"title\":\"stop me\",\"repo\":\"$GONE\",\"dir\":\"$GONE\",\"tmux\":\"dict-k-1\",\"claude_session\":\"11111111-2222-3333-4444-555555555555\",\"worktree\":false,\"branch\":\"-\",\"created\":\"$(_dict_now)\",\"note\":\"\"}"
_dict_status_set k-1 running
eq 'starts alive' 'running' "$(_dict_state_of k-1)"

# What `dict kill` does, without the dialog the test cannot answer.
_dict_tmux kill-session -t '=dict-k-1' 2>/dev/null
_dict_status_set k-1 ended
eq 'killed session is dead'   'dead' "$(_dict_state_of k-1)"
_dict_get k-1 >/dev/null 2>&1 && ok 'record survives a kill' \
  || no 'record survives a kill' 'present' 'gone'
DICT_REVIVE_DRY_RUN=1 _dict_revive k-1 > $DICTATOR_STATE/kcmd
eq 'a killed session can still be revived' \
   'claude --resume 11111111-2222-3333-4444-555555555555' "$(<$DICTATOR_STATE/kcmd)"

# rm is the other half: nothing survives it.
_dict_forget k-1 >/dev/null
fails 'rm leaves no record' _dict_get k-1

t 'unknown ids are refused before any dialog'
# If validation came after the confirm, these would open fzf and hang.
fails 'kill refuses an unknown id' dict-kill nope-1
fails 'rm refuses an unknown id'   dict-rm   nope-1

t 'alive filter'
# A session is killable whenever tmux still has it, whatever the hooks last
# wrote. waiting and done are alive; only dead and orphan are not.
_dict_tmux new-session -d -s dict-av-wait -c $GONE 2>/dev/null
_dict_tmux new-session -d -s dict-av-done -c $GONE 2>/dev/null
_dict_add "{\"id\":\"av-wait\",\"title\":\"waits\",\"repo\":\"$GONE\",\"dir\":\"$GONE\",\"tmux\":\"dict-av-wait\",\"worktree\":false,\"branch\":\"-\",\"created\":\"$(_dict_now)\",\"note\":\"\"}"
_dict_add "{\"id\":\"av-done\",\"title\":\"finished\",\"repo\":\"$GONE\",\"dir\":\"$GONE\",\"tmux\":\"dict-av-done\",\"worktree\":false,\"branch\":\"-\",\"created\":\"$(_dict_now)\",\"note\":\"\"}"
_dict_status_set av-wait waiting
_dict_status_set av-done done

ALIVE=$(DICT_PICK_LINES_ONLY=1 _dict_pick --alive 2>/dev/null | cut -d $'\x1f' -f1)
eq 'waiting is offered'  1 "$(print -r -- $ALIVE | grep -c '^av-wait$' | tr -d ' ')"
eq 'done is offered'     1 "$(print -r -- $ALIVE | grep -c '^av-done$' | tr -d ' ')"
eq 'dead is not offered' 0 "$(print -r -- $ALIVE | grep -c '^s-dead$'  | tr -d ' ')"
eq 'orphan is not offered' 0 "$(print -r -- $ALIVE | grep -c '^s-orphan$' | tr -d ' ')"

_dict_tmux kill-session -t '=dict-av-wait' 2>/dev/null
ALIVE=$(DICT_PICK_LINES_ONLY=1 _dict_pick --alive 2>/dev/null | cut -d $'\x1f' -f1)
eq 'once tmux is gone it drops out' 0 "$(print -r -- $ALIVE | grep -c '^av-wait$' | tr -d ' ')"
_dict_tmux kill-session -t '=dict-av-done' 2>/dev/null

t 'tmux config'
# Nothing else exercises the config, and a typo in it fails silently: the
# server starts, the binding is simply absent.
_dict_gen_conf
GEN=$(_dict_conf)
eq 'the generated config lives in the state dir' "$DICTATOR_STATE/tmux.conf" "$GEN"
eq 'no placeholder survives generation' 0 "$(grep -c '@DICTATOR_HOME@\|@CONF@' $GEN | tr -d ' ')"
grep -q "$DICT_ROOT/dictator.plugin.zsh" $GEN \
  && ok 'popups carry an absolute plugin path' \
  || no 'popups carry an absolute plugin path' "$DICT_ROOT" 'missing'

command tmux -L $CONFSOCK -f $GEN new-session -d -s conftest 2>/dev/null
KEYS=$(command tmux -L $CONFSOCK list-keys 2>/dev/null)

for k in N S R K X '?' r Enter c B; do
  print -r -- $KEYS | grep -qE "T prefix +\Q$k\E " \
    && ok "prefix $k is bound" || no "prefix $k is bound" 'bound' 'missing'
done
for k in '<' '>'; do
  print -r -- $KEYS | grep -E "T prefix +\Q$k\E " | grep -q 'dict phase' \
    && ok "prefix $k moves the phase" || no "prefix $k moves the phase" 'dict phase' "$(print -r -- $KEYS | grep -E "T prefix +\Q$k\E ")"
done
# Without this a client whose session is destroyed is thrown out of tmux, and
# the popup it was running dies with it.
# The status bar doubles as the cheat sheet, so the keys have to survive
# generation — a stray quote in the template would leave it empty.
command tmux -L $CONFSOCK show-options -g status-right 2>/dev/null | grep -q 'switch' \
  && ok 'the status bar carries the key hints' \
  || no 'the status bar carries the key hints' 'switch' 'missing'
eq 'destroyed sessions do not detach the client' 'detach-on-destroy off' \
   "$(command tmux -L $CONFSOCK show-options -g detach-on-destroy 2>/dev/null)"
eq 'programs in a session can set the clipboard' 'set-clipboard on' \
   "$(command tmux -L $CONFSOCK show-options -s set-clipboard 2>/dev/null)"
eq 'prefix is C-a' 'prefix C-a' \
   "$(command tmux -L $CONFSOCK show-options -g prefix 2>/dev/null)"

# The bug this replaced: tmux expanded $DICTATOR_HOME at parse time, so any
# load from an environment without it produced `source /dictator.plugin.zsh`
# and every popup flashed and vanished. Reload with the variable gone.
(
  unset DICTATOR_HOME
  command tmux -L $CONFSOCK source-file $GEN 2>/dev/null
)
command tmux -L $CONFSOCK list-keys 2>/dev/null | grep -q "source /dictator.plugin.zsh" \
  && no 'a reload without DICTATOR_HOME keeps the path' 'absolute path' 'empty path' \
  || ok 'a reload without DICTATOR_HOME keeps the path'
command tmux -L $CONFSOCK kill-server 2>/dev/null

t 'socket isolation'
_dict_tmux new-session -d -s iso-1 -c $GONE
_dict_tmux has-session -t '=iso-1' 2>/dev/null \
  && ok 'session lives on the dictator socket' \
  || no 'session lives on the dictator socket' 'present' 'missing'
# The whole point: it must be invisible to the default server, so that killing
# one server can never take the other down with it.
command tmux -L default has-session -t '=iso-1' 2>/dev/null \
  && no 'invisible on the default socket' 'absent' 'present' \
  || ok 'invisible on the default socket'
eq 'socket is overridable' "dictator-test-$$" "$(_dict_socket)"
eq 'template is the one in this checkout' "$DICT_ROOT/tmux/dictator.conf" "$(_dict_template)"
eq 'config is generated into the state dir' "$DICTATOR_STATE/tmux.conf" "$(_dict_conf)"
# The current-session bindings read $DICTATOR_ID in the popup's own shell. In
# double quotes tmux would expand it while parsing the config, freezing the id
# of whoever reloaded into the binding for everyone — a bug with no symptom
# until you press the key in a different session.
_dict_gen_conf
eq 'DICTATOR_ID survives config generation unexpanded' \
   2 "$(grep -c 'dict \(kill\|rm\) \$DICTATOR_ID' "$(_dict_conf)")"
_dict_tmux kill-session -t '=iso-1' 2>/dev/null

t 'session launches its program'
# A stand-in for claude: records that it ran, with which arguments, in which
# directory, and whether .envrc had been applied.
LAUNCHDIR=$DICTATOR_STATE/launch
mkdir -p $LAUNCHDIR
print -r -- 'export DICT_ENVRC_MARKER=loaded' > $LAUNCHDIR/.envrc
command -v direnv >/dev/null && direnv allow $LAUNCHDIR 2>/dev/null

PROBE=$DICTATOR_STATE/probe
cat > $PROBE <<PROBE_EOF
#!/bin/sh
{ echo "args=\$*"; echo "pwd=\$PWD"; echo "id=\${DICTATOR_ID:-none}"; echo "envrc=\${DICT_ENVRC_MARKER:-unset}"; } > $DICTATOR_STATE/probe.out
PROBE_EOF
chmod +x $PROBE

_dict_add "{\"id\":\"l-1\",\"title\":\"launch\",\"repo\":\"$LAUNCHDIR\",\"dir\":\"$LAUNCHDIR\",\"tmux\":\"dict-l-1\",\"claude_session\":\"11111111-2222-3333-4444-555555555555\",\"worktree\":false,\"branch\":\"-\",\"created\":\"$(_dict_now)\",\"note\":\"\"}"
DICTATOR_PROGRAM=$PROBE _dict_revive l-1 >/dev/null 2>&1

for _ in 1 2 3 4 5 6 7 8 9 10; do [[ -f $DICTATOR_STATE/probe.out ]] && break; sleep 1; done

if [[ -f $DICTATOR_STATE/probe.out ]]; then
  ok 'program actually started'
  eq 'resumed with the session id' 'args=--resume 11111111-2222-3333-4444-555555555555' \
     "$(grep '^args=' $DICTATOR_STATE/probe.out)"
  eq 'started in the session directory' "pwd=$LAUNCHDIR" "$(grep '^pwd=' $DICTATOR_STATE/probe.out)"
  eq 'DICTATOR_ID reached the program'  'id=l-1' "$(grep '^id=' $DICTATOR_STATE/probe.out)"
  if command -v direnv >/dev/null; then
    eq 'envrc was applied before launch' 'envrc=loaded' "$(grep '^envrc=' $DICTATOR_STATE/probe.out)"
  fi
else
  no 'program actually started' 'probe.out written' 'nothing after 10s'
fi

# A clean exit must take the tmux session with it: quitting Claude should
# close the window, not leave an empty shell behind.
for _ in 1 2 3 4 5 6 7 8 9 10; do
  _dict_tmux has-session -t '=dict-l-1' 2>/dev/null || break
  sleep 1
done
_dict_tmux has-session -t '=dict-l-1' 2>/dev/null \
  && no 'clean exit closes the session' 'gone' 'still alive' \
  || ok 'clean exit closes the session'

t 'a failing program leaves a shell'
# The opposite case: if the session vanished on failure, the error would go
# with it, so a non-zero exit must drop to a shell instead.
FAILPROBE=$DICTATOR_STATE/failprobe
print -r -- '#!/bin/sh' > $FAILPROBE
print -r -- 'exit 3'   >> $FAILPROBE
chmod +x $FAILPROBE
_dict_add "{\"id\":\"f-1\",\"title\":\"fails\",\"repo\":\"$GONE\",\"dir\":\"$GONE\",\"tmux\":\"dict-f-1\",\"claude_session\":\"\",\"worktree\":false,\"branch\":\"-\",\"created\":\"$(_dict_now)\",\"note\":\"\"}"
DICTATOR_PROGRAM=$FAILPROBE _dict_revive f-1 >/dev/null 2>&1
sleep 3
_dict_tmux has-session -t '=dict-f-1' 2>/dev/null \
  && ok 'failure keeps the session open' \
  || no 'failure keeps the session open' 'alive' 'gone'
_dict_tmux kill-session -t '=dict-f-1' 2>/dev/null

t 'preview window'
eq 'default preview keeps the old layout' 'right,50%,border-left,wrap,follow,<220(down,55%,border-top,wrap,follow)' \
  "$(DICTATOR_PREVIEW= _dict_preview_window wrap,)"
eq 'a size sets both layouts' 'right,30%,border-left,follow,<220(down,30%,border-top,follow)' \
  "$(DICTATOR_PREVIEW=30% _dict_preview_window)"
eq 'hidden starts hidden' 'right,50%,border-left,follow,hidden' "$(DICTATOR_PREVIEW=hidden _dict_preview_window)"
eq 'a bad value falls back' 'right,50%,border-left,follow,<220(down,55%,border-top,follow)' \
  "$(DICTATOR_PREVIEW=big _dict_preview_window 2>/dev/null)"
eq 'adopt reads its own variable' 'right,50%,border-left,wrap,follow,hidden' \
  "$(DICTATOR_PREVIEW=30% DICTATOR_ADOPT_PREVIEW=hidden _dict_preview_window wrap, DICTATOR_ADOPT_PREVIEW)"

t 'launch wrapper and DICTATOR_REPO'
WRAP_REPO=$DICTATOR_STATE/orig-repo
WRAP_WT=$DICTATOR_STATE/wt-dir
mkdir -p $WRAP_REPO $WRAP_WT

WRAPBIN=$DICTATOR_STATE/wrapper
cat > $WRAPBIN <<WRAP_EOF
#!/bin/sh
{ echo "wrap_id=\$DICTATOR_ID"; echo "wrap_repo=\$DICTATOR_REPO"; echo "wrap_args=\$*"; } > $DICTATOR_STATE/wrap.out
while [ \$# -gt 0 ]; do
  if [ "\$1" = "--" ]; then shift; break; fi
  shift
done
exec "\$@"
WRAP_EOF
chmod +x $WRAPBIN

WRAPPROBE=$DICTATOR_STATE/wrap-probe
cat > $WRAPPROBE <<WPROBE_EOF
#!/bin/sh
echo "child_pwd=\$PWD" >> $DICTATOR_STATE/wrap.out
echo "child_args=\$*" >> $DICTATOR_STATE/wrap.out
WPROBE_EOF
chmod +x $WRAPPROBE

_dict_add "{\"id\":\"w-1\",\"title\":\"wrapped\",\"repo\":\"$WRAP_REPO\",\"dir\":\"$WRAP_WT\",\"tmux\":\"dict-w-1\",\"claude_session\":\"\",\"worktree\":true,\"branch\":\"w-1\",\"created\":\"$(_dict_now)\",\"note\":\"\"}"
DICTATOR_PROGRAM=$WRAPPROBE \
  DICTATOR_WRAPPER="$WRAPBIN --label \"\$DICTATOR_ID\" --workdir \"\$DICTATOR_REPO\" --" \
  _dict_revive w-1 >/dev/null 2>&1

for _ in 1 2 3 4 5 6 7 8 9 10; do
  [[ -f $DICTATOR_STATE/wrap.out ]] && grep -q '^child_args=' $DICTATOR_STATE/wrap.out && break
  sleep 1
done

if [[ -f $DICTATOR_STATE/wrap.out ]]; then
  ok 'wrapper ran around the agent'
  eq 'wrapper received DICTATOR_ID'   'wrap_id=w-1'         "$(grep '^wrap_id=' $DICTATOR_STATE/wrap.out)"
  eq 'wrapper received DICTATOR_REPO' "wrap_repo=$WRAP_REPO" "$(grep '^wrap_repo=' $DICTATOR_STATE/wrap.out)"
  eq 'wrapper expanded flags before agent' \
     "wrap_args=--label w-1 --workdir $WRAP_REPO -- $WRAPPROBE" \
     "$(grep '^wrap_args=' $DICTATOR_STATE/wrap.out)"
  eq 'child ran in worktree dir'      "child_pwd=$WRAP_WT"   "$(grep '^child_pwd=' $DICTATOR_STATE/wrap.out)"
else
  no 'wrapper ran around the agent' 'wrap.out written' 'nothing after 10s'
fi
_dict_tmux kill-session -t '=dict-w-1' 2>/dev/null

print -r -- ""
print -r -- "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
