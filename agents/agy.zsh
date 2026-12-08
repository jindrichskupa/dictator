# Antigravity CLI. It has no way to choose the conversation id at start, so the
# SessionStart hook (hooks/dict-agy.sh) writes it to state/<id>.session.
_dict_agent_agy_bin() { print -r -- agy }
_dict_agent_agy_session() { : }
_dict_agent_agy_cmd() {   # new|resume ID
  local exe=$(_dict_agent_exe agy)
  case $1 in
    new)    print -r -- $exe ;;
    resume) [[ -n ${2:-} ]] || return 1
            print -r -- "$exe --conversation $2" ;;
  esac
}
