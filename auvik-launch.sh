#!/bin/zsh
#
# auvik-launch.sh <tunnel-file>
# auvik-launch.sh --check-bin [<path>]
#
# Launch AuvikTunnel against one .tunnel file, then (optionally) open the default
# browser once the local port is listening. Shared by the watcher and by
# `tunnelctl start` so launch behavior is identical everywhere.
#
# --check-bin verifies that the resolved (or given) AuvikTunnel binary can
# actually run on this Mac, and is used by install.sh and `tunnelctl bin` so the
# same check lives in exactly one place.
#
# Honors: AUVIK_BIN, AUVIK_LAUNCH_MODE, AUVIK_OPEN_BROWSER, AUVIK_PERSIST,
#         AUVIK_STATE_DIR. When AUVIK_BIN is unset it reads the path saved by
#         install.sh / `tunnelctl bin` from $AUVIK_STATE_DIR/auvik-bin.

emulate -L zsh
set -u

STATE_DIR="${AUVIK_STATE_DIR:-$HOME/.auvik-tunnel-wrapper}"
BIN_CONF="$STATE_DIR/auvik-bin"

# Resolve the AuvikTunnel binary. Precedence: AUVIK_BIN env, then the path saved
# by install.sh / `tunnelctl bin` ($BIN_CONF), then common install locations.
# The saved-path file is how the launchd watcher — which never sees a
# shell-exported AUVIK_BIN — learns where the user's binary lives.
if [[ -z "${AUVIK_BIN:-}" && -s "$BIN_CONF" ]]; then
  AUVIK_BIN="$(<"$BIN_CONF")"
fi
if [[ -z "${AUVIK_BIN:-}" ]]; then
  for _c in "$HOME/auvik/Auvik Tunnel/AuvikTunnel" "$HOME/Downloads/AuvikTunnel"; do
    [[ -x "$_c" ]] && { AUVIK_BIN="$_c"; break; }
  done
fi
AUVIK_BIN="${AUVIK_BIN:-$HOME/auvik/Auvik Tunnel/AuvikTunnel}"
LAUNCH_MODE="${AUVIK_LAUNCH_MODE:-headless}"
OPEN_BROWSER="${AUVIK_OPEN_BROWSER:-1}"
PERSIST="${AUVIK_PERSIST:-0}"
LOG="$STATE_DIR/watch.log"

mkdir -p "$STATE_DIR"
log() { print -r -- "$(date '+%Y-%m-%d %H:%M:%S')  $*" >>"$LOG"; }

# Copy the last few lines of a tunnel's own log into watch.log, indented. This is
# what turns a silent failure into a diagnosable one: AuvikTunnel's exec errors
# and auth complaints land there, not in watch.log.
log_tail() {
  local tl="$1" line
  [[ -s "$tl" ]] || return 0
  /usr/bin/tail -n 3 -- "$tl" 2>/dev/null | while IFS= read -r line; do
    [[ -n "$line" ]] && log "  | $line"
  done
}

# Is Rosetta 2 (the macOS Intel translator) installed? The RosettaLinux
# subdirectory does not count — that is the Linux-VM translator, which Docker and
# friends install, and it cannot run a macOS x86_64 binary.
rosetta_present() {
  [[ -x /Library/Apple/usr/libexec/oah/libRosettaRuntime ]] && return 0
  /usr/bin/pgrep -x oahd >/dev/null 2>&1
}

# Does any slice in $2 run natively on host arch $1? Matching is by prefix, since
# arm64e / arm64e.x1 run on an arm64 host and x86_64h runs on an x86_64 one.
arch_runs_natively() {
  local host="$1" a
  for a in ${=2}; do
    case "$host:$a" in
      arm64:arm64*)   return 0 ;;
      x86_64:x86_64*) return 0 ;;
    esac
  done
  return 1
}

# `-x` only proves the execute bit is set; it says nothing about whether this Mac
# can run the binary. An Intel-only AuvikTunnel on Apple silicon without Rosetta
# 2 dies at exec with "Bad CPU type in executable" — which otherwise surfaces only
# as a browser tab that never loads.
#
# Returns 0 and prints the reason when the binary cannot run here; returns 1 when
# it looks fine. Fails open (1) if lipo can't inspect the file, so a machine
# without the Xcode tools still launches tunnels.
bin_arch_problem() {
  local bin="$1" host archs
  host=$(/usr/bin/uname -m)
  archs=$(/usr/bin/lipo -archs "$bin" 2>/dev/null) || return 1
  [[ -n "$archs" ]] || return 1
  arch_runs_natively "$host" "$archs" && return 1
  if [[ "$host" == "arm64" && "$archs" == *x86_64* ]]; then
    rosetta_present && return 1
    print -r -- "$bin is Intel-only ($archs) and Rosetta 2 is not installed, so it cannot run on this $host Mac."
    print -r -- "Install Rosetta:  softwareupdate --install-rosetta --agree-to-license"
    return 0
  fi
  print -r -- "$bin is built for '$archs' and cannot run on this $host Mac."
  return 0
}

# --check-bin: report whether the binary is usable, for install.sh / tunnelctl.
if [[ "${1:-}" == "--check-bin" ]]; then
  _bin="${2:-$AUVIK_BIN}"
  [[ -e "$_bin" ]] || { print -u2 -- "No such file: $_bin"; exit 1; }
  [[ -x "$_bin" ]] || { print -u2 -- "Not executable: $_bin"; exit 1; }
  if _why=$(bin_arch_problem "$_bin"); then
    print -u2 -- "$_why"
    exit 1
  fi
  print -r -- "OK: $_bin can run on this Mac ($(/usr/bin/uname -m))."
  exit 0
fi

file="${1:-}"
[[ -n "$file" && -f "$file" ]] || { print -u2 -- "usage: auvik-launch.sh <tunnel-file> | --check-bin [<path>]"; exit 2; }

[[ -x "$AUVIK_BIN" ]] || { log "ERROR: AuvikTunnel not executable at $AUVIK_BIN"; exit 1; }

# Catch an unrunnable binary here rather than after a 15s wait for a port that
# was never going to open.
if why=$(bin_arch_problem "$AUVIK_BIN"); then
  typeset -a wlines; wlines=("${(f)why}")
  log "ERROR: cannot launch ${file:t} — ${wlines[1]}"
  for w in "${wlines[@]:1}"; do log "  | $w"; done
  exit 1
fi

# Browser URL for a local/remote port pair; empty for non-web ports.
web_url() {
  local lport="$1" rport="$2"
  case "$rport" in
    80)                            print -r -- "http://127.0.0.1:$lport" ;;
    22|23|3389|3306|5432|5900|161) print -r -- "" ;;
    *)                             print -r -- "https://127.0.0.1:$lport" ;;
  esac
}

# Backgrounded after launch: confirm the tunnel actually came up, then open the
# browser. Nothing here may report success it hasn't observed — a launch that
# dies at exec, or a port that never listens, gets logged as an error and no
# browser window.
monitor_launch() {
  local f="$1" pid="$2" tlog="$3" line lport rport url i ready

  # Did the process survive exec at all? A bad binary dies instantly.
  if [[ -n "$pid" ]]; then
    sleep 1
    if ! kill -0 "$pid" 2>/dev/null \
       || [[ "$(/bin/ps -p "$pid" -o state= 2>/dev/null)" == Z* ]]; then
      log "ERROR: AuvikTunnel exited immediately for ${f:t} — tunnel is NOT up"
      log_tail "$tlog"
      return 1
    fi
  fi

  grep -E 'tunnel-config' -- "$f" 2>/dev/null | while IFS= read -r line; do
    lport=$(print -r -- "$line" | sed -E 's/.*= *(tcp|udp):([0-9]+):.*/\2/')
    rport=$(print -r -- "$line" | sed -E 's/.*= *(tcp|udp):[0-9]+:[^:]+:([0-9]+):.*/\2/')
    url=$(web_url "$lport" "$rport")

    ready=0
    for i in {1..30}; do
      if /usr/sbin/lsof -nP -iTCP:"$lport" -sTCP:LISTEN >/dev/null 2>&1; then
        ready=1; break
      fi
      sleep 0.5
    done

    if (( ! ready )); then
      log "ERROR: ${f:t} local port $lport never started listening (waited 15s) — tunnel is NOT up"
      log_tail "$tlog"
      continue
    fi

    if [[ -z "$url" ]]; then
      log "tunnel up (non-web): connect to 127.0.0.1:$lport (remote :$rport)"
      continue
    fi
    if (( OPEN_BROWSER )); then
      log "opening $url"
      /usr/bin/open "$url"
    else
      log "tunnel up: $url (browser-open disabled)"
    fi
  done
}

ports=$(grep -E 'tunnel-config' -- "$file" 2>/dev/null \
  | sed -E 's/.*= *(tcp|udp):([0-9]+):.*/\2/' | paste -sd, -)

typeset -a args; (( PERSIST )) && args+=(-r); args+=("$file")

tpid=""
if [[ "$LAUNCH_MODE" == "headless" ]]; then
  tlog="$STATE_DIR/tunnel-${file:t}.log"
  nohup "$AUVIK_BIN" "${args[@]}" >"$tlog" 2>&1 &
  tpid=$!
  disown
  log "LAUNCH (headless): ${file:t}  expected local port(s)=${ports:-?}  log=$tlog"
else
  tlog=""   # terminal mode writes to the Terminal window, not to a log file
  rflag=""; (( PERSIST )) && rflag="-r "
  cmd="'$AUVIK_BIN' ${rflag}'$file'"
  /usr/bin/osascript \
    -e "tell application \"Terminal\" to do script \"$cmd\"" \
    -e "tell application \"Terminal\" to activate" \
    >/dev/null 2>&1
  log "LAUNCH (terminal): ${file:t}  expected local port(s)=${ports:-?}"
fi

# Always monitor, even with the browser-open disabled — a launch that silently
# failed is worth a log line either way.
monitor_launch "$file" "$tpid" "$tlog" &!
