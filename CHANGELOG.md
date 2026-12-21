# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.96.1] - 2026-12-21

### Fixed
- Eliminated `/run/vm-boot-menu.lock` FD 9 inheritance leak to QEMU/KVM (`kvm`, `swtpm`) by switching mutating execution locks in `proxmox/vm-boot-menu.sh` to execution-scoped `flock -n -o` (`--close`), preventing false `E-ENV-06` lockouts after VM startup for both manual menu invocations and `vm-boot-agent.service`.
- Stopped holding `/run/vm-boot-menu.lock` while the interactive menu sits idle waiting for input, and handled `E-ENV-06` lock contention inside the menu without terminating it.
- Updated `proxmox/install.sh` to run `systemctl enable` followed by `systemctl restart` on `vm-boot-agent.service` and `vm-boot-sync.timer` so version upgrades immediately reload updated host scripts and systemd unit definitions without manual restarts.

### Changed
- Separated systemd boot execution (`vm-boot-menu.service` now runs `vm-boot-menu.sh --boot`) from manual invocations (`vm-boot-menu.sh` without flags skips Push-Sync, State-Pull, and the boot countdown, and offers a non-destructive `q` exit without stopping VMs).
- Kept the `--boot` menu persistent on `tty1` after remote or countdown-default profile execution (waiting at `Premi INVIO per tornare al menu...`), exiting to `getty@tty1` (`login:`) only when a `host_shell` profile completes.
- Updated `README.md`, `ARCHITECTURE.md`, and `tests/bash/` regression coverage (FD non-inheritance, idle non-blocking menu, fail-fast contention survival, `--boot` vs manual mode).
- Migrated workspace agent code-intelligence configuration from Trace/CodeGraph to Graphify MCP with a PreToolUse read-guard hook (`.agents/`, `GEMINI.md`, `.dockerignore`, `.gitignore`).
- Migrated `vitest.config.ts` to `vitest.config.mts` using `import.meta.dirname` (and added `**/*.mts` to `tsconfig.json` `include`) for native Vite ESM `configLoader` compatibility without adding `"type": "module"` to `package.json`.

## [0.96.0] - 2026-12-12

### Added
- **Live host orchestration daemon without mandatory host reboot** (`proxmox/vm-boot-agent.service` + `vm-boot-menu.sh --daemon`): lightweight background `systemd` agent maintaining an outbound HTTP Long-Polling loop (`GET /api/proxmox/live-command?consume=true&wait=25`) authenticated with `BOOT_PROFILES_SYNC_TOKEN`. Applies complete hardware-arbitrated profile switches (`vm_profile`, `host_gui`, `host_shell`, `shutdown_all`) in ~10–30 s under `/run/vm-boot-menu.lock` without opening inbound ports on Proxmox or bundling SSH inside the container. Enabled by default in `proxmox/install.sh` (opt out via `--disable-agent`) and packaged in the rolling `proxmox-host-plane.tar.gz` release.
- **Mutual live `host_gui` teardown & non-destructive single-VM startup (`vm-boot-menu.sh --start-vm <vmid>`)**: live transitions out of `host_gui` automatically stop `lightdm.service` and release `bluetooth.service`/`btusb`, while transitions into `host_gui` shut down running VMs first. Single QEMU VM starts run non-destructive pre-checks against active VFIO `hostpci`, USB Bluetooth, `HugePages_Free`, and CPU `affinity` thread overlap before calling `qm start`.
- **Live command broker, heartbeat tracking & single-VM BFF endpoints** (`lib/liveCommand.ts`, `app/api/proxmox/live-command/route.ts`, `app/api/proxmox/vms/[vmid]/action/route.ts`): `globalThis`-backed command queue isolated from early-boot reservations, ~50 ms Long-Poll wakeup, 45 s agent liveness detection, full `ENABLE_SIMULATION=true` parity, durable `activity_logs` audit events, and direct Proxmox REST lifecycle controls (`shutdown`, `stop`, `reboot`, and LXC `start`) with explicit `Content-Length`.
- **Dashboard hot-switch UX & per-VM controls** (`components/BootProfileModal.tsx`, `components/ServerStatusBar.tsx`, `components/VMList.tsx`, `app/page.tsx`): `Live Agent Online` badge, primary *Applica Ora (Senza Riavvio)* action with optional *Forza Riavvio Completo del Nodo* fallback toggle, real-time execution banner with automatic VM list refresh, and per-card *Avvia / Arresta / Riavvia / Stop* (2-step confirmed) buttons.
- **Test coverage** (`tests/unit/liveCommand.test.ts`, `tests/integration/liveOrchestrationRoutes.test.ts`, extended `tests/bash/harness.sh` and `tests/bash/installHarness.sh`): 19 new Vitest and Bash harness cases (141 total across 19 files).

### Changed
- **Comprehensive reorganization of `README.md` and `ARCHITECTURE.md`**: restructured into a task-ordered operational manual and coordinated protocol blueprint with clickable tables of contents, prominent `--enable-menu` boot-activation guidance and mode comparison tables, audited `COOKIE_SECURE` / `STRICT_ENV_VALIDATION` defaults, four-channel dual-plane protocol diagrams, two-tier logging documentation, and complete CLI/repository references.

## [0.95.0] - 2026-12-12

### Changed
- **Project identity renamed to `proxmox-vm-boot-manager`**: the GitHub repository, npm package name, GHCR Docker image (`ghcr.io/<org>/proxmox-vm-boot-manager`), Unraid template name and product display name ("Proxmox VM Boot Manager") are unified under the new identity; the PWA `short_name` is now `ProxmoxVBM`.
- **Database identifier renamed to `proxmox_vm_boot_manager`**: the `PROJECT_DB_NAME` default, the `init-db` / `migrate` / `seed-admin` script fallbacks and the `src/env.ts` schema default now use the new name. Existing deployments must rename the live PostgreSQL database (`ALTER DATABASE proxmox_manager RENAME TO proxmox_vm_boot_manager;`) and update `PROJECT_DB_NAME` in the runtime environment.
- **Container name** updated to `proxmox_vm_boot_manager_web` in `docker-compose.yml` and the README deployment snippet.
- **Host-plane installer hardened (`proxmox/install.sh`)**: added `--disable-menu` and `--clean-legacy` flags, `getty@tty1` boot-state save/restore so the login prompt returns to its exact prior state on disable/uninstall, legacy tty1 autologin and shell-hook cleanup with backup plus post-edit `bash -n` validation, robust snippet-storage resolution via `pvesm`/`storage.cfg`, and a snippets content-type check.
- **Boot menu service unit (`proxmox/vm-boot-menu.service`)**: switched to `Type=idle`, added `ConditionPathExists=/dev/tty0`, explicit `Conflicts=`/`Before=` ordering against `getty@tty1.service` and `rescue.service`, and an `ExecStopPost` hook that restores `getty@tty1` when the boot menu exits.
- **Host-plane test harness realigned and extended (`tests/bash/`)**: `install.sh` exposes the legacy tty1 cleanup paths as overridable variables (defaults unchanged, production behaviour identical) so the cleanup is unit-testable without root; the bash harness mirrors the hardened installer (new state variables, renamed functions, an `install` stub handling `-o`/`-g`/`-d`) and coverage grew from 20 to 29 cases, adding `getty@tty1` save/restore, `--disable-menu`, `--clean-legacy` end-to-end removal, legacy profile-hook cleanup and pre-flight asset validation.

## [0.94.0] - 2026-12-12

### Added
- **Idempotent host installer** (`proxmox/install.sh`): deploys the boot orchestrator, the sanitized config template (only when absent, so a real config is never overwritten on re-runs), the three reference systemd units and the SMT QEMU hookscript into their canonical host paths, then runs an initial catalog Push-Sync. Safe to re-run; `--uninstall` reverses it and preserves the JSON config unless `--purge-config` is given. Flags: `--dry-run`, `--config`, `--snippets-dir`, `--no-smt`, `--no-sync`, `--enable-menu`.
- **Rolling host-plane release tarball** (`docker-publish.yml` → `publish-host-plane` job): each push to `main` packages the tracked host-plane scripts (`install.sh`, `vm-boot-menu.sh`, `pin-smt-1to1.sh`, the sanitized config template and the three systemd units) into `proxmox-host-plane.tar.gz` and attaches it to a rolling `host-plane` GitHub Release. The physical Proxmox host can now be provisioned with a single `curl | tar | install.sh` command, without cloning the repository; the gitignored production JSON is never included.
- **Boot menu trigger unit** (`proxmox/vm-boot-menu.service`): reference systemd unit that runs the interactive boot menu on the physical console (`/dev/tty1`) at early boot. Installed but not enabled by default because it conflicts with `getty@tty1`; opt in via `install.sh --enable-menu`.
- **Installer test coverage** (`tests/bash/installScript.test.ts` + `tests/bash/installHarness.sh`): 20 bash-unit cases covering dry-run safety, config non-overwrite and idempotency, unit-enable logic, hookscript snippet-dir resolution (explicit and via `storage.cfg`), the `--no-smt` skip and uninstall config preservation, plus argument-parsing exit codes.

### Changed
- **Hookscript deployment is config-driven**: `settings.hookscript` (e.g. `local-btrfs:snippets/pin-smt-1to1.sh`) drives where the SMT hookscript lives; the sanitized `vm-boot-menu.json.example` documents it and `install.sh` resolves the snippet storage from it so `pin-smt-1to1.sh` lands where QEMU expects.
- **`pin-smt-1to1.sh` remediation guidance**: the `-smp` mismatch error now tells the operator to re-apply the profile from the boot menu instead of referencing the removed `sync-vm-smt.sh`.

### Removed
- **`proxmox/sync-vm-smt.sh`**: its SMT 1:1 `-smp` logic is already identical inside `vm-boot-menu.sh`, and hookscript attachment is driven by `settings.hookscript`, so the standalone helper is no longer needed.

### Fixed
- **Unused loop variable in `vm-boot-menu.sh`**: the btusb re-bind retry loop kept a `tries` counter that was never read (ShellCheck SC2034); replaced with an arithmetic C-style loop, eliminating the only unused variable in the host-plane scripts.

## [0.93.0] - 2026-12-12

### Added
- **Boot execution report channel** (`POST /api/proxmox/boot-report`): the boot script notifies the Web App after each profile run (outcome, source, timestamp) reusing the same sync-token authentication as Push-Sync. Reports are persisted as durable `BOOT_REPORT` activity events; the script side is best-effort and fire-and-forget (short timeouts, sanitized JSON payload, silent skip when the Web App or token is not configured).
- **Durable activity events** in the `activity_logs` table for the high-value lifecycle moments (Wake-on-LAN sent, boot profile staged/consumed/cleared, host shutdown requested, login success/failure, boot reports), giving the dashboard an auditable history across container restarts. Live RAM tracing is unchanged (agreed Directive 10 exception) and the simulation mock repository now records inserts as well.
- **Reference systemd units** (`proxmox/vm-boot-sync.service` + `proxmox/vm-boot-sync.timer`): periodic catalog Push-Sync 2 minutes after boot and every 10 minutes thereafter, with deployment instructions in the README.
- **Enriched `/api/health`**: additive fields reporting database reachability, boot-profile catalog freshness (`lastSyncAgeSeconds`, `catalogStale` beyond 24 h) and the currently staged profile, so the dual-plane contract can be monitored from a single endpoint.
- **Vitest test suite** (`tests/`): unit and integration coverage for the boot-report contract, durable activity events (boot-profile lifecycle, auth outcomes, power actions), health enrichment and the boot-script bash units (report dispatch, payload sanitization, State-Pull retry budget). Wired into the CI workflow via `npm test`, running secretless in simulation parity.

### Changed
- **State-Pull retry resilience**: the boot script now retries the remote profile pull up to 4 times with exponential backoff (2s, 4s, 8s, capped), keeping the whole State-Pull window under ~30s before falling back to the interactive menu.

## [0.92.0] - 2026-12-12

### Added
- **CI verification workflow** (`.github/workflows/ci.yml`): on every pull request targeting `main` it runs the full verification stack — TypeScript typecheck, ESLint, simulation-parity production build, standalone output integrity, shell syntax and ShellCheck, the boot-script self-test and dry-run smoke — plus the new dual-plane contract gate. Runs secretless with `ENABLE_SIMULATION=true`.
- **Dual-plane contract validator** (`.github/scripts/validate-boot-contract.mjs`): feeds the host snapshot produced by `vm-boot-menu.sh --list-json` through the Web App's strict `syncPayloadSchema`, so CI fails loudly when the two planes drift apart before the sync endpoint ever rejects a real host push.
- **Boot-script execution lock**: `vm-boot-menu.sh` now takes a non-blocking `flock` on `/run/vm-boot-menu.lock` for real profile runs, preventing concurrent boots. Read-only and simulation modes (`--test`, `--list-json`, `--sync`, `--dry-run`) never lock.

### Changed
- **Unified `schema_version` as the string `"2.1"`** across `vm-boot-menu.json.example`, the host script (export and config validation) and the sync route. The sync endpoint now parses with a strict `syncPayloadSchema` and rejects any snapshot that does not declare `"2.1"`, so the host script and the Web App must be deployed together.
- **Graceful fallback to the interactive menu** when a staged or remote profile fails to execute, instead of aborting the boot sequence.

### Fixed
- **Documentation and banner drift**: corrected stale Next.js 15 references to 16 in `README.md` and `ARCHITECTURE.md`, and removed the hardcoded `v0.90.1` from the container entrypoint banner.

## [0.91.1] - 2026-12-12

### Changed
- **Disabled Next.js managed agent instruction files**: set `agentRules: false` and `experimental: { agentUpgrade: false }` in `next.config.ts` so `next dev` no longer writes or modifies `AGENTS.md`. Added `.next-dev/dev/types/**/*.ts` to `tsconfig.json` include to prevent the dev server from mutating the TypeScript config.

## [0.91.0] - 2026-12-11

### Changed
- **Next.js 15 → 16.5.1** with Turbopack as the default bundler. Added an empty `turbopack: {}` config so production builds run on Turbopack while the existing webpack config stays available for explicit `--webpack` usage. Adopted the Next.js 16 TypeScript defaults (`jsx: react-jsx` and the `.next/dev/types` include).
- **eslint-config-next 16.0.8 → 16.5.1**, aligned with Next.js 16. TypeScript remains 5.9.3 and ESLint remains 9.x: `@typescript-eslint` (pinned by `eslint-config-next`) requires `typescript < 6.1.0`, and `eslint-config-next` requires `eslint >= 9 < 10`, so TypeScript 7 and ESLint 10 are not compatible with this stack yet.
- **motion 12 → 15.0.2**, **lucide-react 0 → 1.89.0**, and **@types/node 20 → 24.19.5** to match the Node 24 runtime.

### Fixed
- **GHCR multi-arch manifest cleanup**: disabled build attestations (`provenance: false` and `sbom: false`) in the Docker publish workflow so the registry publishes only the real `linux/amd64` and `linux/arm64` platform images, removing the `unknown/unknown` attestation manifests added by buildx v6+.
- **cross-spawn command-injection advisory** resolved to 7.1.2 through `npm audit fix`.

## [0.90.2] - 2026-12-11

### Changed
- **GitHub Actions refreshed to latest major versions** in the publish workflow: `actions/checkout` v4 → v7, `docker/setup-qemu-action` v3 → v4, `docker/setup-buildx-action` v3 → v4, `docker/login-action` v3 → v4, `docker/metadata-action` v5 → v6 and `docker/build-push-action` v6 → v7. This removes the Node.js 20 runner deprecation warning.
- **Low-risk dependency updates**: `react` and `react-dom` to 19.3.1, `@types/react` to 19.3.3, `postcss` to 8.5.34, `autoprefixer` to 10.7.1, `jose` to 6.3.1, `tailwind-merge` to 3.7.3, and `tailwindcss` / `@tailwindcss/postcss` to 4.3.5. Major-version upgrades (Next.js 16, TypeScript 7, ESLint 10, motion, lucide-react, `@types/node`) are intentionally deferred to a dedicated follow-up change.

## [0.90.1] - 2026-12-10

### Added
- **v2.1 dual-plane boot-profile contract**: the Proxmox host is now the single source of truth for boot profiles, guest inventory, SMT pairs and hardware slots. The Web App renders the catalog dynamically instead of a hardcoded `1..5` profile table.
- **Authenticated Push-Sync endpoint** `POST /api/proxmox/boot-profiles/sync`: the host publishes the snapshot produced by `vm-boot-menu.sh --list-json`, persisted in PostgreSQL through Drizzle so the dashboard stays fully functional while the hypervisor is powered off.
- **`boot_profile_snapshots` table** with a generated migration, plus `GET /api/proxmox/boot-profiles` returning the persisted catalog together with the volatile staged profile.
- **Zod v4 contract module** (`lib/bootProfileTypes.ts`) validating the snapshot envelope, the discriminated union of the four profile types, duplicate profile ids and `default_profile` consistency.
- **`BOOT_PROFILES_SYNC_TOKEN`** environment variable authenticating both directions of the host channel, verified with a constant-time SHA-256 comparison.
- **`vm-boot-menu.sh --sync`** (strict) plus a non-blocking background best-effort push at first boot, and a `name` field for every guest in the exported snapshot.
- **Boot-profile cancellation** through `DELETE /api/proxmox/boot-profile`, surfaced as an "Annulla prenotazione" action in the status bar and inside the profile modal.
- **Cold-start Wake-on-LAN** action that powers the host on without staging a profile, letting the boot script publish the catalog automatically.
- **Sanitized configuration template** `proxmox/vm-boot-menu.json.example` covering all four profile types, with placeholders only.
- `VM_BOOT_ONLINE_CPUS_OVERRIDE` environment variable in the boot script so configuration validation can run on development and CI machines with fewer online CPUs than production.
- `CHANGELOG.md` and the `AGENTS.md` governance document.

### Changed
- **Live profile switching now uses Stage + Host Reboot**: the Web App stages the selection and triggers a native Proxmox node reboot, letting the boot menu apply it at early boot. The hardcoded guest hardware orchestration (`configureQemuVM`, `applyBootProfileVMs`, `VM_HARDWARE_CONFIG`) was removed from `lib/proxmox.ts` and replaced by `rebootProxmoxNode()`.
- **`shutdown_all` profiles bypass staging and reboot entirely**, shutting down every guest through the pveproxy REST API.
- **Boot-profile selection is always available** while the node is online (the previous "all guests stopped" gate was removed), preserving the five-slot cognitive hierarchy of the action bar.
- **Explicit amber reboot warning** with a required confirmation checkbox whenever guests are currently running.
- **English-only source standard**: all inline comments, documentation and commit messages are in English; Italian is restricted to browser UI strings and host TTY prompts. Legacy internal version tags were removed from source, Dockerfile, entrypoint, workflows and documentation.
- **Sanitized defaults everywhere**: environment schema, admin seeding and simulation state use neutral placeholders instead of private LAN addresses, personal credentials or personal host paths.
- **Documentation rewritten** (`README.md`, `ARCHITECTURE.md`) to be hardware-agnostic and to describe Push-Sync, State-Pull, Stage + WoL, Stage + Host Reboot, `shutdown_all`, cancellation and the `/usr/local/bin/` host setup.
- **`proxmox.xml`** gained a masked `BOOT_PROFILES_SYNC_TOKEN` configuration entry and stays strictly at the repository root.

### Fixed
- **Explicit `Content-Length`** is now always sent for `POST`, `PUT` and `DELETE` (including an empty body), preventing `pveproxy` HTTP 501 rejections.
- **Unauthenticated `public-status` responses** no longer expose the internal host address or API port.
- **Diagnostics endpoint is now authenticated** and no longer recommends personal host paths.
- **Boot script `--sync` dispatch** was moved after the sync function definition, fixing a `command not found` failure.
- **Nested parameter expansion bug** in the guest name map of `--list-json` that broke shell parsing.
- **Declared SMT threads that are not online** are reported as a warning instead of a blocking error, so validation succeeds on smaller hosts.

### Security
- **Zero secrets in Git**: private LAN IPs, MAC addresses, GPU ROM filenames, USB ids, personal host paths and preview credentials were removed from tracked files; the real configuration is gitignored and only the sanitized example is committed.
- **Host channel hardening**: both Push-Sync and State-Pull consume require the shared sync token; missing configuration returns `503` and a wrong token returns `401` with an in-memory audit log entry.
- **Type-safety pass**: loose `any` usages in the Proxmox client and the diagnostics route were replaced with `unknown` plus explicit narrowing helpers.
- **No SSH in the container**: power-on orchestration stays WoL-based and live profile switching stays reboot-based, so no SSH client or private key is bundled into the image.