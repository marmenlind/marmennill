# Marmennill for Sublime Text

> Documented by an AI assistant on behalf of Olle Marmenlind.

1. [Install Marmennill](../README.md) and verify the workspace with `marmennill --doctor .`.
2. Install **LSP** and a Crystal syntax package via Package Control. Confirm **Tools -> Developer -> Show Scope Name** reports `source.crystal` in a `.cr` file.
3. Open **Preferences -> Browse Packages**, merge this entry into `User/LanguageServers.sublime-settings`, and open your project folder:

```json
{
  "marmennill": {
    "enabled": true,
    "command": ["marmennill", "--stdio"],
    "selector": "source.crystal",
    "initializationOptions": { "projectStatus": true, "marmennill": {} }
  }
}
```

On older LSP package versions, place the same `marmennill` object under `clients` in `User/LSP.sublime-settings`. The bundled [LSP-marmennill.sublime-settings](LSP-marmennill.sublime-settings) file holds the inner object for either format. Use an absolute executable path if Sublime Text starts with a different `PATH`.

For a Devbox workspace, open the folder containing `devbox.json` and change `command` to `["devbox", "run", "--", "marmennill", "--stdio"]`. Use **LSP: Restart Server** after config changes and **LSP: Toggle Log Panel** for logs.
