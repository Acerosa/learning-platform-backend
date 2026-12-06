-- Option B: structural multi-field-exact covering-parent equivalence for
-- per-item classification package expectations, plus a non-mutating
-- publication preflight that reuses authoritative validators.
--
-- A covering parent with mode multi-field-exact aligns a package item only when
-- correctValues[itemTail] is a non-blank string equal (case-insensitive) to the
-- item's correctCategoryId. Missing, blank, non-string, or mismatched values
-- fail closed. No hub or activity id hardcoding. Unit 3 classification /
-- single-choice covering equivalence is unchanged.

begin;

create or replace function platform.multifield_cover_matches_classification(
  p_stored_spec jsonb,
  p_package_spec jsonb,
  p_question_key text
)
returns boolean
language sql
immutable
set search_path = ''
as $$
  with parts as (
    select
      nullif(btrim(coalesce(p_question_key, '')), '') as question_key,
      nullif(
        (regexp_match(coalesce(p_question_key, ''), '([^:]+)$'))[1],
        ''
      ) as item_tail,
      coalesce(p_stored_spec, '{}'::jsonb) as stored_spec,
      coalesce(p_package_spec, '{}'::jsonb) as package_spec
  )
  select
    question_key is not null
    and item_tail is not null
    and coalesce(stored_spec->>'mode', '') = 'multi-field-exact'
    and coalesce(package_spec->>'mode', '') = 'classification'
    and nullif(btrim(coalesce(package_spec->>'correctCategoryId', '')), '') is not null
    and jsonb_typeof(stored_spec->'correctValues') = 'object'
    and (stored_spec->'correctValues') ? item_tail
    and jsonb_typeof(stored_spec->'correctValues'->item_tail) = 'string'
    and nullif(btrim(coalesce(stored_spec->'correctValues'->>item_tail, '')), '') is not null
    and lower(btrim(stored_spec->'correctValues'->>item_tail))
      = lower(btrim(package_spec->>'correctCategoryId'))
  from parts;
$$;

revoke all on function platform.multifield_cover_matches_classification(jsonb, jsonb, text)
  from public, anon, authenticated;

comment on function platform.multifield_cover_matches_classification(jsonb, jsonb, text) is
  'True when a covering multi-field-exact parent map supplies a non-blank string category for the package question key item tail that equals the expected correctCategoryId (case-insensitive). Fail-closed for missing, blank, non-string, or mismatched values. Hub-agnostic.';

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
        when question_id is null
          and covering_question_id is not null
          and platform.multifield_cover_matches_classification(
            stored_spec,
            package_spec,
            question_key
          )
          then null
        when question_id is null
          and covering_question_id is not null
          and coalesce(stored_spec->>'mode', '') = 'multi-field-exact'
          and coalesce(package_spec->>'mode', '') = 'classification'
          then 'multifield_cover_mismatch'
        when coalesce(stored_spec->>'mode', '')
          is distinct from coalesce(package_spec->>'mode', '')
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
  'Raises MARKING_ALIGNMENT_INVALID when an already-published activity version has automatic marking that drifts from the staff package, or when package question keys are uncovered. Legacy identities may cover canonical package keys only when equivalent marking is present. Covering multi-field-exact parents may align per-item classification expectations when correctValues[itemTail] matches correctCategoryId. Option/category ids compare case-insensitively. Forces an activity.version bump for true drift.';

-- ---------------------------------------------------------------------------
-- Non-mutating publication preflight (authoritative validators only)
-- ---------------------------------------------------------------------------

create or replace function platform.validate_curriculum_publication_preflight(
  p_hub_code text,
  p_course_key text,
  p_package_version text,
  p_schema_version text,
  p_source_package_version text,
  p_package jsonb
)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_latest text;
  v_latest_hash text;
  v_content_hash text;
  v_checks jsonb := '[]'::jsonb;
  v_error_detail text;
begin
  if coalesce(p_hub_code, '') = ''
     or coalesce(p_course_key, '') = ''
     or coalesce(p_package_version, '') = ''
     or p_package is null
     or jsonb_typeof(p_package) is distinct from 'object' then
    return jsonb_build_object(
      'ok', false,
      'failed_check', 'envelope',
      'message', 'PUBLICATION_VALIDATION_FAILED',
      'detail', 'hub_code, course_key, package_version and package object are required',
      'checks', v_checks,
      'limitations', jsonb_build_array(
        'Does not run catalogue projection or language-variant enrich',
        'Marking coverage/alignment only see already-published activity versions'
      )
    );
  end if;

  if coalesce(p_package_version, '') !~ '^[0-9]+\.[0-9]+\.[0-9]+$' then
    return jsonb_build_object(
      'ok', false,
      'failed_check', 'package_version',
      'message', 'PUBLICATION_VALIDATION_FAILED',
      'detail', 'package_version must be semver N.N.N',
      'checks', v_checks
    );
  end if;

  if coalesce(p_schema_version, '') is distinct from '0.1.0' then
    return jsonb_build_object(
      'ok', false,
      'failed_check', 'schema_version',
      'message', 'UNSUPPORTED_SCHEMA_VERSION',
      'detail', coalesce(p_schema_version, ''),
      'checks', v_checks
    );
  end if;

  if coalesce(p_source_package_version, '') is distinct from '0.1.0' then
    return jsonb_build_object(
      'ok', false,
      'failed_check', 'source_package_version',
      'message', 'UNSUPPORTED_PACKAGE_VERSION',
      'detail', coalesce(p_source_package_version, ''),
      'checks', v_checks
    );
  end if;

  v_checks := v_checks || jsonb_build_array(jsonb_build_object('check', 'envelope', 'ok', true));

  begin
    perform platform.validate_curriculum_package(p_package);
  exception
    when others then
      get stacked diagnostics v_error_detail = pg_exception_detail;
      return jsonb_build_object(
        'ok', false,
        'failed_check', 'validate_curriculum_package',
        'message', sqlerrm,
        'sqlstate', sqlstate,
        'detail', coalesce(v_error_detail, ''),
        'checks', v_checks,
        'limitations', jsonb_build_array(
          'Does not run catalogue projection or language-variant enrich',
          'Marking coverage/alignment only see already-published activity versions'
        )
      );
  end;
  v_checks := v_checks || jsonb_build_array(
    jsonb_build_object('check', 'validate_curriculum_package', 'ok', true)
  );

  if coalesce(p_package->'hub'->>'id', '') is distinct from p_hub_code
     or coalesce(p_package->'curriculum'->'metadata'->>'course', '')
          is distinct from p_course_key then
    return jsonb_build_object(
      'ok', false,
      'failed_check', 'publication_context',
      'message', 'PUBLICATION_CONTEXT_MISMATCH',
      'checks', v_checks
    );
  end if;

  if not exists (
    select 1
    from platform.hubs as hub
    where hub.hub_code = p_hub_code
      and hub.active
  ) then
    return jsonb_build_object(
      'ok', false,
      'failed_check', 'hub',
      'message', 'HUB_NOT_FOUND',
      'checks', v_checks
    );
  end if;

  if not exists (
    select 1
    from learning.courses as course
    where course.stable_key = p_course_key
  ) then
    return jsonb_build_object(
      'ok', false,
      'failed_check', 'course',
      'message', 'COURSE_NOT_FOUND',
      'checks', v_checks
    );
  end if;

  if not exists (
    select 1
    from platform.hub_course_links as link
    join platform.hubs as hub on hub.id = link.hub_id
    join learning.courses as course on course.id = link.course_id
    where hub.hub_code = p_hub_code
      and course.stable_key = p_course_key
      and link.active
  ) then
    return jsonb_build_object(
      'ok', false,
      'failed_check', 'hub_course_link',
      'message', 'PUBLICATION_CONTEXT_MISMATCH',
      'checks', v_checks
    );
  end if;

  v_checks := v_checks || jsonb_build_array(
    jsonb_build_object('check', 'publication_context', 'ok', true)
  );

  v_content_hash := encode(extensions.digest(p_package::text, 'sha256'), 'hex');

  select publication.package_version, publication.content_hash
  into v_latest, v_latest_hash
  from platform.curriculum_publications as publication
  where publication.hub_code = p_hub_code
    and publication.course_key = p_course_key
    and publication.status = 'published'
  order by publication.published_at desc
  limit 1;

  if v_latest is not null
     and v_latest = p_package_version
     and v_latest_hash is distinct from v_content_hash then
    return jsonb_build_object(
      'ok', false,
      'failed_check', 'duplicate_version',
      'message', 'DUPLICATE_VERSION',
      'detail', format('version %s already published with a different content hash', p_package_version),
      'checks', v_checks
    );
  end if;

  if v_latest is not null
     and v_latest = p_package_version
     and v_latest_hash = v_content_hash then
    v_checks := v_checks || jsonb_build_array(
      jsonb_build_object('check', 'idempotent_version', 'ok', true)
    );
  elsif v_latest is not null
        and string_to_array(p_package_version, '.')::int[]
          <= string_to_array(v_latest, '.')::int[] then
    return jsonb_build_object(
      'ok', false,
      'failed_check', 'version_regression',
      'message', 'PUBLICATION_VERSION_REGRESSION',
      'detail', format('latest=%s candidate=%s', v_latest, p_package_version),
      'checks', v_checks
    );
  else
    v_checks := v_checks || jsonb_build_array(
      jsonb_build_object('check', 'package_version', 'ok', true, 'latest', v_latest)
    );
  end if;

  begin
    perform platform.assert_package_marking_coverage(p_package);
  exception
    when others then
      get stacked diagnostics v_error_detail = pg_exception_detail;
      return jsonb_build_object(
        'ok', false,
        'failed_check', 'marking_coverage_or_alignment',
        'message', sqlerrm,
        'sqlstate', sqlstate,
        'detail', coalesce(v_error_detail, ''),
        'checks', v_checks,
        'limitations', jsonb_build_array(
          'Does not run catalogue projection or language-variant enrich',
          'Marking coverage/alignment only see already-published activity versions',
          'New activity versions are not projected during preflight'
        )
      );
  end;

  v_checks := v_checks || jsonb_build_array(
    jsonb_build_object('check', 'assert_package_marking_coverage', 'ok', true),
    jsonb_build_object('check', 'assert_package_marking_alignment', 'ok', true)
  );

  return jsonb_build_object(
    'ok', true,
    'checks', v_checks,
    'content_hash', v_content_hash,
    'limitations', jsonb_build_array(
      'Does not run catalogue projection or language-variant enrich',
      'Marking coverage/alignment only see already-published activity versions',
      'New activity versions are not projected during preflight',
      'Does not insert publications, touch drafts, or write learner rows'
    )
  );
end;
$$;

revoke all on function platform.validate_curriculum_publication_preflight(text, text, text, text, text, jsonb)
  from public, anon, authenticated;

comment on function platform.validate_curriculum_publication_preflight(text, text, text, text, text, jsonb) is
  'Non-mutating publication preflight. Reuses validate_curriculum_package and assert_package_marking_coverage (which chains alignment). Does not publish, project new catalogue rows, enrich marking, modify drafts, or write learner data.';

create or replace function admin_api.validate_curriculum_publication_preflight(
  p_hub_code text,
  p_course_key text,
  p_package_version text,
  p_schema_version text,
  p_source_package_version text,
  p_package jsonb
)
returns jsonb
language plpgsql
stable
security invoker
set search_path = ''
as $$
begin
  if auth.uid() is null then
    raise exception using
      errcode = '42501',
      message = 'AUTHENTICATION_REQUIRED';
  end if;

  if not platform.current_staff_has_role('platform_admin') then
    raise exception using
      errcode = '42501',
      message = 'PUBLICATION_NOT_AUTHORISED';
  end if;

  return platform.validate_curriculum_publication_preflight(
    p_hub_code,
    p_course_key,
    p_package_version,
    p_schema_version,
    p_source_package_version,
    p_package
  );
end;
$$;

revoke all on function admin_api.validate_curriculum_publication_preflight(text, text, text, text, text, jsonb)
  from public, anon, authenticated;
grant execute on function admin_api.validate_curriculum_publication_preflight(text, text, text, text, text, jsonb)
  to authenticated;

comment on function admin_api.validate_curriculum_publication_preflight(text, text, text, text, text, jsonb) is
  'Staff platform_admin wrapper for non-mutating curriculum publication preflight.';

commit;
