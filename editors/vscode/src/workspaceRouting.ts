import { basename, dirname, isAbsolute } from "node:path";
import type * as vscode from "vscode";

export function routeDocument(
  doc: Pick<vscode.TextDocument, "uri" | "fileName"> | undefined,
  workspace: Pick<typeof vscode.workspace, "workspaceFolders" | "getWorkspaceFolder">,
  fileUri: (path: string) => vscode.Uri,
) {
  const folders = workspace.workspaceFolders;
  if (!doc || doc.uri.scheme !== "file") {
    if (doc && isAbsolute(doc.fileName)) {
      const owner = workspace.getWorkspaceFolder(fileUri(doc.fileName));
      if (owner) return { folder: owner, useClient: false, statusPath: doc.fileName };
    }
    const folder = folders?.[0];
    return { folder, useClient: false, statusPath: { workspaceRoot: folder?.uri.fsPath ?? "" } };
  }
  if (folders?.length) {
    const owner = workspace.getWorkspaceFolder(doc.uri);
    if (owner) return { folder: owner, useClient: true, statusPath: doc.fileName };
    const folder = folders[0];
    return { folder, useClient: folders.length === 1, statusPath: { workspaceRoot: folder.uri.fsPath } };
  }
  const directory = dirname(doc.fileName);
  const folder = { uri: fileUri(directory), name: basename(directory), index: 0 };
  return { folder, useClient: true, statusPath: doc.fileName };
}

export function documentSelector(folder: vscode.WorkspaceFolder, folders: readonly vscode.WorkspaceFolder[] | undefined) {
  const filter = { scheme: "file", language: "crystal" };
  if (folders?.length === 1) return [filter];
  return [{ ...filter, pattern: { baseUri: folder.uri.toString(), pattern: "**/*.cr" } }];
}
