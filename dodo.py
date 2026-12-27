"""doit task graph for dependency-tracked MISO2 build artifacts.

Typical usage is through Invoke (`uv run inv ...`), or directly via `uv run doit ...`.
"""

from __future__ import annotations

import shutil
from pathlib import Path

from scripts.kpi import generate_kpis

REPO_ROOT = Path(__file__).resolve().parent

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
