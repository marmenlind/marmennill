import assert from "node:assert/strict";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { resolveBinary, resolveCommand } from "../src/commandResolver";

test("Devbox auto needs the manifest, missing host Crystal and available Devbox", async t => {
  const root = await mkdtemp(join(tmpdir(), "crystal project "));
  t.after(() => rm(root, { force: true, recursive: true }));
  const binary = "/custom bin/marmennill";
  const args = ["--doctor", root];
  const direct = { command: binary, args };
  const wrapped = { command: "/bin/devbox", args: ["run", "--", binary, ...args] };
  const devbox = async (name: string) => name === "devbox" ? "/bin/devbox" : undefined;
  assert.deepEqual(await resolveCommand(root, binary, args, "auto", devbox), direct);
  assert.deepEqual(await resolveCommand(root, binary, args, "always", devbox), wrapped);
  await writeFile(join(root, "devbox.json"), "{}");
  assert.deepEqual(await resolveCommand(root, binary, args, "auto", devbox), wrapped);
  assert.deepEqual(await resolveCommand(root, binary, args, "auto", async name => name), direct);
  assert.deepEqual(await resolveCommand(root, binary, args, "auto", async () => undefined), direct);
  assert.deepEqual(await resolveCommand(root, binary, args, "never", devbox), direct);
  await assert.rejects(resolveCommand(root, binary, args, "always", async () => undefined), /devbox/);
});

test("an explicit binary wins, including errors", async () => {
  const download = async () => assert.fail("unexpected download");
  assert.equal(await resolveBinary(".", process.execPath, download), process.execPath);
  await assert.rejects(resolveBinary(".", "./missing/marmennill", download), /server.path/);
});
