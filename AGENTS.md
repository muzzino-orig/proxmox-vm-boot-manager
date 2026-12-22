# AGENTS.md — Proxmox VM Boot Manager (`proxmox-vm-boot-manager`)

## 1. Repository Purpose

`proxmox-vm-boot-manager` is a full-stack Next.js 16 PWA and Node.js Backend-for-Frontend (BFF) orchestrator for a distributed dual-plane homelab infrastructure:

- **Web Control Plane (Always-On):** Containerized Next.js 16 App Router PWA + PostgreSQL/Drizzle ORM persistence, stateless JWT auth, Wake-on-LAN dispatcher, in-memory diagnostics, and volatile boot-profile staging.
- **Host Hypervisor Plane (On-Demand):** Bare-metal Proxmox VE host managed at early boot by a JSON-driven shell orchestrator deployed under `/usr/local/bin/vm-boot-menu.sh` and `/usr/local/bin/vm-boot-menu.json` (reference script and sanitized example template maintained in `proxmox/`).

Treat all modifications as production changes: preserve zero-trust security, dual-plane contracts, BFF isolation, and standalone Docker startup reliability.

## 2. Project Rules & Portable Skills Reference

- **MCP & Code Intelligence:** Governed by `~/.gemini/GEMINI.md`. Workspace MCP server names, per-environment mapping, routing rules, and DB inspection policies live in exactly one source of truth each: `.agents/rules/code-intelligence.md` (Graphify) and `.agents/rules/db-intelligence.md` (PostgreSQL). Machine-local and global wiring (gitignored / outside the repository): OpenCode `opencode.json`, Antigravity `.agents/plugins/proxmox-code-intel/`, and global `context7` — see README "Agent Tooling (Machine-Local)".
- **Portable Project Skill:**
  - `.agents/skills/verify-stack/SKILL.md`: Mandatory validation sequence (TypeScript typecheck, ESLint, production build with simulation fallback, standalone/Dockerfile integrity, and `proxmox/` reference script/schema validation).

## 3. Git Workflow & Autonomous Branching Strategy (Gates)

- **GitHub CLI (`gh`) Only:** No GitHub MCP server is used. Execute all GitHub operations—PR creation/merge, CI checks (`gh pr checks`, `gh run view`), issues, releases, and cross-repo `unraid-templates` inspection—via the authenticated `gh` CLI, strictly honoring the confirmation gates below.
- **Direct Push Ban:** Direct pushes to `main` are strictly forbidden under all circumstances. Every push to `main` triggers `.github/workflows/docker-publish.yml`, publishing the GHCR `:latest` image and pushing `proxmox.xml` to `unraid-templates`.
- **GitHub Flow Model:** Execute every feature, bugfix, or refactor on a short-lived branch derived from an updated `main` (`feat/<name>`, `fix/<name>`, `refactor/<name>`).
- **Mandatory User Gates:** Work autonomously during implementation, but MUST halt and obtain explicit user confirmation at three mandatory gates.

### Gate 1: Scoping & Branch Creation

Before modifying or creating any file, inspect the codebase and present a structured evaluation:

- **Architectural Scope & Potential Impacts:** Target components (e.g., Next.js API routes, Drizzle schema/migrations, boot-profile contract, `lib/proxmox.ts`, UI modals, Docker/CI files, `proxmox/` reference templates).
- **Discovery Evidence:** Target symbols, pre-edit blast radius, call graphs, cross-layer UI -> API -> DB flows, and impacted modules. If any permitted raw fallback search/read was required, explicitly note why indexed tools were insufficient or which non-code files were targeted.
- **Required Branch Name:** Proposed branch name (`feat/<name>`, `fix/<name>`, `refactor/<name>`).
- **Confirmation Request:** `"Do you confirm creating branch <type>/<name> and starting work?"`

Action upon confirmation:
```bash
git checkout main && git pull origin main && git checkout -b <type>/<name>
```

### Gate 2: Pre-Commit, Versioning & PR Checkpoint

Upon completing changes and local verification:

1. Run the full verification sequence defined in `.agents/skills/verify-stack/SKILL.md`.
2. Verify `git status --ignored` to ensure no `.env` files, secrets, private LAN IPs, build artifacts, or local index caches are staged.
3. Update release metadata before committing:
   - Bump `version` in `package.json` and synchronize `package-lock.json` (e.g., `npm version <patch|minor|major> --no-git-tag-version`).
   - Update `CHANGELOG.md` in English (Keep a Changelog format) with concise bullets under the matching version section.
   - **Governance-only chore exemption:** commits whose changes are confined to `AGENTS.md`, `.agents/**`, agent-tooling documentation (e.g., the README "Agent Tooling (Machine-Local)" section), and ignore files (`.gitignore`, `.dockerignore`, `.graphifyignore`) are exempt from the version bump and CHANGELOG entry. Any change touching application code, host-plane scripts, or product/user-facing documentation outside that agent-tooling scope requires the full release-metadata update above.
4. Present a structured summary containing:
   - List of modified files with rationale.
   - PASS/FAIL output from `verify-stack` (`tsc`, `lint`, `build`, standalone/Dockerfile checks, `proxmox/` checks if touched).
   - Updated version and `CHANGELOG.md` / documentation files touched (`README.md`, `ARCHITECTURE.md`, `proxmox/*`).
   - Proposed conventional commit message (`<type>(<scope>): <description>`).
- **Commit Message Version Ban:** Never include version numbers (e.g., `1.2.3`, `v1.2.3`) in Git commit messages. Keep version metadata synchronized exclusively inside `package.json`, `package-lock.json`, and `CHANGELOG.md`.
- **Confirmation Request:** `"Do you confirm committing with the proposed message and opening the Pull Request targeting main?"`

Action upon confirmation:
```bash
git add <files>
git commit -m "<type>(<scope>): <description>"
git push -u origin <type>/<name>
gh pr create --title "<type>(<scope>): <description>" --body "<summary-and-checklist>"
```

### Gate 3: Merge Approval

After CI pipeline checks succeed on GitHub, never merge autonomously.

- **Confirmation Request:** `"CI checks for PR #<pr-number> passed. Do you confirm Squash and Merge into main and deleting the branch?"`

Action upon confirmation:
```bash
gh pr merge <pr-number> --squash --delete-branch
git checkout main && git pull origin main
```

## 4. Non-Negotiable Architecture Directives

### Directive 1: Repository Language Override (Italian UI Exception)
- Explicit exception to the global English-only rule: **Italian is strictly restricted to user-facing UI labels rendered in the browser**.
- All source code, TypeScript interfaces, symbol names, inline comments, markdown documentation, `CHANGELOG.md`, and git commit messages remain strictly in English.

### Directive 2: Zero Secrets & Environment Neutrality
- Never commit `.env` files, real passwords, tokens, PATs, private keys, concrete private LAN IP addresses, or personal host paths/ports to source control.
- Real credentials and network endpoints are injected strictly at runtime via environment variables or external secret env files.
- Use sanitized placeholders in all documentation, examples, and templates (`.env.example`, `proxmox.xml`, `proxmox/vm-boot-menu.json.example`, `proxmox/vm-boot-menu.sh`).

### Directive 3: Backend-for-Frontend (BFF) & Relative Paths
- To comply with browser Private Network Access (PNA) and CORS policies, client-side React code MUST NEVER communicate directly with local network IPs or Proxmox ports.
- All browser fetch calls MUST use relative paths (`fetch('/api/proxmox/...')`).
- Sensitive server variables (`PROXMOX_HOST`, `PROXMOX_USER`, `PROXMOX_PASSWORD`, `DATABASE_URL`, `AUTH_SECRET`, sync tokens) stay strictly server-side; never prefix sensitive variables with `NEXT_PUBLIC_`.

### Directive 4: Single Package Manager (`npm` Only)
- `npm` is the sole authoritative package manager (`package-lock.json` with `npm ci`).
- `bun`, `yarn`, and `pnpm` (and their lockfiles) are strictly forbidden.

### Directive 5: Lean 2-Stage Standalone Dockerfile
- Maintain the enterprise-hardened, non-root **2-stage multi-stage Dockerfile** (`builder` + `runner`, `node:lts-alpine`, UID/GID `1001` `nextjs:nodejs`, target footprint `< 220 MB`):
  - `builder`: runs `npm ci` and builds Next.js with `output: 'standalone'`.
  - `runner`: copies `.next/standalone`, `.next/static`, `public`, `scripts`, `src`, and `drizzle`, and surgically injects only the CLI runtime packages required by startup scripts (`drizzle-orm` and `bcryptjs` executed via `entrypoint.sh` outside the Next.js HTTP bundle).
- Never collapse into a single-stage build, copy an unbundled `node_modules` tree, or run as `root`.

### Directive 6: Live Homelab Default & Offline/CI Simulation Parity
- **Live Mode by Default:** In production and homelab development, the app communicates directly with live Proxmox VE APIs, PostgreSQL, and LAN WoL broadcast.
- **Offline / CI Simulation Mode (`ENABLE_SIMULATION=true`):** Must allow `npm run build`, local previews, and isolated CI environments to run without RFC1918 LAN reachability or a live database.
- Attach all simulated state (`simulatedServerState`, `simulatedVms`, simulated boot-profile catalog) to `globalThis` so state persists across distinct Next.js App Router route bundles.
- Every API endpoint or mutating action must implement both live execution and graceful simulation parity.

### Directive 7: Proxmox `pveproxy` HTTP 501 Prevention
- Proxmox's Perl daemon (`pveproxy`) rejects chunked transfer encoding with `HTTP 501 Not Implemented`.
- Every `POST`, `PUT`, and `DELETE` request in `lib/proxmox.ts` MUST pre-calculate and set an explicit `Content-Length` header:
```ts
'Content-Length': String(Buffer.byteLength(payloadString, 'utf8'))
```

### Directive 8: Fail-Fast Zod Validation with Build-Time Resilience
- Validate environment variables via Zod in `src/env.ts`.
- Keep graceful build-time/dev fallbacks so `npm run build` succeeds in CI without production secrets.
- Enforce fail-fast boot validation when `STRICT_ENV_VALIDATION=true` in production.

### Directive 9: Dual-Plane Boot Profile Contract (v2.1 JSON-Driven, Push-Sync + State-Pull)
- **Hardware-Agnostic & Data-Driven:** Never hardcode concrete CPU models, fixed VM IDs, fixed RAM sizes, or a static `1..5` profile table inside application code or governance rules.
- **Single Source of Truth & Push-Sync:** `/usr/local/bin/vm-boot-menu.json` on the Proxmox host is the sole authoritative definition of profiles, VM catalog, SMT pairs, and hardware slots. The Proxmox host pushes the resolved snapshot generated by `vm-boot-menu.sh --list-json` to an authenticated Web App endpoint (e.g., `POST /api/proxmox/boot-profiles/sync` protected by a server-side secret token), which persists the snapshot in PostgreSQL via Drizzle ORM so the dashboard remains fully functional while the host is powered off.
- **State-Pull Execution Only (Zero SSH in Container):** Never bundle SSH clients or private SSH keys into the Docker container. Power-on orchestration uses Stage + WoL; live-host profile switching uses Stage + Host Reboot (while live VM actions use `pveproxy` REST APIs).
- **Atomic Boot Consumption:** `GET /api/proxmox/boot-profile?consume=true` returns `{"profile": "<id>"}` (or empty/null when none is staged), atomically consumes and deletes the staged entry on read, and enforces a 10-minute RAM-only TTL.
- **Schema v2.1 Contract:**
  - Snapshot metadata: `ram_pool_gib`, `ram_pool_mib`, `ram_pool_source`, `default_profile`, `profiles[]`.
  - Profile entries: dynamic non-empty string `id` (no whitespace), `label`, `type` in `{'vm_profile', 'host_gui', 'host_shell', 'shutdown_all'}`.
  - `vm_profile` entries carry resolved `vms[]` (`vmid`, `cores`, `affinity`, `ram_pct`, `ram_gib`, `ram_mib`, `gpu`, `bluetooth`, `vga`).
  - `host_gui` entries carry optional boolean `bluetooth`.
- **Simulation Parity:** When `ENABLE_SIMULATION=true`, expose a mock catalog strictly adhering to the v2.1 schema.
- **Reference Assets in `proxmox/`:** Keep `proxmox/vm-boot-menu.sh` (without hardcoded private IP defaults) and a sanitized `proxmox/vm-boot-menu.json.example` synchronized with the host deployment layout (`/usr/local/bin/`).

### Directive 10: In-Memory Zero-Disk Logging
- Avoid runtime disk writes to protect flash/SSD media.
- Route operational, auth, WoL, and Proxmox traces through the unified ring buffer in `lib/memoryLogger.ts` (1-hour TTL / `3,600,000 ms`, max `1,000` entries).

### Directive 11: PWA Performance & Radio Wake-Up Prevention
- Keep a valid standalone manifest (`app/manifest.ts`).
- Defer Service Worker registration (`components/SWRegister.tsx`) via `requestIdleCallback` (with `setTimeout` fallback).
- Use `preload="none"` on media elements and `prefetch={false}` on Next.js links to avoid unnecessary mobile radio wake-ups.

### Directive 12: Root-Only Unraid XML Template Rule
- `proxmox.xml` MUST live strictly in the root directory (`/`) of both this repository and the external `unraid-templates` repository. Never create `/templates` subdirectories or duplicate XML templates.

### Directive 13: Type-Safety & Defensive Parsing
- Avoid loose `any`; prefer `unknown` and explicit type guards.
- Extract errors uniformly via `getErrorMessage(err)` (`lib/utils.ts`).
- Route Proxmox `loadavg` parsing through `formatLoadAvg()` to handle string arrays, scalar strings, and numeric arrays defensively.

### Directive 14: Action Bar Cognitive Hierarchy
- In `components/ServerStatusBar.tsx` and the primary dashboard header, preserve the 5-slot left-to-right cognitive hierarchy (without hardcoding rigid wording):
  1. Network Diagnostics (Utility / Non-destructive)
  2. Node Details (Inspection / Hardware Telemetry)
  3. Boot Profile Staging / Start Action (Constructive Emerald)
  4. Stop All VMs (Warning Amber — stops VMs while keeping host online)
  5. Remote Host Shutdown ACPI (Danger Rose — far right, full host shutdown)