import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { existsSync } from "node:fs";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { delimiter, join } from "node:path";
import test from "node:test";
import { resolveBinary, resolveCommand } from "../src/commandResolver";
import { launchSettings } from "../src/settings";

test("Restricted Mode skips empty and relative PATH entries when launching marmennill", async t => {
  const cwd = process.cwd();
  const path = process.env.PATH;
  const root = await mkdtemp(join(tmpdir(), "marmennill-path-"));
  t.after(async () => {
    process.chdir(cwd);
    if (path === undefined) delete process.env.PATH;
    else process.env.PATH = path;
    await rm(root, { force: true, recursive: true });
  });
  const repo = join(root, "repo");
  const trusted = join(root, "trusted");
  const name = process.platform === "win32" ? "marmennill.exe" : "marmennill";
  await mkdir(join(repo, "bin"), { recursive: true });
  await mkdir(trusted);
  for (const dir of [repo, join(repo, "bin")]) {
    await writeFile(join(dir, name), "#!/bin/sh\necho unsafe > ran\n", { mode: 0o755 });
  }
  await writeFile(join(trusted, name), "#!/bin/sh\nexit 0\n", { mode: 0o755 });
  process.chdir(repo);
  const config = { inspect: () => undefined } as unknown as import("vscode").WorkspaceConfiguration;
  const settings = launchSettings(config, false);
  process.env.PATH = [".", "", "./bin", trusted].join(delimiter);
  const binary = await resolveBinary(repo, settings.binary);
  const server = await resolveCommand(repo, binary, settings.args, settings.devbox);
  if (process.platform !== "win32") execFileSync(server.command, server.args);
  assert.equal(existsSync(join(repo, "ran")), false);
  assert.equal(server.command, join(trusted, name));
  process.env.PATH = ["", "./bin"].join(delimiter);
  await assert.rejects(resolveBinary(repo, settings.binary), /Install marmennill/);
});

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
