#!/usr/bin/env node
/**
 * Isolated Unit 3 historical marking-alignment remediation checks.
 *
 * Modes:
 *   inventory   - classify package↔catalogue gaps using anonymised fixture + payload
 *   cover-selftest - exercise legacy_question_key_covers rules without a database
 *
 * Does not write to production. Does not publish.
 */
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const root = path.resolve(__dirname, '../..');

const APPROVED_SHA =
  '25136e09b9cf6a933901499a12f4907d295e096e0778c10580f97dbf1a86f6de';

function sha256(buf) {
  return createHash('sha256').update(buf).digest('hex');
}

function loadJson(rel) {
  return JSON.parse(readFileSync(path.join(root, rel), 'utf8'));
}

function packageTail(packageKey) {
  const parts = String(packageKey).split(':');
  return parts[parts.length - 1] || packageKey;
}

function alnum(value) {
  return String(value).toLowerCase().replace(/[^a-z0-9]/g, '');
}

function stem(value) {
  return alnum(value).replace(/([a-z]*?)[qr]+(?=[0-9])/g, '$1');
}

function letters(value) {
  return alnum(value).replace(/[0-9]/g, '');
}

function trailingNum(value) {
  const m = alnum(value).match(/([0-9]+)$/);
  return m ? Number(m[1]) : null;
}

export function legacyQuestionKeyCovers(activityKey, packageKey, legacyKey) {
  if (!activityKey || !packageKey || !legacyKey) return false;
  const packageL = packageKey.toLowerCase();
  const legacyL = legacyKey.toLowerCase();
  const activityL = activityKey.toLowerCase();
  const pathCovers =
    legacyKey === packageKey ||
    packageKey === `${activityKey}:${legacyKey}` ||
    packageKey.startsWith(`${legacyKey}:`) ||
    packageKey.startsWith(`${activityKey}:${legacyKey}:`) ||
    packageKey.includes(`:${legacyKey}:`) ||
    packageKey.endsWith(`:${legacyKey}`) ||
    legacyL === packageL ||
    packageL === `${activityL}:${legacyL}` ||
    packageL.startsWith(`${legacyL}:`) ||
    packageL.startsWith(`${activityL}:${legacyL}:`) ||
    packageL.includes(`:${legacyL}:`) ||
    packageL.endsWith(`:${legacyL}`);
  if (pathCovers) return true;

  const packageTailAlnum = alnum(packageTail(packageKey));
  const legacyAlnum = alnum(legacyKey);
  if (packageTailAlnum === legacyAlnum) return true;
  if (stem(packageTail(packageKey)) === stem(legacyKey)) return true;

  const pkgLetters = letters(packageTail(packageKey));
  const legLetters = letters(legacyKey);
  const pkgNum = trailingNum(packageTail(packageKey));
  const legNum = trailingNum(legacyKey);
  if (
    pkgNum != null &&
    legNum != null &&
    pkgNum === legNum &&
    pkgLetters.length >= 2 &&
    legLetters.length >= 2 &&
    (legLetters.includes(pkgLetters) || pkgLetters.includes(legLetters))
  ) {
    return true;
  }
  return false;
}

function extractExpected(activity) {
  const out = [];
  for (const block of activity.blocks || []) {
    const type = block?.type;
    if (!['single-choice', 'classification', 'short-response', 'reflection', 'code-editor', 'python-exercise'].includes(type)) {
      continue;
    }
    if (type === 'classification') {
      const qid = block?.content?.questionId || '';
      for (const item of block?.content?.items || []) {
        const cat = String(item?.correctCategoryId || '').trim();
        if (!qid || !item?.id || !cat) continue;
        out.push({
          questionKey: `${qid}:${item.id}`,
          spec: { mode: 'classification', correctCategoryId: item.correctCategoryId },
        });
      }
      continue;
    }
    if (type === 'single-choice') {
      const qid = block?.content?.questionId || '';
      const opt = String(block?.content?.correctOptionId || '').trim();
      if (!qid || !opt) continue;
      out.push({
        questionKey: qid,
        spec: { mode: 'single-choice', correctOptionId: block.content.correctOptionId },
      });
    }
  }
  return out;
}

function inventory(packageDoc, fixture) {
  const byActivity = new Map(fixture.activities.map((a) => [a.stable_key, a]));
  const classes = {
    ok: 0,
    covered_ok: 0,
    covered_missing_marking: 0,
    missing_question: 0,
    mode_mismatch: 0,
    option_mismatch: 0,
    category_mismatch: 0,
  };
  const rows = [];

  for (const activity of packageDoc.activities || []) {
    const activityKey = activity.id;
    const packageVersion = activity.version;
    const cat = byActivity.get(activityKey);
    const version = (cat?.versions || []).find((v) => v.version === packageVersion);
    const questions = version?.questions || [];
    for (const expected of extractExpected(activity)) {
      const exact = questions.find((q) => q.stable_key === expected.questionKey);
      const covering =
        exact ||
        questions.find((q) =>
          legacyQuestionKeyCovers(activityKey, expected.questionKey, q.stable_key)
        );
      let cls = 'missing_question';
      if (!covering) cls = 'missing_question';
      else if (!covering.has_marking) cls = exact ? 'missing_marking' : 'covered_missing_marking';
      else if ((covering.marking_mode || '') !== expected.spec.mode) cls = 'mode_mismatch';
      else if (
        expected.spec.mode === 'single-choice' &&
        String(covering.correctOptionId || '').toLowerCase() !==
          String(expected.spec.correctOptionId || '').toLowerCase()
      ) {
        cls = 'option_mismatch';
      } else if (
        expected.spec.mode === 'classification' &&
        String(covering.correctCategoryId || '').toLowerCase() !==
          String(expected.spec.correctCategoryId || '').toLowerCase()
      ) {
        cls = 'category_mismatch';
      } else {
        cls = exact ? 'ok' : 'covered_ok';
      }
      classes[cls] = (classes[cls] || 0) + 1;
      if (!['ok', 'covered_ok'].includes(cls)) {
        rows.push({
          activityKey,
          packageVersion,
          latestCatalogueVersion: (cat?.versions || []).at(-1)?.version || null,
          expectedQuestionKey: expected.questionKey,
          actualQuestionKey: covering?.stable_key || null,
          markingStatus: cls,
        });
      }
    }
  }

  return { classes, gapCount: rows.length, rows };
}

function coverSelftest() {
  const cases = [
    ['week2-malware-symptoms', 'week2-malware-symptoms:mw-q1', 'MW-Q1', true],
    ['week4-motivations-learning', 'week4-motivations-learning:mot-kc1', 'MOTKC1', true],
    ['week6-legislation-retrieval', 'week6-legislation-retrieval:lrq1', 'LR1', true],
    ['week7-session2-retrieval', 'week7-session2-retrieval:s2-1', 'S2R1', true],
    ['week2-ocr-question-practice', 'week2-ocr-question-practice:ocr-q1', 'W2OCR-Q01', true],
    ['foundations-data', 'FOUND-DATA-001:item-a', 'FOUND-DATA-001', true],
    ['week5-ransomware-companion', 'week5-ransomware-companion:spot:spot-1', 'RC1', false],
  ];
  const failed = [];
  for (const [activity, pkg, legacy, expected] of cases) {
    const actual = legacyQuestionKeyCovers(activity, pkg, legacy);
    if (actual !== expected) failed.push({ activity, pkg, legacy, expected, actual });
  }
  return { passed: failed.length === 0, failed };
}

function main() {
  const mode = process.argv[2] || 'inventory';
  if (mode === 'cover-selftest') {
    const result = coverSelftest();
    console.log(JSON.stringify(result, null, 2));
    process.exit(result.passed ? 0 : 1);
  }

  if (mode !== 'inventory') {
    console.error(`Unknown mode: ${mode}`);
    process.exit(2);
  }

  const payloadPath = 'supabase/data/generated/unit3-week8-publication-payload.json';
  const fixturePath =
    'supabase/data/fixtures/unit3-marking-alignment/anonymised-catalogue.json';
  const raw = readFileSync(path.join(root, payloadPath));
  const digest = sha256(raw);
  if (digest !== APPROVED_SHA) {
    console.error(`Payload SHA mismatch: ${digest} != ${APPROVED_SHA}`);
    process.exit(1);
  }
  const packageDoc = JSON.parse(raw.toString('utf8'));
  const fixture = loadJson(fixturePath);
  // Inventory uses live 0.2.45 activity versions from fixture; Week 8 payload may
  // declare newer versions for some activities. Report both package SHA and gap classes.
  const report = inventory(packageDoc, fixture);
  console.log(
    JSON.stringify(
      {
        payloadSha256: digest,
        activityCount: packageDoc.activities?.length ?? 0,
        weekCount: packageDoc.weeks?.length ?? 0,
        sessionCount: packageDoc.sessions?.length ?? 0,
        ...report,
        sampleGaps: report.rows.slice(0, 20),
      },
      null,
      2
    )
  );
}

main();
