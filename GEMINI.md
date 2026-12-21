# AGY Workspace Context Gateway — Proxmox VM Boot Manager (`proxmox-vm-boot-manager`)

Read and enforce all project architecture directives, dual-plane contracts, and mandatory Git gates defined in `/AGENTS.md`.

@[code-intelligence](.agents/rules/code-intelligence.md)

Expected MCP servers in `<mcp_servers>` for this workspace:
- `proxmox-code-intel_graphify` *(workspace plugin — local AST + SQL knowledge graph backed by `graphify-out/graph.json`)*
- `proxmox-code-intel_postgres` *(workspace plugin — `crystaldba/postgres-mcp` in read-only `--access-mode=restricted` on DB `proxmox_vm_boot_manager`)*
- `context7` *(global — up-to-date library documentation via Streamable HTTP)*

GitHub Operations (`gh` CLI):
- No GitHub MCP server is configured. Use the authenticated `gh` CLI directly (`gh pr`, `gh run`, `gh issue`, `gh release`, `gh api`) for all GitHub interactions. Always ask explicit user confirmation before creating/merging PRs or pushing changes.
