-- Fail closed when a published activity version's automatic marking specs no
-- longer match the staff package, or when package question keys are missing
-- from that immutable version. Same-version content edits previously left
-- stale correctOptionId values in place (T Level Weeks 8-11 on 0.1.0).
-- Authors must bump activity.version so projection can register new marking.
-- Does not rewrite historical formative_checks or expose answer keys in errors.

begin;

create or replace function platform.assert_package_marking_alignment(p_package jsonb)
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
    where coalesce(act.value->>'id', '') <> ''
      and coalesce(act.value->>'version', '') ~ '^[0-9]+\.[0-9]+\.[0-9]+$'
  ),
  package_expected as (
    select
      pa.activity_key,
      pa.activity_version,
      expected.question_key,
      expected.spec
    from package_activities as pa
    cross join lateral (
      select
        q.question_key,
        q.spec
      from (
        select
          case
            when coalesce(block.value->>'type', '') = 'classification'
              then coalesce(block.value->'content'->>'questionId', '')
                   || ':'
                   || coalesce(item.value->>'id', '')
            else coalesce(block.value->'content'->>'questionId', '')
          end as question_key,
          case
            when coalesce(block.value->>'type', '') = 'single-choice'
              and nullif(btrim(coalesce(block.value->'content'->>'correctOptionId', '')), '') is not null
              then jsonb_build_object(
                'mode', 'single-choice',
                'correctOptionId', block.value->'content'->>'correctOptionId'
              )
            when coalesce(block.value->>'type', '') = 'classification'
              and nullif(btrim(coalesce(item.value->>'correctCategoryId', '')), '') is not null
              then jsonb_build_object(
                'mode', 'classification',
                'correctCategoryId', item.value->>'correctCategoryId'
              )
            else null
          end as spec
        from jsonb_array_elements(coalesce(pa.activity_doc->'blocks', '[]'::jsonb)) as block(value)
        left join lateral jsonb_array_elements(
          case
            when coalesce(block.value->>'type', '') = 'classification'
              then coalesce(block.value->'content'->'items', '[]'::jsonb)
            else '[]'::jsonb
          end
        ) as item(value) on coalesce(block.value->>'type', '') = 'classification'
        where coalesce(block.value->>'type', '') in (
          'single-choice', 'classification', 'short-response',
          'reflection', 'code-editor', 'python-exercise'
        )
      ) as q
      where q.question_key <> ''
        and q.question_key ~ '^[A-Za-z0-9._:-]+$'
        and q.spec is not null
    ) as expected
  ),
  catalogue as (
    select
      pe.activity_key,
      pe.activity_version,
      pe.question_key,
      pe.spec as package_spec,
      question.id as question_id,
      marking.spec as stored_spec,
      activity_version.published_at
    from package_expected as pe
    join learning.activities as activity
      on activity.stable_key = pe.activity_key
    join learning.activity_versions as activity_version
      on activity_version.activity_id = activity.id
     and activity_version.version = pe.activity_version
    left join learning.questions as question
      on question.activity_version_id = activity_version.id
     and question.stable_key = pe.question_key
    left join learning.question_marking as marking
      on marking.question_id = question.id
  ),
  mismatches as (
    select
      activity_key,
      activity_version,
      question_key,
      case
        when question_id is null then 'missing_question'
        when stored_spec is null then 'missing_marking'
        when coalesce(stored_spec->>'mode', '') is distinct from coalesce(package_spec->>'mode', '')
          then 'mode_mismatch'
        when coalesce(package_spec->>'mode', '') = 'single-choice'
          and coalesce(stored_spec->>'correctOptionId', '')
            is distinct from coalesce(package_spec->>'correctOptionId', '')
          then 'correct_option_mismatch'
        when coalesce(package_spec->>'mode', '') = 'classification'
          and coalesce(stored_spec->>'correctCategoryId', '')
            is distinct from coalesce(package_spec->>'correctCategoryId', '')
          then 'correct_category_mismatch'
        else null
      end as reason
    from catalogue
    where published_at is not null
  )
  select
    count(*)::integer,
    string_agg(
      activity_key || '@' || activity_version || ':' || question_key || '=' || reason,
      ', '
      order by activity_key, question_key
    )
  into v_gaps, v_sample
  from mismatches
  where reason is not null;

  if coalesce(v_gaps, 0) > 0 then
    raise exception using
      errcode = '22023',
      message = 'MARKING_ALIGNMENT_INVALID',
      detail = format(
        'stale_or_missing_published_marking=%s sample=%s',
        v_gaps,
        left(coalesce(v_sample, ''), 300)
      );
  end if;
end;
$$;

revoke all on function platform.assert_package_marking_alignment(jsonb)
  from public, anon, authenticated;

comment on function platform.assert_package_marking_alignment(jsonb) is
  'Raises MARKING_ALIGNMENT_INVALID when a already-published activity version is missing package question keys or its automatic marking specs differ from the staff package. Forces an activity.version bump. Does not expose answer keys beyond option/category ids already present in staff packages.';

-- Keep publish_curriculum on the language-aware definition, adding alignment
-- after coverage. Recreate only the trailing validation calls by replacing the
-- whole function body from the latest migration text would be large; instead
-- wrap coverage to call alignment.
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

  perform platform.assert_package_marking_alignment(p_package);
end;
$$;

revoke all on function platform.assert_package_marking_coverage(jsonb)
  from public, anon, authenticated;

comment on function platform.assert_package_marking_coverage(jsonb) is
  'Raises MARKING_COVERAGE_INVALID when any catalogue question for package activities cannot resolve a marking specification, then runs assert_package_marking_alignment. Uses package-local fingerprints. Does not expose answer keys.';

commit;
