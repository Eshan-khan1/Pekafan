const ALLOWED_ORIGIN = "https://eshan-khan1.github.io";
const MAX_BODY_BYTES = Math.floor(1.5 * 1024 * 1024);
const MAX_SCREENSHOT_BYTES = 1_000_000;
const MIN_DESCRIPTION = 5;
const MAX_DESCRIPTION = 4000;
const MAX_EMAIL = 254;
const PER_IP_LIMIT = 5;
const PER_IP_WINDOW_MS = 60 * 60 * 1000;
const DAILY_LIMIT = 200;
const TICKET_ALPHABET = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ";
const TICKET_PATTERN = /^PKF-[23456789ABCDEFGHJKLMNPQRSTUVWXYZ]{8}$/;
const EMAIL_PATTERN = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;
const ADMIN_COOKIE = "pekafan_admin";
const ADMIN_COOKIE_PAYLOAD = "pekafan-admin-session";
const ADMIN_HTML_CSP =
  "default-src 'self'; img-src 'self'; style-src 'unsafe-inline'; frame-ancestors 'none'";
const IMAGE_CSP = "default-src 'none'";

const ADMIN_STYLES = `
  :root { color-scheme: dark; }
  * { box-sizing: border-box; }
  body {
    margin: 0;
    font-family: ui-sans-serif, system-ui, sans-serif;
    background: #111;
    color: #eee;
    line-height: 1.5;
  }
  main { max-width: 960px; margin: 0 auto; padding: 2rem 1.25rem 3rem; }
  h1 { font-size: 1.4rem; margin: 0 0 1rem; }
  a { color: #9ecbff; }
  .muted { color: #aaa; }
  .error { color: #ff8a8a; }
  label { display: block; margin-bottom: 0.4rem; }
  input[type="password"] {
    width: 100%;
    max-width: 24rem;
    padding: 0.55rem 0.7rem;
    border: 1px solid #444;
    border-radius: 6px;
    background: #1c1c1c;
    color: #eee;
  }
  button, .button {
    display: inline-block;
    margin-top: 0.75rem;
    padding: 0.45rem 0.8rem;
    border: 1px solid #555;
    border-radius: 6px;
    background: #2a2a2a;
    color: #eee;
    cursor: pointer;
  }
  header.bar {
    display: flex;
    justify-content: space-between;
    align-items: center;
    gap: 1rem;
    margin-bottom: 1.5rem;
  }
  article.ticket {
    border: 1px solid #333;
    border-radius: 10px;
    padding: 1rem 1.1rem;
    margin-bottom: 1rem;
    background: #181818;
  }
  article.ticket h2 { font-size: 1.05rem; margin: 0 0 0.4rem; }
  .meta { font-size: 0.9rem; color: #bbb; }
  .description { white-space: pre-wrap; margin: 0.8rem 0; }
  img.preview {
    display: block;
    max-width: 100%;
    max-height: 280px;
    margin: 0.6rem 0;
    border: 1px solid #333;
    border-radius: 6px;
  }
  form.inline { display: inline; }
  form.inline button { margin-top: 0; }
`;

type ImageMime = "image/png" | "image/jpeg" | "image/webp";

type TicketRow = {
  ticket_number: string;
  created_at: string;
  status: string;
  contact_email: string | null;
  description: string;
  image_mime: string | null;
  image_size: number | null;
};

type ImageRow = {
  image_data: unknown;
  image_mime: string | null;
};

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    try {
      return await handleRequest(request, env);
    } catch (error) {
      const message = error instanceof Error ? error.message : "Unknown error";
      console.error(JSON.stringify({ message: "unhandled error", error: message }));
      return new Response("Internal server error", { status: 500 });
    }
  },
} satisfies ExportedHandler<Env>;

async function handleRequest(request: Request, env: Env): Promise<Response> {
  const url = new URL(request.url);
  const path = url.pathname;

  if (path === "/api/reports") {
    if (request.method === "OPTIONS") {
      return handleReportsPreflight(request, env);
    }
    if (request.method === "POST") {
      return handleCreateReport(request, env);
    }
    return notFound();
  }

  if (path === "/admin" || path.startsWith("/admin/")) {
    return handleAdmin(request, env, url);
  }

  return notFound();
}

function notFound(): Response {
  return new Response("Not found", { status: 404 });
}

function isAllowedOrigin(origin: string | null, env: Env): origin is string {
  if (!origin) return false;
  if (origin === ALLOWED_ORIGIN) return true;
  if (String(env.ALLOW_LOCALHOST_CORS) !== "true") return false;
  try {
    const parsed = new URL(origin);
    return (
      parsed.protocol === "http:" &&
      (parsed.hostname === "localhost" || parsed.hostname === "127.0.0.1")
    );
  } catch {
    return false;
  }
}

function corsHeaders(request: Request, env: Env): Headers {
  const headers = new Headers();
  const origin = request.headers.get("Origin");
  if (isAllowedOrigin(origin, env)) {
    headers.set("Access-Control-Allow-Origin", origin);
    headers.set("Access-Control-Allow-Methods", "POST, OPTIONS");
    headers.set("Access-Control-Allow-Headers", "Content-Type");
    headers.set("Access-Control-Max-Age", "86400");
    headers.set("Vary", "Origin");
  }
  return headers;
}

function jsonResponse(
  body: unknown,
  status: number,
  request: Request,
  env: Env,
): Response {
  const headers = corsHeaders(request, env);
  headers.set("Content-Type", "application/json; charset=utf-8");
  headers.set("Cache-Control", "no-store");
  return new Response(JSON.stringify(body), { status, headers });
}

function handleReportsPreflight(request: Request, env: Env): Response {
  const headers = corsHeaders(request, env);
  return new Response(null, { status: 204, headers });
}

async function handleCreateReport(request: Request, env: Env): Promise<Response> {
  const contentLengthHeader = request.headers.get("Content-Length");
  if (contentLengthHeader !== null) {
    const contentLength = Number(contentLengthHeader);
    if (Number.isFinite(contentLength) && contentLength > MAX_BODY_BYTES) {
      return jsonResponse({ ok: false, error: "Request too large." }, 413, request, env);
    }
  }

  const salt = env.IP_HASH_SALT ?? "";
  if (salt.length === 0) {
    return jsonResponse({ ok: false, error: "Service unavailable." }, 503, request, env);
  }

  let form: FormData;
  try {
    form = await request.formData();
  } catch {
    return jsonResponse({ ok: false, error: "Invalid submission." }, 400, request, env);
  }

  const website = formValue(form, "website");
  if (website.length > 0) {
    return jsonResponse({ ok: false, error: "Invalid submission." }, 400, request, env);
  }

  const description = formValue(form, "description").trim();
  if (description.length < MIN_DESCRIPTION || description.length > MAX_DESCRIPTION) {
    return jsonResponse(
      { ok: false, error: "Description must be between 5 and 4000 characters." },
      400,
      request,
      env,
    );
  }

  const contactEmail = formValue(form, "contact_email").trim();
  if (contactEmail.length > MAX_EMAIL) {
    return jsonResponse({ ok: false, error: "Invalid email address." }, 400, request, env);
  }
  if (contactEmail.length > 0 && !EMAIL_PATTERN.test(contactEmail)) {
    return jsonResponse({ ok: false, error: "Invalid email address." }, 400, request, env);
  }

  const screenshot = await readScreenshot(form.get("screenshot"));
  if (screenshot.error) {
    return jsonResponse({ ok: false, error: screenshot.error }, 400, request, env);
  }

  const ipHash = await sha256Hex(`${clientIp(request)}:${salt}`);
  const now = new Date();
  const createdAt = now.toISOString();
  const windowStart = new Date(now.getTime() - PER_IP_WINDOW_MS).toISOString();
  const dayStart = new Date(
    Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), now.getUTCDate()),
  ).toISOString();
  const nextDay = new Date(
    Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), now.getUTCDate() + 1),
  ).toISOString();

  const ipCount = await env.DB.prepare(
    "SELECT COUNT(*) AS n FROM tickets WHERE ip_hash = ? AND created_at >= ?",
  )
    .bind(ipHash, windowStart)
    .first<{ n: number }>();
  if ((ipCount?.n ?? 0) >= PER_IP_LIMIT) {
    return jsonResponse(
      { ok: false, error: "Too many reports submitted. Please try again later." },
      429,
      request,
      env,
    );
  }

  const dailyCount = await env.DB.prepare(
    "SELECT COUNT(*) AS n FROM tickets WHERE created_at >= ? AND created_at < ?",
  )
    .bind(dayStart, nextDay)
    .first<{ n: number }>();
  if ((dailyCount?.n ?? 0) >= DAILY_LIMIT) {
    return jsonResponse(
      { ok: false, error: "Daily report limit reached. Please try again tomorrow." },
      429,
      request,
      env,
    );
  }

  const imageData = screenshot.bytes;
  const imageMime = screenshot.mime;
  const imageSize = imageData ? imageData.byteLength : null;

  for (let attempt = 0; attempt < 5; attempt++) {
    const ticketNumber = generateTicketNumber();
    try {
      await env.DB.prepare(
        `INSERT INTO tickets (
          ticket_number, created_at, status, description, contact_email,
          image_data, image_mime, image_size, ip_hash
        ) VALUES (?, ?, 'open', ?, ?, ?, ?, ?, ?)`,
      )
        .bind(
          ticketNumber,
          createdAt,
          description,
          contactEmail.length > 0 ? contactEmail : null,
          imageData,
          imageMime,
          imageSize,
          ipHash,
        )
        .run();
      console.log(JSON.stringify({ message: "report stored", ticketNumber }));
      return jsonResponse({ ok: true, ticketNumber, createdAt }, 201, request, env);
    } catch (error) {
      const message = error instanceof Error ? error.message : String(error);
      const isUniqueConflict = message.toLowerCase().includes("unique");
      if (!isUniqueConflict || attempt === 4) throw error;
    }
  }

  return jsonResponse({ ok: false, error: "Could not store report." }, 500, request, env);
}

function formValue(form: FormData, name: string): string {
  const value = form.get(name);
  return typeof value === "string" ? value : "";
}

async function readScreenshot(
  value: File | string | null,
): Promise<{ bytes: Uint8Array | null; mime: ImageMime | null; error?: string }> {
  if (value === null || typeof value === "string") {
    if (typeof value === "string" && value.length > 0) {
      return { bytes: null, mime: null, error: "Invalid screenshot." };
    }
    return { bytes: null, mime: null };
  }

  if (value.size === 0) {
    return { bytes: null, mime: null };
  }
  if (value.size > MAX_SCREENSHOT_BYTES) {
    return { bytes: null, mime: null, error: "Screenshot must be 1 MB or smaller." };
  }

  const bytes = new Uint8Array(await value.arrayBuffer());
  if (bytes.byteLength > MAX_SCREENSHOT_BYTES) {
    return { bytes: null, mime: null, error: "Screenshot must be 1 MB or smaller." };
  }
  const mime = detectImageMime(bytes);
  if (!mime) {
    return { bytes: null, mime: null, error: "Screenshot must be a PNG, JPEG, or WebP image." };
  }
  return { bytes, mime };
}

function detectImageMime(bytes: Uint8Array): ImageMime | null {
  if (
    bytes.length >= 8 &&
    bytes[0] === 0x89 &&
    bytes[1] === 0x50 &&
    bytes[2] === 0x4e &&
    bytes[3] === 0x47 &&
    bytes[4] === 0x0d &&
    bytes[5] === 0x0a &&
    bytes[6] === 0x1a &&
    bytes[7] === 0x0a
  ) {
    return "image/png";
  }
  if (bytes.length >= 3 && bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff) {
    return "image/jpeg";
  }
  if (
    bytes.length >= 12 &&
    bytes[0] === 0x52 &&
    bytes[1] === 0x49 &&
    bytes[2] === 0x46 &&
    bytes[3] === 0x46 &&
    bytes[8] === 0x57 &&
    bytes[9] === 0x45 &&
    bytes[10] === 0x42 &&
    bytes[11] === 0x50
  ) {
    return "image/webp";
  }
  return null;
}

function clientIp(request: Request): string {
  const cfIp = request.headers.get("CF-Connecting-IP")?.trim();
  if (cfIp) return cfIp;
  const forwarded = request.headers.get("X-Forwarded-For");
  if (forwarded) {
    const first = forwarded.split(",")[0]?.trim();
    if (first) return first;
  }
  return "127.0.0.1";
}

function generateTicketNumber(): string {
  const bytes = new Uint8Array(8);
  crypto.getRandomValues(bytes);
  let suffix = "";
  for (const byte of bytes) {
    suffix += TICKET_ALPHABET[byte % TICKET_ALPHABET.length];
  }
  return `PKF-${suffix}`;
}

async function sha256Hex(value: string): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value));
  return toHex(new Uint8Array(digest));
}

function toHex(bytes: Uint8Array): string {
  let out = "";
  for (const byte of bytes) {
    out += byte.toString(16).padStart(2, "0");
  }
  return out;
}

async function secretsEqual(provided: string, expected: string): Promise<boolean> {
  const encoder = new TextEncoder();
  const [providedHash, expectedHash] = await Promise.all([
    crypto.subtle.digest("SHA-256", encoder.encode(provided)),
    crypto.subtle.digest("SHA-256", encoder.encode(expected)),
  ]);
  return crypto.subtle.timingSafeEqual(providedHash, expectedHash);
}

async function hmacSha256Hex(secret: string, message: string): Promise<string> {
  const key = await crypto.subtle.importKey(
    "raw",
    new TextEncoder().encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const signature = await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(message));
  return toHex(new Uint8Array(signature));
}

function adminSecretOrNull(env: Env): string | null {
  const secret = env.ADMIN_SECRET ?? "";
  return secret.length > 0 ? secret : null;
}

function adminUnavailable(): Response {
  return new Response("Admin is not configured.", { status: 503 });
}

function adminHtmlHeaders(): Headers {
  return new Headers({
    "Content-Type": "text/html; charset=utf-8",
    "Content-Security-Policy": ADMIN_HTML_CSP,
    "X-Content-Type-Options": "nosniff",
    "Cache-Control": "private, no-store",
  });
}

function escapeHtml(value: string): string {
  return value
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;")
    .replaceAll("'", "&#39;");
}

function loginPage(error?: string): string {
  const errorHtml = error ? `<p class="error">${escapeHtml(error)}</p>` : "";
  return `<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Pekafan reports</title>
  <style>${ADMIN_STYLES}</style>
</head>
<body>
  <main>
    <h1>Pekafan reports</h1>
    <p class="muted">Private admin login.</p>
    ${errorHtml}
    <form method="post" action="/admin/login">
      <label for="password">Password</label>
      <input id="password" name="password" type="password" autocomplete="current-password" required>
      <button type="submit">Sign in</button>
    </form>
  </main>
</body>
</html>`;
}

function getCookie(request: Request, name: string): string | null {
  const header = request.headers.get("Cookie");
  if (!header) return null;
  for (const part of header.split(";")) {
    const trimmed = part.trim();
    const eq = trimmed.indexOf("=");
    if (eq === -1) continue;
    if (trimmed.slice(0, eq) === name) {
      return trimmed.slice(eq + 1);
    }
  }
  return null;
}

async function isAdminAuthenticated(request: Request, secret: string): Promise<boolean> {
  const authorization = request.headers.get("Authorization");
  if (authorization?.startsWith("Bearer ")) {
    const token = authorization.slice("Bearer ".length);
    if (await secretsEqual(token, secret)) return true;
  }

  const cookie = getCookie(request, ADMIN_COOKIE);
  if (!cookie) return false;
  const expected = await hmacSha256Hex(secret, ADMIN_COOKIE_PAYLOAD);
  return secretsEqual(cookie, expected);
}

function sessionCookie(request: Request, value: string, maxAge?: number): string {
  const parts = [
    `${ADMIN_COOKIE}=${value}`,
    "HttpOnly",
    "SameSite=Strict",
    "Path=/admin",
  ];
  if (new URL(request.url).protocol === "https:") {
    parts.push("Secure");
  }
  if (maxAge !== undefined) {
    parts.push(`Max-Age=${maxAge}`);
  }
  return parts.join("; ");
}

async function handleAdmin(request: Request, env: Env, url: URL): Promise<Response> {
  const secret = adminSecretOrNull(env);
  if (!secret) return adminUnavailable();

  const path = url.pathname;

  if (path === "/admin/login" && request.method === "POST") {
    return handleAdminLogin(request, secret);
  }
  if (path === "/admin/logout" && request.method === "POST") {
    return handleAdminLogout(request);
  }
  if (path === "/admin" && request.method === "GET") {
    return handleAdminDashboard(request, env, secret);
  }

  const imageMatch = path.match(/^\/admin\/tickets\/([^/]+)\/image$/);
  if (imageMatch && request.method === "GET") {
    return handleAdminImage(request, env, secret, decodeURIComponent(imageMatch[1] ?? ""));
  }

  const statusMatch = path.match(/^\/admin\/tickets\/([^/]+)\/status$/);
  if (statusMatch && request.method === "POST") {
    return handleAdminStatus(request, env, secret, decodeURIComponent(statusMatch[1] ?? ""));
  }

  return notFound();
}

async function handleAdminLogin(request: Request, secret: string): Promise<Response> {
  let password = "";
  try {
    const form = await request.formData();
    password = formValue(form, "password");
  } catch {
    password = "";
  }

  if (!(await secretsEqual(password, secret))) {
    return new Response(loginPage("Invalid password."), {
      status: 401,
      headers: adminHtmlHeaders(),
    });
  }

  const token = await hmacSha256Hex(secret, ADMIN_COOKIE_PAYLOAD);
  const headers = new Headers({
    Location: "/admin",
    "Set-Cookie": sessionCookie(request, token),
    "Cache-Control": "private, no-store",
  });
  return new Response(null, { status: 303, headers });
}

function handleAdminLogout(request: Request): Response {
  const headers = new Headers({
    Location: "/admin",
    "Set-Cookie": sessionCookie(request, "", 0),
    "Cache-Control": "private, no-store",
  });
  return new Response(null, { status: 303, headers });
}

async function handleAdminDashboard(
  request: Request,
  env: Env,
  secret: string,
): Promise<Response> {
  if (!(await isAdminAuthenticated(request, secret))) {
    return new Response(loginPage(), { status: 401, headers: adminHtmlHeaders() });
  }

  const { results } = await env.DB.prepare(
    `SELECT ticket_number, created_at, status, contact_email, description, image_mime, image_size
     FROM tickets
     ORDER BY created_at DESC
     LIMIT 100`,
  ).all<TicketRow>();

  const tickets = results ?? [];
  const items = tickets.map(renderTicket).join("\n");
  const empty = tickets.length === 0 ? `<p class="muted">No reports yet.</p>` : "";

  const html = `<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Pekafan reports</title>
  <style>${ADMIN_STYLES}</style>
</head>
<body>
  <main>
    <header class="bar">
      <h1>Pekafan reports</h1>
      <form method="post" action="/admin/logout">
        <button type="submit">Log out</button>
      </form>
    </header>
    ${empty}
    ${items}
  </main>
</body>
</html>`;

  return new Response(html, { status: 200, headers: adminHtmlHeaders() });
}

function renderTicket(ticket: TicketRow): string {
  const ticketNumber = escapeHtml(ticket.ticket_number);
  const createdAt = escapeHtml(ticket.created_at);
  const status = escapeHtml(ticket.status);
  const email = ticket.contact_email ? escapeHtml(ticket.contact_email) : "";
  const description = escapeHtml(ticket.description);
  const nextStatus = ticket.status === "resolved" ? "open" : "resolved";
  const toggleLabel = ticket.status === "resolved" ? "Mark open" : "Mark resolved";
  const emailHtml = email ? `<div class="meta">Contact: ${email}</div>` : "";
  const imageHtml =
    ticket.image_mime && (ticket.image_size ?? 0) > 0
      ? `<a href="/admin/tickets/${ticketNumber}/image">View screenshot</a>
         <img class="preview" src="/admin/tickets/${ticketNumber}/image" alt="Screenshot for ${ticketNumber}">`
      : "";

  return `<article class="ticket">
    <h2>${ticketNumber}</h2>
    <div class="meta">${createdAt} · ${status}</div>
    ${emailHtml}
    <p class="description">${description}</p>
    ${imageHtml}
    <form class="inline" method="post" action="/admin/tickets/${ticketNumber}/status">
      <input type="hidden" name="status" value="${nextStatus}">
      <button type="submit">${toggleLabel}</button>
    </form>
  </article>`;
}

async function handleAdminImage(
  request: Request,
  env: Env,
  secret: string,
  ticketNumber: string,
): Promise<Response> {
  if (!(await isAdminAuthenticated(request, secret))) {
    return new Response("Unauthorized", { status: 401 });
  }
  if (!TICKET_PATTERN.test(ticketNumber)) {
    return notFound();
  }

  const row = await env.DB.prepare(
    "SELECT image_data, image_mime FROM tickets WHERE ticket_number = ?",
  )
    .bind(ticketNumber)
    .first<ImageRow>();

  const bytes = blobToBytes(row?.image_data);
  const mime = row?.image_mime;
  if (!bytes || (mime !== "image/png" && mime !== "image/jpeg" && mime !== "image/webp")) {
    return notFound();
  }

  return new Response(bytes, {
    status: 200,
    headers: {
      "Content-Type": mime,
      "X-Content-Type-Options": "nosniff",
      "Content-Security-Policy": IMAGE_CSP,
      "Cache-Control": "private, no-store",
    },
  });
}

async function handleAdminStatus(
  request: Request,
  env: Env,
  secret: string,
  ticketNumber: string,
): Promise<Response> {
  if (!(await isAdminAuthenticated(request, secret))) {
    return new Response("Unauthorized", { status: 401 });
  }
  if (!TICKET_PATTERN.test(ticketNumber)) {
    return notFound();
  }

  let status = "";
  try {
    const form = await request.formData();
    status = formValue(form, "status");
  } catch {
    status = "";
  }
  if (status !== "open" && status !== "resolved") {
    return new Response("Invalid status", { status: 400 });
  }

  const result = await env.DB.prepare("UPDATE tickets SET status = ? WHERE ticket_number = ?")
    .bind(status, ticketNumber)
    .run();
  if ((result.meta.changes ?? 0) === 0) {
    return notFound();
  }

  return new Response(null, {
    status: 303,
    headers: { Location: "/admin", "Cache-Control": "private, no-store" },
  });
}

function blobToBytes(value: unknown): Uint8Array | null {
  if (value == null) return null;
  if (value instanceof Uint8Array) return value;
  if (value instanceof ArrayBuffer) return new Uint8Array(value);
  if (ArrayBuffer.isView(value)) {
    return new Uint8Array(value.buffer, value.byteOffset, value.byteLength);
  }
  if (Array.isArray(value)) return Uint8Array.from(value as number[]);
  return null;
}
