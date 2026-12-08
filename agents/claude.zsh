# Claude Code. The id is chosen up front, so dictator knows it from the start.
_dict_agent_claude_bin() { print -r -- claude }
_dict_agent_claude_session() { uuidgen | tr 'A-Z' 'a-z' }
_dict_agent_claude_cmd() {   # new|resume ID
  local exe=$(_dict_agent_exe claude)
  case $1 in
    new)    print -r -- "$exe${2:+ --session-id $2}" ;;
    # No transcript, nothing to resume: --resume would fail inside tmux.
    resume) [[ -n ${2:-} ]] && _dict_transcript_exists $2 || return 1
            print -r -- "$exe --resume $2" ;;
  esac
}
