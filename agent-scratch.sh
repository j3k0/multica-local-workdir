# agent-scratch.sh — FOV-3148: one throwaway scratch dir per agent session.
# Sourced by the pi/claude/opencode wrappers just before they exec the agent; not executable.
#
# Sets AGENT_SCRATCH=$HOME/tmp/<prefix><id> (0700) and holds a SHARED flock on
# $HOME/tmp/.locks/<prefix><id>.lock on fd 9. exec keeps fd 9, so the lock lives as long as the
# agent (and any child that inherited it). agent-scratch-sweep (agent-harness kit) deletes a dir
# only after 7 days without writes AND only if it can take that lock exclusively.
# Works the same for a run as jeko (~jeko/tmp) and as an agent's own Unix user (its own $HOME/tmp).
#
# Fail-open: any problem means no AGENT_SCRATCH and one line in logs/agent-scratch.log; the run goes on.
# Call as:  _agent_scratch <pi-|task-> <id> || true     (the wrappers run under set -e)

_agent_scratch_log() {
  printf '%s agent-scratch: %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$1" \
    >> "${_log_dir:-${LOG_DIR:-$SCRIPT_DIR/logs}}/agent-scratch.log" 2>/dev/null || true
}

_agent_scratch_mine() {  # $1 path: absent, or a real dir (not a symlink) owned by the caller
  [ ! -L "$1" ] && { [ ! -e "$1" ] || { [ -d "$1" ] && [ -O "$1" ]; }; }
}

_agent_scratch() {
  local prefix="$1" id="$2" base d lock p i locked=false
  unset AGENT_SCRATCH
  case "$prefix" in pi-|task-) ;; *) _agent_scratch_log "off: bad prefix"; return 1 ;; esac
  case "$id" in ''|*[!A-Za-z0-9-]*) _agent_scratch_log "off: id missing or not [A-Za-z0-9-]"; return 1 ;; esac
  [ "${#id}" -le 100 ] || { _agent_scratch_log "off: id too long"; return 1; }
  [ -n "${HOME:-}" ] || { _agent_scratch_log "off: no HOME"; return 1; }
  base="$HOME/tmp"; d="$base/$prefix$id"; lock="$base/.locks/$prefix$id.lock"
  for p in "$base" "$base/.locks"; do
    _agent_scratch_mine "$p" || { _agent_scratch_log "off: $p is a symlink or not my dir"; return 1; }
    mkdir -p -m 700 "$p" 2>/dev/null || { _agent_scratch_log "off: cannot create $p"; return 1; }
  done
  [ ! -L "$lock" ] || { _agent_scratch_log "off: lock file is a symlink"; return 1; }
  for i in 1 2 3; do
    exec 9>>"$lock" 2>/dev/null || { _agent_scratch_log "off: cannot open lock"; return 1; }
    if ! flock -s -w 30 9; then exec 9>&-; _agent_scratch_log "off: lock busy (sweep?) $prefix$id"; return 1; fi
    # The sweep removes a lock file only while holding it exclusively. If that happened while we
    # waited, we now hold an orphan inode: reopen the path and lock again.
    if [ "$(stat -L -c %d:%i /dev/fd/9 2>/dev/null)" = "$(stat -c %d:%i "$lock" 2>/dev/null)" ]; then
      locked=true; break
    fi
    exec 9>&-
  done
  $locked || { _agent_scratch_log "off: lock file kept changing"; return 1; }
  if ! _agent_scratch_mine "$d" || ! mkdir -p -m 700 "$d" 2>/dev/null || ! touch "$d/.last-run" 2>/dev/null; then
    exec 9>&-; _agent_scratch_log "off: $d is a symlink, not my dir, or not writable"; return 1
  fi
  export AGENT_SCRATCH="$d"
}
