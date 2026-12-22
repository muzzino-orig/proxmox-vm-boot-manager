---
trigger: always_on
description: "Routing for the proxmox_vm_boot_manager PostgreSQL MCP (read-only): schema overview, tool selection order, and typical audit queries."
---

# Database Intelligence Routing (proxmox_vm_boot_manager PostgreSQL MCP)

You have access to a read-only PostgreSQL MCP server on the `proxmox_vm_boot_manager` database (`crystaldba/postgres-mcp` in `--access-mode=restricted`).

## Server Names per Environment
- **Antigravity**: workspace plugin server `proxmox-code-intel_postgres` (see `<mcp_servers>`).
- **OpenCode**: project `opencode.json` MCP server `postgres`; tools are exposed as `postgres_*`.

## Hard Constraint
- The server is **read-only**: never attempt writes (INSERT/UPDATE/DELETE/DDL) — they will be rejected. Schema changes go through Drizzle migrations (`drizzle/`), not through this MCP.

## Schema (public)
- `users` — accounts: `email`, `password_hash`, `role`, `created_at`, `updated_at` (stateless JWT auth — no sessions table by design).
- `boot_profile_snapshots` — Dual-Plane boot-profile contract v2.1: `source_node`, `ram_pool_gib`, `ram_pool_mib`, `ram_pool_source`, `default_profile`, `profiles` (jsonb), `synced_at`, `updated_at`.
- `activity_logs` — persisted operational traces: `action`, `details`, `triggered_by`, `created_at`.

## Tool Selection Order (Cheapest First)
1. **Discovery:** `list_schemas` → `list_objects` → `get_object_details` (columns, types, constraints).
2. **Data:** `execute_sql` (read-only SELECT).
3. **Performance:** `explain_query` (execution plan) → `analyze_query_indexes` (up to 10 queries) → `analyze_workload_indexes` (frequently executed queries) → `get_top_queries` (ranking by `total_time` / `mean_time` / `resources`).
4. **Health:** `analyze_db_health`.

### Extension prerequisites (verified on this server)
- `analyze_query_indexes` / `analyze_workload_indexes` require the **hypopg** extension; `get_top_queries` requires **pg_stat_statements** — neither is currently installed on this server (only `plpgsql` is present). If these tools error, fall back to `explain_query` / `execute_sql` / `analyze_db_health` (all verified working).

## Typical Audits
- Boot-profile sync: `boot_profile_snapshots` freshness (`synced_at`), `profiles` jsonb adherence to the v2.1 contract, `default_profile` consistency.
- Activity: `activity_logs` by `action` / `triggered_by` / time window.
- Accounts: `users` by `role`.

## Boundaries
- This MCP is for **live DB state only**: for source-code navigation use the Graphify MCP (see `.agents/rules/code-intelligence.md`); for code changes use normal file tools.
