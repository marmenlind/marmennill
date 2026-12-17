import type * as vscode from "vscode";

export function initializationOptions(config: vscode.WorkspaceConfiguration) {
  // The default [] must not clear flags inherited from the project.
  const flags = config.inspect<string[]>("flags");
  return {
    projectStatus: true,
    marmennill: {
      projectStatus: true,
      flags: flags?.workspaceFolderValue ?? flags?.workspaceValue ?? flags?.globalValue,
      main: config.get<string>("main") || undefined,
      target: config.get<string>("target") || undefined,
    },
  };
}
