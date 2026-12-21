# Code Intelligence Routing (Graphify Local MCP)

You have access to the local MCP code-intelligence server:
- `proxmox-code-intel_graphify` *(workspace plugin — local AST + SQL knowledge graph backed by `graphify-out/graph.json`)*: Use for symbol lookup, usages, call graphs, shortest paths, blast radius (`affected`), architectural hubs (`god_nodes`), community structure (`get_community`, `get_section`), and graph overview (`graph_stats`).

## Mandatory Routing Rules
- Always pass the exact `ServerName` value `proxmox-code-intel_graphify` from `<mcp_servers>` (never bare `graphify`).
- Prefer `proxmox-code-intel_graphify` tools (`query_graph`, `get_node`, `get_neighbors`, `shortest_path`, `affected`, `god_nodes`, `get_community`, `get_section`, `graph_stats`) over raw `Grep`/`Glob`/`Read` for all indexed source and SQL files (`.ts`, `.tsx`, `.js`, `.mjs`, `.sh`, `.sql`). If unsure whether a file is indexed in `graphify-out/graph.json`, run a quick `query_graph` first instead of guessing.
- **Automatic & Forced Refresh:** Git hooks keep `graphify-out/graph.json` updated on commit/checkout/merge/rebase (and `graphify-mcp` reloads it automatically). After large refactors or bulk deletions that trigger the anti-shrink guard, run `PYTHONHASHSEED=0 GRAPHIFY_BACKEND=none graphify update . --force`.
- **PERMITTED RAW TOOL EXCEPTIONS:** Use `Read`/`Grep`/`Glob` ONLY for non-indexed or config files (`.md`, `.json`, `.yml`/`.yaml`, `.service`, Dockerfiles), small source files (`<= 150` lines), targeted `StartLine`/`EndLine` reads immediately before an edit, verifying exact lines returned by the graph, or reading redirected MCP tool output artifacts.
