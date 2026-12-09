// Session persistence (spec §9): atomic writes, header-cached listing,
// creation pipeline, conflict-checked patch. Comments (spec §12) are created
// and mutated here too — with server-side anchor capture.
import fs from "node:fs";
import path from "node:path";
import { ApiError, validateRef } from "./cli.ts";
import { buildDiff, diffDigest, parseUnifiedDiff } from "./diff.ts";
import { chunk, loadConfig } from "./chunker.ts";
import { semanticChunk } from "./semantic-chunk.ts";
import { resolveTask } from "./llm.ts";
import { withAttention } from "./classify.ts";
import { applyClassifier, loadClassifyRules } from "./custom-classifier.ts";
import { resolveStableId } from "./refs.ts";
import { getIdentity } from "./identity.ts";
import { captureAnchor, captureAnchorFromHunks } from "./anchors.ts";
// re-exported for remap.ts (refresh flows persist through the same path)
export { writeSession as persistSession };
import { readFileAt } from "./tree.ts";
import { remapComments } from "./remap.ts";
import { MARK_NAME } from "./types.ts";
import type { Anchor, Chapter, Comment, Hunk, LineMark, Session } from "./types.ts";

// traversal-safe session ids (spec §9.2): `..` is a substring by design
export const VALID_SESSION_ID =
  /^[0-9a-zA-Z][0-9a-zA-Z+-]*\.\.[0-9a-zA-Z][0-9a-zA-Z+-]*$/;

export function sessionId(id: string): string {
  if (!VALID_SESSION_ID.test(id)) throw new ApiError(400, `invalid session id`);
  return id;
}

const dir = (root: string) => path.join(root, ".sky-eye");
const archiveDir = (root: string) => path.join(dir(root), "archive");
const fileFor = (root: string, id: string) => path.join(dir(root), `${id}.json`);
const archiveFileFor = (root: string, id: string) =>
  path.join(archiveDir(root), `${id}.json`);

function readSession(root: string, id: string): Session | undefined {
  try {
    return JSON.parse(fs.readFileSync(fileFor(root, id), "utf8")) as Session;
  } catch {
    return undefined;
  }
}

export function loadSession(root: string, id: string): Session {
  const s = readSession(root, sessionId(id));
  if (!s) throw new ApiError(404, `unknown session: ${id}`);
  // pre-multi-file sessions (task 009 decision) are stale cache, not loadable
  if (s.chapters?.some((c) => !Array.isArray((c as Chapter).files)))
    throw new ApiError(404, `stale session schema, create a new review: ${id}`);
  return s;
}

// export route (§14): the session file byte-for-byte, sent as a download
export function readSessionRaw(root: string, id: string): string {
  const file = fileFor(root, sessionId(id));
  try {
    return fs.readFileSync(file, "utf8");
  } catch {
    throw new ApiError(404, `unknown session: ${id}`);
  }
}

export function writeSession(root: string, session: Session): Session {
  fs.mkdirSync(dir(root), { recursive: true });
  const now = Date.now();
  session.updatedAt = now;
  session.lastWriteAt = now;
  const file = fileFor(root, session.id);
  fs.writeFileSync(file + ".tmp", JSON.stringify(session, null, 2));
  fs.renameSync(file + ".tmp", file);
  return session;
}

// header cache by mtime so /api/sessions doesn't reparse everything (spec §9.2)
const headerCache = new Map<string, { mtime: number; header: SessionListEntry }>();

// archive (task 017): the file moves, nothing is rewritten — a restored or
// re-listed archived session is byte-identical to the one archived
export function archiveSession(root: string, id: string): SessionListEntry {
  const file = fileFor(root, sessionId(id));
  if (!fs.existsSync(file)) throw new ApiError(404, `unknown session: ${id}`);
  fs.mkdirSync(archiveDir(root), { recursive: true });
  fs.renameSync(file, archiveFileFor(root, id));
  headerCache.delete(file);
  return headerOf(root, archiveFileFor(root, id))!;
}

export function unarchiveSession(root: string, id: string): SessionListEntry {
  const file = archiveFileFor(root, sessionId(id));
  if (!fs.existsSync(file)) throw new ApiError(404, `archived session not found: ${id}`);
  fs.renameSync(file, fileFor(root, id));
  headerCache.delete(file);
  return headerOf(root, fileFor(root, id))!;
}

export function deleteSession(root: string, id: string): void {
  // active or archived — whichever exists (deleting twice → 404)
  for (const file of [fileFor(root, id), archiveFileFor(root, id)]) {
    if (fs.existsSync(file)) {
      fs.unlinkSync(file);
      headerCache.delete(file);
      return;
    }
  }
  throw new ApiError(404, `unknown session: ${id}`);
}

export interface SessionListEntry {
  id: string;
  aliases: string[];
  label?: string;
  updatedAt: number;
  openComments: number;
  reviewed: boolean;
}

function headerOf(root: string, file: string): SessionListEntry | null {
  const id = path.basename(file).replace(/\.json$/, "");
  if (!VALID_SESSION_ID.test(id)) return null;
  try {
    const mtime = fs.statSync(file).mtimeMs;
    const cached = headerCache.get(file);
    if (cached && cached.mtime === mtime) return cached.header;
    const session = JSON.parse(fs.readFileSync(file, "utf8")) as Session;
    // pre-multi-file sessions (task 009 decision) are stale cache — don't list
    if (session.chapters?.some((c) => !Array.isArray((c as Chapter).files)))
      return null;
    const header: SessionListEntry = {
      id,
      aliases: session.aliases ?? [],
      label: session.label,
      updatedAt: session.updatedAt,
      openComments: (session.comments ?? []).filter((c) => !c.resolved).length,
      reviewed: session.reviewed,
    };
    headerCache.set(file, { mtime, header });
    return header;
  } catch {
    return null;
  }
}

export function listSessions(root: string, archived = false): SessionListEntry[] {
  const listDir = archived ? archiveDir(root) : dir(root);
  let files: string[] = [];
  try {
    // non-recursive: subdirs (archive/, logs/) never appear as entries
    files = fs
      .readdirSync(listDir)
      .filter((f) => f.endsWith(".json"))
      .map((f) => path.join(listDir, f));
  } catch {
    return []; // no .sky-eye (or archive/) yet
  }
  return files
    .map((f) => headerOf(root, f))
    .filter((h): h is SessionListEntry => h !== null)
    .sort((a, b) => b.updatedAt - a.updatedAt);
}

// The one rebuild pipeline (plan 008): chunk → rules marks → custom
// classifier merge — so creation, jj refresh and git supersede behave
// identically. Reads its own config to avoid threading it through.
export async function chaptersFromDiff(
  root: string,
  diffText: string,
  ids: { base: string; head: string },
): Promise<Chapter[]> {
  const rules = loadClassifyRules(root);
  const fileDiffs = parseUnifiedDiff(diffText);
  const config = loadConfig(root);
  // semantic grouping when tasks.chunk resolves (§8a); any failure/absence
  // falls back to the pure chunker — sessions never block on the LLM layer
  const adapter = resolveTask(root, "chunk");
  const semantic = adapter ? await semanticChunk(adapter, fileDiffs, config) : undefined;
  const chapters = (semantic ?? chunk(fileDiffs, config)).map((c) =>
    withAttention(c, rules),
  );
  await applyClassifier(root, ids.base, ids.head, chapters);
  return chapters;
}

// refs → stable ids + the session id they form (spec §9.1), nothing read or
// written beyond the VCS CLI calls
export async function resolveRange(
  root: string,
  kind: "git" | "jj",
  base: string,
  head: string,
): Promise<{ baseId: string; headId: string; id: string }> {
  validateRef(base);
  validateRef(head);
  const baseId = await resolveStableId(root, kind, base);
  const headId = await resolveStableId(root, kind, head);
  const id = `${baseId}..${headId}`;
  if (!VALID_SESSION_ID.test(id))
    throw new ApiError(400, `cannot form a session id from ${base}..${head}`);
  return { baseId, headId, id };
}

// the fresh, chunked session for an already-resolved range — not stored.
// `analyze` (spec §16b) prints this; createSession persists it.
export async function buildSession(
  root: string,
  kind: "git" | "jj",
  range: { baseId: string; headId: string; id: string },
  baseLabel?: string,
  headLabel?: string,
): Promise<Session> {
  const { baseId, headId, id } = range;
  const diffText = await buildDiff(root, kind, baseId, headId);
  const now = Date.now();
  return {
    id,
    base: baseId,
    head: headId,
    baseRef: baseLabel,
    headRef: headLabel,
    diffDigest: diffDigest(diffText),
    aliases: [baseLabel, headLabel].filter((l): l is string => !!l),
    createdAt: now,
    updatedAt: now,
    lastWriteAt: now,
    meta: { repo: root },
    // default title: review order "<current branch> → <base branch>" — stored
    // so exports/listings carry it; label-less sessions fall back at display
    label: baseLabel && headLabel ? `${headLabel} → ${baseLabel}` : undefined,
    reviewed: false,
    chapters: await chaptersFromDiff(root, diffText, { base: baseId, head: headId }),
    comments: [],
  };
}

export async function createSession(
  root: string,
  kind: "git" | "jj",
  base: string,
  head: string,
  baseLabel?: string,
  headLabel?: string,
): Promise<{ session: Session; created: boolean }> {
  const range = await resolveRange(root, kind, base, head);

  const existing = readSession(root, range.id);
  // pre-multi-file sessions (task 009 decision) count as absent — rebuild
  if (existing && Array.isArray(existing.chapters) && existing.chapters.every((c) => Array.isArray((c as Chapter).files)))
    return { session: existing, created: false }; // 200, no duplicate (U§1.5)

  const session = await buildSession(root, kind, range, baseLabel, headLabel);
  return { session: writeSession(root, session), created: true };
}

// conflict check on every mutation (spec §9.4): mismatch → 409 with current
function checkConflict(session: Session, body: Record<string, unknown>): void {
  if (
    typeof body.lastWriteAt === "number" &&
    body.lastWriteAt !== session.lastWriteAt
  ) {
    throw new ApiError(409, "session changed elsewhere", session);
  }
}

export function patchSession(
  root: string,
  id: string,
  body: Record<string, unknown>,
): Session {
  const session = loadSession(root, id);
  checkConflict(session, body);
  if (typeof body.label === "string") session.label = body.label;
  if (typeof body.reviewed === "boolean") session.reviewed = body.reviewed;
  if (body.narrative) {
    const n = body.narrative as { chapterId?: string; text?: string };
    const chapter = session.chapters.find((c) => c.id === n.chapterId);
    if (!chapter) throw new ApiError(404, `unknown chapter: ${n.chapterId}`);
    chapter.narrative = n.text ?? "";
    chapter.narrativeEdited = true;
  }
  if (body.viewedFiles) {
    const v = body.viewedFiles as { chapterId?: string; files?: unknown };
    const chapter = session.chapters.find((c) => c.id === v.chapterId);
    if (!chapter) throw new ApiError(404, `unknown chapter: ${v.chapterId}`);
    // replace the list, intersected with the chapter's slice paths (spec §10):
    // the client always sends the full list, so no add/remove ops needed
    const slices = new Set(chapter.files.map((s) => s.file));
    const files = Array.isArray(v.files)
      ? v.files.filter((f): f is string => typeof f === "string" && slices.has(f))
      : [];
    chapter.viewedFiles = [...new Set(files)];
  }
  // plural forms (§16a) — the CLI's one bulk write; the frontend keeps the
  // singular `narrative` field above
  if (Array.isArray(body.narratives)) {
    for (const n of body.narratives as { chapterId?: string; text?: string }[]) {
      const chapter = session.chapters.find((c) => c.id === n.chapterId);
      if (!chapter) throw new ApiError(404, `unknown chapter: ${n.chapterId}`);
      chapter.narrative = n.text ?? "";
      chapter.narrativeEdited = true;
    }
  }
  if (Array.isArray(body.marks)) {
    for (const m of body.marks as { chapterId?: string; marks?: unknown }[]) {
      const chapter = session.chapters.find((c) => c.id === m.chapterId);
      if (!chapter) throw new ApiError(404, `unknown chapter: ${m.chapterId}`);
      // append, not replace: rule/custom marks survive (same semantics as
      // the LLM pass); agent marks are authored content → marksEdited gate
      chapter.attention.push(...validateAgentMarks(m.marks, chapter));
      chapter.marksEdited = true;
    }
  }
  if (body.submitReview === true) {
    const prev = session.review;
    if (prev && !session.comments.some((c) => c.updatedAt > prev.submittedAt))
      throw new ApiError(409, "review already submitted, nothing new");
    session.review = buildReviewSnapshot(session);
  }
  if (body.review === null) delete session.review; // new review round (§16a)
  return writeSession(root, session);
}

// agent-authored marks (§16a): name rule shared with the narrate LLM pass,
// file must be a slice of the chapter, line sanity only — a mark outside
// every hunk renders nowhere, harmless (no per-hunk range check).
export function validateAgentMarks(raw: unknown, chapter: Chapter): LineMark[] {
  if (!Array.isArray(raw)) throw new ApiError(400, "marks must be an array");
  const slices = new Set(chapter.files.map((s) => s.file));
  return raw.map((r) => {
    const m = r as { file?: unknown; side?: unknown; line?: unknown; mark?: unknown };
    if (
      typeof m.file !== "string" || !slices.has(m.file) ||
      (m.side !== "old" && m.side !== "new") ||
      typeof m.line !== "number" || !Number.isInteger(m.line) || m.line < 1 ||
      typeof m.mark !== "string" || !MARK_NAME.test(m.mark)
    )
      throw new ApiError(400, `invalid mark in chapter ${chapter.id}`);
    return { file: m.file, side: m.side, line: m.line, mark: m.mark, markSource: "agent" as const };
  });
}

// snapshot of the open review (§16a): field copies at submit time — later
// edits to live comments never mutate the snapshot. Resolved comments are
// excluded: they need no action from the agent.
export function buildReviewSnapshot(session: Session): Session["review"] {
  return {
    submittedAt: Date.now(),
    comments: session.comments
      .filter((c) => !c.resolved)
      .map((c) => ({ ...c })),
  };
}

// ---- import (spec §14) ------------------------------------------------

// shape check for imported JSON (§14): enough to not corrupt the store —
// full field validation happens at the type level, the merge only reads
// what it needs. Pre-multi-file chapter schemas are stale cache (task 006).
function assertSessionShape(s: Session): void {
  if (!Array.isArray(s.chapters) || !Array.isArray(s.comments))
    throw new ApiError(400, `not a session file`);
  if (s.chapters.some((c) => !Array.isArray((c as Chapter).files)))
    throw new ApiError(404, `stale session schema, create a new review: ${s.id}`);
}

// Pure merge (fixture-tested, §20): comments matched by id — newer updatedAt
// wins, ties broken by the older createdAt, nothing ever deleted; narratives
// matched by chapter.id — imported wins only on a locally unedited chapter
// (chapters carry no timestamp, so "imported updatedAt newer" has nothing to
// compare and keep-local is the safe direction); chapters themselves are
// diff-derived and stay local. digestChanged flags a rebased clone on the
// other machine (§14) so the caller can run the remap pass.
export function mergeSessions(
  local: Session,
  imported: Session,
): { session: Session; digestChanged: boolean } {
  const byId = new Map(local.comments.map((c) => [c.id, c]));
  for (const c of imported.comments) {
    const cur = byId.get(c.id);
    if (!cur) {
      byId.set(c.id, c); // nothing deleted: imported-only comments are added
      continue;
    }
    if (
      c.updatedAt > cur.updatedAt ||
      (c.updatedAt === cur.updatedAt && c.createdAt < cur.createdAt)
    )
      byId.set(c.id, c);
  }
  // Map iteration keeps local order; imported-only comments append at the end
  local.comments = [...byId.values()];
  for (const chapter of local.chapters) {
    const importedChapter = imported.chapters.find((c) => c.id === chapter.id);
    if (importedChapter && !chapter.narrativeEdited) {
      chapter.narrative = importedChapter.narrative;
      if (importedChapter.narrativeEdited) chapter.narrativeEdited = true;
    }
  }
  return {
    session: local,
    digestChanged: imported.diffDigest !== local.diffDigest,
  };
}

// import route (§14): validate, merge into the stored session with the same
// id (create when absent — staleness check then runs on open), remap on
// digest mismatch, persist.
export async function importSession(
  root: string,
  kind: "git" | "jj",
  body: unknown,
): Promise<Session> {
  const imported = body as Session;
  sessionId(imported?.id);
  assertSessionShape(imported);
  const local = readSession(root, imported.id);
  if (!local) return writeSession(root, imported);
  const { session, digestChanged } = mergeSessions(local, imported);
  if (digestChanged) await remapComments(root, kind, session);
  return writeSession(root, session);
}

// ---- comments (spec §12) ---------------------------------------------

const PRIORITIES = ["nit", "must-fix"] as const;

function validateCommentTarget(
  session: Session,
  t: { chapterId?: unknown; file?: unknown; side?: unknown; line?: unknown },
): {
  chapterId: string;
  chapter: Session["chapters"][number];
  file: string;
  side: "old" | "new";
  line: number;
} {
  const chapter = session.chapters.find((c) => c.id === t.chapterId);
  if (!chapter) throw new ApiError(404, `unknown chapter: ${t.chapterId}`);
  if (
    typeof t.file !== "string" ||
    !chapter.files.some((s) => s.file === t.file)
  )
    throw new ApiError(400, `file does not match chapter`);
  if (t.side !== "old" && t.side !== "new")
    throw new ApiError(400, `side must be "old" or "new"`);
  if (typeof t.line !== "number" || !Number.isInteger(t.line) || t.line < 1)
    throw new ApiError(400, `line must be a positive integer`);
  return { chapterId: chapter.id, chapter, file: t.file, side: t.side, line: t.line };
}

// fresh server-side anchor (spec §12): read the file from the VCS object
// store at head (new side) / base (old side); chapter hunks are the fallback
async function freshAnchor(
  root: string,
  kind: "git" | "jj",
  session: Session,
  t: { chapterId: string; file: string; side: "old" | "new"; line: number },
): Promise<Anchor> {
  const ref = t.side === "old" ? session.base : session.head;
  try {
    const { content, binary } = await readFileAt(root, kind, ref, t.file);
    if (!binary) {
      // drop the artifact segment after a final newline — it isn't a line
      const lines = content.replace(/\n$/, "").split("\n");
      return captureAnchor(lines, t.file, t.side, t.line, t.chapterId);
    }
  } catch {
    // fall through to hunks
  }
  const chapter = session.chapters.find((c) => c.id === t.chapterId);
  return captureAnchorFromHunks(
    chapter?.files.find((s) => s.file === t.file)?.hunks ?? ([] as Hunk[]),
    t.file, t.side, t.line, t.chapterId,
  );
}

export async function createComment(
  root: string,
  kind: "git" | "jj",
  id: string,
  body: Record<string, unknown>,
): Promise<Comment> {
  const session = loadSession(root, id);
  checkConflict(session, body);
  const t = validateCommentTarget(session, body);
  if (typeof body.text !== "string" || !body.text.trim())
    throw new ApiError(400, `text is required`);
  if (body.priority !== undefined && !PRIORITIES.includes(body.priority as never))
    throw new ApiError(400, `priority must be "nit" or "must-fix"`);
  const now = Date.now();
  const comment: Comment = {
    id: crypto.randomUUID().slice(0, 8),
    chapterId: t.chapterId,
    file: t.file,
    side: t.side,
    line: t.line,
    text: body.text,
    createdAt: now,
    updatedAt: now,
    author: await getIdentity(root, kind),
    resolved: false,
    anchor: await freshAnchor(root, kind, session, t),
    ...(body.priority !== undefined ? { priority: body.priority as Comment["priority"] } : {}),
  };
  session.comments.push(comment);
  writeSession(root, session);
  return comment;
}

export async function patchComment(
  root: string,
  kind: "git" | "jj",
  id: string,
  commentId: string,
  body: Record<string, unknown>,
): Promise<Comment> {
  const session = loadSession(root, id);
  checkConflict(session, body);
  const comment = session.comments.find((c) => c.id === commentId);
  if (!comment) throw new ApiError(404, `unknown comment: ${commentId}`);
  // reanchor (re-pin / orphan recovery, spec §12): fresh anchor, clear orphan
  if (body.reanchor) {
    const r = body.reanchor as Record<string, unknown>;
    const t = validateCommentTarget(session, { ...r, chapterId: r.chapterId ?? comment.chapterId, file: r.file ?? comment.file });
    comment.chapterId = t.chapterId;
    comment.file = t.file;
    comment.side = t.side;
    comment.line = t.line;
    comment.anchor = await freshAnchor(root, kind, session, t);
    delete comment.orphaned;
  }
  if (body.text !== undefined) {
    if (typeof body.text !== "string" || !body.text.trim())
      throw new ApiError(400, `text must be a non-empty string`);
    comment.text = body.text;
  }
  if (body.resolved === true) {
    comment.resolved = true;
    comment.resolvedAt = Date.now();
  } else if (body.resolved === false) {
    comment.resolved = false;
    delete comment.resolvedAt;
  }
  if (body.priority !== undefined) {
    if (body.priority === null) delete comment.priority;
    else if (PRIORITIES.includes(body.priority as never)) comment.priority = body.priority as Comment["priority"];
    else throw new ApiError(400, `priority must be "nit" or "must-fix"`);
  }
  // edits preserve the existing anchor (spec §12); only updatedAt moves
  comment.updatedAt = Date.now();
  writeSession(root, session);
  return comment;
}
