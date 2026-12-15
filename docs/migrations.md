# Migration ownership and workflow

## Authority

This repository is the authoritative source for all future shared backend
migrations. Learner hubs must not add, edit or deploy platform migrations.

## Extracted history

The first 18 migrations were copied unchanged from
`tlevel-software-development-hub` at `2e24b1b`. They create the established
identity, curriculum, RLS, API, evidence, delivery and onboarding system and
import the two reference curriculum catalogues.

Do not rewrite, squash, reorder or rename those files. Their content and stable
identifiers are part of compatibility with the existing hosted project.

## Forward-only changes

Create a new timestamped migration for every schema, RLS, API or contract
change. A migration must:

1. preserve existing learner and activity history;
2. use stable and reviewable SQL;
3. update grants/RLS explicitly;
4. add or update pgTAP coverage;
5. document API compatibility;
6. pass a clean local reset and the full test suite.

Generated curriculum SQL must be reviewed before it becomes a migration.
Runtime code does not read JSON manifests directly.

Generated hub-registration SQL follows the same rule. Validate the repository
root `learning-platform-hub.json`, generate into `supabase/data/generated/`,
review the compatibility assertions and lifecycle decision, then add it as a
new migration. Canonical `lp.content` packages use
`generate-content-package-migration.py` the same way; see
`docs/content-publication.md`. The generators do not modify a database or
deploy anything.

L2E teaching-week releases (catalogues such as `0.3.51` / `0.3.52`) use
reviewed publish migrations that embed the hub package. Follow
`docs/l2e-publication-workflow.md`. Hosted apply uses the authorised Supabase
CLI after merge; Supabase MCP is not part of that established path. Migration
repair is conditional after a verified apply when history was not recorded.

## Local validation

```bash
python3 scripts/validation/validate_repository.py
python3 -m unittest discover -s scripts/import/tests -p 'test_*.py'
supabase db reset
supabase test db
```

Forward migration `20260815190000_add_runtime_curriculum_delivery.sql` adds
the learner package RPC and catalogue projection. The Unit 14 `0.2.0` package
seed is local-only (`supabase/data/generated/seed-unit14-publication.sql`).
Hosted publication of that package is an Admin **Publish to Platform** (or an
equivalent reviewed SQL insert using a real hosted administrator identity).

## Hosted application

**Hosted database mechanism: Supabase MCP `apply_migration` / `execute_sql`.**

Apply reviewed forward migrations to project `hubwpkrqndorznwzvaer` through
MCP after local tests pass. Remote history timestamps may differ from local
filenames (for example local `20260818090000_create_content_library.sql` is
recorded hosted as `20260818100556 create_content_library`). That mismatch is
expected on the MCP path. Do not repair history unless a reviewed object-level
diff proves a missing or duplicate migration.

The already-hosted onboarding patch is recorded as
`20260909110815_onboard_unlinked_existing_enrolment`. Keep that local filename.
Do not create or apply a second logically identical hosted migration.

## Hosted handoff warning

The existing hosted Supabase project already contains platform objects created
while migrations lived in a hub repository. Its recorded migration history may
not exactly match the extracted files, including the onboarding migration that
was previously applied through SQL Editor.

Before the first hosted deployment from this repository:

1. export and review hosted migration history;
2. compare object definitions and checksums;
3. reconcile history using supported Supabase migration-repair tooling;
4. take a tested backup and define rollback;
5. dry-run against a disposable environment;
6. run hub compatibility tests;
7. obtain explicit deployment approval.

Do not blindly run the full extracted history against the existing hosted
database. Do not manually edit Supabase migration-history tables.

## Knowledge Report history

These hosted versions were applied to `hubwpkrqndorznwzvaer` before the files
were in `origin/main`. They are recorded here with those exact version numbers.
Do not rename them, squash them, or add replacement migrations:

- `20260923120000_timed_knowledge_report.sql`
- `20260924063039_knowledge_report_cohort_review.sql`
- `20260924180051_knowledge_report_content_review.sql`
- `20261001154141_knowledge_report_additional_time.sql`

Their function bodies match the deployed definitions. Do not run them against
the hosted database again.

`20260923120000` replaces `api.save_activity_state` with a return row that
includes `revision`. Hosted history already introduced that column in
`20260912145840_activity_state_revision_realtime.sql`. That file is the hosted
statement, not the local draft named `20260912120000`. A clean reset needs it
before the Knowledge Report migrations. Do not apply it to the hosted database
again.

## Admin learners synthetic column grant (PR #80)

| Repository file | Hosted version |
| --- | --- |
| `20261127160000_grant_students_synthetic_columns_for_admin_learners.sql` | `20261127144141` (`grant_students_synthetic_columns_for_admin_learners`) |

Least-privilege column SELECT only (`is_synthetic`, `synthetic_purpose`) for `authenticated`. Rollback is a compensating `REVOKE` of those column grants via a new forward migration — see `docs/audits/marking-coverage-recovery/MIGRATION_HISTORY_RECONCILIATION.md`.
