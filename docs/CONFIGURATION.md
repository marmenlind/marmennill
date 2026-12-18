# Configuration and troubleshooting

## Targets and flags

By default, Marmennill picks the `shard.yml` target matching the shard name, then the first target with an existing `main` file, and finally `src/<shard_name>.cr` for libraries.

To override settings without editing `shard.yml`, create `.marmennill.yml` beside it:

```yaml
target: lavinmqctl
flags: [patched_libgc]
```

- Use `main: src/app.cr` instead of `target` to select an entrypoint file directly.
- Pass flag names without `-D`, and only enable flags supported by your build.
- Set `flags: []` to clear inherited flags.

Precedence, highest to lowest: editor settings, `.marmennill.yml`, `marmennill:` in `shard.yml`, and legacy `crystalline:` keys.

## Snapshot size limit

Full analysis encodes a project snapshot in memory, sends it from the `--analyze` worker to the server, and stores it in the disk cache. The limit defaults to **256 MiB** (`1 MiB = 1,048,576` bytes) and accepts whole integers from **1** to **512** (`max_snapshot_mb`). Metadata, string-pool, and collection limits scale from this value.

Set it in one of four places (highest precedence first):

1. Editor settings (`marmennill.maxSnapshotMB` in VS Code; unset by default so lower layers apply).
2. `MARMENNILL_MAX_SNAPSHOT_MB` in the process environment.
3. `.marmennill.yml` (`max_snapshot_mb: 384`).
4. `shard.yml` under `marmennill:` (or legacy `crystalline:`).

Invalid values (zero, negative, above 512, decimals, or strings in YAML/JSON) log a warning and fall through to the next layer instead of clamping or discarding `target` and `flags`.

- If a snapshot exceeds the limit, full analysis fails with the exact required and allowed byte counts, the active source layer, and a hint to raise the limit. Existing cached snapshots above a lower limit are kept on disk and skipped as `oversize` rather than deleted.
- If the base snapshot fits but optional compiler body seeds do not, Marmennill omits the seed table, records `omitted_size_limit`, and rebuilds the cache automatically once a higher limit allows them.
- `MARMENNILL_SNAPSHOT_CACHE=0` disables both snapshot files and the last-attempt record read by `--doctor`. Setting `MARMENNILL_SNAPSHOT_CACHE_DIR` to an empty string disables snapshot files.

## Nested shards

Marmennill discovers nested `shard.yml` projects up to three directories deep. To select them explicitly, set `marmennill.projects` in the root `shard.yml` to a list of relative globs (for example, `["packages/*"]`). Each file belongs to its nearest project.

## Devbox

In workspaces containing `devbox.json`, the VS Code and Neovim integrations wrap the server and doctor command with `devbox run --` when `devbox` is on `PATH` and `crystal` is not. Set `marmennill.devbox.mode` (VS Code) or `devbox` (Neovim) to `"always"` to prefer Devbox even when Crystal is installed globally, or `"never"` to disable it.

In other editors, set the server command to `devbox run -- marmennill --stdio`.

## Troubleshooting

- **Check environment detection:** Run `marmennill --doctor .` in the project root (or `devbox run -- marmennill --doctor .`) to inspect the resolved Crystal path, target, flags, dependencies, and snapshot cache.
- **Capture debug logs:** Pass `--log-file /path/to/marmennill.log --log-level debug`, or set `MARMENNILL_LOG_FILE` and `MARMENNILL_LOG_LEVEL`. Debug logs can include source code; review them before sharing.
- **Bypass the snapshot cache:** Restart with `MARMENNILL_SNAPSHOT_CACHE=0` to isolate cache issues.
- **Report a bug:** Include `marmennill --version`, relevant `--doctor` output, and minimal reproduction steps.
