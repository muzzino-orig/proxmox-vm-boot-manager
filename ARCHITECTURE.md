# System Architecture & Technical Specifications

> **System Blueprint**: Proxmox VM Boot Manager (`proxmox-vm-boot-manager`)
> **Target Environment**: Proxmox VE 7.x / 8.x / 9.x (Bare-Metal Hypervisor) & any Docker-capable always-on host
> **Classification**: Distributed Dual-Plane Hybrid Infrastructure

For step-by-step installation, `--enable-menu` activation, environment variables, and CLI flag tables, see [`README.md`](README.md). This document specifies the internal protocols, hardware arbitration model, `systemd` / `tty1` lifecycle, security design, and build/CI pipelines.

### Table of Contents

- [Executive Summary and Dual-Plane Paradigm](#executive-summary-and-dual-plane-paradigm)
- [Hardware Arbitration and 1-to-1 SMT Pinning](#hardware-arbitration-and-1-to-1-smt-pinning)
- [Host Systemd Architecture and TTY1 Lifecycle](#host-systemd-architecture-and-tty1-lifecycle)
- [Boot Profile Contract v2.1 and Live Command Schemas](#boot-profile-contract-v21-and-live-command-schemas)
- [Four-Channel Dual-Plane Synchronization Protocol](#four-channel-dual-plane-synchronization-protocol)
- [Network Architecture, Security, and Two-Tier Logging](#network-architecture-security-and-two-tier-logging)
- [Proxmox VE Integration and pveproxy HTTP 501 Mitigation](#proxmox-ve-integration-and-pveproxy-http-501-mitigation)
- [Live Homelab Default and Simulation Parity](#live-homelab-default-and-simulation-parity)
- [Docker 2-Stage Standalone Runner](#docker-2-stage-standalone-runner)
- [CI Verification Gate and GitOps Publishing Pipeline](#ci-verification-gate-and-gitops-publishing-pipeline)

---

## Executive Summary and Dual-Plane Paradigm

**Proxmox VM Boot Manager** solves the operational and electrical efficiency trade-off of a high-power bare-metal Proxmox workstation (equipped with VFIO GPU passthrough, HugePages memory pools, and pinned CPU threads) by decoupling always-on control from on-demand compute:

```text
                              THE DISTRIBUTED DUAL-PLANE MODEL
┌──────────────────────────────────────────────────┐      ┌──────────────────────────────────────────────────┐
│              PLANE A: WEB CONTROL PLANE          │      │         PLANE B: HOST HYPERVISOR PLANE           │
│         (Containerized Next.js, always-on)       │      │       (Bare-Metal Shell on Proxmox VE)           │
│                                                  │      │                                                  │
│  - 24/7 low-power operation                      │      │  - High-performance workstation, on demand       │
│  - Single-pane-of-glass PWA dashboard            │      │  - Hardware-agnostic JSON single source of truth │
│  - Stateless HS256 JWT + 12h lockout shield      │      │  - VFIO PCIe / USB & HugePages arbitration       │
│  - Catalog & lifecycle audit in PostgreSQL       │◄────►│  - Early-boot tty1 orchestrator (--enable-menu)  │
│  - Outbound Long-Poll live command broker (RAM)  │      │  - Live hot-switch daemon (vm-boot-agent)        │
│  - Volatile staged profile (RAM, 10-min TTL)     │      │  - 1:1 physical SMT pinning (pin-smt-1to1.sh)    │
│  - Multi-destination UDP WoL dispatcher          │      │  - Push-Sync, Boot-Pull, Live-Poll, Boot-Report  │
│  - Zero-disk ring logger (RAM, 1h TTL)           │      │  - Fail-fast validation & non-destructive checks │
└──────────────────────────────────────────────────┘      └──────────────────────────────────────────────────┘
```

1. **Plane A — Web Control Plane (Always-On)**:
   A containerized Next.js 16 App Router PWA and Node.js Backend-for-Frontend (BFF) running 24/7 on a low-power host. It authenticates operators, persists the latest host-published boot-profile catalog and discrete lifecycle audit events in PostgreSQL, holds operational polling logs, early-boot reservations, and outbound Long-Polling live directives strictly in RAM, dispatches Wake-on-LAN packets, and proxies live Proxmox VE REST API calls.

2. **Plane B — Host Hypervisor Plane (On-Demand)**:
   A bare-metal Proxmox VE node configured via `/usr/local/bin/vm-boot-menu.json`. At runtime, `vm-boot-agent.service` (`vm-boot-menu.sh --daemon`) maintains an outbound Long-Polling connection to Plane A to apply complete hardware-arbitrated profile transitions (including mutual `host_gui` `lightdm`/`btusb` teardown) and non-destructive single-VM startups without rebooting the host. When opted in via `install.sh --enable-menu`, `vm-boot-menu.service` also runs on `/dev/tty1` at early boot to consume cold-boot reservations or present the physical countdown menu.

> [!IMPORTANT]
> **Strict Hardware Agnosticism**: No CPU model, core count, RAM capacity, VM ID, PCIe address, or profile list is hardcoded in application code, schemas, or governance rules. `/usr/local/bin/vm-boot-menu.json` on the Proxmox host is the sole authoritative definition.

---

## Hardware Arbitration and 1-to-1 SMT Pinning

### The Passthrough and Resource Exclusivity Problem

Assigning a physical PCIe device (such as a discrete GPU) to a guest through **VFIO / IOMMU passthrough** grants exclusive direct hardware ownership. Two guests claiming the same device simultaneously trigger PCIe bus lockups, Function Level Reset (FLR) hangs, or host kernel panics. Equal exclusivity constraints apply to:

- **Physical SMT Thread Siblings**: Splitting one physical core's sibling threads across two distinct guests causes cache/execution contention and asymmetric latency; the orchestrator enforces whole-pair allocation (`[E-CPU-05]`).
- **HugePages-Backed RAM Pools**: Derived dynamically from `HugePages_Total` in `/proc/meminfo` (or `settings.ram_fallback_gib`). Every guest receives an exact 1 GiB (`1024 MiB`) multiple; rounding remainders at `100%` pool utilization favor the `primary: true` guest, while effective allocations exceeding the pool raise a blocking `[E-RAM-04]` error before any `qm set` executes.
- **Exclusive USB Peripherals**: A declared `hardware.bluetooth.usb_id` (`VID:PID`) cannot be owned concurrently by the host desktop (`host_gui` with `bluetooth: true`) and a running guest (`[E-HW-05]`, `[E-HW-06]`, `[E-HW-08]`).

### Fail-Fast Validation and Execution Pipeline

```mermaid
flowchart TD
    Load["Read /usr/local/bin/vm-boot-menu.json"] --> Validate["Blocking validation: JSON, SMT pairs, HugePages RAM, device exclusivity"]
    Validate -->|Invariant violated| Abort["Abort with stable error code - zero VM mutations"]
    Validate -->|Valid| BgSync["Background best-effort Push-Sync to Web App"]
    BgSync --> Pull["Atomic State-Pull: GET /api/proxmox/boot-profile?consume=true"]
    Pull -->|Staged profile consumed| Apply["Rebalance via qm set and launch target workload"]
    Pull -->|None staged or Web App offline| Menu["Interactive TTY1 countdown menu"]
    Menu -->|Operator selects key| Apply
    Menu -->|Countdown expires| Default["Apply default_profile"]
    Default --> Report["Best-effort Boot-Report: POST /api/proxmox/boot-report"]
    Apply --> Report
```

Validation reports deterministic error prefixes (`E-CLI-*`, `E-CFG-*`, `E-CPU-*`, `E-RAM-*`, `E-HW-*`, `E-NET-*`) and non-blocking warnings (`W-CPU-*`, `W-ENV-*`), allowing off-host validation on machines with fewer online CPUs (or via `VM_BOOT_ONLINE_CPUS_OVERRIDE`).

### 1:1 Physical vCPU Pinning (`proxmox/pin-smt-1to1.sh`)

Proxmox's native `affinity` setting restricts the set of host CPUs a QEMU process may schedule onto, but does not pin individual vCPU threads 1:1 to ordered SMT sibling pairs. The companion QEMU snippet hookscript (`pin-smt-1to1.sh`, wired through `settings.hookscript`) operates in two lifecycle phases:

1. **`pre-start` Guard**: Reads `/etc/pve/qemu-server/<VMID>.conf` and verifies that `cores * sockets` matches any explicit `-smp <N>` token inside `args:`. On mismatch it aborts VM startup (`[ERR-SMT]`, exit `1`) and logs to `syslog` (`vm-cpu-pin`) rather than booting a misconfigured topology.
2. **`post-start` 1:1 Thread Pinning**: Reads the allowed `affinity` CPU set, orders host CPUs strictly by physical sibling topology (`/sys/devices/system/cpu/cpu<N>/topology/thread_siblings_list`), waits up to 5 seconds for all `CPU <idx>/KVM` tasks under `/proc/<PID>/task/*/comm`, and pins each virtual CPU thread 1:1 to its designated physical thread via `taskset -pc`.

---

## Host Systemd Architecture and TTY1 Lifecycle

`proxmox/install.sh` provisions four `systemd` units onto `/etc/systemd/system/` with explicit separation between **periodic catalog synchronization** (always active), **live background command listening** (active by default, opt out via `--disable-agent`), and **physical console boot interception** (explicit opt-in via `--enable-menu`):

### 1. Periodic Catalog Synchronization (`vm-boot-sync.timer` + `vm-boot-sync.service`)
- **Enabled and restarted by default** on every `install.sh` run (`systemctl enable vm-boot-sync.timer && systemctl restart vm-boot-sync.timer`).
- Fires `OnBootSec=2min` and `OnUnitActiveSec=10min` (`AccuracySec=30s`, `Persistent=false`), invoking `vm-boot-menu.sh --sync` (`Type=oneshot`, `After=network-online.target`).
- Ensures edits to `/usr/local/bin/vm-boot-menu.json` and cold-boot state converge to PostgreSQL automatically even if the Web App was temporarily unreachable at early boot.

### 2. Background Live Orchestration Daemon (`vm-boot-agent.service`)
- **Enabled and restarted by default** (`systemctl enable vm-boot-agent.service && systemctl restart vm-boot-agent.service`; opt out via `install.sh --disable-agent`).
- Runs `/usr/local/bin/vm-boot-menu.sh --daemon` (`Type=simple`, `Restart=always`, `RestartSec=5`) completely decoupled from `/dev/tty1`, refreshing `webapp_host`, `webapp_port`, and `webapp_sync_token` from `/usr/local/bin/vm-boot-menu.json` on each cycle so config edits take effect without restarting the unit.
- Holds an outbound HTTP Long-Polling request (`GET /api/proxmox/live-command?consume=true&wait=25`), avoiding any inbound port or SSH daemon exposure on Proxmox. Each claimed directive (`apply_profile` or `start_vm`) spawns a clean child invocation under `/run/vm-boot-menu.lock` using execution-scoped `flock -n -o` (`--close`), closing the lock FD before exec'ing child processes so QEMU/KVM never inherit it and idle menus remain non-blocking, then posts the outcome back to `POST /api/proxmox/live-command`.
- **Mutual Live `host_gui` Teardown & Non-Destructive Single-VM Pre-Check**:
  - Switching live from `host_gui` to a GPU/Bluetooth `vm_profile` (or `host_shell`) stops `lightdm.service` (+ `vfio_settle_sec`) and unloads/unbinds `bluetooth.service` + `btusb`; switching live into `host_gui` shuts down active VMs first (`assicura_vm_spente`) to release VFIO GPU and USB devices cleanly.
  - `--start-vm <vmid>` inspects `/etc/pve/qemu-server/<vmid>.conf` against active VMs and host services (PCIe `hostpci`, USB Bluetooth, `HugePages_Free`, and CPU `affinity` thread overlap), blocking with deterministic codes (`E-HW-09`, `E-HW-05/06`, `E-RAM-05`, `E-CPU-06`) instead of killing running workloads.

### 3. Opt-In Early-Boot Console Orchestrator (`vm-boot-menu.service`)
- Installed to `/etc/systemd/system/vm-boot-menu.service`, **left disabled unless `--enable-menu` is passed**.
- **Non-blocking `tty1` attachment**: Configured with `Type=idle`, `ConditionPathExists=/dev/tty0`, `After=systemd-user-sessions.service network.target pve-cluster.service pve-storage.target pve-guests.service`, `Conflicts=getty@tty1.service rescue.service`, `Before=getty@tty1.service rescue.service`, and `ExecStart=/usr/local/bin/vm-boot-menu.sh --boot`, binding `StandardInput/Output/Error=tty` on `TTYPath=/dev/tty1`.
- **Reversible `getty@tty1` State Machine**:
  - When `--enable-menu` runs, `save_getty_state_once` records the pre-existing `getty@tty1.service` boot state (`enabled`, `disabled`, or `masked`) once into `/var/lib/vm-boot-menu/getty-tty1.state` (never overwritten by subsequent runs) and disables `getty@tty1.service` if it was `enabled` — eliminating any need to manually mask `getty@tty1`.
  - In `--boot` mode, after executing a remote or countdown-default profile (and waiting for Enter to keep the execution log visible), `vm-boot-menu.sh` stays in the interactive menu loop on `tty1`. It exits `0` only when a `host_shell` profile completes, at which point `ExecStopPost` inspects `/var/lib/vm-boot-menu/getty-tty1.state` (skipping during system `stopping` / `maintenance`) and starts `getty@tty1.service` with `--no-block` if its original state was `enabled`, restoring a normal local login prompt on `tty1`. Manual invocations without `--boot` skip Push-Sync, State-Pull, and the countdown and expose a non-destructive `q` exit option.
  - Running `install.sh --disable-menu` or `install.sh --uninstall` invokes `restore_getty_state`, returning `getty@tty1.service` to its exact pre-install state and removing the state file.

### 4. Legacy TTY1 Autologin Detection & Sanitization (`--clean-legacy`)
Earlier manual deployments often relied on `getty@tty1.service.d/*.conf` autologin drop-ins combined with `vm-boot-menu.sh` invocations inside `/root/.bash_profile`, `/root/.profile`, or `/root/.bashrc`. Combining those legacy hooks with `vm-boot-menu.service`'s `ExecStopPost` `getty@tty1` handoff would re-trigger `vm-boot-menu.sh` in an infinite loop. `install.sh` prevents this by:
- Scanning `/etc/systemd/system/getty@tty1.service.d/*.conf` and root shell profile files during `install_units`.
- **Hard-blocking `--enable-menu`** (exit `1`) if legacy hooks exist without `--clean-legacy`.
- When `--clean-legacy` is passed, backing up all affected files to `/root/backup-legacy-tty1-<timestamp>`, removing legacy autologin drop-ins, surgically stripping `vm-boot-menu.sh` blocks from shell profiles while preserving unrelated commands, and validating resulting shell syntax with `bash -n` (automatically rolling back from backup if syntax validation fails).

---

## Boot Profile Contract v2.1 and Live Command Schemas

All cross-plane payloads are defined once in [`lib/bootProfileTypes.ts`](lib/bootProfileTypes.ts) (Zod v4) and continuously verified against the real Bash orchestrator output in CI by [`.github/scripts/validate-boot-contract.mjs`](.github/scripts/validate-boot-contract.mjs).

### 1. Catalog Snapshot (`bootProfileSnapshotSchema` / `syncPayloadSchema`)

| Field | Type | Validation Constraint |
| :--- | :--- | :--- |
| `ram_pool_gib` | `int` (positive) | Resolved host RAM pool in GiB |
| `ram_pool_mib` | `int` (positive) | Resolved host RAM pool in MiB |
| `ram_pool_source` | `string` (non-empty) | Pool detection origin (`hugepages` or fallback) |
| `default_profile` | `string` (no whitespace) | Must match an existing `id` in `profiles[]` (`superRefine`) |
| `profiles[]` | `array` (min 1) | Discriminated union on `type`; all `id` values must be unique (`superRefine`) |

Discriminated `profiles[]` union variants:

| `type` | Variant Schema Fields | Dashboard Badge |
| :--- | :--- | :--- |
| `vm_profile` | `vms[]` (min 1): `vmid`, `name`, `cores`, `affinity`, `ram_pct`, `ram_gib`, `ram_mib`, `gpu`, `bluetooth`, `vga` | `Profilo VM` |
| `host_gui` | optional `bluetooth: boolean` | `Host GUI` (+ `Bluetooth Host`) |
| `host_shell` | — | `Host CLI` |
| `shutdown_all` | — | `Arresto VM` |

### 2. Boot Execution Report (`bootReportSchema`)

Posted by the host after executing (or failing to execute) a profile:

| Field | Type | Description |
| :--- | :--- | :--- |
| `profileId` | `string` (no whitespace) | Executed profile identifier |
| `outcome` | `'executed' \| 'failed'` | Final profile execution status |
| `source` | `'remote' \| 'default' \| 'cli' \| 'manual' \| 'live'` (optional) | How the profile was selected (staged State-Pull, timeout default, CLI flag, TTY keypress, or live agent hot-switch) |
| `detail` | `string` (max 500, optional) | Diagnostic summary or error detail |
| `reportedAt` | `string` (ISO-8601 datetime, optional) | Host-side completion timestamp |

### 3. Live Command Broker & Completion Report (`lib/liveCommand.ts` / `liveCommandReportSchema`)

Tracked in `globalThis.__proxmoxLiveCommandStore` (isolated from the early-boot reservation slot in `lib/bootProfile.ts` so a live agent never consumes a reboot/WoL reservation):
- **Command kinds**: `'apply_profile'` (`profileId`, `profileName`) and `'start_vm'` (`vmid`, `vmName`).
- **Lifecycle states**: `'queued'` (2-min pickup TTL) → `'running'` → `'succeeded' | 'failed'` (5-min UI banner retention).
- **Completion callback (`POST /api/proxmox/live-command`)**: `{ commandId, outcome: 'succeeded' | 'failed', detail?: string }`.

---

## Four-Channel Dual-Plane Synchronization Protocol

Four HTTP channels connect Plane B (Proxmox host) and Plane A (Next.js BFF). Every host-initiated channel authenticates with the shared secret (`BOOT_PROFILES_SYNC_TOKEN` on Plane A ↔ `settings.webapp_sync_token` on Plane B) sent as `Authorization: Bearer <token>`.

```mermaid
sequenceDiagram
    autonumber
    actor Admin as Administrator
    participant Web as Web App (Next.js BFF)
    participant DB as PostgreSQL (Catalog and Audit)
    participant RAM as Volatile Staging (10m TTL)
    participant Net as Local Subnet (LAN)
    participant Host as Proxmox VE (systemd)
    participant Script as vm-boot-menu.sh (TTY1)

    Note over Host,Web: Channel 1 - Catalog Push-Sync (vm-boot-sync.timer / --sync / first boot)
    Host->>Web: POST /api/proxmox/boot-profiles/sync (Bearer token, --list-json)
    Web->>Web: Validate Zod v2.1 syncPayloadSchema
    Web->>DB: Upsert boot_profile_snapshots (id = 'default')
    Web-->>Host: 200 { profileCount, defaultProfile, ramPoolGib, syncedAt }

    Note over Admin,Host: Profile Reservation and Trigger
    Admin->>Web: Select target profile in BootProfileModal
    alt Host offline
        Web->>RAM: Stage profile (10-min TTL)
        Web->>DB: Record BOOT_PROFILE_STAGED + WOL_SENT in activity_logs
        Web->>Net: Broadcast UDP Magic Packets (ports 9 and 7)
    else Host online, type == shutdown_all
        Web->>Host: Proxmox REST ACPI shutdown of all running guests (no staging, no reboot)
    else Host online, Live Agent active (default hot-switch)
        Web->>RAM: Enqueue live command and wake open Long-Poll waiter
        Host->>Web: Claim via GET /api/proxmox/live-command?consume=true&wait=25
        Host->>Host: Acquire flock, teardown VMs/lightdm/btusb, qm set + qm start
        Host->>Web: POST /api/proxmox/live-command ({ commandId, outcome })
        Web->>DB: Record LIVE_COMMAND_EXECUTED in activity_logs
    else Host online, Force Reboot selected or Live Agent offline
        Web->>RAM: Stage boot profile (10-min TTL)
        Web->>DB: Record BOOT_PROFILE_STAGED in activity_logs
        Web->>Host: Proxmox REST native node reboot (clean guest shutdown first)
    end

    Note over Script,Web: Channel 2 - Atomic Boot State-Pull
    Host->>Script: Launch vm-boot-menu.service on /dev/tty1
    Script->>Web: GET /api/proxmox/boot-profile?consume=true (Bearer token)
    alt Active staged profile within 10-min TTL
        Web->>RAM: Atomically read and delete staged entry
        Web->>DB: Record BOOT_PROFILE_CONSUMED in activity_logs
        Web-->>Script: 200 { profile, profileName, active: true }
        Script->>Script: Bypass countdown and apply staged profile (source=remote)
    else None staged, expired, or Web App unreachable
        Web-->>Script: 200 { profile: null, active: false } or bounded timeout
        Script->>Script: Show TTY1 countdown menu -> manual key or default_profile
    end

    Note over Script,Web: Channel 3 - Boot Execution Report
    Script->>Web: POST /api/proxmox/boot-report (Bearer token, { profileId, outcome, source })
    Web->>DB: Record BOOT_REPORT in activity_logs
    Web-->>Script: 200 { success: true, received: true }
```

### Protocol Resilience Invariants

1. **Offline Dashboard Continuity**: Because the v2.1 snapshot persists in `boot_profile_snapshots` (PostgreSQL), full profile inspection and staging work even when the Proxmox server has been powered off across container restarts.
2. **Zero-Block Boot Guarantee**: Both the early-boot background Push-Sync and the State-Pull HTTP probe use tight connection/read timeouts; an offline or unreachable Web Control Plane never hangs the Proxmox boot sequence.
3. **Volatile 10-Minute Staging & One-Shot Consumption**: Staged reservations live exclusively in Node.js memory (`globalThis`, `600,000 ms` TTL) and are deleted atomically on `?consume=true`, preventing stale replays on later manual reboots.
4. **Zero SSH & Zero Inbound Host Ports**: No `openssh-client` binary or private SSH key exists in the runner image, and no custom TCP listener is opened on Proxmox. Cold power-on uses **Stage + WoL**; live hardware profile switching and QEMU single-VM pre-checked startup use **Outbound Long-Polling (`vm-boot-agent.service`)** (with **Stage + Host Reboot** retained as an optional hardware-reset fallback); live LXC and guest Shutdown/Stop/Reboot actions use Proxmox REST APIs.

---

## Network Architecture, Security, and Two-Tier Logging

### A. Backend-for-Frontend (BFF) & Private Network Access (PNA)
Modern browsers block cross-origin client requests from public or differently-scoped origins to private RFC1918 LAN endpoints (CORS + W3C Private Network Access). All browser calls exclusively target relative paths (`fetch('/api/proxmox/...')`). Server routes read private environment variables, talk to Proxmox over the LAN, and redact internal host/port coordinates on unauthenticated endpoints (`/api/proxmox/public-status`).

### B. Stateless JWT Authentication & Cookie Semantics
- Signed with `jose` (`HS256`) using `AUTH_SECRET` (`lib/auth.ts`).
- Sliding-window sessions: `90 days` when *Remember Me* is enabled (`1 day` otherwise), refreshed seamlessly on authenticated requests.
- **Secure-by-default cookie policy**: `const isSecure = process.env.COOKIE_SECURE !== 'false'`.
  - When `COOKIE_SECURE` is unset or `"true"`, cookies set `HttpOnly; Secure; SameSite=None` (suitable behind HTTPS reverse proxies).
  - On plain HTTP LAN deployments without TLS (e.g., `http://<LAN-IP>:3008`), `COOKIE_SECURE="false"` must be set explicitly so cookies use `HttpOnly; SameSite=Lax` without `Secure`.

### C. 12-Hour Sliding-Window Login Lockout Shield
- Tracked in memory via `lib/loginLockout.ts` (`globalThis`-backed sliding window).
- **6 failed login attempts within 5 minutes** trigger a **12-hour (`43,200,000 ms`) lockout**, recording durable `LOGIN_FAILED` audit entries and rejecting further attempts before `bcryptjs` verification runs.

### D. Two-Tier Logging Model (Zero-Disk Telemetry + Durable Lifecycle Audit)
To protect flash/SSD storage from continuous polling wear while preserving high-value operational history, logging is split into two distinct tiers:
1. **Tier 1 — Zero-Disk In-Memory Ring Buffer (`lib/memoryLogger.ts`)**: Captures high-frequency Proxmox polling, diagnostics probes, HTTP status codes, and transient trace events in a `globalThis` circular buffer (**1-hour / `3,600,000 ms` TTL**, capped at **1,000 entries**). Zero disk writes.
2. **Tier 2 — Durable Lifecycle Audit Trail (`lib/activityLog.ts` → PostgreSQL `activity_logs`)**: Persists only discrete, human- or boot-triggered state transitions (`WOL_SENT`, `BOOT_PROFILE_STAGED`, `BOOT_PROFILE_CONSUMED`, `BOOT_PROFILE_CLEARED`, `SHUTDOWN_REQUESTED`, `LOGIN_SUCCESS`, `LOGIN_FAILED`, `BOOT_REPORT`, `LIVE_COMMAND_QUEUED`, `LIVE_COMMAND_EXECUTED`, `LIVE_COMMAND_FAILED`, `VM_ACTION_REQUESTED`), automatically falling back to an in-memory mock list when `ENABLE_SIMULATION=true`.

### E. Constant-Time Host Channel Authentication
`verifySyncToken()` (`lib/bootProfile.ts`) hashes both the incoming `Bearer` token and `env.BOOT_PROFILES_SYNC_TOKEN` with SHA-256 into fixed 32-byte buffers before running `crypto.timingSafeEqual()`, preventing both value and token-length timing side channels. When `BOOT_PROFILES_SYNC_TOKEN` is empty, all four host endpoints (`sync`, `consume`, `live-command`, `boot-report`) fail closed with `HTTP 503`.

---

## Proxmox VE Integration and pveproxy HTTP 501 Mitigation

### Explicit `Content-Length` for `pveproxy`
Proxmox's Perl HTTP daemon (`pveproxy`) does not implement `Transfer-Encoding: chunked` and rejects chunked mutation requests from Node's `fetch`/`https` client with `HTTP 501 Not Implemented`. Every `POST`, `PUT`, and `DELETE` call in `lib/proxmox.ts` serializes its payload upfront and sets an explicit byte length header (`'0'` for bodyless requests):

```ts
'Content-Length': String(Buffer.byteLength(payloadString, 'utf8'))
```

### Fast Unauthenticated Liveness Probe
Unauthenticated requests to `/api2/json/*` trigger Proxmox's anti-brute-force delay (~3 seconds). `checkProxmoxPublicStatus()` instead probes the root web path (`GET /`), detecting host liveness in single-digit milliseconds during Wake-on-LAN boot polling.

### Dual Proxmox Credential Modes & Defensive Parsing
- **API Token Mode**: Auto-detected when `PROXMOX_USER` contains `!`, sending `Authorization: PVEAPIToken=<user@realm!tokenid>=<secret>`.
- **Ticket Session Mode**: Authenticates via `POST /api2/json/access/ticket` (normalizing `@pam` when no realm is specified) and caches `PVEAuthCookie` + `CSRFPreventionToken`.
- **Strict Type Narrowing**: Raw Proxmox responses enter as `unknown` and pass through explicit narrowing guards (`isRecord`, `readString`, `readNumber`) and `formatLoadAvg()` (`lib/formatters.ts`), handling scalar strings, string tuples, and numeric arrays uniformly.

---

## Live Homelab Default and Simulation Parity

- **Live Mode (`ENABLE_SIMULATION=false`, default)**: Communicates directly with Proxmox VE (`https://<PROXMOX_HOST>:8006`), PostgreSQL (`DATABASE_URL` + `PROJECT_DB_NAME`), and LAN UDP broadcast (`PROXMOX_WOL_BROADCAST`).
- **Offline / CI Simulation Mode (`ENABLE_SIMULATION=true`)**: Enables full dashboard operation and `npm run build` in isolated environments where RFC1918 LAN addresses and PostgreSQL are unreachable. All mutable simulation stores (`simulatedServerState`, `simulatedVms`, mock v2.1 boot-profile catalog, staged profile slot, lockout map, and logs) attach to `globalThis` so state remains coherent across separate Next.js App Router route bundles.

---

## Docker 2-Stage Standalone Runner

The production image ([`Dockerfile`](Dockerfile)) is a non-root 2-stage Alpine build engineered for minimal attack surface and an image footprint below `220 MB`:

```mermaid
flowchart TD
    subgraph Stage1["Stage 1 - builder (node:lts-alpine)"]
        B1["package.json + package-lock.json"] --> B2["npm ci (deterministic install)"]
        B2 --> B3["Copy application source"]
        B3 --> B4["ENABLE_SIMULATION=true npm run build"]
        B4 --> B5["Traced .next/standalone and .next/static"]
    end

    subgraph Stage2["Stage 2 - runner (node:lts-alpine)"]
        R1["Create unprivileged nextjs:nodejs (UID/GID 1001)"]
        R2["Copy .next/standalone, .next/static, public"]
        R3["Surgically inject drizzle-orm and bcryptjs for startup CLI"]
        R4["Copy scripts, drizzle migrations, src, entrypoint.sh"]
        R5["USER nextjs (non-root)"]
        R6["Exec entrypoint.sh -> server.js on port 3000"]
    end

    Stage1 -.->|Minimal traced HTTP server bundle| Stage2
    Stage1 -.->|Startup migration and seed dependencies| Stage2
```

### Startup Sequence ([`entrypoint.sh`](entrypoint.sh))
Next.js standalone file tracing (`output: 'standalone'`) bundles only modules imported by Next.js routes. Because startup provisioning runs via Node CLI scripts before `server.js` starts, the runner stage injects only `drizzle-orm` and `bcryptjs` (never an unbundled `node_modules` tree) and executes sequentially as UID `1001`:
1. `node scripts/init-db.js` — connects to maintenance DB and creates `PROJECT_DB_NAME` if absent.
2. `node scripts/migrate.js` — applies pending SQL migrations from `drizzle/` via Drizzle's native migrator.
3. `node scripts/seed-admin.js` — idempotently provisions the initial administrator account.
4. `exec node server.js` — hands PID 1 over to the Next.js standalone HTTP server on port `3000`.

---

## CI Verification Gate and GitOps Publishing Pipeline

### 1. Pull Request Verification Gate ([`.github/workflows/ci.yml`](.github/workflows/ci.yml))
Every pull request targeting `main` executes a secretless verification suite on Node.js 24:
1. `npm ci` → `npx tsc --noEmit` → `npm run lint` → `npm test` (Vitest unit, BFF route integration, and isolated Bash harnesses for `vm-boot-menu.sh` and `install.sh`).
2. `ENABLE_SIMULATION=true npm run build` + `test -f .next/standalone/server.js`.
3. `bash -n proxmox/*.sh` + `shellcheck --severity=error proxmox/*.sh`.
4. Orchestrator and installer smoke checks (`vm-boot-menu.sh --test`, `--dry-run 1`, `--list-json | jq -e .`, and `install.sh --dry-run`).
5. **Cross-plane contract gate** (`validate-boot-contract.mjs`): pipes live JSON output from `vm-boot-menu.sh --list-json` directly through the Web App's Zod `syncPayloadSchema` to guarantee Plane B and Plane A can never drift out of sync.

### 2. Release & Store Publishing Pipeline ([`.github/workflows/docker-publish.yml`](.github/workflows/docker-publish.yml))
Every push to `main` (via squash-merged PRs) triggers three automated delivery tasks:
1. **Multi-Arch GHCR Container Build**: Builds and pushes `linux/amd64` and `linux/arm64` images to `ghcr.io/muzzino-orig/proxmox-vm-boot-manager` with GitHub Actions Buildx cache (`provenance: false` and `sbom: false` so GHCR publishes clean platform manifests without `unknown/unknown` attestation entries).
2. **Root-Only Unraid Community Apps Sync**: Clones `unraid-templates` via `UNRAID_TEMPLATES_PAT` and deploys `proxmox.xml` strictly to the repository root (`/`), never inside subdirectories.
3. **Rolling Host-Plane Release Tarball**: Packages the eight tracked host-plane assets from `proxmox/` (excluding any gitignored production `vm-boot-menu.json`) into `proxmox-host-plane.tar.gz` and publishes/updates the rolling `host-plane` GitHub Release (`releases/latest`) for zero-clone `curl | tar` provisioning on Proxmox VE.

> [!WARNING]
> Because every push to `main` triggers live GHCR, Unraid CA, and `host-plane` release publication, direct pushes to `main` are forbidden. All changes flow through short-lived branches and CI-verified pull requests per [`AGENTS.md`](AGENTS.md).
