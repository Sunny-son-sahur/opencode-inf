#!/usr/bin/env bash
# Launch the OpenCode Infinite GTK/WebKit GUI.
#
# Self-installing: running this script copies the whole app folder to
# ~/.opencode-inf/ (override with OCI_INSTALL_DIR) and launches the copy from
# there, so the app keeps working after the original folder is moved or
# deleted. It also installs a menu entry at
# ${XDG_DATA_HOME:-~/.local/share}/applications/opencode-infinite-gui.desktop
# (plus a themed icon from image.png) whose Exec points at
# ~/.opencode-inf/opencode-gui.sh, so "OpenCode Infinite" shows up in the
# desktop environment's application menu.
#
# Updates: set UPDATE_REPO_URL_DEFAULT below (or UPDATE_REPO_URL in Settings)
# to your GitHub repo before sharing this file. Then anyone you give just
# this .sh to gets the full app downloaded from GitHub into ~/.opencode-inf/
# on first run, and every later run checks the repo's VERSION file and
# re-downloads only when it changed. User-edited files are never overwritten
# (see preserve.txt, and files whose checksum differs from the manifest the
# installer last wrote).
#
# Opt out with OCI_NO_INSTALL=1 (run in place), OCI_NO_MENU_ENTRY=1 (no
# .desktop file), or OCI_NO_UPDATE=1 (no download check).
set -e
HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"

# Your GitHub repo: anyone with just this .sh downloads the app from here.
UPDATE_REPO_URL_DEFAULT="https://github.com/Sunny-son-sahur/opencode-inf"

INSTALL_DIR=""
if [ -n "${HOME:-}" ]; then
  INSTALL_DIR="$HOME/.opencode-inf"
  case ${OCI_INSTALL_DIR:-} in /*) INSTALL_DIR=$OCI_INSTALL_DIR ;; esac
fi

# --------------------------------------------------------------------------
# update settings: env > config.env > built-in default
CFG_FILE=""
[ -n "${HOME:-}" ] && CFG_FILE="${XDG_CONFIG_HOME:-$HOME/.config}/opencode-infinite/config.env"
gui_cfg() { # key default
  local v=""
  [ -n "$CFG_FILE" ] && [ -f "$CFG_FILE" ] && v=$(sed -n "s/^$1=//p" "$CFG_FILE" 2>/dev/null | tail -n 1)
  [ -n "$v" ] && printf '%s' "$v" || printf '%s' "$2"
}
UPDATE_REPO_URL=${OCI_UPDATE_REPO_URL-$(gui_cfg UPDATE_REPO_URL "$UPDATE_REPO_URL_DEFAULT")}
UPDATE_BRANCH=${OCI_UPDATE_BRANCH:-$(gui_cfg UPDATE_BRANCH main)}
UPDATE_CHECK=${OCI_UPDATE_CHECK:-$(gui_cfg UPDATE_CHECK 1)}
UPDATE_TIMEOUT=${OCI_UPDATE_TIMEOUT:-$(gui_cfg UPDATE_TIMEOUT 15)}
case $UPDATE_TIMEOUT in ''|*[!0-9]*) UPDATE_TIMEOUT=15 ;; esac

src_complete() { [ -f "$1/opencode-gui.py" ] && [ -f "$1/opencode-infinite.sh" ] && [ -d "$1/gui/web" ]; }

install_app() { # src dest : copy a complete local app folder to dest
  local src=$1 dest=$2
  [ -n "$dest" ] || return 1
  [ "$src" = "$dest" ] && return 0
  case $src in "$dest"/*) return 0 ;; esac          # already running from inside the install
  case $dest in "$src"|"$src"/*)                    # install dir inside the source: refuse
    printf 'opencode-gui.sh: install dir %s is inside %s — skipping self-install\n' "$dest" "$src" >&2
    return 1 ;;
  esac
  [ "$src" = / ] && return 1
  if ! src_complete "$src"; then
    printf 'opencode-gui.sh: %s does not contain the full app — skipping local copy (a lone .sh works via UPDATE_REPO_URL download)\n' "$src" >&2
    return 1
  fi
  mkdir -p "$dest" 2>/dev/null || return 1
  ( set -o pipefail
    cd "$src" && tar --exclude='./__pycache__' --exclude='*/__pycache__' \
                     --exclude='./.git' --exclude='*/.git' \
                     --exclude='./.install-meta' -cf - . ) \
    | ( cd "$dest" && tar -xf - ) || return 1
  chmod +x "$dest/opencode-gui.sh" "$dest/opencode-infinite.sh" 2>/dev/null || true
  rm -f "$dest/.install-meta"   # local copy supersedes the downloaded manifest
  printf 'opencode-gui.sh: installed app to %s\n' "$dest" >&2
  return 0
}

# --------------------------------------------------------------------------
# remote update (GitHub)
SRC_TARBALL="" SRC_VERSION_URL=""
update_source_urls() {
  SRC_TARBALL=""; SRC_VERSION_URL=""
  local rest user repo tmp
  case $UPDATE_REPO_URL in
    *.tar.gz|*.tgz) SRC_TARBALL=$UPDATE_REPO_URL ;;
    https://github.com/*/*|git@github.com:*)
      case $UPDATE_REPO_URL in
        git@github.com:*) rest=${UPDATE_REPO_URL#git@github.com:} ;;
        *) rest=${UPDATE_REPO_URL#https://github.com/} ;;
      esac
      rest=${rest%.git}; rest=${rest%/}
      case $rest in */*) ;; *) return 1 ;; esac
      user=${rest%%/*}; tmp=${rest#*/}; repo=${tmp%%/*}
      [ -n "$user" ] && [ -n "$repo" ] || return 1
      SRC_TARBALL="https://github.com/$user/$repo/archive/refs/heads/$UPDATE_BRANCH.tar.gz"
      SRC_VERSION_URL="https://raw.githubusercontent.com/$user/$repo/$UPDATE_BRANCH/VERSION"
      ;;
    *) return 1 ;;
  esac
}

sha_of() { sha256sum -- "$1" 2>/dev/null | awk '{print $1}'; }
meta_version() { sed -n 's/^version=//p' "$1" 2>/dev/null | tail -n 1; }
meta_hash() { awk -F '\t' -v p="$2" '$2==p{print $1; exit}' "$1" 2>/dev/null; }

PRESERVE_PATTERNS=()
load_preserve() { # dest stage
  PRESERVE_PATTERNS=()
  local pf="" line
  if [ -f "$1/preserve.txt" ]; then pf=$1/preserve.txt
  elif [ -f "$2/preserve.txt" ]; then pf=$2/preserve.txt; fi
  [ -n "$pf" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%%#*}
    line=$(printf '%s' "$line" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
    [ -n "$line" ] && PRESERVE_PATTERNS+=("${line%/}")
  done < "$pf"
}
is_preserved() {
  local rel=$1 pat
  for pat in "${PRESERVE_PATTERNS[@]}"; do
    case $rel in $pat|$pat/*) return 0 ;; esac
  done
  return 1
}

copy_atomic() { # src dest : temp file + rename, so overwriting the running .sh is safe
  local tmp=$2.tmp.$$
  mkdir -p "${2%/*}" 2>/dev/null || return 1
  cp -a "$1" "$tmp" 2>/dev/null && mv "$tmp" "$2" 2>/dev/null || { rm -f "$tmp"; return 1; }
}

apply_update() { # stage dest version : copy stage over dest, sparing preserved/edited files
  local stage=$1 dest=$2 ver=$3
  mkdir -p "$dest" || return 1
  load_preserve "$dest" "$stage"
  local meta="$dest/.install-meta" tmpmeta="$meta.tmp.$$"
  local -a stage_files=()
  local f rel
  while IFS= read -r -d '' f; do stage_files+=("${f#./}")
  done < <(cd "$stage" && find . -type f -print0 | sort -z)
  local -A in_stage=()
  for rel in "${stage_files[@]}"; do in_stage[$rel]=1; done

  local added=0 unchanged=0 kept_preserved=0 kept_edited=0 removed=0
  printf 'version=%s\n' "$ver" > "$tmpmeta"
  printf 'source=%s\n' "$UPDATE_REPO_URL" >> "$tmpmeta"
  local destf oldhash curhash
  for rel in "${stage_files[@]}"; do
    destf="$dest/$rel"; oldhash=$(meta_hash "$meta" "$rel")
    if is_preserved "$rel"; then
      if [ ! -f "$destf" ]; then
        copy_atomic "$stage/$rel" "$destf" && added=$((added+1))
        printf '%s\t%s\n' "$(sha_of "$destf")" "$rel" >> "$tmpmeta"
      else
        kept_preserved=$((kept_preserved+1))
        if [ -n "$oldhash" ]; then printf '%s\t%s\n' "$oldhash" "$rel" >> "$tmpmeta"
        else printf '%s\t%s\n' "$(sha_of "$destf")" "$rel" >> "$tmpmeta"; fi
      fi
      continue
    fi
    if [ -f "$destf" ] && [ -n "$oldhash" ] && [ "$(sha_of "$destf")" != "$oldhash" ]; then
      kept_edited=$((kept_edited+1))
      printf '%s\t%s\n' "$oldhash" "$rel" >> "$tmpmeta"
      continue
    fi
    if [ -f "$destf" ] && cmp -s "$stage/$rel" "$destf"; then
      unchanged=$((unchanged+1))
    else
      copy_atomic "$stage/$rel" "$destf" || continue
      added=$((added+1))
    fi
    printf '%s\t%s\n' "$(sha_of "$destf")" "$rel" >> "$tmpmeta"
  done

  # Files dropped upstream: remove only if unmodified since install and unpreserved.
  # Anything else in dest (untracked, edited) is left alone.
  local oldrel d
  while IFS="$(printf '\t')" read -r oldhash oldrel; do
    [ -n "$oldrel" ] || continue
    [ "${in_stage[$oldrel]:-}" = 1 ] && continue
    is_preserved "$oldrel" && continue
    destf="$dest/$oldrel"
    [ -f "$destf" ] || continue
    curhash=$(sha_of "$destf")
    [ "$curhash" = "$oldhash" ] || continue
    rm -f "$destf" && removed=$((removed+1))
    d=${destf%/*}
    while [ "$d" != "$dest" ] && [ -n "$d" ]; do rmdir "$d" 2>/dev/null || break; d=${d%/*}; done
  done < <(awk -F '\t' 'NF==2' "$meta" 2>/dev/null)

  mv "$tmpmeta" "$meta" && chmod 644 "$meta" 2>/dev/null || rm -f "$tmpmeta"
  printf 'opencode-gui.sh: updated to %s (%s new/changed, %s unchanged, %s removed, %s preserved, %s locally-edited kept)\n' \
    "$ver" "$added" "$unchanged" "$removed" "$kept_preserved" "$kept_edited" >&2
}

fetch_update() { # dest : check the remote VERSION, download+apply only if it changed
  [ "$UPDATE_CHECK" = 1 ] || return 0
  [ -z "${OCI_NO_UPDATE:-}" ] || return 0
  [ -n "$UPDATE_REPO_URL" ] || return 0
  command -v curl >/dev/null 2>&1 || { printf 'opencode-gui.sh: curl missing — skipping update\n' >&2; return 0; }
  update_source_urls || { printf 'opencode-gui.sh: unsupported UPDATE_REPO_URL %s — skipping update\n' "$UPDATE_REPO_URL" >&2; return 0; }
  local dest=$1
  (
    local_ver=""
    [ -f "$dest/.install-meta" ] && local_ver=$(meta_version "$dest/.install-meta")
    remote_ver=""
    if [ -n "$SRC_VERSION_URL" ] && [ "${OCI_FORCE_UPDATE:-0}" != 1 ]; then
      remote_ver=$(curl -fsSL -m "$UPDATE_TIMEOUT" "$SRC_VERSION_URL" 2>/dev/null | head -c 128 | tr -d '[:space:]')
      if [ -z "$remote_ver" ]; then
        printf 'opencode-gui.sh: update check failed (offline?) — launching the installed copy\n' >&2
        exit 0
      fi
      if [ "$remote_ver" = "$local_ver" ] && [ -f "$dest/opencode-gui.py" ]; then
        exit 0   # already current: nothing to re-download
      fi
    fi
    tmpd=$(mktemp -d "${TMPDIR:-/tmp}/opencode-inf-update.XXXXXX") || exit 0
    trap 'rm -rf "$tmpd"' EXIT
    mkdir -p "$tmpd/stage"
    dl_timeout=$(( UPDATE_TIMEOUT * 6 )); [ "$dl_timeout" -lt 60 ] && dl_timeout=60
    if ! curl -fsSL -m "$dl_timeout" -o "$tmpd/pkg.tar.gz" "$SRC_TARBALL" 2>/dev/null; then
      printf 'opencode-gui.sh: update download failed — launching the installed copy\n' >&2
      exit 0
    fi
    tar -xzf "$tmpd/pkg.tar.gz" -C "$tmpd/stage" 2>/dev/null || { printf 'opencode-gui.sh: update archive unreadable — launching the installed copy\n' >&2; exit 0; }
    # GitHub archives wrap everything in one top-level dir; strip it when present.
    stage_root=$tmpd/stage
    tops=$(find "$stage_root" -mindepth 1 -maxdepth 1 | wc -l)
    if [ "$tops" = 1 ]; then
      only=$(find "$stage_root" -mindepth 1 -maxdepth 1)
      [ -d "$only" ] && stage_root=$only
    fi
    [ -n "$remote_ver" ] || remote_ver=$(head -c 128 "$stage_root/VERSION" 2>/dev/null | tr -d '[:space:]')
    [ -n "$remote_ver" ] || remote_ver="unknown-$(date +%Y%m%d%H%M%S)"
    apply_update "$stage_root" "$dest" "$remote_ver"
  )
}

# --------------------------------------------------------------------------
install_menu_entry() { # target : dir containing opencode-gui.sh to launch from
  local target=$1
  [ -n "${HOME:-}" ] || return 0
  local data_home=${XDG_DATA_HOME:-}
  case $data_home in /*) ;; *) data_home="$HOME/.local/share" ;; esac

  local apps_dir="$data_home/applications"
  local dest="$apps_dir/opencode-infinite-gui.desktop"

  # Icon: image.png wins (project root, then gui/), then the SVG.
  local icon_src="" c
  for c in "$target/image.png" "$target/gui/image.png" "$HERE/image.png" "$HERE/gui/image.png" \
           "$target/gui/icon.svg" "$HERE/gui/icon.svg"; do
    [ -f "$c" ] && { icon_src=$c; break; }
  done
  local icon_name="utilities-terminal" icon_dest=""
  if [ -n "$icon_src" ]; then
    icon_name="opencode-infinite-gui"
    case $icon_src in
      *.png) icon_dest="$data_home/icons/hicolor/256x256/apps/opencode-infinite-gui.png" ;;
      *)     icon_dest="$data_home/icons/hicolor/scalable/apps/opencode-infinite-gui.svg" ;;
    esac
    if ! cmp -s "$icon_src" "$icon_dest" 2>/dev/null; then
      if mkdir -p "${icon_dest%/*}" 2>/dev/null && cp "$icon_src" "$icon_dest" 2>/dev/null; then
        chmod 644 "$icon_dest" 2>/dev/null || true
        if command -v gtk-update-icon-cache >/dev/null 2>&1; then
          gtk-update-icon-cache -q "$data_home/icons/hicolor" 2>/dev/null || true
        fi
      fi
    fi
  fi

  mkdir -p "$apps_dir" 2>/dev/null || return 0

  # Quote the Exec path for a desktop entry (double-quoted: escape \ " $ `).
  local exec_path=${target}/opencode-gui.sh
  exec_path=${exec_path//\\/\\\\}
  exec_path=${exec_path//\"/\\\"}
  exec_path=${exec_path//\$/\\\$}
  exec_path=${exec_path//\`/\\\`}

  local tmp="$dest.tmp.$$"
  cat > "$tmp" <<EOF || return 0
[Desktop Entry]
Type=Application
Version=1.1
Name=OpenCode Infinite
GenericName=OpenCode session launcher
Comment=Keep an OpenCode session alive across free-tier limits
Exec=bash "$exec_path"
Path=$target
Terminal=false
Icon=$icon_name
Categories=Development;
Keywords=opencode;ai;launcher;warp;tor;desktop;
StartupNotify=true
StartupWMClass=OpenCode Infinite
EOF
  chmod 644 "$tmp" 2>/dev/null || return 0

  if [ -f "$dest" ] && cmp -s "$tmp" "$dest"; then
    rm -f "$tmp"
    return 0
  fi
  mv "$tmp" "$dest" 2>/dev/null || { rm -f "$tmp"; return 0; }
  if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database "$apps_dir" >/dev/null 2>&1 || true
  fi
  printf 'opencode-gui.sh: installed menu entry %s\n' "$dest" >&2
}

APP_DIR=$HERE
if [ "${OCI_NO_INSTALL:-0}" != 1 ] && [ -n "$INSTALL_DIR" ]; then
  if install_app "$HERE" "$INSTALL_DIR"; then
    [ -f "$INSTALL_DIR/opencode-gui.py" ] && APP_DIR=$INSTALL_DIR
  fi
  if [ "${OCI_NO_UPDATE:-0}" != 1 ]; then
    fetch_update "$INSTALL_DIR" || true
    [ -f "$INSTALL_DIR/opencode-gui.py" ] && APP_DIR=$INSTALL_DIR
  fi
fi

if [ "${OCI_NO_MENU_ENTRY:-0}" != 1 ]; then
  install_menu_entry "$APP_DIR" || true
fi

exec python3 "$APP_DIR/opencode-gui.py" "$@"
