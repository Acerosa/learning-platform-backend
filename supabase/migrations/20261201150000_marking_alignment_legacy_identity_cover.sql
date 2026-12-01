-- Strengthen assert_package_marking_alignment for Unit 3 historical identity
-- drift without weakening fail-closed behaviour.
--
-- Production Unit 3 packages declare canonical keys such as
-- week2-malware-symptoms:mw-q1 while published catalogue rows still use legacy
-- identities (MW-Q1, MOTKC1, LR1, W2OCR-Q01, S2R1). The previous covering
-- predicate was case-sensitive and skipped marking checks on covered keys, so
-- publish failed with missing_question even when a legacy row existed, and a
-- naive cover-only fix would have accepted unmarked legacy rows.
--
-- This migration:
-- 1) adds platform.legacy_question_key_covers for deterministic identity cover
-- 2) requires covering legacy rows to carry equivalent automatic marking
-- 3) compares option/category ids case-insensitively
-- Foundations multi-field parent-key covering is preserved.

begin;

create or replace function platform.legacy_question_key_covers(
  p_activity_key text,
  p_package_key text,
  p_legacy_key text
)
returns boolean
language sql
immutable
set search_path = ''
as $$
  with keys as (
    select
      nullif(btrim(coalesce(p_activity_key, '')), '') as activity_key,
      nullif(btrim(coalesce(p_package_key, '')), '') as package_key,
      nullif(btrim(coalesce(p_legacy_key, '')), '') as legacy_key
  ),
  norms as (
    select
      k.*,
      lower(k.package_key) as package_l,
      lower(k.legacy_key) as legacy_l,
      lower(coalesce(nullif(substring(k.package_key from '[^:]+$'), ''), k.package_key)) as package_tail,
      lower(regexp_replace(
        lower(coalesce(nullif(substring(k.package_key from '[^:]+$'), ''), k.package_key)),
        '[^a-z0-9]',
        '',
        'g'
      )) as package_tail_alnum,
      lower(regexp_replace(lower(k.legacy_key), '[^a-z0-9]', '', 'g')) as legacy_alnum
    from keys as k
  ),
  stems as (
    select
      n.*,
      regexp_replace(n.package_tail_alnum, '([a-z]*?)[qr]+(?=[0-9])', '\1', 'g') as package_stem,
      regexp_replace(n.legacy_alnum, '([a-z]*?)[qr]+(?=[0-9])', '\1', 'g') as legacy_stem,
      regexp_replace(n.package_tail_alnum, '[0-9]', '', 'g') as package_letters,
      regexp_replace(n.legacy_alnum, '[0-9]', '', 'g') as legacy_letters,
      nullif((regexp_match(n.package_tail_alnum, '([0-9]+)$'))[1], '')::integer as package_num,
      nullif((regexp_match(n.legacy_alnum, '([0-9]+)$'))[1], '')::integer as legacy_num
    from norms as n
  )
  select
    activity_key is not null
    and package_key is not null
    and legacy_key is not null
    and (
      -- Exact / activity-prefixed / multi-field path covers (case-sensitive + CI).
      legacy_key = package_key
      or package_key = activity_key || ':' || legacy_key
      or package_key like legacy_key || ':%'
      or package_key like activity_key || ':' || legacy_key || ':%'
      or package_key like '%:' || legacy_key || ':%'
      or package_key like '%:' || legacy_key
      or legacy_l = package_l
      or package_l = lower(activity_key || ':' || legacy_key)
      or package_l like legacy_l || ':%'
      or package_l like lower(activity_key) || ':' || legacy_l || ':%'
      or package_l like '%:' || legacy_l || ':%'
      or package_l like '%:' || legacy_l
      -- Canonical vs legacy short-key alnum equality (mw-q1 ↔ MW-Q1, dp-1 ↔ DP1).
      or package_tail_alnum = legacy_alnum
      -- Optional q/r before digits (lrq1 ↔ LR1, s2-1 ↔ S2R1).
      or package_stem = legacy_stem
      -- OCR-style prefix containment with equal trailing integers
      -- (ocr-q1 ↔ W2OCR-Q01) while rejecting unrelated digit collisions.
      or (
        package_num is not null
        and legacy_num is not null
        and package_num = legacy_num
        and length(package_letters) >= 2
        and length(legacy_letters) >= 2
        and (
          legacy_letters like '%' || package_letters
          or package_letters like '%' || legacy_letters
        )
      )
    )
  from stems;
$$;

revoke all on function platform.legacy_question_key_covers(text, text, text)
  from public, anon, authenticated;

comment on function platform.legacy_question_key_covers(text, text, text) is
  'True when a catalogue legacy question key covers a staff-package question key for the same activity version. Handles activity prefixes, case, hyphenation, optional q/r stems, OCR prefix containment, and multi-field classification parents. Fail-closed for unrelated digit-only collisions.';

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
      coalesce(marking.spec, covering_marking.spec) as stored_spec,
      activity_version.published_at,
      covering.question_id as covering_question_id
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
    left join lateral (
      select
        legacy.id as question_id
      from learning.questions as legacy
      where legacy.activity_version_id = activity_version.id
        and platform.legacy_question_key_covers(
          pe.activity_key,
          pe.question_key,
          legacy.stable_key
        )
      order by
        case
          when lower(legacy.stable_key) = lower(pe.question_key) then 0
          when lower(pe.question_key) = lower(pe.activity_key || ':' || legacy.stable_key) then 1
          else 2
        end,
        legacy.ordinal
      limit 1
    ) as covering on question.id is null
    left join learning.question_marking as covering_marking
      on covering_marking.question_id = covering.question_id
  ),
  mismatches as (
    select
      activity_key,
      activity_version,
      question_key,
      case
        when question_id is null and covering_question_id is null then 'missing_question'
        when stored_spec is null then 'missing_marking'
        when coalesce(stored_spec->>'mode', '') is distinct from coalesce(package_spec->>'mode', '')
          then 'mode_mismatch'
        when coalesce(package_spec->>'mode', '') = 'single-choice'
          and lower(coalesce(stored_spec->>'correctOptionId', ''))
            is distinct from lower(coalesce(package_spec->>'correctOptionId', ''))
          then 'correct_option_mismatch'
        when coalesce(package_spec->>'mode', '') = 'classification'
          and lower(coalesce(stored_spec->>'correctCategoryId', ''))
            is distinct from lower(coalesce(package_spec->>'correctCategoryId', ''))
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
  'Raises MARKING_ALIGNMENT_INVALID when an already-published activity version has automatic marking that drifts from the staff package, or when package question keys are uncovered. Legacy identities may cover canonical package keys only when equivalent marking is present. Option/category ids compare case-insensitively. Forces an activity.version bump for true drift.';

commit;
