"""Invoke CLI tasks for MISO2 automation (wraps doit for artifact dependency graphs)."""

from __future__ import annotations

import shlex
import shutil
import sys
from pathlib import Path

from invoke import Context, task

REPO_ROOT = Path(__file__).resolve().parent
KEY_DIR = REPO_ROOT / "keys"
FW_PRIV_KEY = KEY_DIR / "fw_private_key.pem"

ZIG_FORMAT_TARGETS = [
    "build.zig",
    "src",
    "tools",
    "board/frdmmcxe247/build.zig",
    "board/frdmmcxe247/src",
    "external/cmsis_6/build.zig",
    "external/cmsis-rtx/build.zig",
    "external/cmsis-rtx/src",
    "external/lwip/build.zig",
    "external/lwip/src",
    "external/mcux-component/build.zig",
    "external/mcux-devices-mcx/build.zig",
    "external/mcuxsdk-core/build.zig",
    "external/paho.mqtt.embedded-c/build.zig",
    "external/paho.mqtt.embedded-c/src",
    "external/picohttpparser/build.zig",
    "external/picohttpparser/src",
    "external/mbedtls/build.zig",
    "external/mbedtls/src",
]


def _run_doit(c: Context, *args: str) -> None:
    cmd = shlex.join(["doit", *args])
    c.run(cmd, pty=sys.stdout.isatty())


@task(help={"force": "Force a full picolibc rebuild even if outputs look up to date."})
def picolibc(c: Context, force: bool = False) -> None:
    """Build picolibc static libc and headers (incremental via doit)."""
    if force:
        _run_doit(c, "forget", "picolibc")
    _run_doit(c, "picolibc")


@task(name="debug-build")
def debug_build(c: Context) -> None:
    """Build Debug firmware into zig-out/bin/ (builds picolibc first if needed)."""
    _run_doit(c, "firmware:debug")


@task(
    name="debug-build-local",
    help={
        "port": "HTTP port for http_test_url (default: 80).",
        "path": "HTTP path for http_test_url (default: /).",
        "ip": "Override auto-detected LAN IPv4 address.",
    },
)
def debug_build_local(
    c: Context,
    port: int = 80,
    path: str = "/",
    ip: str = "",
) -> None:
    """Build Debug firmware into zig-out/bin/ targeting this host's resolved LAN IP."""
    args = ["debug-local", f"--port={port}", f"--path={path}"]
    if ip:
        args.append(f"--ip={ip}")
    _run_doit(c, *args)


@task(name="release-build")
def release_build(c: Context) -> None:
    """Build ReleaseSafe firmware into zig-out/release/bin/ (builds picolibc first if needed)."""
    _run_doit(c, "firmware:release")


@task(
    help={
        "mode": "Build mode: debug, release (ReleaseSafe), or all (default: debug).",
    }
)
def build(c: Context, mode: str = "debug") -> None:
    """Build firmware for the selected mode (debug, release, or all)."""
    if mode == "debug":
        _run_doit(c, "firmware:debug")
    elif mode == "release":
        _run_doit(c, "firmware:release")
    elif mode == "all":
        _run_doit(c, "firmware:debug", "firmware:release")
    else:
        raise SystemExit(f"Unsupported mode '{mode}'. Choose debug, release, or all.")


@task(
    help={
        "check": "Check formatting without modifying files (exits non-zero on diffs).",
    }
)
def fmt(c: Context, check: bool = False) -> None:
    """Format (or check formatting of) first-party Zig sources with zig fmt."""
    flag = "--check " if check else ""
    targets = " ".join(ZIG_FORMAT_TARGETS)
    c.run(f"python-zig fmt {flag}{targets}")


@task(
    help={
        "serve": "Start a local HTTP server to browse the generated docs.",
        "port": "Port for --serve (default: 8000).",
    }
)
def docs(c: Context, serve: bool = False, port: int = 8000) -> None:
    """Generate static HTML Zig documentation into zig-out/docs/."""
    _run_doit(c, "docs")
    if serve:
        print(f"Serving Zig docs at http://127.0.0.1:{port} (Ctrl+C to stop)")
        c.run(f'"{sys.executable}" -m http.server {port} --directory zig-out/docs')


@task(
    help={
        "no_build": "Skip building firmware and report KPIs from existing artifacts only.",
    }
)
def kpi(c: Context, no_build: bool = False) -> None:
    """Generate SLOC and ELF Flash/SRAM KPI reports into zig-out/kpi/."""
    if no_build:
        c.run(f'"{sys.executable}" scripts/kpi.py')
    else:
        _run_doit(c, "kpi")


@task(
    help={
        "all": "Also remove compiled picolibc artifacts and Meson build directory.",
    }
)
def clean(c: Context, all: bool = False) -> None:
    """Remove build outputs, Zig cache, and doit state."""
    if all:
        _run_doit(c, "clean", "picolibc")
    for path in (REPO_ROOT / "zig-out", REPO_ROOT / ".zig-cache"):
        if path.is_dir():
            shutil.rmtree(path)
            print(f"Removed {path.relative_to(REPO_ROOT)}")
    for db_file in REPO_ROOT.glob(".doit.db*"):
        db_file.unlink()
        print(f"Removed {db_file.name}")


@task(
    name="private-key",
    help={
        "force": "Overwrite an existing keys/fw_private_key.pem (WARNING: replaces signing identity).",
    },
)
def private_key(c: Context, force: bool = False) -> None:
    """Generate a NIST P-256 (prime256v1) firmware signing private key and derive public keys."""
    KEY_DIR.mkdir(parents=True, exist_ok=True)
    if FW_PRIV_KEY.exists() and not force:
        print(f"Private key already exists at {FW_PRIV_KEY.relative_to(REPO_ROOT)} (pass --force to overwrite).")
    else:
        c.run(f"openssl ecparam -genkey -name prime256v1 -noout -out {shlex.quote(str(FW_PRIV_KEY))}")
        FW_PRIV_KEY.chmod(0o600)
        print(f"Generated P-256 firmware signing key at {FW_PRIV_KEY.relative_to(REPO_ROOT)}")
    _run_doit(c, "fw_public_key")


@task(name="public-key")
def public_key(c: Context) -> None:
    """Derive PEM, DER, and Base64 public keys from keys/fw_private_key.pem."""
    if not FW_PRIV_KEY.exists():
        raise SystemExit(
            f"Missing {FW_PRIV_KEY.relative_to(REPO_ROOT)}. Run `uv run inv private-key` first."
        )
    _run_doit(c, "fw_public_key")


@task
def ci(c: Context) -> None:
    """Run the full CI pipeline: format check, debug & release builds, docs, and KPIs."""
    fmt(c, check=True)
    _run_doit(c, "firmware:debug", "firmware:release", "docs", "kpi")
