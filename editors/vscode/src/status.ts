import { posix, win32 } from "node:path";

type LimitSource = "editor" | "env" | ".marmennill.yml" | "shard.yml" | "crystalline" | "default";

interface ByteCounts {
  observedBytes: number | null;
  allowedBytes: number | null;
}

interface CacheStatus extends ByteCounts {
  message: string;
  path: string | null;
}

export interface ProjectStatus {
  root: string;
  seq: number;
  lastFailure?: (ByteCounts & {
    code: string;
    stage: string;
    message: string;
    limitSource: LimitSource | null;
    action: string | null;
  }) | null;
  snapshotBytes?: number | null;
  limitBytes?: number;
  limitSource?: LimitSource;
  bodySeeds?: {
    status: "included" | "capped" | "omitted_size_limit" | "disabled" | "empty";
    eligible: number;
    included: number;
    capped: number;
    skippedSize: number;
    records: number;
    bytes: number;
  } | null;
  cacheLoad?: (CacheStatus & {
    status: "exact" | "warm_stale" | "miss" | "disabled" | "oversize" | "incompatible" | "corrupt" | "io_error";
  }) | null;
  cacheSave?: (CacheStatus & {
    status: "pending" | "saved" | "disabled" | "skipped" | "superseded" | "oversize" | "io_error";
  }) | null;
  activeCompiles: number;
  epoch: number;
  dirtyDocs: number;
  state: "starting" | "analyzing" | "modified" | "warm_stale" | "ready" | "limited" | "restricted";
}

type Lifecycle = "starting" | "running" | "stopped" | "crashed";

function view(text: string, detail: string, busy = false, severity: "Information" | "Warning" | "Error" = "Information") {
  return { text, detail, busy, severity };
}

export const views = {
  restricted: view("Crystal · Restricted", "Trust this workspace to enable compiler checks and macros"),
  external: view("Crystal · External file", "This file is outside the workspace"),
  starting: view("Crystal · Starting", "Live diagnostics active · Restoring project analysis", true),
  warm_stale: view("Crystal · Starting", "Live diagnostics active · Refreshing macro inputs", true),
  analyzing: view("Crystal · Analyzing", "Live diagnostics active · Full compiler checks running", true),
  modified: view("Crystal · Modified", "Live diagnostics active · Full compiler checks pending save"),
  ready: view("$(check) Crystal", "Language server running · Full compiler checks up to date"),
  limited: view("Crystal · Limited", "Live syntax & navigation active · Full compiler checks unavailable (library or missing target)", false, "Warning"),
  stopped: view("Crystal · Stopped", "Language server stopped · Restart to resume diagnostics", false, "Warning"),
  crashed: view("Crystal · Crashed", "Language server unavailable · Check the server logs and restart", false, "Error"),
};

function contains(root: string, file: string) {
  const path = posix.isAbsolute(root) ? posix : win32;
  const relative = path.relative(root, file);
  return relative !== ".." && !relative.startsWith(".." + path.sep) && !path.isAbsolute(relative);
}

export class ProjectStatuses {
  private lifecycle: Lifecycle = "starting";
  private projects = new Map<string, ProjectStatus>();

  transition(state: Lifecycle) {
    this.lifecycle = state;
    if (state !== "running") this.projects.clear();
  }

  update(status: ProjectStatus) {
    if (this.lifecycle === "stopped" || this.lifecycle === "crashed") return;
    const previous = this.projects.get(status.root);
    if (previous && status.seq < previous.seq) return;
    this.projects.set(status.root, status);
  }

  describe(target: string | { workspaceRoot: string }, dirty: boolean) {
    if (this.lifecycle !== "running") return views[this.lifecycle];
    if (this.projects.size === 0) return views.starting;

    const file = typeof target === "string" ? target : target.workspaceRoot;
    // A single workspace can report several nested shards. Use the closest root.
    let project: ProjectStatus | undefined;
    for (const candidate of this.projects.values()) {
      if (project && candidate.root.length <= project.root.length) continue;
      if (candidate.root && !contains(candidate.root, file)) continue;
      project = candidate;
    }
    if (!project && typeof target !== "string") {
      const only = this.projects.size === 1 ? this.projects.values().next().value : undefined;
      if (!only || !contains(target.workspaceRoot, only.root)) return views.external;
      project = only;
    }
    if (!project) return views.starting;
    if (project.state === "restricted") return views.restricted;
    if (project.activeCompiles > 0) return views.analyzing;
    if (project.lastFailure) {
      const { message, action } = project.lastFailure;
      return view("Crystal · Analysis failed", action ? message + " " + action : message, false, "Warning");
    }
    const save = project.cacheSave;
    if (project.state === "ready" && (save?.status === "oversize" || save?.status === "io_error")) {
      return view(views.ready.text, "Snapshot cache warning: " + save.message, false, "Warning");
    }
    if (dirty || project.dirtyDocs > 0) return views.modified;
    return views[project.state];
  }
}

export function createStatusItem(
  vscode: typeof import("vscode"),
  describe: (dirty: boolean) => ReturnType<typeof view> | undefined,
) {
  const item = vscode.languages.createLanguageStatusItem("marmennill.status", { language: "crystal" });
  item.name = "Marmennill";

  function render() {
    const dirty = vscode.workspace.textDocuments.some(doc => doc.isDirty && doc.fileName.endsWith(".cr"));
    const status = describe(dirty) ?? views.stopped;
    item.command = status === views.restricted
      ? { command: "workbench.trust.manage", title: "Manage Workspace Trust" }
      : { command: "marmennill.showMenu", title: "Marmennill actions" };
    item.text = status.text;
    item.detail = status.detail;
    item.busy = status.busy;
    item.severity = vscode.LanguageStatusSeverity[status.severity];
  }

  const events = vscode.Disposable.from(
    item,
    vscode.window.onDidChangeActiveTextEditor(render),
    vscode.workspace.onDidOpenTextDocument(render),
    vscode.workspace.onDidChangeTextDocument(render),
    vscode.workspace.onDidSaveTextDocument(render),
    vscode.workspace.onDidCloseTextDocument(render),
  );
  return { render, dispose: () => events.dispose() };
}
