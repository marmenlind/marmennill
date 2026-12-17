import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtemp, readdir, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import test from "node:test";
import { install, releaseAsset } from "../src/installer";

test("exact release archives and executable names", () => {
  assert.deepEqual(releaseAsset("linux", "x64"), {
    archive: "marmennill-x86_64-unknown-linux-musl.tar.gz", binary: "marmennill",
  });
  assert.deepEqual(releaseAsset("darwin", "arm64"), {
    archive: "marmennill-arm64-apple-darwin.tar.gz", binary: "marmennill",
  });
  assert.deepEqual(releaseAsset("win32", "x64"), {
    archive: "marmennill-x86_64-pc-windows-msvc.zip", binary: "marmennill.exe",
  });
});

test("unsupported architectures include a source build and path override", () => {
  for (const [platform, arch] of [["linux", "arm64"], ["darwin", "x64"]]) {
    assert.throws(() => releaseAsset(platform, arch), /shards build marmennill.*marmennill.server.path/);
  }
});

const unixRelease = (process.platform === "linux" && process.arch === "x64")
  || (process.platform === "darwin" && process.arch === "arm64");

test("download, verify and cache only a matching executable", { skip: !unixRelease }, async t => {
  const storage = await mkdtemp(join(tmpdir(), "marmennill storage "));
  t.after(() => rm(storage, { force: true, recursive: true }));
  await writeFile(join(storage, "marmennill"), '#!/bin/sh\necho "0.21.0+build"\n');
  const tarball = execFileSync("tar", ["-czf", "-", "-C", storage, "marmennill"]);
  const { archive } = releaseAsset(process.platform, process.arch);
  const fetchRelease = t.mock.method(globalThis, "fetch", async (url: string) => {
    assert.equal(url, `https://github.com/marmenlind/marmennill/releases/download/v0.21.0/${archive}`);
    return new Response(tarball);
  });
  const resolve = () => install(storage, "0.21.0", () => {});
  const [path, second] = await Promise.all([resolve(), resolve()]);
  assert.equal(second, path);
  assert.equal(await resolve(), path);
  assert.equal(fetchRelease.mock.callCount(), 1);
  assert.equal(execFileSync(path, ["--version"], { encoding: "utf8" }).trim(), "0.21.0+build");
  assert.deepEqual(await readdir(dirname(path)), ["marmennill"]);

  await rm(path);
  const broken = Buffer.from("invalid tar");
  fetchRelease.mock.mockImplementation(async () => new Response(broken));
  await assert.rejects(resolve(), /installation failed/);
  assert.deepEqual(await readdir(dirname(path)), []);
});
