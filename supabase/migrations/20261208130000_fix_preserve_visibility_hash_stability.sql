-- Fix preserve_entity_visibility_statuses so idempotent republishes keep a
-- stable content_hash. The previous implementation rebuilt weeks/sessions
-- arrays even when statuses were unchanged, which changed jsonb::text and
-- caused DUPLICATE_VERSION on retry of the same package version.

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
