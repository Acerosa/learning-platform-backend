begin;
create extension if not exists pgtap with schema extensions;
set local search_path = extensions, public, pg_catalog;

select plan(18);

create function pg_temp.s1s3_package(p_version text, p_activity_version text, p_prompt text)
returns jsonb
language sql
as $$
  select jsonb_build_object(
    'schema', 'lp.content.package',
    'schemaVersion', '0.1.0',
    'id', 'tlevel-software-development-content',
    'version', p_version,
    'hub', jsonb_build_object('metadata', jsonb_build_object('name', 'Hub')),
    'curriculum', jsonb_build_object(
      'metadata', jsonb_build_object(
        'title', 'T Level',
        'course', 't-level-digital-software-development'
      )
    ),
    'learningOutcomes', '[]'::jsonb,
    'assignments', '[]'::jsonb,
    'weeks', jsonb_build_array(
      jsonb_build_object(
        'id', 'week-s1s3',
        'metadata', jsonb_build_object('title', 'W', 'teachingWeek', 93, 'status', 'available'),
        'relationships', jsonb_build_object('sessions', jsonb_build_array('sess-s1s3'))
      )
    ),
    'sessions', jsonb_build_array(
      jsonb_build_object(
        'id', 'sess-s1s3',
        'metadata', jsonb_build_object('title', 'S', 'sortOrder', 1),
        'relationships', jsonb_build_object('activities', jsonb_build_array('s1s3-fingerprint-act'))
      )
    ),
    'activities', jsonb_build_array(
      jsonb_build_object(
        'id', 's1s3-fingerprint-act',
        'version', p_activity_version,
        'metadata', jsonb_build_object('title', 'S1 S3 act'),
        'blocks', jsonb_build_array(
          jsonb_build_object(
            'id', 's1s3q1',
            'type', 'single-choice',
            'content', jsonb_build_object(
              'questionId', 's1s3q1',
              'sourceQuestionId', 's1s3q1',
              'prompt', p_prompt,
              'options', jsonb_build_array(
                jsonb_build_object('id', 'a', 'label', 'A'),
                jsonb_build_object('id', 'b', 'label', 'B')
              ),
              'correctOptionId', 'a'
            )
          )
        )
      )
    )
  );
$$;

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

select is(
  (
    select fingerprint
    from platform.package_question_fingerprints(pg_temp.s1s3_package('9.9.20', '0.1.0', 'Which?'))
    where activity_key = 's1s3-fingerprint-act'
      and question_key = 's1s3q1'
  ),
  learning.block_question_fingerprint(
    's1s3-fingerprint-act',
    's1s3q1',
    jsonb_build_object(
      'id', 's1s3q1',
      'type', 'single-choice',
      'content', jsonb_build_object(
        'questionId', 's1s3q1',
        'sourceQuestionId', 's1s3q1',
        'prompt', 'Which?',
        'options', jsonb_build_array(
          jsonb_build_object('id', 'a', 'label', 'A'),
          jsonb_build_object('id', 'b', 'label', 'B')
        ),
        'correctOptionId', 'a'
      )
    )
  ),
  'set-based package fingerprints match block_question_fingerprint for a new key'
);

select set_config('learning.published_fingerprint_calls', '0', true);

select lives_ok(
  $$select platform.project_curriculum_package(
    pg_temp.s1s3_package('9.9.20', '0.1.0', 'Which?'),
    'tlevel-software-development',
    't-level-digital-software-development',
    '9.9.20',
    null
  )$$,
  'new-key publish projects unpublished marking'
);

select is(
  current_setting('learning.published_fingerprint_calls', true),
  '0',
  'new-key projection does not call published_question_fingerprint'
);

select ok(
  (
    select marking.structure_fingerprint is not null
    from learning.activities as activity
    join learning.activity_versions as version
      on version.activity_id = activity.id
     and version.version = '0.1.0'
    join learning.questions as question
      on question.activity_version_id = version.id
     and question.stable_key = 's1s3q1'
    join learning.question_marking as marking
      on marking.question_id = question.id
    where activity.stable_key = 's1s3-fingerprint-act'
  ),
  'new-key publish stores a structure fingerprint from the argument package'
);

select is(
  (
    select marking.structure_fingerprint
    from learning.activities as activity
    join learning.activity_versions as version
      on version.activity_id = activity.id
     and version.version = '0.1.0'
    join learning.questions as question
      on question.activity_version_id = version.id
     and question.stable_key = 's1s3q1'
    join learning.question_marking as marking
      on marking.question_id = question.id
    where activity.stable_key = 's1s3-fingerprint-act'
  ),
  (
    select fingerprint
    from platform.package_question_fingerprints(pg_temp.s1s3_package('9.9.20', '0.1.0', 'Which?'))
    where activity_key = 's1s3-fingerprint-act'
      and question_key = 's1s3q1'
  ),
  'stored fingerprint equals the set-based argument-package fingerprint'
);

select lives_ok(
  $$select platform.project_curriculum_package(
    pg_temp.s1s3_package('9.9.21', '0.2.0', 'Which?'),
    'tlevel-software-development',
    't-level-digital-software-development',
    '9.9.21',
    null
  )$$,
  'republish of identical structure projects a new unpublished version'
);

select ok(
  (
    select marking.structure_fingerprint is null
    from learning.activities as activity
    join learning.activity_versions as version
      on version.activity_id = activity.id
     and version.version = '0.2.0'
    join learning.questions as question
      on question.activity_version_id = version.id
     and question.stable_key = 's1s3q1'
    join learning.question_marking as marking
      on marking.question_id = question.id
    where activity.stable_key = 's1s3-fingerprint-act'
  ),
  'identical-structure republish leaves the new row unbound so the unique fingerprint is not duplicated'
);

-- Option B / Unit 3: learner-facing published version has no own marking;
-- the compatible unpublished rule binds via fingerprint.
insert into learning.activities (
  id, module_id, stable_key, title, activity_type, git_path, active
)
select
  'c3000000-0000-4000-8000-0000000000a1',
  module.id,
  's1s3-option-b-act',
  'Option B act',
  'test-only',
  'supabase/tests/database/publish_marking_fingerprint_s1_s3.test.sql',
  true
from learning.modules as module
where module.stable_key = 'tlevel-software-development'
limit 1;

insert into learning.activity_versions (
  id, activity_id, version, content_hash, max_score, question_count
) values
  ('c3000000-0000-4000-8000-0000000000b0', 'c3000000-0000-4000-8000-0000000000a1', '1.0.0', repeat('aa', 32), 1, 1),
  ('c3000000-0000-4000-8000-0000000000b1', 'c3000000-0000-4000-8000-0000000000a1', '1.1.0', repeat('ab', 32), 1, 1);

insert into learning.questions (
  id, activity_version_id, stable_key, section_key, section_title,
  question_type, analytics_title, ordinal, max_score
) values
  ('c3000000-0000-4000-8000-0000000000c0', 'c3000000-0000-4000-8000-0000000000b0', 'S1S3-OB1', 'test', 'Test', 'single', 'S1S3-OB1', 1, 1),
  ('c3000000-0000-4000-8000-0000000000c1', 'c3000000-0000-4000-8000-0000000000b1', 'S1S3-OB1', 'test', 'Test', 'single', 'S1S3-OB1', 1, 1);

insert into platform.curriculum_publications (
  hub_code, course_key, package_version, schema_version, source_package_version,
  status, package, content_hash, author, published_by_auth_user_id, published_by_staff_reference
) values (
  's1s3-option-b-hub',
  'ocr-level-3-it',
  '1.0.0',
  '0.1.0',
  '0.1.0',
  'published',
  jsonb_build_object('activities', jsonb_build_array(jsonb_build_object(
    'id', 's1s3-option-b-act',
    'version', '1.0.0',
    'blocks', jsonb_build_array(
      jsonb_build_object(
        'type', 'single-choice',
        'id', 'S1S3-OB1',
        'content', jsonb_build_object(
          'questionId', 'S1S3-OB1',
          'sourceQuestionId', 's1s3-ob1',
          'prompt', 'Option B?',
          'options', jsonb_build_array(
            jsonb_build_object('id', 'a', 'label', 'Yes'),
            jsonb_build_object('id', 'b', 'label', 'No')
          ),
          'correctOptionId', 'b'
        )
      )
    )
  ))),
  repeat('b', 64),
  'S1S3 option B',
  '20000000-0000-4000-8000-000000000003',
  'TEST'
);

insert into learning.question_marking (question_id, spec)
values (
  'c3000000-0000-4000-8000-0000000000c1',
  jsonb_build_object('mode', 'single-choice', 'correctOptionId', 'b')
);

update learning.question_marking
set structure_fingerprint = learning.published_question_fingerprint(
  's1s3-option-b-act', '1.0.0', 'S1S3-OB1'
)
where question_id = 'c3000000-0000-4000-8000-0000000000c1';

select is(
  learning.resolve_marking_question('c3000000-0000-4000-8000-0000000000c0'),
  'c3000000-0000-4000-8000-0000000000c1'::uuid,
  'Option B / Unit 3: identical structure resolves to the bound published-compatible rule'
);

select throws_ok(
  $$insert into learning.question_marking (question_id, spec, structure_fingerprint)
    values (
      'c3000000-0000-4000-8000-0000000000c0',
      '{"mode":"single-choice","correctOptionId":"a"}'::jsonb,
      (select structure_fingerprint from learning.question_marking where question_id = 'c3000000-0000-4000-8000-0000000000c1')
    )$$,
  '23505',
  'duplicate key value violates unique constraint "question_marking_structure_fingerprint_unique"',
  'a conflicting answer for the same question structure is still rejected'
);

-- Restore job: unpublished insert skips the walk; explicit fingerprint fill still works.
insert into learning.activities (
  id, module_id, stable_key, title, activity_type, git_path, active
)
select
  'c3000000-0000-4000-8000-000000000001',
  module.id,
  's1s3-restore-act',
  'Restore act',
  'test-only',
  'supabase/tests/database/publish_marking_fingerprint_s1_s3.test.sql',
  true
from learning.modules as module
where module.stable_key = 'tlevel-software-development'
limit 1;

insert into learning.activity_versions (
  id, activity_id, version, content_hash, max_score, question_count
) values (
  'c3000000-0000-4000-8000-000000000010',
  'c3000000-0000-4000-8000-000000000001',
  '1.0.0',
  repeat('e', 64),
  1,
  1
);

insert into learning.questions (
  id, activity_version_id, stable_key, section_key, section_title,
  question_type, analytics_title, ordinal, max_score
) values (
  'c3000000-0000-4000-8000-000000000020',
  'c3000000-0000-4000-8000-000000000010',
  'S1S3-R1',
  'test',
  'Test',
  'single',
  'S1S3-R1',
  1,
  1
);

insert into platform.curriculum_publications (
  hub_code, course_key, package_version, schema_version, source_package_version,
  status, package, content_hash, author, published_by_auth_user_id, published_by_staff_reference
) values (
  's1s3-restore-hub',
  'ocr-level-3-it',
  '1.0.0',
  '0.1.0',
  '0.1.0',
  'published',
  jsonb_build_object('activities', jsonb_build_array(jsonb_build_object(
    'id', 's1s3-restore-act',
    'version', '1.0.0',
    'blocks', jsonb_build_array(
      jsonb_build_object(
        'type', 'single-choice',
        'id', 'S1S3-R1',
        'content', jsonb_build_object(
          'questionId', 'S1S3-R1',
          'sourceQuestionId', 's1s3-r1',
          'prompt', 'Restore?',
          'options', jsonb_build_array(
            jsonb_build_object('id', 'a', 'label', 'Yes'),
            jsonb_build_object('id', 'b', 'label', 'No')
          ),
          'correctOptionId', 'a'
        )
      )
    )
  ))),
  repeat('f', 64),
  'S1S3 restore',
  '20000000-0000-4000-8000-000000000003',
  'TEST'
);

select set_config('learning.published_fingerprint_calls', '0', true);

insert into learning.question_marking (question_id, spec)
values (
  'c3000000-0000-4000-8000-000000000020',
  jsonb_build_object('mode', 'single-choice', 'correctOptionId', 'a')
);

select is(
  current_setting('learning.published_fingerprint_calls', true),
  '0',
  'unpublished restore insert does not walk published packages'
);

select ok(
  (
    select structure_fingerprint is null
    from learning.question_marking
    where question_id = 'c3000000-0000-4000-8000-000000000020'
  ),
  'unpublished first insert leaves fingerprint null until restore fills it'
);

update learning.question_marking
set structure_fingerprint = learning.published_question_fingerprint(
  's1s3-restore-act', '1.0.0', 'S1S3-R1'
)
where question_id = 'c3000000-0000-4000-8000-000000000020';

select ok(
  (
    select structure_fingerprint is not null
    from learning.question_marking
    where question_id = 'c3000000-0000-4000-8000-000000000020'
  ),
  'restore jobs that assign published_question_fingerprint still fill unpublished rows'
);

-- Published restore UPDATE: walk is allowed when fingerprint is still null.
insert into learning.questions (
  id, activity_version_id, stable_key, section_key, section_title,
  question_type, analytics_title, ordinal, max_score
) values (
  'c3000000-0000-4000-8000-000000000022',
  'c3000000-0000-4000-8000-000000000010',
  'S1S3-R2',
  'test',
  'Test',
  'single',
  'S1S3-R2',
  2,
  1
);

insert into learning.question_marking (question_id, spec)
values (
  'c3000000-0000-4000-8000-000000000022',
  jsonb_build_object('mode', 'single-choice', 'correctOptionId', 'b')
);

update learning.activity_versions
set published_at = clock_timestamp()
where id = 'c3000000-0000-4000-8000-000000000010';

select set_config('learning.published_fingerprint_calls', '0', true);

update learning.question_marking
set spec = spec
where question_id = 'c3000000-0000-4000-8000-000000000022';

select ok(
  current_setting('learning.published_fingerprint_calls', true)::int >= 1,
  'published restore UPDATE with a null fingerprint still walks published packages'
);

select throws_ok(
  $$update learning.question_marking
    set spec = jsonb_build_object('mode', 'single-choice', 'correctOptionId', 'z')
    where question_id = 'c3000000-0000-4000-8000-000000000020'$$,
  '55000',
  'PUBLISHED_QUESTION_MARKING_IMMUTABLE',
  'published marking spec remains immutable'
);

-- Trigger no-op when fingerprint is already supplied (unpublished version).
insert into learning.activity_versions (
  id, activity_id, version, content_hash, max_score, question_count
) values (
  'c3000000-0000-4000-8000-000000000012',
  'c3000000-0000-4000-8000-000000000001',
  '1.2.0',
  repeat('12', 32),
  1,
  1
);

insert into learning.questions (
  id, activity_version_id, stable_key, section_key, section_title,
  question_type, analytics_title, ordinal, max_score
) values (
  'c3000000-0000-4000-8000-000000000024',
  'c3000000-0000-4000-8000-000000000012',
  'S1S3-PRESET',
  'test',
  'Test',
  'single',
  'S1S3-PRESET',
  1,
  1
);

select set_config('learning.published_fingerprint_calls', '0', true);

insert into learning.question_marking (question_id, spec, structure_fingerprint)
values (
  'c3000000-0000-4000-8000-000000000024',
  jsonb_build_object('mode', 'single-choice', 'correctOptionId', 'a'),
  learning.question_structure_fingerprint(
    's1s3-restore-act',
    'S1S3-PRESET',
    'single-choice',
    'Preset',
    '[{"id":"a","label":"Yes"}]'::jsonb
  )
);

select is(
  current_setting('learning.published_fingerprint_calls', true),
  '0',
  'bind trigger is a no-op walk when structure_fingerprint is already set'
);

-- Regression: large published package is not walked on unpublished inserts.
insert into platform.curriculum_publications (
  hub_code, course_key, package_version, schema_version, source_package_version,
  status, package, content_hash, author, published_by_auth_user_id, published_by_staff_reference
)
select
  's1s3-large-hub',
  'ocr-level-3-it',
  '9.9.9',
  '0.1.0',
  '0.1.0',
  'published',
  jsonb_build_object(
    'activities',
    (
      select jsonb_agg(
        jsonb_build_object(
          'id', 's1s3-pad-' || gs::text,
          'version', '1.0.0',
          'blocks', (
            select jsonb_agg(
              jsonb_build_object(
                'type', 'single-choice',
                'id', 'pad-q-' || b::text,
                'content', jsonb_build_object(
                  'questionId', 'PAD-Q-' || b::text,
                  'prompt', 'Pad ' || b::text,
                  'options', jsonb_build_array(
                    jsonb_build_object('id', 'a', 'label', 'A'),
                    jsonb_build_object('id', 'b', 'label', 'B')
                  ),
                  'correctOptionId', 'a'
                )
              )
            )
            from generate_series(1, 40) as b
          )
        )
      )
      from generate_series(1, 80) as gs
    )
  ),
  repeat('a', 64),
  'S1S3 large',
  '20000000-0000-4000-8000-000000000003',
  'TEST';

select set_config('learning.published_fingerprint_calls', '0', true);

insert into learning.questions (
  id, activity_version_id, stable_key, section_key, section_title,
  question_type, analytics_title, ordinal, max_score
) values (
  'c3000000-0000-4000-8000-000000000025',
  'c3000000-0000-4000-8000-000000000012',
  'S1S3-LARGE',
  'test',
  'Test',
  'single',
  'S1S3-LARGE',
  2,
  1
);

insert into learning.question_marking (question_id, spec)
values (
  'c3000000-0000-4000-8000-000000000025',
  jsonb_build_object('mode', 'single-choice', 'correctOptionId', 'a')
);

select is(
  current_setting('learning.published_fingerprint_calls', true),
  '0',
  'unpublished insert does not walk a large published package'
);

select set_config('learning.published_fingerprint_calls', '0', true);

select ok(
  learning.published_question_fingerprint('s1s3-pad-1', '1.0.0', 'PAD-Q-1') is not null,
  'explicit fingerprint lookup against the large published package still works'
);

select is(
  current_setting('learning.published_fingerprint_calls', true),
  '1',
  'explicit published_question_fingerprint increments the call counter'
);

select * from finish();
rollback;
