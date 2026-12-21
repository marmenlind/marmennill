import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import test from "node:test";
import type { WorkspaceConfiguration } from "vscode";
import { initializationOptions } from "../src/settings";

test("inherit project defaults and allow an explicit empty flag list", () => {
  const config = (values: Record<string, unknown>) => ({
    get: (name: string) => values[name] ?? "",
    inspect: (name: string) => ({ defaultValue: [], workspaceValue: values[name] }),
  }) as WorkspaceConfiguration;
  const defaults = initializationOptions(config({}));
  assert.deepEqual(JSON.parse(JSON.stringify(defaults)), {
    projectStatus: true, marmennill: { projectStatus: true },
  });
  const settings = { flags: [], main: "src/app.cr", target: "app" };
  assert.deepEqual(initializationOptions(config(settings)).marmennill, { projectStatus: true, ...settings });
});

test("only explicit snapshot limits are sent, with folder settings first", () => {
  function options(values: Record<string, number>) {
    const config = {
      get: () => undefined,
      inspect: (name: string) => name === "maxSnapshotMB" ? values : undefined,
    } as unknown as WorkspaceConfiguration;
    return initializationOptions(config).marmennill;
  }
  assert.equal("maxSnapshotMB" in options({ defaultValue: 256 }), false);
  assert.equal(options({ globalValue: 42 }).maxSnapshotMB, 42);
  assert.equal(options({ globalValue: 42, workspaceValue: 60 }).maxSnapshotMB, 60);
  assert.equal(options({ globalValue: 42, workspaceValue: 60, workspaceFolderValue: 1 }).maxSnapshotMB, 1);
});

test("package.json contributes marmennill.maxSnapshotMB without a client default", () => {
  const pkg = JSON.parse(readFileSync(resolve(__dirname, "../../package.json"), "utf8"));
  const prop = pkg.contributes.configuration.properties["marmennill.maxSnapshotMB"];
  assert.equal(prop.type, "integer");
  assert.equal(prop.minimum, 1);
  assert.equal(prop.maximum, 512);
  assert.equal(prop.scope, "resource");
  assert.equal("default" in prop, false);
  assert.match(String(prop.description), /256/);
});

test("package.json keeps remote workspace placement and machine-scoped host paths", () => {
  const pkg = JSON.parse(readFileSync(resolve(__dirname, "../../package.json"), "utf8"));
  const props = pkg.contributes.configuration.properties;
  assert.deepEqual(pkg.extensionKind, ["workspace"]);
  assert.equal(props["marmennill.server.path"].scope, "machine-overridable");
  assert.equal(props["marmennill.server.autoDownload"].scope, "machine");
  assert.equal(props["marmennill.logFile"].scope, "machine-overridable");
});
