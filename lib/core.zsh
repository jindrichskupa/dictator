# lib/core.zsh — shared helpers. Sourced eagerly by dictator.plugin.zsh.
# Everything here is prefixed _dict_ and is private to the plugin.

_dict_state_dir() {
  local d=${DICTATOR_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/dictator}
  [[ -d $d/state ]] || mkdir -p $d/state
  print -r -- $d
}

# dictator runs its own tmux server, on its own socket and its own config file.
# Nothing here can reach — or kill — sessions on the default server, and no
# other tool's config can change how these sessions behave.
# Attach by hand with:  tmux -L dictator attach
_dict_socket() { print -r -- "${DICTATOR_SOCKET:-dictator}" }

_dict_template() { print -r -- "${DICTATOR_TEMPLATE:-$DICTATOR_HOME/tmux/dictator.conf}" }
_dict_conf()     { print -r -- "${DICTATOR_CONF:-$(_dict_state_dir)/tmux.conf}" }

# The template carries @DICTATOR_HOME@ and @CONF@ rather than $DICTATOR_HOME,
# and zsh substitutes them here. tmux would expand a $VAR at parse time using
# whatever environment triggered the load, and every `tmux source-file` run
# outside this plugin — `prefix r` included — has no DICTATOR_HOME. That
# produced bindings reading `source /dictator.plugin.zsh`: popups that flashed
# and vanished. Generating the file removes the question entirely.
_dict_gen_conf() {
  local tpl conf
  tpl=$(_dict_template)
  conf=$(_dict_conf)
  [[ -r $tpl ]] || return 0                 # an explicit DICTATOR_CONF needs no template
  [[ -f $conf && $conf -nt $tpl ]] && return 0
  sed -e "s|@DICTATOR_HOME@|${DICTATOR_HOME}|g" -e "s|@CONF@|${conf}|g" \
      $tpl > $conf.$$ && mv $conf.$$ $conf
}

_dict_tmux() {
  _dict_gen_conf
  command tmux -L "$(_dict_socket)" -f "$(_dict_conf)" "$@"
}

_dict_registry()    { print -r -- "$(_dict_state_dir)/sessions.jsonl" }
_dict_status_file() { print -r -- "$(_dict_state_dir)/state/$1.status" }
_dict_now()         { date -u +%Y-%m-%dT%H:%M:%SZ }

_dict_slug() {
  print -r -- "$1" \
    | tr '[:upper:]' '[:lower:]' \
    | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//' \
    | cut -c1-40
}

# The first id in the -2, -3 … series that no session holds. Used when the
# suggested id is taken: an id is also a tmux session name and a branch name,
# so two sessions can never share one.
_dict_free_id() {
  local base=$1
  integer n=1
  while _dict_get $base >/dev/null 2>&1; do
    (( n++ ))
    base=${1}-$n
  done
  print -r -- "$base"
}

_dict_require() {
  local c
  local -a missing
  for c in "$@"; do (( $+commands[$c] )) || missing+=$c; done
  (( $#missing )) || return 0
  print -ru2 -- "dict: missing required command(s): ${missing[*]}"
  print -ru2 -- "dict: install with: brew install ${missing[*]}"
  return 1
}

_dict_add() { print -r -- "$1" >> "$(_dict_registry)" }

# Print every well-formed line; warn about the rest instead of dying.
#
# One jq for the whole file, not one per line. Validating line by line spawned
# a process per session and was a third of the time the picker took to appear.
_dict_all() {
  local reg out
  integer total kept
  reg=$(_dict_registry)
  [[ -f $reg ]] || return 0
  out=$(jq -Rc 'fromjson? // empty' $reg 2>/dev/null)
  [[ -n $out ]] && print -r -- "$out"
  total=$(grep -c . $reg)
  kept=$([[ -n $out ]] && print -r -- "$out" | grep -c . || print -r -- 0)
  (( total > kept )) && print -ru2 -- "dict: skipping $(( total - kept )) malformed registry line(s)"
  return 0
}

_dict_get() {
  local out
  out=$(_dict_all 2>/dev/null | jq -c --arg id "$1" 'select(.id == $id)' | tail -1)
  [[ -n $out ]] || return 1
  print -r -- "$out"
}

# Rewrite through a temp file so an interrupted run cannot truncate the registry.
_dict_rewrite() {   # $1 = jq program, remaining args passed to jq
  local reg tmp prog=$1; shift
  reg=$(_dict_registry)
  [[ -f $reg ]] || return 0
  tmp=$(mktemp "${reg}.XXXXXX") || return 1
  if _dict_all 2>/dev/null | jq -c "$@" "$prog" > $tmp; then
    mv $tmp $reg
  else
    rm -f $tmp
    return 1
  fi
}

_dict_set() {
  _dict_rewrite 'if .id == $id then .[$k] = $v else . end' \
    --arg id "$1" --arg k "$2" --arg v "$3"
}

# The phase is where the work is, set by hand: new → planning → doing → review.
# Not the state, which is what Claude is doing. No phase, or one this version
# does not know, reads as –.
DICT_PHASES=(new planning doing review)
# blocked is a side track, not a step: next and prev never land on it. It is
# the last column, and leaving it returns to the phase recorded in blocked_from.
DICT_COLUMNS=($DICT_PHASES blocked)

_dict_phase_of() {   # $1 = id
  local p
  p=$(_dict_get "$1") || return 1
  p=$(print -r -- $p | jq -r '.phase // ""')
  (( ${DICT_COLUMNS[(Ie)$p]} )) && print -r -- $p || print -r -- '–'
}

_dict_remove() { _dict_rewrite 'select(.id != $id)' --arg id "$1" }

_dict_status_set() { print -r -- "$2 $(_dict_now)" > "$(_dict_status_file $1)" }

_dict_status_get() {
  local f
  f=$(_dict_status_file $1)
  [[ -f $f ]] || return 1
  local line="$(<$f)"
  print -r -- "${line%% *}"
}

# zsh/datetime rather than two `date` processes per row: with twenty sessions
# that was forty forks every time the list was drawn. strftime -r reads in the
# local zone, hence TZ.
_dict_age() {
  local ts=$1
  local -x TZ=UTC
  integer then now diff
  zmodload -F zsh/datetime b:strftime p:EPOCHSECONDS 2>/dev/null
  strftime -rs then '%Y-%m-%dT%H:%M:%SZ' "$ts" 2>/dev/null || { print -r -- '?'; return }
  (( then )) || { print -r -- '?'; return }
  now=$EPOCHSECONDS
  diff=$(( now - then ))
  (( diff < 3600 ))  && { print -r -- "$(( diff / 60 ))m";    return }
  (( diff < 86400 )) && { print -r -- "$(( diff / 3600 ))h";  return }
  print -r -- "$(( diff / 86400 ))d"
}

# orphan and dead are derived, not written: after a reboot no hook will ever fire.
_dict_state_of() {
  local entry dir tname s
  entry=$(_dict_get "$1") || return 1
  dir=$(print -r -- "$entry" | jq -r '.dir')
  [[ -d $dir ]] || { print -r -- orphan; return 0 }
  tname=$(print -r -- "$entry" | jq -r '.tmux')
  _dict_tmux has-session -t "=$tname" 2>/dev/null || { print -r -- dead; return 0 }
  s=$(_dict_status_get "$1") || s=unknown
  print -r -- "$s"
}

# The config is sourced inside a function, where a bare assignment to an
# undeclared name would make a plain array of the customer map: declaring it
# here, globally, is what lets `DICTATOR_CUSTOMERS=(…)` in the config work.
(( ${+DICTATOR_CUSTOMERS} )) || typeset -gA DICTATOR_CUSTOMERS

# Sourced on every call, so an edit takes effect without a reload. A config that
# aborts whatever sources it (${x:?}, exit) is tried in a subshell first and
# skipped; its status is otherwise ignored — a last line like `[[ -d x ]] && …`
# returns 1 and is perfectly fine.
typeset -ga _dict_cfg_map
_dict_config() {
  _dict_config_source
  # The config's own `typeset -A DICTATOR_CUSTOMERS=(…)` was local to
  # _dict_config_source and is gone; what it held came back in _dict_cfg_map.
  DICTATOR_CUSTOMERS=("${(@)_dict_cfg_map}")
  return 0
}
_dict_config_source() {
  local cfg=${XDG_CONFIG_HOME:-$HOME/.config}/dictator/config
  if [[ -r $cfg ]]; then
    if ( source $cfg; exit 0 ) >/dev/null 2>&1; then
      source $cfg
    else
      print -ru2 -- "dict: $cfg aborts when sourced, ignoring it"
    fi
  fi
  _dict_cfg_map=("${(@kv)DICTATOR_CUSTOMERS}")
}

# The roots as configured, without re-reading the config: for callers that
# already ran _dict_config and would otherwise warn about a bad one twice.
_dict_roots_now() {
  # Not ${DICTATOR_ROOTS:-a b}: zsh does no word splitting, so that default
  # would expand to a single element containing a space.
  if (( ${+DICTATOR_ROOTS} )) && (( ${#DICTATOR_ROOTS} )); then
    print -rl -- $DICTATOR_ROOTS
  else
    print -rl -- $HOME/Work $HOME/Src
  fi
}

_dict_roots() {
  _dict_config
  _dict_roots_now
}

# Who the work is for: the longest DICTATOR_CUSTOMERS prefix (relative to
# $HOME, ending at a /), else the organisation in the path — the second segment
# under a root when the first is a host (gitlab.com/org/…), the first otherwise.
# Sets REPLY and prints it; per-row callers pass the roots and discard the
# output, so a listing costs no fork per session.
_dict_customer() {   # $1 = repo path, rest = roots (default: _dict_roots)
  emulate -L zsh
  local repo=${1%/} rel=${1#$HOME/} p best='' rt; shift
  local -a roots=("$@") seg
  (( $#roots )) || roots=(${(f)"$(_dict_roots)"})
  local key name
  # Keys as written: relative to $HOME, or absolute (~ expands in the config),
  # with or without a trailing /.
  for key name in "${(@kv)DICTATOR_CUSTOMERS}"; do
    p=${${key%/}#$HOME/}
    [[ $rel == $p || $rel == $p/* ]] && (( $#p > $#best )) && { best=$p; REPLY=$name }
  done
  if [[ -n $best ]]; then
    :
  else
    for rt in $roots; do
      [[ $repo == $rt/* ]] && { repo=${repo#$rt/}; break }
    done
    seg=(${(s:/:)repo})
    if [[ $seg[1] == *.* && $#seg -ge 2 ]]; then REPLY=$seg[2]; else REPLY=${seg[1]:--}; fi
  fi
  print -r -- $REPLY
}

# `-name .git` matches both a directory (normal clone) and a file (worktree).
_dict_repos() {
  # Called from popups, from fzf's reload and from whatever shell the user
  # has: standard options, not theirs.
  emulate -L zsh
  local cache
  cache=$(_dict_state_dir)/repos.cache
  if [[ ${1:-} == --refresh ]] || [[ ! -f $cache ]] || [[ -n $(find $cache -mtime +1 2>/dev/null) ]]; then
    local -a roots
    local r
    # A plain test per root, not a (N/) glob qualifier: a shell with
    # bare_glob_qual off takes the qualifier literally, every root then "does
    # not exist", and the rescan quietly wrote an empty cache — a picker with
    # no repositories in it.
    for r in ${(f)"$(_dict_roots)"}; do
      [[ -d $r ]] && roots+=$r
    done
    if (( $#roots )); then
      # Through a temp file: an interrupted scan must not leave a truncated
      # cache behind, which is indistinguishable from "you have no repos".
      local tmp=$cache.$$
      if find $roots -maxdepth 6 -name .git -print 2>/dev/null \
           | sed 's|/\.git$||' | sort -u > $tmp; then
        mv $tmp $cache
      else
        rm -f $tmp
      fi
    else
      print -ru2 -- "dict: none of the configured roots exist: ${(j:, :)${(f)$(_dict_roots)}}"
      : > $cache
    fi
  fi
  cat $cache
}

# Creates the worktree at a path we choose, so the registry can record it.
# `claude -w` would also work but picks the path itself.
_dict_worktree_add() {
  # Never name a local `path` here: zsh ties $path to $PATH, so declaring it
  # local empties PATH inside the function and every command goes missing.
  local repo=$1 id=$2 wtpath
  git -C $repo rev-parse --git-dir >/dev/null 2>&1 || {
    print -ru2 -- "dict: not a git repository: $repo"
    return 1
  }
  wtpath=$(_dict_state_dir)/worktrees/${repo:t}/$id
  [[ -e $wtpath ]] && { print -ru2 -- "dict: worktree already exists: $wtpath"; return 1 }
  mkdir -p ${wtpath:h}
  if git -C $repo show-ref --verify --quiet refs/heads/$id; then
    git -C $repo worktree add $wtpath $id >/dev/null 2>&1 || return 1
  else
    git -C $repo worktree add -b $id $wtpath >/dev/null 2>&1 || return 1
  fi
  print -r -- $wtpath
}

# Puts a deleted worktree back at the path in the registry. It has to be that
# exact path: Claude files conversations by directory, so --resume finds nothing
# from anywhere else. Uncommitted work is not coming back, only the branch.
_dict_worktree_restore() {   # $1 = id
  local id=$1 entry repo dir branch base
  entry=$(_dict_get $id) || { print -ru2 -- "dict: unknown session: $id"; return 1 }
  [[ $(print -r -- $entry | jq -r '.worktree') == true ]] || {
    print -ru2 -- "dict: $id: not a worktree session, nothing to recreate"
    return 1
  }
  repo=$(print -r -- $entry | jq -r '.repo')
  dir=$(print -r -- $entry | jq -r '.dir')
  branch=$(print -r -- $entry | jq -r '.branch')
  [[ ! -e $dir ]] || { print -ru2 -- "dict: $id: already exists: $dir"; return 1 }
  git -C $repo rev-parse --git-dir >/dev/null || return 1

  # Deleted with plain rm, it is still registered and `add` would refuse. This
  # drops that one entry; `worktree prune` would touch everybody else's too.
  git -C $repo worktree remove --force $dir 2>/dev/null
  mkdir -p ${dir:h}
  if git -C $repo show-ref --verify --quiet refs/heads/$branch; then
    git -C $repo worktree add --quiet $dir $branch || return 1
  else
    # The branch is gone too: the pushed copy if there is one, else a new one
    # from the default branch.
    for base in origin/$branch origin/HEAD origin/main origin/master HEAD; do
      git -C $repo rev-parse --verify --quiet $base^{commit} >/dev/null && break
    done
    git -C $repo worktree add --quiet -b $branch $dir $base || return 1
    print -r -- "dict: $id: branch $branch was gone, recreated from $base"
  fi
  print -r -- "dict: $id: worktree recreated at $dir"
}

# A repository's identity is what is left after the root: ~/Work/acme/api is
# "acme/api", ~/Src/gitlab.com/contoso/cms/backend is "contoso/cms/
# backend". Strip the configured root first — it is the same on every row and
# identifies nothing — then keep up to three components that fit.
_dict_repo_label() {   # $1 = path, rest = roots (default: _dict_roots)
  local r=${1%/} cand rt
  local -a roots=("${@[2,-1]}")
  (( $#roots )) || roots=(${(f)"$(_dict_roots)"})
  [[ -n $r ]] || { print -r -- '-'; return }
  for rt in $roots; do
    [[ $r == $rt/* ]] && { r=${r#$rt/}; break }
  done
  local -a parts
  parts=(${(s:/:)r})
  (( $#parts )) || { print -r -- '/'; return }
  integer n
  for n in 3 2 1; do
    (( $#parts >= n )) || continue
    cand=${(j:/:)parts[-n,-1]}
    (( ${#cand} <= 28 )) && { print -r -- "$cand"; return }
  done
  print -r -- "${parts[-1]}"
}

# One look for every dialog, so `dict new` and `dict sw` feel like one tool.
# $1 = border label, $2 = header line, rest passed through.
_dict_fzf() {
  local label=$1 header=$2; shift 2
  fzf --ansi --layout=reverse --height=100% \
      --border=rounded --border-label=" $label " --border-label-pos=3 \
      --info=inline-right --separator='' \
      --pointer='▌' --marker='✓' --prompt='  ' \
      --header="$header" --header-first \
      --color='fg:-1,bg:-1,hl:3,fg+:15,bg+:-1,hl+:3:bold,border:6,label:6:bold,prompt:6,pointer:4,marker:2,info:8,header:8,spinner:6,gutter:-1' \
      "$@"
}

# A one-line text prompt that looks like the pickers rather than like `read`.
# fzf with an empty list: whatever is typed comes back as the query.
_dict_ask() {   # $1 = label, $2 = header, $3 = optional default
  local out
  out=$(: | _dict_fzf "$1" "$2" --print-query --query="${3:-}" \
          --height=8 --no-info --preview-window=hidden 2>/dev/null | head -1)
  print -r -- "$out"
}

# A yes/no dialog in the same style. Returns 0 for yes.
_dict_confirm() {   # $1 = label, $2 = question, $3 = default (yes|no)
  local pick
  local -a opts
  [[ ${3:-no} == yes ]] && opts=(yes no) || opts=(no yes)
  pick=$(print -rl -- $opts | _dict_fzf "$1" "$2" --height=8 --no-info --preview-window=hidden)
  [[ $pick == yes ]]
}

_dict_trunc() {   # $1 = text, $2 = width
  local s=$1
  (( ${#s} <= $2 )) && { print -r -- "$s"; return }
  print -r -- "${s[1,$2-1]}…"
}

# Every session as raw fields, one pass, shared by the picker, `dict ls` and
# `dict board` so the views cannot disagree. Emits, \x1f-separated (not tabs:
# `read` collapses empty tab fields, and the title is free text):
#   id state phase customer title label age note
# $1 = optional state filter, $2 = non-empty drops dead and orphan,
# $3 = order: 'newest' (default) — newest created on top, and nothing moves
#      when a hook fires; or 'kanban' — customer, then phase (no phase last),
#      then newest.
# $4 = only this customer's sessions; empty for all.
_dict_cards() {
  local only=${1:-} alive=${2:-} order=${3:-newest} cust=${4:-}
  local S=$'\x1f'
  local -a raw
  raw=(${(f)"$(_dict_all 2>/dev/null | jq -r '[.id, (.title // ""), (.repo // .dir // ""), (.dir // ""),
      (.tmux // ""), (.worktree | tostring), (.created // ""), (.note // ""), (.phase // ""),
      (.agent // "claude")]
      | map(tostring | gsub("[\t\n\u001f]"; " ")) | join("\u001f")')"})
  (( $#raw )) || return 1

  # One tmux query for the whole table, not one per row. _dict_state_of stays
  # for single lookups; here it would cost a jq scan and a tmux round trip per
  # session, which is what made `dict ls` feel slow in a popup.
  local -a live roots
  live=(${(f)"$(_dict_tmux list-sessions -F '#S' 2>/dev/null)"})
  _dict_config
  roots=(${(f)"$(_dict_roots_now)"})

  local sdir=$(_dict_state_dir)/state
  local line id title repo dir tname wt created note phase state sline label agent
  local -a f keep
  for line in $raw; do
    f=("${(@ps:\x1f:)line}")
    id=$f[1] title=$f[2] repo=$f[3] dir=$f[4] tname=$f[5] wt=$f[6] created=$f[7] note=$f[8] phase=$f[9] agent=$f[10]
    sline=''
    [[ -f $sdir/$id.status ]] && sline="$(<$sdir/$id.status)"
    if [[ ! -d $dir ]]; then
      state=orphan
    elif (( ! ${live[(I)$tname]} )); then
      state=dead
    else
      state=${sline%% *}
      [[ -n $state ]] || state=unknown
    fi
    [[ -n $only  && $state != $only ]] && continue
    [[ -n $alive && $state == (dead|orphan) ]] && continue
    (( ${DICT_COLUMNS[(Ie)$phase]} )) || phase='–'
    _dict_customer "$repo" $roots >/dev/null
    [[ -n $cust && $REPLY != $cust ]] && continue
    label=$(_dict_repo_label "$repo" $roots)
    [[ $wt == true ]] && label="$label ⑂"
    # claude is the default and stays unmarked; any other agent is named.
    [[ $agent == (claude|) ]] || label="$label · $agent"
    # ISO timestamps sort as text.
    keep+=("$created"$'\t'"$id$S$state$S$phase$S$REPLY$S$title$S$label$S$(_dict_age "$created")$S$note")
  done
  (( $#keep )) || return 1
  keep=(${(O)keep})
  keep=(${keep#*$'\t'})

  if [[ $order == kanban ]]; then
    # Stable on top of the newest order: its position is the last key.
    local -a k
    integer n=0
    for line in $keep; do
      f=("${(@ps:\x1f:)line}")
      k+=("${(L)f[4]}$S${${DICT_COLUMNS[(Ie)$f[3]]}/#%0/9}$S${(l:6::0:)$(( ++n ))}"$'\t'"$line")
    done
    # Byte order: locale collation ignores the \x1f, which would split a
    # customer whose name is a prefix of another's (acme, acme-ops).
    local LC_ALL=C
    keep=(${(o)k})
    keep=(${keep#*$'\t'})
  fi
  print -rl -- $keep
}

# The customer after $1 in the cycle all → each customer → all, in REPLY; empty
# is all. The rest of the arguments are cards. Shared by the board and picker.
_dict_customer_next() {
  local cust=$1 line; shift
  local -a f names
  for line in "$@"; do f=("${(@ps:\x1f:)line}"); names+=($f[4]); done
  names=('' ${(uio)names})
  REPLY=$names[$(( ${names[(Ie)$cust]} % $#names + 1 ))]
}

# One row builder for both `dict ls` and the fzf picker, so they cannot drift.
# Emits:  <id> \x1f <display>
# $1 = 'color' or 'plain'; the rest as _dict_cards.
_dict_rows() {
  local mode=${1:-plain}; shift
  local -a cards
  cards=(${(f)"$(_dict_cards "$@")"})
  (( $#cards )) || return 1

  local -A sym=( running '●' waiting '◆' done '✓' ended '·' dead '✗' orphan '!' unknown '?' )
  local -A col=( running $'\e[34m' waiting $'\e[33;1m' done $'\e[32m' ended $'\e[2m'
                 dead $'\e[31;2m' orphan $'\e[35m' unknown $'\e[2m' )
  local -A pcol=( new $'\e[36m' planning $'\e[35m' doing $'\e[34;1m' review $'\e[33m' blocked $'\e[31;1m' )
  local reset=$'\e[0m' dim=$'\e[2m' label_col=$'\e[36m'
  [[ $mode == color ]] || { col=(); pcol=(); reset=''; dim=''; label_col=''; }

  local line id state phase cust title label age note
  local -a f
  integer wid=2 wst=0 wph=1 wcu=1 wti=0 wla=0
  for line in $cards; do
    f=("${(@ps:\x1f:)line}")
    (( ${#f[1]} > wid )) && wid=${#f[1]}
    (( ${#f[2]} > wst )) && wst=${#f[2]}
    (( ${#f[3]} > wph )) && wph=${#f[3]}
    (( ${#f[4]} > wcu )) && wcu=${#f[4]}
    (( ${#f[5]} > wti )) && wti=${#f[5]}
    (( ${#f[6]} > wla )) && wla=${#f[6]}
  done
  (( wti > 38 )) && wti=38
  (( wcu > 12 )) && wcu=12

  for line in $cards; do
    f=("${(@ps:\x1f:)line}")
    id=$f[1] state=$f[2] phase=$f[3] cust=$f[4] label=$f[6] age=$f[7] note=$f[8]
    title=$(_dict_trunc "$f[5]" 38)
    cust=$(_dict_trunc "$cust" 12)
    # Title and repository first: they are what you recognise a session by.
    # The id doubles as the branch name, so it goes last and dimmed.
    print -r -- "$id"$'\x1f'"${col[$state]:-}${sym[$state]:-?} ${(r:$wst:)state}${reset}  ${pcol[$phase]:-$dim}${(r:$wph:)phase}${reset}  ${(r:$wti:)title}  ${(r:$wcu:)cust}  ${label_col}${(r:$wla:)label}${reset}  ${dim}${(l:3:)age}${reset}  ${dim}${(r:$wid:)id}${reset}${note:+  ${dim}“${note}”${reset}}"
  done
}

# Shared fzf picker over those rows. The id travels in a hidden first field, so
# the visible column layout is free to change without breaking selection.
# DICT_PICK_LINES_ONLY=1 prints the rows and skips fzf, so tests can assert.
_dict_pick() {
  # The verb names the dialog and the enter key: one picker serves sw, kill,
  # rm, up, rename and cd, and they are indistinguishable without it.
  local query='' only='' multi='' alive='' action=switch kanban=''
  while (( $# )); do
    case $1 in
      # ←/→ move the phase, ctrl-g toggles newest / kanban order. Only for the
      # switch picker: a kill or rm dialog has no business moving work.
      --kanban-keys) kanban=yes; shift ;;
      --multi)  multi=--multi; shift ;;
      --action) action=$2; shift 2 ;;
      --only)  only=$2; shift 2 ;;
      # "alive" is not a state: running, waiting, done and ended all still have
      # a tmux session behind them. Only dead and orphan do not.
      --alive) alive=yes; shift ;;
      *)       query=$1; shift ;;
    esac
  done

  # The order and the customer filter outlive each reload, which runs in a
  # fresh shell: files per picker, gone when it closes.
  local ofile=$(_dict_state_dir)/pick-order.$$ order=newest
  [[ -n $kanban && -z ${DICT_PICK_LINES_ONLY:-} ]] && { print -r -- newest > $ofile; rm -f $ofile.customer; trap "rm -f ${(q)ofile} ${(q)ofile}.customer" EXIT }

  local -a rows
  rows=(${(f)"$(_dict_rows color "$only" "$alive" $order)"}) || true
  (( $#rows )) || {
    print -ru2 -- "dict: no ${alive:+running }sessions${only:+ in state '$only'}"
    return 1
  }

  if [[ -n ${DICT_PICK_LINES_ONLY:-} ]]; then
    print -rl -- $rows
    return 0
  fi

  # fzf runs the preview in its own shell, where _dict_tmux does not exist —
  # the socket and config must be baked into the command string.
  # The trailing colon matters: capture-pane wants a PANE target, and
  # "=dict-foo" is a SESSION target that it refuses to resolve. "=dict-foo:"
  # means "the active pane of exactly that session" — the "=" keeps tmux from
  # prefix-matching dict-foo against dict-foo-2.
  local preview_cmd="tmux -L $(_dict_socket) capture-pane -pt '=dict-{1}:' 2>/dev/null || echo '(not running)'"

  local pwin=$(_dict_preview_window)

  local header="type to filter by title or repo      enter  $action      esc  cancel"
  [[ -n $multi ]] && header="type to filter      tab  mark      enter  $action      esc  cancel"

  # A query that already narrows it to one session needs no keystroke to
  # confirm: `dict sw helm` should just switch.
  local -a decisive
  [[ -n $query && -z $multi ]] && decisive=(--select-1 --exit-0)

  # fzf runs these in their own shells, which have no functions: source first.
  local -a keys
  if [[ -n $kanban ]]; then
    local src="source ${(q)DICTATOR_HOME}/dictator.plugin.zsh"
    local reload="reload(zsh -fc \"$src; _dict_pick_reload ${(q)ofile}\")"
    keys=(--bind "right:track-current+execute-silent(zsh -fc \"$src; dict-phase {1} next\")+$reload"
          --bind "left:track-current+execute-silent(zsh -fc \"$src; dict-phase {1} prev\")+$reload"
          --bind "ctrl-b:track-current+execute-silent(zsh -fc \"$src; dict-phase {1} blocked\")+$reload"
          --bind "ctrl-g:execute-silent(zsh -fc \"$src; _dict_pick_toggle ${(q)ofile}\")+$reload"
          --bind "ctrl-t:transform-border-label(zsh -fc \"$src; _dict_pick_customer ${(q)ofile} $action\")+first+$reload")
    # A phase key keeps the cursor on its session across the reload, once
    # (track-current). Global --track would also pin it while typing, so the
    # best match would not get focus. An fzf without --id-nth refuses to start.
    fzf --help 2>/dev/null | grep -q -- --id-nth && keys+=(--id-nth=1)
    header="type to filter      ←/→  phase      ctrl-b  blocked      ctrl-g  kanban order      ctrl-t  customer      enter  $action      esc  cancel"
  fi

  print -rl -- $rows \
    | _dict_fzf "$action" "$header" \
        --delimiter=$'\x1f' --with-nth=2 $multi --query="$query" $decisive $keys \
        --preview=$preview_cmd \
        --preview-window=$pwin --bind='ctrl-/:toggle-preview' \
    | cut -d $'\x1f' -f1
}

# The --preview-window spec from a size (30%, 60 columns) or `hidden`; callers
# bind ctrl-/ to toggle it either way. Checked here because fzf refuses a bad
# spec, and in a popup that is a flash and nothing.
# $1 = extra options for both layouts, e.g. "wrap,"; $2 = the variable to read.
_dict_preview_window() {
  _dict_config
  local var=${2:-DICTATOR_PREVIEW} x=${1:-}
  local psize=${(P)var:-}
  [[ -z $psize || $psize == hidden || $psize == <->(|%) ]] || {
    print -ru2 -- "dict: $var='$psize' is not a size or 'hidden', ignoring it"
    psize=''
  }
  if [[ $psize == hidden ]]; then
    print -r -- "right,50%,border-left,${x}follow,hidden"
  else
    print -r -- "right,${psize:-50%},border-left,${x}follow,<220(down,${psize:-55%},border-top,${x}follow)"
  fi
}

# $1 = order file; the customer filter, if any, is in $1.customer.
_dict_pick_reload() { _dict_rows color '' '' "$(<$1)" "$(cat $1.customer 2>/dev/null)" }
# Steps the filter to the next customer and prints the picker's new label.
_dict_pick_customer() {   # $1 = order file, $2 = action
  local -a cards
  cards=(${(f)"$(_dict_cards)"})
  _dict_customer_next "$(cat $1.customer 2>/dev/null)" $cards
  print -r -- "$REPLY" > $1.customer
  print -r -- " $2 · customer: ${REPLY:-all} "
}
_dict_pick_toggle() { [[ $(<$1) == kanban ]] && print -r -- newest > $1 || print -r -- kanban > $1 }

# The projects directory name is derived from the path *and* a hash, so it is
# cheaper to search for the transcript than to recompute the slug.
_dict_transcript() {
  local hit
  hit=$(find "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects" -name "$1.jsonl" -print -quit 2>/dev/null)
  [[ -n $hit ]] && print -r -- $hit
}
_dict_transcript_exists() { _dict_transcript $1 >/dev/null }

# The conversation as text, for the adopt picker's preview: prompts and
# replies only, no tool calls and no injected <system> turns. fzf's `follow`
# keeps the newest end in view, which is where you recognise a conversation.
_dict_transcript_view() {   # $1 = uuid
  local f
  f=$(_dict_transcript $1) || { print -r -- '(no transcript)'; return 1 }
  jq -Rr 'fromjson? | select(.type == "user" or .type == "assistant") | .type as $who
    | (.message.content | if type == "string" then .
        else ([.[]? | select(.type == "text") | .text] | join("\n")) end) as $t
    | select($t != "" and ($t | startswith("<") | not))
    | (if $who == "user" then "\u001b[1;36m▶ you\u001b[0m" else "\u001b[1;33m◀ claude\u001b[0m" end)
      + "\n" + $t + "\n"' $f
}

# Recent Claude Code conversations dictator does not hold yet, newest first,
# as picker rows:  <uuid> \x1f <age  repo  first prompt>.  $1 = how many.
_dict_recent() {
  emulate -L zsh
  setopt extended_glob
  zmodload -F zsh/stat b:zstat 2>/dev/null
  zmodload -F zsh/datetime b:strftime 2>/dev/null
  local -x TZ=UTC                  # _dict_age reads the timestamp as UTC
  local -a held files
  held=(${(f)"$(_dict_all 2>/dev/null | jq -r '.session // .claude_session // empty')"})
  # Top level only: subagent transcripts live a directory deeper.
  files=(${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects/*/*.jsonl(N.om))
  local f uuid info cwd prompt
  integer n=0 mtime
  for f in $files; do
    (( n >= ${1:-30} )) && break
    uuid=${f:t:r}
    (( ${held[(I)$uuid]} )) && continue
    # One jq per file; first() stops reading as soon as it has both.
    info=$(jq -Rrn '[first(inputs|fromjson?|.cwd? // empty|strings),
      first(inputs|fromjson?|select(.type=="user")|.message.content
        |if type=="string" then . else (.[]?|select(.type=="text")|.text) end
        |select(startswith("<")|not))] | map(gsub("[\\t\\n]";" ")) | join("\t")' $f 2>/dev/null)
    IFS=$'\t' read -r cwd prompt <<< "$info"
    [[ -n $cwd ]] || continue
    zstat -A mtime +mtime $f
    print -r -- "$uuid"$'\x1f'"${(l:3:)$(_dict_age "$(strftime '%Y-%m-%dT%H:%M:%SZ' $mtime)")}  $(_dict_trunc "$(_dict_repo_label "$cwd")" 28)  $(_dict_trunc "$prompt" 70)"
    (( n++ ))
  done
}

_dict_revive() {
  local id=$1 entry dir repo tname uuid cmd agent
  entry=$(_dict_get $id) || { print -ru2 -- "dict: unknown session: $id"; return 1 }
  dir=$(print -r -- $entry | jq -r '.dir')
  [[ -d $dir ]] || { print -ru2 -- "dict: $id: directory is gone ($dir), skipped"; return 1 }
  repo=$(print -r -- $entry | jq -r '.repo // ""')
  [[ -n $repo ]] || repo=$dir

  tname=$(print -r -- $entry | jq -r '.tmux')
  if _dict_tmux has-session -t "=$tname" 2>/dev/null; then
    print -r -- "dict: $id is already running"
    return 0
  fi

  agent=$(print -r -- $entry | jq -r '.agent // ""')
  uuid=$(_dict_session_of $id)
  cmd=$(_dict_agent "$agent" cmd resume "$uuid") || {
    print -ru2 -- "dict: $id: no conversation '$uuid' to resume, starting a fresh one"
    cmd=$(_dict_agent "$agent" cmd new '')
  }

  if [[ -n ${DICT_REVIVE_DRY_RUN:-} ]]; then
    print -r -- "$cmd"
    return 0
  fi

  _dict_tmux new-session -d -s $tname -c $dir -e DICTATOR_ID=$id -e DICTATOR_REPO=$repo \
    "$(_dict_launch_cmd "$cmd")" || return 1
  _dict_status_set $id running
  print -r -- "dict: revived $id"
}

# Agents live in agents/<name>.zsh, each defining _dict_agent_<name>_bin,
# _session and _cmd. Everything else reaches them through _dict_agent, so an
# unknown or missing agent (an old record, a removed file) is claude.
_dict_agent() {   # agent, bin|session|cmd, args…
  local a=${1:-claude}; shift
  (( ${+functions[_dict_agent_${a}_$1]} )) || a=claude
  _dict_agent_${a}_$1 "${@:2}"
}
# The binary a session runs. DICTATOR_PROGRAM overrides it so tests can launch
# something cheap.
_dict_agent_exe() { print -r -- "${DICTATOR_PROGRAM:-$(_dict_agent_${1}_bin)}" }

# Installed agents, claude first, then by name: a loaded file and its binary
# on PATH. claude is always listed: it is the default, and it may be an alias
# that only the launch shell (zsh -ic) resolves, so PATH cannot judge it.
_dict_agents() {
  local f a
  local -a all
  for f in $DICTATOR_HOME/agents/*.zsh(N); do all+=(${f:t:r}); done
  print -r -- claude
  for a in ${(o)all:#claude}; do
    (( ${+functions[_dict_agent_${a}_bin]} )) && (( ${+commands[$(_dict_agent_${a}_bin)]} )) && print -r -- $a
  done
  return 0
}

# Which agent a new session runs. One installed: no question. claude is on
# top, so enter alone keeps today's behaviour.
_dict_pick_agent() {
  local -a all
  all=(${(f)"$(_dict_agents)"})
  (( $#all )) || { print -ru2 -- 'dict: no agent installed (claude, agy)'; return 1 }
  (( $#all == 1 )) && { print -r -- $all; return 0 }
  print -rl -- $all | _dict_fzf 'agent' 'enter  select      esc  cancel' \
    --height=8 --no-info --preview-window=hidden
}

# The agent's conversation id: the registry, then the pre-agents field, then
# what an agent's hook wrote (agy learns its id only once it has started).
_dict_session_of() {   # $1 = id
  local s
  s=$(_dict_get $1 | jq -r '.session // .claude_session // ""')
  [[ -z $s && -f $(_dict_state_dir)/state/$1.session ]] && s=$(<$(_dict_state_dir)/state/$1.session)
  print -r -- $s
}

# Build the command tmux runs as the session's first process.
#
# Deterministic launch, not `send-keys`: send-keys types into a shell that may
# still be starting (p10k instant prompt, direnv), and races it. Here the shell
# IS the launch, so the program always starts.
#
# `zsh -ic` gives a full interactive environment (~/.zshrc, PATH, tooling).
# direnv is exported explicitly because its hook fires on precmd, which never
# runs when zsh is handed a command up front.
#
# On a clean exit the shell ends with it, so quitting Claude closes the tmux
# session — no empty shells piling up. On a non-zero exit it drops to a shell
# instead, because a session that vanishes takes the error message with it.
_dict_launch_cmd() {   # $1 = program plus arguments, already quoted
  _dict_config
  local cmd=$1
  if [[ -n ${DICTATOR_WRAPPER:-} ]]; then
    local wrap=${DICTATOR_WRAPPER//\'/\'\\\'\'}
    cmd="$wrap $cmd"
  fi
  print -r -- "zsh -ic 'command -v direnv >/dev/null 2>&1 && eval \"\$(direnv export zsh)\" 2>/dev/null; $cmd; rc=\$?; (( rc )) && { print -u2 \"dict: exited with \$rc\"; exec zsh }'"
}

# Last activity, not creation: for deciding what is stale, "when did I last
# touch this" is the useful clock. The status file is rewritten by every hook,
# so its mtime is exactly that. Falls back to the created timestamp.
_dict_last_activity() {   # $1 = id, $2 = created (ISO8601) -> epoch seconds
  local f
  f=$(_dict_status_file $1)
  if [[ -f $f ]]; then
    stat -f %m $f 2>/dev/null && return
  fi
  date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "${2:-}" +%s 2>/dev/null || print -r -- 0
}

# Does this worktree still hold work that only exists here?
# Returns 0 (yes, keep it) when there are uncommitted changes, or commits that
# are not reachable from the repository's main line, or when we cannot tell.
# Undeterminable counts as "yes" on purpose: deleting is irreversible.
_dict_worktree_has_work() {   # $1 = worktree dir
  local dir=$1 base
  [[ -d $dir ]] || return 1
  git -C $dir rev-parse --git-dir >/dev/null 2>&1 || return 0

  [[ -n $(git -C $dir status --porcelain 2>/dev/null) ]] && return 0

  for base in origin/HEAD origin/main origin/master main master; do
    if git -C $dir rev-parse --verify --quiet $base >/dev/null 2>&1; then
      [[ -n $(git -C $dir log --oneline $base..HEAD 2>/dev/null) ]] && return 0
      return 1
    fi
  done
  return 0
}

# Everything `dict rm` and `dict prune` need to forget one session safely.
_dict_forget() {   # $1 = id
  local id=$1 entry tname dir repo
  entry=$(_dict_get $id) || { print -ru2 -- "dict: unknown session: $id"; return 1 }
  tname=$(print -r -- $entry | jq -r '.tmux')
  dir=$(print -r -- $entry | jq -r '.dir')
  repo=$(print -r -- $entry | jq -r '.repo')

  # The tmux session dies last. `dict rm` usually runs in a popup owned by a
  # client sitting in that very session, and killing it can take the popup
  # down mid-run — that is how a session used to end up killed but still
  # listed, needing a second `dict rm` to finish the job. Everything that
  # must survive happens first; the kill is the only step nothing follows.
  if [[ $(print -r -- $entry | jq -r '.worktree') == true && -d $dir ]]; then
    if _dict_worktree_has_work $dir; then
      print -r -- "dict: $id: worktree kept, it still has work — $dir"
    elif git -C $repo worktree remove --force $dir 2>/dev/null; then
      print -r -- "dict: $id: worktree removed"
    else
      print -ru2 -- "dict: $id: could not remove the worktree, left at $dir"
    fi
  fi

  _dict_remove $id
  rm -f "$(_dict_status_file $id)" "$(_dict_state_dir)/state/$id.session"
  _dict_tmux kill-session -t "=$tname" 2>/dev/null
  print -r -- "dict: forgot $id"
}

# Which sessions are safe to propose forgetting: not alive, and untouched for
# longer than $1 days. Running and waiting sessions are never candidates, no
# matter how old — age is not abandonment while something is still working.
_dict_stale() {   # $1 = days
  integer days=${1:-7}
  integer cutoff=$(( $(date -u +%s) - days * 86400 ))
  local line id created state
  while IFS=$'\t' read -r id created; do
    state=$(_dict_state_of $id) || continue
    [[ $state == (dead|ended|orphan|done) ]] || continue
    (( $(_dict_last_activity $id "$created") < cutoff )) && print -r -- $id
  done < <(_dict_all 2>/dev/null | jq -r '[.id, (.created // "")] | @tsv')
}
