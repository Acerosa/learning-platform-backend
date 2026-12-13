begin;
create extension if not exists pgtap with schema extensions;
set local search_path = extensions, public, pg_catalog;

select plan(12);

-- Minimal package: one session activity that can be projected, then republished
-- through the already-published fast path without changing catalogue questions
-- or marking rows.

create function pg_temp.fastpath_package(
  p_version text,
  p_activity_version text,
  p_sort int default 1,
  p_option text default 'a',
  p_extra_activity boolean default false
)
returns jsonb
language sql
as $$
  select jsonb_build_object(
    'schema', 'lp.content.package',
    'schemaVersion', '0.1.0',
    'id', 'tlevel-software-development-content',
    'version', p_version,
    'hub', jsonb_build_object(
      'schema', 'lp.content.hub',
      'schemaVersion', '0.1.0',
      'id', 'tlevel-software-development',
      'version', '0.1.0',
      'metadata', jsonb_build_object('name', 'T Level Digital Software Development Hub'),
      'relationships', jsonb_build_object('curriculum', 'tlevel-software-development-curriculum')
    ),
    'curriculum', jsonb_build_object(
      'schema', 'lp.content.curriculum',
      'schemaVersion', '0.1.0',
      'id', 'tlevel-software-development-curriculum',
      'version', '0.1.0',
      'metadata', jsonb_build_object(
        'title', 'T Level Digital Software Development',
        'course', 't-level-digital-software-development'
      ),
      'relationships', jsonb_build_object(
        'learningOutcomes', jsonb_build_array('lo-fastpath'),
        'assignments', '[]'::jsonb,
        'weeks', jsonb_build_array('week-fastpath')
      )
    ),
    'learningOutcomes', jsonb_build_array(
      jsonb_build_object(
        'schema', 'lp.content.learning-outcome',
        'schemaVersion', '0.1.0',
        'id', 'lo-fastpath',
        'version', '0.1.0',
        'metadata', jsonb_build_object('title', 'Fastpath LO')
      )
    ),
    'assignments', '[]'::jsonb,
    'weeks', jsonb_build_array(
      jsonb_build_object(
        'schema', 'lp.content.week',
        'schemaVersion', '0.1.0',
        'id', 'week-fastpath',
        'version', '0.1.0',
        'metadata', jsonb_build_object(
          'title', 'Fastpath week',
          'teachingWeek', 90,
          'status', 'available'
        ),
        'relationships', jsonb_build_object('sessions', jsonb_build_array('session-fastpath'))
      )
    ),
    'sessions', jsonb_build_array(
      jsonb_build_object(
        'schema', 'lp.content.session',
        'schemaVersion', '0.1.0',
        'id', 'session-fastpath',
        'version', '0.1.0',
        'metadata', jsonb_build_object('title', 'Fastpath session', 'sortOrder', 1),
        'relationships', jsonb_build_object(
          'activities', (
            select jsonb_agg(activity_id order by ordinality)
            from (
              select 'fastpath-pad-' || g::text as activity_id, g::bigint as ordinality
              from generate_series(1, greatest(p_sort - 1, 0)) as g
              union all
              select 'fastpath-activity', greatest(p_sort, 1)::bigint
              union all
              select 'fastpath-activity-b', (greatest(p_sort, 1) + 1)::bigint
              where p_extra_activity
            ) as ordered_activities
          )
        )
      )
    ),
    'activities', case
      when p_extra_activity then jsonb_build_array(
        jsonb_build_object(
          'schema', 'lp.content.activity',
          'schemaVersion', '0.1.0',
          'id', 'fastpath-activity',
          'version', p_activity_version,
          'metadata', jsonb_build_object('title', 'Fastpath activity'),
          'blocks', jsonb_build_array(
            jsonb_build_object(
              'id', 'fastpath-block-1',
              'type', 'single-choice',
              'content', jsonb_build_object(
                'questionId', 'fastpath-activity:q1',
                'correctOptionId', p_option
              )
            )
          ),
          'relationships', jsonb_build_object('learningOutcomes', jsonb_build_array('lo-fastpath'))
        ),
        jsonb_build_object(
          'schema', 'lp.content.activity',
          'schemaVersion', '0.1.0',
          'id', 'fastpath-activity-b',
          'version', '1.0.0',
          'metadata', jsonb_build_object('title', 'Fastpath activity B'),
          'blocks', jsonb_build_array(
            jsonb_build_object(
              'id', 'fastpath-block-b1',
              'type', 'single-choice',
              'content', jsonb_build_object(
                'questionId', 'fastpath-activity-b:q1',
                'correctOptionId', 'b'
              )
            )
          ),
          'relationships', jsonb_build_object('learningOutcomes', jsonb_build_array('lo-fastpath'))
        )
      )
      else jsonb_build_array(
        jsonb_build_object(
          'schema', 'lp.content.activity',
          'schemaVersion', '0.1.0',
          'id', 'fastpath-activity',
          'version', p_activity_version,
          'metadata', jsonb_build_object('title', 'Fastpath activity'),
          'blocks', jsonb_build_array(
            jsonb_build_object(
              'id', 'fastpath-block-1',
              'type', 'single-choice',
              'content', jsonb_build_object(
                'questionId', 'fastpath-activity:q1',
                'correctOptionId', p_option
              )
            )
          ),
          'relationships', jsonb_build_object('learningOutcomes', jsonb_build_array('lo-fastpath'))
        )
      )
    end
  )
$$;

-- Ground module for T Level course if absent.
insert into learning.modules (id, course_id, stable_key, title, sort_order, active)
select
  platform.curriculum_catalogue_id(
    'module', 't-level-digital-software-development:tlevel-software-development'
  ),
  course.id,
  'tlevel-software-development',
  'T Level Digital Software Development',
  1,
  true
from learning.courses as course
where course.stable_key = 't-level-digital-software-development'
on conflict (course_id, stable_key) do nothing;

select lives_ok(
  $$select platform.project_curriculum_package(
    pg_temp.fastpath_package('9.9.1', '1.0.0', 1, 'a'),
    'tlevel-software-development',
    't-level-digital-software-development',
    '9.9.1',
    null
  )$$,
  'initial projection publishes fastpath activity 1.0.0'
);

select ok(
  exists (
    select 1
    from learning.activities as activity
    join learning.activity_versions as version on version.activity_id = activity.id
    join learning.question_marking as marking
      on marking.question_id in (
        select question.id
        from learning.questions as question
        where question.activity_version_id = version.id
      )
    where activity.stable_key = 'fastpath-activity'
      and version.version = '1.0.0'
      and version.published_at is not null
      and marking.spec->>'correctOptionId' = 'a'
  ),
  'initial projection stores published marking for option a'
);

create temporary table fastpath_marking_before as
select
  question.stable_key,
  marking.spec,
  marking.structure_fingerprint
from learning.question_marking as marking
join learning.questions as question on question.id = marking.question_id
join learning.activity_versions as version on version.id = question.activity_version_id
join learning.activities as activity on activity.id = version.activity_id
where activity.stable_key = 'fastpath-activity'
  and version.version = '1.0.0';

select lives_ok(
  $$select platform.project_curriculum_package(
    pg_temp.fastpath_package('9.9.2', '1.0.0', 3, 'z'),
    'tlevel-software-development',
    't-level-digital-software-development',
    '9.9.2',
    null
  )$$,
  'republish of immutable 1.0.0 via fast path succeeds even if package option text drifts'
);

select is(
  (
    select count(*)::int
    from learning.question_marking as marking
    join learning.questions as question on question.id = marking.question_id
    join learning.activity_versions as version on version.id = question.activity_version_id
    join learning.activities as activity on activity.id = version.activity_id
    where activity.stable_key = 'fastpath-activity'
      and version.version = '1.0.0'
  ),
  1,
  'fast path republish does not add marking rows'
);

select is(
  (
    select marking.spec->>'correctOptionId'
    from learning.question_marking as marking
    join learning.questions as question on question.id = marking.question_id
    join learning.activity_versions as version on version.id = question.activity_version_id
    join learning.activities as activity on activity.id = version.activity_id
    where activity.stable_key = 'fastpath-activity'
      and version.version = '1.0.0'
  ),
  'a',
  'fast path keeps immutable marking (does not adopt drifted package option z)'
);

select is(
  (
    select delivery.sort_order
    from learning.activity_delivery as delivery
    join learning.activity_versions as version on version.id = delivery.activity_version_id
    join learning.activities as activity on activity.id = version.activity_id
    where activity.stable_key = 'fastpath-activity'
      and version.version = '1.0.0'
      and delivery.group_id is null
    order by delivery.updated_at desc
    limit 1
  ),
  3,
  'fast path still refreshes delivery sort order for published versions'
);

select ok(
  (
    select count(*) = 1
      and bool_and(before.spec = after.spec)
      and bool_and(before.structure_fingerprint is not distinct from after.structure_fingerprint)
    from fastpath_marking_before as before
    join (
      select
        question.stable_key,
        marking.spec,
        marking.structure_fingerprint
      from learning.question_marking as marking
      join learning.questions as question on question.id = marking.question_id
      join learning.activity_versions as version on version.id = question.activity_version_id
      join learning.activities as activity on activity.id = version.activity_id
      where activity.stable_key = 'fastpath-activity'
        and version.version = '1.0.0'
    ) as after on after.stable_key = before.stable_key
  ),
  'marking fingerprint and spec unchanged after published fast-path republish'
);

select lives_ok(
  $$select platform.project_curriculum_package(
    pg_temp.fastpath_package('9.9.3', '1.1.0', 1, 'b', true),
    'tlevel-software-development',
    't-level-digital-software-development',
    '9.9.3',
    null
  )$$,
  'new activity version and additive activity still take the full projection path'
);

select ok(
  exists (
    select 1
    from learning.activities as activity
    join learning.activity_versions as version on version.activity_id = activity.id
    join learning.questions as question on question.activity_version_id = version.id
    join learning.question_marking as marking on marking.question_id = question.id
    where activity.stable_key = 'fastpath-activity'
      and version.version = '1.1.0'
      and marking.spec->>'correctOptionId' = 'b'
  ),
  'bumped activity version projects new marking on the full path'
);

select ok(
  exists (
    select 1
    from learning.activities as activity
    join learning.activity_versions as version on version.activity_id = activity.id
    where activity.stable_key = 'fastpath-activity-b'
      and version.version = '1.0.0'
      and version.published_at is not null
  ),
  'additive activity on republish is projected'
);

select throws_ok(
  $$select platform.project_curriculum_package(
    jsonb_set(
      pg_temp.fastpath_package('9.9.4', '2.0.0'),
      '{activities,0,blocks,0,type}',
      '"not-a-real-block"'
    ),
    'tlevel-software-development',
    't-level-digital-software-development',
    '9.9.4',
    null
  )$$,
  '22023',
  'CATALOGUE_PROJECTION_FAILED',
  'unknown interactive block types still fail closed on the full path'
);

select lives_ok(
  $$select platform.assert_package_marking_coverage(
    jsonb_build_object('activities', '[]'::jsonb)
  )$$,
  'coverage assert remains callable and chains alignment after projection changes'
);

select * from finish();
rollback;
