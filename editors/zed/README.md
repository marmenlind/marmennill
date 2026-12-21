# Marmennill for Zed

> Documented by an AI assistant on behalf of Olle Marmenlind.

1. [Install Marmennill](../README.md) and verify your shard with `marmennill --doctor .`.
2. Install the **Crystal** extension in Zed for syntax support. With [Rust via rustup](https://rustup.rs/) installed, run **zed: install dev extension** and select this `editors/zed` directory. The [dev extension](https://zed.dev/docs/extensions/developing-extensions) registers `marmennill` for Crystal.
3. Merge this into `settings.json` and open a `.cr` file (listing `marmennill` explicitly prevents running two Crystal servers):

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

Omit `binary` to look up `marmennill` on the worktree `PATH`, or provide an absolute path. For a Devbox project, set `binary` inside the project's `.zed/settings.json` under `lsp.marmennill`:

```json
{
  "path": "devbox",
  "arguments": ["run", "--", "marmennill", "--stdio"]
}
```

Use **zed: open log** to troubleshoot startup issues.
