#!/usr/bin/env python3
"""Generate repository KPIs: SLOC breakdown (pygount) and ELF memory footprint (pyelftools)."""

from __future__ import annotations

import argparse
import json
import os
import subprocess
from collections import defaultdict
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

from elftools.elf.constants import SH_FLAGS
from elftools.elf.elffile import ELFFile
from pygount import SourceAnalysis

REPO_ROOT = Path(__file__).resolve().parent.parent

# Memory regions from board/frdmmcxe247/linker/MCXE247_flash.ld:
#   Flash = m_interrupts (0x400) + m_flash_config (0x10) + m_text (0x17FBF0) = 0x180000 (1,536 KiB)
#   SRAM  = m_data (0x1FFE0000 .. 0x2001F000) = 0x3F000 (252 KiB)
FLASH_ORIGIN = 0x00000000
FLASH_SIZE = 0x00180000
SRAM_ORIGIN = 0x1FFE0000
SRAM_SIZE = 0x0003F000

# Submodule / vendored directories under external/ to exclude from first-party SLOC
VENDORED_EXTERNAL_DIRS = {
    "CMSIS_6",
    "CMSIS-RTX",
    "FlashDB",
    "generated",
    "lwip",
    "mbedtls",
    "mcux-component",
    "mcux-devices-mcx",
    "mcuxsdk-core",
    "mcuxsdk-examples",
    "paho.mqtt.embedded-c",
    "picohttpparser",
    "picolibc",
    "include",
}

SKIP_DIRS = {".git", ".venv", ".zig-cache", "zig-out", "dist", "arm-toolchain", "__pycache__"}

SLOC_EXTENSIONS = {
    ".zig",
    ".zon",
    ".c",
    ".h",
    ".S",
    ".s",
    ".ld",
    ".py",
    ".sh",
}


def _iter_group_files(root: Path) -> list[tuple[str, Path]]:
    """Collect first-party source files grouped by architectural area."""
    grouped: list[tuple[str, Path]] = []

    def add_file(group: str, path: Path) -> None:
        if path.is_file() and path.suffix in SLOC_EXTENSIONS:
            grouped.append((group, path))

    def add_tree(group: str, directory: Path, *, skip_names: set[str] | None = None) -> None:
        if not directory.is_dir():
            return
        excluded = SKIP_DIRS | (skip_names or set())
        for current_root, dirnames, filenames in os.walk(directory):
            dirnames[:] = sorted(d for d in dirnames if d not in excluded)
            base = Path(current_root)
            for name in sorted(filenames):
                add_file(group, base / name)

    # Application Zig code
    add_file("app", root / "build.zig")
    add_file("app", root / "build.zig.zon")
    add_tree("app", root / "src")

    # Board Zig integration layer
    board_dir = root / "board" / "frdmmcxe247"
    add_file("board_zig", board_dir / "build.zig")
    add_file("board_zig", board_dir / "build.zig.zon")
    add_tree("board_zig", board_dir / "src")

    # Board C/ASM/linker/config layer
    for subdir in ("board", "startup", "rtx_config", "lwip_config", "mbedtls_config", "linker"):
        add_tree("board_c", board_dir / subdir)

    # First-party Zig wrappers for external C libraries (excluding vendored upstream repos)
    external_dir = root / "external"
    if external_dir.is_dir():
        for entry in sorted(external_dir.iterdir()):
            if not entry.is_dir() or entry.name == "mcuxsdk-examples":
                continue
            for manifest in ("build.zig", "build.zig.zon"):
                add_file("wrappers", entry / manifest)
            add_tree("wrappers", entry / "src", skip_names=VENDORED_EXTERNAL_DIRS)

    # Build & CI automation scripts
    for script_file in ("dodo.py", "tasks.py"):
        add_file("automation", root / script_file)
    add_tree("automation", root / "scripts")

    return grouped


def collect_sloc(root: Path = REPO_ROOT) -> dict[str, Any]:
    """Run pygount over grouped first-party files and aggregate totals."""
    by_group: dict[str, dict[str, int]] = defaultdict(
        lambda: {"files": 0, "code": 0, "documentation": 0, "empty": 0, "total": 0}
    )
    by_language: dict[str, dict[str, int]] = defaultdict(
        lambda: {"files": 0, "code": 0, "documentation": 0, "empty": 0, "total": 0}
    )
    totals = {"files": 0, "code": 0, "documentation": 0, "empty": 0, "total": 0}

    for group, file_path in _iter_group_files(root):
        analysis = SourceAnalysis.from_file(
            str(file_path),
            group,
            encoding="utf-8",
            fallback_encoding="latin-1",
        )
        if analysis.state.name != "analyzed":
            continue
        code = analysis.code_count
        docs = analysis.documentation_count
        empty = analysis.empty_count
        line_total = code + docs + empty
        language = "Zig" if file_path.suffix == ".zon" else analysis.language

        for bucket in (by_group[group], by_language[language], totals):
            bucket["files"] += 1
            bucket["code"] += code
            bucket["documentation"] += docs
            bucket["empty"] += empty
            bucket["total"] += line_total

    return {
        "totals": totals,
        "by_group": dict(by_group),
        "by_language": dict(sorted(by_language.items(), key=lambda item: (-item[1]["code"], item[0]))),
    }


def analyze_elf(elf_path: Path) -> dict[str, Any]:
    """Compute Flash and SRAM section usage from an ARM Cortex-M4 ELF image."""
    flash_sections: dict[str, int] = {}
    ram_sections: dict[str, int] = {}
    data_size = 0

    with elf_path.open("rb") as fh:
        elf = ELFFile(fh)
        for section in elf.iter_sections():
            flags = section["sh_flags"]
            size = section["sh_size"]
            if not (flags & SH_FLAGS.SHF_ALLOC) or size == 0:
                continue

            addr = section["sh_addr"]
            name = section.name
            sh_type = section["sh_type"]

            if FLASH_ORIGIN <= addr < FLASH_ORIGIN + FLASH_SIZE:
                if sh_type != "SHT_NOBITS":
                    flash_sections[name] = flash_sections.get(name, 0) + size
            elif SRAM_ORIGIN <= addr < SRAM_ORIGIN + SRAM_SIZE:
                ram_sections[name] = ram_sections.get(name, 0) + size
                if name == ".data":
                    data_size += size

    flash_used = sum(flash_sections.values()) + data_size
    sram_used = sum(ram_sections.values())

    return {
        "path": str(elf_path.relative_to(REPO_ROOT)),
        "file_size_bytes": elf_path.stat().st_size,
        "flash": {
            "used_bytes": flash_used,
            "total_bytes": FLASH_SIZE,
            "percent": round((flash_used / FLASH_SIZE) * 100.0, 2),
            "sections": {
                **flash_sections,
                **({".data (LMA)": data_size} if data_size else {}),
            },
        },
        "sram": {
            "used_bytes": sram_used,
            "total_bytes": SRAM_SIZE,
            "percent": round((sram_used / SRAM_SIZE) * 100.0, 2),
            "sections": ram_sections,
        },
    }


def _git_metadata(root: Path) -> dict[str, str]:
    def run_git(*args: str) -> str:
        try:
            out = subprocess.check_output(
                ["git", *args], cwd=root, stderr=subprocess.DEVNULL, text=True
            )
            return out.strip()
        except Exception:
            return "unknown"

    return {
        "commit": run_git("rev-parse", "--short", "HEAD"),
        "branch": run_git("rev-parse", "--abbrev-ref", "HEAD"),
    }


def _fmt_kib(num_bytes: int) -> str:
    return f"{num_bytes / 1024:.1f} KiB"


def render_markdown(report: dict[str, Any]) -> str:
    lines: list[str] = [
        "# MISO2 Build & Code KPIs",
        "",
        f"- **Commit**: `{report['git']['commit']}` (`{report['git']['branch']}`)",
        f"- **Generated (UTC)**: `{report['generated_at']}`",
        "",
    ]

    builds: dict[str, Any] = report.get("firmware", {})
    if builds:
        lines.extend(
            [
                "## Firmware Memory Footprint (MCXE247)",
                "",
                "| Build | Flash Used | Flash % (1,536 KiB) | SRAM Used | SRAM % (252 KiB) | `.text` | `.data` | `.bss` |",
                "| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
            ]
        )
        for mode, info in builds.items():
            flash = info["flash"]
            sram = info["sram"]
            text_sz = flash["sections"].get(".text", 0)
            data_sz = sram["sections"].get(".data", 0)
            bss_sz = sram["sections"].get(".bss", 0)
            lines.append(
                f"| `{mode}` | {flash['used_bytes']:,} B ({_fmt_kib(flash['used_bytes'])}) "
                f"| {flash['percent']:.2f}% "
                f"| {sram['used_bytes']:,} B ({_fmt_kib(sram['used_bytes'])}) "
                f"| {sram['percent']:.2f}% "
                f"| {_fmt_kib(text_sz)} | {_fmt_kib(data_sz)} | {_fmt_kib(bss_sz)} |"
            )
        lines.append("")

    sloc = report["sloc"]
    lines.extend(
        [
            "## SLOC by Area (First-Party Code)",
            "",
            "| Area | Files | SLOC | Comments | Blank | Total |",
            "| :--- | ---: | ---: | ---: | ---: | ---: |",
        ]
    )
    for group, stats in sloc["by_group"].items():
        lines.append(
            f"| `{group}` | {stats['files']} | {stats['code']:,} | {stats['documentation']:,} "
            f"| {stats['empty']:,} | {stats['total']:,} |"
        )
    totals = sloc["totals"]
    lines.append(
        f"| **Total** | **{totals['files']}** | **{totals['code']:,}** "
        f"| **{totals['documentation']:,}** | **{totals['empty']:,}** | **{totals['total']:,}** |"
    )
    lines.append("")

    lines.extend(
        [
            "## SLOC by Language",
            "",
            "| Language | Files | SLOC | Comments | Blank | Total |",
            "| :--- | ---: | ---: | ---: | ---: | ---: |",
        ]
    )
    for lang, stats in sloc["by_language"].items():
        lines.append(
            f"| {lang} | {stats['files']} | {stats['code']:,} | {stats['documentation']:,} "
            f"| {stats['empty']:,} | {stats['total']:,} |"
        )
    lines.append("")
    return "\n".join(lines)


def generate_kpis(
    output_dir: Path = REPO_ROOT / "zig-out" / "kpi",
    elf_targets: dict[str, Path] | None = None,
) -> dict[str, Any]:
    if elf_targets is None:
        elf_targets = {
            "Debug": REPO_ROOT / "zig-out" / "bin" / "miso2.elf",
            "ReleaseSafe": REPO_ROOT / "zig-out" / "release" / "bin" / "miso2.elf",
        }

    firmware: dict[str, Any] = {}
    for label, elf_path in elf_targets.items():
        if elf_path.is_file():
            firmware[label] = analyze_elf(elf_path)

    report: dict[str, Any] = {
        "generated_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "git": _git_metadata(REPO_ROOT),
        "firmware": firmware,
        "sloc": collect_sloc(REPO_ROOT),
    }

    output_dir.mkdir(parents=True, exist_ok=True)
    json_path = output_dir / "kpi.json"
    md_path = output_dir / "kpi.md"

    json_path.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    markdown = render_markdown(report)
    md_path.write_text(markdown, encoding="utf-8")

    step_summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if step_summary:
        with Path(step_summary).open("a", encoding="utf-8") as fh:
            fh.write(markdown + "\n")

    print(markdown)
    print(f"Wrote {json_path.relative_to(REPO_ROOT)} and {md_path.relative_to(REPO_ROOT)}")
    return report


def main() -> None:
    parser = argparse.ArgumentParser(description="Generate MISO2 SLOC and ELF memory KPIs.")
    parser.add_argument(
        "--output-dir",
        type=Path,
        default=REPO_ROOT / "zig-out" / "kpi",
        help="Directory for kpi.json and kpi.md (default: zig-out/kpi)",
    )
    args = parser.parse_args()
    generate_kpis(output_dir=args.output_dir)


if __name__ == "__main__":
    main()
