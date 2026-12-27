# MISO2

Miso2 Zig

Current Support: 

- FRDM MCX E247 Ethernet Board
- Bosch XDK110 (future)

Protocols: 

- NTP
- HTTP
- MQTT 3.11

## Build & Automation

### Setup

Install [uv](https://docs.astral.sh/uv/) and sync the project environment:

```bash
uv sync
```

### Common Tasks (`invoke` + `doit`)

`invoke` (`tasks.py`) provides the CLI interface and delegates artifact dependency tracking (`picolibc` -> firmware / docs / KPIs) to `doit` (`dodo.py`):

```bash
uv run inv --list          # List all available tasks
uv run inv debug-build     # Build Debug firmware (zig-out/bin/)
uv run inv release-build   # Build ReleaseSafe firmware (zig-out/release/bin/)
uv run inv fmt --check     # Check Zig formatting
uv run inv docs --serve    # Generate and preview Zig HTML docs (zig-out/docs/)
uv run inv kpi             # Generate SLOC & Flash/SRAM KPIs (zig-out/kpi/)
uv run inv ci              # Run the full CI pipeline locally
```

You can also invoke Zig directly after `picolibc` is built:

```bash
uv run python-zig build
```
