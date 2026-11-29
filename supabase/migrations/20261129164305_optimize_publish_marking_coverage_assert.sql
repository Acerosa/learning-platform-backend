-- Optimise publish-time marking coverage validation.
--
-- platform.assert_package_marking_coverage previously called
-- learning.resolve_marking_question per catalogue question. That helper invokes
-- learning.published_question_fingerprint, which scans every activity/block in
-- the published package JSON for each question. For T Level 0.4.48 (~493
-- activities) that quadratic JSON walk dominated the authenticated 8s
-- statement timeout (SQLSTATE 57014) during admin_api.publish_curriculum.
--
-- This migration keeps the same fail-closed coverage semantics but resolves
-- fingerprints from the package under publication with one activity-array
-- materialisation and per-activity block scans, then applies the same
-- own-marking / bound-fingerprint / unbound-sibling rules in set form.
-- Learner package sanitisation, projection, RLS, and role timeouts are unchanged.

begin;

create or replace function platform.assert_package_marking_coverage(p_package jsonb)
returns void
language plpgsql
stable
set search_path = ''
as $$
declare
  v_gaps integer := 0;
  v_sample text;
begin
  with package_activities as (
    select
      act.value as activity_doc,
      act.value->>'id' as activity_key,
      act.value->>'version' as activity_version
    from jsonb_array_elements(coalesce(p_package->'activities', '[]'::jsonb)) as act(value)
  ),
  package_questions as (
    select
      pa.activity_key,
      pa.activity_version,
      pa.activity_doc,
      activity.id as activity_id,
      question.id as question_id,
      question.stable_key as question_key,
      marking.structure_fingerprint as own_fingerprint,
      marking.question_id is not null as has_own_marking
    from package_activities as pa
    join learning.activities as activity
      on activity.stable_key = pa.activity_key
    join learning.activity_versions as activity_version
      on activity_version.activity_id = activity.id
     and activity_version.version = pa.activity_version
    join learning.questions as question
      on question.activity_version_id = activity_version.id
    left join learning.question_marking as marking
      on marking.question_id = question.id
  ),
  package_fingerprints as (
    select
      pq.question_id,
      fp.fingerprint as package_fingerprint
    from package_questions as pq
    left join lateral (
      select learning.block_question_fingerprint(
        pq.activity_key,
        pq.question_key,
        block.value
      ) as fingerprint
      from jsonb_array_elements(
        coalesce(pq.activity_doc->'blocks', '[]'::jsonb)
      ) as block(value)
      where learning.block_question_fingerprint(
        pq.activity_key,
        pq.question_key,
        block.value
      ) is not null
      limit 1
    ) as fp on true
  ),
  package_questions_fp as (
    select
      pq.*,
      pf.package_fingerprint
    from package_questions as pq
    left join package_fingerprints as pf
      on pf.question_id = pq.question_id
  ),
  bound_matches as (
    select
      pq.question_id as package_question_id,
      count(*)::integer as match_count,
      (array_agg(marking.question_id))[1] as match_id
    from package_questions_fp as pq
    join learning.question_marking as marking
      on marking.bound_activity_id = pq.activity_id
     and marking.bound_question_key = pq.question_key
     and pq.package_fingerprint is not null
     and marking.structure_fingerprint = pq.package_fingerprint
    group by pq.question_id
  ),
  unbound_matches as (
    select
      pq.question_id as package_question_id,
      count(*)::integer as match_count,
      (array_agg(marking.question_id))[1] as match_id,
      count(*) filter (
        where coalesce(marking.spec->>'mode', 'completion')
          not in ('requires_review', 'completion')
      )::integer as automatic_count,
      (array_agg(marking.question_id) filter (
        where coalesce(marking.spec->>'mode', 'completion')
          not in ('requires_review', 'completion')
      ))[1] as automatic_id
    from package_questions_fp as pq
    join learning.questions as other_question
      on other_question.stable_key = pq.question_key
     and other_question.id is distinct from pq.question_id
    join learning.activity_versions as other_version
      on other_version.id = other_question.activity_version_id
     and other_version.activity_id = pq.activity_id
     and other_version.published_at is not null
     and other_version.retired_at is null
    join learning.question_marking as marking
      on marking.question_id = other_question.id
    group by pq.question_id
  ),
  resolved as (
    select
      pq.activity_key,
      pq.question_key,
      case
        when pq.has_own_marking
          and (
            pq.own_fingerprint is null
            or pq.package_fingerprint is null
            or pq.own_fingerprint = pq.package_fingerprint
          )
          then pq.question_id
        when coalesce(bound.match_count, 0) = 1
          then bound.match_id
        when coalesce(unbound.match_count, 0) = 1
          then unbound.match_id
        when coalesce(unbound.match_count, 0) > 1
          and coalesce(unbound.automatic_count, 0) = 1
          then unbound.automatic_id
        else null
      end as resolved_id
    from package_questions_fp as pq
    left join bound_matches as bound
      on bound.package_question_id = pq.question_id
    left join unbound_matches as unbound
      on unbound.package_question_id = pq.question_id
  )
  select
    count(*)::integer,
    string_agg(activity_key || ':' || question_key, ', ' order by activity_key, question_key)
  into v_gaps, v_sample
  from resolved
  where resolved_id is null;

  if coalesce(v_gaps, 0) > 0 then
    raise exception using
      errcode = '22023',
      message = 'MARKING_COVERAGE_INVALID',
      detail = format(
        'unresolved_auto_or_missing_specs=%s sample=%s',
        v_gaps,
        left(coalesce(v_sample, ''), 300)
      );
  end if;
end;
$$;

revoke all on function platform.assert_package_marking_coverage(jsonb)
  from public, anon, authenticated;

comment on function platform.assert_package_marking_coverage(jsonb) is
  'Raises MARKING_COVERAGE_INVALID when any catalogue question for package activities cannot resolve a marking specification. Uses package-local per-activity fingerprints to avoid per-question published-package JSON scans. Does not expose answer keys.';

commit;
