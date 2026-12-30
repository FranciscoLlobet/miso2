# MISO 2

`MISO` is an example application that demos the power of the [Zig programming language](http://www.ziglang.org) together with an RTOS based IoT firmware 

This repository is the successor to [efm32-freertos-zig](https://github.com/FranciscoLlobet/efm32-freertos-zig)

## Disclaimers

`MISO` is not affiliated with LEGIC Identsystems Ltd, the LEGIC XDK Secure Sensor Evaluation Kit, the Rust Foundation or the Rust Project. Furthermore, it's important to note that this codebase should not be used in use cases which have strict safety and/or availability requirements.


## Supported Hardware

- **NXP FRDM-MCXE247** (Cortex-M4F, 1.5 MB PFlash + FlexNVM DFlash, 256 KB SRAM, Ethernet)
- Bosch XDK110 *(planned)*

## Implemented Features

- **RTOS & Runtime**
  - Static-allocation CMSIS-RTOS2 (RTX5) abstractions (`StaticThread`, `StaticTimer`, `StaticMutex`, `StaticEventFlags`, `JobQueue`) with no dynamic heap allocation.
  - Cross-compiled `picolibc` libc integration with LPUART-backed `stdio`.
- **Networking & Protocols** (lwIP over Ethernet with silicon-ID-derived MAC & DHCP)
  - **NTP** (`src/ntp.zig`): SNTP client with multi-sample peer/drift filtering and hardware RTC synchronization.
  - **HTTP/1.1** (`src/http.zig`): Allocation-free client built on `picohttpparser` supporting `HEAD`, `GET`, byte-range requests (`206 Partial Content`), chunked decoding, and header/ETag parsing.
  - **MQTT 3.11** (`src/mqtt.zig`, `src/mqtt_rtx.zig`): Paho MQTT Embedded-C service running on CMSIS-RTX with connection lifecycle callbacks and keep-alive handling.
- **Sensors & Board Drivers**
  - **FXLS8974CF Accelerometer**: I2C driver plus an interrupt-driven orientation and free-fall detection service using the hardware FIFO watermark, free-fall detector, and built-in orientation engine.
  - **NMH1000 Magnetometer**: I2C Hall-effect magnetic field sensor driver.
  - **Peripherals**: ENET Ethernet, LPI2C, LPUART, GPIO interrupts, LEDs, push-button, and RTC.
- **Flash Storage & Firmware Integrity**
  - **MCXE247 Internal Flash (FTFC)**: RAM-resident PFlash and FlexNVM DFlash erase, 8-byte phrase program, and verify driver with LMEM cache maintenance.
  - **Flash Pseudo-Partition**: FatFs-compatible file-stream abstraction (`open`, `read`, `write`, `lseek`, `sync`, `truncate`, `erase`) with a static 4 KB write-back sector cache for streaming OTA payloads directly into raw flash.
  - **Firmware CRC-32 Integrity Check**: Build-time host ELF patcher embedding `__fw_length` and a GF(2) compensating IEEE 802.3 CRC-32 word in `.fw_meta`, verified at boot across the full flash image.
- **Tooling, Testing & Metrics**
  - `invoke` + `doit` build automation (`tasks.py`, `dodo.py`) for incremental `picolibc` builds, Debug/ReleaseSafe ELF/HEX/BIN outputs, local LAN HTTP test builds, Zig HTML docs, formatting checks, host unit tests, and SLOC / Flash / SRAM KPI reports (`scripts/kpi.py`).

### Wishlist

- OTA



## Build & Automation

### Setup

Install [uv](https://docs.astral.sh/uv/) and sync the project environment:

```bash
uv sync
```

### Common Tasks (`invoke` + `doit`)

`invoke` (`tasks.py`) provides the CLI interface and delegates artifact dependency tracking (`picolibc` -> firmware / docs / KPIs) to `doit` (`dodo.py`):

```bash
uv run inv --list             # List all available tasks
uv run inv debug-build        # Build Debug firmware (zig-out/bin/)
uv run inv debug-build-local  # Build Debug firmware targeting this host's LAN IP
uv run inv release-build      # Build ReleaseSafe firmware (zig-out/release/bin/)
uv run inv fmt --check        # Check Zig formatting
uv run inv docs --serve       # Generate and preview Zig HTML docs (zig-out/docs/)
uv run inv kpi                # Generate SLOC & Flash/SRAM KPIs (zig-out/kpi/)
uv run inv ci                 # Run the full CI pipeline locally
```

#### Local LAN HTTP Test Builds

`debug-build-local` automatically resolves this host's primary non-loopback LAN IPv4 address and builds the Debug firmware into `zig-out/bin/` with `-Dhttp_test_url=http://<ip>:<port><path>`:

```bash
uv run inv debug-build-local                                # Default: http://<lan-ip>:80/
uv run inv debug-build-local --port=8000 --path=/miso2.bin  # Custom port/path
uv run inv debug-build-local --ip=192.168.1.50              # Explicit IPv4 override
```

### VS Code Tasks

Build and debug tasks are configured in `.vscode/tasks.json` (run via **Terminal -> Run Build Task...** / `Ctrl+Shift+B`):

- **Zig Build** (default): runs `uv run python -mziglang build`
- **Debug Build (Local LAN IP)**: runs `uv run inv debug-build-local`
- **Launch LinkServer**: starts the NXP LinkServer GDB server for MCXE247

### Direct Zig Commands

You can also invoke Zig directly after `picolibc` is built:

```bash
uv run python-zig build       # Build firmware ELF/HEX/BIN (with FW CRC-32 patch)
uv run python-zig build test  # Run host unit tests
```
