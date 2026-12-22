# Proxmox VM Boot Manager

**Distributed Dual-Plane Wake-on-LAN & Hardware-Agnostic Boot Orchestrator for Proxmox VE**

[![Next.js](https://img.shields.io/badge/Next.js-16-black?style=flat-square&logo=next.js)](https://nextjs.org/)
[![React](https://img.shields.io/badge/React-19-blue?style=flat-square&logo=react)](https://react.dev/)
[![TypeScript](https://img.shields.io/badge/TypeScript-5.9-3178c6?style=flat-square&logo=typescript&logoColor=white)](https://www.typescriptlang.org/)
[![Tailwind CSS](https://img.shields.io/badge/Tailwind_CSS-v4-38bdf8?style=flat-square&logo=tailwind-css)](https://tailwindcss.com/)
[![Drizzle ORM](https://img.shields.io/badge/Drizzle_ORM-PostgreSQL-c5f74f?style=flat-square)](https://orm.drizzle.team/)
[![Vitest](https://img.shields.io/badge/Tested_with-Vitest-6e9f18?style=flat-square&logo=vitest)](https://vitest.dev/)
[![Docker](https://img.shields.io/badge/Docker-2--Stage-2496ed?style=flat-square&logo=docker)](https://www.docker.com/)
[![License](https://img.shields.io/badge/License-MIT-green?style=flat-square)](LICENSE)

An enterprise-grade, full-stack Progressive Web Application (PWA) and bare-metal boot orchestrator designed for remote power management, hardware-arbitrated workload switching, and energy-efficient operation of a physical **Proxmox VE** hypervisor and its hosted Virtual Machines / LXC Containers.

The system is 100% hardware-agnostic: **no CPU model, VM ID, RAM size, PCIe slot, or profile table is ever hardcoded**. Everything is driven by a single JSON configuration deployed on the Proxmox host (`/usr/local/bin/vm-boot-menu.json`) and synchronized to the Web Control Plane as a validated v2.1 snapshot.

### Table of Contents

- [Architecture and Capabilities](#architecture-and-capabilities)
- [Web Control Plane Deployment](#web-control-plane-deployment)
- [Proxmox Host Setup and Automatic Boot Menu](#proxmox-host-setup-and-automatic-boot-menu)
  - [One-Shot Host Provisioning](#one-shot-host-provisioning)
  - [Boot Menu Activation Modes and TTY1 Handoff](#boot-menu-activation-modes-and-tty1-handoff)
  - [Host Configuration and Pre-Reboot Validation](#host-configuration-and-pre-reboot-validation)
  - [Host Installer Flags](#host-installer-flags)
  - [Boot Orchestrator CLI Flags](#boot-orchestrator-cli-flags)
  - [Host Updates and Uninstallation](#host-updates-and-uninstallation)
- [Environment Variables](#environment-variables)
- [Boot Profile Contract and Dashboard Workflows](#boot-profile-contract-and-dashboard-workflows)
- [Local Development and Verification](#local-development-and-verification)
- [Tech Stack](#tech-stack)
- [Repository Structure](#repository-structure)
- [Documentation and Governance](#documentation-and-governance)
- [License](#license)

---

## Architecture and Capabilities

`proxmox-vm-boot-manager` splits homelab orchestration across two loosely coupled planes so the high-power Proxmox workstation can remain completely powered off when idle while its management dashboard stays available 24/7:

```text
┌───────────────────────────────────────────────────────────────────────────────┐
│                   PLANE A: ALWAYS-ON WEB CONTROL PLANE                        │
│                                                                               │
│  ┌─────────────────────────────────────────────────────────────────────────┐  │
│  │  Container: proxmox-vm-boot-manager (Next.js 16 PWA + Node.js BFF)      │  │
│  │                                                                         │  │
│  │  - Responsive PWA dashboard (React 19, Tailwind CSS v4, Lucide)         │  │
│  │  - Stateless JWT auth (HttpOnly sliding sessions + 12h brute-force ban) │  │
│  │  - PostgreSQL persistence (boot-profile catalog + durable activity log) │  │
│  │  - Outbound Long-Poll live command broker + agent heartbeat (RAM-only)  │  │
│  │  - Volatile early-boot staging (RAM-only, 10-min TTL, atomic consume)   │  │
│  │  - Zero-disk operational ring logger (RAM-only, 1-hour TTL, 1000 max)   │  │
│  │  - Wake-on-LAN Magic Packet engine (UDP ports 9 & 7, bridge-compatible) │  │
│  │  - Proxmox VE REST BFF client (explicit Content-Length, pveproxy safe)  │  │
│  └──────▲───────────────▲───────────────────▲──────────────────▲────────▲──┘  │
└─────────┼───────────────┼───────────────────┼──────────────────┼────────┼─────┘
          │               │                   │                  │        │
   (1) WoL│  (2) Push-Sync│   (3) Boot Pull   │ (4) Live-Command │ (5)    │
   UDP 9/7│  POST /sync   │   GET /boot-      │ GET/POST /live-  │ POST   │
          │  (Bearer)     │   profile?consume │ command (Bearer) │ /boot- │
          │               │   (Bearer)        │ (Long-Polling)   │ report │
┌─────────┴───────────────┴───────────────────┴──────────────────┴────────┴─────┐
│                   PLANE B: ON-DEMAND PROXMOX VE HOST PLANE                    │
│                                                                               │
│  - Single source of truth: /usr/local/bin/vm-boot-menu.json                   │
│  - Orchestrator & live agent: /usr/local/bin/vm-boot-menu.sh                  │
│  - Boot menu on /dev/tty1: vm-boot-menu.service (opt-in via --enable-menu)    │
│  - Live hot-switch daemon: vm-boot-agent.service (enabled by default)         │
│  - Periodic catalog sync: vm-boot-sync.timer (2 min after boot, every 10 min) │
│  - 1:1 vCPU thread pinning: pin-smt-1to1.sh (QEMU snippet hookscript)         │
│                                                                               │
│  Profile types (data-driven from JSON, never hardcoded):                      │
│  - vm_profile   : rebalance CPU/RAM/PCIe/USB via `qm set` and start guests    │
│  - host_gui     : start host desktop environment (with optional Bluetooth)    │
│  - host_shell   : headless hypervisor shell for minimum power draw            │
│  - shutdown_all : controlled ACPI shutdown of every running guest             │
└───────────────────────────────────────────────────────────────────────────────┘
```

### Core Capabilities by Plane

- **Web Control Plane (Always-On)**:
  - **Backend-for-Frontend (BFF) Isolation**: All Proxmox REST traffic is proxied server-side via relative `/api/proxmox/*` routes, complying with browser Private Network Access (PNA) rules and keeping LAN IPs, MAC addresses, and secrets completely hidden from the browser.
  - **Wake-on-LAN & Live Telemetry**: Dispatches multi-destination UDP Magic Packets (`ports 9 and 7`) from standard Docker bridge networks, inspects node/kernel metrics, controls individual VMs/LXCs, and triggers controlled guest or host ACPI shutdowns.
  - **Live Hot-Switch & Per-VM Controls (Zero Mandatory Host Reboot)**: Switches complete hardware-arbitrated profiles (`vm_profile` ↔ `host_gui` ↔ `host_shell` ↔ `shutdown_all`) dynamically on a running Proxmox host via `vm-boot-agent.service` without rebooting the physical server, and exposes per-card **Start / ACPI Shutdown / Force Stop / Reboot** controls in the VM list (with non-destructive hardware conflict pre-checks before starting a single QEMU VM).
  - **Offline Catalog & Atomic Profile Reservation**: Stores the latest host-pushed profile catalog in PostgreSQL so profiles can be inspected and staged while the Proxmox server is powered off. Staged boot selections live exclusively in RAM with a 10-minute TTL and one-shot atomic consumption.
  - **Zero-Trust Hardened Container**: Non-root 2-stage Alpine image (`nextjs:nodejs` UID/GID `1001`, `< 220 MB`) with zero-touch database creation, native Drizzle migrations, and idempotent admin seeding at startup. No SSH client or private SSH keys are ever bundled inside the container.
  - **Live & Simulation Parity**: Connects to real Proxmox VE APIs and PostgreSQL by default, or runs an isolated in-memory simulation (`ENABLE_SIMULATION=true`) for local previews, sandboxes, and CI pipelines.

- **Proxmox VE Host Plane (On-Demand)**:
  - **Hardware Arbitration & Mutual Exclusion**: Resolves physical CPU SMT thread pairs, `HugePages_Total` RAM pools (with 1 GiB-aligned balancing), VFIO GPU passthrough slots, and exclusive USB devices (such as Bluetooth dongles) with fail-fast validation codes (`E-CFG-*`, `E-CPU-*`, `E-RAM-*`, `E-HW-*`) before touching any VM.
  - **1:1 Physical SMT Pinning**: Includes the `pin-smt-1to1.sh` QEMU hookscript, enforcing `-smp` consistency at `pre-start` and pinning each `CPU <N>/KVM` thread 1:1 to physical sibling pairs via `taskset` at `post-start`.
  - **Four Authenticated Host-to-Web Channels**:
    1. **Push-Sync** (`POST /api/proxmox/boot-profiles/sync`): Publishes the resolved `vm-boot-menu.sh --list-json` catalog manually (`--sync`), on first boot (background best-effort), and periodically via `vm-boot-sync.timer`.
    2. **Atomic Boot State-Pull** (`GET /api/proxmox/boot-profile?consume=true`): Atomically claims and deletes any staged boot profile at early boot, bypassing the interactive countdown.
    3. **Outbound Live-Command Long-Poll** (`GET /api/proxmox/live-command?consume=true&wait=25` + `POST /api/proxmox/live-command`): Maintained continuously by `vm-boot-agent.service` (`vm-boot-menu.sh --daemon`) with ~50 ms wakeup latency, zero inbound ports on Proxmox, and live agent heartbeat tracking.
    4. **Boot-Report** (`POST /api/proxmox/boot-report`): Reports profile execution outcomes (`executed` or `failed`, including `source: 'live'`) into the durable `activity_logs` audit trail.

For internal protocol sequence diagrams, `pveproxy` HTTP 501 handling, security internals, and the 2-stage Docker build graph, see [`ARCHITECTURE.md`](ARCHITECTURE.md).

---

## Web Control Plane Deployment

Deploy the Web Control Plane first on an always-on low-power host (such as Unraid OS, a NAS, or a Raspberry Pi / mini-PC) so its HTTP endpoint and shared `BOOT_PROFILES_SYNC_TOKEN` are ready before provisioning the Proxmox host.

### Option A: Unraid OS (Community Applications)

1. Every push to `main` automatically publishes the root-level `proxmox.xml` template to the Unraid templates repository.
2. Open **Apps** in Unraid and search for **Proxmox VM Boot Manager**.
3. Fill in the template parameters (PostgreSQL `DATABASE_URL`, `AUTH_SECRET`, `COOKIE_SECURE`, Proxmox host IP/credentials, `PROXMOX_MAC_ADDRESS`, `PROXMOX_WOL_BROADCAST`, and `BOOT_PROFILES_SYNC_TOKEN`).
4. Click **Apply**. The container starts on port `3008:3000`, auto-creates the `proxmox_vm_boot_manager` database if missing, applies Drizzle migrations, seeds the initial admin user, and serves the PWA.

### Option B: Docker Compose (PullOps)

Create a dedicated secrets file outside the repository (for example `/path/to/your/secrets.env`, based on [`.env.example`](.env.example)) and deploy with [`docker-compose.yml`](docker-compose.yml):

```yaml
services:
  web_app:
    container_name: proxmox_vm_boot_manager_web
    image: ghcr.io/muzzino-orig/proxmox-vm-boot-manager:latest
    ports:
      - "3008:3000"
    env_file:
      - /path/to/your/secrets.env
    environment:
      - PROJECT_DB_NAME=proxmox_vm_boot_manager
    restart: unless-stopped
    healthcheck:
      test: ["CMD", "node", "-e", "fetch('http://localhost:3000/api/health').then(r => process.exit(r.ok ? 0 : 1)).catch(() => process.exit(1))"]
      interval: 30s
      timeout: 10s
      retries: 3
      start_period: 20s
```

Start the stack:

```bash
docker compose up -d
```

---

## Proxmox Host Setup and Automatic Boot Menu

The physical Proxmox VE host is provisioned directly from the rolling `host-plane` GitHub Release tarball (`proxmox-host-plane.tar.gz`) published on every push to `main` — **no `git clone` is required on the hypervisor**. The release bundle contains only tracked host-plane scripts and systemd units (`install.sh`, `vm-boot-menu.sh`, `pin-smt-1to1.sh`, `vm-boot-menu.json.example`, `vm-boot-menu.service`, `vm-boot-agent.service`, `vm-boot-sync.service`, `vm-boot-sync.timer`); production secrets are never packaged.

> [!IMPORTANT]
> **`--enable-menu` Is Required for Automatic Boot Execution on `/dev/tty1`**: Running `install.sh` **without** `--enable-menu` activates `vm-boot-agent.service` (live profile/VM control while the host is running) and `vm-boot-sync.timer` (periodic catalog Push-Sync), **but copies `vm-boot-menu.service` to `/etc/systemd/system/` in a disabled state**. **Without `--enable-menu`, neither the interactive countdown menu on `/dev/tty1` nor automatic early-boot State-Pull profile execution will start when the Proxmox host boots.** Always pass `--enable-menu` when you want the boot orchestrator to launch automatically at host startup.

### One-Shot Host Provisioning

Run the following commands on the bare-metal Proxmox VE shell to download the latest host bundle, preview the installation plan, and install the orchestrator **with automatic boot-menu startup enabled on `tty1`**:

```bash
# 1. Download and extract the latest rolling host-plane bundle
sudo mkdir -p /opt/proxmox-host
curl -fsSL https://github.com/muzzino-orig/proxmox-vm-boot-manager/releases/latest/download/proxmox-host-plane.tar.gz \
  | sudo tar -xz -C /opt/proxmox-host

# 2. Preview all planned actions without modifying the system
sudo bash /opt/proxmox-host/install.sh --dry-run --enable-menu

# 3. Install scripts, hookscript, and systemd units + enable automatic boot menu on tty1
sudo bash /opt/proxmox-host/install.sh --enable-menu
```

If you are migrating a Proxmox node that previously launched `vm-boot-menu.sh` through custom `getty@tty1` autologin drop-ins or `/root/.bash_profile` / `/root/.bashrc` hooks, combine `--enable-menu` with `--clean-legacy` (see [Boot Menu Activation Modes and TTY1 Handoff](#boot-menu-activation-modes-and-tty1-handoff)):

```bash
sudo bash /opt/proxmox-host/install.sh --enable-menu --clean-legacy
```

> [!WARNING]
> On a brand-new installation where `/usr/local/bin/vm-boot-menu.json` does not exist yet, `install.sh` creates it from the sanitized template (`0600` permissions) and intentionally defers the initial `--sync`. **Before rebooting the Proxmox host**, replace the template placeholders in `/usr/local/bin/vm-boot-menu.json` and run `vm-boot-menu.sh --test` and `vm-boot-menu.sh --sync` as shown in [Host Configuration and Pre-Reboot Validation](#host-configuration-and-pre-reboot-validation).

### Boot Menu Activation Modes and TTY1 Handoff

`proxmox/install.sh` is fully idempotent and deploys the following artifacts:

- `/usr/local/bin/vm-boot-menu.sh` (`0755`) — JSON-driven boot orchestrator and live long-poll daemon (`--daemon`).
- `/usr/local/bin/vm-boot-menu.json` (`0600`) — created from `vm-boot-menu.json.example` **only if absent** (an existing configuration is never overwritten on upgrades).
- `/etc/systemd/system/vm-boot-menu.service` (`0644`) — early-boot console orchestrator bound to `/dev/tty1` (**opt-in via `--enable-menu`**).
- `/etc/systemd/system/vm-boot-agent.service` (`0644`) — background outbound Long-Polling agent for live profile switching and safe single-VM startup without host reboot (**enabled and started by default**, opt out with `--disable-agent`).
- `/etc/systemd/system/vm-boot-sync.service` & `vm-boot-sync.timer` (`0644`) — background catalog Push-Sync (`2 min` after boot, then every `10 min`), always enabled and started.
- `pin-smt-1to1.sh` (`0755`) — installed automatically into the Proxmox `snippets` directory resolved from `settings.hookscript`, active PVE `snippets` storage (`pvesm`), or `local` storage fallback.

Choose the installer mode matching how you want the Proxmox host to behave at boot:

| Operational Mode | Command | Behavior at Host Boot | `getty@tty1.service` Handling |
| :--- | :--- | :--- | :--- |
| **Auto-Start Boot Menu (Recommended)** | `sudo bash install.sh --enable-menu` | `vm-boot-menu.service` runs `/usr/local/bin/vm-boot-menu.sh --boot` on `/dev/tty1`: performs atomic State-Pull (if a profile was staged in the Web App) or displays the interactive countdown menu before applying `default_profile`, sends a `boot-report`, and stays in the interactive menu after confirmation. Hands `tty1` back to `getty@tty1` when a `host_shell` profile exits. `vm-boot-sync.timer` is active. | Snapshots original `getty@tty1` state once to `/var/lib/vm-boot-menu/getty-tty1.state`, disables `getty@tty1` at boot, and automatically starts `getty@tty1` via `ExecStopPost` once the menu exits on `host_shell` (if originally `enabled`). No manual `systemctl mask` required. |
| **Auto-Start + Legacy Hook Migration** | `sudo bash install.sh --enable-menu --clean-legacy` | Same as `--enable-menu`, after backing up and removing legacy tty1 autologin drop-ins (`/etc/systemd/system/getty@tty1.service.d/*.conf`) and legacy `vm-boot-menu.sh` lines in `/root/.bash_profile`, `/root/.profile`, `/root/.bashrc` (verified with `bash -n`). | Prevents infinite `tty1` respawn loops. Note: `install.sh` **refuses** `--enable-menu` if legacy hooks are detected without `--clean-legacy`. |
| **Sync-Only / Manual CLI (Default without flag)** | `sudo bash install.sh` | Enables `vm-boot-sync.timer` so the Web App catalog stays updated, **but leaves `vm-boot-menu.service` boot state unchanged (disabled on fresh installs)**. The boot menu does **not** run automatically on `tty1`; profiles are run manually via CLI (`vm-boot-menu.sh --profile <id>`). | Untouched. |
| **Disable Auto-Start Boot Menu** | `sudo bash install.sh --disable-menu` | Disables `vm-boot-menu.service` at boot while keeping `vm-boot-sync.timer` and CLI tools active. | Restores `getty@tty1.service` to its exact pre-install state (`enabled`, `disabled`, or `masked`) from `/var/lib/vm-boot-menu/getty-tty1.state`. |

### Host Configuration and Pre-Reboot Validation

Edit `/usr/local/bin/vm-boot-menu.json` (`chmod 0600`) with your actual infrastructure parameters (see [`proxmox/vm-boot-menu.json.example`](proxmox/vm-boot-menu.json.example) for the full inline `_guide` documentation):

- **`settings.webapp_host` & `settings.webapp_port`**: IP/hostname and port of the Web Control Plane container (e.g., port `3008`). Leave `webapp_host` empty to operate standalone offline without HTTP probes.
- **`settings.webapp_sync_token`**: Must match the exact `BOOT_PROFILES_SYNC_TOKEN` configured on the Web Control Plane.
- **`settings.timeout` & `settings.default_profile`**: Boot countdown in seconds and profile ID launched automatically when the countdown expires without keyboard input or a staged profile.
- **`settings.hookscript`**: Proxmox snippet volume reference (for example `local:snippets/pin-smt-1to1.sh` or `local-btrfs:snippets/pin-smt-1to1.sh`). Ensure the target storage has the **Snippets** content type enabled in the Proxmox Web UI (*Datacenter → Storage → Edit → Content: Snippets*).
- **`settings.smt_pairs`**: Physical CPU thread sibling pairs available for guest allocation (leaving host/housekeeping threads excluded as desired).
- **`hardware.gpu` & `hardware.bluetooth`**: Your real VFIO PCIe mapping/address (`qm set -hostpciN`) and exclusive USB `VID:PID` (`qm set -usbN`).
- **`vms` & `profiles`**: Your guest catalog (`vmid`, `name`, optional per-VM slot overrides) and dynamic profile definitions (`vm_profile`, `host_gui`, `host_shell`, `shutdown_all`).

> [!NOTE]
> `proxmox/vm-boot-menu.json` (any real host file containing private hardware IDs, VM IDs, LAN addresses, and sync tokens) is **gitignored**. Only the sanitized [`proxmox/vm-boot-menu.json.example`](proxmox/vm-boot-menu.json.example) template is tracked in Git.

Validate the configuration and publish the initial catalog to the Web App before rebooting:

```bash
# 1. Run blocking validation (JSON syntax, SMT pair integrity, HugePages RAM pool, VM existence)
sudo /usr/local/bin/vm-boot-menu.sh --test

# 2. Preview the resolved v2.1 JSON snapshot (GiB/MiB allocations and CPU affinity ranges)
sudo /usr/local/bin/vm-boot-menu.sh --list-json

# 3. Simulate a specific profile without mutating any VM (replace '1' with one of your profile IDs)
sudo /usr/local/bin/vm-boot-menu.sh --dry-run 1

# 4. Perform a strict synchronous Push-Sync to populate the Web Control Plane dashboard immediately
sudo /usr/local/bin/vm-boot-menu.sh --sync
```

### Host Installer Flags

Full CLI reference for `proxmox/install.sh`:

| Flag | Effect |
| :--- | :--- |
| `--enable-menu` | Enable `vm-boot-menu.service` on `/dev/tty1` at boot, snapshot original `getty@tty1` state once, and hand `tty1` back to `getty@tty1` on menu exit. **Required for automatic boot-menu startup.** |
| `--disable-menu` | Disable `vm-boot-menu.service` at boot and restore `getty@tty1.service` to its exact pre-install state. |
| `--disable-agent`, `--no-agent` | Do not enable or start `vm-boot-agent.service` (disables live hot-switching and QEMU single-VM hardware pre-checks from the Web App). |
| `--clean-legacy` | Back up (to `/root/backup-legacy-tty1-<timestamp>`) and remove legacy `getty@tty1` autologin drop-ins and legacy `vm-boot-menu.sh` invocations in `/root/.bash_profile`, `/root/.profile`, `/root/.bashrc`. |
| `--dry-run` | Print every planned file copy and `systemctl` mutation without modifying the host. |
| `--config <file>` | Seed `/usr/local/bin/vm-boot-menu.json` (when absent) from `<file>` instead of `vm-boot-menu.json.example`. |
| `--snippets-dir <path>` | Override automatic Proxmox storage detection and install/remove `pin-smt-1to1.sh` directly in `<path>`. |
| `--no-smt` | Skip installing the `pin-smt-1to1.sh` QEMU hookscript. |
| `--no-sync` | Skip the post-install `vm-boot-menu.sh --sync` catalog publication step. |
| `--uninstall` | Stop and remove installed systemd units, `pin-smt-1to1.sh`, and `/usr/local/bin/vm-boot-menu.sh`, and restore `getty@tty1.service` (preserves `/usr/local/bin/vm-boot-menu.json`). |
| `--purge-config` | Must be combined with `--uninstall`: also deletes `/usr/local/bin/vm-boot-menu.json`. |
| `-h`, `--help` | Print installer usage and exit. |

### Boot Orchestrator CLI Flags

Full CLI reference for `/usr/local/bin/vm-boot-menu.sh`:

| Flag | Effect |
| :--- | :--- |
| *(no arguments)* | Open the manual interactive menu immediately (skips Push-Sync, State-Pull, and boot countdown; includes non-destructive `q` exit without stopping VMs; never holds the execution lock while idle). |
| `--boot` | Run the `tty1` boot flow used by `vm-boot-menu.service`: background best-effort Push-Sync → atomic State-Pull (`?consume=true`) → interactive countdown menu (if no profile was staged) → apply profile → send `boot-report` → keep the interactive menu open on `tty1` (exits to `getty@tty1` only when a `host_shell` profile completes). |
| `--test`, `--validate` | Run fail-fast validation of JSON schema, `HugePages_Total` / fallback RAM pool, SMT pair integrity, hardware exclusivity, and Proxmox VM existence without applying changes. |
| `--dry-run <id>` | Simulate profile `<id>` and print every resolved `qm set` / `qm start` / `systemctl` command without mutating state. |
| `--profile <id>` | Execute profile `<id>` immediately, bypassing State-Pull and the interactive menu (performs live teardown of conflicting VMs, `lightdm`, and host `btusb`). |
| `--start-vm <vmid>` | Start a single stopped QEMU VM **only after** verifying non-destructively that VFIO GPU, USB Bluetooth, free HugePages, and CPU `affinity` threads do not conflict with running VMs or `host_gui`. |
| `--daemon` | Run the continuous background outbound Long-Polling loop (`vm-boot-agent.service`) consuming live directives from `GET /api/proxmox/live-command?consume=true&wait=25`. |
| `--list-json` | Output the resolved v2.1 boot-profile catalog snapshot (including computed `ram_gib`, `ram_mib`, and compact `affinity` ranges) to `stdout`. |
| `--sync` | Perform a synchronous, strict Push-Sync of the `--list-json` payload to `POST /api/proxmox/boot-profiles/sync` and exit non-zero on failure. |
| `--config <file>` | Read configuration from `<file>` instead of `/usr/local/bin/vm-boot-menu.json`. |
| `-h`, `--help` | Print orchestrator usage and exit. |

> [!TIP]
> To validate a production-shaped `vm-boot-menu.json` on a developer laptop or CI runner with fewer physical threads than the Proxmox host, override the detected online CPU range via `VM_BOOT_ONLINE_CPUS_OVERRIDE=0-15 bash proxmox/vm-boot-menu.sh --config <file> --test`.

### Host Updates and Uninstallation

To update an existing Proxmox host to a newer `host-plane` release while preserving `/usr/local/bin/vm-boot-menu.json`:

```bash
curl -fsSL https://github.com/muzzino-orig/proxmox-vm-boot-manager/releases/latest/download/proxmox-host-plane.tar.gz \
  | sudo tar -xz -C /opt/proxmox-host
sudo bash /opt/proxmox-host/install.sh --enable-menu
```

To cleanly uninstall the host plane:

```bash
# Uninstall units, hookscript, and orchestrator while keeping /usr/local/bin/vm-boot-menu.json
sudo bash /opt/proxmox-host/install.sh --uninstall

# Or remove everything including /usr/local/bin/vm-boot-menu.json
sudo bash /opt/proxmox-host/install.sh --uninstall --purge-config
```

---

## Environment Variables

All sensitive Web Control Plane configuration is injected strictly at runtime through server-side environment variables (never exposed via `NEXT_PUBLIC_`). Copy [`.env.example`](.env.example) as your starting template:

```bash
cp .env.example .env.local
```

| Variable | Description | Code Default (Unset) | `.env.example` / Prod Value | Required in Prod |
| :--- | :--- | :--- | :--- | :---: |
| `NODE_ENV` | Runtime environment (`development`, `production`, `test`) | `development` | `production` | Yes |
| `STRICT_ENV_VALIDATION` | Enforce fail-fast Zod validation at server boot when `NODE_ENV=production` | `false` | `true` (recommended) | Recommended |
| `DATABASE_URL` | Base PostgreSQL connection URI (trailing slash supported; `PROJECT_DB_NAME` is appended) | `postgresql://postgres:postgres@localhost:5432/` | `postgresql://user:pass@x.x.x.x:5432/` | Yes |
| `PROJECT_DB_NAME` | Target PostgreSQL database name auto-created by `scripts/init-db.js` | `proxmox_vm_boot_manager` | `proxmox_vm_boot_manager` | Yes |
| `AUTH_SECRET` | Secret key used by `jose` to sign stateless HS256 session JWTs (min 16 chars in strict mode; 32+ recommended) | Dev fallback only | `<32+_CHAR_RANDOM_SECRET>` | Yes |
| `COOKIE_SECURE` | Controls the `Secure` cookie attribute (`SameSite=None` when `true`, `SameSite=Lax` when `false`). **Must be set to `"false"` when accessing over plain HTTP LAN without TLS** | `true` (unless set to `"false"`) | `"false"` on HTTP LAN / `"true"` behind HTTPS | Yes |
| `INIT_ADMIN_EMAIL` | Administrator email auto-seeded into PostgreSQL by `scripts/seed-admin.js` | `admin@example.local` | `admin@homelab.local` | Yes |
| `INIT_ADMIN_PASSWORD` | Administrator password hashed with `bcryptjs` on initial seed (min 8 chars in strict mode) | Dev fallback only | `<STRONG_PASSWORD>` | Yes |
| `PROXMOX_HOST` | IP address or hostname of the Proxmox VE server | `127.0.0.1` | `x.x.x.x` | Yes |
| `PROXMOX_PORT` | Proxmox VE API/Web port | `8006` | `8006` | Yes |
| `PROXMOX_NODE` | Target Proxmox VE node name | `pve` | `pve` | Yes |
| `PROXMOX_USER` | Proxmox username (`root@pam`) or API Token ID (`user@pve!tokenid`, auto-detected via `!`) | `root@pam` | `root@pam` or `user@pve!token` | Yes |
| `PROXMOX_PASSWORD` | Proxmox user password or API Token Secret | `""` | `<PROXMOX_SECRET>` | Yes |
| `PROXMOX_SSL_INSECURE` | Allow self-signed TLS certificates on Proxmox `pveproxy` | `true` | `true` | Yes |
| `PROXMOX_MAC_ADDRESS` | Physical NIC MAC address of the Proxmox motherboard for Wake-on-LAN | `00:00:00:00:00:00` | `xx:xx:xx:xx:xx:xx` | Yes |
| `PROXMOX_WOL_BROADCAST` | Subnet broadcast IP address for UDP Magic Packets | `255.255.255.255` | `x.x.x.x` | Yes |
| `BOOT_PROFILES_SYNC_TOKEN` | Shared Bearer secret authenticating all four host channels (`sync`, `consume`, `live-command`, `boot-report`); empty disables host channels with `HTTP 503` | `""` | `<LONG_RANDOM_TOKEN>` | Yes |
| `ENABLE_SIMULATION` | Enable full offline in-memory simulation (Proxmox node, VMs, v2.1 catalog, database fallback) | `false` | `false` (`true` in CI / sandbox) | No |

> [!IMPORTANT]
> `BOOT_PROFILES_SYNC_TOKEN` authenticates every host-to-webapp request via `Authorization: Bearer <token>` (verified in constant time over SHA-256 digests): `POST /api/proxmox/boot-profiles/sync` (Push-Sync), `GET /api/proxmox/boot-profile?consume=true` (atomic State-Pull), `GET/POST /api/proxmox/live-command` (live agent Long-Polling and outcome reports), and `POST /api/proxmox/boot-report` (execution telemetry). Configure the identical value in `settings.webapp_sync_token` inside `/usr/local/bin/vm-boot-menu.json`.

Keep production secrets strictly outside version control:

> [!CAUTION]
> **Zero Secrets in Git**: Never commit `.env` or `.env.local` files, real passwords, API tokens, private LAN IP addresses, hardware MAC addresses, or personal host paths. Keep all real credentials in gitignored local files or external `secrets.env` mounts.

---

## Boot Profile Contract and Dashboard Workflows

The Proxmox host configuration is the **single source of truth**. The Web App never hardcodes or invents boot profiles: it validates and renders whatever v2.1 snapshot the host published.

### Snapshot Envelope (`v2.1`)

| Field | Type | Description |
| :--- | :--- | :--- |
| `ram_pool_gib` | `int` (positive) | Resolved RAM pool in GiB (derived from `/proc/meminfo` `HugePages_Total` or `ram_fallback_gib`) |
| `ram_pool_mib` | `int` (positive) | Same RAM pool expressed in MiB (`ram_pool_gib * 1024`) |
| `ram_pool_source` | `string` | Origin of the pool value (`hugepages` or fallback description) |
| `default_profile` | `string` | Profile `id` automatically applied when the boot countdown expires (must exist in `profiles[]`) |
| `profiles` | `array` (min 1) | Ordered list of resolved profile objects with unique non-whitespace string `id`s |

### Discriminated Profile Entries (`profiles[]`)

| `type` | Additional Resolved Fields | Orchestrator Behavior |
| :--- | :--- | :--- |
| `vm_profile` | `vms[]` containing `vmid`, `name`, `cores`, `affinity`, `ram_pct`, `ram_gib`, `ram_mib`, `gpu`, `bluetooth`, `vga` | Shuts down conflicting guests, applies resolved CPU/RAM/PCIe/USB settings via `qm set`, and starts the listed VMs |
| `host_gui` | optional `bluetooth` (`boolean`) | Verifies exclusive Bluetooth ownership (when `bluetooth: true`), loads `btusb`, and starts the host desktop display manager |
| `host_shell` | — | Leaves the hypervisor in headless console mode with guests stopped for minimal power consumption |
| `shutdown_all` | — | Performs a controlled ACPI shutdown of every running guest |

### Dashboard Execution Branches

When an administrator selects a profile in `BootProfileModal`, the Web Control Plane routes execution based on live node state:

| Node State & Profile Type | Dashboard UI Action | End-to-End Orchestration Flow |
| :--- | :--- | :--- |
| Host **offline** (any profile) | `Prenota e Avvia con WoL` | Stages the selected profile in RAM (10-min TTL) and dispatches UDP Wake-on-LAN Magic Packets (**Stage + WoL**). At early boot `vm-boot-menu.service` consumes the profile atomically. |
| Host **online**, `shutdown_all` | `Spegni Tutte le VM (Senza Riavvio)` | Executes direct Proxmox REST ACPI shutdown of all running guests immediately — no profile staging and no host reboot. |
| Host **online**, Live Agent **active** | `Applica Ora (Senza Riavvio)` | Dispatches an instant Long-Poll directive to `vm-boot-agent.service`: shuts down conflicting VMs/`lightdm`/`btusb`, rebalances `qm set` resources, and boots the new profile in ~10–30s **without rebooting the Proxmox host** (tracked live in `ServerStatusBar`). |
| Host **online**, `Forza riavvio` checked (or Live Agent offline) | `Prenota e Riavvia Nodo` | Stages the selected profile in RAM (10-min TTL) and triggers a native Proxmox node reboot (**Stage + Host Reboot**), serving as an optional full-hardware-reset fallback. |
| Single VM card in `VMList` | `Avvia` / `Arresta` / `Riavvia` / `Stop` | `Arresta` (ACPI), `Riavvia`, and `Stop` (2-step confirmed force stop) run via Proxmox REST API; `Avvia` on a QEMU VM runs a non-destructive hardware conflict pre-check via `vm-boot-agent.service` (`--start-vm <vmid>`) before booting. |
| Staged reservation active | `Annulla prenotazione` | Calls `DELETE /api/proxmox/boot-profile` to clear the volatile boot reservation before the host consumes it. |

> [!TIP]
> Live profile switching (`Applica Ora (Senza Riavvio)`) handles mutual teardown across `vm_profile`, `host_gui` (`lightdm` + host `btusb`), `host_shell`, and `shutdown_all` under `/run/vm-boot-menu.lock` without rebooting the hypervisor. If a particular PCIe device ever exhibits a VFIO Function Level Reset quirk, check **Forza riavvio completo del nodo Proxmox** in the modal to perform a clean cold-boot reallocation.

---

## Local Development and Verification

`npm` is the sole supported package manager (`package-lock.json` with `npm ci`; `yarn`, `pnpm`, and `bun` are not used).

### 1. Local Development (Live Homelab or Offline Simulation)

```bash
# 1. Install dependencies
npm install

# 2. Create your local environment file (.env.local is gitignored)
cp .env.example .env.local
# Edit .env.local with live Proxmox/PostgreSQL settings, OR set ENABLE_SIMULATION=true

# 3. Start the Next.js development server on http://localhost:3000
npm run dev
```

> [!TIP]
> **Offline / Cloud Sandbox Mode**: In environments without route access to private LAN IPs or PostgreSQL (CI runners, cloud IDEs), set `ENABLE_SIMULATION=true`. All API routes, WoL actions, VM controls, activity logs, and a v2.1 mock boot-profile catalog operate seamlessly in memory via `globalThis`.

### 2. Local Standalone Production Build

```bash
# Build the standalone Next.js bundle without requiring live secrets
ENABLE_SIMULATION=true npm run build

# Verify standalone entrypoint output exists
test -f .next/standalone/server.js

# Start standard Next.js production server (or run `node .next/standalone/server.js`)
npm start
```

### 3. Verification and Automated Test Suite

The repository includes unit tests, API route integration tests, Bash harnesses for both `vm-boot-menu.sh` and `install.sh`, static shell analysis, and cross-plane schema contract verification (matching [`.github/workflows/ci.yml`](.github/workflows/ci.yml)):

```bash
# TypeScript strict typecheck & ESLint
npx tsc --noEmit
npm run lint

# Vitest suite (unit tests, BFF integration routes, and Bash script harnesses)
npm test

# Host shell scripts syntax & ShellCheck error gate
bash -n proxmox/*.sh
shellcheck --severity=error proxmox/*.sh

# End-to-end dual-plane contract check (validates `vm-boot-menu.sh --list-json` against Zod v2.1)
VM_BOOT_ONLINE_CPUS_OVERRIDE=0-15 bash proxmox/vm-boot-menu.sh --config proxmox/vm-boot-menu.json.example --test
bash proxmox/install.sh --dry-run
node --disable-warning=MODULE_TYPELESS_PACKAGE_JSON .github/scripts/validate-boot-contract.mjs
```

---

## Tech Stack

| Layer | Technology | Role in Project |
| :--- | :--- | :--- |
| **Framework** | [Next.js 16](https://nextjs.org/) (App Router) | React 19 UI + Node.js BFF API routes, TypeScript 5.9 strict mode, `output: 'standalone'` |
| **Styling & Motion** | [Tailwind CSS v4](https://tailwindcss.com/), `motion` | `@tailwindcss/postcss`, `tw-animate-css`, `clsx`, `tailwind-merge`, responsive dark UI |
| **Icons & PWA** | [Lucide React](https://lucide.dev/), Service Worker | Standalone Web App Manifest (`app/manifest.ts`), idle-deferred `public/sw.js` registration |
| **Database & ORM** | [PostgreSQL](https://www.postgresql.org/) & [Drizzle ORM](https://orm.drizzle.team/) | `users`, `boot_profile_snapshots`, and `activity_logs` tables; native startup migrations |
| **Schema Validation** | [Zod v4](https://zod.dev/) | Environment schema (`src/env.ts`), v2.1 boot-profile snapshot & `boot-report` contracts |
| **Authentication** | `jose` (JWT) & `bcryptjs` | Stateless HS256 cookies (`HttpOnly`, sliding 90d/1d window) + 12-hour brute-force lockout shield |
| **Hypervisor & Network** | Proxmox VE REST API & Node `dgram` | Ticket & API Token auth, explicit `Content-Length` (`pveproxy` 501 fix), UDP WoL broadcaster |
| **Host Orchestration** | Bash, `systemd`, `jq`, `qm`, `pvesm`, `taskset` | Early-boot `tty1` menu, hardware arbitration, periodic Push-Sync timer, 1:1 QEMU SMT pinning |
| **Testing & QA** | [Vitest](https://vitest.dev/), ShellCheck | Unit, BFF route integration, isolated Bash unit/installer harnesses, cross-plane contract CI |
| **Container & CI/CD** | Docker (2-stage Alpine) & GitHub Actions | Multi-arch GHCR (`amd64`/`arm64`), root-only Unraid `proxmox.xml` deploy, rolling `host-plane` release |

---

## Repository Structure

```text
.
├── .agents/                          # Workspace AI agent rules and verify-stack skill
├── .github/
│   ├── scripts/
│   │   └── validate-boot-contract.mjs # Cross-plane CI check: vm-boot-menu.sh --list-json -> Zod v2.1
│   └── workflows/
│       ├── ci.yml                    # PR gate: tsc, lint, vitest, standalone build, shellcheck, contract
│       └── docker-publish.yml        # Release pipeline: multi-arch GHCR, Unraid XML, host-plane tarball
├── app/
│   ├── api/
│   │   ├── auth/                     # Stateless JWT endpoints: login, logout, me
│   │   ├── health/                   # Container & Service Worker health probe
│   │   └── proxmox/                  # BFF routes: public-status, node-stats, wol, shutdown,
│   │                                 #   vms, vms/[vmid]/action, vms/shutdown-all, diagnostics,
│   │                                 #   logs, boot-profile, boot-profiles, boot-profiles/sync,
│   │                                 #   boot-report, live-command
│   ├── globals.css                   # Tailwind CSS v4 theme & directives
│   ├── layout.tsx                    # Root layout, PWA metadata, idle SW registrar
│   ├── manifest.ts                   # Standalone PWA Web App Manifest
│   ├── not-found.tsx                 # Custom 404 route
│   └── page.tsx                      # Main interactive control-plane dashboard
├── components/
│   ├── BootProfileModal.tsx          # Dynamic v2.1 profile picker & Stage+WoL / Stage+Reboot workflow
│   ├── DiagnosticsModal.tsx          # Live network & API ring-buffer trace inspector
│   ├── Header.tsx                    # Top navigation bar, session controls, PWA install trigger
│   ├── LoginCard.tsx                 # Authentication view with lockout feedback
│   ├── NodeDetailsModal.tsx          # Host CPU, RAM, kernel, and load telemetry modal
│   ├── PWAInstallButton.tsx          # Client install prompt handler
│   ├── SWRegister.tsx                # Idle-callback Service Worker registration (radio wake-up safe)
│   ├── ServerStatusBar.tsx           # Power state, 5-slot cognitive action bar, staged-profile banner
│   ├── ShutdownAllVMsModal.tsx       # Guest-only controlled ACPI shutdown confirmation
│   ├── ShutdownConfirmationModal.tsx # Full physical host ACPI shutdown confirmation
│   └── VMList.tsx                    # Real-time VM/LXC workload cards and lifecycle actions
├── drizzle/                          # SQL migrations and Drizzle metadata snapshots
├── hooks/
│   ├── useIsClient.ts                # Hydration-safe client mount hook
│   └── usePWAInstall.ts              # BeforeInstallPrompt state manager
├── lib/
│   ├── activityLog.ts                # Durable lifecycle event writer (PostgreSQL activity_logs)
│   ├── auth.ts                       # HS256 JWT signing, cookie flags, credential validation
│   ├── bootProfile.ts                # Catalog persistence, RAM staging (10m TTL), SHA-256 token verify
│   ├── bootProfileTypes.ts           # Zod v4 schemas & TypeScript types (v2.1 snapshot + boot-report)
│   ├── formatters.ts                 # Byte, uptime, and defensive Proxmox loadavg formatters
│   ├── liveCommand.ts                # Outbound Long-Polling live command broker & agent heartbeat
│   ├── loginLockout.ts               # Sliding-window brute-force shield (6 failures / 5m -> 12h lock)
│   ├── memoryLogger.ts               # Zero-disk circular ring buffer (1h TTL, 1000 entries max)
│   ├── proxmox.ts                    # Proxmox VE REST client + globalThis simulation engine
│   ├── utils.ts                      # Defensive error extraction (getErrorMessage) & client IP helper
│   └── wol.ts                        # Multi-destination UDP Magic Packet builder & dispatcher
├── proxmox/
│   ├── install.sh                    # Idempotent host-plane installer (--enable-menu, --disable-menu,
│   │                                 #   --disable-agent, --clean-legacy, --uninstall, --purge-config)
│   ├── pin-smt-1to1.sh               # QEMU snippet hookscript for 1:1 physical SMT vCPU pinning
│   ├── vm-boot-agent.service         # Systemd daemon for outbound Long-Polling live commands (default on)
│   ├── vm-boot-menu.json.example     # Sanitized v2.1 host configuration template with inline _guide
│   ├── vm-boot-menu.service          # Systemd unit for early-boot menu on /dev/tty1 (opt-in)
│   ├── vm-boot-menu.sh               # Bare-metal Proxmox boot orchestrator & live agent (/usr/local/bin/)
│   ├── vm-boot-sync.service          # Systemd oneshot unit executing vm-boot-menu.sh --sync
│   └── vm-boot-sync.timer            # Systemd timer (2 min after boot, then every 10 min)
├── public/                           # PWA Service Worker (sw.js) and application icons
├── scripts/
│   ├── init-db.js                    # Zero-touch PostgreSQL database creation at container boot
│   ├── migrate.js                    # Production Drizzle ORM migration runner
│   └── seed-admin.js                 # Idempotent initial administrator seeding
├── src/
│   ├── db/                           # Drizzle schema (users, boot_profile_snapshots, activity_logs)
│   └── env.ts                        # Build-resilient / prod-strict Zod environment validator
├── tests/
│   ├── bash/                         # Vitest + isolated Bash harnesses for vm-boot-menu.sh & install.sh
│   ├── integration/                  # Next.js BFF API route integration tests
│   └── unit/                         # Unit tests for auth lockout, catalog, logger, formatters, tokens
├── .env.example                      # Sanitized environment configuration template
├── AGENTS.md                         # Engineering directives, dual-plane rules, and Git workflow gates
├── ARCHITECTURE.md                   # Deep technical & protocol architecture specification
├── CHANGELOG.md                      # Release history (Keep a Changelog format)
├── Dockerfile                        # Hardened 2-stage non-root Alpine standalone build (< 220 MB)
├── docker-compose.yml                # Reference PullOps container deployment
├── entrypoint.sh                     # Container startup orchestrator (init-db -> migrate -> seed -> serve)
├── next.config.ts                    # Next.js standalone output configuration
└── proxmox.xml                       # Root-only Unraid Community Applications template
```

---

## Agent Tooling (Machine-Local)

The tracked agent-governance content is `AGENTS.md` (root gateway), `.agents/rules/*.md` (always-on routing rules), and `.agents/skills/verify-stack/` (validation skill). Everything below is **machine-local and gitignored** — recreate it per machine and per agent:

- **OpenCode** — `opencode.json` at the repository root wires the rule files and the local MCP servers (sanitized shape):

  ```json
  {
    "$schema": "https://opencode.ai/config.json",
    "instructions": [".agents/rules/code-intelligence.md", ".agents/rules/db-intelligence.md"],
    "mcp": {
      "servers": {
        "graphify": { "type": "local", "command": ["<graphify-mcp-binary>", "<repo-root>/graphify-out/graph.json"] },
        "postgres": { "type": "local", "command": ["<postgres-mcp-wrapper>", "proxmox_vm_boot_manager"] }
      }
    }
  }
  ```

- **Antigravity** — workspace plugin `.agents/plugins/proxmox-code-intel/` (`plugin.json`, `mcp_config.json` with absolute machine paths, `hooks.json` plus the PreToolUse read-guard hook). Its servers are plugin-scoped (`proxmox-code-intel_graphify` / `proxmox-code-intel_postgres`); the per-environment name mapping is documented in `.agents/rules/code-intelligence.md`.
- **Global MCP** — `context7` is configured outside the repository (`~/.gemini/config/mcp_config.json`, `~/.config/opencode/opencode.json`); never redefine it in project configs.
- **Knowledge graph** — `graphify-out/` (rebuilt by the `.git/hooks` graphify hooks on commit/checkout/merge) and `.graphifyignore` are machine-local and ignored via `.gitignore`.

Routing rules and tool usage: `.agents/rules/code-intelligence.md` and `.agents/rules/db-intelligence.md`.

---

## Documentation and Governance

Contributors and AI coding assistants **must** review and adhere to the project specifications:

- [`ARCHITECTURE.md`](ARCHITECTURE.md): Deep system blueprint covering hardware arbitration internals, Mermaid protocol sequences, `tty1` / `getty@tty1` lifecycle handoff, two-tier logging, `pveproxy` HTTP 501 mitigation, and the 2-stage Docker runner.
- [`AGENTS.md`](AGENTS.md): Authoritative architectural directives, zero-secrets policy, BFF isolation rules, and mandatory Git confirmation gates.
- [`CHANGELOG.md`](CHANGELOG.md): Versioned release history in Keep a Changelog format.

---

## License

This project is licensed under the MIT License. See [`LICENSE`](LICENSE) for details.
