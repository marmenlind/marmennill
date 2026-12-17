import assert from "node:assert/strict";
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
