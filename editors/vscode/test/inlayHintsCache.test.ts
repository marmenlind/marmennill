import assert from "node:assert/strict";
import test from "node:test";
import { InlayHintsCache } from "../src/inlayHintsCache";

type FakeHint = { position: { line: number; character: number }; label: string };

const hint = (line: number, character: number, label: string): FakeHint => ({
  position: { line, character },
  label,
});

const span = (sl: number, sc: number, el: number, ec: number) => ({
  start: { line: sl, character: sc },
  end: { line: el, character: ec },
});

function makeCache() {
  return new InlayHintsCache<FakeHint>((item, line, character) => ({
    position: { line, character },
    label: item.label,
  }));
}

test("retains shifted hints on empty reply when retainOnEmpty is true", () => {
  const cache = makeCache();
  const uri = "file:///app/src/main.cr";
  const view = span(0, 0, 20, 0);
  cache.reconcile(uri, view, [hint(1, 3, ": Int32"), hint(5, 5, ": String")], false);

  cache.applyChanges(uri, [{ range: span(3, 0, 3, 0), text: "\n\n" }]);
  const retained = cache.reconcile(uri, view, [], true);
  assert.deepEqual(retained, [hint(1, 3, ": Int32"), hint(7, 5, ": String")]);
});

test("drops hints on edited lines while preserving earlier hints on the same line", () => {
  const cache = makeCache();
  const uri = "file:///app/src/main.cr";
  const view = span(0, 0, 10, 0);
  cache.reconcile(uri, view, [hint(2, 1, ": Int32"), hint(2, 12, "count:")], false);

  cache.applyChanges(uri, [{ range: span(2, 10, 2, 10), text: "x" }]);
  const retained = cache.reconcile(uri, view, [], true);
  assert.deepEqual(retained, [hint(2, 1, ": Int32")]);
});

test("clears cached hints on empty reply when document has no error", () => {
  const cache = makeCache();
  const uri = "file:///app/src/main.cr";
  const view = span(0, 0, 10, 0);
  cache.reconcile(uri, view, [hint(1, 3, ": Int32")], false);

  assert.deepEqual(cache.reconcile(uri, view, [], false), []);
  assert.deepEqual(cache.reconcile(uri, view, [], true), []);
});
