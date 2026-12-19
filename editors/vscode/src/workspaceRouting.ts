import { basename, dirname } from "node:path";
import type * as vscode from "vscode";

export function routeDocument(
  doc: Pick<vscode.TextDocument, "uri" | "fileName"> | undefined,
  workspace: Pick<typeof vscode.workspace, "workspaceFolders" | "getWorkspaceFolder">,
  fileUri: (path: string) => vscode.Uri,
) {
  const folders = workspace.workspaceFolders;
  if (!doc || doc.uri.scheme !== "file") return { folder: folders?.[0], useClient: false };
  if (folders?.length) {
    const owner = workspace.getWorkspaceFolder(doc.uri);
    // Multi-root clients only match their own files. Keep the first root for status and Doctor.
    return { folder: owner ?? folders[0], useClient: !!owner || folders.length === 1 };
  }
  const directory = dirname(doc.fileName);
  return { folder: { uri: fileUri(directory), name: basename(directory), index: 0 }, useClient: true };
}

export function documentSelector(folder: vscode.WorkspaceFolder, folders: readonly vscode.WorkspaceFolder[] | undefined) {
  const filter = { scheme: "file", language: "crystal" };
  if (folders?.length === 1) return [filter];
  return [{ ...filter, pattern: { baseUri: folder.uri.toString(), pattern: "**/*.cr" } }];
}
