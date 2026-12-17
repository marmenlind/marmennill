import type * as vscode from "vscode";

export function initializationOptions(config: vscode.WorkspaceConfiguration) {
  // The default [] must not clear flags inherited from the project.
  const flags = config.inspect<string[]>("flags");
  const limit = config.inspect<number>("maxSnapshotMB");
  const maxSnapshotMB = limit?.workspaceFolderValue ?? limit?.workspaceValue ?? limit?.globalValue;
  return {
    projectStatus: true,
    marmennill: {
      projectStatus: true,
      ...(maxSnapshotMB === undefined ? {} : { maxSnapshotMB }),
      flags: flags?.workspaceFolderValue ?? flags?.workspaceValue ?? flags?.globalValue,
      main: config.get<string>("main") || undefined,
      target: config.get<string>("target") || undefined,
    },
  };
}
