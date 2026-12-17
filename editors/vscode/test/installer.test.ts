import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtemp, readdir, readFile, rm, writeFile } from "node:fs/promises";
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


const supportedRelease = (process.platform === "linux" && process.arch === "x64")
  || (process.platform === "darwin" && process.arch === "arm64")
  || (process.platform === "win32" && process.arch === "x64");

test("download, verify and cache only a matching executable", { skip: !supportedRelease }, async t => {
  const storage = await mkdtemp(join(tmpdir(), "marmennill storage "));
  t.after(() => rm(storage, { force: true, recursive: true }));
  const buildDir = await mkdtemp(join(tmpdir(), "marmennill archive "));
  t.after(() => rm(buildDir, { force: true, recursive: true }));

  const windows = process.platform === "win32";
  let payload: Buffer;
  let expectedFiles: string[];
  if (windows) {
    const csc = join(process.env.WINDIR!, "Microsoft.NET", "Framework64", "v4.0.30319", "csc.exe");
    await writeFile(join(buildDir, "Companion.cs"), 'public class Companion { public static string Version() { return "0.21.0+build"; } }');
    await writeFile(join(buildDir, "Program.cs"), "class Program { static void Main() { System.Console.WriteLine(Companion.Version()); } }");
    execFileSync(csc, ["/nologo", "/target:library", `/out:${join(buildDir, "companion.dll")}`, join(buildDir, "Companion.cs")]);
    execFileSync(csc, ["/nologo", `/reference:${join(buildDir, "companion.dll")}`, `/out:${join(buildDir, "marmennill.exe")}`, join(buildDir, "Program.cs")]);
    const zipPath = join(buildDir, "release.zip");
    const tar = join(process.env.SystemRoot!, "System32", "tar.exe");
    execFileSync(tar, ["-a", "-cf", zipPath, "-C", buildDir, "marmennill.exe", "companion.dll"]);
    payload = await readFile(zipPath);
    expectedFiles = ["companion.dll", "marmennill.exe"];
  } else {
    await writeFile(join(buildDir, "marmennill"), '#!/bin/sh\necho "0.21.0+build"\n');
    payload = execFileSync("tar", ["-czf", "-", "-C", buildDir, "marmennill"]);
    expectedFiles = ["marmennill"];
  }

  const { archive } = releaseAsset(process.platform, process.arch);
  const fetchRelease = t.mock.method(globalThis, "fetch", async (url: string) => {
    assert.equal(url, `https://github.com/marmenlind/marmennill/releases/download/v0.21.0/${archive}`);
    return new Response(new Uint8Array(payload));
  });
  const resolve = () => install(storage, "0.21.0", () => {});
  const [path, second] = await Promise.all([resolve(), resolve()]);
  assert.equal(second, path);
  assert.equal(await resolve(), path);
  assert.equal(fetchRelease.mock.callCount(), 1);
  assert.equal(execFileSync(path, ["--version"], { encoding: "utf8" }).trim(), "0.21.0+build");
  assert.deepEqual((await readdir(dirname(path))).sort(), expectedFiles);

  for (const name of expectedFiles) await rm(join(dirname(path), name));
  const broken = Buffer.from("invalid archive");
  fetchRelease.mock.mockImplementation(async () => new Response(broken));
  await assert.rejects(resolve(), /installation failed/);
  assert.deepEqual(await readdir(dirname(path)), []);
});
