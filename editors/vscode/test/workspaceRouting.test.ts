import assert from "node:assert/strict";
import { Module } from "node:module";
import test from "node:test";
import type { Uri, WorkspaceFolder } from "vscode";
import { ProjectStatuses } from "../src/status";
import { documentSelector, routeDocument } from "../src/workspaceRouting";

const fileUri = (path: string) => ({ scheme: "file", fsPath: path, toString: () => `file://${path}` } as Uri);
const doc = (fileName: string) => ({ fileName, uri: fileUri(fileName) });
const app = { uri: fileUri("/app"), name: "app", index: 0 };
const lib = { uri: fileUri("/lib"), name: "lib", index: 1 };
const repo = { uri: fileUri("/repo"), name: "repo", index: 0 };
const stdlib = doc("/usr/share/crystal/src/http/client.cr");

function workspace(workspaceFolders: WorkspaceFolder[] | undefined) {
  return {
    workspaceFolders,
    getWorkspaceFolder: (uri: Uri) => workspaceFolders?.find(folder => uri.fsPath.startsWith(folder.uri.fsPath + "/")),
  };
}

function scopedSelector(baseUri: string) {
  return [{ scheme: "file", language: "crystal", pattern: { baseUri, pattern: "**/*.cr" } }];
}

test("a workspace file uses its owning folder even when it is not the first root", () => {
  const route = routeDocument(doc("/lib/src/main.cr"), workspace([app, lib]), fileUri);
  assert.equal(route.folder, lib);
  assert.equal(route.statusPath, "/lib/src/main.cr");
  assert.equal(route.useClient, true);
});

test("one workspace client handles Crystal files across stdlib directories", () => {
  const folders = [app];
  for (const file of [stdlib, doc("/usr/share/crystal/src/json/any.cr")]) {
    const route = routeDocument(file, workspace(folders), fileUri);
    assert.equal(route.folder, app);
    assert.equal(route.useClient, true);
  }
  assert.deepEqual(documentSelector(app, folders), [{ scheme: "file", language: "crystal" }]);
});

test("a stdlib file shows the ready status of its single workspace", () => {
  const statuses = new ProjectStatuses();
  statuses.transition("running");
  statuses.update({ root: "/app", seq: 1, dirtyDocs: 0, activeCompiles: 0, epoch: 1, state: "ready" });
  const route = routeDocument(stdlib, workspace([app]), fileUri);
  const status = statuses.describe(route.statusPath, false);
  assert.deepEqual({ text: status.text, busy: status.busy }, { text: "$(check) Crystal", busy: false });
});

test("multi-root status with no active sessions", async t => {
  const item = {} as import("vscode").LanguageStatusItem;
  let render = () => {};
  const listen = () => {};
  const host = {
    Uri: { file: fileUri },
    window: {
      activeTextEditor: { document: stdlib }, createOutputChannel: listen,
      onDidChangeActiveTextEditor: (fn: () => void) => { render = fn; },
    },
    workspace: {
      isTrusted: true, onDidGrantWorkspaceTrust: listen,
      ...workspace([app, lib]), textDocuments: [], onDidOpenTextDocument: listen,
      onDidChangeTextDocument: listen, onDidSaveTextDocument: listen, onDidCloseTextDocument: listen,
      onDidChangeWorkspaceFolders: listen, onDidChangeConfiguration: listen,
    },
    languages: { createLanguageStatusItem: () => item },
    commands: { registerCommand: listen },
    Disposable: { from: listen },
    LanguageStatusSeverity: { Information: 0, Warning: 1 },
  };
  const original = Module.prototype.require;
  t.mock.method(Module.prototype, "require", function (this: Module, id: string) {
    if (id === "vscode") return host;
    if (id === "vscode-languageclient/node") return { LanguageClient: class {} };
    return original.call(this, id);
  });
  const extension: typeof import("../src/extension") = require("../src/extension");
  extension.activate({ subscriptions: [], extension: { packageJSON: {} } } as unknown as import("vscode").ExtensionContext);
  for (const trusted of [true, false]) {
    host.workspace.isTrusted = trusted;
    await t.test(`an unserved file stays external with trust=${trusted}`, () => {
      host.window.activeTextEditor.document = stdlib;
      render();
      assert.equal(item.text, "Crystal · External file");
      assert.equal(item.busy, false);
      assert.equal(item.command?.command, "marmennill.showMenu");
    });
    await t.test(`a workspace without a server shows stopped with trust=${trusted}`, () => {
      host.window.activeTextEditor.document = doc("/app/main.cr");
      render();
      assert.equal(item.text, "Crystal · Stopped");
      assert.equal(item.severity, 1);
      assert.equal(item.command?.command, "marmennill.showMenu");
    });
  }
});

test("a stdlib file follows the only child project when /repo has no shard.yml", () => {
  const statuses = new ProjectStatuses();
  statuses.transition("running");
  statuses.update({ root: "/repo/app", seq: 1, dirtyDocs: 0, activeCompiles: 0, epoch: 1, state: "ready" });
  const folders = workspace([repo]);
  const project = routeDocument(doc("/repo/app/src/main.cr"), folders, fileUri);
  const external = routeDocument(stdlib, folders, fileUri);
  assert.equal(external.folder, repo);
  assert.equal(external.useClient, true);
  const ready = statuses.describe(project.statusPath, false);
  assert.equal(ready.text, "$(check) Crystal");
  assert.equal(ready.busy, false);
  assert.deepEqual(statuses.describe(external.statusPath, false), ready);
});

test("a stdlib file has a non-busy external status when /repo reports two children", () => {
  const statuses = new ProjectStatuses();
  statuses.transition("running");
  const ready = { root: "/repo/app1", seq: 1, dirtyDocs: 0, activeCompiles: 0, epoch: 1, state: "ready" } as const;
  statuses.update(ready);
  statuses.update({ ...ready, root: "/repo/app2", state: "limited" });
  const describe = (file: typeof stdlib) => {
    const route = routeDocument(file, workspace([repo]), fileUri);
    assert.equal(route.folder, repo);
    return statuses.describe(route.statusPath, false);
  };
  assert.equal(describe(doc("/repo/app1/src/main.cr")).text, "$(check) Crystal");
  assert.equal(describe(doc("/repo/app2/src/main.cr")).text, "Crystal · Limited");
  for (const file of [stdlib, doc("/repo-other/main.cr")]) {
    const status = describe(file);
    assert.equal(status.text, "Crystal · External file");
    assert.equal(status.busy, false);
  }
});

test("multi-root clients stay scoped and external files select the first root without starting a server", () => {
  const folders = [app, lib];
  const route = routeDocument(stdlib, workspace(folders), fileUri);
  assert.equal(route.folder, app);
  assert.equal(route.useClient, false);
  assert.deepEqual(documentSelector(app, folders), scopedSelector("file:///app"));
  assert.deepEqual(documentSelector(lib, folders), scopedSelector("file:///lib"));
});

test("single-file mode scopes the client to the document directory", () => {
  for (const folders of [undefined, []]) {
    const { folder, useClient, statusPath } = routeDocument(doc("/tmp/project/main.cr"), workspace(folders), fileUri);
    assert.ok(folder);
    assert.equal(useClient, true);
    assert.equal(statusPath, "/tmp/project/main.cr");
    assert.equal(folder.uri.fsPath, "/tmp/project");
    assert.equal(folder.name, "project");
    assert.equal(folder.index, 0);
    assert.deepEqual(documentSelector(folder, folders), scopedSelector("file:///tmp/project"));
  }
});

test("git diffs follow the matching child even when the workspace reports several projects", () => {
  const statuses = new ProjectStatuses();
  statuses.transition("running");
  const ready = { root: "/repo/app", seq: 1, dirtyDocs: 0, activeCompiles: 0, epoch: 1, state: "ready" } as const;
  statuses.update(ready);
  const git = { fileName: "/repo/app/src/app.cr", uri: { scheme: "git" } as Uri };
  const route = routeDocument(git, workspace([repo]), fileUri);
  assert.equal(route.useClient, false);
  assert.equal(statuses.describe(route.statusPath, false).text, "$(check) Crystal");
  statuses.update({ ...ready, root: "/repo/lib", state: "limited" });
  assert.equal(statuses.describe(route.statusPath, false).text, "$(check) Crystal");
  assert.equal(route.statusPath, git.fileName);
});

test("untitled buffers follow a sole child and show External file for multiple children", () => {
  const statuses = new ProjectStatuses();
  statuses.transition("running");
  const ready = { root: "/repo/app", seq: 1, dirtyDocs: 0, activeCompiles: 0, epoch: 1, state: "ready" } as const;
  statuses.update(ready);
  const untitled = { fileName: "Untitled-1", uri: { scheme: "untitled" } as Uri };
  const route = routeDocument(untitled, workspace([repo]), fileUri);
  assert.equal(route.useClient, false);
  assert.equal(statuses.describe(route.statusPath, false).text, "$(check) Crystal");
  statuses.update({ ...ready, root: "/repo/lib" });
  const status = statuses.describe(route.statusPath, false);
  assert.equal(status.text, "Crystal · External file");
  assert.equal(status.busy, false);
});

test("non-file and missing documents use the first workspace folder if available", () => {
  const untitled = { fileName: "Untitled-1", uri: { scheme: "untitled" } as Uri };
  for (const file of [untitled, undefined]) {
    const route = routeDocument(file, workspace([app, lib]), fileUri);
    assert.equal(route.folder, app);
    assert.deepEqual(route.statusPath, { workspaceRoot: "/app" });
    assert.equal(route.useClient, false);
    assert.equal(routeDocument(file, workspace(undefined), fileUri).folder, undefined);
  }
});
