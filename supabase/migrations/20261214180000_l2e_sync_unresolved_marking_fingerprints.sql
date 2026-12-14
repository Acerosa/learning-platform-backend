-- Sync structure_fingerprint for 22 L2E single-choice questions where the
-- stored marking fingerprint no longer matches the published package block
-- fingerprint. Specs and correct answers are unchanged. This restores
-- assert_package_marking_coverage for catalogue content publishes without
-- modifying learner responses or activity versions.

do $$
declare
  v_package jsonb;
  v_updated integer := 0;
begin
  select publication.package
  into v_package
  from platform.curriculum_publications as publication
  where publication.hub_code = 'l2e-exploring-emerging-digital-technologies'
    and publication.course_key = 'gateway-level-2-digital-it-skills'
    and publication.status = 'published'
  limit 1;

  if v_package is null then
    raise notice 'l2e fingerprint sync skipped: no published package';
    return;
  end if;

  with targets(activity_key, question_key) as (
    values
      ('week-11-sales-opportunities', 'week-11-sales-opportunities-q2'),
      ('week-5-starter', 'week-5-starter-q2'),
      ('week-6-recap-connect', 'week-6-recap-connect-q2'),
      ('week-6-starter', 'week-6-starter-q2'),
      ('week-7-exit', 'week-7-exit-q1'),
      ('week-7-knowledge-check-b', 'week-7-kcb-q1'),
      ('week-7-knowledge-check-b', 'week-7-kcb-q2'),
      ('week-7-knowledge-check-b', 'week-7-kcb-q4'),
      ('week-7-recap-connect', 'week-7-recap-connect-q2'),
      ('week-7-starter', 'week-7-starter-q2'),
      ('week-8-both-contexts', 'week-8-both-contexts-q2'),
      ('week-8-compare', 'week-8-compare-q3'),
      ('week-8-exit', 'week-8-exit-q1'),
      ('week-8-knowledge-check', 'week-8-kc-q1'),
      ('week-8-knowledge-check', 'week-8-kc-q4'),
      ('week-8-knowledge-check-b', 'week-8-kcb-q4'),
      ('week-8-recap-uses', 'week-8-recap-uses-q1'),
      ('week-8-recap-uses', 'week-8-recap-uses-q2'),
      ('week-8-remote-feedback', 'week-8-remote-feedback-q2'),
      ('week-8-starter', 'week-8-starter-q1'),
      ('week-8-starter', 'week-8-starter-q2'),
      ('week-9-scenario-games', 'week-9-scenario-games-q7')
  ),
  package_fp as (
    select
      target.activity_key,
      target.question_key,
      question.id as question_id,
      (
        select learning.block_question_fingerprint(
          target.activity_key,
          target.question_key,
          block.value
        )
        from jsonb_array_elements(coalesce(v_package->'activities', '[]'::jsonb)) as activity(value)
        cross join lateral jsonb_array_elements(
          coalesce(activity.value->'blocks', '[]'::jsonb)
        ) as block(value)
        where activity.value->>'id' = target.activity_key
          and learning.block_question_fingerprint(
            target.activity_key,
            target.question_key,
            block.value
          ) is not null
        limit 1
      ) as package_fingerprint
    from targets as target
    join learning.activities as activity
      on activity.stable_key = target.activity_key
    join learning.activity_versions as activity_version
      on activity_version.activity_id = activity.id
     and activity_version.version = '0.1.0'
    join learning.questions as question
      on question.activity_version_id = activity_version.id
     and question.stable_key = target.question_key
  ),
  updated as (
    update learning.question_marking as marking
    set structure_fingerprint = package_fp.package_fingerprint
    from package_fp
    where marking.question_id = package_fp.question_id
      and package_fp.package_fingerprint is not null
      and marking.structure_fingerprint is distinct from package_fp.package_fingerprint
    returning marking.question_id
  )
  select count(*)::integer into v_updated from updated;

  raise notice 'l2e fingerprint sync updated % question_marking rows', v_updated;
end;
$$;
