#!/usr/bin/env bash
# OpenCode Infinite — Linux launcher (rewritten, 2026).
#
# Keeps an OpenCode chat alive when a provider free-tier limit stops it: rotate the egress
# (WARP / Tor / free proxy / direct), confirm the new exit IP, then resume the same chat.
#
# One file. No installation required:  bash opencode-infinite.sh
# Optional commands in ~/.local/bin:    bash opencode-infinite.sh --install
#
# Tested on Linux: bash 5.x, curl, node, opencode. Optional: warp-cli, tor, privoxy, jq.

VERSION="linux-1.2.3"
REPO="https://gitlab.com/jekooo/opencode-infinite"

STATE_DIR="${OCI_STATE:-${XDG_CONFIG_HOME:-$HOME/.config}/opencode-infinite}"
CONF="$STATE_DIR/config.env"
LOG="$STATE_DIR/launcher.log"
PID_DIR="$STATE_DIR/pids"
OC_PID_FILE="$STATE_DIR/opencode.pid"
LIMIT_FLAG="$STATE_DIR/limit.flag"
NOTIFY_ID_FILE="$STATE_DIR/limit-notify.id"
LAST_FOLDER="$STATE_DIR/last_folder"
DATA_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/opencode"
OC_LOG="$DATA_DIR/log/opencode.log"
BIN_DIR="$HOME/.local/bin"
SELF="$(readlink -f "$0" 2>/dev/null || printf '%s' "$0")"
ARGS=("$@")

ESC=$'\e'
mkdir -p "$STATE_DIR" "$PID_DIR" 2>/dev/null || true
chmod 700 "$STATE_DIR" 2>/dev/null || true

# ---------------------------------------------------------------- defaults
OC_EGRESS_DEFAULT=ASK      # ASK | WARP | TOR | PROXY | NONE
OC_TARGET=CLI              # CLI | DESKTOP  (which OpenCode front-end to launch)
DESKTOP_BIN=""             # explicit path/command for opencode-desktop; empty = auto-detect
CLI_BIN=""                 # explicit path/command for opencode CLI; empty = auto-detect
DESKTOP_LOG=""             # desktop log to watch; empty = the normal opencode.log
WHOLE_PC_SCAN=1            # last-resort whole-PC scan when fast detection fails (result is cached)
SCAN_TIMEOUT=90            # seconds bounding that scan; a timeout still uses whatever was found
UPDATE_REPO_URL=""         # GitHub repo (or direct .tar.gz) for GUI app updates into ~/.opencode-inf
UPDATE_BRANCH=main         # branch tracked when UPDATE_REPO_URL is a GitHub repo
UPDATE_CHECK=1             # check the remote VERSION on every GUI launch
UPDATE_TIMEOUT=15          # seconds before an update attempt gives up and launches the installed copy
CLI_FLAGS=""               # extra arguments always passed to the CLI (word-split, no quoting)
DESKTOP_FLAGS=""           # extra arguments always passed to the desktop app (word-split, no quoting)
DEFAULT_FOLDER=""          # folder auto/GUI sessions start in; empty = last folder, then $HOME
GUI_PORT=0                 # GUI API port; 0 = random free port (applies next GUI start)
TRACE_URL="https://www.cloudflare.com/cdn-cgi/trace"  # URL whose response provides exit ip/loc
GATEWAY_URL="https://opencode.ai/"                    # URL probed to confirm a route reaches the gateway
TRACE_TIMEOUT=5            # seconds for trace/gateway probes
WATCH_INTERVAL=2           # seconds between watcher log polls
RESUME_DELAY=0             # seconds to wait after rotating before resuming/reopening
RESUME_MAX_TRIES=3         # consecutive still-limited desktop resumes before reopening anyway; 0 = unlimited
KEEP_RETRYING=1            # keep rotating/resuming after a limit until it clears, instead of reopening idle
RETRY_JITTER=10            # random extra seconds (0..this) between still-limited resume retries
MAX_ROTATIONS=0            # stop after this many limit rotations in one session; 0 = unlimited
NOTIFY_ON_LIMIT=0          # also send a desktop notification when a limit triggers a rotation
LOG_MAX_KB=0               # trim launcher.log to the last 1000 lines past this size (KB); 0 = unlimited
CLEAR_LOG_ON_CLOSE=1       # delete launcher.log when a session closes (fresh log next launch)
PROXY_PORT=40000
WARP_WAIT=20
WARP_CALL_TIMEOUT=15
TOR_SOCKS_PORT=9050
TOR_HTTP_PORT=8118
TOR_BOOTSTRAP_WAIT=120
PROXY_LIST_URL="https://api.proxyscrape.com/v4/free-proxy-list/get?request=display_proxies&protocol=http&proxy_format=protocolipport&format=text"
PROXY_TRY_MAX=25
PROXY_PROBE_TIMEOUT=8
PROXY_PARALLEL=8
PROXY_CACHE_TTL=600
STATIC_PROXY=""
WARP_FAST=1
TRACE_TIMEOUT=5
ROTATE_TRIES_MAX=4
ROTATE_COOLDOWN=10
TARGET_COUNTRY=""
TARGET_PREFIX=""
TARGET_TRIES=1
TARGET_MINUTES=15
TARGET_INTERVAL=15
WATCH=1
RESUME_MSG=continue
RESUME_AUTO=1
RESUME_TIMEOUT=90
ON_CLOSE=ask
LOG_ENABLED=1

KEY=() ; VAL=() ; GRP=() ; TYPE=() ; HELP=() ; OPT=()
add_set(){ KEY+=("$1"); GRP+=("$2"); TYPE+=("$3"); VAL+=("$4"); HELP+=("$5"); OPT+=("${6:-}"); }
add_set OC_TARGET App enum CLI "OpenCode front-end: CLI (terminal) or DESKTOP (GUI app)." "CLI,DESKTOP"
add_set DESKTOP_BIN App text "" "Explicit path to opencode-desktop (or AppImage). Empty = auto-detect." ""
add_set CLI_BIN App text "" "Explicit path to the opencode CLI. Empty = auto-detect." ""
add_set DESKTOP_LOG App text "" "Desktop log to watch. Empty = the normal opencode.log." ""
add_set WHOLE_PC_SCAN App bool 1 "Scan the whole PC for the CLI/desktop when fast detection (PATH, known dirs, .desktop files) fails. Cached after the first hit; --rescan forces a fresh scan." ""
add_set SCAN_TIMEOUT App num 90 "Seconds the whole-PC scan may run before giving up (partial results are still used)." "5:600"
add_set UPDATE_REPO_URL App text "" "GitHub repo (or direct .tar.gz URL) opencode-gui.sh downloads app updates from into ~/.opencode-inf. Empty = no remote updates/bootstrap." ""
add_set UPDATE_BRANCH App text main "Branch of UPDATE_REPO_URL to track for updates." ""
add_set UPDATE_CHECK App bool 1 "Check for app updates on every GUI launch (VERSION check; re-downloads only when it changed)." ""
add_set UPDATE_TIMEOUT App num 15 "Seconds before an update check/download attempt gives up and launches the installed copy." "1:300"
add_set CLI_FLAGS App text "" "Extra arguments always passed to the opencode CLI on launch (plain words, no quoting)." ""
add_set DESKTOP_FLAGS App text "" "Extra arguments always passed to the desktop app on launch (plain words, no quoting)." ""
add_set DEFAULT_FOLDER App text "" "Folder sessions start in. Empty = last used folder, then home." ""
add_set GUI_PORT App num 0 "Local API port for the GUI. 0 = random free port. Applies on next GUI start." "0:65535"
add_set OC_EGRESS_DEFAULT Connection enum ASK "Route used for OpenCode. ASK = pick at each start." "ASK,WARP,TOR,PROXY,NONE"
add_set PROXY_PORT Connection num 40000 "Local port of the WARP proxy." "1:65535"
add_set WARP_WAIT Connection num 20 "Seconds to wait for a new route to answer." "1:120"
add_set WARP_CALL_TIMEOUT Connection num 15 "Seconds one warp-cli call may take." "5:300"
add_set WARP_FAST Connection bool 1 "Quick reconnect before a slow re-registration." ""
add_set TRACE_URL Connection text "https://www.cloudflare.com/cdn-cgi/trace" "URL probed for the exit IP/country (must answer with ip=/loc= lines)." ""
add_set GATEWAY_URL Connection text "https://opencode.ai/" "URL probed to confirm a rotated route can reach the gateway." ""
add_set TRACE_TIMEOUT Connection num 5 "Seconds allowed for each trace/gateway probe." "1:60"
add_set TOR_SOCKS_PORT Tor num 9050 "Tor SOCKS port." "1:65535"
add_set TOR_HTTP_PORT Tor num 8118 "Local HTTP bridge port in front of Tor." "1:65535"
add_set TOR_BOOTSTRAP_WAIT Tor num 120 "Seconds to wait for Tor to bootstrap." "30:900"
add_set PROXY_LIST_URL Proxies text "$PROXY_LIST_URL" "URL or file with ip:port proxies." ""
add_set PROXY_TRY_MAX Proxies num 25 "Proxies tested per pick." "1:500"
add_set PROXY_PROBE_TIMEOUT Proxies num 8 "Seconds one proxy test may take." "1:120"
add_set PROXY_PARALLEL Proxies num 8 "Proxies probed at once (speed)." "1:64"
add_set PROXY_CACHE_TTL Proxies num 600 "Seconds a cached good proxy stays warm." "0:86400"
add_set STATIC_PROXY Proxies text "" "Fixed/rotating proxy URL (e.g. http://user:pass@host:port). Empty = off." ""
add_set ROTATE_TRIES_MAX Rotation num 4 "Rotation attempts per round." "1:20"
add_set ROTATE_COOLDOWN Rotation num 10 "Seconds between rotation attempts." "0:300"
add_set TARGET_COUNTRY Rotation text "" "Keep rotating until the exit is in this country. Comma-separated list allowed (e.g. DE,NL)." ""
add_set TARGET_PREFIX Rotation text "" "Keep rotating until the exit IP starts with this (e.g. 104.28)." ""
add_set TARGET_TRIES Rotation num 1 "New IPs requested in one hunt." "1:100"
add_set TARGET_MINUTES Rotation num 15 "Minutes one hunt may take." "1:240"
add_set TARGET_INTERVAL Rotation num 15 "Seconds between hunt attempts." "0:300"
add_set WATCH Watcher bool 1 "Watch the OpenCode log and rotate on a limit." ""
add_set RESUME_MSG Watcher text continue "Message sent to resume the chat." ""
add_set RESUME_AUTO Watcher bool 1 "Resume with --auto (auto-approve tools)." ""
add_set RESUME_TIMEOUT Watcher num 90 "Seconds before a silent resume counts as a dead route." "10:900"
add_set WATCH_INTERVAL Watcher num 2 "Seconds between watcher log polls." "1:60"
add_set RESUME_DELAY Watcher num 0 "Seconds to wait after rotating, before resuming/reopening." "0:300"
add_set RESUME_MAX_TRIES Watcher num 3 "Consecutive still-limited desktop resumes to try before reopening anyway. 0 = unlimited. Ignored while KEEP_RETRYING is on." "0:20"
add_set KEEP_RETRYING Watcher bool 1 "Keep rotating and resuming after a limit until it clears, instead of reopening idle after RESUME_MAX_TRIES failed resumes. Still bounded by MAX_ROTATIONS." ""
add_set RETRY_JITTER Watcher num 10 "Random extra seconds (0 up to this) added between still-limited resume retries." "0:300"
add_set MAX_ROTATIONS Watcher num 0 "Stop the session after this many limit rotations. 0 = unlimited. The GUI launch field / OCI_MAX_ROTATIONS env overrides it per run." "0:100"
add_set NOTIFY_ON_LIMIT Watcher bool 0 "Send a desktop notification when a limit triggers a rotation." ""
add_set ON_CLOSE Watcher enum ask "After OpenCode closes: ask, quit, or auto-rotate into a new session (resume)." "ask,quit,resume"
add_set LOG_ENABLED Logs bool 1 "Write launcher.log." ""
add_set LOG_MAX_KB Logs num 0 "Trim launcher.log to its last 1000 lines once it passes this size (KB). 0 = unlimited." "0:102400"
add_set CLEAR_LOG_ON_CLOSE Logs bool 1 "Delete launcher.log when a session closes, so the next launch starts with a fresh log." ""

# ---------------------------------------------------------------- config
cfg_get(){ grep -q "^$1=" "$CONF" 2>/dev/null && sed -n "s/^$1=//p" "$CONF" | tail -n1 || printf '%s' "$2"; }
cfg_set(){
  local k=$1 v=$2
  mkdir -p "$STATE_DIR"
  { grep -v "^$k=" "$CONF" 2>/dev/null; printf '%s=%s\n' "$k" "$v"; } > "$CONF.tmp" && mv "$CONF.tmp" "$CONF"
}
load_cfg(){
  local i k v
  for i in "${!KEY[@]}"; do
    k=${KEY[i]}; v=$(cfg_get "$k" "${VAL[i]}")
    case ${TYPE[i]} in
      bool|num)
      if [[ $v =~ ^[0-9]+$ ]]; then
        while [ ${#v} -gt 1 ] && [ "${v#0}" != "$v" ]; do v=${v#0}; done   # canonicalize: 08 -> 8, 00 -> 0
        [ ${#v} -le 9 ] || v=${VAL[i]}                                    # absurd digit counts fall back to default
      else v=${VAL[i]}; fi
      ;;
    esac
    printf -v "$k" '%s' "$v"
  done
  [[ $OC_EGRESS_DEFAULT =~ ^(ASK|WARP|TOR|PROXY|NONE)$ ]] || OC_EGRESS_DEFAULT=ASK
  [[ $OC_TARGET =~ ^(CLI|DESKTOP)$ ]] || OC_TARGET=CLI
  [[ $ON_CLOSE =~ ^(ask|quit|resume)$ ]] || ON_CLOSE=ask
  [ -n "$RESUME_MSG" ] || RESUME_MSG=continue
  if [ -n "${OCI_MAX_ROTATIONS:-}" ] && [[ $OCI_MAX_ROTATIONS =~ ^[0-9]+$ ]] && [ "$OCI_MAX_ROTATIONS" -le 100 ]; then
    MAX_ROTATIONS=$((10#$OCI_MAX_ROTATIONS))   # per-run override (GUI launch field / env), not saved
  fi
}

redact_creds(){ # strip userinfo before a proxy URL touches any log
  local u=$1
  case $u in *://*@*) printf '%s://###@%s' "${u%%://*}" "${u##*@}" ;; *) printf '%s' "$u" ;; esac
}

log(){
  [ "${LOG_ENABLED:-1}" = 1 ] || return 0
  printf '%s %s\n' "$(date '+%F %T')" "$*" >> "$LOG" 2>/dev/null
  if [ -n "${LOG_MAX_KB:-0}" ] && [ "$LOG_MAX_KB" != 0 ]; then
    local sz tmp
    sz=$(stat -c%s "$LOG" 2>/dev/null || echo 0)
    case $sz in ''|*[!0-9]*) sz=0 ;; esac
    if [ "$sz" -gt $(( 10#${LOG_MAX_KB:-0} * 1024 )) ]; then
      tmp=$(mktemp "$STATE_DIR/.launcher-log-trim.XXXXXX" 2>/dev/null) || return 0
      if tail -n 1000 "$LOG" > "$tmp" 2>/dev/null; then mv "$tmp" "$LOG"; else rm -f "$tmp"; fi
    fi
  fi
}

# ---------------------------------------------------------------- ui
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-dumb}" != dumb ]; then
  C_OK=$'\e[32m' C_ERR=$'\e[31m' C_WARN=$'\e[33m' C_ACC=$'\e[36m' C_DIM=$'\e[90m' C_B=$'\e[1m' C_0=$'\e[0m'
else
  C_OK="" C_ERR="" C_WARN="" C_ACC="" C_DIM="" C_B="" C_0=""
fi

say(){ printf '%s\n' "$*"; }
ok(){ printf '%s%s%s\n' "$C_OK" "$*" "$C_0"; }
warn(){ printf '%s%s%s\n' "$C_WARN" "$*" "$C_0"; }
err(){ printf '%s%s%s\n' "$C_ERR" "$*" "$C_0" >&2; }
dim(){ printf '%s%s%s\n' "$C_DIM" "$*" "$C_0"; }

STTY_ORIG=""
save_tty(){ STTY_ORIG=$(stty -g 2>/dev/null || true); }
raw_tty(){ [ -n "$STTY_ORIG" ] && stty -echo -icanon min 1 time 0 2>/dev/null; }
cooked_tty(){ stty echo icanon 2>/dev/null; }
restore_tty(){ [ -n "$STTY_ORIG" ] && stty "$STTY_ORIG" 2>/dev/null || stty sane 2>/dev/null; }

ask(){ # ask <prompt> <default>: sets ANSWER
  printf '%s%s%s [%s]: ' "$C_ACC" "$1" "$C_0" "$2"
  cooked_tty
  IFS= read -r ANSWER || { raw_tty; return 1; }
  raw_tty
  [ -n "${ANSWER:-}" ] || ANSWER=$2
  return 0
}
confirm(){ # confirm <question>: 0 = yes. Never yes without a terminal.
  [ -t 0 ] || return 1
  local a
  printf '%s%s%s [y/N] ' "$C_WARN" "$1" "$C_0"
  cooked_tty; IFS= read -r a; raw_tty
  [[ ${a,,} == y || ${a,,} == yes ]]
}
pause(){ [ -t 0 ] || return 0; printf '%sPress Enter...%s' "$C_DIM" "$C_0"; IFS= read -rsn1 _ || true; printf '\r\033[K'; }

M_LABEL=() ; M_VALUE=() ; M_HELP=() ; M_DIS=()
menu_reset(){ M_LABEL=(); M_VALUE=(); M_HELP=(); M_DIS=(); }
menu_item(){ M_LABEL+=("$1"); M_VALUE+=("${2:-}"); M_HELP+=("${3:-}"); M_DIS+=("${4:-}"); }

draw_menu(){
  local title=$1 i w=68 line
  printf '\033[H\033[J'
  printf '%s%s┌ %s %s%s\n' "$C_B$C_ACC" "" "$title" "$C_0" "$C_B"
  printf '%s%s\n' "$C_DIM" "│"
  for i in "${!M_LABEL[@]}"; do
    if [ "$i" -eq "${SEL:-0}" ]; then
      line=$(printf '%2d. %s' "$((i+1))" "${M_LABEL[i]}")
      printf '\033[7m %-*s \033[0m' $((w-4)) "$line"
      [ -n "${M_VALUE[i]}" ] && printf '  %s%s%s' "$C_OK" "${M_VALUE[i]}" "$C_0"
      printf '\n'
    else
      line=$(printf '%2d. %s' "$((i+1))" "${M_LABEL[i]}")
      printf ' %-*s' $((w-4)) "$line"
      [ -n "${M_VALUE[i]}" ] && printf '  %s%s%s' "$C_DIM" "${M_VALUE[i]}" "$C_0"
      printf '\n'
    fi
  done
  printf '%s\n' "$C_DIM│"
  [ -n "${M_HELP[SEL]:-}" ] && printf '%s  %s%s\n' "$C_ACC" "${M_HELP[SEL]}" "$C_0"
  printf '%s  up/down move   Enter select   1-9 jump   q back%s\n' "$C_DIM" "$C_0"
}

getkey(){
  PRESS=""
  IFS= read -rsn1 PRESS || { PRESS=eof; return 1; }
  case $PRESS in ""|$'\n'|$'\r') PRESS=enter; return 0;; esac
  if [ "$PRESS" = "$ESC" ]; then
    local r=""
    IFS= read -rsn2 -t 0.05 r 2>/dev/null || true
    case $r in
      '[A'|'OA') PRESS=up;;
      '[B'|'OB') PRESS=down;;
      '[H'|'OH') PRESS=home;;
      '[F'|'OF') PRESS=end;;
      '') PRESS=esc;;
      *) PRESS=other;;
    esac
  fi
  return 0
}

menu(){ # menu <title>: sets MRES (-1 on back)
  local title=$1 n=${#M_LABEL[@]} idx x
  [ "$n" -gt 0 ] || return 1
  [ -n "${SEL:-}" ] && [ "$SEL" -lt "$n" ] || SEL=0
  while :; do
    draw_menu "$title"
    getkey || continue
    case $PRESS in
      up) SEL=$(( (SEL - 1 + n) % n ));;
      down) SEL=$(( (SEL + 1) % n ));;
      home) SEL=0;;
      end) SEL=$((n-1));;
      enter) if [ -z "${M_DIS[SEL]:-}" ]; then MRES=$SEL; return 0; fi;;
      esc|q) MRES=-1; return 0;;
      [1-9]) x=$((PRESS-1)); if [ "$x" -lt "$n" ] && [ -z "${M_DIS[x]:-}" ]; then MRES=$x; return 0; fi;;
    esac
  done
}

# ---------------------------------------------------------------- opencode discovery
# Detection tiers, cheapest first:
#   explicit setting -> PATH -> known dirs (incl. nested, e.g. /opt/OpenCode/ai.opencode)
#   -> .desktop Exec lines -> flatpak/snap -> running processes -> cache -> whole-PC scan.
# The whole-PC scan only runs on the deep paths (resolve_target / --status / --rescan),
# is bounded by SCAN_TIMEOUT, and its result is cached in $DETECT_CACHE.
OC_BIN="" ; STANDALONE=()
RESCAN=0
DETECT_CACHE="$STATE_DIR/detected.env"
SCAN_PICK=""
CLI_NAMES=(opencode opencode-cli opencode.exe)
DESKTOP_NAMES=(opencode-desktop opencode-desktop.AppImage OpenCode OpenCode.AppImage ai.opencode ai.opencode.desktop)

resolved(){ readlink -f "$1" 2>/dev/null || printf '%s' "$1"; }

is_launcher_shim(){ # the tiny text wrappers --install writes; never the real binary
  local p=$1 sz
  [ -f "$p" ] || return 1
  sz=$(stat -c%s -- "$p" 2>/dev/null || echo 0)
  [ "$sz" -lt 1048576 ] || return 1   # real binaries are ~200 MB; only scan small files
  grep -q 'opencode-infinite\|opencodeoc' "$p" 2>/dev/null
}

detect_cache_get(){
  local key=$1 v
  [ "$RESCAN" = 1 ] && return 1
  [ -f "$DETECT_CACHE" ] || return 1
  v=$(sed -n "s/^${key}=//p" "$DETECT_CACHE" 2>/dev/null | tail -n 1)
  [ -n "$v" ] && [ -x "$v" ] || return 1
  printf '%s\n' "$v"
}
detect_cache_put(){
  local key=$1 v=$2 tmp
  [ -n "$v" ] || return 0
  mkdir -p "$STATE_DIR" 2>/dev/null || return 0
  tmp="$DETECT_CACHE.tmp.$$"
  { [ -f "$DETECT_CACHE" ] && grep -v "^${key}=" "$DETECT_CACHE" 2>/dev/null; printf '%s=%s\n' "$key" "$v"; } > "$tmp" 2>/dev/null \
    && mv "$tmp" "$DETECT_CACHE" || rm -f "$tmp"
}

name_ok(){
  local kind=$1 base=${2##*/}
  case $kind in
    cli) case $base in opencode|opencode-cli|opencode.exe) return 0;; *) return 1;; esac;;
    desktop) case $base in opencode-desktop|opencode-desktop.AppImage|OpenCode|OpenCode.AppImage|ai.opencode|ai.opencode.desktop|ai.opencode.*|opencode-desktop.*|OpenCode.*|*opencode*desktop*.AppImage|*OpenCode*.AppImage) return 0;; *) return 1;; esac;;
  esac
  return 1
}
valid_candidate(){
  local kind=$1 p=$2
  [ -n "$p" ] && [ -x "$p" ] && [ ! -d "$p" ] || return 1
  [ "$(resolved "$p")" != "$SELF" ] || return 1
  is_launcher_shim "$p" && return 1
  name_ok "$kind" "$p"
}
try_pick(){ # kind path : on success sets SCAN_PICK to the resolved path
  valid_candidate "$1" "$2" || return 1
  SCAN_PICK=$(resolved "$2")
}

accept_cli(){ OC_BIN=$(resolved "$1"); detect_cache_put OC_DETECTED "$OC_BIN"; }
accept_desktop_path(){ DESKTOP_CMD=("$(resolved "$1")"); detect_cache_put DESKTOP_DETECTED "${DESKTOP_CMD[0]}"; }
accept_desktop_cmd(){ DESKTOP_CMD=("$@"); }   # flatpak/snap forms: multi-word, not cached as a path

pick_best_scored(){ # kind paths... : SCAN_PICK = highest-scoring valid candidate
  local kind=$1; shift
  [ $# -gt 0 ] || return 1
  local p sc tab; tab=$(printf '\t')
  local -a scored=()
  for p in "$@"; do
    valid_candidate "$kind" "$p" || continue
    sc=$(candidate_score "$kind" "$p") || continue
    scored+=("$(printf '%s\t%s' "$sc" "$p")")
  done
  [ ${#scored[@]} -gt 0 ] || return 1
  SCAN_PICK=$(resolved "$(printf '%s\n' "${scored[@]}" | sort -t "$tab" -k1,1nr | head -n 1 | cut -f2-)")
  [ -n "$SCAN_PICK" ]
}

scan_known_dirs(){ # kind : files directly in, and one level under, the usual install spots.
                  # All hits are scored and the best wins (production beats a Dev build that sorts first).
  local kind=$1 base p q
  local -a bases cands=()
  if [ "$kind" = cli ]; then
    bases=("$HOME/.local/bin" "$HOME/.opencode/bin" "$HOME/.bun/bin" "$HOME/.npm-global/bin" "$HOME/.cargo/bin" "$HOME/bin" \
           "$HOME/.config/ai.opencode.desktop/cli" "$HOME/.npm-global/lib/node_modules/@opencode/cli/bin" \
           "$HOME/.local/lib/node_modules/@opencode/cli/bin" "/usr/local/bin" "/usr/bin")
  else
    bases=("$HOME/.local/bin" "$HOME/Applications" "$HOME/Downloads" "$HOME/Desktop" \
           "$HOME/.local/opt" "$HOME/opt" "/opt" "/usr/local/bin" "/usr/bin")
  fi
  for base in "${bases[@]}"; do
    [ -d "$base" ] || continue
    for p in "$base"/*; do
      [ -e "$p" ] || continue
      valid_candidate "$kind" "$p" && cands+=("$p")
      if [ -d "$p" ] && [ ! -L "$p" ]; then
        for q in "$p"/*; do valid_candidate "$kind" "$q" && cands+=("$q"); done
      fi
    done
  done
  [ ${#cands[@]} -gt 0 ] && pick_best_scored "$kind" "${cands[@]}"
}

scan_running(){ # kind : the exe of a currently running opencode process, wherever it lives
  local kind=$1 link p
  local -a cands=()
  for link in /proc/[0-9]*/exe; do
    p=$(readlink "$link" 2>/dev/null) || continue
    p=${p%' (deleted)'}
    valid_candidate "$kind" "$p" && cands+=("$p")
  done
  [ ${#cands[@]} -gt 0 ] && pick_best_scored "$kind" "${cands[@]}"
}

desktop_file_exec(){ # .desktop file -> Exec target (first token, quotes/env stripped)
  local exe
  exe=$(sed -n 's/^Exec=[[:space:]]*//p' "$1" 2>/dev/null | head -n 1)
  [ -n "$exe" ] || return 1
  while [ "${exe#env }" != "$exe" ]; do
    exe=${exe#env}
    exe=$(printf '%s' "$exe" | sed 's/^[[:space:]]*//')
    while printf '%s' "$exe" | grep -qE '^[A-Za-z_][A-Za-z0-9_]*=[^[:space:]]+'; do
      exe=$(printf '%s' "$exe" | sed 's/^[^[:space:]]*[[:space:]]*//')
    done
  done
  if [ "${exe#\"}" != "$exe" ]; then
    exe=${exe#\"}; exe=${exe%%\"*}
  else
    read -r exe _ <<< "$exe"
  fi
  exe=${exe%\"}
  [ -n "$exe" ] && printf '%s\n' "$exe"
}

scan_desktop_files(){
  local f exe id
  local -a cands=()
  SCAN_PICK=""
  for f in /usr/share/applications/*.desktop "$HOME/.local/share/applications"/*.desktop \
           /var/lib/flatpak/exports/share/applications/*.desktop "$HOME/.local/share/flatpak/exports/share/applications"/*.desktop; do
    [ -f "$f" ] || continue
    grep -qi 'opencode' "$f" 2>/dev/null || continue
    exe=$(desktop_file_exec "$f") || continue
    [ -n "$exe" ] || continue
    if valid_candidate desktop "$exe"; then cands+=("$exe"); continue; fi
    case ${exe##*/} in
      flatpak)
        [ ${#DESKTOP_CMD[@]} -gt 0 ] && continue
        id=$(sed -n 's/^Exec=[[:space:]]*[^[:space:]]*flatpak[[:space:]]\{1,\}run[[:space:]]\{1,\}\([^[:space:]]*\).*/\1/p' "$f" 2>/dev/null | head -n 1)
        case ${id,,} in *opencode*) DESKTOP_CMD=(flatpak run "$id");; esac
        ;;
    esac
  done
  if [ ${#cands[@]} -gt 0 ] && pick_best_scored desktop "${cands[@]}"; then
    DESKTOP_CMD=()   # a real binary beats a remembered flatpak command
    return 0
  fi
  [ ${#DESKTOP_CMD[@]} -gt 0 ]
}

candidate_score(){ # kind path : prints an int score; returns 1 to exclude this path
  local kind=$1 p=$2 base s=0 sz lower
  lower=$(printf '%s' "$p" | tr '[:upper:]' '[:lower:]')
  case $lower in *.bak*|*/backup/*|*"/backups/"*) return 1;; esac
  base=${p##*/}
  sz=$(stat -L -c%s -- "$p" 2>/dev/null || echo 0)
  case $kind in
    cli)
      case $base in opencode) s=$((s+60));; opencode-cli) s=$((s+45));; opencode.exe) s=$((s+40));; *) return 1;; esac
      case $p in */bin/*) s=$((s+20));; esac
      case $lower in *node_modules/@opencode/*) s=$((s+20));; *".local/bin/"*) s=$((s+15));; *".opencode/bin/"*) s=$((s+15));; *".npm-global/bin/"*) s=$((s+15));; esac
      [ "$sz" -gt 10485760 ] && s=$((s+10))
      [ "$sz" -lt 1024 ] && s=$((s-20))
      ;;
    desktop)
      case $base in ai.opencode) s=$((s+60));; opencode-desktop) s=$((s+55));; OpenCode) s=$((s+50));; ai.opencode.*) s=$((s+45));; *.AppImage) s=$((s+40));; *) s=$((s+30));; esac
      case $p in /opt/*) s=$((s+25));; /usr/*) s=$((s+15));; "$HOME"/.local/bin/*) s=$((s+20));; "$HOME"/Applications/*) s=$((s+10));; *Downloads*) s=$((s-5));; esac
      case $lower in *opencode*) s=$((s+15));; esac
      case $base in *.dev|*.dev.*) s=$((s-40));; esac   # a Dev build loses to the production binary
      case $lower in *" dev/"*|*"/dev/"*) s=$((s-20));; esac
      [ "$sz" -gt 10485760 ] && s=$((s+10))
      ;;
  esac
  printf '%s\n' "$s"
}

whole_pc_scan(){ # kind : bounded find over the whole PC (OCI_SCAN_ROOTS overrides the roots, for tests)
  local kind=$1 t=${SCAN_TIMEOUT:-90} n first=1
  [[ $t =~ ^[0-9]+$ ]] || t=90
  local -a roots=() names=() name_args=() cands=()
  if [ -n "${OCI_SCAN_ROOTS:-}" ]; then IFS=: read -ra roots <<< "$OCI_SCAN_ROOTS"; else roots=(/); fi
  if [ "$kind" = cli ]; then names=("${CLI_NAMES[@]}"); else names=("${DESKTOP_NAMES[@]}" 'opencode-desktop*.AppImage' 'OpenCode*.AppImage' '*opencode*desktop*.AppImage' '*OpenCode*.desktop*.AppImage'); fi
  name_args=( "(" )
  for n in "${names[@]}"; do [ $first = 1 ] || name_args+=( -o ); name_args+=( -name "$n" ); first=0; done
  name_args+=( ")" )
  local -a find_cmd=(find "${roots[@]}" \
    "(" -path /proc -o -path /sys -o -path /dev -o -path /run -o -path /var/lib/docker \
        -o -path "$STATE_DIR" -o -name .cache -o -name Library -o -name Temp -o -name .git ")" -prune -o \
    "(" -type f -o -type l ")" "${name_args[@]}" -print)
  if command -v timeout >/dev/null 2>&1; then
    mapfile -t cands < <(timeout -k 5 "$t" "${find_cmd[@]}" 2>/dev/null)
  else
    mapfile -t cands < <("${find_cmd[@]}" 2>/dev/null)
  fi
  [ ${#cands[@]} -gt 0 ] || return 1
  local p sc
  local -a scored=()
  for p in "${cands[@]}"; do
    valid_candidate "$kind" "$p" || continue
    sc=$(candidate_score "$kind" "$p") || continue
    scored+=("$(printf '%s\t%s' "$sc" "$p")")
  done
  [ ${#scored[@]} -gt 0 ] || return 1
  local sorted tab; tab=$(printf '\t'); sorted=$(printf '%s\n' "${scored[@]}" | sort -t "$tab" -k1,1nr)
  if [ "$kind" = cli ]; then
    local tried=0 picked="" out
    while IFS="$tab" read -r sc p; do
      [ -n "$p" ] || continue
      tried=$((tried+1))
      out=$(timeout 5 "$p" --version 2>&1 | head -n 2) || true
      if [ -n "$out" ]; then picked=$p; break; fi
      [ "$tried" -ge 5 ] && break
    done <<< "$sorted"
    [ -n "$picked" ] || picked=$(printf '%s\n' "$sorted" | head -n 1 | cut -f2-)
    [ -n "$picked" ] || return 1
    SCAN_PICK=$(resolved "$picked"); return 0
  fi
  SCAN_PICK=$(resolved "$(printf '%s\n' "$sorted" | head -n 1 | cut -f2-)")
  [ -n "$SCAN_PICK" ]
}

find_opencode(){ # [deep] : deep=1 additionally allows the cache and the whole-PC scan
  local deep=${1:-0} d p spec
  [ -n "$OC_BIN" ] && valid_candidate cli "$OC_BIN" && return 0
  OC_BIN=""
  if [ -n "${CLI_BIN:-}" ]; then
    if valid_candidate cli "$CLI_BIN"; then accept_cli "$CLI_BIN"; return 0; fi
    spec=$(command -v "$CLI_BIN" 2>/dev/null || true)
    [ -n "$spec" ] && valid_candidate cli "$spec" && { accept_cli "$spec"; return 0; }
  fi
  local -a dirs
  IFS=: read -ra dirs <<< "${PATH:-}"
  dirs+=("$HOME/.local/bin" "$HOME/.opencode/bin" "$HOME/.bun/bin" "$HOME/.npm-global/bin" "$HOME/.cargo/bin" "$HOME/bin" \
         "$HOME/.npm-global/lib/node_modules/@opencode/cli/bin" "$HOME/.local/lib/node_modules/@opencode/cli/bin")
  for d in "${dirs[@]}"; do
    [ -n "$d" ] || continue
    for p in "$d/opencode" "$d/opencode.exe" "$d/opencode-cli"; do
      valid_candidate cli "$p" || continue
      accept_cli "$p"; return 0
    done
  done
  scan_known_dirs cli && { accept_cli "$SCAN_PICK"; return 0; }
  scan_running cli && { accept_cli "$SCAN_PICK"; return 0; }
  p=$(detect_cache_get OC_DETECTED || true)
  [ -n "$p" ] && valid_candidate cli "$p" && { accept_cli "$p"; return 0; }
  if [ "$deep" = 1 ] && [ "${WHOLE_PC_SCAN:-1}" = 1 ]; then
    warn "opencode CLI not in PATH or known dirs — scanning the whole PC (timeout ${SCAN_TIMEOUT:-90}s)..."
    whole_pc_scan cli && { log "detected cli=$SCAN_PICK (whole-PC scan)"; accept_cli "$SCAN_PICK"; return 0; }
  fi
  return 1
}
oc_standalone_supported(){ timeout 5 "$OC_BIN" run --help 2>&1 | grep -Eq '^[[:space:]]+--standalone([[:space:]]|$)'; }
bin_standalone_flag(){ timeout 5 "$1" run --help 2>&1 | grep -Eq '^[[:space:]]+--standalone([[:space:]]|$)' && printf '%s' --standalone; }

# ---------------------------------------------------------------- desktop discovery
find_desktop(){ # [deep]
  local deep=${1:-0} d p spec n
  [ ${#DESKTOP_CMD[@]} -gt 0 ] && return 0
  if [ -n "$DESKTOP_BIN" ]; then
    if [ -f "$DESKTOP_BIN" ] && [ -x "$DESKTOP_BIN" ]; then
      accept_desktop_path "$DESKTOP_BIN"; return 0
    fi
    spec=$(command -v "$DESKTOP_BIN" 2>/dev/null || true)
    [ -n "$spec" ] && { accept_desktop_path "$spec"; return 0; }
    # an explicit setting that no longer resolves falls through to auto-detection
  fi
  for n in "${DESKTOP_NAMES[@]}"; do
    spec=$(command -v "$n" 2>/dev/null || true)
    [ -n "$spec" ] && valid_candidate desktop "$spec" && { accept_desktop_path "$spec"; return 0; }
  done
  local -a dirs
  IFS=: read -ra dirs <<< "${PATH:-}"
  dirs+=("$HOME/.local/bin" "$HOME/Applications" "$HOME/Downloads")
  for d in "${dirs[@]}"; do
    [ -n "$d" ] && [ -d "$d" ] || continue
    for p in "$d"/opencode-desktop*.AppImage "$d"/OpenCode*.AppImage "$d"/ai.opencode*; do
      valid_candidate desktop "$p" && { accept_desktop_path "$p"; return 0; }
    done
  done
  scan_known_dirs desktop && { accept_desktop_path "$SCAN_PICK"; return 0; }
  if scan_desktop_files; then
    [ ${#DESKTOP_CMD[@]} -gt 0 ] && return 0
    [ -n "$SCAN_PICK" ] && { accept_desktop_path "$SCAN_PICK"; return 0; }
  fi
  if command -v flatpak >/dev/null 2>&1; then
    for id in ai.opencode.OpenCode ai.opencode.desktop; do
      if flatpak info "$id" >/dev/null 2>&1; then accept_desktop_cmd flatpak run "$id"; return 0; fi
    done
  fi
  if command -v snap >/dev/null 2>&1 && snap list opencode-desktop >/dev/null 2>&1; then
    accept_desktop_cmd snap run opencode-desktop; return 0
  fi
  scan_running desktop && { accept_desktop_path "$SCAN_PICK"; return 0; }
  p=$(detect_cache_get DESKTOP_DETECTED || true)
  [ -n "$p" ] && valid_candidate desktop "$p" && { accept_desktop_path "$p"; return 0; }
  if [ "$deep" = 1 ] && [ "${WHOLE_PC_SCAN:-1}" = 1 ]; then
    warn "opencode-desktop not found in PATH, known dirs, or .desktop files — scanning the whole PC (timeout ${SCAN_TIMEOUT:-90}s)..."
    whole_pc_scan desktop && { log "detected desktop=$SCAN_PICK (whole-PC scan)"; accept_desktop_path "$SCAN_PICK"; return 0; }
  fi
  return 1
}

TARGET_CMD=()
resolve_target(){
  TARGET_CMD=()
  if [ "$OC_TARGET" = DESKTOP ]; then
    find_desktop 1 || return 1
    TARGET_CMD=("${DESKTOP_CMD[@]}")
  else
    find_opencode 1 || return 1
    TARGET_CMD=("$OC_BIN")
  fi
  return 0
}
target_label(){ if [ "$OC_TARGET" = DESKTOP ]; then printf 'desktop'; else printf 'cli'; fi; }

# ---------------------------------------------------------------- route primitives
PROXY_ARGS=()
ROUTE_URL=""
ROUTE_NAME=""

curl_trace(){
  local a=(); [ -n "$ROUTE_URL" ] && a=(-x "$ROUTE_URL")
  curl -s -m "${TRACE_TIMEOUT:-5}" "${a[@]}" "${TRACE_URL:-https://www.cloudflare.com/cdn-cgi/trace}" 2>/dev/null
}
route_ip(){ curl_trace | sed -n 's/^ip=//p'; }
route_country(){ curl_trace | sed -n 's/^loc=//p'; }

port_open(){ (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }
port_wait(){ local i; for ((i=0; i<$3; i++)); do port_open "$1" && [ "$2" = up ] && return 0; ! port_open "$1" && [ "$2" = down ] && return 0; sleep 1; done; return 1; }

gateway_ok(){ # the route must also complete a TLS handshake with the model gateway
  local a=() code
  [ -n "$ROUTE_URL" ] && a=(-x "$ROUTE_URL")
  code=$(curl -s -o /dev/null -m "${TRACE_TIMEOUT:-5}" -w '%{http_code}' "${a[@]}" "${GATEWAY_URL:-https://opencode.ai/}" 2>/dev/null)
  case $code in 2*|3*|401|403|404) return 0;; *) log "gateway probe: HTTP ${code:-000}"; return 1;; esac
}

apply_proxy_env(){ # exported to every opencode process we start
  export NO_PROXY="localhost,127.0.0.1,::1" no_proxy="localhost,127.0.0.1,::1"
  if [ -n "$ROUTE_URL" ]; then
    export HTTP_PROXY="$ROUTE_URL" HTTPS_PROXY="$ROUTE_URL" ALL_PROXY="$ROUTE_URL"
    export http_proxy="$ROUTE_URL" https_proxy="$ROUTE_URL" all_proxy="$ROUTE_URL"
  else
    unset HTTP_PROXY HTTPS_PROXY ALL_PROXY http_proxy https_proxy all_proxy
  fi
}

# ---------------------------------------------------------------- WARP
warp_cli(){
  timeout "$WARP_CALL_TIMEOUT" warp-cli --accept-tos "$@" >>"$STATE_DIR/warp-cli.log" 2>&1 && return 0
  [ "$(id -u)" -eq 0 ] && return 1
  timeout "$WARP_CALL_TIMEOUT" sudo -n warp-cli --accept-tos "$@" >>"$STATE_DIR/warp-cli.log" 2>&1
}
warp_service(){
  command -v systemctl >/dev/null || return 0
  systemctl is-active --quiet warp-svc && return 0
  local s=(); [ "$(id -u)" -ne 0 ] && s=(sudo -n)
  "${s[@]}" systemctl start warp-svc >>"$LOG" 2>&1 || return 1
  sleep 1; systemctl is-active --quiet warp-svc
}
warp_up(){
  command -v warp-cli >/dev/null || { warn "warp-cli is not installed. Run: $(basename "$SELF") --install-warp"; return 1; }
  warp_service || { warn "warp-svc is not running (sudo -n unavailable)."; return 1; }
  warp_cli registration show >/dev/null 2>&1 || warp_cli registration new
  warp_cli mode proxy || return 1
  warp_cli proxy port "$PROXY_PORT" || return 1
  warp_cli connect || return 1
  ROUTE_URL="http://127.0.0.1:$PROXY_PORT"
  local i t
  for ((i=0; i<WARP_WAIT; i++)); do
    t=$(curl_trace)
    printf '%s' "$t" | grep -qE '^warp=(on|plus)' && return 0
    sleep 1
  done
  return 1
}
warp_rotate(){
  ROUTE_URL="http://127.0.0.1:$PROXY_PORT"
  # Fast path: bounce the tunnel first (~1-3 s). Many WARP edges hand back a new
  # exit on reconnect. Only pay for a full re-registration if the IP is unchanged.
  if [ "${WARP_FAST:-1}" = 1 ]; then
    local before now i t
    before=$(route_ip)
    warp_cli disconnect >/dev/null 2>&1
    sleep 1
    warp_cli connect >/dev/null 2>&1
    for ((i=0; i<WARP_WAIT; i++)); do
      t=$(curl_trace)
      if printf '%s' "$t" | grep -qE '^warp=(on|plus)'; then
        now=$(printf '%s' "$t" | sed -n 's/^ip=//p')
        [ -n "$now" ] && [ "$now" != "$before" ] && return 0
      fi
      sleep 1
    done
    log "warp fast reconnect kept the same IP ($before); re-registering"
  fi
  warp_cli registration delete
  warp_cli registration new && warp_up
}

# ---------------------------------------------------------------- WARP install
need_root(){ [ "$(id -u)" -eq 0 ] && return 0; command -v sudo >/dev/null || { err "sudo is required to install packages."; return 1; }; }

warp_enable_service(){
  command -v systemctl >/dev/null || return 0
  if [ "$(id -u)" -eq 0 ]; then systemctl enable --now warp-svc >>"$LOG" 2>&1
  else sudo systemctl enable --now warp-svc >>"$LOG" 2>&1; fi
}

install_warp_arch(){
  if command -v yay >/dev/null 2>&1; then
    yay -S --needed --noconfirm cloudflare-warp-bin
  elif command -v paru >/dev/null 2>&1; then
    paru -S --needed --noconfirm cloudflare-warp-bin
  else
    command -v git >/dev/null || { err "git is required to fetch the AUR package."; return 1; }
    command -v makepkg >/dev/null || { err "base-devel is required (makepkg)."; return 1; }
    local d="$STATE_DIR/aur/cloudflare-warp-bin"
    rm -rf "$d"; mkdir -p "$(dirname "$d")"
    say "building cloudflare-warp-bin from the AUR (needs base-devel)..."
    git clone --depth 1 https://aur.archlinux.org/cloudflare-warp-bin.git "$d" || return 1
    ( cd "$d" && makepkg -si --noconfirm )
  fi
}

install_warp_apt(){
  local codename=""
  # shellcheck disable=SC1091
  . /etc/os-release 2>/dev/null
  codename="${VERSION_CODENAME:-}"
  [ -n "$codename" ] || { err "cannot detect distro codename in /etc/os-release."; return 1; }
  command -v curl >/dev/null || { err "curl is required."; return 1; }
  curl -fsSL https://pkg.cloudflareclient.com/pubkey.gpg \
    | sudo gpg --yes --dearmor -o /usr/share/keyrings/cloudflare-warp-archive-keyring.gpg || return 1
  printf 'deb [signed-by=/usr/share/keyrings/cloudflare-warp-archive-keyring.gpg] https://pkg.cloudflareclient.com/ %s main\n' "$codename" \
    | sudo tee /etc/apt/sources.list.d/cloudflare-client.list >/dev/null || return 1
  sudo apt-get update || return 1
  sudo apt-get install -y cloudflare-warp
}

install_warp_rpm(){ # $1 = dnf | yum | zypper
  local pm=$1
  curl -fsSL https://pkg.cloudflareclient.com/pubkey.gpg | sudo rpm --import - || return 1
  if [ "$pm" = zypper ]; then
    local rel; . /etc/os-release 2>/dev/null; rel=${VERSION_ID:-}
    sudo zypper addrepo -f "https://pkg.cloudflareclient.com/rpm/$rel" cloudflare-warp || return 1
    sudo zypper --gpg-auto-import-keys --non-interactive install cloudflare-warp
  else
    curl -fsSL https://pkg.cloudflareclient.com/cloudflare-warp.repo \
      | sudo tee /etc/yum.repos.d/cloudflare-warp.repo >/dev/null || return 1
    sudo "$pm" install -y cloudflare-warp
  fi
}

install_warp(){
  if command -v warp-cli >/dev/null 2>&1; then
    ok "warp-cli is already installed ($(command -v warp-cli))."
    warp_enable_service; return 0
  fi
  need_root || return 1
  local pm=""
  command -v apt-get >/dev/null 2>&1 && pm=apt
  [ -z "$pm" ] && command -v dnf >/dev/null 2>&1 && pm=dnf
  [ -z "$pm" ] && command -v yum >/dev/null 2>&1 && pm=yum
  [ -z "$pm" ] && command -v pacman >/dev/null 2>&1 && pm=pacman
  [ -z "$pm" ] && command -v zypper >/dev/null 2>&1 && pm=zypper
  [ -n "$pm" ] || { err "no known package manager; install cloudflare-warp by hand."; return 1; }
  say "installing Cloudflare WARP via $pm (sudo may prompt)..."
  case $pm in
    pacman) install_warp_arch || return 1 ;;
    apt)    install_warp_apt  || return 1 ;;
    dnf|yum|zypper) install_warp_rpm "$pm" || return 1 ;;
  esac
  hash -r 2>/dev/null || true
  command -v warp-cli >/dev/null 2>&1 || { err "install finished but warp-cli is still missing."; return 1; }
  warp_enable_service
  ok "WARP installed. It registers itself on the first WARP run."
  return 0
}

# ---------------------------------------------------------------- Tor
tor_start(){
  command -v tor >/dev/null || { warn "tor is not installed (optional)."; return 1; }
  command -v privoxy >/dev/null || { warn "privoxy is not installed (needed for the HTTP bridge)."; return 1; }
  local tp
  if ! port_open "$TOR_SOCKS_PORT"; then
    : > "$STATE_DIR/tor.log"
    tor --SocksPort "127.0.0.1:$TOR_SOCKS_PORT" --DataDirectory "$STATE_DIR/tor" \
        --Log "notice file $STATE_DIR/tor.log" >/dev/null 2>&1 &
    echo $! > "$PID_DIR/tor.pid"
    local i
    for ((i=0; i<TOR_BOOTSTRAP_WAIT; i++)); do
      grep -q 'Bootstrapped 100%' "$STATE_DIR/tor.log" 2>/dev/null && break
      sleep 1
    done
  fi
  printf 'listen-address 127.0.0.1:%s\nforward-socks5t / 127.0.0.1:%s .\n' "$TOR_HTTP_PORT" "$TOR_SOCKS_PORT" > "$STATE_DIR/privoxy.conf"
  if ! port_open "$TOR_HTTP_PORT"; then
    privoxy --no-daemon "$STATE_DIR/privoxy.conf" >/dev/null 2>&1 &
    echo $! > "$PID_DIR/privoxy.pid"
    port_wait "$TOR_HTTP_PORT" up 10 || return 1
  fi
  ROUTE_URL="http://127.0.0.1:$TOR_HTTP_PORT"
  local t
  t=$(curl_trace)
  [ -n "$(printf '%s' "$t" | sed -n 's/^ip=//p')" ]
}
tor_rotate(){
  local tp; tp=$(cat "$PID_DIR/tor.pid" 2>/dev/null || true)
  if [ -n "$tp" ] && kill -0 "$tp" 2>/dev/null; then
    kill -HUP "$tp" 2>/dev/null || true   # new circuits
    sleep 2
  fi
  tor_start
}
tor_stop(){
  local p pid
  for p in "$PID_DIR/tor.pid" "$PID_DIR/privoxy.pid"; do
    [ -s "$p" ] || continue
    pid=$(cat "$p" 2>/dev/null || true)
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -qE "($STATE_DIR/tor|$STATE_DIR/privoxy.conf)" && kill "$pid" 2>/dev/null
    fi
    rm -f "$p"
  done
}

# ---------------------------------------------------------------- proxies
PROXY_CACHE="$STATE_DIR/proxies.good"

proxy_probe(){ # $1 = host:port ; 0 if it answers the trace through the proxy
  local t
  t=$(curl -s -m "$PROXY_PROBE_TIMEOUT" -x "http://$1" "${TRACE_URL:-https://www.cloudflare.com/cdn-cgi/trace}" 2>/dev/null)
  printf '%s' "$t" | grep -q '^ip='
}
export -f proxy_probe 2>/dev/null || true

proxy_cache_fresh(){
  [ -s "$PROXY_CACHE" ] || return 1
  local age; age=$(( $(date +%s) - $(stat -c %Y "$PROXY_CACHE" 2>/dev/null || echo 0) ))
  [ "$age" -le "$PROXY_CACHE_TTL" ]
}

proxy_refresh(){ # fetch list, probe in parallel, write warm cache
  local raw list
  if [ -f "$PROXY_LIST_URL" ]; then raw=$(cat "$PROXY_LIST_URL" 2>/dev/null)
  else raw=$(curl -s -m 20 "$PROXY_LIST_URL" 2>/dev/null); fi
  list=$(printf '%s' "$raw" | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}:[0-9]{2,5}' | sort -u | shuf | head -n "$PROXY_TRY_MAX")
  [ -n "$list" ] || { warn "proxy list is empty"; return 1; }
  mkdir -p "$STATE_DIR"
  if command -v xargs >/dev/null 2>&1 && [ "$PROXY_PARALLEL" -gt 1 ]; then
    printf '%s\n' "$list" \
      | xargs -r -P "$PROXY_PARALLEL" -I{} env PROXY_PROBE_TIMEOUT="$PROXY_PROBE_TIMEOUT" \
          bash -c 'proxy_probe "$1" && printf "%s\n" "$1"' _ {} \
      | shuf > "$PROXY_CACHE.tmp"
  else
    local p
    : > "$PROXY_CACHE.tmp"
    while IFS= read -r p; do
      [ -n "$p" ] && proxy_probe "$p" && printf '%s\n' "$p" >> "$PROXY_CACHE.tmp"
    done <<< "$list"
  fi
  if [ -s "$PROXY_CACHE.tmp" ]; then mv "$PROXY_CACHE.tmp" "$PROXY_CACHE"; log "proxy cache refreshed: $(wc -l < "$PROXY_CACHE") good"
  else rm -f "$PROXY_CACHE.tmp"; warn "no working proxy found"; return 1; fi
}

proxy_pick(){
  # Fixed / rotating gateway: every request already comes from a new IP, no re-dial.
  if [ -n "$STATIC_PROXY" ]; then
    ROUTE_URL="$STATIC_PROXY"; log "proxy static $(redact_creds "$STATIC_PROXY")"; return 0
  fi
  # Warm cache: pop a different one each rotation, O(1), no probe on the hot path.
  if [ -s "$PROXY_CACHE" ] && proxy_cache_fresh; then
    local n cur p
    n=$(wc -l < "$PROXY_CACHE")
    if [ "$n" -gt 1 ]; then
      cur=$(cat "$PROXY_CACHE.ptr" 2>/dev/null || echo 0)
      cur=$(( (cur % n) + 1 )); printf '%s' "$cur" > "$PROXY_CACHE.ptr"
      p=$(sed -n "${cur}p" "$PROXY_CACHE")
      [ -n "$p" ] && { ROUTE_URL="http://$p"; log "proxy cache hit $p ($cur/$n)"; return 0; }
    fi
  fi
  proxy_refresh || return 1
  local p; p=$(head -n1 "$PROXY_CACHE")
  [ -n "$p" ] || return 1
  ROUTE_URL="http://$p"; log "proxy fresh $p"
  return 0
}

# ---------------------------------------------------------------- egress control
egress_installed(){
  case $1 in
    WARP) command -v warp-cli >/dev/null;;
    TOR) command -v tor >/dev/null && command -v privoxy >/dev/null;;
    PROXY) command -v curl >/dev/null;;
    NONE) return 0;;
    *) return 1;;
  esac
}
egress_up(){
  ROUTE_URL=""
  case $EGRESS in
    WARP) warp_up;;
    TOR) tor_start;;
    PROXY) proxy_pick;;
    NONE) apply_proxy_env; return 0;;
    *) return 1;;
  esac
}
egress_rotate(){
  ROUTE_URL=""
  case $EGRESS in
    WARP) warp_rotate;;
    TOR) tor_rotate;;
    PROXY) proxy_pick;;
    *) return 1;;
  esac
}

target_match(){
  local ip=$1 cc=$2
  if [ -n "$TARGET_COUNTRY" ]; then
    [ -n "$cc" ] || return 1
    case ",${TARGET_COUNTRY^^}," in *",${cc^^},"*) ;; *) return 1 ;; esac
  fi
  [ -z "$TARGET_PREFIX" ] || [[ $ip == "$TARGET_PREFIX"* ]] || return 1
}

egress_new(){ # rotate until a different, target-matching route answers
  [ "$EGRESS" = NONE ] && { warn "egress is NONE: nothing to rotate."; return 1; }
  local goal=0 tries interval i t ip cc prev same start
  if [ -n "$TARGET_COUNTRY$TARGET_PREFIX" ]; then goal=1; tries=$TARGET_TRIES; interval=$TARGET_INTERVAL
  else tries=$ROTATE_TRIES_MAX; interval=$ROTATE_COOLDOWN; fi
  prev=$(route_ip); start=$(date +%s); same=0
  for ((i=1; i<=tries; i++)); do
    if [ "$goal" = 1 ] && [ $(( $(date +%s) - start )) -gt $(( TARGET_MINUTES * 60 )) ]; then
      warn "target hunt: time is up."; return 1
    fi
    printf '%s  [%d/%d] rotating %s...%s\n' "$C_DIM" "$i" "$tries" "$EGRESS" "$C_0"
    if ! egress_rotate; then warn "  rotation failed"; log "rotate failed egress=$EGRESS try=$i"; sleep "$interval"; continue; fi
    local end=$((SECONDS + WARP_WAIT))
    while :; do
      t=$(curl_trace); ip=$(printf '%s' "$t" | sed -n 's/^ip=//p'); cc=$(printf '%s' "$t" | sed -n 's/^loc=//p')
      { [ -n "$ip" ] && { [ "$EGRESS" != WARP ] || printf '%s' "$t" | grep -qE '^warp=(on|plus)'; }; } && break
      [ "$SECONDS" -ge "$end" ] && break
      sleep 1
    done
    if [ -z "$ip" ]; then warn "  route not answering"; log "rotate down egress=$EGRESS try=$i"; sleep "$interval"; continue; fi
    if ! gateway_ok; then warn "  route answers but fails TLS to the gateway"; log "rotate tls egress=$EGRESS try=$i"; sleep "$interval"; continue; fi
    ok "  exit $ip (${cc:-??})"
    if [ -n "$prev" ] && [ "$ip" = "$prev" ]; then
      same=$((same+1)); warn "  same IP as before ($same/$ROTATE_TRIES_MAX)"
      [ "$same" -ge "$ROTATE_TRIES_MAX" ] && { err "rotation keeps returning the same IP."; return 1; }
      sleep "$ROTATE_COOLDOWN"; continue
    fi
    same=0; prev=$ip
    if ! target_match "$ip" "$cc"; then warn "  target mismatch ($cc)"; log "rotate target=$cc"; sleep "$interval"; continue; fi
    log "rotate ok egress=$EGRESS ip=$ip cc=$cc try=$i"
    return 0
  done
  err "no new route after $tries tries."
  return 1
}

# ---------------------------------------------------------------- limit watching
PAT_NOOP='compaction|context length exceeded|context_length_exceeded|maximum context|content filter|content policy|ProviderModelNotFound|model not found|invalid model'
PAT_LIMIT='usage limit|out of usage|insufficient credits|payment required|free usage|quota exceeded|resource[_ ]exhausted|rate limit|rate_limit|too many requests|status(Code)?[=: ]?429|HTTP 429|429 too many'
PAT_TLS='ssl handshake|net_error|certificate verify failed|err_cert|unexpected eof while reading'
PAT_GPU='GPU process isn.t usable|GPU process launch failed|Failed to send GetTerminationStatus|zygote_communication|error_code=1002|GPU process crashed|process crashed|Segmentation fault'
GPU_BAD_FLAGS=(--use-gl=egl --use-angle=*)   # renderer-breaking flags seen crashing Electron GPU on some drivers

START_ISO=""
notify_limit(){
  [ "${NOTIFY_ON_LIMIT:-0}" = 1 ] || return 0
  command -v notify-send >/dev/null 2>&1 || return 0
  local nid tmp="$NOTIFY_ID_FILE.tmp.$$"
  nid=$(notify-send -p -t 30000 -a "OpenCode Infinite" "OpenCode Infinite" "Limit hit — rotating the exit..." 2>/dev/null) || true
  if [ -n "$nid" ] && printf '%s' "$nid" > "$tmp" 2>/dev/null; then mv "$tmp" "$NOTIFY_ID_FILE" 2>/dev/null || rm -f "$tmp"; fi
  return 0
}
clear_notification(){ # dismiss the limit notification (GUI Stop button calls --clear-notify)
  # Atomically take the id file (mv) so a notification fired during the close
  # window writes a fresh file we don't delete; on failure restore the taken
  # id only if no newer id file appeared meanwhile.
  local taken="$NOTIFY_ID_FILE.closing.$$" id=""
  mv "$NOTIFY_ID_FILE" "$taken" 2>/dev/null || return 0
  id=$(cat "$taken" 2>/dev/null)
  case $id in ''|*[!0-9]*) rm -f "$taken"; return 0 ;; esac
  if [ ${#id} -gt 10 ] || [ "$id" -gt 4294967295 ]; then rm -f "$taken"; return 0; fi
  local closed=1
  if command -v gdbus >/dev/null 2>&1; then
    gdbus call --timeout 3 --session --dest org.freedesktop.Notifications \
      --object-path /org/freedesktop/Notifications \
      --method org.freedesktop.Notifications.CloseNotification "uint32 $id" >/dev/null 2>&1 && closed=0
  elif command -v busctl >/dev/null 2>&1; then
    busctl --user call org.freedesktop.Notifications /org/freedesktop/Notifications \
      org.freedesktop.Notifications CloseNotification u "$id" >/dev/null 2>&1 && closed=0
  fi
  if [ $closed = 0 ]; then rm -f "$taken"
  elif [ ! -e "$NOTIFY_ID_FILE" ]; then mv "$taken" "$NOTIFY_ID_FILE" 2>/dev/null || rm -f "$taken"
  else rm -f "$taken"; fi
}
retry_sleep_secs(){ # $1 = failed tries so far -> RESUME_DELAY + random jitter (retries only)
  local secs=${RESUME_DELAY:-0} jit=0
  case ${RETRY_JITTER:-10} in ''|*[!0-9]*) jit=10 ;; *) jit=$((10#${RETRY_JITTER:-10})) ;; esac
  case $secs in ''|*[!0-9]*) secs=0 ;; *) secs=$((10#$secs)) ;; esac
  if [ "${1:-0}" != 0 ] && [ "$jit" != 0 ]; then secs=$(( secs + RANDOM % (jit + 1) )); fi
  printf '%s' "$secs"
}
sleep_for_retry(){ # $1 = failed tries so far : interruptible-by-trap? plain sleep (group signals kill it)
  local s; s=$(retry_sleep_secs "$1")
  [ "$s" != 0 ] && sleep "$s"
}

rotation_cap_hit(){ # $1 = rotations so far; 0 = cap exceeded (MAX_ROTATIONS=0 means unlimited)
  local maxrot=0 count=${1:-0}
  case ${MAX_ROTATIONS:-0} in ''|*[!0-9]*) maxrot=0 ;; *) maxrot=$((10#${MAX_ROTATIONS:-0})) ;; esac
  case $count in ''|*[!0-9]*) count=0 ;; esac
  if [ "$maxrot" != 0 ] && [ "$count" -gt "$maxrot" ]; then
    warn "rotation limit reached (MAX_ROTATIONS=$maxrot) — stopping."
    log "max rotations reached limit=$maxrot"
    return 0
  fi
  return 1
}

RESUME_BIN=""; RESUME_STANDALONE=""
find_resume_bin(){ # locate a CLI that can send the continue message; sets RESUME_BIN/RESUME_STANDALONE, never OC_BIN
  RESUME_BIN=""; RESUME_STANDALONE=""
  # 1) the desktop app's own bundled CLI: it created the session and owns the
  #    same session store (a PATH binary may be a different build with a different DB).
  local cand best="" cands=()
  for cand in "$HOME"/.config/ai.opencode.desktop/cli/*/opencode-cli; do
    [ -e "$cand" ] || continue
    valid_candidate cli "$cand" || continue
    timeout 5 "$cand" --version >/dev/null 2>&1 || continue
    cands+=("$cand")
  done
  if [ ${#cands[@]} -gt 0 ]; then
    best=$(printf '%s\n' "${cands[@]}" | sort -V | tail -n 1)
    RESUME_BIN=$(resolved "$best")
    RESUME_STANDALONE=$(bin_standalone_flag "$RESUME_BIN")
    return 0
  fi
  # 2) any regular CLI (fast tiers + cache; no whole-PC scan on the limit path)
  if find_opencode; then
    RESUME_BIN=$OC_BIN
    RESUME_STANDALONE=$(bin_standalone_flag "$RESUME_BIN")
    log "desktop resume using regular CLI $RESUME_BIN (no bundled desktop CLI found)"
    return 0
  fi
  return 1
}

session_id_for_folder(){ # bin folder -> most recently active top-level session id for that folder, or empty
  local bin=$1 folder db
  folder=$(resolved "$2")
  command -v python3 >/dev/null 2>&1 || { log "session lookup skipped: python3 missing"; return 0; }
  db=$(timeout 5 "$bin" debug paths db 2>/dev/null | grep -oE '/[^[:space:]]+\.db' | tail -n 1)
  [ -n "$db" ] && [ -f "$db" ] || { log "session lookup: db not found for bin=$bin"; return 0; }
  local sid
  sid=$(timeout 10 python3 - "$db" "$folder" 2>/dev/null <<'PYEOF'
import sqlite3, sys, urllib.parse
db, folder = sys.argv[1], sys.argv[2]
try:
    con = sqlite3.connect(f"file:{urllib.parse.quote(db)}?mode=ro", uri=True)
    con.execute("PRAGMA busy_timeout=2000")
    row = con.execute(
        "SELECT id FROM session_v2 WHERE directory=? AND parent_id IS NULL AND time_archived IS NULL"
        " ORDER BY time_updated DESC, time_created DESC LIMIT 1",
        (folder,)).fetchone()
    if row:
        print(row[0])
except Exception:
    pass
PYEOF
)
  [ -n "$sid" ] || log "session lookup: no active top-level session for $folder in $db"
  printf '%s' "$sid"
}

SCAN_NEWPOS=0
scan_log_for_limit(){ # $1=pos : 0 if a fresh (post-START_ISO) limit/TLS line exists in $OC_LOG after pos.
                       # Sets SCAN_NEWPOS either way. Uses globals OC_LOG/START_ISO.
  local pos=$1 size chunk
  SCAN_NEWPOS=$pos
  [ -f "$OC_LOG" ] || return 1
  size=$(stat -c%s "$OC_LOG" 2>/dev/null || echo 0)
  case $size in ''|*[!0-9]*) return 1 ;; esac
  [ "$size" -lt "$pos" ] && pos=0
  [ "$size" -gt "$pos" ] || return 1
  chunk=$(tail -c +$((pos + 1)) "$OC_LOG" 2>/dev/null)
  SCAN_NEWPOS=$size
  printf '%s\n' "$chunk" \
    | awk -v s="$START_ISO" '/level=ERROR/ { if (!match($0, /timestamp=[^ ]+/)) next; ts=substr($0, RSTART+10, RLENGTH-10); sub(/\..*/, "", ts); if (ts < s) next; print }' \
    | grep -Eiv "$PAT_NOOP" | grep -Eiq "$PAT_LIMIT|$PAT_TLS"
}

descendants_of(){ # root pid -> descendant pids, one per line. Single /proc snapshot, in-memory BFS.
  local root=$1 d line rest state ppid pid
  local -A ppid_of=()
  for d in /proc/[0-9]*; do
    [ -r "$d/stat" ] || continue
    read -r line 2>/dev/null < "$d/stat" || continue
    pid=${line%% *}; rest=${line##*) }; read -r state ppid _ <<< "$rest"
    case $pid in ''|*[!0-9]*) continue ;; esac
    ppid_of[$pid]=$ppid
  done
  local -A seen=()
  local -a frontier=("$root")
  seen[$root]=1
  while [ ${#frontier[@]} -gt 0 ]; do
    local -a next=()
    for pid in "${!ppid_of[@]}"; do
      [ -n "${seen[$pid]:-}" ] && continue
      local parent=${ppid_of[$pid]}
      for f in "${frontier[@]}"; do
        if [ "$parent" = "$f" ]; then seen[$pid]=1; next+=("$pid"); printf '%s\n' "$pid"; break; fi
      done
    done
    frontier=("${next[@]}")
  done
}
pid_state(){ # pid -> single-letter state from /proc, empty if gone (zombies report Z)
  local line rest state ppid
  read -r line 2>/dev/null < "/proc/$1/stat" || return 0
  rest=${line##*) }; read -r state ppid _ <<< "$rest"
  printf '%s' "$state"
}
kill_app_pid(){ # pid : TERM the whole descendant tree (root first), grace, then KILL survivors
  local pid=$1 tree="" p
  case $pid in ''|*[!0-9]*) return 0 ;; esac
  [ "$pid" -gt 1 ] || return 0
  [ "$pid" != "$$" ] || return 0
  kill -0 "$pid" 2>/dev/null || return 0
  tree=$(descendants_of "$pid")
  kill -TERM "$pid" $tree 2>/dev/null
  sleep 1
  # rescan while root lives (catches forks during grace); snapshot list covers orphans already reparented
  kill -0 "$pid" 2>/dev/null && tree="$tree $(descendants_of "$pid")"
  for p in $pid $tree; do kill -KILL "$p" 2>/dev/null; done
}
wait_tree_gone(){ # pid : poll the snapshot tree (up to ~5s) until all gone (zombies count as gone)
  local pid=$1 n=0 snapshot="" p st
  case $pid in ''|*[!0-9]*) return 0 ;; esac
  [ "$pid" -gt 1 ] || return 0
  snapshot="$pid $(descendants_of "$pid")"
  while [ "$n" -lt 25 ]; do
    local alive=0
    for p in $snapshot; do
      st=$(pid_state "$p")
      [ -n "$st" ] && [ "$st" != Z ] && [ "$st" != X ] && alive=1
    done
    [ $alive = 0 ] && return 0
    if kill -0 "$pid" 2>/dev/null; then
      local fresh; fresh=$(descendants_of "$pid")
      for p in $fresh; do case " $snapshot " in *" $p "*) ;; *) snapshot="$snapshot $p" ;; esac; done
    fi
    sleep 0.2; n=$((n+1))
  done
  kill_app_pid "$pid"
  sleep 0.5
  local alive=0
  for p in $snapshot; do st=$(pid_state "$p"); [ -n "$st" ] && [ "$st" != Z ] && [ "$st" != X ] && alive=1; done
  [ $alive = 1 ] && log "wait_tree_gone: pid $pid tree still alive after KILL"
  return 0
}

scan_log_for_gpu_crash(){ # $1=pos : 0 if a fresh GPU-crash line exists in $OC_LOG after pos
  local pos=$1 size chunk
  [ -f "$OC_LOG" ] || return 1
  size=$(stat -c%s "$OC_LOG" 2>/dev/null || echo 0)
  case $size in ''|*[!0-9]*) return 1 ;; esac
  [ "$size" -lt "$pos" ] && pos=0
  [ "$size" -gt "$pos" ] || return 1
  chunk=$(tail -c +$((pos + 1)) "$OC_LOG" 2>/dev/null)
  printf '%s\n' "$chunk" | grep -Eiq "$PAT_GPU"
}

watch_log(){
  local pos=$1 seen_pid=""
  while sleep "${WATCH_INTERVAL:-2}"; do
    kill -0 "$$" 2>/dev/null || exit 0          # launcher (parent) is gone: don't linger
    if [ -s "$OC_PID_FILE" ]; then local _p; _p=$(cat "$OC_PID_FILE" 2>/dev/null || true); [ -n "$_p" ] && seen_pid=$_p
    elif [ -n "$seen_pid" ]; then exit 0; fi    # app pid was recorded, then cleared: session over
    [ -f "$OC_LOG" ] || continue
    if scan_log_for_limit "$pos"; then
      pos=$SCAN_NEWPOS
      : > "$LIMIT_FLAG"
      local pid=$seen_pid
      [ -n "$pid" ] || pid=$(cat "$OC_PID_FILE" 2>/dev/null || true)
      kill_app_pid "$pid"
      log "watcher: limit line found, stopped opencode pid=${pid:-none}"
      exit 0
    fi
    pos=$SCAN_NEWPOS
  done
}

# ---------------------------------------------------------------- session
resume_chat(){ # folder [bin] [session_id] : send RESUME_MSG to that session (or the folder's newest)
  local folder=$1 bin=${2:-$OC_BIN} sid=${3:-}
  case $sid in ses_[A-Za-z0-9_-]*) ;; *) sid="" ;; esac
  local out="$STATE_DIR/resume.out" errf="$STATE_DIR/resume.err" rc
  local extra=() auto=() cont=(-c)
  [ -n "${RESUME_STANDALONE:-}" ] && extra=("$RESUME_STANDALONE")
  [ "$RESUME_AUTO" = 1 ] && auto=(--auto)
  [ -n "$sid" ] && cont=(-s "$sid")
  local msg=${RESUME_MSG:-continue}
  local dlog="$DATA_DIR/log/opencode.log" pre=0 saved_oclog=$OC_LOG saved_start=$START_ISO
  [ -f "$dlog" ] && pre=$(stat -c%s "$dlog" 2>/dev/null || echo 0)
  case $pre in ''|*[!0-9]*) pre=0 ;; esac
  START_ISO=$(date -u +%Y-%m-%dT%H:%M:%S)
  apply_proxy_env
  log "resume: bin=$bin session=${sid:-last-of-folder} msg=$msg standalone=${RESUME_STANDALONE:-no} auto=${auto[*]:-no}"
  # Backgrounded under its own session + `wait` (interruptible by traps, unlike a
  # foreground external): Stop/Ctrl-C during a resume kills the whole group via
  # _close_cleanup instead of orphaning `timeout` for up to RESUME_TIMEOUT.
  local fg_flag=()
  timeout 5 timeout --foreground 0 true 2>/dev/null && fg_flag=(--foreground)
  if command -v setsid >/dev/null 2>&1; then
    ( cd "$folder" && exec setsid timeout -k 5 "${fg_flag[@]}" "$RESUME_TIMEOUT" "$bin" run "${extra[@]}" "${auto[@]}" "${cont[@]}" "$msg" ) >"$out" 2>"$errf" </dev/null &
  else
    ( cd "$folder" && exec timeout -k 5 "$RESUME_TIMEOUT" "$bin" run "${extra[@]}" "${auto[@]}" "${cont[@]}" "$msg" ) >"$out" 2>"$errf" </dev/null &
  fi
  RESUME_PID=$!
  wait "$RESUME_PID"; rc=$?
  RESUME_PID=""
  log "resume exit rc=$rc bin=$bin"
  OC_LOG=$dlog
  local limited=1
  grep -Eiv "$PAT_NOOP" "$out" "$errf" 2>/dev/null | grep -Eiq "$PAT_LIMIT|$PAT_TLS" && limited=0
  [ $limited = 1 ] && scan_log_for_limit "$pre" && limited=0
  OC_LOG=$saved_oclog; START_ISO=$saved_start
  [ $limited = 0 ] && return 2
  [ "$rc" = 124 ] || [ "$rc" = 137 ] && return 124   # 137 = timeout -k SIGKILLed a stuck resume
  return "$rc"
}

WATCHER_PID=""
SESSION_RAN=0
_SUPPRESS_CLOSE_CLEANUP=0
declare -a _TERM_TRAPS=() _INT_TRAPS=() _HUP_TRAPS=()
_install_close_traps(){
  _TERM_TRAPS+=("$(trap -p TERM)"); _INT_TRAPS+=("$(trap -p INT)"); _HUP_TRAPS+=("$(trap -p HUP)")
  trap '_close_cleanup; exit 143' TERM
  trap '_close_cleanup; exit 130' INT
  trap '_close_cleanup; exit 129' HUP
}
_restore_close_traps(){
  local n=${#_TERM_TRAPS[@]} t i h
  [ "$n" -gt 0 ] || return 0
  t=${_TERM_TRAPS[n-1]:-}; i=${_INT_TRAPS[n-1]:-}; h=${_HUP_TRAPS[n-1]:-}
  unset '_TERM_TRAPS[n-1]' '_INT_TRAPS[n-1]' '_HUP_TRAPS[n-1]'
  trap - TERM INT HUP
  [ -n "$t" ] && eval "$t"
  [ -n "$i" ] && eval "$i"
  [ -n "$h" ] && eval "$h"
  return 0
}
RESUME_PID=""
_close_cleanup(){ # a closed session starts the next launch with a fresh launcher.log
  if [ -n "${WATCHER_PID:-}" ]; then kill "$WATCHER_PID" 2>/dev/null; wait "$WATCHER_PID" 2>/dev/null; WATCHER_PID=""; fi
  if [ -n "${RESUME_PID:-}" ]; then kill -TERM -- "-$RESUME_PID" 2>/dev/null || kill "$RESUME_PID" 2>/dev/null; RESUME_PID=""; fi
  clear_notification
  rm -f "$STATE_DIR"/.launcher-log-trim.* "$LOG".trim.* 2>/dev/null
  [ "${CLEAR_LOG_ON_CLOSE:-1}" = 1 ] && rm -f "$LOG" 2>/dev/null
  return 0
}
session(){
  SESSION_RAN=1
  _install_close_traps
  session_impl "$@"; local rc=$?
  [ "$_SUPPRESS_CLOSE_CLEANUP" = 1 ] || _close_cleanup
  _restore_close_traps
  return $rc
}
session_desktop(){
  SESSION_RAN=1
  _install_close_traps
  session_desktop_impl "$@"; local rc=$?
  [ "$_SUPPRESS_CLOSE_CLEANUP" = 1 ] || _close_cleanup
  _restore_close_traps
  return $rc
}

session_impl(){
  local folder=$1; shift
  [ -d "$folder" ] || { err "folder not found: $folder"; return 1; }
  if [ "$OC_TARGET" = DESKTOP ]; then session_desktop "$folder" "$@"; return $?; fi
  find_opencode 1 || { err "opencode was not found, even after a whole-PC scan. Install it, set CLI_BIN in Settings (App), or run --rescan."; return 1; }
  oc_standalone_supported && STANDALONE=(--standalone) || STANDALONE=()
  [ "$WATCH" = 1 ] || { [ -n "${MAX_ROTATIONS:-0}" ] && [ "${MAX_ROTATIONS:-0}" != 0 ] && warn "MAX_ROTATIONS has no effect while WATCH is off (no limit watcher)."; }
  printf '%s' "$folder" > "$LAST_FOLDER" 2>/dev/null || true
  local rc r wpid cont="" rotations=0 pos=0 exited_pid="" prepaid=0
  local -a cli_extra=()
  [ -n "${CLI_FLAGS:-}" ] && read -r -a cli_extra <<< "$CLI_FLAGS"
  while :; do
    rm -f "$LIMIT_FLAG"
    : > "$OC_PID_FILE"
    START_ISO=$(date -u +%Y-%m-%dT%H:%M:%S)
    if [ "$WATCH" = 1 ]; then
      pos=0; [ -f "$OC_LOG" ] && pos=$(stat -c%s "$OC_LOG")
      watch_log "$pos" & wpid=$!; WATCHER_PID=$wpid
    else
      wpid=""
    fi
    apply_proxy_env
    log "opencode start folder=$folder egress=$EGRESS route=$(redact_creds "${ROUTE_URL:-direct}")"
    ( cd "$folder" && printf '%s' "$BASHPID" > "$OC_PID_FILE" && exec "$OC_BIN" "${STANDALONE[@]}" "${cli_extra[@]}" ${cont:+--continue} "$@" )
    rc=$?
    [ -n "$wpid" ] && kill "$wpid" 2>/dev/null; wait "$wpid" 2>/dev/null; wpid=""; WATCHER_PID=""
    [ "$WATCH" = 1 ] && [ ! -f "$LIMIT_FLAG" ] && scan_log_for_limit "$pos" && : > "$LIMIT_FLAG"
    exited_pid=$(cat "$OC_PID_FILE" 2>/dev/null || true)
    : > "$OC_PID_FILE"
    log "opencode exit rc=$rc"

    if [ -f "$LIMIT_FLAG" ]; then
      rm -f "$LIMIT_FLAG"
      [ "$EGRESS" = NONE ] && { notify_limit; warn "limit hit on a direct connection. Pick an egress to rotate."; return 1; }
      if [ "$prepaid" = 1 ]; then prepaid=0; else rotations=$((rotations+1)); fi
      if rotation_cap_hit "$rotations"; then return 1; fi
      notify_limit
      warn "limit hit — rotating the exit and resuming the chat..."
      wait_tree_gone "$exited_pid"
      egress_new || return 1
      sleep_for_retry 0
      RESUME_STANDALONE=""; [ ${#STANDALONE[@]} -gt 0 ] && RESUME_STANDALONE=--standalone
      resume_chat "$folder" "$OC_BIN" "$(session_id_for_folder "$OC_BIN" "$folder")"; r=$?
      clear_notification
      if [ "$r" = 2 ] || [ "$r" = 124 ]; then
        while :; do
          rotations=$((rotations+1)); prepaid=1   # next rotation is already counted; don't recount at its limit hit
          if rotation_cap_hit "$rotations"; then return 1; fi
          if [ "${KEEP_RETRYING:-0}" != 1 ]; then
            warn "the new route is limited or silent too; rotating again."
            break
          fi
          warn "the new route is limited or silent too — keep trying until it clears..."
          egress_new || return 1
          sleep_for_retry 1
          resume_chat "$folder" "$OC_BIN" "$(session_id_for_folder "$OC_BIN" "$folder")"; r=$?
          clear_notification
          [ "$r" = 2 ] || [ "$r" = 124 ] || break
        done
        cont=1; continue
      fi
      [ "$r" = 0 ] || warn "resume exited $r; opening the chat anyway."
      cont=1
      continue
    fi
    case $rc in 0|130|143) return 0;; esac
    warn "OpenCode exited with code $rc."
    return "$rc"
  done
}

session_desktop_impl(){
  local folder=$1; shift
  resolve_target || { err "opencode-desktop was not found, even after a whole-PC scan. Set DESKTOP_BIN in Settings (App) or run --rescan."; return 1; }
  [ "$WATCH" = 1 ] || { [ -n "${MAX_ROTATIONS:-0}" ] && [ "${MAX_ROTATIONS:-0}" != 0 ] && warn "MAX_ROTATIONS has no effect while WATCH is off (no limit watcher)."; }
  printf '%s' "$folder" > "$LAST_FOLDER" 2>/dev/null || true
  local rc wpid saved_log=$OC_LOG rotations=0 pos=0 exited_pid="" gpu_retries=0
  local -a desktop_extra=()
  [ -n "${DESKTOP_FLAGS:-}" ] && read -r -a desktop_extra <<< "$DESKTOP_FLAGS"
  [ -n "$DESKTOP_LOG" ] && OC_LOG=$DESKTOP_LOG
  while :; do
    rm -f "$LIMIT_FLAG"
    : > "$OC_PID_FILE"
    START_ISO=$(date -u +%Y-%m-%dT%H:%M:%S)
    if [ "$WATCH" = 1 ]; then
      pos=0; [ -f "$OC_LOG" ] && pos=$(stat -c%s "$OC_LOG")
      watch_log "$pos" & wpid=$!; WATCHER_PID=$wpid
    else
      wpid=""
    fi
    apply_proxy_env
    log "desktop start folder=$folder egress=$EGRESS route=$(redact_creds "${ROUTE_URL:-direct}")"
    ( cd "$folder" && printf '%s' "$BASHPID" > "$OC_PID_FILE" && exec "${TARGET_CMD[@]}" "${desktop_extra[@]}" "$@" )
    rc=$?
    [ -n "$wpid" ] && kill "$wpid" 2>/dev/null; wait "$wpid" 2>/dev/null; wpid=""; WATCHER_PID=""
    [ "$WATCH" = 1 ] && [ ! -f "$LIMIT_FLAG" ] && scan_log_for_limit "$pos" && : > "$LIMIT_FLAG"
    exited_pid=$(cat "$OC_PID_FILE" 2>/dev/null || true)
    : > "$OC_PID_FILE"
    log "desktop exit rc=$rc"

    if [ -f "$LIMIT_FLAG" ]; then
      rm -f "$LIMIT_FLAG"
      OC_LOG=$saved_log
      [ "$EGRESS" = NONE ] && { notify_limit; warn "limit hit on a direct connection. Pick an egress to rotate."; return 1; }
      rotations=$((rotations+1))
      if rotation_cap_hit "$rotations"; then clear_notification; return 1; fi
      notify_limit
      # Rotate, send "continue" through a CLI (same shared session store the
      # desktop app uses), and only then reopen — so nobody has to be there
      # to type it. A still-limited/silent resume rotates again instead of
      # reopening an idle app.
      local r=0 have_resume=0 resume_tries=0 sid="" tries_cap=3
      case ${RESUME_MAX_TRIES:-3} in ''|*[!0-9]*) tries_cap=3 ;; *) tries_cap=$((10#${RESUME_MAX_TRIES:-3})) ;; esac
      find_resume_bin && have_resume=1
      wait_tree_gone "$exited_pid"
      while :; do
        warn "limit hit — rotating the exit and resuming the chat..."
        if ! egress_new; then
          [ "$have_resume" = 1 ] && return 1
          warn "rotation failed and no CLI to resume with — reopening the desktop app anyway."
          break
        fi
        if [ "$have_resume" != 1 ]; then
          warn "no CLI found to send the continue message — reopening the desktop app anyway."
          log "desktop resume skipped: no cli found"
          break
        fi
        sleep_for_retry "$resume_tries"
        sid=$(session_id_for_folder "$RESUME_BIN" "$folder")
        resume_chat "$folder" "$RESUME_BIN" "$sid"; r=$?
        if [ "$r" = 2 ] || [ "$r" = 124 ]; then
          rotations=$((rotations+1)); resume_tries=$((resume_tries+1))
          if rotation_cap_hit "$rotations"; then clear_notification; return 1; fi
          if [ "$tries_cap" != 0 ] && [ "$resume_tries" -ge "$tries_cap" ]; then
            if [ "${KEEP_RETRYING:-0}" = 1 ]; then
              warn "still limited after $resume_tries resumes — keep trying until it clears..."
              continue
            fi
            warn "still limited after $resume_tries resumes — reopening the desktop app anyway."
            break
          fi
          warn "the new route is limited or silent too; rotating again."
          continue
        fi
        [ "$r" = 0 ] || warn "resume exited $r; opening the desktop app anyway."
        break
      done
      clear_notification
      [ -n "$DESKTOP_LOG" ] && OC_LOG=$DESKTOP_LOG
      continue
    fi
    OC_LOG=$saved_log
    # GPU renderer crash (clean user close has rc 0/130/143 and no GPU lines):
    # retry once with software rendering instead of dying silently.
    if [ "$rc" != 0 ] && [ "$rc" != 130 ] && [ "$rc" != 143 ] && [ -n "${DESKTOP_LOG:-$OC_LOG}" ] && scan_log_for_gpu_crash "$pos"; then
      gpu_retries=$((gpu_retries+1))
      if [ "$gpu_retries" -le 2 ]; then
        warn "desktop crashed (GPU) rc=$rc — retrying with software rendering..."
        log "desktop gpu crash rc=$rc retry=$gpu_retries folder=$folder"
        desktop_extra+=(--disable-gpu --disable-gpu-compositing --in-process-gpu --no-sandbox)
        continue
      fi
      warn "desktop keeps crashing in the GPU process (rc=$rc). Try: Settings -> App -> DESKTOP_FLAGS=--disable-gpu --disable-gpu-compositing --in-process-gpu --no-sandbox, then restart. See ~/.config/ai.opencode.desktop/logs/"
      log "desktop gpu crash: giving up after $gpu_retries retries rc=$rc"
    fi
    case $rc in 0|130|143) return 0;; esac
    warn "OpenCode Desktop exited with code $rc."
    return "$rc"
  done
}

after_close(){
  _install_close_traps
  after_close_impl "$@"; local rc=$?
  _restore_close_traps
  return $rc
}
after_close_impl(){
  local folder=$1 k
  [ "$ON_CLOSE" = quit ] && return 1
  if [ "$ON_CLOSE" = resume ]; then
    egress_new || return 1
    session "$folder"; return $?
  fi
  warn "OpenCode closed. r = new IP and resume   q = quit"
  IFS= read -rsn1 k 2>/dev/null || return 1
  [[ ${k,,} == r ]] || return 1
  egress_new || return 1
  session "$folder"
}

# ---------------------------------------------------------------- screens
show_val(){
  local i=$1 v
  v=${!KEY[i]}
  case ${TYPE[i]} in
    bool) [ "$v" = 1 ] && printf 'on' || printf 'off';;
    *) [ -n "$v" ] && printf '%s' "$v" || printf '(empty)';;
  esac
}
valid_val(){
  local i=$1 v=$2 lo hi x; local -a o
  case ${TYPE[i]} in
    bool) [[ $v == 0 || $v == 1 ]];;
    num) IFS=: read -r lo hi <<< "${OPT[i]}"; [[ $v =~ ^[0-9]+$ ]] && [ "$v" -ge "$lo" ] && [ "$v" -le "$hi" ];;
    enum) IFS=, read -ra o <<< "${OPT[i]}"; for x in "${o[@]}"; do [ "$x" = "$v" ] && return 0; done; return 1;;
    key) [[ $v =~ ^[A-Za-z]$ ]];;
    *) return 0;;
  esac
}
edit_setting(){
  local i=$1
  local k=${KEY[i]} v o n=0 j x cur
  v=${!k}
  case ${TYPE[i]} in
    bool) cfg_set "$k" $(( 1 - v ));;
    enum) IFS=, read -ra o <<< "${OPT[i]}"; local -a arr=("${o[@]}"); n=${#arr[@]}
          for ((j=0; j<n; j++)); do [ "${arr[j]}" = "$v" ] && x=${arr[$(( (j+1)%n ))]}; done
          cfg_set "$k" "${x:-${arr[0]}}";;
    *) ask "${KEY[i]}" "$v" || return 0
       [ "${ANSWER}" = - ] && ANSWER=""
       [ "$k" = TARGET_COUNTRY ] && ANSWER=${ANSWER^^}
       if valid_val "$i" "$ANSWER"; then cfg_set "$k" "$ANSWER"; else err "not allowed: ${OPT[i]:-any text}"; pause; fi;;
  esac
  load_cfg
}

settings_menu(){
  local -a groups=(App Connection Tor Proxies Rotation Watcher Logs)
  local g i n idx
  while :; do
    menu_reset
    for g in "${groups[@]}"; do menu_item "$g" "" "Settings for $g."; done
    menu_item "Back" "" "Return to the menu."
    menu "Settings"
    [ "$MRES" -ge 0 ] && [ "$MRES" -lt ${#groups[@]} ] || return 0
    g=${groups[MRES]}
    while :; do
      menu_reset; idx=()
      for i in "${!KEY[@]}"; do
        [ "${GRP[i]}" = "$g" ] || continue
        idx+=("$i"); menu_item "${KEY[i]}" "$(show_val "$i")" "${HELP[i]}"
      done
      menu_item "Back" "" "Return to Settings."
      menu "$g"
      local n2=${#idx[@]}
      [ "$MRES" -ge 0 ] && [ "$MRES" -lt "$n2" ] || break
      edit_setting "${idx[MRES]}"
    done
  done
}

pick_egress(){
  local -a opts=(WARP TOR PROXY NONE)
  local i
  menu_reset
  for i in "${opts[@]}"; do menu_item "$i" "$([ "$i" = "$EGRESS" ] && echo current)" "Use $i for this run."; done
  menu_item "Cancel" "" "Go back."
  menu "Route for this run"
  [ "$MRES" -ge 0 ] && [ "$MRES" -lt 4 ] || return 1
  EGRESS=${opts[MRES]}
}

route_status(){
  local m st ip
  printf '%sOpenCode Infinite %s%s\n' "$C_B" "$VERSION" "$C_0"
  printf 'config: %s\n' "$CONF"
  if [ "$OC_TARGET" = DESKTOP ]; then
    if find_desktop 1; then st=${DESKTOP_CMD[*]}; else st="not found (set DESKTOP_BIN in Settings (App), or run --rescan)"; fi
    printf 'app:    DESKTOP — %s\n' "$st"
  else
    if find_opencode 1; then st=$OC_BIN; else st="not found (set CLI_BIN in Settings (App), or run --rescan)"; fi
    printf 'app:    CLI — %s\n' "$st"
  fi
  for m in WARP TOR PROXY NONE; do
    if egress_installed "$m"; then st=installed; else st="not installed"; fi
    printf '  %-6s %s\n' "$m" "$st"
  done
  ip=$(route_ip)
  printf 'current exit: %s\n' "${ip:-unknown}"
}

launch_flow(){
  local folder
  ask "Folder to work in" "$PWD" || return 0
  folder=$ANSWER
  [ -d "$folder" ] || { err "not a folder: $folder"; pause; return 0; }
  [ "$OC_EGRESS_DEFAULT" = ASK ] && { pick_egress || return 0; } || EGRESS=$OC_EGRESS_DEFAULT
  if [ "$EGRESS" != NONE ]; then
    egress_new || { err "no route came up."; pause; return 0; }
  fi
  _SUPPRESS_CLOSE_CLEANUP=1
  session "$folder"; local rc=$?
  if [ $rc = 0 ]; then after_close "$folder"; rc=$?; fi
  _SUPPRESS_CLOSE_CLEANUP=0
  _close_cleanup
  return $rc
}

auto_run(){
  resolve_target || { err "the OpenCode $(target_label) app was not found."; return 1; }
  local m first=""
  case $OC_EGRESS_DEFAULT in
    ASK) for m in WARP TOR PROXY; do egress_installed "$m" && { first=$m; break; }; done; first=${first:-NONE};;
    *) first=$OC_EGRESS_DEFAULT;;
  esac
  EGRESS=$first
  [ "$EGRESS" != NONE ] && { egress_new || return 1; }
  local folder=""
  if [ -n "${DEFAULT_FOLDER:-}" ] && [ -d "$DEFAULT_FOLDER" ]; then folder=$DEFAULT_FOLDER
  else folder=$(cat "$LAST_FOLDER" 2>/dev/null || true); [ -d "$folder" ] || folder=$HOME; fi
  session "$folder"
}

install_commands(){
  find_opencode 1 || true
  find_desktop 1 || true
  if [ -z "$OC_BIN" ] && [ ${#DESKTOP_CMD[@]} -eq 0 ]; then
    err "neither opencode (CLI) nor opencode-desktop was found, even after a whole-PC scan."; return 1
  fi
  mkdir -p "$BIN_DIR" "$STATE_DIR/app"
  cp -f "$SELF" "$STATE_DIR/app/opencode-infinite.sh"
  chmod +x "$STATE_DIR/app/opencode-infinite.sh"
  local app="$STATE_DIR/app/opencode-infinite.sh" p
  printf '#!/usr/bin/env bash\nexec bash "%s" "$@"\n' "$app" > "$BIN_DIR/opencodeinf"
  [ -n "$OC_BIN" ] && printf '#!/usr/bin/env bash\nexec %q "$@"\n' "$OC_BIN" > "$BIN_DIR/opencodeoc"
  printf '#!/usr/bin/env bash\nexec bash "%s" --desktop -- "$@"\n' "$app" > "$BIN_DIR/opencodedesk"
  for p in warp tor proxy; do
    printf '#!/usr/bin/env bash\nexec bash "%s" --preset %s -- "$@"\n' "$app" "$p" > "$BIN_DIR/opencode-$p"
  done
  chmod +x "$BIN_DIR/opencodeinf" "$BIN_DIR/opencodedesk" "$BIN_DIR"/opencode-{warp,tor,proxy}
  [ -n "$OC_BIN" ] && chmod +x "$BIN_DIR/opencodeoc"
  case ":$PATH:" in *":$BIN_DIR:"*) ;; *)
    grep -q 'opencode-infinite' "$HOME/.bashrc" 2>/dev/null || printf 'export PATH="$HOME/.local/bin:$PATH"  # opencode-infinite\n' >> "$HOME/.bashrc";;
  esac
  ok "installed: opencodeinf, opencodedesk, opencode-warp/tor/proxy${OC_BIN:+, opencodeoc} in $BIN_DIR"
  cfg_set SETUP_DONE 1
}

uninstall_commands(){
  confirm "Remove the opencode-infinite commands from $BIN_DIR?" || return 0
  rm -f "$BIN_DIR/opencodeinf" "$BIN_DIR/opencodeoc" "$BIN_DIR/opencodedesk" "$BIN_DIR/opencode-warp" "$BIN_DIR/opencode-tor" "$BIN_DIR/opencode-proxy"
  sed -i '/# opencode-infinite/d' "$HOME/.bashrc" 2>/dev/null || true
  ok "commands removed. opencode itself was not touched."
}

home(){
  local a
  while :; do
    menu_reset
    menu_item "Auto (last folder, new IP, start)" "" "Rotate on the fastest installed route, then open the last folder."
    menu_item "Launch (choose folder and route)" "" "Pick a folder and an egress for this run."
    menu_item "New IP (test only)" "" "Rotate the route and print the new exit address."
    menu_item "Status" "" "Which routes are installed, and the current exit."
    menu_item "App target: $OC_TARGET" "" "Switch between the OpenCode CLI and the desktop app."
    menu_item "Settings" "" "View and change the launcher options."
    menu_item "Install WARP" "$(command -v warp-cli >/dev/null 2>&1 && echo installed || echo not installed)" "Install Cloudflare WARP for this distro."
    menu_item "Install commands" "$([ -x "$BIN_DIR/opencodeinf" ] && echo installed || echo not installed)" "Write opencodeinf and friends into ~/.local/bin."
    menu_item "Exit" "" "Close the launcher."
    menu "OpenCode Infinite $VERSION"
    case $MRES in
      0) auto_run; pause;;
      1) launch_flow;;
      2) if [ "$EGRESS" = NONE ] || [ -z "$EGRESS" ]; then EGRESS=$OC_EGRESS_DEFAULT; [ "$EGRESS" = ASK ] && EGRESS=PROXY; fi
         if egress_new; then ok "new exit: $(route_ip)"; else err "rotation failed."; fi; pause;;
      3) route_status; pause;;
      4) if [ "$OC_TARGET" = DESKTOP ]; then cfg_set OC_TARGET CLI; else cfg_set OC_TARGET DESKTOP; fi
         load_cfg; ok "app target: $OC_TARGET"; pause;;
      5) settings_menu;;
      6) install_warp; pause;;
      7) install_commands; pause;;
      *) return 0;;
    esac
  done
}

cleanup(){
  restore_tty
  [ -t 1 ] && printf '\033[?25h'
  # Only a process that actually ran a session may tear down session children:
  # short-lived invocations (--status, --settings-json, --clear-notify) share
  # the pidfiles and must never kill a live session's app or Tor.
  if [ "${SESSION_RAN:-0}" = 1 ]; then
    [ -n "${WATCHER_PID:-}" ] && kill "$WATCHER_PID" 2>/dev/null
    [ -n "${RESUME_PID:-}" ] && { kill -TERM -- "-$RESUME_PID" 2>/dev/null || kill "$RESUME_PID" 2>/dev/null; }
    [ -s "$OC_PID_FILE" ] && { local p; p=$(cat "$OC_PID_FILE" 2>/dev/null || true); case $p in ''|*[!0-9]*) ;; *) kill_app_pid "$p" ;; esac; }
    tor_stop 2>/dev/null || true
    rm -f "$PID_DIR/privoxy.pid"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# ---------------------------------------------------------------- entry
ensure_terminal(){ # 0 = already a tty, 2 = relaunched in a terminal, 1 = cannot
  [ -t 0 ] && return 0
  [ -n "${OCI_IN_TERM:-}" ] && return 1
  [ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ] || return 1
  local -a c
  if command -v konsole >/dev/null 2>&1; then c=(konsole -e bash "$SELF" "${ARGS[@]}")
  elif command -v gnome-terminal >/dev/null 2>&1; then c=(gnome-terminal -- bash "$SELF" "${ARGS[@]}")
  elif command -v xfce4-terminal >/dev/null 2>&1; then c=(xfce4-terminal -x bash "$SELF" "${ARGS[@]}")
  elif command -v x-terminal-emulator >/dev/null 2>&1; then c=(x-terminal-emulator -e bash "$SELF" "${ARGS[@]}")
  elif command -v alacritty >/dev/null 2>&1; then c=(alacritty -e bash "$SELF" "${ARGS[@]}")
  elif command -v kitty >/dev/null 2>&1; then c=(kitty bash "$SELF" "${ARGS[@]}")
  elif command -v xterm >/dev/null 2>&1; then c=(xterm -e bash "$SELF" "${ARGS[@]}")
  else return 1; fi
  OCI_IN_TERM=1 nohup "${c[@]}" >/dev/null 2>&1 &
  return 2
}

json_esc(){
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\r'/}
  s=${s//$'\n'/\\n}
  s=${s//$'\t'/\\t}
  printf '%s' "$s"
}

settings_json(){
  local i first=1
  printf '['
  for i in "${!KEY[@]}"; do
    [ "$first" = 1 ] || printf ','
    first=0
    printf '{"key":"%s","group":"%s","type":"%s","value":"%s","help":"%s","opts":"%s"}' \
      "$(json_esc "${KEY[i]}")" "$(json_esc "${GRP[i]}")" "$(json_esc "${TYPE[i]}")" \
      "$(json_esc "${!KEY[i]}")" "$(json_esc "${HELP[i]}")" "$(json_esc "${OPT[i]}")"
  done
  printf ']\n'
}

print_help(){
cat <<EOF
OpenCode Infinite $VERSION (Linux)

  opencode-infinite.sh                 interactive launcher
  opencode-infinite.sh --auto          last folder, new IP, start, no questions
  opencode-infinite.sh --status        installed routes and current exit
  opencode-infinite.sh --install-warp  install Cloudflare WARP for this distro (apt/dnf/pacman/zypper)
  opencode-infinite.sh --install       write opencodeinf/opencodeoc/opencode-* to ~/.local/bin
  opencode-infinite.sh --preset NAME   start on WARP, TOR, PROXY or NONE (NAME = warp|tor|proxy|none)
  opencode-infinite.sh --run [args]    open OpenCode on the configured/default route
  opencode-infinite.sh --cli           force the terminal CLI for this run
  opencode-infinite.sh --desktop       force the desktop app for this run
  opencode-infinite.sh --new-ip        rotate before starting
  opencode-infinite.sh --rotate        rotate now on the default (or --preset) route and exit
  opencode-infinite.sh --settings-json print the settings schema and current values as JSON
  opencode-infinite.sh --rescan        force a fresh whole-PC scan for the CLI and desktop, print both paths, cache them
  opencode-infinite.sh --desktop-test  launch the desktop briefly and report whether it survives (GPU/crash diagnosis)
  opencode-infinite.sh --clear-notify  dismiss the limit notification (used by the GUI Stop button)
  opencode-infinite.sh --version       print the version
  opencode-infinite.sh --help          this text

Config: $CONF
Log:    $LOG
EOF
}

main(){
  local opt_help=0 opt_auto=0 opt_status=0 opt_install=0 opt_warp=0 preset="" want_new_ip=0 run_mode=0 opt_target=""
  local opt_json=0 opt_version=0 opt_rotate=0 opt_rescan=0 opt_clear_notify=0 opt_desktop_test=0
  local -a run_args=()
  while [ $# -gt 0 ]; do
    case $1 in
      -h|--help) opt_help=1;;
      --auto) opt_auto=1;;
      --status) opt_status=1;;
      --install-warp) opt_warp=1;;
      --install) opt_install=1;;
      --preset) preset=${2:-}; shift;;
      --warp) preset=WARP;; --tor) preset=TOR;; --proxy) preset=PROXY;;
      --cli) opt_target=CLI;;
      --desktop) opt_target=DESKTOP;;
      --run) run_mode=1; shift; run_args=("$@"); break;;
      --new-ip) want_new_ip=1;;
      --rotate) opt_rotate=1;;
      --settings-json) opt_json=1;;
      --rescan) opt_rescan=1;;
      --desktop-test) opt_desktop_test=1;;
      --clear-notify) opt_clear_notify=1;;
      --version) opt_version=1;;
      --) shift; run_args=("$@"); break;;
      -*) err "unknown option: $1 (try --help)"; exit 2;;
      *) run_args+=("$1");;
    esac
    shift
  done

  load_cfg
  [ "$opt_clear_notify" = 1 ] && { trap - EXIT; clear_notification; exit 0; }
  [ -n "$opt_target" ] && OC_TARGET=$opt_target
  EGRESS=$OC_EGRESS_DEFAULT; [ "$EGRESS" = ASK ] && EGRESS=NONE
  find_opencode || true
  save_tty

  [ "$opt_version" = 1 ] && { printf 'OpenCode Infinite %s\n' "$VERSION"; exit 0; }
  [ "$opt_json" = 1 ] && { settings_json; exit 0; }
  [ "$opt_help" = 1 ] && { print_help; exit 0; }
  if [ "$opt_rescan" = 1 ]; then
    RESCAN=1; rm -f "$DETECT_CACHE"; OC_BIN=""; DESKTOP_CMD=()
    rc=0
    if find_opencode 1; then printf 'cli: %s\n' "$OC_BIN"; else printf 'cli: not found\n'; rc=1; fi
    if find_desktop 1; then printf 'desktop: %s\n' "${DESKTOP_CMD[*]}"; else printf 'desktop: not found\n'; rc=1; fi
    exit $rc
  fi
  if [ "$opt_desktop_test" = 1 ]; then
    OC_TARGET=DESKTOP
    resolve_target || { err "opencode-desktop not found (set DESKTOP_BIN or run --rescan)."; exit 1; }
    printf 'desktop cmd: %s\n' "${TARGET_CMD[*]}"
    local -a test_flags=()
    [ -n "${DESKTOP_FLAGS:-}" ] && read -r -a test_flags <<< "$DESKTOP_FLAGS"
    printf 'launching for up to 10s with flags: %s\n' "${test_flags[*]:-(none)}"
    local tlog; tlog=$(mktemp /tmp/opencode-desktop-test.XXXXXX)
    timeout -k 2 10 "${TARGET_CMD[@]}" "${test_flags[@]}" >"$tlog" 2>&1 &
    local tpid=$! waited=0 alive=1
    while [ $waited -lt 50 ]; do
      kill -0 "$tpid" 2>/dev/null || { alive=0; break; }
      sleep 0.2; waited=$((waited+1))
    done
    if [ $alive = 1 ]; then
      kill "$tpid" 2>/dev/null; sleep 1; kill -9 "$tpid" 2>/dev/null
      printf 'result: desktop SURVIVED 10s (still running when stopped)\n'
    else
      wait "$tpid"; local trc=$?
      printf 'result: desktop exited early rc=%s (waited %s x 0.2s)\n' "$trc" "$waited"
    fi
    if grep -Eiq "$PAT_GPU" "$tlog"; then
      printf 'diagnosis: GPU/renderer crash. Retry with:\n  --ozone-platform=x11 --disable-gpu --disable-gpu-compositing --in-process-gpu --no-sandbox\n(as DESKTOP_FLAGS in Settings -> App, or append to this command)\n'
    elif [ $alive = 1 ]; then printf 'diagnosis: OK — desktop launches and stays up.\n'
    else printf 'diagnosis: exited without GPU errors — may be single-instance handoff (another instance already running) or a clean quit. Close other instances and retry.\n'; fi
    printf -- '--- last 40 lines of stderr ---\n'; tail -n 40 "$tlog"
    rm -f "$tlog"
    exit 0
  fi
  [ "$opt_status" = 1 ] && { route_status; exit 0; }
  [ "$opt_install" = 1 ] && { install_commands; exit $?; }
  [ "$opt_warp" = 1 ] && { install_warp; exit $?; }

  if [ "$opt_rotate" = 1 ]; then
    if [ -n "$preset" ]; then EGRESS=${preset^^}; fi
    if [ "$EGRESS" = ASK ] || [ -z "$EGRESS" ]; then
      for m in WARP TOR PROXY; do egress_installed "$m" && { EGRESS=$m; break; }; done
    fi
    case $EGRESS in WARP|TOR|PROXY) ;; *) err "no egress to rotate (use --preset warp|tor|proxy)."; exit 1;; esac
    egress_up || { err "$EGRESS did not come up."; exit 1; }
    if egress_new; then printf 'new exit: %s\n' "$(route_ip)"; exit 0; fi
    err "rotation failed."; exit 1
  fi

  if [ -n "$preset" ]; then
    EGRESS=${preset^^}
    case $EGRESS in WARP|TOR|PROXY|NONE) ;; *) err "unknown route: $preset"; exit 2;; esac
    resolve_target || { err "the OpenCode $(target_label) app was not found."; exit 1; }
    [ "$EGRESS" != NONE ] && { egress_up || { err "$EGRESS did not come up."; exit 1; }; }
    [ "$want_new_ip" = 1 ] && [ "$EGRESS" != NONE ] && { egress_new || exit 1; }
    session "$PWD" "${run_args[@]}"; exit $?
  fi

  if [ "$run_mode" = 1 ]; then
    resolve_target || { err "the OpenCode $(target_label) app was not found."; exit 1; }
    EGRESS=$OC_EGRESS_DEFAULT; [ "$EGRESS" = ASK ] && EGRESS=NONE
    [ "$EGRESS" != NONE ] && { egress_up || { err "$EGRESS did not come up."; exit 1; }; }
    [ "$want_new_ip" = 1 ] && { egress_new || exit 1; }
    session "$PWD" "${run_args[@]}"; exit $?
  fi

  if [ "$opt_auto" = 1 ]; then
    EGRESS=$OC_EGRESS_DEFAULT
    auto_run; exit $?
  fi

  ensure_terminal; case $? in
    0) : ;;
    2) say "opened the launcher in a terminal window."; exit 0 ;;
    *) err "no terminal available (no TTY and no graphical terminal found)."
       err "run it from a terminal, or use: ./opencode-infinite.sh --auto"
       exit 1 ;;
  esac
  printf '\033[?25l'
  raw_tty
  home
}

[ -n "${OCI_NO_MAIN:-}" ] || main "${ARGS[@]}"