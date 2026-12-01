-- Narrow assert_package_marking_alignment so legacy multi-field classification
-- rows (e.g. Foundations FOUND-DATA-001) cover package per-item keys
-- (questionId:itemId). Same-version correctOptionId / correctCategoryId drift
-- and truly missing keys still fail closed. Does not rewrite formative history.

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
      activity_version.published_at,
      exists (
        select 1
        from learning.questions as legacy
        where legacy.activity_version_id = activity_version.id
          and (
            legacy.stable_key = pe.question_key
            or pe.question_key = pe.activity_key || ':' || legacy.stable_key
            or pe.question_key like legacy.stable_key || ':%'
            or pe.question_key like pe.activity_key || ':' || legacy.stable_key || ':%'
            or pe.question_key like '%:' || legacy.stable_key || ':%'
            or pe.question_key like '%:' || legacy.stable_key
          )
      ) as has_covering_question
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
        when question_id is null and not has_covering_question then 'missing_question'
        when question_id is null then null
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
  'Raises MARKING_ALIGNMENT_INVALID when an already-published activity version has automatic marking that drifts from the staff package, or when package question keys are uncovered. Legacy multi-field classification keys cover modern per-item keys. Forces an activity.version bump for true drift. Does not expose answer keys beyond option/category ids already present in staff packages.';

commit;
