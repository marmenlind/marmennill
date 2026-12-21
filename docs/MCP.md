# MCP server and CLI queries

> Documented by an AI assistant on behalf of Olle Marmenlind.

Marmennill includes an MCP server (`--mcp`) and a one-shot CLI (`marmennill query`) backed by the same workspace engine and disk snapshot cache as the editor LSP.

Both read files from disk and check content digests before answering. They cannot see unsaved edits open inside another editor process.

## Why use them

Text search (`rg`) finds matching identifiers, not types or resolved call targets. These tools give coding agents and shell scripts inferred types, cross-file references, compiler diagnostics, and collision-checked rename previews from the compiled snapshot.

## MCP setup

Run `marmennill --mcp --workspace /path/to/repo` over stdio with an absolute workspace path.

For [Claude Code](https://code.claude.com/docs/en/mcp) (`.mcp.json`), [Cursor](https://cursor.com/docs/context/mcp) (`.cursor/mcp.json`), or [Antigravity](https://antigravity.google/docs/mcp/) (**Manage MCP Servers -> View raw config**):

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

For [Codex CLI](https://developers.openai.com/codex/mcp/):

```sh
codex mcp add crystal -- marmennill --mcp --workspace /path/to/repo
```

Or add the server to `~/.codex/config.toml`:

```toml
[mcp_servers.crystal]
command = "marmennill"
args = ["--mcp", "--workspace", "/path/to/repo"]
```

## Tools

| Tool | What it returns |
| :--- | :--- |
| `crystal_project_status` | Active target, flags, snapshot cap, body-seed state, cache state, last failure, and diagnostic counts. Pass `wait_for_compile` to block until analysis and snapshot saves finish. |
| `crystal_hover` | Inferred type, signature, and documentation at a position. |
| `crystal_definition` | Symbol declarations. Pass `"kind": "type_definition"` to jump to a value's type instead. |
| `crystal_references` | Uses across the project with surrounding source lines (`limit` defaults to 50, max 500). |
| `crystal_symbols` | Workspace symbol search by `query`, or a declaration outline for one `file`. |
| `crystal_diagnostics` | Diagnostics for the workspace or one file. Waits for analysis by default. |
| `crystal_rename_preview` | Collision check plus proposed edits for `new_name` without modifying files on disk. |
| `crystal_inspect_range` | Enclosing declarations, inferred types, and outgoing calls for a symbol or inclusive `start_line`..`end_line` range (max 150 lines). |

### Addressing positions

Every tool uses one-based `line` and `column` numbers. Instead of counting columns, you can pass a `symbol` name alongside `line` (for example, `{"file": "src/app.cr", "line": 42, "symbol": "run"}`).

Symbol lookup checks up to three lines above and below `line`, or scans the whole file when `line` is omitted. Pass a one-based `occurrence` if the same name appears more than once on that line.

## Example output

Each reply starts with a source header naming the tier that answered (`compiled_snapshot`, `dirty_snapshot_reused`, `compiler_seeded_body`, or `lightweight_fallback`) and the project's analysis state:

````text
[source: compiled_snapshot · analysis: ready]
```crystal
def run(port : Int32) : Nil
```
````

See [ARCHITECTURE.md](./ARCHITECTURE.md) for what each tier means.

## CLI (`marmennill query`)

`marmennill query` runs any of the eight tools in a short-lived process and reuses the disk snapshot cache. Pass `--wait` on the first run to warm the cache:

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

Commands detect the workspace root from the target file or current directory (`--workspace DIR` overrides it). `diagnostics` waits for analysis unless you pass `--no-wait`; the other subcommands return immediately unless given `--wait`.

Pass `--json` to print `{"ok": ..., "output": ...}` to stdout. Exit code `0` means the query completed (including when diagnostics exist or full analysis is degraded), `1` means a tool error, and `2` means invalid CLI arguments. If the latest full compile failed, `diagnostics` adds a notice at the top warning that results may be incomplete.
