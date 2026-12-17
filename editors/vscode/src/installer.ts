import { execFile } from "node:child_process";
import { createWriteStream } from "node:fs";
import { chmod, lstat, mkdir, mkdtemp, rename, rm } from "node:fs/promises";
import { join } from "node:path";
import { pipeline } from "node:stream/promises";
import { promisify } from "node:util";

const run = promisify(execFile);
const releases = "https://github.com/marmenlind/marmennill/releases";

export function releaseAsset(platform: string, arch: string) {
  switch (`${platform}/${arch}`) {
    case "linux/x64":
      return { archive: "marmennill-x86_64-unknown-linux-musl.tar.gz", binary: "marmennill" };
    case "darwin/arm64":
      return { archive: "marmennill-arm64-apple-darwin.tar.gz", binary: "marmennill" };
    case "win32/x64":
      return { archive: "marmennill-x86_64-pc-windows-msvc.zip", binary: "marmennill.exe" };
    default:
      throw new Error(`No Marmennill binary for ${platform}/${arch}. Clone https://github.com/marmenlind/marmennill, run "shards install" and "shards build marmennill --release", then set marmennill.server.path to the built executable.`);
  }
}

// Keep concurrent restarts and Doctor invocations on the same download.
let pending: Promise<string> | undefined;
export function install(storage: string, version: string, log: (line: string) => void) {
  return pending ??= download(storage, version, log).finally(() => { pending = undefined; });
}

async function download(storage: string, version: string, log: (line: string) => void) {
  const { archive, binary } = releaseAsset(process.platform, process.arch);
  const dir = join(storage, version, `${process.platform}-${process.arch}`);
  const destination = join(dir, binary);
  if ((await lstat(destination).catch(() => undefined))?.isFile()) return destination;

  const url = `${releases}/download/v${version}/${archive}`;
  log(`Downloading ${url}`);
  await mkdir(dir, { recursive: true });
  const temp = await mkdtemp(join(dir, "download-"));
  try {
    const response = await fetch(url, { signal: AbortSignal.timeout(120_000) });
    if (!response.ok || !response.body) throw new Error(`HTTP ${response.status} for ${url}`);
    const file = join(temp, archive);
    await pipeline(response.body, createWriteStream(file));

    // Windows ships bsdtar with ZIP support. Extract only the expected member.
    const windows = process.platform === "win32";
    const tar = windows ? join(process.env.SystemRoot!, "System32", "tar.exe") : "tar";
    await run(tar, [windows ? "-xf" : "-xzf", file, binary], { cwd: temp });
    const path = join(temp, binary);
    if (!(await lstat(path)).isFile()) throw new Error("Expected a regular executable");
    if (!windows) await chmod(path, 0o755);
    const { stdout } = await run(path, ["--version"], { timeout: 10_000 });
    if (stdout.trim().split(/[+\s]/)[0] !== version) {
      throw new Error(`Expected Marmennill ${version}, got ${stdout.trim()}`);
    }
    await rename(path, destination);
    return destination;
  } catch (error) {
    throw new Error(`Marmennill installation failed. Install manually from ${releases} and set marmennill.server.path. ${error}`);
  } finally {
    await rm(temp, { recursive: true, force: true });
  }
}
