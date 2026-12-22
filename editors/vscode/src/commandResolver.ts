import { constants } from "node:fs";
import { access, stat } from "node:fs/promises";
import { delimiter, isAbsolute, join, resolve } from "node:path";

export type DevboxMode = "auto" | "always" | "never";
export type Command = { command: string; args: string[] };

async function executable(file: string) {
  try {
    await access(file, constants.X_OK);
    return (await stat(file)).isFile();
  } catch {
    return false;
  }
}

async function onPath(name: string) {
  const filename = process.platform === "win32" ? name + ".exe" : name;
  for (const dir of (process.env.PATH ?? "").split(delimiter)) {
    if (!isAbsolute(dir)) continue;
    const candidate = resolve(dir, filename);
    if (await executable(candidate)) return candidate;
  }
}

export async function resolveBinary(root: string, override: string, download?: () => Promise<string>) {
  if (override) {
    const path = resolve(root, override);
    if (await executable(path)) return path;
    throw new Error(`Check marmennill.server.path. No executable at ${path}`);
  }
  const path = await onPath("marmennill");
  if (path) return path;
  if (download) return download();
  throw new Error("Install marmennill on PATH, set marmennill.server.path or enable marmennill.server.autoDownload.");
}

export async function resolveCommand(
  root: string, binary: string, args: string[], mode: DevboxMode, find = onPath,
): Promise<Command> {
  const manifest = join(root, "devbox.json");
  const auto = mode === "auto" && (await stat(manifest).catch(() => undefined))?.isFile();
  if (mode === "always" || (auto && !await find("crystal"))) {
    const devbox = await find("devbox");
    if (devbox) return { command: devbox, args: ["run", "--", binary, ...args] };
    if (mode === "always") throw new Error("Install devbox on PATH or change marmennill.devbox.mode.");
  }
  return { command: binary, args };
}
