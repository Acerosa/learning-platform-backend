#!/usr/bin/env node
/**
 * Non-mutating curriculum publication preflight via
 * admin_api.validate_curriculum_publication_preflight.
 *
 * Reuses authoritative backend validators (package structure including
 * block-id uniqueness, hub/course context, semver gates, marking coverage
 * and alignment). Does not publish, modify drafts, or write learner rows.
 *
 * Required env: SUPABASE_URL, SUPABASE_ANON_KEY (or PUBLISHABLE),
 * STAFF_QA_EMAIL, STAFF_QA_PASSWORD.
 * Args: --package <path> --hub <code> --course <key> --version <semver>
 */
import { createRequire } from "node:module";
import { readFileSync, existsSync } from "node:fs";
import { resolve } from "node:path";

const require = createRequire(import.meta.url);
const { createClient } = require("@supabase/supabase-js");

function arg(name, fallback = "") {
  const i = process.argv.indexOf(`--${name}`);
  if (i >= 0 && process.argv[i + 1]) return process.argv[i + 1];
  return fallback;
}

function loadEnvFile(path) {
  if (!existsSync(path)) return;
  for (const raw of readFileSync(path, "utf8").split(/\r?\n/)) {
    const line = raw.trim();
    if (!line || line.startsWith("#")) continue;
    const eq = line.indexOf("=");
    if (eq <= 0) continue;
    const n = line.slice(0, eq).trim();
    if (n === "SUPABASE_SERVICE_ROLE_KEY" || n === "SERVICE_ROLE_KEY") continue;
    let v = line.slice(eq + 1).trim();
    if (
      (v.startsWith('"') && v.endsWith('"')) ||
      (v.startsWith("'") && v.endsWith("'"))
    ) {
      v = v.slice(1, -1);
    }
    if (!String(process.env[n] || "").trim()) process.env[n] = v;
  }
}

loadEnvFile(resolve(process.cwd(), ".env"));
delete process.env.SUPABASE_SERVICE_ROLE_KEY;
delete process.env.SERVICE_ROLE_KEY;

const packagePath = resolve(arg("package"));
const hub = arg("hub", "tlevel-software-development");
const course = arg("course", "t-level-digital-software-development");
const version = arg("version");
const schemaVersion = arg("schema-version", "0.1.0");
const sourceVersion = arg("source-version", "0.1.0");

if (!packagePath || !existsSync(packagePath) || !version) {
  console.error(
    "Usage: node scripts/ops/validate-curriculum-publication-preflight.mjs --package <path> --version <semver> [--hub ...] [--course ...]"
  );
  process.exit(2);
}

const url = String(process.env.SUPABASE_URL || "").trim();
const key = String(
  process.env.SUPABASE_ANON_KEY ||
    process.env.SUPABASE_PUBLISHABLE_KEY ||
    process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY ||
    ""
).trim();
const email = String(process.env.STAFF_QA_EMAIL || process.env.ADMIN_QA_EMAIL || "").trim();
const password = String(
  process.env.STAFF_QA_PASSWORD || process.env.ADMIN_QA_PASSWORD || ""
).trim();

if (!url || !key || !email || !password) {
  console.error("Missing SUPABASE_URL / anon key / STAFF_QA credentials.");
  process.exit(2);
}

class NoopWebSocket {
  close() {}
  send() {}
  addEventListener() {}
  removeEventListener() {}
  dispatchEvent() {
    return false;
  }
}

const pkg = JSON.parse(readFileSync(packagePath, "utf8"));
const staff = createClient(url, key, {
  auth: { persistSession: false, autoRefreshToken: false },
  realtime: { transport: NoopWebSocket },
});

const { data: authData, error: authErr } = await staff.auth.signInWithPassword({
  email,
  password,
});
if (authErr || !authData?.session?.access_token) {
  console.error(JSON.stringify({ ok: false, error: authErr?.message || "auth failed" }));
  process.exit(6);
}

const { data, error } = await staff
  .schema("admin_api")
  .rpc("validate_curriculum_publication_preflight", {
    p_hub_code: hub,
    p_course_key: course,
    p_package_version: version,
    p_schema_version: schemaVersion,
    p_source_package_version: sourceVersion,
    p_package: pkg,
  });

await staff.auth.signOut().catch(() => {});

if (error) {
  console.error(JSON.stringify({ ok: false, rpcError: error.message, code: error.code }, null, 2));
  process.exit(1);
}

console.log(JSON.stringify(data, null, 2));
process.exit(data && data.ok ? 0 : 11);
