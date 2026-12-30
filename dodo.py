"""doit task graph for dependency-tracked MISO2 build artifacts.

Typical usage is through Invoke (`uv run inv ...`), or directly via `uv run doit ...`.
"""

from __future__ import annotations

import ipaddress
import shutil
import socket
import subprocess
from pathlib import Path

from scripts.kpi import generate_kpis

REPO_ROOT = Path(__file__).resolve().parent

_VIRTUAL_IFACE_PREFIXES = (
    "docker",
    "veth",
    "br-",
    "virbr",
    "podman",
    "cni",
    "flannel",
    "tun",
    "tap",
)


def _is_usable_ipv4(addr: str) -> bool:
    try:
        ip = ipaddress.IPv4Address(addr)
    except ValueError:
        return False
    return not (ip.is_loopback or ip.is_unspecified or ip.is_link_local)


def resolve_local_ip() -> str:
    """Resolve the host's primary non-loopback LAN IPv4 address."""
    # 1. Query the OS routing table via an unconnected-wire UDP socket (sends no packets).
    for probe in (("192.0.2.1", 80), ("8.8.8.8", 80), ("10.255.255.255", 1)):
        try:
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
                sock.connect(probe)
                ip = sock.getsockname()[0]
                if _is_usable_ipv4(ip):
                    return ip
        except OSError:
            continue

    # 2. Fallback for Linux hosts without a default route: inspect active global IPv4 interfaces.
    if shutil.which("ip"):
        try:
            proc = subprocess.run(
                ["ip", "-4", "-o", "addr", "show", "up", "scope", "global"],
                check=True,
                capture_output=True,
                text=True,
            )
            candidates: list[tuple[str, str]] = []
            for line in proc.stdout.splitlines():
                parts = line.split()
                if len(parts) >= 4 and parts[2] == "inet":
                    iface = parts[1].rstrip(":")
                    ip = parts[3].split("/", 1)[0]
                    if _is_usable_ipv4(ip):
                        candidates.append((iface, ip))
            for iface, ip in candidates:
                if not iface.startswith(_VIRTUAL_IFACE_PREFIXES):
                    return ip
            if candidates:
                return candidates[0][1]
        except (OSError, subprocess.SubprocessError):
            pass

    # 3. Last-resort fallback via local hostname resolution.
    try:
        for info in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET):
            ip = info[4][0]
            if _is_usable_ipv4(ip):
                return ip
    except OSError:
        pass

    raise RuntimeError(
        "Could not resolve a non-loopback IPv4 address for this host. "
        "Pass --ip=<ip> to specify one explicitly."
    )


def _build_debug_local(ip: str, port: int, path: str) -> None:
    resolved_ip = ip.strip() if ip else resolve_local_ip()
    if not _is_usable_ipv4(resolved_ip):
        raise ValueError(f"Invalid or loopback IPv4 address: '{resolved_ip}'")
    normalized_path = path if path.startswith("/") else f"/{path}"
    url = f"http://{resolved_ip}:{port}{normalized_path}"
    print(f"Building Debug firmware with http_test_url={url}", flush=True)
    subprocess.run(
        [
            "python-zig",
            "build",
            "-Doptimize=Debug",
            "--prefix",
            "zig-out",
            f"-Dhttp_test_url={url}",
        ],
        check=True,
    )

DOIT_CONFIG = {
    "default_tasks": ["firmware:debug"],
    "verbosity": 2,
}

PICOLIBC_ROOT = REPO_ROOT / "external" / "picolibc"
PICOLIBC_BUILD_DIR = PICOLIBC_ROOT / "picolibc" / "build-miso-rtx"


def _clean_picolibc() -> None:
    for path in (
        PICOLIBC_ROOT / "libc.a",
        PICOLIBC_ROOT / "include",
        PICOLIBC_BUILD_DIR,
    ):
        if path.is_dir():
            shutil.rmtree(path)
        elif path.exists():
            path.unlink()


def task_picolibc():
    """Compile picolibc static C library and headers for Cortex-M4."""
    return {
        "file_dep": [
            "scripts/build-picolibc.sh",
            "external/picolibc/picolibc/scripts/cross-clang-thumbv7em-none-eabi-miso-rtx.txt",
            "external/picolibc/picolibc/meson.build",
        ],
        "targets": [
            "external/picolibc/libc.a",
            "external/picolibc/include/picolibc.h",
        ],
        "actions": ["./scripts/build-picolibc.sh"],
        "clean": [_clean_picolibc],
    }


def task_firmware():
    """Build MISO2 firmware ELF and Intel HEX images (depends on picolibc)."""
    variants = {
        "debug": ("Debug", "zig-out"),
        "release": ("ReleaseSafe", "zig-out/release"),
    }
    for name, (optimize, prefix) in variants.items():
        yield {
            "name": name,
            "task_dep": ["picolibc"],
            "actions": [f"python-zig build -Doptimize={optimize} --prefix {prefix}"],
            "targets": [
                f"{prefix}/bin/miso2.elf",
                f"{prefix}/bin/miso2.hex",
            ],
            # Delegate fine-grained source tracking to Zig's own content-hashed cache.
            "uptodate": [False],
        }


def task_debug_local():
    """Build Debug firmware targeting this host's resolved LAN IPv4 address."""
    return {
        "basename": "debug-local",
        "task_dep": ["picolibc"],
        "params": [
            {
                "name": "ip",
                "long": "ip",
                "default": "",
                "help": "Override auto-detected LAN IPv4 address.",
            },
            {
                "name": "port",
                "long": "port",
                "type": int,
                "default": 80,
                "help": "HTTP port for http_test_url (default: 80).",
            },
            {
                "name": "path",
                "long": "path",
                "default": "/",
                "help": "HTTP path for http_test_url (default: /).",
            },
        ],
        "actions": [(_build_debug_local,)],
        "uptodate": [False],
    }


def task_docs():
    """Generate static HTML API documentation from Zig sources."""
    return {
        "task_dep": ["picolibc"],
        "actions": ["python-zig build docs --prefix zig-out"],
        "targets": ["zig-out/docs/index.html"],
        "uptodate": [False],
    }


def task_kpi():
    """Generate SLOC and ELF Flash/SRAM footprint KPIs (JSON + Markdown)."""
    return {
        "task_dep": ["firmware:debug", "firmware:release"],
        "actions": [generate_kpis],
        "targets": [
            "zig-out/kpi/kpi.json",
            "zig-out/kpi/kpi.md",
        ],
        "uptodate": [False],
    }
