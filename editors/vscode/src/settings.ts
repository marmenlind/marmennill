import { isAbsolute } from "node:path";
import type { DevboxMode } from "./commandResolver";
import type * as vscode from "vscode";

export function launchSettings(config: vscode.WorkspaceConfiguration, trusted: boolean) {
  function setting<T>(name: string, fallback: T): T {
    return trusted ? config.get(name, fallback) : config.inspect<T>(name)?.globalValue ?? fallback;
  }

  function path(name: string) {
    const value = setting(name, "");
    return trusted || isAbsolute(value) ? value : "";
  }

  const args = ["--stdio", "--log-level", setting("logLevel", "info")];
  const logFile = path("logFile");
  if (logFile) args.push("--log-file", logFile);
  if (!trusted) args.push("--no-compile");
  return {
    args,
    binary: path("server.path"),
    autoDownload: setting("server.autoDownload", true),
    devbox: trusted ? config.get<DevboxMode>("devbox.mode", "auto") : "never" as const,
    initializationOptions: trusted ? initializationOptions(config) : {
      projectStatus: true, marmennill: { projectStatus: true, compile: false },
    },
  };
}

export function initializationOptions(config: vscode.WorkspaceConfiguration) {
  // The default [] must not clear flags inherited from the project.
  const flags = config.inspect<string[]>("flags");
  const limit = config.inspect<number>("maxSnapshotMB");
  const maxSnapshotMB = limit?.workspaceFolderValue ?? limit?.workspaceValue ?? limit?.globalValue;
  return {
    projectStatus: true,
    marmennill: {
      projectStatus: true,
      ...(maxSnapshotMB === undefined ? {} : { maxSnapshotMB }),
      flags: flags?.workspaceFolderValue ?? flags?.workspaceValue ?? flags?.globalValue,
      main: config.get<string>("main") || undefined,
      target: config.get<string>("target") || undefined,
    },
  };
}
