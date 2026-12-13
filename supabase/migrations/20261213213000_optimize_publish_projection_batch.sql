-- Batch catalogue projection fast-path and publish-time marking delta validation.
--
-- Hosted rolled-back profile (0.4.55 on 0.4.54): project_curriculum_package
-- ~7.6-8.2s with only ~30 full-path activities — dominated by ~726 per-row
-- fast-path iterations (SELECT + UPDATE per activity), not question inserts.
-- Materialise package activities once, set-update published rows, loop only
-- unpublished versions; tighten assignment top-up; validate marking for delta
-- activity keys only at publish (preflight still validates full package).

begin;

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

      insert into learning.question_marking (question_id, spec)
      select question.id, v_block->'marking'
      from learning.questions as question
      join learning.activity_versions as version
        on version.id = question.activity_version_id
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
  'Projects a staff curriculum package into the learning catalogue. Package activities materialise once; published versions batch-refresh metadata and skip question rematerialisation; only unpublished versions run block projection. Delivery and assignment top-up remain set-based.';

create or replace function platform.publish_marking_validation_activity_keys(p_package jsonb)
returns text[]
language sql
stable
set search_path = ''
as $$
  select coalesce(array_agg(distinct act.value->>'id'), array[]::text[])
  from jsonb_array_elements(coalesce(p_package->'activities', '[]'::jsonb)) as act(value)
  where coalesce(act.value->>'id', '') <> ''
    and coalesce(act.value->>'version', '') ~ '^[0-9]+\.[0-9]+\.[0-9]+$'
    and not exists (
      select 1
      from learning.activities as activity
      join learning.activity_versions as version
        on version.activity_id = activity.id
       and version.version = act.value->>'version'
       and version.published_at is not null
      where activity.stable_key = act.value->>'id'
    );
$$;

revoke all on function platform.publish_marking_validation_activity_keys(jsonb)
  from public, anon, authenticated;

create or replace function platform.package_subset_for_marking_validation(
  p_package jsonb,
  p_activity_keys text[]
)
returns jsonb
language sql
immutable
set search_path = ''
as $$
  select jsonb_set(
    coalesce(p_package, '{}'::jsonb),
    '{activities}',
    coalesce(
      (
        select jsonb_agg(act.value order by act.ordinality)
        from jsonb_array_elements(coalesce(p_package->'activities', '[]'::jsonb))
          with ordinality as act(value, ordinality)
        where act.value->>'id' = any(p_activity_keys)
      ),
      '[]'::jsonb
    ),
    true
  );
$$;

revoke all on function platform.package_subset_for_marking_validation(jsonb, text[])
  from public, anon, authenticated;

create or replace function platform.learner_curriculum_package(
  p_package jsonb,
  p_package_version text,
  p_source_package_version text
)
returns jsonb
language sql
immutable
set search_path = ''
as $$
  select
    jsonb_set(
      coalesce(p_package, '{}'::jsonb),
      '{activities}',
      coalesce(
        (
          select jsonb_agg(
            platform.strip_learner_answer_keys(
              jsonb_set(
                activity.value,
                '{blocks}',
                coalesce(
                  (
                    select jsonb_agg(block.value order by block.ordinality)
                    from jsonb_array_elements(coalesce(activity.value->'blocks', '[]'::jsonb))
                      with ordinality as block(value, ordinality)
                    where coalesce(block.value->>'type', '') is distinct from 'teacher-note'
                  ),
                  '[]'::jsonb
                ),
                true
              )
            )
            order by activity.ordinality
          )
          from jsonb_array_elements(coalesce(p_package->'activities', '[]'::jsonb))
            with ordinality as activity(value, ordinality)
        ),
        '[]'::jsonb
      ),
      true
    )
    || jsonb_build_object(
      'schema', 'lp.content.package',
      'schemaVersion', coalesce(p_source_package_version, p_package->>'schemaVersion', '0.1.0'),
      'id', coalesce(p_package->>'id', p_package->'hub'->>'id'),
      'version', p_package_version
    );
$$;

revoke all on function platform.learner_curriculum_package(jsonb, text, text)
  from public, anon, authenticated;

create or replace function platform.publish_curriculum(p_lifecycle_status text, p_hub_code text, p_course_key text, p_package_version text, p_schema_version text, p_source_package_version text, p_package jsonb, p_author text, p_reviewer text, p_publication_notes text)
returns table(id uuid, hub_code text, course_key text, package_version text, status text, published_at timestamp with time zone, idempotent boolean)
language plpgsql
security definer
set search_path = ''
as $function$
#variable_conflict use_column
declare
  v_auth_user_id uuid;
  v_teacher learning.teachers%rowtype;
  v_hub_code text;
  v_course_key text;
  v_package_version text;
  v_schema_version text;
  v_source_package_version text;
  v_lifecycle_status text;
  v_author text;
  v_reviewer text;
  v_notes text;
  v_hash text;
  v_existing platform.curriculum_publications%rowtype;
  v_current platform.curriculum_publications%rowtype;
  v_latest text;
  v_publication platform.curriculum_publications%rowtype;
  v_learner_package jsonb;
  v_package jsonb;
  v_preserve_visibility boolean;
  v_marking_activity_keys text[];
begin
  v_auth_user_id := auth.uid();

  if v_auth_user_id is null then
    raise exception using errcode = '28000', message = 'AUTHENTICATION_REQUIRED';
  end if;

  select teacher.*
  into v_teacher
  from learning.teachers as teacher
  where teacher.auth_user_id = v_auth_user_id
    and teacher.active;

  if not found
     or not platform.current_staff_has_role('platform_admin') then
    raise exception using errcode = '28000', message = 'PUBLICATION_NOT_AUTHORISED';
  end if;

  v_lifecycle_status := lower(nullif(btrim(p_lifecycle_status), ''));
  if v_lifecycle_status is null
     or v_lifecycle_status not in ('approved', 'published') then
    raise exception using errcode = '22023', message = 'PUBLICATION_STATUS_INVALID';
  end if;

  v_hub_code := lower(nullif(btrim(p_hub_code), ''));
  v_course_key := lower(nullif(btrim(p_course_key), ''));
  v_package_version := nullif(btrim(p_package_version), '');
  v_schema_version := nullif(btrim(p_schema_version), '');
  v_source_package_version := nullif(btrim(p_source_package_version), '');
  v_author := nullif(btrim(p_author), '');
  v_reviewer := coalesce(btrim(p_reviewer), '');
  v_notes := coalesce(btrim(p_publication_notes), '');
  v_package := p_package;
  v_preserve_visibility := v_notes !~* '^(Week visibility:|Session visibility:)';

  if v_hub_code is null
     or v_course_key is null
     or v_package_version is null
     or v_package_version !~ '^[0-9]+\.[0-9]+\.[0-9]+$'
     or v_author is null then
    raise exception using errcode = '22023', message = 'PUBLICATION_VALIDATION_FAILED';
  end if;

  if v_schema_version is distinct from '0.1.0' then
    raise exception using errcode = '22023', message = 'UNSUPPORTED_SCHEMA_VERSION';
  end if;

  if v_source_package_version is distinct from '0.1.0' then
    raise exception using errcode = '22023', message = 'UNSUPPORTED_PACKAGE_VERSION';
  end if;

  if p_package->'hub'->>'id' is distinct from v_hub_code
     or p_package->'curriculum'->'metadata'->>'course' is distinct from v_course_key then
    raise exception using errcode = '22023', message = 'PUBLICATION_CONTEXT_MISMATCH';
  end if;

  if not exists (
    select 1 from platform.hubs as hub
    where hub.hub_code = v_hub_code and hub.active
  ) then
    raise exception using errcode = '22023', message = 'HUB_NOT_FOUND';
  end if;

  if not exists (
    select 1 from learning.courses as course where course.stable_key = v_course_key
  ) then
    raise exception using errcode = '22023', message = 'COURSE_NOT_FOUND';
  end if;

  if not exists (
    select 1
    from platform.hub_course_links as link
    join platform.hubs as hub on hub.id = link.hub_id
    join learning.courses as course on course.id = link.course_id
    where hub.hub_code = v_hub_code
      and course.stable_key = v_course_key
      and link.active
  ) then
    raise exception using errcode = '22023', message = 'PUBLICATION_CONTEXT_MISMATCH';
  end if;

  perform pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended('curriculum-publication:' || v_hub_code || ':' || v_course_key, 0)
  );

  if v_preserve_visibility then
    select publication.*
    into v_current
    from platform.curriculum_publications as publication
    where publication.hub_code = v_hub_code
      and publication.course_key = v_course_key
      and publication.status = 'published'
    for update;

    if found then
      v_package := platform.preserve_entity_visibility_statuses(v_package, v_current.package);
    end if;
  end if;

  perform platform.validate_curriculum_package(v_package);

  v_marking_activity_keys := platform.publish_marking_validation_activity_keys(v_package);

  v_hash := encode(extensions.digest(v_package::text, 'sha256'), 'hex');

  select publication.*
  into v_existing
  from platform.curriculum_publications as publication
  where publication.hub_code = v_hub_code
    and publication.course_key = v_course_key
    and publication.package_version = v_package_version
  for update;

  if found then
    if v_existing.content_hash = v_hash then
      perform platform.project_current_curriculum_catalogue(v_hub_code, v_course_key);
      return query
      select
        v_existing.id,
        v_existing.hub_code,
        v_existing.course_key,
        v_existing.package_version,
        v_existing.status,
        v_existing.published_at,
        true;
      return;
    end if;

    raise exception using errcode = '22023', message = 'DUPLICATE_VERSION';
  end if;

  select publication.package_version
  into v_latest
  from platform.curriculum_publications as publication
  where publication.hub_code = v_hub_code
    and publication.course_key = v_course_key
  order by string_to_array(publication.package_version, '.')::int[] desc
  limit 1;

  if v_latest is not null
     and string_to_array(v_package_version, '.')::int[] <= string_to_array(v_latest, '.')::int[] then
    raise exception using errcode = '22023', message = 'PUBLICATION_VERSION_REGRESSION';
  end if;

  update platform.curriculum_publications
  set status = 'superseded'
  where hub_code = v_hub_code
    and course_key = v_course_key
    and status = 'published';

  v_learner_package := platform.learner_curriculum_package(
    v_package,
    v_package_version,
    v_source_package_version
  );
  if v_learner_package is null or jsonb_typeof(v_learner_package) <> 'object' then
    raise exception using errcode = '22023', message = 'LEARNER_PACKAGE_GENERATION_FAILED';
  end if;

  insert into platform.curriculum_publications (
    hub_code, course_key, package_version, schema_version, source_package_version,
    status, package, learner_package, learner_package_sanitisation_version,
    content_hash, author, reviewer, publication_notes,
    published_by_auth_user_id, published_by_staff_reference
  ) values (
    v_hub_code, v_course_key, v_package_version, v_schema_version, v_source_package_version,
    'published', v_package, v_learner_package, platform.learner_package_sanitisation_version(),
    v_hash, v_author, v_reviewer, v_notes,
    v_auth_user_id, v_teacher.staff_reference
  )
  returning * into v_publication;

  insert into platform.audit_events (
    event_key, actor_auth_user_id, actor_type, entity_type, entity_key, outcome, context
  ) values (
    'curriculum.publication.published', v_auth_user_id, 'staff', 'curriculum-publication',
    v_publication.id::text, 'succeeded',
    jsonb_build_object(
      'hubCode', v_hub_code, 'courseKey', v_course_key, 'version', v_package_version,
      'schemaVersion', v_schema_version, 'packageVersion', v_source_package_version,
      'author', v_author, 'reviewer', v_reviewer, 'publishedBy', v_teacher.staff_reference,
      'notes', v_notes, 'preservedVisibility', v_preserve_visibility
    )
  );

  perform platform.project_curriculum_package(
    v_package, v_hub_code, v_course_key, v_package_version, v_publication.id
  );

  perform platform.enrich_language_variant_marking_from_package(v_package);

  if coalesce(cardinality(v_marking_activity_keys), 0) > 0 then
    perform platform.assert_package_marking_coverage(
      platform.package_subset_for_marking_validation(v_package, v_marking_activity_keys)
    );
  end if;

  return query
  select
    v_publication.id, v_publication.hub_code, v_publication.course_key,
    v_publication.package_version, v_publication.status, v_publication.published_at,
    false;
end;
$function$;

comment on function platform.learner_curriculum_package(jsonb, text, text) is
  'Learner package: filters teacher-note blocks and strips answer keys from activities only (not whole package tree), then stamps identity fields.';

comment on function platform.publish_curriculum(text, text, text, text, text, text, jsonb, text, text, text) is
  'Staff curriculum publish. Preflight should validate full-package marking; publish runs marking coverage only on activity keys without an already-published matching version.';

commit;
