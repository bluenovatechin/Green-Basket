// Small HTTP helpers shared by all Edge Functions.

export class HttpError extends Error {
  constructor(public status: number, message: string) {
    super(message);
  }
}

export function env(name: string): string {
  const v = Deno.env.get(name);
  if (!v) throw new Error(`Missing environment variable ${name}`);
  return v;
}

// Any website may call these functions from a browser. That is safe: no cookies are used, every call must carry the
// user's login token (or the cron secret / PhonePe signature), and that is what's checked. Allowing every origin lets
// localhost, the GitHub Pages demo and the real domain all work. APP_URL is only used for links in emails/redirects.
export function corsHeadersFor(req?: Request): Record<string, string> {
  const appUrl = Deno.env.get("APP_URL")?.replace(/\/+$/, "");
  const extra = (Deno.env.get("ALLOWED_ORIGINS") ?? "").split(",").map((s) => s.trim().replace(/\/+$/, "")).filter(Boolean);
  const allowed = new Set([
    ...(appUrl ? [appUrl] : []),
    ...extra,
    "http://localhost:5173",
    "http://localhost:4173",
    "http://127.0.0.1:5173",
  ]);
  const origin = req?.headers.get("Origin")?.replace(/\/+$/, "") ?? "";
  const allowOrigin = !appUrl && extra.length === 0 ? "*" : allowed.has(origin) ? origin : (appUrl ?? "null");
  return {
    "Access-Control-Allow-Origin": allowOrigin,
    "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    Vary: "Origin",
  };
}

export const corsHeaders: Record<string, string> = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  Vary: "Origin",
};

export function json(data: unknown, status = 200, req?: Request): Response {
  return new Response(JSON.stringify(data), {
    status,
    headers: { ...(req ? corsHeadersFor(req) : corsHeaders), "Content-Type": "application/json" },
  });
}

export function preflight(req?: Request): Response {
  return new Response("ok", { headers: req ? corsHeadersFor(req) : corsHeaders });
}

export function handleError(e: unknown, req?: Request): Response {
  if (e instanceof HttpError) return json({ error: e.message }, e.status, req);
  console.error(e);
  return json({ error: "INTERNAL_ERROR" }, 500, req);
}

/** Constant-time string comparison for secrets. */
export function safeEqual(a: string, b: string): boolean {
  const ea = new TextEncoder().encode(a);
  const eb = new TextEncoder().encode(b);
  let diff = ea.length ^ eb.length;
  for (let i = 0; i < Math.max(ea.length, eb.length); i++) diff |= (ea[i] ?? 0) ^ (eb[i] ?? 0);
  return diff === 0;
}

/** For functions called by pg_cron: require the shared x-cron-secret header. */
export function requireCronSecret(req: Request): void {
  const got = req.headers.get("x-cron-secret") ?? "";
  if (!safeEqual(got, env("CRON_SECRET"))) throw new HttpError(401, "UNAUTHORIZED");
}

export async function sha256Hex(text: string): Promise<string> {
  const buf = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text));
  return [...new Uint8Array(buf)].map((b) => b.toString(16).padStart(2, "0")).join("");
}
