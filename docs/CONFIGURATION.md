# Configuration and troubleshooting

> Documented by an AI assistant on behalf of Olle Marmenlind.

## Zero configuration

Marmennill is built to work without a config file on standard Crystal shards. Add `.marmennill.yml` only if your project needs a non-default build target, custom `-D` flags, or a different snapshot size cap.

## Crystal versions

Three Crystal versions come into play when you open a project:

1. **Embedded compiler:** The Crystal semantic compiler compiled into the `marmennill` binary (`1.22.3` in `0.21.0`).
2. **Host `crystal` binary:** The `crystal` command on `PATH` (or inside Devbox), used to locate the standard library via `crystal env`.
3. **Project target:** The Crystal version your shard is written for.

Keep (1) and (2) on the same minor series (`1.22.x`).

## Targets and flags

With no config, Marmennill picks an entrypoint in this order:

1. The target in `shard.yml` matching the shard's `name`.
2. The first remaining target whose `main` file exists.
3. `src/<shard_name>.cr` for targetless libraries.

To override that without touching `shard.yml`, drop a `.marmennill.yml` next to it:

```yaml
target: lavinmqctl
flags: [patched_libgc]
```

- Use `main: src/app.cr` instead of `target` to point directly at a file (useful for specializing a library through a spec or demo script).
- List flag names without `-D`, and enable only flags your build supports.
- Set `flags: []` to clear inherited flags.

When the same key is set in more than one place, higher layers win: editor settings first, then `.marmennill.yml`, then `marmennill:` in `shard.yml`, and finally legacy `crystalline:` keys in `shard.yml`.

## Snapshot size limit

After compiling a project, the `--analyze` worker serializes the snapshot to send to the server and save to disk. To keep memory bounded, Marmennill caps snapshot size at **256 MiB** by default (`max_snapshot_mb`, whole integers `1`–`512`, where `1 MiB = 1,048,576` bytes).

You can raise or lower this limit in four places (highest precedence first):

1. Editor settings (`marmennill.maxSnapshotMB` in VS Code; unset by default so lower layers apply).
2. `MARMENNILL_MAX_SNAPSHOT_MB` in the environment.
3. `.marmennill.yml` (for example, `max_snapshot_mb: 384`).
4. `shard.yml` under `marmennill:` or legacy `crystalline:`.

Invalid values (zero, negative, above 512, decimals, or strings) log a warning and fall through to the next layer without breaking `target` or `flags`.

What happens at the limit:

- If the full snapshot exceeds the cap, analysis fails with the required bytes, allowed bytes, and which config layer set the cap. Existing larger cache files on disk are skipped as `oversize` rather than deleted.
- If the core snapshot fits and only optional compiler body seeds overflow, Marmennill skips the seed table (`omitted_size_limit`) and rebuilds it automatically if you later raise the cap.
- Set `MARMENNILL_SNAPSHOT_CACHE=0` to turn off disk snapshots and the last-attempt record read by `--doctor`. Setting `MARMENNILL_SNAPSHOT_CACHE_DIR` to an empty string disables snapshot files.

## Nested shards

Marmennill automatically discovers nested `shard.yml` projects up to three directories deep. To control which subdirectories are treated as projects, set `marmennill.projects` in the root `shard.yml` to a list of relative globs (for example, `["packages/*"]`). Each `.cr` file belongs to its nearest project.

## Devbox

If a workspace has a `devbox.json`, the VS Code and Neovim integrations automatically run Marmennill and `--doctor` inside `devbox run --` whenever `devbox` is on `PATH` and `crystal` is not.

Set `marmennill.devbox.mode` (VS Code) or `devbox` (Neovim) to `"always"` to prefer Devbox even with a global Crystal install, or `"never"` to turn wrapping off. In other editors, set the server command to `devbox run -- marmennill --stdio`.

## Troubleshooting

- **Inspect what Marmennill sees:** Run `marmennill --doctor .` in your project root (or `devbox run -- marmennill --doctor .`). It prints the detected Crystal binary, stdlib path, active target, flags, dependencies, and snapshot cache status.
- **Record debug logs:** Pass `--log-file /path/to/marmennill.log --log-level debug`, or set `MARMENNILL_LOG_FILE` and `MARMENNILL_LOG_LEVEL`. Check logs before posting them publicly because debug output can include source code.
- **Rule out cache issues:** Restart with `MARMENNILL_SNAPSHOT_CACHE=0` to test with a clean compile.
- **Force a recompile after external macro changes:** Saving a `.cr` file whose bytes did not change skips recompiling, even in projects with backtick macros like `` `shards version` ``. Run **Restart Language Server** if an external command's output changed.
- **File a bug:** Include `marmennill --version`, relevant `--doctor .` output, and a minimal reproducer.
