begin;
create extension if not exists pgtap with schema extensions;
set local search_path = extensions, public, pg_catalog;

select plan(5);

create function pg_temp.assignment_topup_package(
  p_version text,
  p_activity_version text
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
      'metadata', jsonb_build_object('name', 'T Level Digital Software Development Hub')
    ),
    'curriculum', jsonb_build_object(
      'metadata', jsonb_build_object(
        'title', 'T Level Digital Software Development',
        'course', 't-level-digital-software-development'
      )
    ),
    'learningOutcomes', '[]'::jsonb,
    'weeks', jsonb_build_array(
      jsonb_build_object(
        'id', 'week-topup',
        'metadata', jsonb_build_object('title', 'Week', 'teachingWeek', 91, 'status', 'available'),
        'relationships', jsonb_build_object('sessions', jsonb_build_array('session-topup'))
      )
    ),
    'sessions', jsonb_build_array(
      jsonb_build_object(
        'id', 'session-topup',
        'metadata', jsonb_build_object('title', 'Session', 'sortOrder', 1),
        'relationships', jsonb_build_object(
          'activities', jsonb_build_array('topup-activity', 'topup-activity-b')
        )
      )
    ),
    'activities', jsonb_build_array(
      jsonb_build_object(
        'id', 'topup-activity',
        'version', p_activity_version,
        'metadata', jsonb_build_object('title', 'Topup A'),
        'blocks', jsonb_build_array(
          jsonb_build_object(
            'id', 'topup-activity-q',
            'type', 'single-choice',
            'content', jsonb_build_object(
              'questionId', 'topup-activity:q',
              'prompt', 'Q',
              'options', jsonb_build_array(jsonb_build_object('id', 'a', 'label', 'A')),
              'correctOptionId', 'a'
            )
          )
        )
      ),
      jsonb_build_object(
        'id', 'topup-activity-b',
        'version', p_activity_version,
        'metadata', jsonb_build_object('title', 'Topup B'),
        'blocks', jsonb_build_array(
          jsonb_build_object(
            'id', 'topup-activity-b-q',
            'type', 'single-choice',
            'content', jsonb_build_object(
              'questionId', 'topup-activity-b:q',
              'prompt', 'Q2',
              'options', jsonb_build_array(jsonb_build_object('id', 'a', 'label', 'A')),
              'correctOptionId', 'a'
            )
          )
        )
      )
    )
  );
$$;

do $seed$
declare
  v_course_id uuid;
  v_year_id uuid;
  v_group_id uuid;
  g integer;
begin
  select course.id into v_course_id
  from learning.courses as course
  where course.stable_key = 't-level-digital-software-development';

  select academic_year.id into v_year_id
  from learning.academic_years as academic_year
  where academic_year.active
  order by academic_year.code
  limit 1;

  for g in 1..24 loop
    v_group_id := extensions.uuid_generate_v5(
      'c014a7e0-14e1-4c14-9e14-0a14c0140001'::uuid,
      'group-sim:t-level-digital-software-development:TOPUP-SIM-' || lpad(g::text, 2, '0')
    );
    insert into learning.groups (
      id, academic_year_id, course_id, code, name, active
    ) values (
      v_group_id, v_year_id, v_course_id,
      'TOPUP-SIM-' || lpad(g::text, 2, '0'),
      'Topup sim ' || g::text,
      true
    )
    on conflict (academic_year_id, course_id, code) do update set active = true;
  end loop;
end;
$seed$;

select lives_ok(
  $$select platform.project_curriculum_package(
    pg_temp.assignment_topup_package('9.9.1', '0.1.0'),
    'tlevel-software-development',
    't-level-digital-software-development',
    '9.9.1',
    null
  )$$,
  'initial projection seeds two activities'
);

select lives_ok(
  $$select platform.project_curriculum_package(
    pg_temp.assignment_topup_package('9.9.1', '0.1.0'),
    'tlevel-software-development',
    't-level-digital-software-development',
    '9.9.1',
    null
  )$$,
  'republish idempotent with 24 synthetic groups present'
);

select ok(
  (
    select count(*) = count(distinct (assignment.group_id, assignment.activity_version_id))
    from learning.activity_assignments as assignment
    join learning.groups as learner_group on learner_group.id = assignment.group_id
    join learning.activity_versions as version on version.id = assignment.activity_version_id
    join learning.activities as activity on activity.id = version.activity_id
    where learner_group.code like 'TOPUP-SIM-%'
      and activity.stable_key in ('topup-activity', 'topup-activity-b')
  ),
  'no duplicate assignment pairs across 24 synthetic groups'
);

insert into learning.groups (
  id, academic_year_id, course_id, code, name, active
)
select
  extensions.uuid_generate_v5(
    'c014a7e0-14e1-4c14-9e14-0a14c0140001'::uuid,
    'group-sim:t-level-digital-software-development:TOPUP-LATE'
  ),
  academic_year.id,
  course.id,
  'TOPUP-LATE',
  'Late join cohort',
  true
from learning.courses as course
cross join learning.academic_years as academic_year
where course.stable_key = 't-level-digital-software-development'
  and academic_year.active
on conflict (academic_year_id, course_id, code) do update set active = true;

select lives_ok(
  $$select platform.project_curriculum_package(
    pg_temp.assignment_topup_package('9.9.1', '0.1.0'),
    'tlevel-software-development',
    't-level-digital-software-development',
    '9.9.1',
    null
  )$$,
  'late group receives top-up on republish'
);

select is(
  (
    select count(distinct assignment.id)::int
    from learning.activity_assignments as assignment
    join learning.groups as learner_group on learner_group.id = assignment.group_id
    join learning.activity_versions as version on version.id = assignment.activity_version_id
    join learning.activities as activity on activity.id = version.activity_id
    where learner_group.code = 'TOPUP-LATE'
      and activity.stable_key in ('topup-activity', 'topup-activity-b')
  ),
  2,
  'late cohort gets both activities'
);

select * from finish();
rollback;