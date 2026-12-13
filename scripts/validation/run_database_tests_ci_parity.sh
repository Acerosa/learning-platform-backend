#!/usr/bin/env bash
# Reproduce GitHub Actions "Database Tests" locally as closely as possible.
# Workflow: .github/workflows/database-tests.yml (supabase CLI 2.113.0).
#
# Uses the same commands as CI:
#   supabase start --yes --exclude studio,imgproxy,edge-runtime,logflare,vector,supavisor,mailpit
#   supabase db reset --yes
#   supabase test db --local
#
# `supabase test db` runs pgTAP via public.ecr.aws/supabase/pg_prove:3.36
# (no python3). Do NOT use host `psql -f` as a substitute — that hides
# COPY PROGRAM / working-directory / container-client failures.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"

REQUIRED_CLI="2.113.0"
if ! command -v supabase >/dev/null 2>&1; then
  echo "error: supabase CLI not on PATH (need ${REQUIRED_CLI})" >&2
  exit 1
fi

ACTUAL_CLI="$(supabase --version | head -n1 | tr -d '[:space:]')"
if [[ "${ACTUAL_CLI}" != "${REQUIRED_CLI}"* && "${ACTUAL_CLI}" != *"${REQUIRED_CLI}"* ]]; then
  echo "warning: supabase CLI is '${ACTUAL_CLI}', CI pins ${REQUIRED_CLI}" >&2
fi

echo "==> supabase version: $(supabase --version)"
echo "==> listing test files (CI step)"
find supabase/tests -name '*.sql' | sort | wc -l

# Untracked migrations are applied by local CLI but absent on GitHub.
untracked_migrations="$(git status --porcelain -- supabase/migrations 2>/dev/null | awk '/^\?\?/{print $2}')"
if [[ -n "${untracked_migrations}" ]]; then
  echo "error: untracked migration(s) present — move them aside before CI-parity reset:" >&2
  echo "${untracked_migrations}" >&2
  exit 1
fi

echo "==> start local stack (CI excludes)"
supabase start --yes \
  --exclude studio,imgproxy,edge-runtime,logflare,vector,supavisor,mailpit

echo "==> db reset (migrations + seed from config.toml [db.seed])"
supabase db reset --yes

echo "==> supabase test db --local (pg_prove container; not host psql)"
# Do not pipe through `tail` — that masks the pg_prove exit code under bash.
supabase test db --local
status=$?
if [[ $status -ne 0 ]]; then
  echo "error: supabase test db --local failed (exit ${status})" >&2
  exit "$status"
fi

echo "==> CI-parity Database Tests: PASS"
