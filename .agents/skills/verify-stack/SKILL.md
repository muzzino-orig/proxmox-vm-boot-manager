---
name: verify-stack
description: Validate the proxmox Next.js + Drizzle + 2-stage standalone Docker stack (typecheck, lint, simulation production build, standalone/Dockerfile integrity, and proxmox/ reference script & JSON schema checks).
---

# Verify Stack (`proxmox-vm-boot-manager`)

Run this skill from the repository root before proposing any commit, opening a Pull Request (Gate 2), or building a production Docker image.

## Step 1 — TypeScript, Lint & Production Build (Secretless)

Run from the repository root without requiring production secrets:

```bash
npx tsc --noEmit
npm run lint
npm test
ENABLE_SIMULATION=true npm run build
```

All three commands must exit with code `0`.

## Step 2 — Standalone Output & 2-Stage Dockerfile Integrity

1. Confirm local Next.js standalone build output exists:
   ```bash
   test -f .next/standalone/server.js
   ```
2. Confirm `Dockerfile` preserves the 2-stage non-root architecture (`nextjs:nodejs`, UID/GID `1001`) and surgically injects CLI startup dependencies (`drizzle-orm` and `bcryptjs`) from `builder` into `runner` for `scripts/init-db.js`, `scripts/migrate.js`, and `scripts/seed-admin.js` (these CLI modules are injected at Docker image build time rather than guaranteed inside local `.next/standalone/node_modules/`).
3. If `Dockerfile` or `.dockerignore` was modified, verify `.dockerignore` excludes `.git`, `.github`, `.agents`, `node_modules`, `.next`, and `.env*`.

## Step 3 — Hypervisor Reference Assets Check (`proxmox/`)

- If `proxmox/vm-boot-menu.sh` was modified:
  ```bash
  bash -n proxmox/vm-boot-menu.sh
  ```
- If `proxmox/vm-boot-menu.json.example` exists and either `proxmox/vm-boot-menu.sh` or `proxmox/vm-boot-menu.json.example` was modified (and `jq` is installed):
  ```bash
  bash proxmox/vm-boot-menu.sh --config proxmox/vm-boot-menu.json.example --test
  ```
- If `proxmox/install.sh` or `proxmox/pin-smt-1to1.sh` was modified:
  ```bash
  bash -n proxmox/install.sh
  bash -n proxmox/pin-smt-1to1.sh
  ```
- ShellCheck the production host scripts at CI's error threshold (pre-existing style nits in `vm-boot-menu.sh` are tracked separately):
  ```bash
  shellcheck --severity=error proxmox/install.sh proxmox/pin-smt-1to1.sh
  ```
- Installer dry-run smoke (exits 0 without mutating anything):
  ```bash
  bash proxmox/install.sh --dry-run
  ```
- Confirm zero real private LAN IPs, tokens, or secrets appear in `proxmox/`.

## Step 4 — Report

Summarize PASS/FAIL for every step. Never run `git commit`, `git push`, or `gh pr create` autonomously without explicit Gate 2 confirmation.
