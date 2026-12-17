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
