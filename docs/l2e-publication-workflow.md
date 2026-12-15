# L2E publication workflow (backend)

Companion to the hub document
`Emerging-Digital-Technologies-Hub/docs/publication-workflow.md`.

Established by catalogue **0.3.51** (PR #95) and **0.3.52** (PR #96).

## Role of this repository

- Authoritative published packages live in `platform.curriculum_publications`.
- L2E week releases are shipped as **reviewed SQL migrations** that embed the
  hub package JSON (not Admin “Publish to Platform” for these releases).
- Generators under `scripts/import/` do not deploy. They produce reviewable
  artefacts; L2E publish migrations are hand-assembled from the same pattern as
  prior L2E releases.

## Preparing a release

1. Take the reviewed hub `package.json` (version already bumped).
2. Write minified JSON to
   `supabase/data/generated/l2e-…-<version>.package.json` and force-add it
   (`supabase/data/generated/*` is gitignored).
3. Optionally write `…activity-ids.txt` for review.
4. Add `scripts/ops/tests/l2e-catalogue-alignment.test.mjs` coverage for the
   new fixture.
5. Create `supabase/migrations/YYYYMMDDHHMMSS_publish_l2e_…_<version>.sql`:
   - Dollar-quote tag unique and **closed** (`$tag$…$tag$`).
   - Refuse unless current published version matches expectation.
   - `preserve_entity_visibility_statuses`.
   - `assert_package_marking_coverage`.
   - Build learner package; insert publication; project catalogue.
   - Idempotent `L2E-DELIVERY-A` assignment provisioning.
6. Update `CHANGELOG.md`.

## Validation

```bash
node --test scripts/ops/tests/l2e-catalogue-alignment.test.mjs
python3 scripts/validation/validate_repository.py
# PR CI: Repository Validation, Ops Script Tests, Database Tests
```

Database Tests run `supabase start` (applies all migrations). A broken
dollar-quote or coverage assert fails that job — fix before merge.

## Hosted apply

After merge to `main`:

```bash
npx supabase db query --remote --yes -f supabase/migrations/<file>.sql
```

**Migration repair** is conditional: use
`npx supabase migration repair --status applied --yes --remote <version>`
only when the statement succeeded but history was not recorded.

Verify read-only: published `package_version`, activity/week counts, week
statuses (especially new weeks `planned` and preserved administrator posts),
assignment counts for `L2E-DELIVERY-A`, and learner-package key leakage.

## What not to do

- Do not use Supabase MCP for routine L2E content publication.
- Do not request production write access during local authoring.
- Do not bypass CI or apply unreviewed SQL.
- Do not disable RLS, reset production, or rewrite student records.
- Do not require a catalogue bump for pure platform maintenance.

See also `docs/migrations.md`, `docs/content-publication.md`,
`docs/backend-publication.md`.
