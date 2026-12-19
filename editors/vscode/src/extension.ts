import { execFile } from "node:child_process";
import { basename, dirname } from "node:path";
import * as vscode from "vscode";
import {
  CloseAction, ErrorAction, InitializeParams, LanguageClient, RevealOutputChannelOn, State,
} from "vscode-languageclient/node";
import { DevboxMode, resolveBinary, resolveCommand } from "./commandResolver";
import { initializationOptions } from "./settings";
import { install } from "./installer";
import { createStatusItem, ProjectStatus, ProjectStatuses } from "./status";
import { InlayHintsCache } from "./inlayHintsCache";

class MarmennillClient extends LanguageClient {
  protected override fillInitializeParams(params: InitializeParams) {
    super.fillInitializeParams(params);
    // We already supply these watchers via synchronize.fileEvents.
    const watchers = params.capabilities.workspace?.didChangeWatchedFiles;
    if (watchers) watchers.dynamicRegistration = false;
  }
}

function folderFor(doc?: vscode.TextDocument): vscode.WorkspaceFolder | undefined {
  if (!doc || doc.uri.scheme !== "file") return vscode.workspace.workspaceFolders?.[0];
  const directory = dirname(doc.fileName);
  return vscode.workspace.getWorkspaceFolder(doc.uri)
    ?? { uri: vscode.Uri.file(directory), name: basename(directory), index: 0 };
}

type Session = { statuses: ProjectStatuses; client?: LanguageClient; disposables: vscode.Disposable[] };
let shutdown: (() => Promise<void>) | undefined;

export function activate(context: vscode.ExtensionContext) {
  const output = vscode.window.createOutputChannel("Marmennill", { log: true });
  const sessions = new Map<string, Session>();
  const active = () => folderFor(vscode.window.activeTextEditor?.document);
  const status = createStatusItem(vscode, () => sessions.get(active()?.uri.fsPath ?? "")?.statuses);
  const version = context.extension.packageJSON.version as string;

  async function command(root: string, config: vscode.WorkspaceConfiguration, args: string[]) {
    const download = () => install(context.globalStorageUri.fsPath, version, line => output.info(line));
    const binary = await resolveBinary(root, config.get("server.path", ""),
      config.get("server.autoDownload", true) ? download : undefined);
    return resolveCommand(root, binary, args, config.get<DevboxMode>("devbox.mode", "auto"));
  }

  function report(error: unknown) {
    const message = error instanceof Error ? error.message : String(error);
    output.error(message);
    void vscode.window.showErrorMessage(`Marmennill: ${message}`);
  }

  async function start(folder: vscode.WorkspaceFolder) {
    const root = folder.uri.fsPath;
    if (sessions.has(root)) return;
    const statuses = new ProjectStatuses();
    const session: Session = { statuses, disposables: [] };
    sessions.set(root, session);
    status.render();
    try {
      const config = vscode.workspace.getConfiguration("marmennill", folder.uri);
      const args = ["--stdio", "--log-level", config.get("logLevel", "info")];
      const logFile = config.get<string>("logFile");
      if (logFile) args.push("--log-file", logFile);
      const server = await command(root, config, args);
      output.info(`Starting in ${root} with ${server.command}`);
      const fileEvents = ["**/*.cr", "**/shard.yml", "**/shard.lock", "**/.marmennill.yml"].map(
        glob => vscode.workspace.createFileSystemWatcher(new vscode.RelativePattern(folder, glob)),
      );
      session.disposables.push(...fileEvents);
      const inlayCache = new InlayHintsCache<vscode.InlayHint>((hint, line, character) => {
        const copy = new vscode.InlayHint(new vscode.Position(line, character), hint.label, hint.kind);
        copy.paddingLeft = hint.paddingLeft;
        copy.paddingRight = hint.paddingRight;
        copy.tooltip = hint.tooltip;
        copy.textEdits = hint.textEdits;
        return copy;
      });
      const client: LanguageClient = new MarmennillClient("marmennill", "Marmennill", {
        ...server, options: { cwd: root },
      }, {
        workspaceFolder: folder,
        documentSelector: [{
          scheme: "file", language: "crystal", pattern: { baseUri: folder.uri.toString(), pattern: "**/*.cr" },
        }],
        outputChannel: output,
        revealOutputChannelOn: RevealOutputChannelOn.Never,
        initializationOptions: initializationOptions(config),
        synchronize: { fileEvents },
        middleware: {
          provideInlayHints: async (document, viewPort, token, next) => {
            const version = document.version;
            const hints = await next(document, viewPort, token);
            if (token.isCancellationRequested || document.version !== version) return hints;
            const hasError = document.isDirty &&
              (client.diagnostics?.get(document.uri) ?? []).some(d => d.severity === vscode.DiagnosticSeverity.Error);
            return inlayCache.reconcile(document.uri.toString(), viewPort, hints, hasError);
          },
        },
        errorHandler: {
          error: () => ({ action: ErrorAction.Continue, handled: true }),
          closed: () => ({ action: CloseAction.DoNotRestart, handled: true }),
        },
      });
      session.client = client;
      session.disposables.push(
        { dispose: () => inlayCache.clear() },
        vscode.workspace.onDidChangeTextDocument(event => {
          if (event.document.languageId === "crystal") {
            inlayCache.applyChanges(event.document.uri.toString(), event.contentChanges);
          }
        }),
        vscode.workspace.onDidCloseTextDocument(doc => inlayCache.delete(doc.uri.toString())),
        client.onNotification("marmennill/projectStatus", (event: ProjectStatus) => {
          statuses.update(event);
          status.render();
        }),
        client.onDidChangeState(({ newState }) => {
          if (newState === State.Starting) statuses.transition("starting");
          else if (newState === State.Running) statuses.transition("running");
          else statuses.transition("crashed");
          status.render();
        }),
      );
      await client.start();
    } catch (error) {
      statuses.transition("crashed");
      status.render();
      report(error);
    }
  }

  async function stopAll() {
    const stopping = Array.from(sessions.values());
    sessions.clear();
    status.render();
    await Promise.all(stopping.map(async ({ client, statuses, disposables }) => {
      statuses.transition("stopped");
      disposables.forEach(item => item.dispose());
      if (client?.needsStop()) await client.dispose().catch(error => output.error(String(error)));
    }));
  }

  // Serialize startup and teardown even when settings change during a download.
  let pending = Promise.resolve();
  function enqueue(task: () => Promise<void>) {
    return pending = pending.then(task).catch(report);
  }
  shutdown = () => enqueue(stopAll);

  function open(doc: vscode.TextDocument) {
    if (doc.languageId !== "crystal" || doc.uri.scheme !== "file") return;
    const folder = folderFor(doc)!;
    return enqueue(() => start(folder));
  }

  function restart() {
    enqueue(stopAll);
    for (const doc of vscode.workspace.textDocuments) open(doc);
    return pending;
  }

  async function doctor() {
    output.show(true);
    const folder = active();
    const root = folder?.uri.fsPath ?? process.cwd();
    try {
      const config = vscode.workspace.getConfiguration("marmennill", folder?.uri);
      const cmd = await command(root, config, ["--doctor", root]);
      await new Promise<void>(resolve => {
        execFile(cmd.command, cmd.args, { cwd: root }, (error, stdout, stderr) => {
          output.append(stdout + stderr);
          if (error) output.error(error.message);
          resolve();
        });
      });
    } catch (error) {
      output.error(String(error));
    }
  }

  const actions = [
    { label: "Marmennill: Restart Language Server", command: "marmennill.restartServer", run: restart },
    { label: "Marmennill: Show Server Logs", command: "marmennill.openLogs", run: () => output.show(true) },
    { label: "Marmennill: Run Environment Doctor", command: "marmennill.runDoctor", run: doctor },
  ];
  context.subscriptions.push(
    output, status,
    ...actions.map(action => vscode.commands.registerCommand(action.command, action.run)),
    vscode.commands.registerCommand("marmennill.showMenu", async () => {
      const choice = await vscode.window.showQuickPick(actions, { title: "Marmennill" });
      return choice?.run();
    }),
    vscode.workspace.onDidOpenTextDocument(open),
    vscode.workspace.onDidChangeWorkspaceFolders(restart),
    vscode.workspace.onDidChangeConfiguration(event => {
      if (event.affectsConfiguration("marmennill")) return restart();
    }),
  );
  for (const doc of vscode.workspace.textDocuments) open(doc);
}

export function deactivate() {
  return shutdown?.();
}
