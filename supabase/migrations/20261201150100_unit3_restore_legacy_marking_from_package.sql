-- Unit 3 only: restore missing automatic marking onto published legacy
-- question rows that cover staff-package canonical keys.
--
-- Why existing mechanisms are insufficient:
-- - platform.find_staff_block_for_question only matches exact / activity-prefixed
--   questionIds, so MW-Q1 cannot locate week2-malware-symptoms:mw-q1 blocks.
-- - Published questions are immutable; aliases cannot be inserted onto live
--   activity versions without disabling question immutability.
-- - Bumping package activity versions is unsafe: latest catalogue marking can
--   diverge from the staff package (mode/option mismatches observed on prod).
--
-- This restore:
-- - scopes to hub unit-3-cyber-security published package only
-- - maps package expected keys → legacy questions via legacy_question_key_covers
-- - inserts marking specs copied from the staff package (authoritative answers)
-- - is transactional, idempotent (on conflict do nothing / skip existing)
-- - preserves historical attempts/responses/drafts (no student-row writes)
-- - re-enables marking immutability on success or failure

begin;

do $restore$
declare
  v_activity jsonb;
  v_activity_key text;
  v_activity_version text;
  v_expected record;
  v_question_id uuid;
  v_question_key text;
  v_activity_id uuid;
  v_has_own boolean;
  v_fingerprint text;
  v_inserted int := 0;
  v_skipped_marked int := 0;
  v_unmapped int := 0;
  v_expected_total int := 0;
  v_has_unit3 boolean := false;
begin
  if to_regprocedure('platform.legacy_question_key_covers(text,text,text)') is null then
    raise exception using
      errcode = '55000',
      message = 'UNIT3_MARKING_RESTORE_PRECONDITION_FAILED',
      detail = 'platform.legacy_question_key_covers must exist before Unit 3 legacy marking restore';
  end if;

  select exists (
    select 1
    from platform.curriculum_publications as publication
    where publication.hub_code = 'unit-3-cyber-security'
      and publication.status = 'published'
  ) into v_has_unit3;

  if not v_has_unit3 then
    raise notice 'unit3 legacy marking restore skipped: no published unit-3-cyber-security package';
    return;
  end if;

  alter table learning.question_marking
    disable trigger question_marking_immutable_after_publication;

  begin
    for v_activity in
      select act
      from platform.curriculum_publications as publication
      cross join lateral jsonb_array_elements(
        coalesce(publication.package->'activities', '[]'::jsonb)
      ) as act
      where publication.hub_code = 'unit-3-cyber-security'
        and publication.status = 'published'
    loop
      v_activity_key := v_activity->>'id';
      v_activity_version := v_activity->>'version';

      if coalesce(v_activity_key, '') = ''
         or coalesce(v_activity_version, '') !~ '^[0-9]+\.[0-9]+\.[0-9]+$' then
        continue;
      end if;

      for v_expected in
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
          from jsonb_array_elements(coalesce(v_activity->'blocks', '[]'::jsonb)) as block(value)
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
      loop
        v_expected_total := v_expected_total + 1;
        v_question_id := null;
        v_question_key := null;
        v_activity_id := null;
        v_has_own := false;

        select
          question.id,
          question.stable_key,
          activity.id,
          exists (
            select 1
            from learning.question_marking as marking
            where marking.question_id = question.id
          )
        into
          v_question_id,
          v_question_key,
          v_activity_id,
          v_has_own
        from learning.activities as activity
        join learning.activity_versions as activity_version
          on activity_version.activity_id = activity.id
         and activity_version.version = v_activity_version
         and activity_version.published_at is not null
        join learning.questions as question
          on question.activity_version_id = activity_version.id
        where activity.stable_key = v_activity_key
          and platform.legacy_question_key_covers(
            v_activity_key,
            v_expected.question_key,
            question.stable_key
          )
        order by
          case
            when lower(question.stable_key) = lower(v_expected.question_key) then 0
            when lower(v_expected.question_key)
              = lower(v_activity_key || ':' || question.stable_key) then 1
            else 2
          end,
          question.ordinal
        limit 1;

        if v_question_id is null then
          v_unmapped := v_unmapped + 1;
          continue;
        end if;

        if v_has_own then
          v_skipped_marked := v_skipped_marked + 1;
          continue;
        end if;

        v_fingerprint := learning.published_question_fingerprint(
          v_activity_key,
          v_activity_version,
          v_question_key
        );

        insert into learning.question_marking (
          question_id,
          spec,
          structure_fingerprint,
          bound_activity_id,
          bound_question_key
        )
        values (
          v_question_id,
          v_expected.spec,
          v_fingerprint,
          v_activity_id,
          v_question_key
        )
        on conflict (question_id) do nothing;

        if found then
          v_inserted := v_inserted + 1;
        end if;
      end loop;
    end loop;
  exception
    when others then
      alter table learning.question_marking
        enable trigger question_marking_immutable_after_publication;
      raise;
  end;

  alter table learning.question_marking
    enable trigger question_marking_immutable_after_publication;

  raise notice
    'unit3 legacy marking restore expected=% inserted=% already_marked=% unmapped=%',
    v_expected_total,
    v_inserted,
    v_skipped_marked,
    v_unmapped;
end;
$restore$;

-- Post-remediation helper for isolated/production verification (read-only aside from
-- no writes). Raises MARKING_ALIGNMENT_INVALID when the published Unit 3 package
-- still fails the strengthened assert.
create or replace function platform.verify_unit3_published_marking_alignment()
returns void
language plpgsql
stable
set search_path = ''
as $$
declare
  v_package jsonb;
begin
  select publication.package
  into v_package
  from platform.curriculum_publications as publication
  where publication.hub_code = 'unit-3-cyber-security'
    and publication.status = 'published'
  order by publication.published_at desc nulls last
  limit 1;

  if v_package is null then
    raise exception using
      errcode = '22023',
      message = 'UNIT3_PUBLICATION_MISSING',
      detail = 'No published unit-3-cyber-security package to verify';
  end if;

  perform platform.assert_package_marking_alignment(v_package);
end;
$$;

revoke all on function platform.verify_unit3_published_marking_alignment()
  from public, anon, authenticated;

comment on function platform.verify_unit3_published_marking_alignment() is
  'Verifies the published Unit 3 staff package against assert_package_marking_alignment after legacy marking restore. Does not modify data.';

commit;
