import assert from "node:assert/strict";
import test from "node:test";
import { createStatusItem, ProjectStatus, ProjectStatuses } from "../src/status";

const ready: ProjectStatus = {
  root: "/app", seq: 10, dirtyDocs: 0, activeCompiles: 0, epoch: 5, state: "ready",
};
const file = "/app/main.cr";

test("only an idle, clean project with a live server reports up to date", () => {
  const statuses = new ProjectStatuses();
  const status = (dirty = false) => statuses.describe(file, dirty);
  assert.equal(status().busy, true);
  statuses.transition("running");
  statuses.update(ready);
  assert.deepEqual(status(), {
    text: "$(check) Crystal", detail: "Language server running · Full compiler checks up to date",
    busy: false, severity: "Information",
  });
  assert.deepEqual(status(true), {
    text: "Crystal · Modified", detail: "Live diagnostics active · Full compiler checks pending save",
    busy: false, severity: "Information",
  });
  statuses.update({ ...ready, seq: 11, dirtyDocs: 1 });
  assert.equal(status().text, "Crystal · Modified");
  statuses.update({ ...ready, seq: 12, state: "analyzing", activeCompiles: 1 });
  assert.equal(status(true).text, "Crystal · Analyzing");
  assert.equal(status(true).busy, true);
  statuses.update({ ...ready, seq: 13, state: "modified" });
  assert.equal(status().text, "Crystal · Modified");
  statuses.update({ ...ready, seq: 14, state: "limited" });
  assert.equal(status().severity, "Warning");
  assert.equal(status().busy, false);
  statuses.update({ ...ready, seq: 15, state: "warm_stale" });
  assert.equal(status().text, "Crystal · Starting");
  assert.match(status().detail, /Refreshing macro inputs/);
  assert.equal(status().busy, true);
});

test("sequence numbers are per root and nested folders match on path boundaries", () => {
  const statuses = new ProjectStatuses();
  statuses.transition("running");
  statuses.update(ready);
  statuses.update({ ...ready, seq: 9, state: "limited" });
  statuses.update({ ...ready, root: "/app/api", seq: 1, state: "modified" });
  assert.equal(statuses.describe("/app/api/a.cr", false).text, "Crystal · Modified");
  assert.equal(statuses.describe("/app/api_test/a.cr", false).text, "$(check) Crystal");
  assert.equal(statuses.describe(file, false).text, "$(check) Crystal");
});

test("a stopped or crashed client cannot retain ready or suppress a new session", () => {
  const statuses = new ProjectStatuses();
  statuses.transition("running");
  statuses.update(ready);
  statuses.transition("crashed");
  assert.equal(statuses.describe(file, true).severity, "Error");
  statuses.transition("stopped");
  statuses.update(ready);
  assert.equal(statuses.describe(file, false).text, "Crystal · Stopped");
  statuses.transition("starting");
  statuses.transition("running");
  assert.equal(statuses.describe(file, false).text, "Crystal · Starting");
  statuses.update({ ...ready, seq: 1, state: "limited" });
  assert.equal(statuses.describe(file, false).text, "Crystal · Limited");
});

test("the native item follows unsaved documents even outside the active tab", () => {
  const statuses = new ProjectStatuses();
  statuses.transition("running");
  statuses.update(ready);
  const item = {} as import("vscode").LanguageStatusItem;
  const docs = [{ fileName: "other.cr", isDirty: false }, { fileName: "notes.txt", isDirty: true }];
  let refresh = () => {};
  const listen = (callback: () => void) => { refresh = callback; };
  const host = {
    languages: { createLanguageStatusItem: () => item },
    window: { activeTextEditor: { document: { fileName: file } }, onDidChangeActiveTextEditor: listen },
    workspace: {
      textDocuments: docs, onDidOpenTextDocument: listen, onDidChangeTextDocument: listen,
      onDidSaveTextDocument: listen, onDidCloseTextDocument: listen,
    },
    LanguageStatusSeverity: { Information: 0, Warning: 1, Error: 2 },
    Disposable: { from: () => ({ dispose() {} }) },
  } as unknown as typeof import("vscode");
  const status = createStatusItem(host, () => statuses);
  status.render();
  assert.equal(item.command?.command, "marmennill.showMenu");
  assert.equal(item.text, "$(check) Crystal");
  docs[0].isDirty = true;
  refresh();
  assert.equal(item.text, "Crystal · Modified");
  statuses.transition("crashed");
  status.render();
  assert.equal(item.severity, 2);
  assert.equal(item.busy, false);
  status.dispose();
});

test("failed analysis remains visible through edits until recovery", () => {
  const statuses = new ProjectStatuses();
  statuses.transition("running");
  const lastFailure = {
    code: "snapshot_too_large", stage: "worker_encode", message: "Snapshot exceeds limit.",
    observedBytes: 123, allowedBytes: 100, limitSource: "editor" as const, action: "Raise the limit.",
  };
  statuses.update({ ...ready, lastFailure, dirtyDocs: 1, state: "modified" });
  const result = statuses.describe(file, true);
  assert.equal(result.busy, false);
  assert.equal(result.severity, "Warning");
  assert.match(result.detail, /Snapshot exceeds limit/);
  assert.doesNotMatch(result.detail, /missing target/);
  statuses.update({ ...ready, lastFailure, seq: 11, activeCompiles: 1 });
  assert.equal(statuses.describe(file, true).busy, true);
  statuses.update({ ...ready, seq: 12, lastFailure: null });
  assert.equal(statuses.describe(file, false).severity, "Information");
});

test("save failures warn without downgrading compiler readiness", () => {
  const statuses = new ProjectStatuses();
  statuses.transition("running");
  for (const status of ["oversize", "io_error"] as const) {
    statuses.update({ ...ready, cacheSave: {
      status, message: "Cannot save", path: null, allowedBytes: null, observedBytes: null,
    } });
    const result = statuses.describe(file, false);
    assert.equal(result.text, "$(check) Crystal");
    assert.equal(result.severity, "Warning");
    assert.match(result.detail, /Cannot save/);
  }
});
