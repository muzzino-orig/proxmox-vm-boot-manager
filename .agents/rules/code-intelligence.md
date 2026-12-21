# Code Intelligence Routing (Graphify Local MCP)

You have access to the local MCP code-intelligence server:
- `proxmox-code-intel_graphify` *(workspace plugin — local AST + SQL knowledge graph backed by `graphify-out/graph.json`, built in `--code-only` mode)*: Use for symbol lookup, usages, call graphs, shortest paths, blast radius (`affected`), architectural hubs (`god_nodes`), community structure (`get_community`), and graph overview (`graph_stats`).

## Mandatory Routing Rules
- Always pass the exact `ServerName` value `proxmox-code-intel_graphify` from `<mcp_servers>` (never bare `graphify`).
- Prefer `proxmox-code-intel_graphify` over raw `Grep`/`Glob`/`Read` for all Graphify-indexed source and SQL files (any programming language indexed in `graphify-out/graph.json`, excluding configs/docs/manifests listed under Permitted Exceptions).

## Query Calibration & Tool Hierarchy (Cheapest / Most Precise First)
1. **Known symbol:** call `get_node(label="<symbol>")` (or `<rel_path>::<symbol>` if ambiguous), then `get_neighbors` for direct callers/callees.
2. **Known file (`> 150` lines):** call `query_graph(seeds=["<rel_path>"], depth=1, question="<symbol or area>")` to obtain its symbol map and exact line numbers (`L<n>`) before reading only the needed `StartLine`/`EndLine` slice.
3. **Refactoring blast radius:** call `affected(target="<rel_path>" | "<rel_path>::<symbol>", depth=2)`.
4. **Cross-layer flow between two known nodes:** call `shortest_path`.
5. **Open conceptual discovery (unknown file):** call `query_graph(question="<2–4 specific domain terms>", depth=2, mode="bfs")` (or `mode="dfs"` to trace a single call chain).

### Anti-Patterns (Avoid)
- Never dump 6–10 generic keywords (`script`, `config`, `json`, `test`, `init`, `restart`, `name`, `index`, `utils`) into `query_graph(question=...)` without `seeds`.
- Never use `depth=3` on an initial query; start at `depth=1` (with `seeds`) or `depth=2` (open search) and expand only if needed.
- On an `Ambiguous` response (e.g., shared route handlers `GET()`/`POST()` or helper names), immediately retry with `<rel_path>::<symbol>` or the returned `node_id`.
- Do not call `get_section` on `--code-only` graphs (Markdown files are not indexed; read `.md` directly).

## Refresh & Exceptions
- **Automatic & Forced Refresh:** Git hooks keep `graphify-out/graph.json` updated on commit/checkout/merge/rebase (and `graphify-mcp` reloads it automatically). After `.graphifyignore` changes, large refactors, or bulk deletions that trigger the anti-shrink guard, run `PYTHONHASHSEED=0 GRAPHIFY_BACKEND=none graphify update . --force`.
- **PERMITTED RAW TOOL EXCEPTIONS:** Use `Read`/`Grep`/`Glob` ONLY for non-indexed docs, configs, manifests, or stylesheets (`.md`, `.json`, `.yml`/`.yaml`, `.toml`, `.xml`, `.css`, `.service`, Dockerfiles, CI workflows, compose files), small source files (`<= 150` lines), targeted `StartLine`/`EndLine` reads after graph lookup, verifying exact lines returned by the graph, or reading redirected MCP tool output artifacts.
