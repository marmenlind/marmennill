import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { resolve } from "node:path";
import test from "node:test";

const root = resolve(__dirname, "../..");

test("package.json bundles Crystal, ECR and Markdown-fence TextMate grammars", () => {
  const pkg = JSON.parse(readFileSync(resolve(root, "package.json"), "utf8"));
  const languages = new Map<string, { extensions?: string[]; configuration?: string }>(
    pkg.contributes.languages.map((lang: { id: string; extensions?: string[]; configuration?: string }) => [lang.id, lang]),
  );
  assert.deepEqual(languages.get("crystal")?.extensions, [".cr"]);
  assert.deepEqual(languages.get("ecr")?.extensions, [".ecr"]);
  for (const lang of languages.values()) {
    assert.ok(lang.configuration && existsSync(resolve(root, lang.configuration)));
  }

  const grammars = new Map<string, { language?: string; path: string; injectTo?: string[] }>(
    pkg.contributes.grammars.map((g: { scopeName: string; language?: string; path: string; injectTo?: string[] }) => [g.scopeName, g]),
  );
  assert.equal(grammars.get("source.crystal")?.language, "crystal");
  assert.equal(grammars.get("text.ecr")?.language, "ecr");
  assert.deepEqual(grammars.get("markdown.crystal.codeblock")?.injectTo, ["text.html.markdown"]);
  assert.equal(grammars.get("markdown.crystal.codeblock")?.language, undefined);
  for (const [scope, grammar] of grammars) {
    const parsed = JSON.parse(readFileSync(resolve(root, grammar.path), "utf8"));
    assert.equal(parsed.scopeName, scope);
  }
  assert.ok(existsSync(resolve(root, "THIRD_PARTY_NOTICES.md")));
});

test("language-configuration covers Crystal identifiers, indentation and macro pairs", () => {
  const cfg = JSON.parse(readFileSync(resolve(root, "language-configuration.json"), "utf8"));
  const word = new RegExp(cfg.wordPattern, "g");
  assert.deepEqual("@ivar @@cvar empty? save! String? Foo::Bar".match(word), [
    "@ivar", "@@cvar", "empty?", "save!", "String", "Foo", "Bar",
  ]);

  const inc = new RegExp(cfg.indentationRules.increaseIndentPattern);
  const dec = new RegExp(cfg.indentationRules.decreaseIndentPattern);
  for (const line of [
    "def foo", "  private def bar(x)", "abstract class Base", "module M",
    "struct S", "enum E", "lib LibC", "macro gen", "if ok", "unless ok",
    "case x", "while running", "until done", "begin", "items.each do |item|",
    "items.each do # comment", "else", "elsif other", "rescue ex", "ensure",
    "{% if flag?(:linux) %}",
  ]) {
    assert.equal(inc.test(line), true, `expected increaseIndent for: ${line}`);
  }
  for (const line of ["return if ok", "def one_liner; 1; end", "x = 1", "# comment"]) {
    assert.equal(inc.test(line), false, `unexpected increaseIndent for: ${line}`);
  }
  for (const line of ["end", "  else", "elsif x", "rescue", "ensure", "when 1", "{% end %}"]) {
    assert.equal(dec.test(line), true, `expected decreaseIndent for: ${line}`);
  }

  const pairs = cfg.autoClosingPairs.map((p: { open: string; close: string }) => `${p.open}${p.close}`);
  assert.ok(pairs.includes("{{}}"));
  assert.ok(pairs.includes("{%%}"));
});
