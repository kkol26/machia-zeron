import { readCapped } from "./read-capped";

export const ID_PATTERN = /^[A-Za-z0-9_.:-]{1,128}$/;

export function waveJson(body: unknown, status = 200): Response {
  return Response.json(body, { status, headers: { "cache-control": "no-store" } });
}

export function waveError(error: string, status: number, detail?: string): Response {
  return waveJson(detail ? { error, detail } : { error }, status);
}

export async function readJsonObject(request: Request, maxBytes = 65_536): Promise<Record<string, unknown> | undefined> {
  try {
    const bytes = await readCapped(request, maxBytes);
    if (!bytes) return;
    const value = JSON.parse(new TextDecoder("utf-8", { fatal: true, ignoreBOM: false }).decode(bytes));
    if (value && typeof value === "object" && !Array.isArray(value)) return value;
  } catch {
    return;
  }
}

export function isValidId(value: unknown): value is string {
  return typeof value === "string" && ID_PATTERN.test(value);
}

export function isStringArray(value: unknown, max = 128): value is string[] {
  return Array.isArray(value) && value.length <= max && value.every(v => typeof v === "string");
}

/**
 * Normalise a repo-relative path and reject absolute paths, drive letters,
 * null bytes, and parent escapes (`..`).
 */
export function normalizeRepoPath(raw: unknown): string | undefined {
  if (typeof raw !== "string" || raw.length === 0 || raw.length > 512) return;
  if (raw.includes("\0") || raw.startsWith("/") || raw.startsWith("\\")) return;
  if (/^[A-Za-z]:/.test(raw)) return;
  const parts = raw.replaceAll("\\", "/").split("/").filter(p => p !== "" && p !== ".");
  if (parts.length === 0 || parts.some(p => p === "..")) return;
  return parts.join("/");
}

/**
 * Audience check: an empty audience array allows all authorised project readers;
 * a non-empty audience restricts visibility to listed user IDs (plus owners).
 */
export function audienceAllows(audience: readonly string[], userId: string, isOwner: boolean): boolean {
  return audience.length === 0 || isOwner || audience.includes(userId);
}

export async function sha256Hex(bytes: Uint8Array): Promise<string> {
  const buf = new Uint8Array(bytes.byteLength);
  buf.set(bytes);
  const digest = await crypto.subtle.digest("SHA-256", buf);
  return Array.from(new Uint8Array(digest), b => b.toString(16).padStart(2, "0")).join("");
}

export function paginate<T>(items: T[], cursorRaw: string | null, limitRaw: string | null): {
  items: T[];
  nextCursor: string | null;
  total: number;
} {
  const offset = Math.max(0, Number.parseInt(cursorRaw ?? "0", 10) || 0);
  const limit = Math.min(200, Math.max(1, Number.parseInt(limitRaw ?? "50", 10) || 50));
  const slice = items.slice(offset, offset + limit);
  const next = offset + slice.length < items.length ? String(offset + slice.length) : null;
  return { items: slice, nextCursor: next, total: items.length };
}
