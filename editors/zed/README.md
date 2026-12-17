# Marmennill for Zed

1. [Install Marmennill](../README.md). Run `marmennill --doctor .` in your shard.
2. Install **Crystal** in Zed for syntax support. With [Rust via rustup](https://rustup.rs/)
   available, run **zed: install dev extension** and select this `editors/zed`
   directory. The [dev extension](https://zed.dev/docs/extensions/developing-extensions)
   registers the `marmennill` server for Crystal.
3. Merge this into `settings.json` and open a `.cr` file. The explicit server
   list avoids running two Crystal servers.

```json
{
  "languages": {
    "Crystal": { "language_servers": ["marmennill"] }
  },
  "lsp": {
    "marmennill": {
      "binary": { "path": "marmennill", "arguments": ["--stdio"] },
      "initialization_options": { "projectStatus": true, "marmennill": {} }
    }
  }
}
```

Omit `binary` to look up Marmennill in the worktree PATH, or supply an absolute
path. For a Devbox project, set the following `binary` object in the project's
`.zed/settings.json` under `lsp.marmennill`.

```json
{
  "path": "devbox",
  "arguments": ["run", "--", "marmennill", "--stdio"]
}
```

Use **zed: open log** to troubleshoot the launch.
