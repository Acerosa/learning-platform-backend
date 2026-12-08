-- Server-authoritative week visibility (mirrors set_session_visibility) and
-- preserve existing week/session statuses on content publishes so catalogue
-- releases do not overwrite administrator post/unpost decisions.

create or replace function platform.preserve_entity_visibility_statuses(
  p_incoming jsonb,
  p_previous jsonb
)
returns jsonb
language plpgsql
immutable
set search_path to ''
as $$
declare
  v_package jsonb := p_incoming;
  v_prev_weeks jsonb := coalesce(p_previous->'weeks', '[]'::jsonb);
  v_prev_sessions jsonb := coalesce(p_previous->'sessions', '[]'::jsonb);
  v_changed boolean := false;
  v_weeks jsonb;
  v_sessions jsonb;
begin
  if p_incoming is null or jsonb_typeof(p_incoming) <> 'object' then
    return p_incoming;
  end if;
  if p_previous is null or jsonb_typeof(p_previous) <> 'object' then
    return p_incoming;
  end if;

  -- Rebuild weeks only when an overlapping id would change status. Returning
  -- p_incoming unchanged preserves content_hash for idempotent republishes.
  select coalesce(jsonb_agg(
    case
      when prev_status is null
        or prev_status is not distinct from nullif(btrim(incoming.elem->'metadata'->>'status'), '')
        then incoming.elem
      else jsonb_set(
        incoming.elem,
        '{metadata,status}',
        to_jsonb(prev_status),
        true
      )
    end
    order by incoming.ordinality
  ), '[]'::jsonb)
  into v_weeks
  from jsonb_array_elements(coalesce(v_package->'weeks', '[]'::jsonb))
    with ordinality as incoming(elem, ordinality)
  left join lateral (
    select nullif(btrim(value->'metadata'->>'status'), '') as prev_status
    from jsonb_array_elements(v_prev_weeks) as value
    where value->>'id' = incoming.elem->>'id'
    limit 1
  ) as prev on true;

  if exists (
    select 1
    from jsonb_array_elements(coalesce(v_package->'weeks', '[]'::jsonb)) as incoming(elem)
    join jsonb_array_elements(v_prev_weeks) as prev(elem)
      on prev.elem->>'id' = incoming.elem->>'id'
    where nullif(btrim(prev.elem->'metadata'->>'status'), '')
      is distinct from nullif(btrim(incoming.elem->'metadata'->>'status'), '')
  ) then
    v_package := jsonb_set(v_package, '{weeks}', v_weeks, true);
    v_changed := true;
  end if;

  select coalesce(jsonb_agg(
    case
      when prev_status is null
        or prev_status is not distinct from nullif(btrim(incoming.elem->'metadata'->>'status'), '')
        then incoming.elem
      else jsonb_set(
        incoming.elem,
        '{metadata,status}',
        to_jsonb(prev_status),
        true
      )
    end
    order by incoming.ordinality
  ), '[]'::jsonb)
  into v_sessions
  from jsonb_array_elements(coalesce(v_package->'sessions', '[]'::jsonb))
    with ordinality as incoming(elem, ordinality)
  left join lateral (
    select nullif(btrim(value->'metadata'->>'status'), '') as prev_status
    from jsonb_array_elements(v_prev_sessions) as value
    where value->>'id' = incoming.elem->>'id'
    limit 1
  ) as prev on true;

  if exists (
    select 1
    from jsonb_array_elements(coalesce(v_package->'sessions', '[]'::jsonb)) as incoming(elem)
    join jsonb_array_elements(v_prev_sessions) as prev(elem)
      on prev.elem->>'id' = incoming.elem->>'id'
    where nullif(btrim(prev.elem->'metadata'->>'status'), '')
      is distinct from nullif(btrim(incoming.elem->'metadata'->>'status'), '')
  ) then
    v_package := jsonb_set(v_package, '{sessions}', v_sessions, true);
    v_changed := true;
  end if;

  if not v_changed then
    return p_incoming;
  end if;

  return v_package;
end;
$$;

revoke all on function platform.preserve_entity_visibility_statuses(jsonb, jsonb)
  from public, anon, authenticated;
grant execute on function platform.preserve_entity_visibility_statuses(jsonb, jsonb)
  to postgres, service_role;

comment on function platform.preserve_entity_visibility_statuses(jsonb, jsonb) is
  'Copies week/session metadata.status from the previously published package onto matching ids in an incoming content package. New ids keep the incoming status.';

create or replace function platform.set_week_visibility(
  p_hub_code text,
  p_course_key text,
  p_week_id text,
  p_status text
)
returns table (
  publication_id uuid,
  previous_package_version text,
  package_version text,
  week_id text,
  previous_status text,
  status text,
  idempotent boolean
)
language plpgsql
security definer
set search_path to ''
as $$
#variable_conflict use_column
declare
  v_auth_user_id uuid;
  v_teacher learning.teachers%rowtype;
  v_hub_code text;
  v_course_key text;
  v_week_id text;
  v_status text;
  v_current platform.curriculum_publications%rowtype;
  v_package jsonb;
  v_week jsonb;
  v_previous_status text;
  v_next_version text;
  v_notes text;
  v_hash text;
  v_publication platform.curriculum_publications%rowtype;
  v_action text;
  v_learner_package jsonb;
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

  v_hub_code := lower(nullif(btrim(p_hub_code), ''));
  v_course_key := lower(nullif(btrim(p_course_key), ''));
  v_week_id := nullif(btrim(p_week_id), '');
  v_status := lower(nullif(btrim(p_status), ''));

  if v_hub_code is null then
    raise exception using errcode = '22023', message = 'HUB_NOT_FOUND';
  end if;
  if v_course_key is null then
    raise exception using errcode = '22023', message = 'COURSE_NOT_FOUND';
  end if;
  if v_week_id is null then
    raise exception using errcode = '22023', message = 'WEEK_NOT_FOUND';
  end if;
  if v_status is null or v_status not in ('available', 'planned') then
    raise exception using errcode = '22023', message = 'WEEK_STATUS_INVALID';
  end if;

  if not exists (
    select 1 from platform.hubs as hub
    where hub.hub_code = v_hub_code and hub.active
  ) then
    raise exception using errcode = '22023', message = 'HUB_NOT_FOUND';
  end if;

  if not exists (
    select 1 from learning.courses as course
    where course.stable_key = v_course_key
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

  select publication.*
  into v_current
  from platform.curriculum_publications as publication
  where publication.hub_code = v_hub_code
    and publication.course_key = v_course_key
    and publication.status = 'published'
  for update;

  if not found then
    raise exception using errcode = '22023', message = 'PUBLICATION_NOT_FOUND';
  end if;

  v_package := v_current.package;
  select value
  into v_week
  from jsonb_array_elements(coalesce(v_package->'weeks', '[]'::jsonb)) as value
  where value->>'id' = v_week_id
  limit 1;

  if v_week is null then
    raise exception using errcode = '22023', message = 'WEEK_NOT_FOUND';
  end if;

  v_previous_status := lower(nullif(btrim(coalesce(v_week->'metadata'->>'status', '')), ''));
  if v_previous_status is null then
    v_previous_status := 'planned';
  end if;

  if v_previous_status = v_status then
    return query
    select
      v_current.id,
      v_current.package_version,
      v_current.package_version,
      v_week_id,
      v_previous_status,
      v_status,
      true;
    return;
  end if;

  v_package := jsonb_set(
    v_package,
    '{weeks}',
    (
      select coalesce(jsonb_agg(
        case
          when week_doc.value->>'id' = v_week_id then
            jsonb_set(
              week_doc.value,
              '{metadata,status}',
              to_jsonb(v_status),
              true
            )
          else week_doc.value
        end
        order by ordinality
      ), '[]'::jsonb)
      from jsonb_array_elements(coalesce(v_package->'weeks', '[]'::jsonb))
        with ordinality as week_doc(value, ordinality)
    ),
    true
  );

  -- Structural validation only. Do not re-run marking coverage: visibility
  -- must work even when historical catalogue items have unresolved specs.
  perform platform.validate_curriculum_package(v_package);

  v_next_version := platform.bump_patch_version(v_current.package_version);
  v_action := case when v_status = 'available' then 'post' else 'remove' end;
  v_notes := format('Week visibility: %s %s', v_action, v_week_id);
  v_hash := encode(extensions.digest(v_package::text, 'sha256'), 'hex');

  update platform.curriculum_publications
  set status = 'superseded'
  where hub_code = v_hub_code
    and course_key = v_course_key
    and status = 'published';

  v_learner_package := platform.learner_curriculum_package(
    v_package,
    v_next_version,
    v_current.source_package_version
  );
  if v_learner_package is null or jsonb_typeof(v_learner_package) <> 'object' then
    raise exception using errcode = '22023', message = 'LEARNER_PACKAGE_GENERATION_FAILED';
  end if;

  insert into platform.curriculum_publications (
    hub_code,
    course_key,
    package_version,
    schema_version,
    source_package_version,
    status,
    package,
    learner_package,
    learner_package_sanitisation_version,
    content_hash,
    author,
    reviewer,
    publication_notes,
    published_by_auth_user_id,
    published_by_staff_reference
  ) values (
    v_hub_code,
    v_course_key,
    v_next_version,
    v_current.schema_version,
    v_current.source_package_version,
    'published',
    v_package,
    v_learner_package,
    platform.learner_package_sanitisation_version(),
    v_hash,
    coalesce(nullif(btrim(v_teacher.display_name), ''), v_teacher.staff_reference),
    '',
    v_notes,
    v_auth_user_id,
    v_teacher.staff_reference
  )
  returning * into v_publication;

  insert into platform.audit_events (
    event_key,
    actor_auth_user_id,
    actor_type,
    entity_type,
    entity_key,
    outcome,
    context
  ) values (
    'curriculum.publication.published',
    v_auth_user_id,
    'staff',
    'curriculum-publication',
    v_publication.id::text,
    'succeeded',
    jsonb_build_object(
      'hubCode', v_hub_code,
      'courseKey', v_course_key,
      'version', v_next_version,
      'schemaVersion', v_publication.schema_version,
      'packageVersion', v_publication.source_package_version,
      'author', v_publication.author,
      'publishedBy', v_teacher.staff_reference,
      'notes', v_notes,
      'weekId', v_week_id,
      'weekStatus', v_status,
      'previousWeekStatus', v_previous_status,
      'previousVersion', v_current.package_version
    )
  );

  perform platform.project_curriculum_package(
    v_package,
    v_hub_code,
    v_course_key,
    v_next_version,
    v_publication.id
  );

  return query
  select
    v_publication.id,
    v_current.package_version,
    v_next_version,
    v_week_id,
    v_previous_status,
    v_status,
    false;
end;
$$;

revoke all on function platform.set_week_visibility(text, text, text, text)
  from public, anon, authenticated;
grant execute on function platform.set_week_visibility(text, text, text, text)
  to authenticated, service_role;

comment on function platform.set_week_visibility(text, text, text, text) is
  'Publishes a patch version that updates one week.metadata.status. Does not accept client package JSON and does not re-assert marking coverage.';

create or replace function admin_api.set_week_visibility(
  p_hub_code text,
  p_course_key text,
  p_week_id text,
  p_status text
)
returns table (
  publication_id uuid,
  previous_package_version text,
  package_version text,
  week_id text,
  previous_status text,
  status text,
  idempotent boolean
)
language sql
security invoker
set search_path = ''
as $$
  select *
  from platform.set_week_visibility(
    p_hub_code,
    p_course_key,
    p_week_id,
    p_status
  )
$$;

comment on function admin_api.set_week_visibility(text, text, text, text) is
  'Staff wrapper for platform.set_week_visibility. Browser must not send package JSON.';

revoke all on function admin_api.set_week_visibility(text, text, text, text)
  from public, anon, authenticated;
grant execute on function admin_api.set_week_visibility(text, text, text, text)
  to authenticated, service_role;

-- Preserve administrator-controlled week/session statuses on content publishes.
CREATE OR REPLACE FUNCTION platform.publish_curriculum(p_lifecycle_status text, p_hub_code text, p_course_key text, p_package_version text, p_schema_version text, p_source_package_version text, p_package jsonb, p_author text, p_reviewer text, p_publication_notes text)
 RETURNS TABLE(id uuid, hub_code text, course_key text, package_version text, status text, published_at timestamp with time zone, idempotent boolean)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
  -- Dedicated visibility RPCs own post/unpost. Content publishes preserve
  -- existing statuses unless notes explicitly request a visibility publish.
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
    select 1
    from platform.hubs as hub
    where hub.hub_code = v_hub_code
      and hub.active
  ) then
    raise exception using errcode = '22023', message = 'HUB_NOT_FOUND';
  end if;

  if not exists (
    select 1
    from learning.courses as course
    where course.stable_key = v_course_key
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
    hub_code,
    course_key,
    package_version,
    schema_version,
    source_package_version,
    status,
    package,
    learner_package,
    learner_package_sanitisation_version,
    content_hash,
    author,
    reviewer,
    publication_notes,
    published_by_auth_user_id,
    published_by_staff_reference
  ) values (
    v_hub_code,
    v_course_key,
    v_package_version,
    v_schema_version,
    v_source_package_version,
    'published',
    v_package,
    v_learner_package,
    platform.learner_package_sanitisation_version(),
    v_hash,
    v_author,
    v_reviewer,
    v_notes,
    v_auth_user_id,
    v_teacher.staff_reference
  )
  returning * into v_publication;

  insert into platform.audit_events (
    event_key,
    actor_auth_user_id,
    actor_type,
    entity_type,
    entity_key,
    outcome,
    context
  ) values (
    'curriculum.publication.published',
    v_auth_user_id,
    'staff',
    'curriculum-publication',
    v_publication.id::text,
    'succeeded',
    jsonb_build_object(
      'hubCode', v_hub_code,
      'courseKey', v_course_key,
      'version', v_package_version,
      'schemaVersion', v_schema_version,
      'packageVersion', v_source_package_version,
      'author', v_author,
      'reviewer', v_reviewer,
      'publishedBy', v_teacher.staff_reference,
      'notes', v_notes,
      'preservedVisibility', v_preserve_visibility
    )
  );

  perform platform.project_curriculum_package(
    v_package,
    v_hub_code,
    v_course_key,
    v_package_version,
    v_publication.id
  );

  perform platform.enrich_language_variant_marking_from_package(v_package);
  perform platform.assert_package_marking_coverage(v_package);

  return query
  select
    v_publication.id,
    v_publication.hub_code,
    v_publication.course_key,
    v_publication.package_version,
    v_publication.status,
    v_publication.published_at,
    false;
end;
$function$;
