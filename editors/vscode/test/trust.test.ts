import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { Module } from "node:module";
import { resolve } from "node:path";
import test from "node:test";
import type * as vscode from "vscode";
import { launchSettings } from "../src/settings";

const globalSettings: Record<string, unknown> = {
  "server.path": process.execPath, logFile: resolve("user.log"), "devbox.mode": "always",
};
const overrides: Record<string, unknown> = {
  "server.path": "./fake", logFile: "./fake.log", "devbox.mode": "always",
  flags: ["unsafe"], main: "fake.cr", target: "fake",
};
const config = {
  get: (name: string, fallback: unknown) => overrides[name] ?? globalSettings[name] ?? fallback,
  inspect: (name: string) => ({ globalValue: globalSettings[name], workspaceFolderValue: overrides[name] }),
} as vscode.WorkspaceConfiguration;

test("Restricted Mode locks execution settings and excludes folder overrides", () => {
  const pkg = JSON.parse(readFileSync(resolve(__dirname, "../../package.json"), "utf8"));
  const trust = pkg.capabilities.untrustedWorkspaces;
  assert.equal(trust.supported, "limited");
  assert.match(trust.description, /trust/i);
  for (const key of Object.keys(overrides)) assert.ok(trust.restrictedConfigurations.includes("marmennill." + key));
  for (const key of ["server.path", "logFile"]) {
    assert.equal(pkg.contributes.configuration.properties["marmennill." + key].scope, "machine");
  }
  const settings = launchSettings(config, false);
  assert.equal(settings.binary, process.execPath);
  assert.equal(settings.devbox, "never");
  assert.deepEqual(settings.args, ["--stdio", "--log-level", "info", "--log-file", globalSettings.logFile, "--no-compile"]);
  assert.deepEqual(settings.initializationOptions.marmennill, { projectStatus: true, compile: false });
  const trusted = launchSettings(config, true);
  assert.equal(trusted.devbox, "always");
  assert.ok(!trusted.args.includes("--no-compile"));
  assert.deepEqual(trusted.initializationOptions.marmennill, {
    projectStatus: true, flags: ["unsafe"], main: "fake.cr", target: "fake",
  });
});

test("granting workspace trust disposes the restricted client and restarts the same folder", async t => {
  const folder = { uri: { fsPath: "/app" } };
  const doc = { fileName: "/app/main.cr", uri: { scheme: "file" }, languageId: "crystal", isDirty: true };
  const item = {} as vscode.LanguageStatusItem;
  const disposable = { dispose() {} };
  const listen = () => disposable;
  const actions = new Map<string, () => Promise<void>>();
  const commands: string[][] = [];
  const events: string[] = [];
  let grant!: () => Promise<void>;
  let started!: () => void;
  const startup = new Promise<void>(resolve => { started = resolve; });
  const workspace = {
    isTrusted: false, textDocuments: [doc], workspaceFolders: [folder], getWorkspaceFolder: () => folder,
    getConfiguration: () => ({
      ...config, get: (name: string, fallback: unknown) => name === "devbox.mode" && workspace.isTrusted ? "never"
        : globalSettings[name] ?? overrides[name] ?? fallback,
    }),
    onDidGrantWorkspaceTrust: (callback: typeof grant) => { grant = callback; return disposable; },
    onDidOpenTextDocument: listen, onDidChangeTextDocument: listen, onDidCloseTextDocument: listen,
    onDidSaveTextDocument: listen, onDidChangeWorkspaceFolders: listen, onDidChangeConfiguration: listen,
    createFileSystemWatcher: listen,
  };
  const host = {
    workspace, Uri: {}, RelativePattern: class {}, Disposable: { from: listen },
    languages: { createLanguageStatusItem: () => item }, LanguageStatusSeverity: { Information: 0 },
    commands: { registerCommand: (id: string, action: () => Promise<void>) => actions.set(id, action) },
    window: {
      activeTextEditor: { document: doc }, onDidChangeActiveTextEditor: listen,
      createOutputChannel: () => ({ info() {}, show() {}, append() {}, error: assert.fail }),
    },
  };
  class Client {
    constructor(_id: string, _name: string, server: { command: string; args: string[] }) {
      assert.equal(server.command, process.execPath);
      commands.push(server.args);
    }
    onNotification = listen;
    onDidChangeState = listen;
    needsStop = () => true;
    async start() { events.push("start"); started(); }
    async dispose() { events.push("dispose"); }
  }
  const original = Module.prototype.require;
  const doctor: string[][] = [];
  t.mock.method(Module.prototype, "require", function (this: Module, id: string) {
    if (id === "vscode") return host;
    if (id === "vscode-languageclient/node") return { LanguageClient: Client, RevealOutputChannelOn: {} };
    if (id === "node:child_process") return {
      execFile: (binary: string, args: string[], _options: unknown, done: Function) => {
        doctor.push([binary, ...args]);
        done(null, "", "");
      },
    };
    return original.call(this, id);
  });
  const extension: typeof import("../src/extension") = require("../src/extension");
  extension.activate({ subscriptions: [], extension: { packageJSON: { version: "1" } } } as unknown as vscode.ExtensionContext);
  await startup;
  assert.ok(commands[0].includes("--no-compile"));
  assert.match(item.text, /Restricted/);
  assert.match(item.detail ?? "", /Trust/);
  assert.equal(item.busy, false);
  assert.equal(item.command?.command, "workbench.trust.manage");
  await actions.get("marmennill.runDoctor")!();
  assert.deepEqual(doctor, [[process.execPath, "--doctor", "/app", "--no-compile"]]);
  workspace.isTrusted = true;
  await grant();
  assert.deepEqual(events, ["start", "dispose", "start"]);
  assert.ok(!commands[1].includes("--no-compile"));
  assert.equal(item.command?.command, "marmennill.showMenu");
  assert.equal(item.text, "Crystal · Starting");
  await extension.deactivate();
});
