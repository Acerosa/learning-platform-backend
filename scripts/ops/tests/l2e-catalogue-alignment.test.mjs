/**
 * Contract: curriculum packages must be able to produce an authoritative
 * marking-spec manifest matching catalogue projection rules
 * (classification → questionId:itemId).
 *
 * Fixture mirrors the L2E expanded Weeks 2–3 failure mode without hosting state.
 */

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "../../..");
const PKG_PATH = join(
  ROOT,
  "supabase/data/generated/l2e-expanded-weeks-0.3.13.package.json"
);
const WEEKS911_PKG_PATH = join(
  ROOT,
  "supabase/data/generated/l2e-weeks-9-11-0.3.40.package.json"
);
const CONTENT_REVIEW_PKG_PATH = join(
  ROOT,
  "supabase/data/generated/l2e-student-facing-content-review-0.3.41.package.json"
);
const WEEK12_PKG_PATH = join(
  ROOT,
  "supabase/data/generated/l2e-week-12-0.3.42.package.json"
);
const WEEKS1314_PKG_PATH = join(
  ROOT,
  "supabase/data/generated/l2e-weeks-13-14-0.3.51.package.json"
);
const WEEKS1517_PKG_PATH = join(
  ROOT,
  "supabase/data/generated/l2e-weeks-15-17-0.3.52.package.json"
);

const SERVER_MARKED = new Set([
  "single-choice",
  "classification",
  "short-response",
  "reflection",
  "code-editor",
  "python-exercise",
  "drag-drop"
]);

function markingManifest(pkg) {
  const issues = [];
  const keys = new Set();
  const activityPairs = new Set();
  for (const activity of pkg.activities || []) {
    const pair = `${activity.id}@${activity.version}`;
    if (activityPairs.has(pair)) issues.push(`duplicate ${pair}`);
    activityPairs.add(pair);
    for (const block of activity.blocks || []) {
      if (!SERVER_MARKED.has(block.type)) continue;
      const content = block.content || {};
      const qid = String(content.questionId || "").trim();
      if (!qid) {
        issues.push(`${pair} missing questionId for ${block.type}`);
        continue;
      }
      if (block.type === "classification" || block.type === "drag-drop") {
        for (const item of content.items || []) {
          const key = `${qid}:${item.id}`;
          if (keys.has(key)) issues.push(`duplicate key ${key}`);
          keys.add(key);
        }
      } else {
        if (keys.has(qid)) issues.push(`duplicate key ${qid}`);
        keys.add(qid);
      }
    }
  }
  return { issues, keys, activityPairs };
}

test("generated L2E 0.3.13 package produces a coherent marking manifest", () => {
  const pkg = JSON.parse(readFileSync(PKG_PATH, "utf8"));
  const { issues, keys, activityPairs } = markingManifest(pkg);
  assert.equal(issues.length, 0, issues.join("\n"));
  assert.equal(activityPairs.size, 39);
  assert.ok(keys.has("week-1-digital-match:d-iot"));
  assert.ok(keys.has("week-2-iot-sectors-q:s1"));
  assert.ok(keys.has("week-2-starter-q1"));
  assert.ok(keys.has("week-3-local-q:l1"));
  assert.ok(keys.has("week-3-models-q:m1"));
  assert.ok(keys.has("week-3-starter-q1"));
  assert.ok(activityPairs.has("week-2-reflection@0.1.1"));
  assert.ok(activityPairs.has("week-2-starter@0.1.0"));
  assert.ok(activityPairs.has("week-3-local-vs-cloud@0.1.0"));
});

test("generated L2E package excludes stale Weeks 2–3 catalogue ids", () => {
  const pkg = JSON.parse(readFileSync(PKG_PATH, "utf8"));
  const ids = new Set(pkg.activities.map((a) => a.id));
  for (const stale of [
    "week-2-classify",
    "week-2-outline",
    "week-2-retrieval",
    "week-3-classify",
    "week-3-outline",
    "week-3-retrieval"
  ]) {
    assert.equal(ids.has(stale), false, stale);
  }
});

test("publication rejects package/catalogue mismatch signals in fixture", () => {
  const pkg = JSON.parse(readFileSync(PKG_PATH, "utf8"));
  const broken = structuredClone(pkg);
  const activity = broken.activities.find((a) => a.id === "week-2-starter");
  const block = activity.blocks.find((b) => b.type === "single-choice");
  delete block.content.questionId;
  const { issues } = markingManifest(broken);
  assert.ok(issues.some((i) => i.includes("missing questionId")));
});

test("generated L2E 0.3.40 Weeks 9-11 package produces a coherent marking manifest", () => {
  const pkg = JSON.parse(readFileSync(WEEKS911_PKG_PATH, "utf8"));
  const { issues, keys, activityPairs } = markingManifest(pkg);
  assert.equal(issues.length, 0, issues.join("\n"));
  assert.equal(activityPairs.size, 247);
  assert.equal(pkg.version, "0.3.40");
  assert.equal(pkg.activities.filter((a) => a.id.startsWith("week-9-")).length, 25);
  assert.equal(pkg.activities.filter((a) => a.id.startsWith("week-10-")).length, 25);
  assert.equal(pkg.activities.filter((a) => a.id.startsWith("week-11-")).length, 25);
  assert.deepEqual(
    pkg.weeks.map((week) => [week.id, week.metadata.status]),
    [
      ["week-1", "available"],
      ["week-2", "available"],
      ["week-3", "available"],
      ["week-4", "available"],
      ["week-5", "available"],
      ["week-6", "available"],
      ["week-7", "available"],
      ["week-8", "available"],
      ["week-9", "available"],
      ["week-10", "available"],
      ["week-11", "available"]
    ]
  );
  assert.ok(keys.has("week-9-starter-q1"));
  assert.ok(keys.has("week-9-problem-objective-solution-q1:x1"));
  assert.ok(keys.has("week-9-reflection-q"));
  assert.ok(keys.has("week-10-starter-q1"));
  assert.ok(keys.has("week-10-productivity-vs-efficiency-q:x1"));
  assert.ok(keys.has("week-10-reflection-q"));
  assert.ok(keys.has("week-11-starter-q1"));
  assert.ok(keys.has("week-11-measure-ways-q1:w1"));
  assert.ok(keys.has("week-11-reflection-q"));
  assert.ok(activityPairs.has("week-8-starter@0.1.0"));
  assert.ok(activityPairs.has("week-9-reflection@0.1.0"));
  assert.ok(activityPairs.has("week-10-reflection@0.1.0"));
  assert.ok(activityPairs.has("week-11-reflection@0.1.0"));
});

test("generated L2E 0.3.41 student-facing content review package preserves ids and marking", () => {
  const pkg = JSON.parse(readFileSync(CONTENT_REVIEW_PKG_PATH, "utf8"));
  const baseline = JSON.parse(readFileSync(WEEKS911_PKG_PATH, "utf8"));
  const { issues, keys, activityPairs } = markingManifest(pkg);
  assert.equal(issues.length, 0, issues.join("\n"));
  assert.equal(activityPairs.size, 247);
  assert.equal(pkg.version, "0.3.41");
  assert.deepEqual(
    pkg.activities.map((a) => a.id).sort(),
    baseline.activities.map((a) => a.id).sort()
  );
  assert.deepEqual(
    pkg.weeks.map((week) => [week.id, week.metadata.status]),
    [
      ["week-1", "available"],
      ["week-2", "available"],
      ["week-3", "available"],
      ["week-4", "available"],
      ["week-5", "available"],
      ["week-6", "available"],
      ["week-7", "available"],
      ["week-8", "available"],
      ["week-9", "available"],
      ["week-10", "available"],
      ["week-11", "available"]
    ]
  );
  assert.ok(keys.has("week-8-starter-q1"));
  assert.ok(keys.has("week-9-starter-q1"));
  assert.ok(keys.has("week-10-starter-q1"));
  assert.ok(keys.has("week-11-starter-q1"));
});

test("generated L2E 0.3.42 Week 12 package adds costs and drawbacks without changing earlier ids", () => {
  const pkg = JSON.parse(readFileSync(WEEK12_PKG_PATH, "utf8"));
  const baseline = JSON.parse(readFileSync(CONTENT_REVIEW_PKG_PATH, "utf8"));
  const { issues, keys, activityPairs } = markingManifest(pkg);
  assert.equal(issues.length, 0, issues.join("\n"));
  assert.equal(activityPairs.size, 272);
  assert.equal(pkg.version, "0.3.42");
  assert.equal(pkg.activities.filter((a) => a.id.startsWith("week-12-")).length, 25);
  const previousIds = baseline.activities.map((a) => a.id).sort();
  const carriedIds = pkg.activities.map((a) => a.id).filter((id) => !id.startsWith("week-12-")).sort();
  assert.deepEqual(carriedIds, previousIds);
  assert.deepEqual(
    pkg.weeks.map((week) => [week.id, week.metadata.status]),
    [
      ["week-1", "available"],
      ["week-2", "available"],
      ["week-3", "available"],
      ["week-4", "available"],
      ["week-5", "available"],
      ["week-6", "available"],
      ["week-7", "available"],
      ["week-8", "available"],
      ["week-9", "available"],
      ["week-10", "available"],
      ["week-11", "available"],
      ["week-12", "available"]
    ]
  );
  assert.ok(keys.has("week-12-starter-q1"));
  assert.ok(keys.has("week-12-classify-costs-q1:c1"));
  assert.ok(keys.has("week-12-compare-q1:f1"));
  assert.ok(keys.has("week-12-reflection-q"));
  assert.ok(activityPairs.has("week-11-reflection@0.1.0"));
  assert.ok(activityPairs.has("week-12-reflection@0.1.0"));
  for (const id of previousIds) {
    const before = baseline.activities.find((a) => a.id === id);
    const after = pkg.activities.find((a) => a.id === id);
    assert.deepEqual(after, before, id);
  }
});

test("generated L2E 0.3.51 Weeks 13-14 package adds risks and legal-ethical content without dropping earlier ids", () => {
  const pkg = JSON.parse(readFileSync(WEEKS1314_PKG_PATH, "utf8"));
  const baseline = JSON.parse(readFileSync(WEEK12_PKG_PATH, "utf8"));
  const { issues, keys, activityPairs } = markingManifest(pkg);
  assert.equal(issues.length, 0, issues.join("\n"));
  assert.equal(activityPairs.size, 322);
  assert.equal(pkg.version, "0.3.51");
  assert.equal(pkg.activities.filter((a) => a.id.startsWith("week-13-")).length, 25);
  assert.equal(pkg.activities.filter((a) => a.id.startsWith("week-14-")).length, 25);
  const previousIds = baseline.activities.map((a) => a.id).sort();
  const carriedIds = pkg.activities
    .map((a) => a.id)
    .filter((id) => !id.startsWith("week-13-") && !id.startsWith("week-14-"))
    .sort();
  assert.deepEqual(carriedIds, previousIds);
  assert.equal(pkg.weeks.length, 14);
  assert.equal(
    pkg.weeks.find((week) => week.id === "week-13")?.metadata?.status,
    "planned"
  );
  assert.equal(
    pkg.weeks.find((week) => week.id === "week-14")?.metadata?.status,
    "planned"
  );
  assert.ok(keys.has("week-13-starter-q1"));
  assert.ok(keys.has("week-13-cost-vs-risk-q1:r1"));
  assert.ok(keys.has("week-13-reflection-q"));
  assert.ok(keys.has("week-14-starter-q1"));
  assert.ok(keys.has("week-14-legal-ethical-both-q1:le1"));
  assert.ok(keys.has("week-14-reflection-q"));
  assert.ok(activityPairs.has("week-12-reflection@0.1.0"));
  assert.ok(activityPairs.has("week-13-reflection@0.1.0"));
  assert.ok(activityPairs.has("week-14-reflection@0.1.0"));
});

test("generated L2E 0.3.52 Weeks 15-17 package adds sector research uses and impacts without dropping earlier ids", () => {
  const pkg = JSON.parse(readFileSync(WEEKS1517_PKG_PATH, "utf8"));
  const baseline = JSON.parse(readFileSync(WEEKS1314_PKG_PATH, "utf8"));
  const { issues, keys, activityPairs } = markingManifest(pkg);
  assert.equal(issues.length, 0, issues.join("\n"));
  assert.equal(activityPairs.size, 397);
  assert.equal(pkg.version, "0.3.52");
  assert.equal(pkg.activities.filter((a) => a.id.startsWith("week-15-")).length, 25);
  assert.equal(pkg.activities.filter((a) => a.id.startsWith("week-16-")).length, 25);
  assert.equal(pkg.activities.filter((a) => a.id.startsWith("week-17-")).length, 25);
  const previousIds = baseline.activities.map((a) => a.id).sort();
  const carriedIds = pkg.activities
    .map((a) => a.id)
    .filter(
      (id) =>
        !id.startsWith("week-15-") &&
        !id.startsWith("week-16-") &&
        !id.startsWith("week-17-")
    )
    .sort();
  assert.deepEqual(carriedIds, previousIds);
  assert.equal(pkg.weeks.length, 17);
  assert.equal(
    pkg.weeks.find((week) => week.id === "week-15")?.metadata?.status,
    "planned"
  );
  assert.equal(
    pkg.weeks.find((week) => week.id === "week-16")?.metadata?.status,
    "planned"
  );
  assert.equal(
    pkg.weeks.find((week) => week.id === "week-17")?.metadata?.status,
    "planned"
  );
  assert.ok(keys.has("week-15-sector-or-organisation-q1"));
  assert.ok(keys.has("week-15-reflection-q"));
  assert.ok(keys.has("week-16-starter-q1"));
  assert.ok(keys.has("week-16-reflection-q"));
  assert.ok(keys.has("week-17-starter-q1"));
  assert.ok(keys.has("week-17-reflection-q"));
  assert.ok(activityPairs.has("week-14-reflection@0.1.0"));
  assert.ok(activityPairs.has("week-15-reflection@0.1.0"));
  assert.ok(activityPairs.has("week-16-reflection@0.1.0"));
  assert.ok(activityPairs.has("week-17-reflection@0.1.0"));
});
