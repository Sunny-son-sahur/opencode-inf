#!/usr/bin/env python3
# OpenCode Infinite GUI — GTK3 + WebKit2 shell around opencode-infinite.sh.
#
# Zero pip installs: uses the system PyGObject / WebKit2GTK stack. If WebKit2
# is missing it falls back to the default browser. Serves a small local JSON API
# on 127.0.0.1 and renders the black/white UI from gui/web/.
#
# Run:  python3 opencode-gui.py [--x11] [--browser] [--port N]

from __future__ import annotations

import fnmatch
import json
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import threading
import time
import webbrowser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

APP_DIR = Path(__file__).resolve().parent
SCRIPT = APP_DIR / "opencode-infinite.sh"
WEB_DIR = APP_DIR / "gui" / "web"

STATE_DIR = Path(
    os.environ.get("OCI_STATE")
    or (Path(os.environ.get("XDG_CONFIG_HOME", str(Path.home() / ".config"))) / "opencode-infinite")
)
CONF = STATE_DIR / "config.env"
LAUNCHER_LOG = STATE_DIR / "launcher.log"
MAX_LINES = 4000

LOCK = threading.RLock()
OUTPUT: list[dict] = []
NEXT_SEQ = 1


# --------------------------------------------------------------------------- output
def emit(src: str, line: str) -> None:
    global NEXT_SEQ
    line = line.rstrip("\r\n")
    with LOCK:
        OUTPUT.append({"n": NEXT_SEQ, "src": src, "line": line, "t": time.time()})
        NEXT_SEQ += 1
        if len(OUTPUT) > MAX_LINES:
            del OUTPUT[:1000]


PRIMED_TAIL_LINES: list[str] = []  # seeded by prime_output, used as the Tailer's initial anchor


def prime_output() -> None:
    if not LAUNCHER_LOG.exists():
        emit("gui", "OpenCode Infinite GUI ready.")
        return
    try:
        with LAUNCHER_LOG.open("r", encoding="utf-8", errors="replace") as fh:
            lines = fh.readlines()[-160:]
        for line in lines:
            emit("launcher", line)
        PRIMED_TAIL_LINES.extend(ln.rstrip("\n") for ln in lines[-5:])
    except OSError:
        pass
    emit("gui", "OpenCode Infinite GUI ready.")


# --------------------------------------------------------------------------- config / schema
def run_bash(args: list[str], timeout: float = 25) -> subprocess.CompletedProcess:
    env = os.environ.copy()
    env["OCI_GUI"] = "1"
    return subprocess.run(
        ["bash", str(SCRIPT), *args],
        capture_output=True,
        text=True,
        timeout=timeout,
        env=env,
    )


def read_schema() -> tuple[list[dict], str]:
    schema: list[dict] = []
    version = "?"
    try:
        r = run_bash(["--settings-json"], timeout=10)
        if r.returncode == 0:
            schema = json.loads(r.stdout)
    except Exception:
        schema = []
    try:
        r = run_bash(["--version"], timeout=10)
        if r.returncode == 0 and r.stdout.strip():
            version = r.stdout.strip().split()[-1]
    except Exception:
        pass
    return schema, version


SCHEMA, VERSION = read_schema()
SETTINGS = {f["key"]: f.get("value", "") for f in SCHEMA}


def field_for(key: str) -> dict | None:
    return next((f for f in SCHEMA if f["key"] == key), None)


def validate(key: str, value: str) -> tuple[bool, str]:
    f = field_for(key)
    if not f:
        return False, f"unknown setting: {key}"
    if "\n" in value or "\r" in value:
        return False, "value cannot contain a newline"
    typ = f.get("type", "text")
    if typ == "bool":
        if value not in ("0", "1"):
            return False, "expected 0 or 1"
    elif typ == "num":
        if not re.fullmatch(r"[0-9]+", value):
            return False, "expected a whole number"
        lo, hi = (int(x) for x in f.get("opts", "0:999999").split(":", 1))
        if not (lo <= int(value) <= hi):
            return False, f"must be between {lo} and {hi}"
    elif typ == "enum":
        opts = f.get("opts", "").split(",")
        if value not in opts:
            return False, f"must be one of {', '.join(opts)}"
    elif typ == "key":
        if not re.fullmatch(r"[A-Za-z]", value):
            return False, "expected one letter"
    return True, ""


def save_setting(key: str, value: str) -> tuple[bool, str]:
    ok, err = validate(key, value)
    if not ok:
        return False, err
    try:
        STATE_DIR.mkdir(parents=True, exist_ok=True)
        os.chmod(STATE_DIR, 0o700)
        lines: list[str] = []
        if CONF.exists():
            lines = CONF.read_text(encoding="utf-8", errors="replace").splitlines()
        out = []
        found = False
        for line in lines:
            if line.startswith(key + "="):
                out.append(f"{key}={value}")
                found = True
            else:
                out.append(line)
        if not found:
            out.append(f"{key}={value}")
        tmp = CONF.with_suffix(".tmp")
        tmp.write_text("\n".join(out) + "\n", encoding="utf-8")
        os.chmod(tmp, 0o600)
        tmp.replace(CONF)
    except OSError as exc:
        return False, str(exc)
    SETTINGS[key] = value
    return True, ""


# --------------------------------------------------------------------------- discovery
# Mirrors opencode-infinite.sh: explicit -> PATH -> known dirs (incl. nested, e.g.
# /opt/OpenCode/ai.opencode) -> .desktop Exec lines -> flatpak/snap -> running
# processes -> cache (state/detected.env, shared with the bash launcher) ->
# bounded whole-PC scan. Scored candidates: production beats a Dev build.
DETECT_CACHE = STATE_DIR / "detected.env"
SCAN_LOCK = threading.Lock()
CLI_NAMES = ("opencode", "opencode-cli", "opencode.exe")
DESKTOP_NAMES = ("opencode-desktop", "opencode-desktop.AppImage", "OpenCode", "OpenCode.AppImage", "ai.opencode", "ai.opencode.desktop")
_DESKTOP_PATTERNS = (
    "opencode-desktop", "opencode-desktop.AppImage", "OpenCode", "OpenCode.AppImage",
    "ai.opencode", "ai.opencode.desktop", "ai.opencode.*", "opencode-desktop.*",
    "OpenCode.*", "*opencode*desktop*.AppImage", "*OpenCode*.AppImage",
)


def _head_text(p: Path, limit: int = 65536) -> str:
    try:
        with p.open("rb") as fh:
            return fh.read(limit).decode("utf-8", errors="ignore")
    except OSError:
        return ""


def _is_launcher_shim(p: Path) -> bool:
    try:
        if p.stat().st_size >= 1048576:  # real binaries are ~200 MB; only scan small files
            return False
    except OSError:
        return True
    text = _head_text(p)
    return "opencode-infinite" in text or "opencodeoc" in text


def _resolved(p) -> str:
    return str(Path(p).resolve())


def _name_ok(kind: str, p) -> bool:
    base = Path(p).name
    if kind == "cli":
        return base in CLI_NAMES
    return any(fnmatch.fnmatchcase(base, pat) for pat in _DESKTOP_PATTERNS)


def _valid(kind: str, p) -> bool:
    try:
        path = Path(p)
        if not path.is_file() or not os.access(path, os.X_OK):
            return False
        if _resolved(path) == _resolved(SCRIPT):
            return False
        return not _is_launcher_shim(path) and _name_ok(kind, path)
    except OSError:
        return False


def _cache_get(key: str) -> str | None:
    try:
        for line in DETECT_CACHE.read_text(encoding="utf-8", errors="ignore").splitlines():
            if line.startswith(key + "="):
                value = line[len(key) + 1:]
                if value and Path(value).is_file() and os.access(value, os.X_OK):
                    return value
    except OSError:
        pass
    return None


def _cache_put(key: str, value: str) -> None:
    try:
        lines: list[str] = []
        if DETECT_CACHE.is_file():
            lines = [
                ln for ln in DETECT_CACHE.read_text(encoding="utf-8", errors="ignore").splitlines()
                if not ln.startswith(key + "=")
            ]
        lines.append(f"{key}={value}")
        tmp = DETECT_CACHE.with_suffix(".tmp")
        tmp.write_text("\n".join(lines) + "\n", encoding="utf-8")
        tmp.replace(DETECT_CACHE)
    except OSError:
        pass


def _accept_cli(p) -> str:
    rp = _resolved(p)
    _cache_put("OC_DETECTED", rp)
    return rp


def _accept_desktop(p) -> str:
    rp = _resolved(p)
    _cache_put("DESKTOP_DETECTED", rp)
    return rp


def _scan_timeout() -> int:
    try:
        return max(5, min(600, int(SETTINGS.get("SCAN_TIMEOUT") or 90)))
    except (TypeError, ValueError):
        return 90


def _whole_scan_enabled() -> bool:
    return str(SETTINGS.get("WHOLE_PC_SCAN", "1")) not in ("0", "false", "False", "")


def _score(kind: str, p) -> int:
    path = str(p)
    lower = path.lower()
    base = Path(path).name
    if ".bak" in lower or "/backup/" in lower or "/backups/" in lower:
        return -10**9
    try:
        size = Path(path).stat().st_size
    except OSError:
        size = 0
    s = 0
    if kind == "cli":
        s += {"opencode": 60, "opencode-cli": 45, "opencode.exe": 40}.get(base, 0)
        if "/bin/" in path:
            s += 20
        if "node_modules/@opencode/" in lower:
            s += 20
        if any(seg in lower for seg in (".local/bin/", ".opencode/bin/", ".npm-global/bin/")):
            s += 15
        if size > 10485760:
            s += 10
        if size < 1024:
            s -= 20
    else:
        if base == "ai.opencode":
            s += 60
        elif base == "opencode-desktop":
            s += 55
        elif base == "OpenCode":
            s += 50
        elif base.startswith("ai.opencode."):
            s += 45
        elif base.endswith(".AppImage"):
            s += 40
        else:
            s += 30
        home = str(Path.home())
        if path.startswith("/opt/"):
            s += 25
        elif path.startswith("/usr/"):
            s += 15
        elif path.startswith(home + "/.local/bin/"):
            s += 20
        elif path.startswith(home + "/Applications/"):
            s += 10
        if "Downloads" in path:
            s -= 5
        if "opencode" in lower:
            s += 15
        if fnmatch.fnmatchcase(base, "*.dev") or fnmatch.fnmatchcase(base, "*.dev.*"):
            s -= 40  # a Dev build loses to the production binary
        if " dev/" in lower or "/dev/" in lower:
            s -= 20
        if size > 10485760:
            s += 10
    return s


def _pick_best(kind: str, cands) -> str | None:
    valid = [c for c in cands if _valid(kind, c) and _score(kind, c) > -10**8]
    if not valid:
        return None
    valid.sort(key=lambda c: _score(kind, c), reverse=True)
    return _resolved(valid[0])


def _scan_known(kind: str, bases) -> str | None:
    cands: list[str] = []
    for base in bases:
        b = Path(base)
        if not b.is_dir():
            continue
        try:
            entries = list(b.iterdir())
        except OSError:
            continue
        for p in entries:
            if _valid(kind, p):
                cands.append(str(p))
            try:
                if p.is_dir() and not p.is_symlink():
                    for q in p.iterdir():
                        if _valid(kind, q):
                            cands.append(str(q))
            except OSError:
                pass
    return _pick_best(kind, cands)


def _scan_running(kind: str) -> str | None:
    cands: list[str] = []
    for exe in Path("/proc").glob("[0-9]*/exe"):
        try:
            target = os.readlink(exe)
        except OSError:
            continue
        if target.endswith(" (deleted)"):
            target = target[: -len(" (deleted)")]
        if _valid(kind, target):
            cands.append(target)
    return _pick_best(kind, cands)


def _desktop_exec_tokens(f: Path) -> list[str]:
    for line in _head_text(f).splitlines():
        if line.startswith("Exec="):
            try:
                toks = shlex.split(line[5:].strip())
            except ValueError:
                return []
            while toks and (toks[0] == "env" or re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", toks[0])):
                toks.pop(0)
            return toks
    return []


def _scan_desktop_files() -> str | None:
    home = Path.home()
    dirs = [
        Path("/usr/share/applications"),
        home / ".local/share/applications",
        Path("/var/lib/flatpak/exports/share/applications"),
        home / ".local/share/flatpak/exports/share/applications",
    ]
    cands: list[str] = []
    flatpak_cmd: str | None = None
    for d in dirs:
        if not d.is_dir():
            continue
        try:
            files = sorted(d.glob("*.desktop"))
        except OSError:
            continue
        for f in files:
            if "opencode" not in _head_text(f).lower():
                continue
            toks = _desktop_exec_tokens(f)
            if not toks:
                continue
            if _valid("desktop", toks[0]):
                cands.append(toks[0])
            elif Path(toks[0]).name == "flatpak" and flatpak_cmd is None and "run" in toks:
                idx = toks.index("run") + 1
                while idx < len(toks) and toks[idx].startswith("-"):
                    idx += 1
                if idx < len(toks) and "opencode" in toks[idx].lower():
                    flatpak_cmd = f"flatpak run {toks[idx]}"
    return _pick_best("desktop", cands) or flatpak_cmd


def _whole_pc_scan(kind: str) -> str | None:
    roots_env = os.environ.get("OCI_SCAN_ROOTS", "")
    roots = [r for r in roots_env.split(":") if r] or ["/"]
    names = list(CLI_NAMES) if kind == "cli" else list(DESKTOP_NAMES) + [
        "opencode-desktop*.AppImage", "OpenCode*.AppImage",
        "*opencode*desktop*.AppImage", "*OpenCode*.desktop*.AppImage",
    ]
    name_expr: list[str] = ["("]
    for i, n in enumerate(names):
        if i:
            name_expr.append("-o")
        name_expr += ["-name", n]
    name_expr.append(")")
    find_args = [
        "find", *roots,
        "(", "-path", "/proc", "-o", "-path", "/sys", "-o", "-path", "/dev",
        "-o", "-path", "/run", "-o", "-path", "/var/lib/docker",
        "-o", "-path", str(STATE_DIR), "-o", "-name", ".cache",
        "-o", "-name", "Library", "-o", "-name", "Temp", "-o", "-name", ".git", ")", "-prune",
        "-o", "(", "-type", "f", "-o", "-type", "l", ")", *name_expr, "-print",
    ]
    t = _scan_timeout()
    cmd = ["timeout", "-k", "5", str(t), *find_args] if shutil.which("timeout") else find_args
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=t + 15, errors="ignore")
        lines = r.stdout.splitlines()
    except Exception:
        return None
    cands = [c for c in lines if _valid(kind, c) and _score(kind, c) > -10**8]
    if not cands:
        return None
    cands.sort(key=lambda c: _score(kind, c), reverse=True)
    if kind == "cli":
        for cand in cands[:5]:
            try:
                v = subprocess.run([cand, "--version"], capture_output=True, text=True, timeout=5, errors="ignore")
                if (v.stdout + v.stderr).strip():
                    return _resolved(cand)
            except Exception:
                continue
    return _resolved(cands[0])


def find_cli() -> str | None:
    explicit = SETTINGS.get("CLI_BIN", "")
    if explicit:
        if _valid("cli", explicit):
            return _accept_cli(explicit)
        found = shutil.which(explicit)
        if found and _valid("cli", found):
            return _accept_cli(found)
    home = Path.home()
    dirs = os.environ.get("PATH", "").split(":")
    dirs += [
        str(home / ".local/bin"),
        str(home / ".opencode/bin"),
        str(home / ".bun/bin"),
        str(home / ".npm-global/bin"),
        str(home / ".cargo/bin"),
        str(home / "bin"),
        str(home / ".npm-global/lib/node_modules/@opencode/cli/bin"),
        str(home / ".local/lib/node_modules/@opencode/cli/bin"),
    ]
    for d in dirs:
        if not d:
            continue
        for name in CLI_NAMES:
            p = Path(d) / name
            if _valid("cli", p):
                return _accept_cli(p)
    found = _scan_known("cli", [
        str(home / ".config/ai.opencode.desktop/cli"),
        str(home / ".local/bin"),
        "/usr/local/bin",
        "/usr/bin",
    ])
    if found:
        return _accept_cli(found)
    found = _scan_running("cli")
    if found:
        return _accept_cli(found)
    cached = _cache_get("OC_DETECTED")
    if cached and _valid("cli", cached):
        return _accept_cli(cached)
    if _whole_scan_enabled():
        with SCAN_LOCK:
            cached = _cache_get("OC_DETECTED")
            if cached and _valid("cli", cached):
                return _accept_cli(cached)
            found = _whole_pc_scan("cli")
            if found:
                return _accept_cli(found)
    return None


def find_desktop() -> str | None:
    explicit = SETTINGS.get("DESKTOP_BIN", "")
    if explicit:
        if os.path.isfile(explicit) and os.access(explicit, os.X_OK):
            return _accept_desktop(explicit)
        found = shutil.which(explicit)
        if found:
            return _accept_desktop(found)
    home = Path.home()
    for name in DESKTOP_NAMES:
        spec = shutil.which(name)
        if spec and _valid("desktop", spec):
            return _accept_desktop(spec)
    for d in os.environ.get("PATH", "").split(":") + [
        str(home / ".local/bin"), str(home / "Applications"), str(home / "Downloads"),
    ]:
        if not d or not os.path.isdir(d):
            continue
        try:
            for pat in ("opencode-desktop*.AppImage", "OpenCode*.AppImage", "ai.opencode*"):
                for p in sorted(Path(d).glob(pat)):
                    if _valid("desktop", p):
                        return _accept_desktop(p)
        except OSError:
            pass
    found = _scan_known("desktop", [
        str(home / ".local/bin"), str(home / "Applications"), str(home / "Downloads"),
        str(home / "Desktop"), str(home / ".local/opt"), str(home / "opt"),
        "/opt", "/usr/local/bin", "/usr/bin",
    ])
    if found:
        return _accept_desktop(found)
    found = _scan_desktop_files()
    if found:
        return found if " " in found and not Path(found).is_file() else _accept_desktop(found)
    try:
        for app_id in ("ai.opencode.OpenCode", "ai.opencode.desktop"):
            r = subprocess.run(["flatpak", "info", app_id], capture_output=True, timeout=5)
            if r.returncode == 0:
                return f"flatpak run {app_id}"
    except Exception:
        pass
    try:
        if shutil.which("snap"):
            r = subprocess.run(["snap", "list", "opencode-desktop"], capture_output=True, timeout=5)
            if r.returncode == 0:
                return "snap run opencode-desktop"
    except Exception:
        pass
    found = _scan_running("desktop")
    if found:
        return _accept_desktop(found)
    cached = _cache_get("DESKTOP_DETECTED")
    if cached and _valid("desktop", cached):
        return _accept_desktop(cached)
    if _whole_scan_enabled():
        with SCAN_LOCK:
            cached = _cache_get("DESKTOP_DETECTED")
            if cached and _valid("desktop", cached):
                return _accept_desktop(cached)
            found = _whole_pc_scan("desktop")
            if found:
                return _accept_desktop(found)
    return None


def find_terminal() -> list[str] | None:
    choices = [
        ("alacritty", ["-e", "bash", "-lc"]),
        ("kitty", ["bash", "-lc"]),
        ("xterm", ["-e", "bash", "-lc"]),
        ("konsole", ["-e", "bash", "-lc"]),
        ("gnome-terminal", ["--", "bash", "-lc"]),
        ("xfce4-terminal", ["-x", "bash", "-lc"]),
        ("x-terminal-emulator", ["-e", "bash", "-lc"]),
    ]
    for name, tail in choices:
        p = shutil.which(name)
        if p:
            return [p, *tail]
    return None


# --------------------------------------------------------------------------- session
class Session:
    proc: subprocess.Popen | None = None
    running = False
    mode: str | None = None
    exit_code: int | None = None
    target: str = ""
    route: str = ""
    folder: str = ""
    started: float | None = None
    terminal_name: str = ""
    max_rotations: int | None = None

    def snapshot(self) -> dict:
        with LOCK:
            return {
                "running": self.running,
                "mode": self.mode,
                "exit_code": self.exit_code,
                "target": self.target,
                "route": self.route,
                "folder": self.folder,
                "started": self.started,
                "terminal": self.terminal_name,
                "max_rotations": self.max_rotations,
            }


SESSION = Session()


def _pump(pipe, src: str) -> None:
    try:
        for line in pipe:
            emit(src, line)
    except Exception:
        pass
    finally:
        try:
            pipe.close()
        except Exception:
            pass


def _waiter(proc: subprocess.Popen, mode: str) -> None:
    rc = proc.wait()
    with LOCK:
        if SESSION.proc is proc:
            SESSION.running = False
            SESSION.exit_code = rc
            SESSION.proc = None
    if mode == "embedded":
        emit("gui", f"session ended — exit code {rc}")


def _parse_max_rotations(payload: dict) -> tuple[int | None, str | None]:
    """Per-launch MAX_ROTATIONS override: None = use the saved setting."""
    raw = payload.get("max_rotations")
    if raw is None or raw == "":
        return None, None
    if isinstance(raw, bool):
        return None, "max_rotations must be a whole number between 0 and 100"
    try:
        n = int(raw)
    except (TypeError, ValueError):
        return None, "max_rotations must be a whole number between 0 and 100"
    if isinstance(raw, float) and raw != n:
        return None, "max_rotations must be a whole number between 0 and 100"
    if not 0 <= n <= 100:
        return None, "max_rotations must be between 0 and 100 (0 = unlimited)"
    return n, None


def _session_env(max_rotations: int | None) -> dict:
    env = os.environ.copy()
    env["OCI_GUI"] = "1"
    if max_rotations is not None:
        env["OCI_MAX_ROTATIONS"] = str(max_rotations)
    return env


def build_args(target: str, route: str, rotate: bool, flags: list[str]) -> list[str]:
    args: list[str] = ["--desktop" if target == "DESKTOP" else "--cli"]
    args += ["--preset", route.lower()]
    if rotate and route != "NONE":
        args.append("--new-ip")
    args.append("--")
    if target == "DESKTOP":
        args += flags
    return args


def start_session(payload: dict) -> tuple[bool, str, dict]:
    with _STOP_LOCK:  # same lock as stop: never install a proc a concurrent stop then clobbers/kills
        return _start_session_locked(payload)


def _start_session_locked(payload: dict) -> tuple[bool, str, dict]:
    with LOCK:
        if SESSION.running and SESSION.proc and SESSION.proc.poll() is None:
            return False, "a session is already running", {}
    folder = str(payload.get("folder", "")).strip()
    if not folder:
        return False, "choose a folder first", {}
    folder = os.path.abspath(os.path.expanduser(folder))
    if not os.path.isdir(folder):
        return False, f"not a folder: {folder}", {}
    target = payload.get("target", "CLI")
    if target not in ("CLI", "DESKTOP"):
        return False, "target must be CLI or DESKTOP", {}
    route = payload.get("route", "NONE")
    if route not in ("WARP", "TOR", "PROXY", "NONE"):
        return False, "route must be WARP, TOR, PROXY or NONE", {}
    rotate = bool(payload.get("rotate"))
    max_rotations, max_err = _parse_max_rotations(payload)
    if max_err:
        return False, max_err, {}
    desktop_flags = str(payload.get("desktop_flags", "")).strip()
    try:
        flags = shlex.split(desktop_flags) if desktop_flags and target == "DESKTOP" else []
    except ValueError as exc:
        return False, f"bad desktop flags: {exc}", {}

    args = build_args(target, route, rotate, flags)
    env = _session_env(max_rotations)

    with LOCK:
        SESSION.exit_code = None
        SESSION.target = target
        SESSION.route = route
        SESSION.folder = folder
        SESSION.started = time.time()
        SESSION.max_rotations = max_rotations

    emit("gui", f"── {target} · {route} · {folder}" + (" · rotate" if rotate and route != "NONE" else "")
         + (f" · max-rotations={max_rotations}" if max_rotations is not None else ""))

    if target == "CLI":
        term = find_terminal()
        if not term:
            with LOCK:
                SESSION.running = False
            return False, "no terminal emulator found (install alacritty, kitty, konsole or xterm)", {}
        inner = "cd " + shlex.quote(folder) + " && exec " + shlex.join(["bash", str(SCRIPT), *args])
        try:
            proc = subprocess.Popen(
                [*term[:-1], term[-1], inner],
                cwd=folder,
                env=env,
                start_new_session=True,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
        except OSError as exc:
            with LOCK:
                SESSION.running = False
            return False, str(exc), {}
        with LOCK:
            SESSION.proc = proc
            SESSION.running = True
            SESSION.mode = "terminal"
            SESSION.terminal_name = Path(term[0]).name
        emit("gui", f"CLI session opened in {Path(term[0]).name}. Close that window when done.")
        return True, "", SESSION.snapshot()

    try:
        proc = subprocess.Popen(
            ["bash", str(SCRIPT), *args],
            cwd=folder,
            env=env,
            start_new_session=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            errors="replace",
            bufsize=1,
        )
    except OSError as exc:
        with LOCK:
            SESSION.running = False
        return False, str(exc), {}

    with LOCK:
        SESSION.proc = proc
        SESSION.running = True
        SESSION.mode = "embedded"
    threading.Thread(target=_pump, args=(proc.stdout, "stdout"), daemon=True).start()
    threading.Thread(target=_pump, args=(proc.stderr, "stderr"), daemon=True).start()
    threading.Thread(target=_waiter, args=(proc, "embedded"), daemon=True).start()
    return True, "", SESSION.snapshot()


def _clear_limit_notification() -> None:  # Stop dismisses the limit popup, if one is up
    try:
        run_bash(["--clear-notify"], timeout=5)
    except Exception:
        pass


_STOP_LOCK = threading.Lock()


def stop_session() -> tuple[bool, str]:
    with _STOP_LOCK:  # serialize concurrent Stop clicks (clear + kill sequence)
        return _stop_session_locked()


def _stop_session_locked() -> tuple[bool, str]:
    _clear_limit_notification()
    with LOCK:
        proc = SESSION.proc
        running = SESSION.running
    if not proc or not running:
        with LOCK:
            SESSION.running = False
        return True, ""
    emit("gui", "stopping session...")
    try:
        os.killpg(proc.pid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    except PermissionError as exc:
        return False, str(exc)
    for _ in range(20):
        if proc.poll() is not None:
            break
        time.sleep(0.1)
    if proc.poll() is None:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    _clear_limit_notification()  # again: a limit may have fired during the grace window
    try:
        proc.wait(timeout=2)
    except Exception:
        pass
    with LOCK:
        if SESSION.proc is proc:  # don't clobber a session started meanwhile
            SESSION.exit_code = proc.poll()
            SESSION.running = False
            SESSION.proc = None
    return True, ""


# --------------------------------------------------------------------------- status / rotate
def get_status() -> dict:
    out = {
        "ok": False,
        "raw": "",
        "error": "",
        "app": None,
        "app_path": None,
        "routes": {},
        "exit": None,
        "cli": find_cli(),
        "desktop": find_desktop(),
        "paths": {"config": str(CONF), "state": str(STATE_DIR), "log": str(LAUNCHER_LOG)},
    }
    try:
        r = run_bash(["--status"], timeout=30)
    except subprocess.TimeoutExpired:
        out["error"] = "status timed out (route probe)"
        return out
    out["raw"] = r.stdout
    if r.returncode != 0:
        out["error"] = r.stderr.strip() or f"status exited {r.returncode}"
    for line in r.stdout.splitlines():
        s = line.strip()
        if s.startswith("app:"):
            rest = s[4:].strip()
            if "—" in rest:
                kind, path = rest.split("—", 1)
                out["app"] = kind.strip()
                out["app_path"] = path.strip()
            else:
                out["app"] = rest
        elif re.match(r"^(WARP|TOR|PROXY|NONE)\s", s):
            parts = s.split(None, 1)
            if len(parts) == 2:
                out["routes"][parts[0]] = parts[1].strip()
        elif s.startswith("current exit:"):
            out["exit"] = s.split(":", 1)[1].strip()
    out["ok"] = bool(out["app"]) or bool(out["routes"])
    return out


def rotate(payload: dict) -> tuple[bool, str, str]:
    route = payload.get("route", "NONE")
    if route not in ("WARP", "TOR", "PROXY"):
        return False, "pick WARP, TOR or PROXY to rotate", ""
    emit("gui", f"rotating {route}...")
    try:
        r = run_bash(["--preset", route.lower(), "--rotate"], timeout=240)
    except subprocess.TimeoutExpired:
        return False, "rotation timed out", ""
    text = (r.stdout + r.stderr).strip()
    if r.returncode != 0:
        return False, text or "rotation failed", ""
    m = re.search(r"new exit:\s*(\S+)", text)
    ip = m.group(1) if m else ""
    emit("gui", f"new exit: {ip or 'unknown'}")
    return True, "", ip


# --------------------------------------------------------------------------- browse
def browse(path: str) -> dict:
    if not path:
        path = str(Path.home())
    path = os.path.abspath(os.path.expanduser(path))
    if not os.path.isdir(path):
        return {"ok": False, "error": f"not a folder: {path}"}
    dirs = []
    try:
        with os.scandir(path) as it:
            for entry in it:
                try:
                    if entry.is_dir():
                        dirs.append(
                            {
                                "name": entry.name,
                                "path": os.path.join(path, entry.name),
                                "hidden": entry.name.startswith("."),
                            }
                        )
                except OSError:
                    continue
    except PermissionError:
        return {"ok": False, "error": f"permission denied: {path}"}
    except OSError as exc:
        return {"ok": False, "error": str(exc)}
    dirs.sort(key=lambda d: (d["hidden"], d["name"].lower()))
    return {
        "ok": True,
        "path": path,
        "parent": os.path.dirname(path) if path != "/" else None,
        "home": str(Path.home()),
        "dirs": dirs,
    }


# --------------------------------------------------------------------------- tailer
class Tailer(threading.Thread):
    def __init__(self) -> None:
        super().__init__(daemon=True)
        self._stop = threading.Event()

    def stop(self) -> None:
        self._stop.set()

    def run(self) -> None:
        pos = 0
        ino: int | None = None
        last_lines: list[str] = list(PRIMED_TAIL_LINES[-5:])  # anchor for resuming after trim/replace
        try:
            if LAUNCHER_LOG.exists():
                st = LAUNCHER_LOG.stat()
                pos = st.st_size
                ino = st.st_ino
        except OSError:
            pos = 0

        def emit_chunk(lines: list[str]) -> None:
            for ln in lines:
                emit("launcher", ln)
                last_lines.append(ln)
            del last_lines[:-5]

        while not self._stop.is_set():
            try:
                try:
                    fh = LAUNCHER_LOG.open("r", encoding="utf-8", errors="replace")
                except OSError:
                    pos = 0
                    ino = None
                    self._stop.wait(0.7)
                    continue
                with fh:
                    fst = os.fstat(fh.fileno())  # decide on the opened fd: no stat->open race
                    if ino is not None and (fst.st_ino != ino or fst.st_size < pos):
                        # Replaced (trim mv) or truncated in place: resume after the
                        # last lines we already emitted, if they're still present.
                        lines = [ln.rstrip("\n") for ln in fh.readlines()]
                        anchor = last_lines[-5:]
                        start = len(lines)  # anchor aged out: skip backlog rather than duplicate it
                        if anchor:
                            for i in range(len(lines) - len(anchor), -1, -1):
                                if lines[i:i + len(anchor)] == anchor:
                                    start = i + len(anchor)
                                    break
                            else:
                                if fst.st_size < pos:  # fresh smaller file: genuine recreate, emit from start
                                    start = 0
                        elif not lines:
                            start = 0
                        emit_chunk(lines[start:])
                        pos = fh.tell()
                    elif ino is None:
                        pos = 0  # genuine recreate after deletion: emit from the start
                        chunk = fh.read()
                        pos = fh.tell()
                        emit_chunk(chunk.splitlines())
                    elif fst.st_size > pos:
                        fh.seek(pos)
                        chunk = fh.read()
                        pos = fh.tell()
                        emit_chunk(chunk.splitlines())
                    ino = fst.st_ino
            except OSError:
                pass
            self._stop.wait(0.7)


TAILER: Tailer | None = None


# --------------------------------------------------------------------------- http
class Handler(BaseHTTPRequestHandler):
    server_version = "OCIGUI/1.0"
    protocol_version = "HTTP/1.1"

    def log_message(self, *args) -> None:  # keep stdout clean
        pass

    def _send(self, code: int, body: bytes, ctype: str) -> None:
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        try:
            self.wfile.write(body)
        except BrokenPipeError:
            pass

    def _json(self, obj, code: int = 200) -> None:
        self._send(code, json.dumps(obj).encode("utf-8"), "application/json; charset=utf-8")

    def _body(self) -> dict:
        try:
            n = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            return {}
        if n <= 0 or n > 1_000_000:
            return {}
        try:
            return json.loads(self.rfile.read(n) or b"{}")
        except (ValueError, OSError):
            return {}

    def do_GET(self) -> None:
        from urllib.parse import urlparse, parse_qs

        parsed = urlparse(self.path)
        route = parsed.path
        qs = parse_qs(parsed.query)
        if route == "/api/state":
            with LOCK:
                lines = list(OUTPUT[-180:])
                last = NEXT_SEQ - 1
            self._json(
                {
                    "version": VERSION,
                    "home": str(Path.home()),
                    "default_folder": (
                        str(Path(SETTINGS["DEFAULT_FOLDER"]))
                        if SETTINGS.get("DEFAULT_FOLDER") and Path(SETTINGS["DEFAULT_FOLDER"]).is_dir()
                        else ""
                    ),
                    "paths": {
                        "config": str(CONF),
                        "state": str(STATE_DIR),
                        "log": str(LAUNCHER_LOG),
                        "script": str(SCRIPT),
                    },
                    "schema": SCHEMA,
                    "settings": dict(SETTINGS),
                    "bin": {"cli": find_cli(), "desktop": find_desktop()},
                    "desktop_flags": "--ozone-platform=x11 --disable-gpu --disable-gpu-compositing --in-process-gpu --no-sandbox"
                    if os.environ.get("WAYLAND_DISPLAY")
                    else "--disable-gpu --disable-gpu-compositing --in-process-gpu",
                    "routes": {
                        "WARP": shutil.which("warp-cli") is not None,
                        "TOR": shutil.which("tor") is not None and shutil.which("privoxy") is not None,
                        "PROXY": shutil.which("curl") is not None,
                        "NONE": True,
                    },
                    "session": SESSION.snapshot(),
                    "lines": lines,
                    "last": last,
                }
            )
            return
        if route == "/api/poll":
            try:
                after = int(qs.get("after", ["0"])[0])
            except ValueError:
                after = 0
            with LOCK:
                lines = [x for x in OUTPUT if x["n"] > after]
                last = NEXT_SEQ - 1
            self._json({"lines": lines, "last": last, "session": SESSION.snapshot()})
            return
        if route == "/api/status":
            self._json(get_status())
            return
        if route == "/api/browse":
            self._json(browse(qs.get("path", [""])[0]))
            return
        if route == "/api/log":
            lines: list[str] = []
            try:
                if LAUNCHER_LOG.exists():
                    with LAUNCHER_LOG.open("r", encoding="utf-8", errors="replace") as fh:
                        lines = fh.readlines()[-600:]
            except OSError:
                pass
            self._json({"path": str(LAUNCHER_LOG), "lines": lines})
            return
        self._serve_static(route)

    def do_POST(self) -> None:
        from urllib.parse import urlparse

        route = urlparse(self.path).path
        payload = self._body()
        if route == "/api/start":
            ok, err, session = start_session(payload)
            self._json({"ok": ok, "error": err, "session": session}, 200 if ok else 400)
            return
        if route == "/api/stop":
            ok, err = stop_session()
            self._json({"ok": ok, "error": err}, 200 if ok else 500)
            return
        if route == "/api/rotate":
            ok, err, ip = rotate(payload)
            self._json({"ok": ok, "error": err, "exit": ip}, 200 if ok else 400)
            return
        if route == "/api/settings":
            key = str(payload.get("key", ""))
            value = str(payload.get("value", ""))
            ok, err = save_setting(key, value)
            self._json({"ok": ok, "error": err, "key": key, "value": value}, 200 if ok else 400)
            return
        self._json({"ok": False, "error": "unknown endpoint"}, 404)

    def _serve_static(self, route: str) -> None:
        rel = "index.html" if route in ("/", "") else route.lstrip("/")
        base = WEB_DIR.resolve()
        p = (WEB_DIR / rel).resolve()
        if base not in p.parents and p != base:
            self._send(403, b"forbidden", "text/plain")
            return
        if not p.is_file():
            self._send(404, b"not found", "text/plain")
            return
        ctypes = {
            ".html": "text/html; charset=utf-8",
            ".css": "text/css; charset=utf-8",
            ".js": "application/javascript; charset=utf-8",
            ".svg": "image/svg+xml",
            ".json": "application/json",
            ".png": "image/png",
        }
        ctype = ctypes.get(p.suffix.lower(), "application/octet-stream")
        try:
            self._send(200, p.read_bytes(), ctype)
        except OSError:
            self._send(500, b"read error", "text/plain")


def _default_port() -> int:  # GUI_PORT setting; 0 = random free port (--port still wins)
    try:
        p = int(SETTINGS.get("GUI_PORT") or 0)
        return p if 0 <= p <= 65535 else 0
    except (TypeError, ValueError):
        return 0


def make_server(port: int = 0) -> ThreadingHTTPServer:
    httpd = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    httpd.daemon_threads = True
    return httpd


# --------------------------------------------------------------------------- gtk shell
def build_window(url: str):
    import gi

    gi.require_version("Gdk", "3.0")
    gi.require_version("Gtk", "3.0")
    gi.require_version("WebKit2", "4.1")
    from gi.repository import Gdk, Gtk, WebKit2

    win = Gtk.Window(title="OpenCode Infinite")
    win.set_default_size(1240, 820)
    win.set_size_request(980, 620)
    win.set_position(Gtk.WindowPosition.CENTER)
    try:
        win.set_icon_from_file(str(APP_DIR / "gui" / "icon.svg"))
    except Exception:
        pass
    win.set_border_width(0)

    web = WebKit2.WebView()
    try:
        web.set_background_color(Gdk.RGBA(0.02, 0.02, 0.02, 1.0))
    except Exception:
        pass
    try:
        ws = web.get_settings()
        ws.set_enable_developer_extras(False)
        ws.set_enable_page_cache(False)
        # The UI is text and flat boxes; software rendering removes the GPU
        # compositing path that can flicker on Wayland/NVIDIA.
        ws.set_hardware_acceleration_policy(WebKit2.HardwareAccelerationPolicy.NEVER)
        ws.set_enable_webgl(False)
    except Exception:
        pass
    web.load_uri(url)
    win.add(web)
    win.show_all()
    return win, Gtk, WebKit2


def main() -> int:
    if "--help" in sys.argv or "-h" in sys.argv:
        print(
            "OpenCode Infinite GUI\n"
            "\n"
            "  opencode-gui.py                 native GTK/WebKit window\n"
            "  opencode-gui.py --x11           force the X11 GDK backend\n"
            "  opencode-gui.py --wayland       force the Wayland GDK backend\n"
            "  opencode-gui.py --compat        disable WebKit DMABUF/compositing (last resort)\n"
            "  opencode-gui.py --browser       serve the UI and open it in a browser\n"
            "  opencode-gui.py --view NAME     start on launch|status|settings|logs\n"
            "  opencode-gui.py --port N        bind the local API to a fixed port\n"
            "\n"
            "On a Wayland session the GUI defaults to XWayland because WebKitGTK can\n"
            "flicker with accelerated compositing. Pass --wayland to opt back in.\n"
            "\n"
            "The GUI drives opencode-infinite.sh; it does not replace it.\n"
        )
        return 0

    if "--x11" in sys.argv:
        os.environ["GDK_BACKEND"] = "x11"
    elif "--wayland" not in sys.argv and os.environ.get("WAYLAND_DISPLAY") and os.environ.get("DISPLAY"):
        # WebKitGTK 4.1 on Wayland can flash the whole window under accelerated
        # compositing. XWayland is the stable path; --wayland keeps the native one.
        os.environ["GDK_BACKEND"] = "x11"
    if "--compat" in sys.argv:
        os.environ["WEBKIT_DISABLE_DMABUF_RENDERER"] = "1"
        os.environ["WEBKIT_DISABLE_COMPOSITING_MODE"] = "1"
    else:
        # Shared-memory rendering is enough for this UI and avoids the DMABUF
        # path that flashes on several Wayland/NVIDIA combinations.
        os.environ.setdefault("WEBKIT_DISABLE_DMABUF_RENDERER", "1")

    if not SCRIPT.is_file():
        print(f"launcher not found: {SCRIPT}", file=sys.stderr)
        return 2

    prime_output()
    global TAILER
    TAILER = Tailer()
    TAILER.start()

    port = _default_port()
    for i, arg in enumerate(sys.argv):
        if arg == "--port" and i + 1 < len(sys.argv):
            try:
                port = int(sys.argv[i + 1])
            except ValueError:
                pass
    view = ""
    for i, arg in enumerate(sys.argv):
        if arg == "--view" and i + 1 < len(sys.argv):
            view = sys.argv[i + 1]
    server = make_server(port)
    url = f"http://127.0.0.1:{server.server_address[1]}/"
    if view in ("launch", "status", "settings", "logs"):
        url += f"?view={view}"
    threading.Thread(target=server.serve_forever, daemon=True).start()

    if "--browser" in sys.argv:
        return run_browser(url, server)

    try:
        win, Gtk, _ = build_window(url)
    except Exception as exc:
        print(f"WebKit2 GUI unavailable ({exc}); opening in the browser.", file=sys.stderr)
        return run_browser(url, server)

    stopping = threading.Event()

    def shutdown() -> None:
        if stopping.is_set():
            return
        stopping.set()
        stop_session()
        if TAILER:
            TAILER.stop()
        try:
            server.shutdown()
        except Exception:
            pass
        try:
            server.server_close()
        except Exception:
            pass

    def on_delete(*_args):
        shutdown()
        Gtk.main_quit()
        return False

    win.connect("delete-event", on_delete)

    def quit_signal(*_args):
        from gi.repository import GLib

        GLib.idle_add(on_delete)
        return True

    signal.signal(signal.SIGINT, quit_signal)
    signal.signal(signal.SIGTERM, quit_signal)

    try:
        Gtk.main()
    except KeyboardInterrupt:
        on_delete()
    finally:
        shutdown()
    return 0


def run_browser(url: str, server: ThreadingHTTPServer) -> int:
    print(f"OpenCode Infinite GUI: {url}")
    try:
        webbrowser.open(url)
    except Exception:
        pass
    try:
        while True:
            time.sleep(1)
    except KeyboardInterrupt:
        pass
    finally:
        stop_session()
        server.shutdown()
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
