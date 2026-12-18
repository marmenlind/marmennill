# MCP server and CLI queries

Marmennill exposes the same workspace and disk snapshot cache over MCP (`--mcp`) and as one-shot shell commands (`query`).

## MCP setup

Run `marmennill --mcp --workspace /path/to/repo` over stdio. Replace `/path/to/repo` with an absolute path. The server checks file digests on disk before each call and cannot see unsaved buffers in another editor process.

For [Claude Code](https://code.claude.com/docs/en/mcp) (`.mcp.json`), [Cursor](https://cursor.com/docs/context/mcp) (`.cursor/mcp.json`), or [Antigravity](https://antigravity.google/docs/mcp/) (**Manage MCP Servers → View raw config**):

```json
{
  "mcpServers": {
    "crystal": {
      "command": "marmennill",
      "args": ["--mcp", "--workspace", "/path/to/repo"]
    }
  }
}
```

For [Codex CLI](https://developers.openai.com/codex/mcp/), run:

```sh
codex mcp add crystal -- marmennill --mcp --workspace /path/to/repo
```

Or add the entry to `~/.codex/config.toml`:

```toml
[mcp_servers.crystal]
command = "marmennill"
args = ["--mcp", "--workspace", "/path/to/repo"]
```

## Tools

| Tool | Purpose |
| :--- | :--- |
| `crystal_project_status` | Report targets, flags, snapshot limit, body-seed coverage, cache state, last failure, and diagnostic counts (`wait_for_compile` optional; also waits for pending snapshot saves). |
| `crystal_hover` | Return type, signature, or documentation at a position. |
| `crystal_definition` | Find declarations (pass `"kind": "type_definition"` for value types). |
| `crystal_references` | List uses with source lines (`limit` defaults to 50, max 500). |
| `crystal_symbols` | Search workspace symbols by `query` or outline one `file`. |
| `crystal_diagnostics` | Return diagnostics for the workspace or one file (waits for analysis by default). |
| `crystal_rename_preview` | Check `new_name` for collisions and return proposed edits without modifying files. |
| `crystal_inspect_range` | Return enclosing declarations, inferred types, and outgoing calls for a symbol or inclusive `start_line`..`end_line` (max 150 lines). |

Positions use one-based `line` and `column`, or one-based `line` plus `symbol` (for example, `{"file": "src/app.cr", "line": 42, "symbol": "run"}`). Symbol lookups search up to three lines on either side of `line`, or the whole file when `line` is omitted; pass one-based `occurrence` when a line has multiple matches.

Responses include a `[source: ... · analysis: ...]` header showing whether the answer came from `compiled_snapshot`, `dirty_snapshot_reused`, `compiler_seeded_body`, or `lightweight_fallback`. See [ARCHITECTURE.md](./ARCHITECTURE.md) for how those tiers work.

## CLI (`marmennill query`)

`marmennill query` runs one tool in a short-lived process and reuses the cached snapshot on disk. The first call with `--wait` builds the cache.

```sh
marmennill query status --wait --timeout-ms 60000
marmennill query hover src/app.cr:42 --symbol run
marmennill query definition src/app.cr:42 --symbol run
marmennill query definition src/app.cr:42:5 --type
marmennill query references src/app.cr:42 --symbol run --limit 10
marmennill query symbols App
marmennill query diagnostics --json --timeout-ms 60000
marmennill query rename-preview src/app.cr:42 --symbol run --to start
marmennill query inspect src/app.cr:40-55
```

Commands locate the workspace root from the target file or current directory; pass `--workspace DIR` to override. `diagnostics` waits for analysis by default (`--no-wait` disables it); other commands return immediately unless given `--wait`.

Pass `--json` to print `{"ok": ..., "output": ...}` to stdout. Exit code `0` means the query completed (including when diagnostics are present or full analysis is degraded), `1` indicates a tool error, and `2` indicates a usage error. When the latest full analysis failed, `diagnostics` prepends a notice explaining that results may be incomplete.
