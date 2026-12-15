"""On-demand ESP-IDF installer for the lean desktop build.

The lean app ships no ESP-IDF. When an ESP32 sketch is compiled and no
toolchain is configured, this module clones ESP-IDF + arduino-esp32 and runs
Espressif's install.sh into:

    ~/Library/Application Support/Velxio/esp/
        esp-idf/            IDF v5.5.4
        espressif/          IDF_TOOLS_PATH (toolchains, python env)
        arduino-esp32-3/    Arduino core 3.3.10
        config.json         paths, read by the app at launch

The compile job streams the output, so the existing progress card shows the
download instead of an unexplained wait.
"""
from __future__ import annotations

import json
import os
import subprocess
from pathlib import Path
from typing import Any, Callable

IDF_VERSION = "v5.5.4"
CORE_VERSION = "3.3.10"
IDF_REPO = "https://github.com/espressif/esp-idf.git"
CORE_REPO = "https://github.com/espressif/arduino-esp32.git"

ROOT = Path.home() / "Library" / "Application Support" / "Velxio" / "esp"
CONFIG = ROOT / "config.json"


def _paths() -> dict[str, str]:
    return {
        "idf": str(ROOT / "esp-idf"),
        "tools": str(ROOT / "espressif"),
        "arduino": str(ROOT / "arduino-esp32-3"),
    }


def is_installed() -> bool:
    try:
        cfg = json.loads(CONFIG.read_text())
    except (OSError, ValueError):
        return False
    return all(Path(cfg.get(k, "")).is_dir() for k in ("idf", "tools", "arduino"))


def apply_env() -> bool:
    """Put the installed tree into this process's environment."""
    if not is_installed():
        return False
    cfg = json.loads(CONFIG.read_text())
    os.environ["IDF_PATH"] = cfg["idf"]
    os.environ["IDF5_PATH"] = cfg["idf"]
    os.environ["IDF_TOOLS_PATH"] = cfg["tools"]
    os.environ["ARDUINO_ESP32_5_PATH"] = cfg["arduino"]
    rom = Path(cfg["tools"]) / "tools" / "esp-rom-elfs"
    if rom.is_dir():
        versions = sorted(p.name for p in rom.iterdir() if p.is_dir())
        if versions:
            os.environ["ESP_ROM_ELF_DIR"] = str(rom / versions[-1])
    return True


def _run(cmd: list[str], cwd: Path, env: dict[str, str],
         on_line: Callable[[str], None] | None) -> int:
    proc = subprocess.Popen(
        cmd, cwd=str(cwd), env=env,
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        text=True, bufsize=0,
    )
    pending = ""
    assert proc.stdout is not None
    while True:
        chunk = proc.stdout.read(4096)
        if not chunk:
            break
        pending += chunk
        while True:
            n = pending.find("\n")
            r = pending.find("\r")
            idx = n if n >= 0 else r
            if r >= 0 and (idx < 0 or r < idx):
                idx = r
            if idx < 0:
                break
            line, pending = pending[:idx], pending[idx + 1:]
            if on_line and line.strip():
                on_line(line.strip())
    if pending.strip() and on_line:
        on_line(pending.strip())
    proc.wait()
    return proc.returncode


def install(on_line: Callable[[str], None] | None = None) -> tuple[bool, str]:
    """Clone + install ESP-IDF. Returns (ok, error)."""
    p = _paths()
    idf, tools, core = Path(p["idf"]), Path(p["tools"]), Path(p["arduino"])
    ROOT.mkdir(parents=True, exist_ok=True)

    if on_line:
        on_line("[core] Installing ESP-IDF — first ESP32 use downloads ~4 GB")

    env = dict(os.environ)
    env["IDF_TOOLS_PATH"] = str(tools)
    env["IDF_PATH"] = str(idf)
    env["GIT_TERMINAL_PROMPT"] = "0"
    # Flaky proxies/TUNs drop large HTTP/2 fetches ("unexpected disconnect");
    # HTTP/1.1 + retries below is what actually completes the ESP-IDF clone.
    env["GIT_CONFIG_COUNT"] = "1"
    env["GIT_CONFIG_KEY_0"] = "http.version"
    env["GIT_CONFIG_VALUE_0"] = "HTTP/1.1"

    # install.sh calls `python3`; the app's bundled interpreter is 3.12 while
    # /usr/bin/python3 on macOS may be 3.9 (IDF requires >=3.10). Put a shim
    # first on PATH pointing at the interpreter running this backend.
    import sys
    shim = ROOT / "bin"
    shim.mkdir(parents=True, exist_ok=True)
    for name in ("python3", "python"):
        link = shim / name
        try:
            if link.is_symlink() or link.exists():
                link.unlink()
            link.symlink_to(sys.executable)
        except OSError:
            pass
    env["PATH"] = str(shim) + os.pathsep + env.get("PATH", "")

    if not (idf / "tools" / "idf.py").is_file():
        if on_line:
            on_line("[core] Cloning ESP-IDF %s ..." % IDF_VERSION)
        rc = 1
        for attempt in range(3):
            if attempt and on_line:
                on_line(f"[core] Retrying ESP-IDF clone ({attempt + 1}/3) ...")
            import shutil
            shutil.rmtree(idf, ignore_errors=True)
            rc = _run(
                ["git", "clone", "--depth", "1", "--branch", IDF_VERSION,
                 IDF_REPO, str(idf)],
                ROOT, env, on_line,
            )
            if rc == 0:
                break
        if rc != 0:
            return False, "git clone esp-idf failed"

        if on_line:
            on_line("[core] Fetching ESP-IDF submodules ...")
        rc = 1
        for attempt in range(3):
            rc = _run(
                ["git", "submodule", "update", "--init", "--recursive", "--depth", "1"],
                idf, env, on_line,
            )
            if rc == 0:
                break
            if on_line:
                on_line(f"[core] Submodule fetch failed; retrying ({attempt + 1}/3) ...")
        if rc != 0:
            # Last resort: full (non-shallow) submodule fetch.
            rc = _run(
                ["git", "submodule", "update", "--init", "--recursive"],
                idf, env, on_line,
            )
        if rc != 0:
            return False, "git submodule update failed"

    if on_line:
        on_line("[core] Installing toolchains (this is the long part) ...")
    rc = 1
    for attempt in range(2):
        rc = _run(["./install.sh", "esp32,esp32s3"], idf, env, on_line)
        if rc == 0:
            break
        if on_line:
            on_line(f"[core] install.sh failed; retrying ({attempt + 1}/2) ...")
    if rc != 0:
        return False, "ESP-IDF install.sh failed"

    # cmake and ninja are "on_request" tools: install.sh does not fetch them,
    # but the backend's ESP-IDF build env expects both under IDF_TOOLS_PATH.
    if on_line:
        on_line("[core] Installing cmake + ninja ...")
    venv_py = next((tools / "python_env").glob("idf*_env/bin/python"), None)
    py = str(venv_py) if venv_py else sys.executable
    rc = _run(
        [py, str(idf / "tools" / "idf_tools.py"), "install", "cmake", "ninja"],
        idf, env, on_line,
    )
    if rc != 0:
        return False, "installing cmake/ninja failed"

    if not (core / "cores" / "esp32").is_dir():
        if on_line:
            on_line("[core] Cloning arduino-esp32 %s ..." % CORE_VERSION)
        import shutil
        shutil.rmtree(core, ignore_errors=True)
        rc = 1
        for attempt in range(3):
            rc = _run(
                ["git", "clone", "--depth", "1", "--branch", CORE_VERSION,
                 CORE_REPO, str(core)],
                ROOT, env, on_line,
            )
            if rc == 0:
                break
            shutil.rmtree(core, ignore_errors=True)
            if on_line:
                on_line(f"[core] Retrying arduino-esp32 clone ({attempt + 1}/3) ...")
        if rc != 0:
            return False, "git clone arduino-esp32 failed"

    cfg = _paths()
    CONFIG.write_text(json.dumps(cfg, indent=2))
    apply_env()
    if on_line:
        on_line("[core] ESP-IDF installed")
    return True, ""
