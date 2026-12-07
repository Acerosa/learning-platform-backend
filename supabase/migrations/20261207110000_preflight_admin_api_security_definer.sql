-- Hotfix: admin_api.validate_curriculum_publication_preflight must run as
-- SECURITY DEFINER. The platform.* implementation deliberately revokes EXECUTE
-- from authenticated, so a SECURITY INVOKER wrapper cannot call it and staff
-- preflight fails with permission denied before any package checks run.
-- AuthZ remains explicit: auth.uid() required and platform_admin role checked.

begin;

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
security definer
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
  'Staff platform_admin SECURITY DEFINER wrapper for non-mutating curriculum publication preflight.';

commit;
