-- Skip published-package fingerprint walks on first insert of unpublished
-- activity versions (S1). Compute structure_fingerprint once per distinct
-- (activity_key, question_key) from the function-argument package (S3).
-- Overlay/catalogue order is unchanged (S2 not applied).
-- Validation, RLS, and immutability are unchanged.

begin;

create or replace function platform.package_block_candidate_question_keys(p_block jsonb)
returns table (question_key text)
language sql
immutable
set search_path = ''
as $$
  with content as (
    select coalesce(p_block->'content', '{}'::jsonb) as c
  ),
  qid as (
    select nullif(btrim(c->>'questionId'), '') as question_id from content
  ),
  items as (
    select item.value as item
    from content
    cross join lateral jsonb_array_elements(coalesce(c->'items', '[]'::jsonb)) as item(value)
  ),
  gaps as (
    select
      gap.value as gap,
      jsonb_array_length(coalesce((select c->'gaps' from content), '[]'::jsonb)) as gap_count
    from content
    cross join lateral jsonb_array_elements(coalesce(c->'gaps', '[]'::jsonb)) as gap(value)
  )
  select distinct k from (
    select question_id from qid where question_id is not null
    union all
    select nullif(btrim(p_block->>'id'), '')
    union all
    select nullif(btrim(item->>'id'), '') from items
    union all
    select (select question_id from qid) || ':' || nullif(btrim(item->>'id'), '')
    from items
    where (select question_id from qid) is not null
      and nullif(btrim(item->>'id'), '') is not null
    union all
    select (select question_id from qid)
    from gaps
    where gap_count = 1
      and (select question_id from qid) is not null
    union all
    select (select question_id from qid) || ':' || coalesce(nullif(btrim(gap->>'id'), ''), 'gap')
    from gaps
    where gap_count > 1
      and (select question_id from qid) is not null
  ) as keys(k)
  where k is not null and k <> '';
$$;

revoke all on function platform.package_block_candidate_question_keys(jsonb)
  from public, anon, authenticated;

comment on function platform.package_block_candidate_question_keys(jsonb) is
  'Candidate catalogue question keys for one activity block, matching projection stable_key derivation.';

create or replace function platform.package_question_fingerprints(p_package jsonb)
returns table (activity_key text, question_key text, fingerprint text)
language sql
stable
set search_path = ''
as $$
  select distinct on (act.value->>'id', candidate.question_key)
    act.value->>'id' as activity_key,
    candidate.question_key,
    learning.block_question_fingerprint(
      act.value->>'id',
      candidate.question_key,
      blk.value
    ) as fingerprint
  from jsonb_array_elements(coalesce(p_package->'activities', '[]'::jsonb)) as act(value)
  cross join lateral jsonb_array_elements(
    coalesce(act.value->'blocks', '[]'::jsonb)
  ) with ordinality as blk(value, ordinality)
  cross join lateral platform.package_block_candidate_question_keys(blk.value) as candidate
  where learning.block_question_fingerprint(
          act.value->>'id',
          candidate.question_key,
          blk.value
        ) is not null
  order by act.value->>'id', candidate.question_key, blk.ordinality;
$$;

revoke all on function platform.package_question_fingerprints(jsonb)
  from public, anon, authenticated;

comment on function platform.package_question_fingerprints(jsonb) is
  'Set-based structure fingerprints for each distinct (activity_key, question_key) in a staff package argument. Does not scan curriculum_publications.';

create or replace function learning.published_question_fingerprint(
  p_activity_key text,
  p_activity_version text,
  p_question_key text
)
returns text
language plpgsql
stable
set search_path = ''
as $$
declare
  v_fingerprint text;
  v_calls integer;
begin
  v_calls := coalesce(
    nullif(current_setting('learning.published_fingerprint_calls', true), ''),
    '0'
  )::integer;
  perform set_config(
    'learning.published_fingerprint_calls',
    (v_calls + 1)::text,
    true
  );

  select learning.block_question_fingerprint(p_activity_key, p_question_key, block.value)
  into v_fingerprint
  from platform.curriculum_publications as publication
  cross join lateral jsonb_array_elements(publication.package->'activities') as activity(value)
  cross join lateral jsonb_array_elements(coalesce(activity.value->'blocks', '[]'::jsonb)) as block(value)
  where publication.status = 'published'
    and activity.value->>'id' = p_activity_key
    and activity.value->>'version' = p_activity_version
    and learning.block_question_fingerprint(p_activity_key, p_question_key, block.value) is not null
  order by publication.published_at desc
  limit 1;

  return v_fingerprint;
end;
$$;

revoke all on function learning.published_question_fingerprint(text, text, text)
  from public, anon, authenticated;

comment on function learning.published_question_fingerprint(text, text, text) is
  'Fingerprint a question from live published packages. Increments GUC learning.published_fingerprint_calls (transaction-local) for regression tests.';

create or replace function learning.bind_question_marking_fingerprint()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_activity_key text;
  v_activity_id uuid;
  v_version text;
  v_question_key text;
  v_published_at timestamp with time zone;
  v_fingerprint text;
begin
  select
    activity.stable_key,
    activity.id,
    activity_version.version,
    question.stable_key,
    activity_version.published_at
  into
    v_activity_key,
    v_activity_id,
    v_version,
    v_question_key,
    v_published_at
  from learning.questions as question
  join learning.activity_versions as activity_version
    on activity_version.id = question.activity_version_id
  join learning.activities as activity
    on activity.id = activity_version.activity_id
  where question.id = new.question_id;

  new.bound_activity_id := v_activity_id;
  new.bound_question_key := v_question_key;

  if new.structure_fingerprint is not null then
    return new;
  end if;

  -- First insert of an unpublished version must not walk published packages.
  if v_published_at is null then
    return new;
  end if;

  if v_activity_key is not null then
    v_fingerprint := learning.published_question_fingerprint(
      v_activity_key,
      v_version,
      v_question_key
    );
    if v_fingerprint is not null then
      new.structure_fingerprint := v_fingerprint;
    end if;
  end if;

  return new;
end;
$$;

revoke all on function learning.bind_question_marking_fingerprint()
  from public, anon, authenticated;

CREATE OR REPLACE FUNCTION platform.project_curriculum_package(p_package jsonb, p_hub_code text, p_course_key text, p_package_version text, p_publication_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
#variable_conflict use_column
declare
  v_course_id uuid;
  v_module_id uuid;
  v_module_key text;
  v_module_title text;
  v_sort_order integer;
  v_year_id uuid;
  v_week jsonb;
  v_outcome jsonb;
  v_session jsonb;
  v_session_id text;
  v_activity jsonb;
  v_activity_id text;
  v_activity_version text;
  v_activity_title text;
  v_activity_type text;
  v_requires_python boolean;
  v_delivery jsonb := '{}'::jsonb;
  v_delivery_row jsonb;
  v_week_id uuid;
  v_activity_row_id uuid;
  v_version_id uuid;
  v_published_at timestamp with time zone;
  v_question_id uuid;
  v_topic_id uuid;
  v_topic_key text;
  v_ordinal integer;
  v_session_number integer;
  v_sort integer;
  v_block jsonb;
  v_block_type text;
  v_content jsonb;
  v_question_key text;
  v_item jsonb;
  v_item_id text;
  v_target_id text;
  v_marking jsonb;
  v_questions jsonb := '[]'::jsonb;
  v_payload jsonb;
  v_hash text;
  v_count integer;
  v_gap_count integer;
  v_correct_option text;
  v_stable_key text;
  v_lo text;
  v_activity_count integer := 0;
  v_week_stable_key text;
  v_week_number integer;
  v_week_title text;
  v_week_sort integer;
  v_existing_by_key uuid;
  v_existing_by_number uuid;
  v_target_week_id uuid;
  v_pkg_activity record;
begin
  perform pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended('content-package:' || p_hub_code, 0)
  );

  select course.id
  into v_course_id
  from learning.courses as course
  where course.stable_key = p_course_key
    and course.active;

  if v_course_id is null then
    raise exception using errcode = '22023', message = 'COURSE_NOT_FOUND';
  end if;

  select academic_year.id
  into v_year_id
  from learning.academic_years as academic_year
  where academic_year.active
  order by academic_year.code
  limit 1;

  v_module_key := p_hub_code;
  v_module_title := coalesce(
    p_package->'curriculum'->'metadata'->>'title',
    p_package->'hub'->'metadata'->>'name',
    p_hub_code
  );
  v_sort_order := coalesce(substring(p_hub_code from 'unit-([0-9]+)')::int, 0);
  v_module_id := platform.curriculum_catalogue_id('module', p_course_key || ':' || v_module_key);

  insert into learning.modules (id, course_id, stable_key, title, sort_order, active)
  values (v_module_id, v_course_id, v_module_key, v_module_title, v_sort_order, true)
  on conflict (course_id, stable_key) do update set
    title = excluded.title,
    active = true;

  select module.id into v_module_id
  from learning.modules as module
  where module.course_id = v_course_id
    and module.stable_key = v_module_key;

  for v_outcome in
    select value
    from jsonb_array_elements(coalesce(p_package->'learningOutcomes', '[]'::jsonb)) as value
  loop
    v_topic_key := lower(btrim(coalesce(v_outcome->>'id', '')));
    if v_topic_key = '' or v_topic_key !~ '^[a-z0-9]+(-[a-z0-9]+)*$' then
      continue;
    end if;
    insert into learning.topics (id, module_id, stable_key, title, sort_order, active)
    values (
      platform.curriculum_catalogue_id('topic', p_course_key || ':' || v_module_key || ':' || v_topic_key),
      v_module_id,
      v_topic_key,
      coalesce(v_outcome->'metadata'->>'title', v_topic_key),
      coalesce((v_outcome->'metadata'->>'sortOrder')::int, 0),
      true
    )
    on conflict (module_id, stable_key) do update set
      title = excluded.title,
      active = true;
  end loop;

  for v_week in
    select value
    from jsonb_array_elements(coalesce(p_package->'weeks', '[]'::jsonb)) as value
  loop
    v_week_stable_key := coalesce(v_week->>'id', '');
    if v_week_stable_key = '' then
      continue;
    end if;

    v_week_number := coalesce((v_week->'metadata'->>'teachingWeek')::int, 1);
    v_week_title := coalesce(v_week->'metadata'->>'title', v_week_stable_key);
    v_week_sort := v_week_number;

    select week.id
    into v_existing_by_key
    from learning.curriculum_weeks as week
    where week.module_id = v_module_id
      and week.stable_key = v_week_stable_key;

    select week.id
    into v_existing_by_number
    from learning.curriculum_weeks as week
    where week.module_id = v_module_id
      and week.week_number = v_week_number;

    if v_existing_by_key is not null
       and v_existing_by_number is not null
       and v_existing_by_key is distinct from v_existing_by_number then
      raise exception using errcode = '22023', message = 'CATALOGUE_PROJECTION_CONFLICT';
    end if;

    v_target_week_id := coalesce(v_existing_by_key, v_existing_by_number);

    if v_target_week_id is not null then
      update learning.curriculum_weeks
      set
        stable_key = v_week_stable_key,
        title = v_week_title,
        week_number = v_week_number,
        sort_order = v_week_sort,
        active = true,
        updated_at = clock_timestamp()
      where id = v_target_week_id;
    else
      begin
        insert into learning.curriculum_weeks (
          id, module_id, stable_key, title, week_number, sort_order, active
        )
        values (
          platform.curriculum_catalogue_id(
            'week', p_course_key || ':' || v_module_key || ':' || v_week_stable_key
          ),
          v_module_id,
          v_week_stable_key,
          v_week_title,
          v_week_number,
          v_week_sort,
          true
        );
      exception
        when unique_violation then
          select week.id
          into v_target_week_id
          from learning.curriculum_weeks as week
          where week.module_id = v_module_id
            and (
              week.stable_key = v_week_stable_key
              or week.week_number = v_week_number
            )
          order by case when week.stable_key = v_week_stable_key then 0 else 1 end
          limit 1;

          if v_target_week_id is null then
            raise;
          end if;

          if exists (
            select 1
            from learning.curriculum_weeks as week
            where week.module_id = v_module_id
              and week.stable_key = v_week_stable_key
              and week.id <> v_target_week_id
          ) or exists (
            select 1
            from learning.curriculum_weeks as week
            where week.module_id = v_module_id
              and week.week_number = v_week_number
              and week.id <> v_target_week_id
          ) then
            raise exception using errcode = '22023', message = 'CATALOGUE_PROJECTION_CONFLICT';
          end if;

          update learning.curriculum_weeks
          set
            stable_key = v_week_stable_key,
            title = v_week_title,
            week_number = v_week_number,
            sort_order = v_week_sort,
            active = true,
            updated_at = clock_timestamp()
          where id = v_target_week_id;
      end;
    end if;
  end loop;


  select coalesce(jsonb_object_agg(delivery.activity_id, delivery.info), '{}'::jsonb)
  into v_delivery
  from (
    select
      activity_ref as activity_id,
      jsonb_build_object(
        'weekKey', week_doc->>'id',
        'weekNumber', coalesce((week_doc->'metadata'->>'teachingWeek')::int, 1),
        'sessionNumber', case
          when coalesce(session_doc->'metadata'->>'sortOrder', '') ~ '^[0-9]+$'
            and (session_doc->'metadata'->>'sortOrder')::int > 0
          then (session_doc->'metadata'->>'sortOrder')::int
          else null
        end,
        'sortOrder', ordinality::int
      ) as info
    from jsonb_array_elements(coalesce(p_package->'weeks', '[]'::jsonb)) as week_doc
    cross join lateral jsonb_array_elements_text(
      coalesce(week_doc->'relationships'->'sessions', '[]'::jsonb)
    ) as session_id
    cross join lateral (
      select value as session_doc
      from jsonb_array_elements(coalesce(p_package->'sessions', '[]'::jsonb)) as value
      where value->>'id' = session_id
      limit 1
    ) as session_match
    cross join lateral jsonb_array_elements_text(
      coalesce(session_doc->'relationships'->'activities', '[]'::jsonb)
    ) with ordinality as refs(activity_ref, ordinality)
  ) as delivery;

  drop table if exists pg_temp.project_curriculum_package_activities;
  create temporary table pg_temp.project_curriculum_package_activities (
    activity_key text not null,
    activity_version text not null,
    activity_doc jsonb not null,
    delivery_info jsonb not null,
    primary key (activity_key, activity_version)
  ) on commit drop;

  insert into pg_temp.project_curriculum_package_activities (
    activity_key, activity_version, activity_doc, delivery_info
  )
  select
    act.value->>'id',
    coalesce(act.value->>'version', ''),
    act.value,
    v_delivery->(act.value->>'id')
  from jsonb_array_elements(coalesce(p_package->'activities', '[]'::jsonb)) as act(value)
  where coalesce(act.value->>'id', '') ~ '^[a-z0-9]+(-[a-z0-9]+)*$'
    and coalesce(act.value->>'version', '') ~ '^[0-9]+\.[0-9]+\.[0-9]+$'
    and v_delivery ? (act.value->>'id');

  drop table if exists pg_temp.project_curriculum_package_fingerprints;
  create temporary table pg_temp.project_curriculum_package_fingerprints (
    activity_key text not null,
    question_key text not null,
    fingerprint text not null,
    primary key (activity_key, question_key)
  ) on commit drop;

  insert into pg_temp.project_curriculum_package_fingerprints (
    activity_key, question_key, fingerprint
  )
  select fp.activity_key, fp.question_key, fp.fingerprint
  from platform.package_question_fingerprints(p_package) as fp;

  -- Set-based delivery refresh for already-published activity versions referenced
  -- by this package. Avoids per-activity PL/pgSQL work on the immutable republish path.
  if v_year_id is not null then
    with package_published as (
      select
        version.id as activity_version_id,
        week.id as curriculum_week_id,
        (act.delivery_info->>'weekNumber')::int as week_number,
        nullif(act.delivery_info->>'sessionNumber', '')::int as session_number,
        (act.delivery_info->>'sortOrder')::int as sort_order,
        act.activity_key,
        act.activity_version
      from pg_temp.project_curriculum_package_activities as act
      join learning.activities as activity
        on activity.stable_key = act.activity_key
      join learning.activity_versions as version
        on version.activity_id = activity.id
       and version.version = act.activity_version
       and version.published_at is not null
      left join learning.curriculum_weeks as week
        on week.module_id = v_module_id
       and week.stable_key = act.delivery_info->>'weekKey'
    ),
    updated as (
      update learning.activity_delivery as delivery
      set
        curriculum_week_id = package_published.curriculum_week_id,
        week_number = package_published.week_number,
        session_number = package_published.session_number,
        sort_order = package_published.sort_order,
        active = true,
        updated_at = clock_timestamp()
      from package_published
      where delivery.activity_version_id = package_published.activity_version_id
        and delivery.academic_year_id = v_year_id
        and delivery.group_id is null
      returning delivery.activity_version_id
    )
    insert into learning.activity_delivery (
      activity_version_id, academic_year_id, curriculum_week_id,
      week_number, session_number, sort_order, active
    )
    select
      package_published.activity_version_id,
      v_year_id,
      package_published.curriculum_week_id,
      package_published.week_number,
      package_published.session_number,
      package_published.sort_order,
      true
    from package_published
    where not exists (
      select 1 from updated
      where updated.activity_version_id = package_published.activity_version_id
    )
    and not exists (
      select 1
      from learning.activity_delivery as delivery
      where delivery.activity_version_id = package_published.activity_version_id
        and delivery.academic_year_id = v_year_id
        and delivery.group_id is null
    );

    -- Top-up assignments for published versions (missing pairs only).
    with eligible_groups as (
      select learner_group.id as group_id, learner_group.code as group_code
      from learning.groups as learner_group
      where learner_group.course_id = v_course_id
        and learner_group.active
        and (
          exists (
            select 1
            from learning.activity_assignments as existing
            join learning.activity_versions as existing_version
              on existing_version.id = existing.activity_version_id
            join learning.activities as existing_activity
              on existing_activity.id = existing_version.activity_id
            where existing.group_id = learner_group.id
              and existing.active
              and existing_activity.module_id = v_module_id
          )
          or not exists (
            select 1
            from learning.activity_assignments as existing
            join learning.activity_versions as existing_version
              on existing_version.id = existing.activity_version_id
            join learning.activities as existing_activity
              on existing_activity.id = existing_version.activity_id
            join learning.modules as existing_module
              on existing_module.id = existing_activity.module_id
            where existing.group_id = learner_group.id
              and existing.active
              and existing_module.course_id = v_course_id
          )
        )
    ),
    package_published_assignments as (
      select act.activity_key, act.activity_version, version.id as activity_version_id
      from pg_temp.project_curriculum_package_activities as act
      join learning.activities as activity
        on activity.stable_key = act.activity_key
      join learning.activity_versions as version
        on version.activity_id = activity.id
       and version.version = act.activity_version
       and version.published_at is not null
    )
    insert into learning.activity_assignments (
      id, group_id, activity_version_id, required, active
    )
    select
      platform.curriculum_catalogue_id(
        'assignment',
        eligible_groups.group_code || ':' || package_published_assignments.activity_key
          || ':' || package_published_assignments.activity_version
      ),
      eligible_groups.group_id,
      package_published_assignments.activity_version_id,
      true,
      true
    from package_published_assignments
    cross join eligible_groups
    where not exists (
      select 1
      from learning.activity_assignments as existing
      where existing.group_id = eligible_groups.group_id
        and existing.activity_version_id = package_published_assignments.activity_version_id
    )
    on conflict (group_id, activity_version_id) do update set
      required = excluded.required,
      active = true;
  end if;


  update learning.activities as activity
  set
    title = coalesce(pkg.activity_doc->'metadata'->>'title', activity.title),
    active = true
  from pg_temp.project_curriculum_package_activities as pkg
  join learning.activities as existing
    on existing.stable_key = pkg.activity_key
  join learning.activity_versions as version
    on version.activity_id = existing.id
   and version.version = pkg.activity_version
   and version.published_at is not null
  where activity.id = existing.id;

  select count(*)::integer
  into v_activity_count
  from pg_temp.project_curriculum_package_activities as pkg
  join learning.activities as existing
    on existing.stable_key = pkg.activity_key
  join learning.activity_versions as version
    on version.activity_id = existing.id
   and version.version = pkg.activity_version
   and version.published_at is not null;

  for v_pkg_activity in
    select pkg.activity_doc, pkg.delivery_info, pkg.activity_key, pkg.activity_version
    from pg_temp.project_curriculum_package_activities as pkg
    left join learning.activities as activity
      on activity.stable_key = pkg.activity_key
    left join learning.activity_versions as version
      on version.activity_id = activity.id
     and version.version = pkg.activity_version
    where version.published_at is null or version.id is null
  loop
    v_activity := v_pkg_activity.activity_doc;
    v_activity_id := v_pkg_activity.activity_key;
    v_activity_version := v_pkg_activity.activity_version;
    v_delivery_row := v_pkg_activity.delivery_info;

    v_questions := '[]'::jsonb;
    v_ordinal := 0;
    v_requires_python := false;

    for v_block in
      select value
      from jsonb_array_elements(coalesce(v_activity->'blocks', '[]'::jsonb)) as value
    loop
      v_block_type := coalesce(v_block->>'type', '');
      v_content := case
        when jsonb_typeof(v_block->'content') = 'object' then v_block->'content'
        else '{}'::jsonb
      end;

      if v_block_type in (
        'heading', 'paragraph', 'markdown', 'image', 'video', 'callout',
        'accordion', 'reference', 'hint', 'quote', 'divider', 'teacher-note'
      ) then
        continue;
      end if;

      if v_block_type not in (
        'single-choice', 'classification', 'drag-drop', 'short-response',
        'reflection', 'code-editor', 'python-exercise',
        'fill-gap', 'phrase-completion', 'ordering', 'sequence'
      ) then
        -- Checkable / interactive blocks must never be silently omitted.
        raise exception using errcode = '22023', message = 'CATALOGUE_PROJECTION_FAILED';
      end if;

      if v_block_type in ('code-editor', 'python-exercise') then
        v_requires_python := true;
      end if;

      v_question_key := coalesce(v_content->>'questionId', '');
      if v_question_key = '' or v_question_key !~ '^[A-Za-z0-9._:-]+$' then
        raise exception using errcode = '22023', message = 'CATALOGUE_PROJECTION_FAILED';
      end if;


      if v_block_type = 'drag-drop' then
        if jsonb_typeof(v_content->'items') is distinct from 'array'
           or jsonb_array_length(v_content->'items') = 0
           or jsonb_typeof(v_content->'targets') is distinct from 'array'
           or jsonb_array_length(v_content->'targets') = 0 then
          raise exception using errcode = '22023', message = 'CATALOGUE_PROJECTION_FAILED';
        end if;

        if exists (
          select 1
          from jsonb_array_elements(v_content->'items') as item
          where coalesce(item->>'id', '') = ''
             or item->>'id' !~ '^[A-Za-z0-9._:-]+$'
        ) or exists (
          select 1
          from jsonb_array_elements(v_content->'targets') as target
          where coalesce(target->>'id', '') = ''
             or target->>'id' !~ '^[A-Za-z0-9._:-]+$'
        ) then
          raise exception using errcode = '22023', message = 'CATALOGUE_PROJECTION_FAILED';
        end if;

        if (
          select count(*) <> count(distinct item->>'id')
          from jsonb_array_elements(v_content->'items') as item
        ) or (
          select count(*) <> count(distinct target->>'id')
          from jsonb_array_elements(v_content->'targets') as target
        ) then
          raise exception using errcode = '22023', message = 'CATALOGUE_PROJECTION_FAILED';
        end if;

        if v_content ? 'correct' then
          if jsonb_typeof(v_content->'correct') is distinct from 'object'
             or exists (
               select 1
               from jsonb_each_text(v_content->'correct') as mapping(item_id, target_id)
               where mapping.item_id !~ '^[A-Za-z0-9._:-]+$'
                  or mapping.target_id !~ '^[A-Za-z0-9._:-]+$'
                  or not exists (
                    select 1
                    from jsonb_array_elements(v_content->'items') as item
                    where item->>'id' = mapping.item_id
                  )
                  or not exists (
                    select 1
                    from jsonb_array_elements(v_content->'targets') as target
                    where target->>'id' = mapping.target_id
                  )
             ) then
            raise exception using errcode = '22023', message = 'CATALOGUE_PROJECTION_FAILED';
          end if;
        end if;

        for v_item in
          select value from jsonb_array_elements(v_content->'items') as value
        loop
          v_item_id := coalesce(v_item->>'id', '');
          v_ordinal := v_ordinal + 1;
          v_target_id := '';
          if jsonb_typeof(v_content->'correct') = 'object' then
            v_target_id := coalesce(v_content->'correct'->>v_item_id, '');
          end if;
          if v_target_id <> '' then
            v_marking := jsonb_build_object(
              'mode', 'classification',
              'correctCategoryId', v_target_id
            );
          else
            v_marking := jsonb_build_object('mode', 'completion');
          end if;
          v_questions := v_questions || jsonb_build_array(
            jsonb_build_object(
              'stableKey', v_question_key || ':' || v_item_id,
              'questionType', 'matching',
              'ordinal', v_ordinal,
              'marking', v_marking
            )
          );
        end loop;
        continue;
      end if;

      if v_block_type = 'classification' then
        if jsonb_typeof(v_content->'items') is distinct from 'array'
           or jsonb_array_length(v_content->'items') = 0 then
          raise exception using errcode = '22023', message = 'CATALOGUE_PROJECTION_FAILED';
        end if;
        for v_item in
          select value from jsonb_array_elements(v_content->'items') as value
        loop
          v_item_id := coalesce(v_item->>'id', '');
          if v_item_id = '' or v_item_id !~ '^[A-Za-z0-9._:-]+$' then
            raise exception using errcode = '22023', message = 'CATALOGUE_PROJECTION_FAILED';
          end if;
          v_ordinal := v_ordinal + 1;
          if coalesce(v_item->>'correctCategoryId', '') <> '' then
            v_marking := jsonb_build_object(
              'mode', 'classification',
              'correctCategoryId', v_item->>'correctCategoryId'
            );
          else
            v_marking := jsonb_build_object('mode', 'completion');
          end if;
          v_questions := v_questions || jsonb_build_array(
            jsonb_build_object(
              'stableKey', v_question_key || ':' || v_item_id,
              'questionType', 'matching',
              'ordinal', v_ordinal,
              'marking', v_marking
            )
          );
        end loop;
        continue;
      end if;

      if v_block_type in ('fill-gap', 'phrase-completion') then
        -- Canonical identity matches Core evidence:
        --   single-gap block  → package questionId
        --   multi-gap block   → questionId:gapId
        if jsonb_typeof(v_content->'gaps') = 'array'
           and jsonb_array_length(v_content->'gaps') > 0 then
          v_gap_count := jsonb_array_length(v_content->'gaps');
          for v_item in select value from jsonb_array_elements(v_content->'gaps')
          loop
            v_item_id := coalesce(nullif(btrim(v_item->>'id'), ''), 'gap');
            if v_item_id !~ '^[A-Za-z0-9._:-]+$' then
              raise exception using errcode = '22023', message = 'CATALOGUE_PROJECTION_FAILED';
            end if;
            v_correct_option := coalesce(
              nullif(btrim(v_item->>'correctOptionId'), ''),
              nullif(btrim(v_content->>'correctOptionId'), ''),
              ''
            );
            v_stable_key := case
              when v_gap_count = 1 then v_question_key
              else v_question_key || ':' || v_item_id
            end;
            v_ordinal := v_ordinal + 1;
            if v_correct_option <> '' then
              v_marking := jsonb_build_object(
                'mode', 'single-choice',
                'correctOptionId', v_correct_option
              );
            else
              v_marking := jsonb_build_object('mode', 'completion');
            end if;
            v_questions := v_questions || jsonb_build_array(
              jsonb_build_object(
                'stableKey', v_stable_key,
                'questionType', 'single',
                'ordinal', v_ordinal,
                'marking', v_marking
              )
            );
          end loop;
        else
          v_correct_option := coalesce(nullif(btrim(v_content->>'correctOptionId'), ''), '');
          v_ordinal := v_ordinal + 1;
          if v_correct_option <> '' then
            v_marking := jsonb_build_object(
              'mode', 'single-choice',
              'correctOptionId', v_correct_option
            );
          else
            v_marking := jsonb_build_object('mode', 'completion');
          end if;
          v_questions := v_questions || jsonb_build_array(
            jsonb_build_object(
              'stableKey', v_question_key,
              'questionType', 'single',
              'ordinal', v_ordinal,
              'marking', v_marking
            )
          );
        end if;
        continue;
      end if;

      if v_block_type in ('ordering', 'sequence') then
        -- One question at package questionId. Scored only when correctOrder is authored.
        -- Item ids may include spaces (authored labels used as ids); they are not
        -- catalogue stable_keys, so do not apply the questionId charset constraint.
        if jsonb_typeof(v_content->'items') is distinct from 'array'
           or jsonb_array_length(v_content->'items') = 0 then
          raise exception using errcode = '22023', message = 'CATALOGUE_PROJECTION_FAILED';
        end if;
        if exists (
          select 1
          from jsonb_array_elements(v_content->'items') as item
          where coalesce(btrim(item->>'id'), '') = ''
        ) then
          raise exception using errcode = '22023', message = 'CATALOGUE_PROJECTION_FAILED';
        end if;

        v_ordinal := v_ordinal + 1;
        if jsonb_typeof(v_content->'correctOrder') = 'array'
           and jsonb_array_length(v_content->'correctOrder') > 0 then
          if jsonb_array_length(v_content->'correctOrder')
               is distinct from jsonb_array_length(v_content->'items')
             or exists (
               select 1
               from jsonb_array_elements_text(v_content->'correctOrder') as item_id
               where btrim(item_id) = ''
                  or not exists (
                    select 1
                    from jsonb_array_elements(v_content->'items') as item
                    where item->>'id' = item_id
                  )
             ) then
            raise exception using errcode = '22023', message = 'CATALOGUE_PROJECTION_FAILED';
          end if;
          v_marking := jsonb_build_object(
            'mode', 'ordering-exact',
            'correctOrder', v_content->'correctOrder'
          );
        else
          v_marking := jsonb_build_object('mode', 'completion');
        end if;
        v_questions := v_questions || jsonb_build_array(
          jsonb_build_object(
            'stableKey', v_question_key,
            'questionType', 'order',
            'ordinal', v_ordinal,
            'marking', v_marking
          )
        );
        continue;
      end if;

      v_ordinal := v_ordinal + 1;
      if v_block_type = 'single-choice' and coalesce(v_content->>'correctOptionId', '') <> '' then
        v_marking := jsonb_build_object(
          'mode', 'single-choice',
          'correctOptionId', v_content->>'correctOptionId'
        );
      elsif v_block_type in ('code-editor', 'python-exercise') then
        v_marking := jsonb_build_object(
          'mode', case
            when coalesce(v_content->'checks'->'required', '[]'::jsonb) <> '[]'::jsonb
              or coalesce(v_content->'checks'->'prohibited', '[]'::jsonb) <> '[]'::jsonb
            then 'python-patterns'
            else 'completion'
          end,
          'required', coalesce((
            select jsonb_agg(platform.posix_js_pattern(item->>'pattern'))
            from jsonb_array_elements(coalesce(v_content->'checks'->'required', '[]'::jsonb)) as item
            where coalesce(item->>'pattern', '') <> ''
          ), '[]'::jsonb),
          'prohibited', coalesce((
            select jsonb_agg(platform.posix_js_pattern(item->>'pattern'))
            from jsonb_array_elements(coalesce(v_content->'checks'->'prohibited', '[]'::jsonb)) as item
            where coalesce(item->>'pattern', '') <> ''
          ), '[]'::jsonb)
        );
        if v_marking->>'mode' = 'completion' then
          v_marking := jsonb_build_object('mode', 'completion');
        end if;
      else
        v_marking := jsonb_build_object('mode', 'completion');
      end if;

      v_questions := v_questions || jsonb_build_array(
        jsonb_build_object(
          'stableKey', v_question_key,
          'questionType', case v_block_type
            when 'single-choice' then 'single'
            when 'short-response' then 'text'
            when 'reflection' then 'text'
            else 'code-editor'
          end,
          'ordinal', v_ordinal,
          'marking', v_marking
        )
      );
    end loop;

    v_count := jsonb_array_length(v_questions);
    if v_count = 0 then
      continue;
    end if;

    v_activity_title := coalesce(v_activity->'metadata'->>'title', v_activity_id);
    v_activity_type := case
      when v_activity_id like '%diagnostic%' then 'diagnostic'
      when v_requires_python then 'coding-exercise'
      when exists (
        select 1
        from jsonb_array_elements(coalesce(v_activity->'blocks', '[]'::jsonb)) as block
        where block->>'type' in ('classification', 'drag-drop')
      ) then 'classification'
      when exists (
        select 1
        from jsonb_array_elements(coalesce(v_activity->'blocks', '[]'::jsonb)) as block
        where block->>'type' in ('single-choice', 'fill-gap', 'phrase-completion', 'ordering', 'sequence')
      ) then 'diagnostic'
      else 'reflection'
    end;

    v_activity_row_id := platform.curriculum_catalogue_id('activity', v_activity_id);
    v_version_id := platform.curriculum_catalogue_id('version', v_activity_id || ':' || v_activity_version);
    v_week_id := platform.curriculum_catalogue_id(
      'week',
      p_course_key || ':' || v_module_key || ':' || (v_delivery_row->>'weekKey')
    );

    select week.id
    into v_week_id
    from learning.curriculum_weeks as week
    where week.module_id = v_module_id
      and week.stable_key = v_delivery_row->>'weekKey';

    v_payload := (
      select jsonb_agg(
        jsonb_build_object(
          'stableKey', question->>'stableKey',
          'questionType', question->>'questionType',
          'ordinal', question->'ordinal',
          'marking', question->'marking'
        )
        order by (question->>'ordinal')::int
      )
      from jsonb_array_elements(v_questions) as question
    );
    v_hash := encode(
      extensions.digest(
        convert_to(
          jsonb_build_object(
            'activityKey', v_activity_id,
            'questions', v_payload,
            'version', v_activity_version
          )::text,
          'UTF8'
        ),
        'sha256'
      ),
      'hex'
    );

    insert into learning.activities (
      id, module_id, stable_key, title, activity_type, git_path, active
    )
    values (
      v_activity_row_id,
      v_module_id,
      v_activity_id,
      v_activity_title,
      v_activity_type,
      'content/activities/' || v_activity_id,
      true
    )
    on conflict (stable_key) do update set
      title = excluded.title,
      activity_type = excluded.activity_type,
      active = true;

    select activity.id
    into v_activity_row_id
    from learning.activities as activity
    where activity.stable_key = v_activity_id;

    select version.id
    into v_version_id
    from learning.activity_versions as version
    where version.activity_id = v_activity_row_id
      and version.version = v_activity_version;

    if v_version_id is null then
      v_version_id := platform.curriculum_catalogue_id(
        'version',
        v_activity_id || ':' || v_activity_version
      );
    end if;

    insert into learning.activity_versions (
      id, activity_id, version, content_hash, max_score, question_count, published_at
    )
    values (
      v_version_id,
      v_activity_row_id,
      v_activity_version,
      v_hash,
      v_count,
      v_count,
      null
    )
    on conflict (activity_id, version) do nothing;

    select version.id
    into v_version_id
    from learning.activity_versions as version
    where version.activity_id = v_activity_row_id
      and version.version = v_activity_version;

    if v_requires_python then
      insert into learning.activity_version_languages (activity_version_id, coding_language_id)
      select version.id, coding_language.id
      from learning.activity_versions as version
      join learning.coding_languages as coding_language
        on coding_language.stable_key = 'python'
        and coding_language.active
      where version.id = v_version_id
        and version.published_at is null
      on conflict (activity_version_id, coding_language_id) do nothing;
    end if;

    for v_block in
      select value from jsonb_array_elements(v_questions) as value
    loop
      v_question_id := platform.curriculum_catalogue_id(
        'question',
        v_activity_id || ':' || v_activity_version || ':' || (v_block->>'stableKey')
      );
      insert into learning.questions (
        id, activity_version_id, stable_key, section_key, section_title,
        question_type, analytics_title, ordinal, max_score
      )
      select
        v_question_id,
        v_version_id,
        v_block->>'stableKey',
        v_delivery_row->>'weekKey',
        'Week ' || (v_delivery_row->>'weekNumber'),
        v_block->>'questionType',
        v_block->>'stableKey',
        (v_block->>'ordinal')::int,
        1
      from learning.activity_versions as version
      where version.id = v_version_id
        and version.published_at is null
      on conflict (activity_version_id, stable_key) do nothing;

      insert into learning.question_marking (question_id, spec, structure_fingerprint)
      select
        question.id,
        v_block->'marking',
        case
          when fp.fingerprint is null then null
          when exists (
            select 1
            from learning.question_marking as existing
            where existing.bound_activity_id = v_activity_row_id
              and existing.bound_question_key = v_block->>'stableKey'
              and existing.structure_fingerprint = fp.fingerprint
          ) then null
          else fp.fingerprint
        end
      from learning.questions as question
      join learning.activity_versions as version
        on version.id = question.activity_version_id
      left join pg_temp.project_curriculum_package_fingerprints as fp
        on fp.activity_key = v_activity_id
       and fp.question_key = v_block->>'stableKey'
      where question.id = v_question_id
        and version.published_at is null
      on conflict (question_id) do nothing;

      for v_lo in
        select lower(btrim(outcome_id))
        from jsonb_array_elements_text(
          coalesce(v_activity->'relationships'->'learningOutcomes', '[]'::jsonb)
        ) as outcome_id
      loop
        if v_lo = '' or v_lo !~ '^[a-z0-9]+(-[a-z0-9]+)*$' then
          continue;
        end if;
        v_topic_id := platform.curriculum_catalogue_id(
          'topic',
          p_course_key || ':' || v_module_key || ':' || v_lo
        );
        insert into learning.question_topics (question_id, topic_id, weight)
        select question.id, v_topic_id, 1
        from learning.questions as question
        join learning.activity_versions as version
          on version.id = question.activity_version_id
        where question.id = v_question_id
          and version.published_at is null
        on conflict (question_id, topic_id) do nothing;
      end loop;
    end loop;

    update learning.activity_versions
    set published_at = clock_timestamp()
    where id = v_version_id
      and published_at is null;

    if v_year_id is not null then
      if exists (
        select 1
        from learning.activity_delivery as delivery
        where delivery.activity_version_id = v_version_id
          and delivery.academic_year_id = v_year_id
          and delivery.group_id is null
      ) then
        update learning.activity_delivery
        set
          curriculum_week_id = v_week_id,
          week_number = (v_delivery_row->>'weekNumber')::int,
          session_number = nullif(v_delivery_row->>'sessionNumber', '')::int,
          sort_order = (v_delivery_row->>'sortOrder')::int,
          active = true,
          updated_at = clock_timestamp()
        where activity_version_id = v_version_id
          and academic_year_id = v_year_id
          and group_id is null;
      else
        insert into learning.activity_delivery (
          activity_version_id, academic_year_id, curriculum_week_id,
          week_number, session_number, sort_order, active
        )
        values (
          v_version_id,
          v_year_id,
          v_week_id,
          (v_delivery_row->>'weekNumber')::int,
          nullif(v_delivery_row->>'sessionNumber', '')::int,
          (v_delivery_row->>'sortOrder')::int,
          true
        );
      end if;

      insert into learning.activity_assignments (
        id, group_id, activity_version_id, required, active
      )
      select
        platform.curriculum_catalogue_id(
          'assignment',
          learner_group.code || ':' || v_activity_id || ':' || v_activity_version
        ),
        learner_group.id,
        v_version_id,
        true,
        true
      from learning.groups as learner_group
      where learner_group.course_id = v_course_id
        and learner_group.active
        and (
          exists (
            select 1
            from learning.activity_assignments as existing
            join learning.activity_versions as existing_version
              on existing_version.id = existing.activity_version_id
            join learning.activities as existing_activity
              on existing_activity.id = existing_version.activity_id
            where existing.group_id = learner_group.id
              and existing.active
              and existing_activity.module_id = v_module_id
          )
          or not exists (
            select 1
            from learning.activity_assignments as existing
            join learning.activity_versions as existing_version
              on existing_version.id = existing.activity_version_id
            join learning.activities as existing_activity
              on existing_activity.id = existing_version.activity_id
            join learning.modules as existing_module
              on existing_module.id = existing_activity.module_id
            where existing.group_id = learner_group.id
              and existing.active
              and existing_module.course_id = v_course_id
          )
        )
      on conflict (group_id, activity_version_id) do update set
        required = excluded.required,
        active = true;
    end if;

    v_activity_count := v_activity_count + 1;
  end loop;

  v_activity_count := v_activity_count + platform.project_knowledge_report_activities(
    p_package,
    p_hub_code,
    p_course_key,
    p_package_version
  );

  insert into platform.audit_events (
    event_key,
    actor_auth_user_id,
    actor_type,
    entity_type,
    entity_key,
    outcome,
    context
  ) values (
    'curriculum.catalogue.projected',
    auth.uid(),
    case when auth.uid() is null then 'system' else 'staff' end,
    'curriculum-publication',
    coalesce(p_publication_id::text, p_hub_code),
    'succeeded',
    jsonb_build_object(
      'hubCode', p_hub_code,
      'courseKey', p_course_key,
      'version', p_package_version,
      'activityCount', v_activity_count
    )
  );
end;
$function$;

comment on function platform.project_curriculum_package(jsonb, text, text, text, uuid) is
  'Projects a staff curriculum package into the learning catalogue. Unpublished marking inserts take structure_fingerprint from a single set-based walk of the argument package; the bind trigger does not scan published packages for unpublished versions.';

commit;
