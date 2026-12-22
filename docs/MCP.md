# MCP server and CLI queries

Marmennill ships with an MCP server (`--mcp`) and a one-shot CLI (`marmennill query`). They use the same analyzer and disk snapshot cache as the editor LSP, so they don't have to start from scratch if your editor already compiled the project.

A few things to keep in mind when using them alongside an editor:

- **They run as separate processes.** Neither `--mcp` nor `marmennill query` connects to a running editor LSP. They only share the on-disk snapshot cache, not live memory, so running `--mcp` while your editor is open keeps two snapshots in RAM and both can trigger compiles independently.
- **They only see what's saved on disk.** Both read files directly from disk before answering, so unsaved edits in your editor won't show up until you save.
- **Keep shared settings in `.marmennill.yml`.** The disk cache key includes your entry point and `-D` flags. If you only set those in editor settings (like VS Code), `--mcp` and `marmennill query` won't see them and will miss the editor's cache.
- **Put `marmennill` on your `PATH`.** If you let the VS Code extension auto-download the server, that binary stays inside VS Code's extension storage, so your terminal and MCP clients won't find it unless you also install `marmennill` on `PATH`.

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

| Tool                     | What it returns                                                                                                                                                                   |
| :----------------------- | :-------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `crystal_project_status` | Active target, flags, snapshot cap, body-seed state, cache state, last failure, and diagnostic counts. Pass `wait_for_compile` to block until analysis and snapshot saves finish. |
| `crystal_hover`          | Inferred type, signature, and documentation at a position.                                                                                                                        |
| `crystal_definition`     | Symbol declarations. Pass `"kind": "type_definition"` to jump to a value's type instead.                                                                                          |
| `crystal_references`     | Uses across the project with surrounding source lines (`limit` defaults to 50, max 500).                                                                                          |
| `crystal_symbols`        | Workspace symbol search by `query`, or a declaration outline for one `file`.                                                                                                      |
| `crystal_diagnostics`    | Diagnostics for the workspace or one file. Waits for analysis by default.                                                                                                         |
| `crystal_rename_preview` | Collision check plus proposed edits for `new_name` without modifying files on disk.                                                                                               |
| `crystal_inspect_range`  | Enclosing declarations, inferred types, and outgoing calls for a symbol or inclusive `start_line`..`end_line` range (max 150 lines).                                              |

### Addressing positions

Every tool uses one-based `line` and `column` numbers. Instead of counting columns, you can pass a `symbol` name alongside `line` (for example, `{"file": "src/app.cr", "line": 42, "symbol": "run"}`).

Symbol lookup checks up to three lines above and below `line`, or scans the whole file when `line` is omitted. Pass a one-based `occurrence` if the same name appears more than once on that line.

## Example output

Each reply starts with a header showing which tier answered (`compiled_snapshot`, `dirty_snapshot_reused`, `compiler_seeded_body`, or `lightweight_fallback`) and the project's analysis state.

Given `src/app.cr`:

```crystal
class Server
  # Starts listening on the given port.
  def run(port)
    port > 0 ? "http://localhost:#{port}" : nil
  end
end

server = Server.new
url = server.run(8080)
puts url
```

Running:

```sh
marmennill query hover src/app.cr:9 --symbol run
```

Outputs:

````text
[source: compiled_snapshot · analysis: up_to_date]
src/app.cr:9:14: url = server.run(8080)
```crystal
# Server
def run(port) : String | Nil
```
----------
Starts listening on the given port.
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

## Flags

Value flags accept both `--flag value` and `--flag=value`.

### Query flags (`marmennill query`)

| Flag | Commands | Effect |
| :--- | :--- | :--- |
| `-h`, `--help` | All | Print `query` usage help and exit. |
| `--workspace <dir>` | All | Override the workspace root (defaults to nearest `shard.yml` or `.marmennill.yml`). |
| `--no-compile` | All | Use source-only analysis without compiler workers or disk snapshots. |
| `--wait` | All | Wait for background analysis and snapshot saves before answering (default for `diagnostics`). |
| `--no-wait` | All | Return immediately without waiting for analysis (skips the default wait on `diagnostics`). |
| `--timeout-ms <ms>` | All | Maximum wait time in milliseconds (`100`–`120000`; default `45000` for `diagnostics`, `30000` for others). |
| `--json` | All | Print `{"ok": ..., "output": ...}` JSON to stdout. |
| `--file <path>` | All except `status` | Target `.cr` file (alternative to positional `<file>`, or limits `symbols` to one file). |
| `--symbol <name>` | `hover`, `definition`, `references`, `rename-preview`, `inspect` | Target an identifier or operator instead of coordinates. |
| `--line <n>` | `hover`, `definition`, `references`, `rename-preview`, `inspect` | 1-based line number (also accepted as `file:line`). |
| `--column <n>` | `hover`, `definition`, `references`, `rename-preview` | 1-based character column (also accepted as `file:line:col`). |
| `--occurrence <n>` | `hover`, `definition`, `references`, `rename-preview`, `inspect` | 1-based match index when `--symbol` appears more than once. |
| `--type` | `definition` | Jump to the value's type definition instead of its declaration. |
| `--no-declaration` | `references` | Exclude the declaration from the reference list. |
| `--limit <n>` | `references`, `symbols` | Maximum results returned (`1`–`500`; default `50` for `references`, `100` for `symbols`). |
| `--to <name>` | `rename-preview` | Replacement identifier (required). |
| `--start-line <n>` | `inspect` | 1-based first line of the range (also accepted as `file:start-end`). |
| `--end-line <n>` | `inspect` | 1-based last line of the range, max 150 lines (also accepted as `file:start-end`). |

### Top-level flags (`marmennill`)

| Flag | Value | Effect |
| :--- | :--- | :--- |
| `-h`, `--help` | — | Print CLI and `query` usage help and exit. |
| `--version` | — | Print Marmennill and embedded Crystal versions and exit. |
| `--stdio` | — | Run the LSP server over stdio (default; accepted for editor compatibility). |
| `--mcp` | — | Run the MCP server over stdio instead of LSP. |
| `--workspace` | `<dir>` | Project root directory for `--mcp` (requires `--mcp`; defaults to current directory). |
| `--no-compile` | — | Use source-only analysis without compiler workers or disk snapshots (works with LSP, `--mcp`, and `--doctor`). |
| `--log-file` | `<path>` | Append logs to a file (falls back to `MARMENNILL_LOG_FILE`). |
| `--log-level` | `debug`, `info`, `warn`, `error` | Set log verbosity (falls back to `MARMENNILL_LOG_LEVEL`; default `info`). |
| `--doctor` | `[dir]` | Check Crystal toolchain, project settings, and snapshot cache status (defaults to current directory; cannot combine with `--mcp`). |
