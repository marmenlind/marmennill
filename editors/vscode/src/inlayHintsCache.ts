export interface Point {
  readonly line: number;
  readonly character: number;
}

export interface Span {
  readonly start: Point;
  readonly end: Point;
}

export interface TextChange {
  readonly range: Span;
  readonly text: string;
}

export interface HintLike {
  readonly position: Point;
}

function inSpan(position: Point, range: Span): boolean {
  if (position.line < range.start.line || position.line > range.end.line) return false;
  if (position.line === range.start.line && position.character < range.start.character) return false;
  if (position.line === range.end.line && position.character > range.end.character) return false;
  return true;
}

// Retains the last valid inlay hints while an unsaved document has a temporary
// parse error so mid-keystroke edits do not flash all hints out and back in.
// Marmennill's server intentionally returns [] on syntax errors.
export class InlayHintsCache<T extends HintLike> {
  private readonly entries = new Map<string, T[]>();

  constructor(private readonly shift: (hint: T, line: number, character: number) => T) {}

  applyChanges(uri: string, changes: readonly TextChange[]): void {
    let hints = this.entries.get(uri);
    if (!hints || hints.length === 0) return;
    for (const change of changes) {
      const { start, end } = change.range;
      const insertedLines = change.text.split("\n").length - 1;
      const lineDelta = insertedLines - (end.line - start.line);
      const next: T[] = [];
      for (const hint of hints) {
        const { line, character } = hint.position;
        if (line < start.line || (line === start.line && character < start.character)) {
          next.push(hint);
        } else if (line > end.line) {
          next.push(lineDelta === 0 ? hint : this.shift(hint, line + lineDelta, character));
        }
        // Drop hints on or after an edited column on the affected lines.
      }
      hints = next;
    }
    if (hints.length === 0) this.entries.delete(uri);
    else this.entries.set(uri, hints);
  }

  reconcile(uri: string, range: Span, fresh: T[] | null | undefined, retainOnEmpty: boolean): T[] | null | undefined {
    const existing = this.entries.get(uri) ?? [];
    if (Array.isArray(fresh) && fresh.length > 0) {
      const merged = existing.filter(hint => !inSpan(hint.position, range));
      merged.push(...fresh);
      this.entries.set(uri, merged);
      return fresh;
    }
    if (retainOnEmpty) {
      const retained = existing.filter(hint => inSpan(hint.position, range));
      if (retained.length > 0) return retained;
    }
    const remaining = existing.filter(hint => !inSpan(hint.position, range));
    if (remaining.length === 0) this.entries.delete(uri);
    else this.entries.set(uri, remaining);
    return fresh;
  }

  delete(uri: string): void {
    this.entries.delete(uri);
  }

  clear(): void {
    this.entries.clear();
  }
}
