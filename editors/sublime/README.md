# Marmennill for Sublime Text

1. [Install Marmennill](../README.md) and run `marmennill --doctor .` in your project.
2. Install **LSP** and a Crystal syntax package with Package Control. Check that
   **Tools → Developer → Show Scope Name** shows `source.crystal` in a `.cr` file.
3. Open **Preferences → Browse Packages**. Merge this into
   `User/LanguageServers.sublime-settings` and open your project folder.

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

For older LSP versions, put the same `marmennill` entry under `clients` in
`User/LSP.sublime-settings`. The [settings file](LSP-marmennill.sublime-settings)
contains the inner object for either location. Use an absolute executable path
if Sublime Text starts with a different PATH.

For a Devbox project, open the folder containing `devbox.json` and replace
`command` with `["devbox", "run", "--", "marmennill", "--stdio"]`.
Run **LSP: Restart Server** after changes and **LSP: Toggle Log Panel** for logs.
