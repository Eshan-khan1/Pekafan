import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import fs from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { after, before, test } from "node:test";
import { fileURLToPath } from "node:url";

const WORKER_DIR = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const ADMIN_SECRET = "test-admin-secret-123";
const IP_HASH_SALT = "test-ip-salt-456";
const TICKET_RE = /^PKF-[23456789A-HJ-NP-Z]{8}$/;
const PNG_BYTES = Buffer.from(
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==",
  "base64",
);

/** @type {string} */
let tmpDir;
/** @type {string} */
let persistDir;
/** @type {import("node:child_process").ChildProcess | null} */
let primaryServer = null;
/** @type {import("node:child_process").ChildProcess | null} */
let emptySecretServer = null;
/** @type {string} */
let baseUrl;
/** @type {string} */
let imageTicketNumber;
const spawned = new Set();

function getFreePort() {
  return new Promise((resolve, reject) => {
    const server = net.createServer();
    server.listen(0, "127.0.0.1", () => {
      const address = server.address();
      if (!address || typeof address === "string") {
        server.close();
        reject(new Error("Failed to allocate a free TCP port"));
        return;
      }
      const { port } = address;
      server.close((error) => {
        if (error) reject(error);
        else resolve(port);
      });
    });
    server.on("error", reject);
  });
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function writeEnvFile(filePath, values) {
  const body = Object.entries(values)
    .map(([key, value]) => `${key}=${value}`)
    .join("\n");
  fs.writeFileSync(filePath, `${body}\n`, "utf8");
}

function applyMigrations(targetPersistDir) {
  const result = spawnSync(
    "npx",
    [
      "wrangler",
      "d1",
      "migrations",
      "apply",
      "pekafan-reports",
      "--local",
      "--persist-to",
      targetPersistDir,
      "--force",
    ],
    {
      cwd: WORKER_DIR,
      encoding: "utf8",
      env: { ...process.env, CI: "true", WRANGLER_SEND_METRICS: "false" },
    },
  );
  if (result.status !== 0) {
    throw new Error(
      `D1 migrations failed (${result.status}):\n${result.stdout}\n${result.stderr}`,
    );
  }
}

function killProcessGroup(child, signal) {
  if (!child?.pid) return;
  try {
    process.kill(-child.pid, signal);
  } catch {
    try {
      child.kill(signal);
    } catch {
      // Process already exited.
    }
  }
}

async function stopServer(child) {
  if (!child) return;
  spawned.delete(child);
  if (child.exitCode !== null || child.signalCode !== null) return;

  const exited = new Promise((resolve) => {
    child.once("exit", resolve);
  });
  killProcessGroup(child, "SIGTERM");
  const timedOut = await Promise.race([exited.then(() => false), sleep(5000).then(() => true)]);
  if (timedOut) {
    killProcessGroup(child, "SIGKILL");
    await Promise.race([exited, sleep(2000)]);
  }
}

function stopAllServersSync() {
  for (const child of spawned) {
    killProcessGroup(child, "SIGKILL");
  }
  spawned.clear();
}

process.on("exit", stopAllServersSync);

async function startWrangler({ persistTo, envFile, vars, readyStatus }) {
  const port = await getFreePort();
  const inspectorPort = await getFreePort();
  const args = [
    "wrangler",
    "dev",
    "--local",
    "--ip",
    "127.0.0.1",
    "--port",
    String(port),
    "--inspector-port",
    String(inspectorPort),
    "--persist-to",
    persistTo,
    "--env-file",
    envFile,
    "--show-interactive-dev-session=false",
    "--types=false",
  ];
  for (const [key, value] of Object.entries(vars)) {
    args.push("--var", `${key}:${value}`);
  }

  let logs = "";
  const child = spawn("npx", args, {
    cwd: WORKER_DIR,
    detached: true,
    stdio: ["ignore", "pipe", "pipe"],
    env: {
      ...process.env,
      CI: "true",
      WRANGLER_SEND_METRICS: "false",
      BROWSER: "none",
    },
  });
  spawned.add(child);
  child.stdout.on("data", (chunk) => {
    logs += chunk.toString();
  });
  child.stderr.on("data", (chunk) => {
    logs += chunk.toString();
  });
  child.on("exit", (code, signal) => {
    if (code && code !== 0) {
      logs += `\nwrangler exited with code ${code}${signal ? ` signal ${signal}` : ""}`;
    }
  });

  const url = `http://127.0.0.1:${port}`;
  const deadline = Date.now() + 60_000;
  while (Date.now() < deadline) {
    if (child.exitCode !== null) {
      throw new Error(`wrangler dev exited before becoming ready:\n${logs}`);
    }
    try {
      const response = await fetch(`${url}/admin`);
      if (response.status === readyStatus) {
        return { child, url, logs: () => logs };
      }
    } catch {
      // Server is not listening yet.
    }
    await sleep(250);
  }
  await stopServer(child);
  throw new Error(`Timed out waiting for wrangler dev on ${url}:\n${logs}`);
}

function clientHeaders(ip) {
  // Local Miniflare always injects CF-Connecting-IP from the socket unless the
  // client supplies one. The worker prefers CF-Connecting-IP over X-Forwarded-For,
  // so both headers carry the same simulated client IP.
  return {
    "CF-Connecting-IP": ip,
    "X-Forwarded-For": ip,
  };
}

async function postReport({ description, contactEmail, website, screenshot, ip }) {
  const form = new FormData();
  if (description !== undefined) form.set("description", description);
  if (contactEmail !== undefined) form.set("contact_email", contactEmail);
  if (website !== undefined) form.set("website", website);
  if (screenshot) {
    form.set(
      "screenshot",
      new Blob([screenshot.bytes], { type: screenshot.type }),
      screenshot.filename,
    );
  }
  return fetch(`${baseUrl}/api/reports`, {
    method: "POST",
    body: form,
    headers: clientHeaders(ip),
  });
}

async function adminGet(pathname, { cookie, bearer } = {}) {
  const headers = {};
  if (cookie) headers.Cookie = cookie;
  if (bearer) headers.Authorization = `Bearer ${bearer}`;
  return fetch(`${baseUrl}${pathname}`, { headers });
}

before(async () => {
  tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "pekafan-report-test-"));
  persistDir = path.join(tmpDir, "primary");
  fs.mkdirSync(persistDir, { recursive: true });

  const envFile = path.join(tmpDir, "primary.env");
  writeEnvFile(envFile, {
    ADMIN_SECRET,
    IP_HASH_SALT,
    ALLOW_LOCALHOST_CORS: "true",
  });

  applyMigrations(persistDir);
  const started = await startWrangler({
    persistTo: persistDir,
    envFile,
    vars: {
      ADMIN_SECRET,
      IP_HASH_SALT,
      ALLOW_LOCALHOST_CORS: "true",
    },
    readyStatus: 401,
  });
  primaryServer = started.child;
  baseUrl = started.url;
});

after(async () => {
  await stopServer(emptySecretServer);
  emptySecretServer = null;
  await stopServer(primaryServer);
  primaryServer = null;
  if (tmpDir) {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test("1. success without image returns 201 and a ticket number", async () => {
  const response = await postReport({
    description: "The player froze after opening settings.",
    contactEmail: "fan@example.com",
    ip: "203.0.113.11",
  });
  assert.equal(response.status, 201);
  const body = await response.json();
  assert.equal(body.ok, true);
  assert.match(body.ticketNumber, TICKET_RE);
  assert.equal(typeof body.createdAt, "string");
  assert.ok(!Number.isNaN(Date.parse(body.createdAt)));
});

test("2. success with a valid PNG stores and serves the image", async () => {
  const response = await postReport({
    description: "Screenshot of the crash dialog is attached.",
    ip: "203.0.113.12",
    screenshot: { bytes: PNG_BYTES, type: "image/png", filename: "crash.png" },
  });
  assert.equal(response.status, 201);
  const body = await response.json();
  assert.equal(body.ok, true);
  assert.match(body.ticketNumber, TICKET_RE);
  imageTicketNumber = body.ticketNumber;

  const imageResponse = await adminGet(`/admin/tickets/${imageTicketNumber}/image`, {
    bearer: ADMIN_SECRET,
  });
  assert.equal(imageResponse.status, 200);
  assert.equal(imageResponse.headers.get("Content-Type"), "image/png");
  assert.equal(imageResponse.headers.get("X-Content-Type-Options"), "nosniff");
  assert.equal(imageResponse.headers.get("Content-Security-Policy"), "default-src 'none'");
  assert.equal(imageResponse.headers.get("Cache-Control"), "private, no-store");
  const served = Buffer.from(await imageResponse.arrayBuffer());
  assert.deepEqual(served, PNG_BYTES);
});

test("3. fake image payloads labeled as PNG or JPEG return 400", async () => {
  const svgResponse = await postReport({
    description: "Trying to upload an SVG disguised as PNG.",
    ip: "203.0.113.13",
    screenshot: {
      bytes: Buffer.from('<svg xmlns="http://www.w3.org/2000/svg"></svg>'),
      type: "image/png",
      filename: "fake.png",
    },
  });
  assert.equal(svgResponse.status, 400);

  const textResponse = await postReport({
    description: "Trying to upload plain text disguised as JPEG.",
    ip: "203.0.113.14",
    screenshot: {
      bytes: Buffer.from("this is not a jpeg"),
      type: "image/jpeg",
      filename: "fake.jpg",
    },
  });
  assert.equal(textResponse.status, 400);
});

test("4. oversized image with PNG magic bytes is rejected", async () => {
  const oversized = Buffer.alloc(1_000_001, 0);
  PNG_BYTES.copy(oversized, 0);
  const response = await postReport({
    description: "This screenshot is larger than the one megabyte limit.",
    ip: "203.0.113.15",
    screenshot: { bytes: oversized, type: "image/png", filename: "huge.png" },
  });
  assert.ok(
    response.status === 400 || response.status === 413,
    `expected 400 or 413, got ${response.status}`,
  );
});

test("5. missing, empty, or too-short description returns 400", async () => {
  const missing = await postReport({ ip: "203.0.113.16" });
  assert.equal(missing.status, 400);

  const empty = await postReport({ description: "", ip: "203.0.113.16" });
  assert.equal(empty.status, 400);

  const short = await postReport({ description: "abcd", ip: "203.0.113.16" });
  assert.equal(short.status, 400);
});

test("6. honeypot website field returns 400 and is not stored", async () => {
  const marker = "honeypot-should-not-appear-on-admin-dashboard";
  const response = await postReport({
    description: marker,
    website: "https://spam.example",
    ip: "203.0.113.17",
  });
  assert.equal(response.status, 400);

  const admin = await adminGet("/admin", { bearer: ADMIN_SECRET });
  assert.equal(admin.status, 200);
  const html = await admin.text();
  assert.equal(html.includes(marker), false);
});

test("7. per-IP rate limit allows 5 submissions then returns 429", async () => {
  const ip = "198.51.100.77";
  for (let i = 1; i <= 5; i++) {
    const response = await postReport({
      description: `Rate limit probe submission number ${i}.`,
      ip,
    });
    assert.equal(response.status, 201, `submission ${i} should succeed`);
  }
  const sixth = await postReport({
    description: "Rate limit probe submission number 6.",
    ip,
  });
  assert.equal(sixth.status, 429);
});

test("8. unauthorized admin access returns 401", async () => {
  const noAuth = await adminGet("/admin");
  assert.equal(noAuth.status, 401);

  const wrongBearer = await adminGet("/admin", { bearer: "wrong-secret" });
  assert.equal(wrongBearer.status, 401);

  assert.ok(imageTicketNumber, "image ticket from test 2 is required");
  const imageNoAuth = await adminGet(`/admin/tickets/${imageTicketNumber}/image`);
  assert.equal(imageNoAuth.status, 401);
});

test("9. admin cookie login lists tickets and toggles status", async () => {
  const created = await postReport({
    description: "Ticket used to verify admin login and status toggle.",
    ip: "203.0.113.19",
  });
  assert.equal(created.status, 201);
  const { ticketNumber } = await created.json();

  const loginForm = new FormData();
  loginForm.set("password", ADMIN_SECRET);
  const login = await fetch(`${baseUrl}/admin/login`, {
    method: "POST",
    body: loginForm,
    redirect: "manual",
  });
  assert.equal(login.status, 303);
  const setCookie = login.headers.getSetCookie?.()[0] ?? login.headers.get("set-cookie");
  assert.ok(setCookie, "expected Set-Cookie on successful login");
  assert.match(setCookie, /HttpOnly/i);
  assert.match(setCookie, /SameSite=Strict/i);
  const cookie = setCookie.split(";")[0];

  const dashboard = await adminGet("/admin", { cookie });
  assert.equal(dashboard.status, 200);
  const html = await dashboard.text();
  assert.match(html, new RegExp(ticketNumber));

  const statusForm = new FormData();
  statusForm.set("status", "resolved");
  const toggle = await fetch(`${baseUrl}/admin/tickets/${ticketNumber}/status`, {
    method: "POST",
    body: statusForm,
    headers: { Cookie: cookie },
    redirect: "manual",
  });
  assert.equal(toggle.status, 303);

  const afterToggle = await adminGet("/admin", { cookie });
  assert.equal(afterToggle.status, 200);
  const afterHtml = await afterToggle.text();
  const ticketBlock = afterHtml.split(`<h2>${ticketNumber}</h2>`)[1] ?? "";
  assert.match(ticketBlock, /resolved/);
});

test("10. XSS payloads are escaped on the admin dashboard", async () => {
  const payload = '<script>alert("xss")</script><img src=x onerror=alert(1)>';
  const created = await postReport({
    description: payload,
    ip: "203.0.113.20",
  });
  assert.equal(created.status, 201);

  const dashboard = await adminGet("/admin", { bearer: ADMIN_SECRET });
  assert.equal(dashboard.status, 200);
  const html = await dashboard.text();
  assert.match(html, /&lt;script&gt;/);
  assert.equal(html.includes("<script>alert"), false);
  assert.equal(html.includes("<img src=x"), false);
});

test("11. CORS allows the GitHub Pages origin and rejects others", async () => {
  const allowed = await fetch(`${baseUrl}/api/reports`, {
    method: "OPTIONS",
    headers: { Origin: "https://eshan-khan1.github.io" },
  });
  assert.equal(
    allowed.headers.get("Access-Control-Allow-Origin"),
    "https://eshan-khan1.github.io",
  );

  const denied = await fetch(`${baseUrl}/api/reports`, {
    method: "OPTIONS",
    headers: { Origin: "https://evil.example.com" },
  });
  assert.equal(denied.headers.get("Access-Control-Allow-Origin"), null);
});

test("12. empty ADMIN_SECRET fails closed with 503", async () => {
  const emptyPersist = path.join(tmpDir, "empty-secret");
  fs.mkdirSync(emptyPersist, { recursive: true });
  const envFile = path.join(tmpDir, "empty-secret.env");
  writeEnvFile(envFile, {
    ADMIN_SECRET: "",
    IP_HASH_SALT,
    ALLOW_LOCALHOST_CORS: "true",
  });
  applyMigrations(emptyPersist);

  const started = await startWrangler({
    persistTo: emptyPersist,
    envFile,
    vars: {
      ADMIN_SECRET: "",
      IP_HASH_SALT,
      ALLOW_LOCALHOST_CORS: "true",
    },
    readyStatus: 503,
  });
  emptySecretServer = started.child;
  try {
    const response = await fetch(`${started.url}/admin`);
    assert.equal(response.status, 503);
  } finally {
    await stopServer(emptySecretServer);
    emptySecretServer = null;
  }
});
