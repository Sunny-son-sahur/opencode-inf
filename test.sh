#!/usr/bin/env bash
# Functional tests for opencode-infinite.sh — no network, no real opencode.
# Runs from anywhere:  bash test.sh
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/opencode-infinite.sh"
[ -f "$SCRIPT" ] || { echo "launcher not found next to test.sh: $SCRIPT" >&2; exit 2; }

ROOT="${OCI_TEST_ROOT:-${TMPDIR:-/tmp}/oci-test.$$}"
rm -rf "$ROOT"; mkdir -p "$ROOT/home" "$ROOT/data/opencode/log" "$ROOT/proj" "$ROOT/bin"
trap 'rm -rf "$ROOT"' EXIT

export HOME="$ROOT/home"
export XDG_CONFIG_HOME="$ROOT/home/.config"
export XDG_DATA_HOME="$ROOT/data"
export OCI_NO_MAIN=1
export OCI_UPDATE_REPO_URL=""   # hermetic tests: never hit the real GitHub repo (section 15 overrides per-run)
LOG="$ROOT/data/opencode/log/opencode.log"
: > "$LOG"

total=0 pass=0 fail=0
check(){ total=$((total+1)); if eval "$2"; then pass=$((pass+1)); echo "ok   $1"; else fail=$((fail+1)); echo "FAIL $1"; fi; }

# shellcheck disable=SC1090
source "$SCRIPT" >/dev/null 2>&1

idx_of(){ local i k=$1; for i in "${!KEY[@]}"; do [ "${KEY[i]}" = "$k" ] && { printf '%s' "$i"; return 0; }; done; return 1; }
ROT_IDX=$(idx_of ROTATE_COOLDOWN)
TGT_IDX=$(idx_of OC_TARGET)

# 1 config round trip
load_cfg
cfg_set ROTATE_TRIES_MAX 7
check "cfg roundtrip" '[ "$(cfg_get ROTATE_TRIES_MAX 4)" = 7 ]'
load_cfg
check "load_cfg picks saved value" '[ "$ROTATE_TRIES_MAX" = 7 ]'

# 2 validation
check "num in range"      "valid_val $ROT_IDX 9"
check "num out of range"  "! valid_val $ROT_IDX 5000"
check "enum valid"        "valid_val $TGT_IDX DESKTOP"
check "enum invalid"      "! valid_val $TGT_IDX BOGUS"

# 3 route parsing
check "route_ip parse"    '[ "$(printf "ip=1.2.3.4\nloc=DE\n" | sed -n "s/^ip=//p")" = 1.2.3.4 ]'

# 4 target matching
TARGET_COUNTRY=DE; TARGET_PREFIX=
check "target match cc"   'target_match 9.9.9.9 DE'
check "target miss cc"    '! target_match 9.9.9.9 US'
TARGET_COUNTRY=; TARGET_PREFIX=104.28
check "target match prefix" 'target_match 104.28.1.1 US'
check "target miss prefix"  '! target_match 104.29.1.1 US'
TARGET_COUNTRY=; TARGET_PREFIX=

# 5 rotation loop with overridden primitives
cur_ip=1.1.1.1; cur_cc=DE; rot_calls=0
egress_rotate(){ rot_calls=$((rot_calls+1)); [ "$rot_calls" -ge 2 ] && { cur_ip=2.2.2.2; cur_cc=NL; }; return 0; }
curl_trace(){ printf 'ip=%s\nloc=%s\nwarp=on\n' "$cur_ip" "$cur_cc"; }
gateway_ok(){ return 0; }
ROTATE_TRIES_MAX=4; ROTATE_COOLDOWN=0; WARP_WAIT=1; TARGET_COUNTRY=; TARGET_PREFIX=
EGRESS=WARP
check "rotation retries same IP then accepts new" 'egress_new && [ "$cur_ip" = 2.2.2.2 ]'

# 6 rotation gives up on unchanged IP
cur_ip=3.3.3.3; cur_cc=US; rot_calls=0
egress_rotate(){ rot_calls=$((rot_calls+1)); return 0; }
ROTATE_TRIES_MAX=2; ROTATE_COOLDOWN=0
check "rotation gives up on same IP" '! egress_new'

# 7 watcher classifies a fresh limit and kills opencode
EGRESS=NONE; TARGET_COUNTRY=; TARGET_PREFIX=
PIDFILE="$OC_PID_FILE"
sleep 300 & fake_pid=$!
printf '%s' "$fake_pid" > "$PIDFILE"
START_ISO=$(date -u +%Y-%m-%dT%H:%M:%S)
rm -f "$LIMIT_FLAG"
pos=$(stat -c%s "$OC_LOG")
printf 'timestamp=%s.000Z level=ERROR message="429 Too Many Requests"\n' "$(date -u +%Y-%m-%dT%H:%M:%S)" >> "$OC_LOG"
( watch_log "$pos" ) & w=$!
sleep 4
kill "$w" 2>/dev/null
check "watcher flags fresh limit" '[ -f "$LIMIT_FLAG" ]'
check "watcher stopped opencode" '! kill -0 "$fake_pid" 2>/dev/null'
wait "$fake_pid" 2>/dev/null

# 8 watcher ignores stale lines and compaction noise
: > "$LOG"; pos=0
printf 'timestamp=2000-01-01T00:00:00.000Z level=ERROR message="usage limit"\n' >> "$LOG"
printf 'timestamp=%s.000Z level=ERROR message="context length exceeded"\n' "$(date -u +%Y-%m-%dT%H:%M:%S)" >> "$LOG"
sleep 300 & fake_pid=$!; printf '%s' "$fake_pid" > "$PIDFILE"
START_ISO=$(date -u +%Y-%m-%dT%H:%M:%S)
rm -f "$LIMIT_FLAG"
( watch_log "$pos" ) & w=$!
sleep 4
kill "$w" 2>/dev/null; kill "$fake_pid" 2>/dev/null; wait "$fake_pid" 2>/dev/null
check "watcher ignores stale and noop" '[ ! -f "$LIMIT_FLAG" ]'

# 9 session survives a limit and resumes, with a stub opencode
cat > "$ROOT/bin/opencode" <<'EOS'
#!/usr/bin/env bash
if [ "$1" = "run" ] && [ "$2" = "--help" ]; then echo "  --standalone"; exit 0; fi
if [ "$1" = "run" ]; then echo '{"ok":true}'; exit 0; fi
echo "TUI started" >> "$LLOG"
if [ ! -f "$LLOG.once" ]; then
  : > "$LLOG.once"
  printf 'timestamp=%s.000Z level=ERROR message="free usage limit reached"\n' "$(date -u +%Y-%m-%dT%H:%M:%S)" >> "$LLOG"
  sleep 6
fi
exit 0
EOS
chmod +x "$ROOT/bin/opencode"
export LLOG="$OC_LOG"
: > "$OC_LOG"
OC_BIN="$ROOT/bin/opencode"
EGRESS=PROXY
egress_new(){ ok "  exit 10.0.0.$RANDOM"; return 0; }
resume_chat(){ return 0; }
check "session survives a limit and exits clean" 'session "$ROOT/proj"'
check "session produced at least two TUI starts" '[ "$(grep -c "TUI started" "$OC_LOG")" -ge 2 ]'

# 10 desktop target selection
cat > "$ROOT/bin/opencode-desktop" <<'EOS'
#!/usr/bin/env bash
exit 0
EOS
chmod +x "$ROOT/bin/opencode-desktop"
DESKTOP_CMD=()
DESKTOP_BIN="$ROOT/bin/opencode-desktop"
OC_TARGET=DESKTOP
check "desktop discovery honours DESKTOP_BIN" 'find_desktop && [ "${DESKTOP_CMD[0]}" = "$ROOT/bin/opencode-desktop" ]'
check "resolve_target picks desktop" 'resolve_target && [ "${TARGET_CMD[0]}" = "$ROOT/bin/opencode-desktop" ]'
check "target_label desktop" '[ "$(target_label)" = desktop ]'
OC_TARGET=CLI

# 11 machine-readable flags used by the GUI
check "settings-json exposes OC_TARGET" 'env -u OCI_NO_MAIN bash "$SCRIPT" --settings-json 2>/dev/null | grep -q "\"key\":\"OC_TARGET\""'
check "version flag" 'env -u OCI_NO_MAIN bash "$SCRIPT" --version 2>/dev/null | grep -q "linux-"'

# 12 whole-PC scan + .desktop detection (the /opt/OpenCode/ai.opencode layout)
mkdir -p "$ROOT/weird/deep/OpenCode" "$ROOT/weird/cli-bin" "$ROOT/weird/with space" "$ROOT/home/.local/share/applications"
cat > "$ROOT/weird/deep/OpenCode/ai.opencode" <<'EOS'
#!/usr/bin/env bash
exit 0
EOS
cat > "$ROOT/weird/cli-bin/opencode" <<'EOS'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then echo "opencode test 1.0"; exit 0; fi
exit 0
EOS
cat > "$ROOT/weird/with space/ai.opencode" <<'EOS'
#!/usr/bin/env bash
exit 0
EOS
printf '[Desktop Entry]\nName=OpenCode\nExec="%s/with space/ai.opencode" %%U\n' "$ROOT/weird" > "$ROOT/home/.local/share/applications/ai.opencode.desktop.desktop"
chmod +x "$ROOT/weird/deep/OpenCode/ai.opencode" "$ROOT/weird/cli-bin/opencode" "$ROOT/weird/with space/ai.opencode"
DESKTOP_BIN=""; CLI_BIN=""; DESKTOP_CMD=(); OC_BIN=""
check "desktop_file_exec parses a quoted Exec path with a space" '[ "$(desktop_file_exec "$ROOT/home/.local/share/applications/ai.opencode.desktop.desktop")" = "$ROOT/weird/with space/ai.opencode" ]'
# isolate the scan tiers: no live-process hits, no PATH hits, scan roots scoped to the fixture tree.
# (accept the real /opt install too: on a dev machine the known-dirs tier legitimately finds it first)
scan_running(){ return 1; }
saved_path=$PATH; PATH="/usr/bin:/bin"
DESKTOP_CMD=(); OC_BIN=""; RESCAN=1; WHOLE_PC_SCAN=1; SCAN_TIMEOUT=30
export OCI_SCAN_ROOTS="$ROOT/weird"
check "deep desktop detection finds an ai.opencode binary" 'find_desktop 1 && case "${DESKTOP_CMD[0]}" in "$ROOT/weird/deep/OpenCode/ai.opencode"|"$ROOT/weird/with space/ai.opencode"|/opt/OpenCode/ai.opencode) true;; *) false;; esac'
check "whole-PC scan finds CLI opencode in a weird dir" 'find_opencode 1 && [ "$OC_BIN" = "$ROOT/weird/cli-bin/opencode" ]'
check "detection cache was written" '[ -f "$DETECT_CACHE" ] && grep -q "^OC_DETECTED=" "$DETECT_CACHE" && grep -q "^DESKTOP_DETECTED=" "$DETECT_CACHE"'
PATH=$saved_path; unset OCI_SCAN_ROOTS; RESCAN=0
OC_TARGET=CLI

# 13 GUI wrapper installs a menu entry on first run (and leaves it alone after)
mkdir -p "$ROOT/fakebin" "$ROOT/gui wrap/gui"
cat > "$ROOT/fakebin/python3" <<'EOS'
#!/usr/bin/env bash
echo "stub python3: $*"
EOS
chmod +x "$ROOT/fakebin/python3"
cp "$HERE/opencode-gui.sh" "$ROOT/gui wrap/"
cp "$HERE/gui/icon.svg" "$ROOT/gui wrap/gui/"
ENTRY="$ROOT/data/applications/opencode-infinite-gui.desktop"
out=$(PATH="$ROOT/fakebin:/usr/bin:/bin" bash "$ROOT/gui wrap/opencode-gui.sh" hello 2>&1)
check "gui wrapper still execs python3 with its args" 'printf %s "$out" | grep -q "stub python3: .*opencode-gui.py hello"'
expected_exec="Exec=bash \"$ROOT/gui wrap/opencode-gui.sh\""
check "first run installs the .desktop entry" '[ -f "$ENTRY" ] && grep -qF "$expected_exec" "$ENTRY"'
check "first run installs the themed icon" '[ -f "$ROOT/data/icons/hicolor/scalable/apps/opencode-infinite-gui.svg" ]'
check "installed entry is valid" '! command -v desktop-file-validate >/dev/null 2>&1 || desktop-file-validate "$ENTRY"'
hash1=$(sha256sum "$ENTRY" | cut -d' ' -f1)
out2=$(PATH="$ROOT/fakebin:/usr/bin:/bin" bash "$ROOT/gui wrap/opencode-gui.sh" 2>&1)
check "second run leaves the entry untouched" '[ "$(sha256sum "$ENTRY" | cut -d" " -f1)" = "$hash1" ] && ! printf %s "$out2" | grep -q "installed menu entry"'
rm -f "$ENTRY"
out3=$(OCI_NO_MENU_ENTRY=1 PATH="$ROOT/fakebin:/usr/bin:/bin" bash "$ROOT/gui wrap/opencode-gui.sh" 2>&1)
check "OCI_NO_MENU_ENTRY=1 suppresses installation" '[ ! -e "$ENTRY" ]'
PATH="$ROOT/fakebin:/usr/bin:/bin" bash "$ROOT/gui wrap/opencode-gui.sh" >/dev/null 2>&1
check "deleted entry is recreated on a later run" '[ -f "$ENTRY" ]'

# 14 self-install: whole folder -> ~/.opencode-inf, menu entry + png icon point there
mkdir -p "$ROOT/guiapp/gui/web" "$ROOT/guiapp/__pycache__" "$ROOT/home2" "$ROOT/home3" "$ROOT/data2" "$ROOT/data3"
cp "$HERE/opencode-gui.sh" "$ROOT/guiapp/"
printf '# stub gui\n' > "$ROOT/guiapp/opencode-gui.py"
printf '# stub launcher\n' > "$ROOT/guiapp/opencode-infinite.sh"
printf '<html>ui</html>\n' > "$ROOT/guiapp/gui/web/index.html"
printf 'PNGDATA\n' > "$ROOT/guiapp/image.png"
printf 'PNGDATA\n' > "$ROOT/guiapp/gui/image.png"
printf '<svg/>\n' > "$ROOT/guiapp/gui/icon.svg"
printf 'junk\n' > "$ROOT/guiapp/__pycache__/x.pyc"
printf 'readme\n' > "$ROOT/guiapp/README.md"
chmod +x "$ROOT/guiapp/opencode-gui.sh"
out=$(HOME="$ROOT/home2" XDG_DATA_HOME="$ROOT/data2" PATH="$ROOT/fakebin:/usr/bin:/bin" bash "$ROOT/guiapp/opencode-gui.sh" 2>&1)
check "self-install copies the whole folder to ~/.opencode-inf" '[ -f "$ROOT/home2/.opencode-inf/opencode-gui.py" ] && [ -f "$ROOT/home2/.opencode-inf/opencode-infinite.sh" ] && [ -f "$ROOT/home2/.opencode-inf/gui/web/index.html" ] && [ -f "$ROOT/home2/.opencode-inf/image.png" ] && [ -f "$ROOT/home2/.opencode-inf/README.md" ]'
check "self-install excludes __pycache__" '[ ! -e "$ROOT/home2/.opencode-inf/__pycache__" ]'
check "first run launches the installed copy" 'printf %s "$out" | grep -qF "stub python3: $ROOT/home2/.opencode-inf/opencode-gui.py"'
ENTRY2="$ROOT/data2/applications/opencode-infinite-gui.desktop"
expected_exec2="Exec=bash \"$ROOT/home2/.opencode-inf/opencode-gui.sh\""
check "menu entry Exec points into ~/.opencode-inf" '[ -f "$ENTRY2" ] && grep -qF "$expected_exec2" "$ENTRY2"'
check "image.png installed as the themed menu icon" '[ -f "$ROOT/data2/icons/hicolor/256x256/apps/opencode-infinite-gui.png" ]'
check "self-install menu entry is valid" '! command -v desktop-file-validate >/dev/null 2>&1 || desktop-file-validate "$ENTRY2"'
out2=$(HOME="$ROOT/home2" XDG_DATA_HOME="$ROOT/data2" PATH="$ROOT/fakebin:/usr/bin:/bin" bash "$ROOT/home2/.opencode-inf/opencode-gui.sh" 2>&1)
check "running from ~/.opencode-inf does not nest a copy" 'printf %s "$out2" | grep -qF "stub python3: $ROOT/home2/.opencode-inf/opencode-gui.py" && [ ! -e "$ROOT/home2/.opencode-inf/.opencode-inf" ]'
out3=$(OCI_NO_INSTALL=1 HOME="$ROOT/home3" XDG_DATA_HOME="$ROOT/data3" PATH="$ROOT/fakebin:/usr/bin:/bin" bash "$ROOT/guiapp/opencode-gui.sh" 2>&1)
check "OCI_NO_INSTALL=1 runs in place and creates no ~/.opencode-inf" '[ ! -e "$ROOT/home3/.opencode-inf" ] && printf %s "$out3" | grep -qF "stub python3: $ROOT/guiapp/opencode-gui.py"'

# 15 remote update: lone .sh bootstraps from a tarball, edits survive the next version
mkdir -p "$ROOT/remotes/v1/app/gui/web" "$ROOT/remotes/v2/app/gui/web" "$ROOT/lonesh" "$ROOT/homeU" "$ROOT/dataU"
cp "$HERE/opencode-gui.sh" "$ROOT/lonesh/"
for v in 1 2; do
  cp "$HERE/opencode-gui.sh" "$ROOT/remotes/v$v/app/opencode-gui.sh"
  printf 'py v%s\n' "$v" > "$ROOT/remotes/v$v/app/opencode-gui.py"
  printf 'launcher\n' > "$ROOT/remotes/v$v/app/opencode-infinite.sh"
  printf 'html v%s\n' "$v" > "$ROOT/remotes/v$v/app/gui/web/index.html"
  printf 'official icon v%s\n' "$v" > "$ROOT/remotes/v$v/app/image.png"
  printf 'v%s\n' "$v" > "$ROOT/remotes/v$v/app/VERSION"
  printf 'image.png\n' > "$ROOT/remotes/v$v/app/preserve.txt"
done
printf 'gone in v2\n' > "$ROOT/remotes/v1/app/gone.txt"
printf 'new in v2\n' > "$ROOT/remotes/v2/app/newfile.txt"
tar -czf "$ROOT/remotes/v1.tar.gz" -C "$ROOT/remotes/v1" app
tar -czf "$ROOT/remotes/v2.tar.gz" -C "$ROOT/remotes/v2" app
UENV() { env HOME="$ROOT/homeU" XDG_CONFIG_HOME="$ROOT/homeU/.config" XDG_DATA_HOME="$ROOT/dataU" PATH="$ROOT/fakebin:/usr/bin:/bin" "$@"; }
out=$(OCI_UPDATE_REPO_URL="file://$ROOT/remotes/v1.tar.gz" UENV bash "$ROOT/lonesh/opencode-gui.sh" 2>&1)
check "lone .sh bootstraps the full app from the remote tarball" '[ "$(cat "$ROOT/homeU/.opencode-inf/opencode-gui.py")" = "py v1" ] && [ -f "$ROOT/homeU/.opencode-inf/gone.txt" ] && grep -q "^version=v1$" "$ROOT/homeU/.opencode-inf/.install-meta"'
check "bootstrap launches the downloaded copy and points the menu there" 'printf %s "$out" | grep -qF "stub python3: $ROOT/homeU/.opencode-inf/opencode-gui.py" && grep -qF "Exec=bash \\"$ROOT/homeU/.opencode-inf/opencode-gui.sh\\"" "$ROOT/dataU/applications/opencode-infinite-gui.desktop" 2>/dev/null || grep -qF "$ROOT/homeU/.opencode-inf/opencode-gui.sh" "$ROOT/dataU/applications/opencode-infinite-gui.desktop"'
printf 'my edited py\n' > "$ROOT/homeU/.opencode-inf/opencode-gui.py"
printf 'my icon\n' > "$ROOT/homeU/.opencode-inf/image.png"
printf 'mine\n' > "$ROOT/homeU/.opencode-inf/custom.txt"
out=$(OCI_UPDATE_REPO_URL="file://$ROOT/remotes/v2.tar.gz" UENV bash "$ROOT/homeU/.opencode-inf/opencode-gui.sh" 2>&1)
check "update overwrites untouched files and removes upstream-deleted ones" '[ "$(cat "$ROOT/homeU/.opencode-inf/gui/web/index.html")" = "html v2" ] && [ -f "$ROOT/homeU/.opencode-inf/newfile.txt" ] && [ ! -e "$ROOT/homeU/.opencode-inf/gone.txt" ] && grep -q "^version=v2$" "$ROOT/homeU/.opencode-inf/.install-meta"'
check "update keeps locally edited and preserved files" '[ "$(cat "$ROOT/homeU/.opencode-inf/opencode-gui.py")" = "my edited py" ] && [ "$(cat "$ROOT/homeU/.opencode-inf/image.png")" = "my icon" ] && [ "$(cat "$ROOT/homeU/.opencode-inf/custom.txt")" = "mine" ]'
out=$(OCI_UPDATE_REPO_URL="file:///nonexistent/x.tar.gz" UENV bash "$ROOT/homeU/.opencode-inf/opencode-gui.sh" 2>&1)
check "failed download still launches the installed copy" 'printf %s "$out" | grep -q "update download failed" && printf %s "$out" | grep -qF "stub python3: $ROOT/homeU/.opencode-inf/opencode-gui.py"'
out=$(OCI_UPDATE_REPO_URL="https://github.com/nobody/nope-nope" OCI_UPDATE_TIMEOUT=2 UENV bash "$ROOT/homeU/.opencode-inf/opencode-gui.sh" 2>&1)
check "failed GitHub version check still launches the installed copy" 'printf %s "$out" | grep -q "update check failed" && printf %s "$out" | grep -qF "stub python3: $ROOT/homeU/.opencode-inf/opencode-gui.py"'

# 16 new options: multi-country target, log trim, flags plumbing, rotation cap, on-close resume, notify
check "settings-json exposes the new options" 'env -u OCI_NO_MAIN bash "$SCRIPT" --settings-json 2>/dev/null | grep -q "\"key\":\"MAX_ROTATIONS\"" && env -u OCI_NO_MAIN bash "$SCRIPT" --settings-json 2>/dev/null | grep -q "\"key\":\"TRACE_URL\""'
TARGET_COUNTRY="DE,NL"; TARGET_PREFIX=""
check "target_match accepts any country in the list" 'target_match 1.2.3.4 NL && target_match 1.2.3.4 de && ! target_match 1.2.3.4 US'
TARGET_COUNTRY=; TARGET_PREFIX=
OC_IDX=$(idx_of ON_CLOSE)
check "ON_CLOSE accepts resume" 'valid_val "$OC_IDX" resume && ! valid_val "$OC_IDX" bogus'
LOG_MAX_KB=1
for i in $(seq 1 1500); do log "trimtest $i"; done
check "LOG_MAX_KB trims launcher.log" '[ "$(wc -l < "$LOG")" -le 1005 ] && tail -n 1 "$LOG" | grep -q "trimtest 1500"'
LOG_MAX_KB=0
mkdir -p "$ROOT/fakebin2"
cat > "$ROOT/fakebin2/notify-send" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$NOTIFY_OUT"
EOS
chmod +x "$ROOT/fakebin2/notify-send"
export NOTIFY_OUT="$ROOT/notify.out"; : > "$NOTIFY_OUT"
NOTIFY_ON_LIMIT=1; PATH="$ROOT/fakebin2:$PATH" notify_limit
check "NOTIFY_ON_LIMIT sends a notification" 'grep -q "Limit hit" "$NOTIFY_OUT"'
NOTIFY_ON_LIMIT=0
mkdir -p "$ROOT/bincli"
cat > "$ROOT/bincli/opencode" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$CLI_ARGS_OUT"
exit 0
EOS
cat > "$ROOT/bin/fake-desktop" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$DESKTOP_ARGS_OUT"
exit 0
EOS
chmod +x "$ROOT/bincli/opencode" "$ROOT/bin/fake-desktop"
export CLI_ARGS_OUT="$ROOT/cli-args.txt" DESKTOP_ARGS_OUT="$ROOT/desktop-args.txt"
CLI_FLAGS="--fake-one --fake-two=2"; EGRESS=NONE; WATCH=0; OC_BIN="$ROOT/bincli/opencode"
check "CLI_FLAGS reach the CLI" 'session "$ROOT/proj" tail-arg && grep -qx -- "--fake-one" "$CLI_ARGS_OUT" && grep -qx -- "--fake-two=2" "$CLI_ARGS_OUT" && grep -qx "tail-arg" "$CLI_ARGS_OUT"'
CLI_FLAGS=""; OC_BIN=""; EGRESS=PROXY; WATCH=1
DESKTOP_FLAGS="--fake-desk=1"; DESKTOP_BIN="$ROOT/bin/fake-desktop"; DESKTOP_CMD=(); OC_TARGET=DESKTOP
check "DESKTOP_FLAGS reach the desktop app" 'session_desktop "$ROOT/proj" desk-tail && grep -qx -- "--fake-desk=1" "$DESKTOP_ARGS_OUT" && grep -qx "desk-tail" "$DESKTOP_ARGS_OUT"'
DESKTOP_FLAGS=""; DESKTOP_BIN=""; DESKTOP_CMD=(); OC_TARGET=CLI
mkdir -p "$ROOT/binlimit"
cat > "$ROOT/binlimit/opencode" <<'EOS'
#!/usr/bin/env bash
printf 'timestamp=%s.000Z level=ERROR message="free usage limit reached"\n' "$(date -u +%Y-%m-%dT%H:%M:%S)" >> "$LLOG"
sleep 6
exit 0
EOS
chmod +x "$ROOT/binlimit/opencode"
OC_BIN="$ROOT/binlimit/opencode"; EGRESS=PROXY; MAX_ROTATIONS=1; RESUME_DELAY=0
resume_chat(){ return 2; }
check "MAX_ROTATIONS stops a limit loop" '! session "$ROOT/proj"'
MAX_ROTATIONS=0; OC_BIN=""
session(){ printf 'resumed\n' >> "$ROOT/afterclose.out"; return 7; }
ON_CLOSE=resume; : > "$ROOT/afterclose.out"
check "ON_CLOSE=resume auto-reopens without a keypress" 'after_close "$ROOT/proj"; [ $? = 7 ] && grep -q resumed "$ROOT/afterclose.out"'
ON_CLOSE=ask

# 17 limit notification: id is remembered, Stop (--clear-notify) dismisses it
mkdir -p "$ROOT/fakebin3"
cat > "$ROOT/fakebin3/notify-send" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$NOTIFY_OUT"
printf '4242\n'
EOS
cat > "$ROOT/fakebin3/gdbus" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GDBUS_OUT"
EOS
chmod +x "$ROOT/fakebin3/notify-send" "$ROOT/fakebin3/gdbus"
export GDBUS_OUT="$ROOT/gdbus.out"; : > "$GDBUS_OUT"; : > "$NOTIFY_OUT"
NOTIFY_ON_LIMIT=1; PATH="$ROOT/fakebin3:$PATH" notify_limit
check "notify_limit remembers the notification id" '[ "$(cat "$STATE_DIR/limit-notify.id" 2>/dev/null)" = 4242 ]'
PATH="$ROOT/fakebin3:$PATH" clear_notification
check "clear_notification closes it by id and forgets it" 'grep -qE "CloseNotification uint32 4242" "$GDBUS_OUT" && [ ! -e "$STATE_DIR/limit-notify.id" ]'
: > "$GDBUS_OUT"; PATH="$ROOT/fakebin3:$PATH" clear_notification
check "clearing with nothing up is a no-op" '[ ! -s "$GDBUS_OUT" ]'
printf '777' > "$STATE_DIR/limit-notify.id"
env -u OCI_NO_MAIN PATH="$ROOT/fakebin3:$PATH" bash "$SCRIPT" --clear-notify >/dev/null 2>&1
check "--clear-notify (GUI Stop path) dismisses by id" 'grep -qE "CloseNotification uint32 777" "$GDBUS_OUT" && [ ! -e "$STATE_DIR/limit-notify.id" ]'
NOTIFY_ON_LIMIT=0

# 18 OCI_MAX_ROTATIONS per-run override (GUI launch field) wins over config, invalid values ignored
check "OCI_MAX_ROTATIONS overrides the saved setting for this run" 'export OCI_MAX_ROTATIONS=5; load_cfg; [ "$MAX_ROTATIONS" = 5 ]; rc=$?; unset OCI_MAX_ROTATIONS; load_cfg; [ "$MAX_ROTATIONS" = 0 ] && [ $rc = 0 ]'
check "invalid OCI_MAX_ROTATIONS is ignored" 'export OCI_MAX_ROTATIONS=999; load_cfg; v=$MAX_ROTATIONS; unset OCI_MAX_ROTATIONS; load_cfg; [ "$v" = 0 ] && [ "$MAX_ROTATIONS" = 0 ]'

# 19 session close deletes launcher.log; desktop limit auto-sends continue via a CLI
# Re-source to undo §16's stub overrides (session/resume_chat/egress_new), then restate only
# the egress stub. Session calls run in subshells so traps/PATH stay confined.
source "$SCRIPT" >/dev/null 2>&1
trap 'cleanup; rm -rf "$ROOT"' EXIT   # sourcing clobbered the harness EXIT trap at line 12; restore it (with launcher cleanup)
egress_new(){ ok "  exit 10.0.0.$RANDOM"; return 0; }
OC_TARGET=CLI; DESKTOP_LOG=""; NOTIFY_ON_LIMIT=0; WATCH=1; MAX_ROTATIONS=0; RESUME_DELAY=0; RESUME_MAX_TRIES=3; RESUME_MSG=continue; DESKTOP_FLAGS=""; CLI_FLAGS=""
rm -f "$LIMIT_FLAG" "$CLI_ARGS_OUT" "$DESKTOP_ARGS_OUT.count"
EGRESS=NONE; WATCH=0; OC_BIN="$ROOT/bincli/opencode"
log "close-marker"
check "launcher.log is deleted when a session closes" '( session "$ROOT/proj" ) && [ ! -e "$LOG" ]'
log "close-marker-2"
CLEAR_LOG_ON_CLOSE=0
check "CLEAR_LOG_ON_CLOSE=0 keeps launcher.log" '( session "$ROOT/proj" ) && [ -e "$LOG" ]'
CLEAR_LOG_ON_CLOSE=1; OC_BIN=""; EGRESS=PROXY; WATCH=1
mkdir -p "$ROOT/binlimit2" "$ROOT/home/.config/ai.opencode.desktop/cli/9.9-x64"
cat > "$ROOT/binlimit2/fake-desktop" <<'EOS'
#!/usr/bin/env bash
printf 'desktop\n' >> "$ORDER_OUT"
n=$(cat "$DESKTOP_ARGS_OUT.count" 2>/dev/null || echo 0); n=$((n+1)); printf '%s' "$n" > "$DESKTOP_ARGS_OUT.count"
if [ "$n" -le 2 ]; then
  printf 'timestamp=%s.000Z level=ERROR message="free usage limit reached"\n' "$(date -u +%Y-%m-%dT%H:%M:%S)" >> "$LLOG"
  sleep 15
fi
exit 0
EOS
cat > "$ROOT/home/.config/ai.opencode.desktop/cli/9.9-x64/opencode-cli" <<'EOS'
#!/usr/bin/env bash
if [ "$1" = "--version" ]; then echo "opencode-cli 9.9"; exit 0; fi
if [ "$1 $2" = "debug paths" ]; then echo "/nonexistent/test.db"; exit 0; fi
case " $* " in *" -c "*) printf 'resume\n' >> "$ORDER_OUT" ;; esac
printf '%s\n' "$@" > "$CLI_ARGS_OUT"
exit 0
EOS
chmod +x "$ROOT/binlimit2/fake-desktop" "$ROOT/home/.config/ai.opencode.desktop/cli/9.9-x64/opencode-cli"
export ORDER_OUT="$ROOT/order.out"; : > "$ORDER_OUT"; rm -f "$DESKTOP_ARGS_OUT.count"
DESKTOP_BIN="$ROOT/binlimit2/fake-desktop"; DESKTOP_CMD=(); OC_TARGET=DESKTOP; OC_BIN=""; CLI_BIN=""
expected_order=$(printf 'desktop\nresume\ndesktop\nresume\ndesktop')
check "desktop limit cycles send continue before reopening, then clear the log" '( PATH="/usr/bin:/bin" WATCH_INTERVAL=0.2 session_desktop "$ROOT/proj" ) && grep -qx -- "-c" "$CLI_ARGS_OUT" && grep -qx "continue" "$CLI_ARGS_OUT" && [ "$(cat "$ORDER_OUT")" = "$expected_order" ] && [ ! -e "$LOG" ]'
OC_TARGET=CLI; DESKTOP_BIN=""; DESKTOP_CMD=""

# 20 unit checks: final-drain scan, session pinning lookup, cap normalization, resume log scan
OC_LOG="$ROOT/data/opencode/log/opencode.log"; START_ISO="2000-01-01T00:00:00"
printf 'timestamp=%s.000Z level=ERROR message="free usage limit reached"\n' "$(date -u +%Y-%m-%dT%H:%M:%S)" >> "$OC_LOG"
check "scan_log_for_limit finds a fresh limit line" 'scan_log_for_limit 0'
START_ISO="2999-01-01T00:00:00"
check "scan_log_for_limit ignores lines before START_ISO" '! scan_log_for_limit 0'
START_ISO="2000-01-01T00:00:00"
MAX_ROTATIONS=00; rotations=5
check "rotation_cap_hit treats 00 as unlimited" '! rotation_cap_hit "$rotations"'
MAX_ROTATIONS=0
if command -v python3 >/dev/null 2>&1; then
  STUB_DB="$ROOT/sessions.db"
  python3 - "$STUB_DB" <<'PYEOF'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
con.execute("CREATE TABLE session_v2 (id TEXT, directory TEXT, parent_id TEXT, time_archived INTEGER, time_updated INTEGER, time_created INTEGER)")
con.executemany("INSERT INTO session_v2 VALUES (?,?,?,?,?,?)", [
    ("ses_old", "/tmp/proj", None, None, 150, 100),
    ("ses_new", "/tmp/proj", None, None, 300, 200),
    ("ses_other", "/elsewhere", None, None, 999, 300),
    ("ses_child", "/tmp/proj", "ses_new", None, 9999, 400),
    ("ses_archived", "/tmp/proj", None, 123, 9998, 500)])
con.commit(); con.close()
PYEOF
  mkdir -p "$ROOT/binpin"
  cat > "$ROOT/binpin/opencode" <<'EOS'
#!/usr/bin/env bash
if [ "$1 $2" = "debug paths" ]; then echo "$STUB_DB"; exit 0; fi
printf '%s\n' "$@" > "$CLI_ARGS_OUT"
exit 0
EOS
  chmod +x "$ROOT/binpin/opencode"
  export STUB_DB
  check "session_id_for_folder returns the newest session id for the folder" '[ "$(session_id_for_folder "$ROOT/binpin/opencode" /tmp/proj)" = "ses_new" ]'
  cat > "$ROOT/binpin/opencode" <<'EOS'
#!/usr/bin/env bash
if [ "$1 $2" = "debug paths" ]; then echo "$STUB_DB"; exit 0; fi
if [ "$1" = run ]; then
  printf 'timestamp=%s.000Z level=ERROR message="free usage limit reached"\n' "$(date -u +%Y-%m-%dT%H:%M:%S)" >> "$LLOG"
fi
exit 0
EOS
  chmod +x "$ROOT/binpin/opencode"
  OC_BIN="$ROOT/binpin/opencode"; EGRESS=NONE; RESUME_AUTO=0; RESUME_STANDALONE=""
  check "resume_chat detects a limit recorded only in the CLI log" 'resume_chat "$ROOT/proj" "$ROOT/binpin/opencode" ""; [ $? = 2 ]'
  OC_BIN=""
fi

# 21 descendants_of/kill_app_pid kill the whole process tree, not just the root
bash -c 'sleep 300 & echo $! > "$1"; wait' _ "$ROOT/tree.child" & tree_root=$!
for i in $(seq 1 50); do [ -s "$ROOT/tree.child" ] && break; sleep 0.1; done
tree_child=$(cat "$ROOT/tree.child")
check "descendants_of finds the sleep child" 'kill -0 "$tree_root" 2>/dev/null && kill -0 "$tree_child" 2>/dev/null && descendants_of "$tree_root" | grep -qx "$tree_child"'
kill_app_pid "$tree_root"
wait "$tree_root" 2>/dev/null
for i in $(seq 1 30); do ! kill -0 "$tree_child" 2>/dev/null && break; sleep 0.1; done
check "kill_app_pid kills root and sleep child" '! kill -0 "$tree_root" 2>/dev/null && ! kill -0 "$tree_child" 2>/dev/null'
kill -KILL "$tree_child" "$tree_root" 2>/dev/null || true   # failure-path cleanup; no-op if already dead

# 22 keep-retrying: jitter bounds, desktop retries past RESUME_MAX_TRIES until clear, CLI cap still bounds
RESUME_DELAY=2; RETRY_JITTER=0
check "retry_sleep_secs is exact with zero jitter" '[ "$(retry_sleep_secs 1)" = 2 ] && [ "$(retry_sleep_secs 0)" = 2 ]'
RETRY_JITTER=10
check "retry_sleep_secs stays within delay..delay+jitter on retries" 'v=$(retry_sleep_secs 1); [ "$v" -ge 2 ] && [ "$v" -le 12 ] && [ "$(retry_sleep_secs 0)" = 2 ]'
RESUME_DELAY=0; RETRY_JITTER=0
mkdir -p "$ROOT/binlimit3" "$ROOT/bincli3"
cat > "$ROOT/binlimit3/fake-desktop" <<'EOS'
#!/usr/bin/env bash
printf 'desktop\n' >> "$ORDER2_OUT"
n=$(cat "$DESKTOP_ARGS_OUT.count2" 2>/dev/null || echo 0); n=$((n+1)); printf '%s' "$n" > "$DESKTOP_ARGS_OUT.count2"
if [ "$n" -le 1 ]; then
  printf 'timestamp=%s.000Z level=ERROR message="free usage limit reached"\n' "$(date -u +%Y-%m-%dT%H:%M:%S)" >> "$LLOG"
  sleep 15
fi
exit 0
EOS
cat > "$ROOT/home/.config/ai.opencode.desktop/cli/9.9-x64/opencode-cli" <<'EOS'
#!/usr/bin/env bash
if [ "$1" = "--version" ]; then echo "opencode-cli 9.9"; exit 0; fi
if [ "$1 $2" = "debug paths" ]; then echo "/nonexistent/test.db"; exit 0; fi
if [ "$1" = run ]; then
  printf 'resume\n' >> "$ORDER2_OUT"
  n=$(cat "$CLI_ARGS_OUT.count" 2>/dev/null || echo 0); n=$((n+1)); printf '%s' "$n" > "$CLI_ARGS_OUT.count"
  printf '%s\n' "$@" > "$CLI_ARGS_OUT"
  if [ "$n" -le 2 ]; then echo "HTTP 429 too many requests"; fi
fi
exit 0
EOS
chmod +x "$ROOT/binlimit3/fake-desktop" "$ROOT/home/.config/ai.opencode.desktop/cli/9.9-x64/opencode-cli"
export ORDER2_OUT="$ROOT/order2.out"; : > "$ORDER2_OUT"; rm -f "$DESKTOP_ARGS_OUT.count2" "$CLI_ARGS_OUT.count"
: > "$LLOG"   # hermetic: earlier sections appended limit lines to this shared log
egress_new(){ ok "  exit 10.0.0.$RANDOM"; return 0; }
DESKTOP_BIN="$ROOT/binlimit3/fake-desktop"; DESKTOP_CMD=(); OC_TARGET=DESKTOP; OC_BIN=""; CLI_BIN=""; EGRESS=PROXY
WATCH=1; MAX_ROTATIONS=0; RESUME_MAX_TRIES=1; KEEP_RETRYING=1; RESUME_AUTO=0; RESUME_STANDALONE=""; STANDALONE=()
expected_order2=$(printf 'desktop\nresume\nresume\nresume\ndesktop')
check "desktop keeps retrying past RESUME_MAX_TRIES until the limit clears" '( PATH="/usr/bin:/bin" WATCH_INTERVAL=0.2 session_desktop "$ROOT/proj" ) && [ "$(cat "$ORDER2_OUT")" = "$expected_order2" ] && [ ! -e "$LOG" ]'
OC_TARGET=CLI; DESKTOP_BIN=""; DESKTOP_CMD=""
cat > "$ROOT/bincli3/opencode" <<'EOS'
#!/usr/bin/env bash
if [ "$1 $2" = "debug paths" ]; then echo "/nonexistent/test.db"; exit 0; fi
printf 'timestamp=%s.000Z level=ERROR message="free usage limit reached"\n' "$(date -u +%Y-%m-%dT%H:%M:%S)" >> "$LLOG"
if [ "$1" = run ]; then exit 0; fi
sleep 15
exit 0
EOS
chmod +x "$ROOT/bincli3/opencode"
egress_new(){ n=$(cat "$ROOT/egress.count" 2>/dev/null || echo 0); n=$((n+1)); printf '%s' "$n" > "$ROOT/egress.count"; ok "  exit 10.0.0.$n"; return 0; }
rm -f "$ROOT/egress.count"
OC_BIN="$ROOT/bincli3/opencode"; EGRESS=PROXY; MAX_ROTATIONS=2; KEEP_RETRYING=1
check "CLI keep-retrying still stops at MAX_ROTATIONS" '! ( WATCH_INTERVAL=0.2 session "$ROOT/proj" ) && [ "$(cat "$ROOT/egress.count")" = 2 ]'
MAX_ROTATIONS=0; OC_BIN=""; KEEP_RETRYING=1

echo
echo "total=$total pass=$pass fail=$fail"
[ "$fail" = 0 ]
