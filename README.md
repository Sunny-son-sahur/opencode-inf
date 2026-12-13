# OpenCode Infinite — Linux launcher

A single-file bash launcher that keeps an OpenCode chat alive when a provider
free-tier limit stops it: it watches the OpenCode log, and when a limit lands it
rotates the egress (WARP / Tor / free proxy / direct), confirms the new exit IP,
and resumes the same chat automatically.

It can drive either front-end: the terminal **CLI** (`opencode`) or the
**desktop** app (`opencode-desktop` / AppImage / flatpak / snap). Pick once in
Settings → App, toggle it from the main menu, or force it per run with
`--cli` / `--desktop`.

No build step. No daemon. The launcher is one script; the GUI is a thin
GTK/WebKit shell over the same script.

## Quick start

```bash
chmod +x opencode-infinite.sh
./opencode-infinite.sh            # interactive menu
```

That is the whole install. Everything lives in one file and reads your existing
`opencode` from `PATH`.

### GUI

There is also a desktop GUI — a native GTK/WebKit window with a black-and-white
theme that drives the same launcher:

```bash
./opencode-gui.sh              # native window; XWayland on Wayland sessions
./opencode-gui.sh --wayland    # stay on native Wayland
./opencode-gui.sh --compat     # disable WebKit DMABUF/compositing (last resort)
./opencode-gui.sh --browser    # serve the UI and open it in a browser
```

On a Wayland session the GUI defaults to XWayland because WebKitGTK 4.1 can
flicker under accelerated compositing. `--wayland` opts back in. The UI itself
uses software rendering — it is flat text and boxes, so there is nothing to gain
from GPU compositing.

It needs only the system `python3-gi` and WebKit2GTK (usually already present on
GNOME/KDE setups). If WebKit2 is missing it falls back to the browser
automatically.

![OpenCode Infinite GUI](gui/screenshot.png)

What the GUI does:

- Folder picker, front-end toggle (`CLI` / `DESKTOP`), route picker
  (`WARP` / `TOR` / `PROXY` / `NONE`), and "rotate first".
- Starts the desktop app under the launcher and streams its output into the
  console; starts the CLI in a terminal window (the TUI needs a real TTY).
- Live session state, stop button, status page (resolved binary, installed
  routes, current exit), settings editor backed by the same `config.env`, and a
  launcher-log viewer. By default `CLEAR_LOG_ON_CLOSE=1` deletes `launcher.log`
  when a session closes (the Logs tab empties); set it to `0` to keep the log.
- A `Desktop flags` field for flags passed through to `opencode-desktop` — e.g.
  `--ozone-platform=x11 --disable-gpu` to silence the Wayland/Vulkan warning.
  On a Wayland session this is prefilled for you; clear the field to opt out.


### Launching from the desktop / file manager

If you launch it without a terminal (double-click, app menu, `.desktop`), the
script detects there is no TTY and **relaunches itself in a terminal window**
(konsole, gnome-terminal, xfce4-terminal, x-terminal-emulator, alacritty, kitty,
or xterm — first one found). If none exists and there is no display, it prints a
clear message instead of dying silently.

The GUI installs itself on first run: launching `opencode-gui.sh` copies the
whole app folder to `~/.opencode-inf/` and launches the copy from there, then
writes `opencode-infinite-gui.desktop` (plus a themed icon from `image.png`)
to `${XDG_DATA_HOME:-~/.local/share}/applications/` pointing at
`~/.opencode-inf/opencode-gui.sh`, so **OpenCode Infinite** appears in your
application menu and keeps working after the original folder is deleted.
Later runs leave an unchanged entry alone; deleting the entry gets it
recreated next launch. Opt out with `OCI_NO_INSTALL=1` (run in place) or
`OCI_NO_MENU_ENTRY=1`. To hand it to someone else, give them the whole
folder (e.g. a zip of it), or just `opencode-gui.sh` with a GitHub repo URL
set (next section) — a lone `.sh` with no repo configured and no app next to
it warns that the install is incomplete.

#### Auto-updates from GitHub

Point the wrapper at a GitHub repo and the single `opencode-gui.sh` becomes a
bootstrapper/updater:

1. Push this folder to GitHub (branch `main`, with `VERSION`, `preserve.txt`,
   `.gitattributes`).
2. Set the repo URL — either edit `UPDATE_REPO_URL_DEFAULT` near the top of
   `opencode-gui.sh` before sharing that file, or in Settings (App) →
   `UPDATE_REPO_URL` on a machine that already has it. A direct `.tar.gz`
   URL works too.
3. Give friends just `opencode-gui.sh`. First run downloads the app tarball
   from GitHub into `~/.opencode-inf/` and launches it. Every later launch
   fetches the repo's `VERSION` file and re-downloads only when it changed
   (bump `VERSION` and push to ship an update).
4. Updates never clobber your friends' edits: paths in `preserve.txt`
   (`image.png`, `config.env` by default) are always kept, files whose
   contents differ from the installer's checksum manifest
   (`~/.opencode-inf/.install-meta`) are kept as locally-edited, files you
   added yourself are never deleted, and upstream deletions only remove
   files that are still byte-identical to what was installed.

`upstream/` and `test.sh` are `export-ignore`d, so GitHub branch archives
(what gets downloaded) stay lean. Opt out with `OCI_NO_UPDATE=1` or
Settings → `UPDATE_CHECK` off.

For a terminal-TUI menu entry, write one by hand in
`~/.local/share/applications/` with `Exec=bash "<path>/opencode-infinite.sh"`
and `Terminal=true` (the auto-installed entry above covers the GUI).

## Files

| File | What it is |
|------|------------|
| `opencode-infinite.sh` | the launcher (self-contained) |
| `opencode-gui.py` | GTK/WebKit GUI backend — local JSON API around the launcher |
| `opencode-gui.sh` | GUI wrapper; self-installs to `~/.opencode-inf/` + menu entry on first run |
| `image.png` / `gui/image.png` | app icon (menu entry + window) |
| `gui/icon.svg` | GUI window icon (also the source the PNG icon is rendered from) |
| `gui/screenshot.png` | GUI screenshot shown above |
| `gui/web/` | the black-and-white UI (`index.html`, `app.css`, `app.js`) |
| `test.sh` | functional test harness — fakes opencode, no network needed |
| `VERSION` | release version the updater compares against GitHub each launch |
| `preserve.txt` | paths remote updates must never overwrite/delete |
| `upstream/` | the original GitLab project (source, docs, themes) for reference |

## Commands

```
opencode-infinite.sh                 interactive launcher
opencode-infinite.sh --auto          last folder, new IP, start, no questions
opencode-infinite.sh --status        installed routes and current exit
opencode-infinite.sh --install-warp  install Cloudflare WARP for this distro
opencode-infinite.sh --install       write opencodeinf/opencodeoc/opencode-* to ~/.local/bin
opencode-infinite.sh --preset NAME   start on WARP, TOR, PROXY or NONE (NAME = warp|tor|proxy|none)
opencode-infinite.sh --run [args]    open OpenCode on the configured/default route
opencode-infinite.sh --cli           force the terminal CLI for this run
opencode-infinite.sh --desktop       force the desktop app for this run
opencode-infinite.sh --new-ip        rotate before starting
opencode-infinite.sh --rotate        rotate now and exit (honours --preset)
opencode-infinite.sh --settings-json settings schema + current values as JSON
opencode-infinite.sh --version       print the version
opencode-infinite.sh --help          usage
```

`--preset` now accepts `none` as well, so a GUI or script can force a direct
connection regardless of the saved default.

`--install` writes thin shims into `~/.local/bin`:

- `opencodeinf` — the launcher
- `opencodeoc` — your real `opencode`, wrapped
- `opencodedesk` — the launcher pinned to the desktop app
- `opencode-warp` / `opencode-tor` / `opencode-proxy` — start pinned to a route

## Routes

| Route | Needs | Notes |
|-------|-------|-------|
| `WARP` | `warp-cli` + `warp-svc` | Cloudflare WARP in proxy mode; rotates via a fresh registration |
| `TOR` | `tor` + `privoxy` | SOCKS tor with a privoxy HTTP bridge; rotates circuits with `SIGHUP` |
| `PROXY` | `curl` | scrapes a free HTTP proxy list, probes until one answers |
| `NONE` | — | direct connection, no rotation |

A route is only accepted when **both** checks pass: the Cloudflare trace returns
an IP/country, *and* a TLS probe to `https://opencode.ai/` succeeds. A proxy that
answers trace but can't reach the model gateway is rejected before it wastes a
resume. `NO_PROXY` is set for loopback so `--standalone` never gets proxied.

## App target — CLI or desktop

`OC_TARGET` selects which front-end the launcher starts:

| Value | Binary | How it is found |
|-------|--------|-----------------|
| `CLI` (default) | `opencode` | `PATH`, `~/.local/bin`, `~/.opencode/bin`, npm dirs |
| `DESKTOP` | `opencode-desktop` / AppImage | `PATH`, `~/.local/bin`, `~/Applications`, `~/Downloads`, `/opt`, flatpak `ai.opencode.OpenCode`, snap `opencode-desktop` |

Set `DESKTOP_BIN` in Settings → App if the binary lives somewhere unusual (a path
or a command name both work). `DESKTOP_LOG` overrides the log the watcher tails if
the desktop build logs to a different file; empty keeps the normal
`opencode.log`.

The desktop binary itself is still only passed the folder as its working
directory and any `--run` args. On a limit it stops the app, rotates the exit,
and resumes through the desktop app's bundled CLI first (else a regular CLI),
sending `continue` to the pinned session with `-s <id>` when identifiable,
else `-c`. If the new route is still limited it rotates and retries up to
`RESUME_MAX_TRIES` consecutive resumes (`0` = unlimited) before reopening
anyway — as it does when no CLI is found. `--status` prints which front-end
is selected and whether it resolved.

## Limit detection

The watcher tails `$XDG_DATA_HOME/opencode/log/opencode.log`
(`~/.local/share/opencode/log/opencode.log` by default) — OpenCode's own log
(or `$DESKTOP_LOG` on the desktop target), not the launcher's `launcher.log`.
It only reads
`level=ERROR` lines newer than the current session start, filters out
compaction/context-length noise, and matches real limit signals (`429`,
`usage limit`, `quota exceeded`, `insufficient credits`, TLS handshake failures,
…). On a hit it stops OpenCode, rotates the exit, and resumes the chat.

## Config

Created at first run:

```
${XDG_CONFIG_HOME:-~/.config}/opencode-infinite/config.env
```

Every option is editable from the in-app **Settings** menu (App, Connection, Tor,
Proxies, Rotation, Watcher, Logs) or by hand. Override the whole state directory
with `OCI_STATE=/path/to/dir`.

`CLEAR_LOG_ON_CLOSE=1` (the default, Settings → Logs) deletes `launcher.log`
when a session closes; set it to `0` to keep the log across sessions.

## Security notes

- **Unattended `RESUME_AUTO=1` (default):** limit-triggered resumes run `opencode run --auto … continue` without prompting, so prompt injection via the repo, transcript, or tool output can get actions auto-approved while you are away; set `RESUME_AUTO=0` to require approval.
- **Proxy credentials in the environment:** the route URL is exported as `HTTP_PROXY`/`HTTPS_PROXY`/`ALL_PROXY` (both cases) to OpenCode and its tools, so a credentialed `STATIC_PROXY` is exposed to every child process (and stored plain in `config.env`); it is redacted only in `launcher.log`.
- **Resume output:** each resume overwrites `${OCI_STATE:-${XDG_CONFIG_HOME:-~/.config}/opencode-infinite}/resume.out` and `resume.err` with that run's stdout/stderr; they persist after close until the next resume, so treat/delete them as sensitive session output.

## Requirements

- Linux, `bash` ≥ 4, `curl`, `coreutils`
- `opencode` in `PATH` for the CLI target (or the usual `~/.local/bin`,
  `~/.opencode/bin`, npm dirs)
- `opencode-desktop` in `PATH` or a known app dir for the desktop target
- Optional per route: `warp-cli`, `tor`+`privoxy`
- For the GUI: `python3` with PyGObject and WebKit2GTK
  (`python3-gi` + `gir1.2-webkit2-4.1` on Debian/Ubuntu, `python-gobject` +
  `webkit2gtk-4.1` on Arch). No pip install.

No package is ever auto-installed. The status screen tells you what is missing;
you install it.

### Installing WARP

The launcher can install Cloudflare WARP for you:

```bash
./opencode-infinite.sh --install-warp
```

It detects the package manager and does the right thing per distro:

- **Arch / CachyOS / Manjaro** — `cloudflare-warp-bin` from the AUR (uses `yay`/`paru` if present, else clones the AUR PKGBUILD and runs `makepkg -si`; needs `base-devel` + `git`).
- **Debian / Ubuntu / Mint** — adds Cloudflare's apt repo (`pkg.cloudflareclient.com`) and installs `cloudflare-warp`.
- **Fedora / RHEL / Rocky** — imports Cloudflare's rpm repo and installs `cloudflare-warp`.
- **openSUSE** — adds the rpm repo via `zypper`.

It then enables `warp-svc`. First WARP run registers the device automatically. It's also item **6 · Install WARP** in the menu. Requires `sudo` (it will prompt).

## Speed — fast IP rotation

The default rotation used to be slow because every hop re-probed one proxy at a
time and WARP always paid for a full re-registration. Both are fixed:

- **Proxy pool (fastest):** the list is probed **in parallel** (`PROXY_PARALLEL`,
  default 8) and good proxies are cached in `proxies.good`. After the first warm
  pass, each rotation is an **O(1) pop** off the cache — no network on the hot
  path. The cache is refreshed when older than `PROXY_CACHE_TTL`. `PROXY_PARALLEL`
  is the single biggest lever: 25 proxies at 8-wide is ~3× faster than serial.
- **WARP fast reconnect:** `WARP_FAST=1` bounces the tunnel (`disconnect`→`connect`,
  ~1–3 s) and checks whether the exit IP actually changed. Only if it stayed the
  same does it fall back to the slow `registration delete` + `new`. Set
  `WARP_FAST=0` to force full re-registration every time.
- **Rotating gateway (instant):** set `STATIC_PROXY` to a fixed or rotating proxy
  URL (`http://user:pass@host:port`). Every request already comes from a fresh
  exit, so "rotation" is free — no re-dial, no probe. This is the fastest option
  if you have a paid rotating endpoint.
- **Shorter probes:** `TRACE_TIMEOUT` (default 5 s) caps the trace/gateway check
  so a dead hop fails fast instead of stalling the whole round.

| Setting | Default | Effect |
|---------|---------|--------|
| `PROXY_PARALLEL` | 8 | proxies probed at once |
| `PROXY_CACHE_TTL` | 600 | how long a warm proxy stays trusted |
| `WARP_FAST` | 1 | reconnect before re-registering |
| `STATIC_PROXY` | *(off)* | fixed/rotating gateway URL |
| `TRACE_TIMEOUT` | 5 | seconds per trace/gateway probe |

**Honest note on WARP:** Cloudflare ties a WARP exit IP to its registration, so a
bare reconnect often returns the *same* IP. The fast path tries it first and only
re-registers when it must; there is no free lunch on WARP specifically. For
genuinely instant rotation, a rotating proxy gateway (`STATIC_PROXY`) or a warm
proxy pool beats WARP every time.

## Testing

```bash
bash test.sh
```

Runs 73 checks against the real launcher functions with a stubbed `opencode` and
no network: config round-trip, validation, IP parsing, target matching, the
rotation retry/give-up loop, fresh-vs-stale limit classification, a full
session that hits a limit and resumes, desktop target discovery, the
machine-readable flags the GUI uses, whole-PC scan and `.desktop` detection,
GUI menu-entry/self-install, lone-`.sh` bootstrap and remote-update
preservation, multi-country targets, log trimming, CLI/desktop flags plumbing,
rotation caps, on-close resume and notifications, `--clear-notify` dismissal,
the `OCI_MAX_ROTATIONS` override, launcher-log cleanup on close with
desktop-limit `continue` via the CLI, and final-drain scan / session-pinning /
cap-normalization / CLI-log resume-scan unit checks. Expects
`total=73 pass=73 fail=0` (71 if `python3` is absent — two checks are
python3-gated).

## License

See `upstream/LICENSE`. This launcher is a clean-room Linux rewrite of the
upstream `opencode-infinite.sh`.
