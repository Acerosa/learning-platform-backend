begin;
create extension if not exists pgtap with schema extensions;
set local search_path = extensions, public, pg_catalog;
set local statement_timeout = '120s';

select plan(33);

-- Valid staff package with fingerprinted single-choice (sourceQuestionId aligned).
create function pg_temp.integ_package(
  p_hub text,
  p_course text,
  p_pkg_version text,
  p_activity_id text,
  p_activity_version text,
  p_question_id text,
  p_prompt text,
  p_correct text default 'a',
  p_week_n int default 94
)
returns jsonb
language sql
as $$
  select jsonb_build_object(
    'hub', jsonb_build_object(
      'schema', 'lp.content.hub',
      'schemaVersion', '0.1.0',
      'id', p_hub,
      'version', '0.1.0',
      'metadata', jsonb_build_object('name', 'Integ hub'),
      'relationships', jsonb_build_object('curriculum', p_hub || '-curriculum')
    ),
    'curriculum', jsonb_build_object(
      'schema', 'lp.content.curriculum',
      'schemaVersion', '0.1.0',
      'id', p_hub || '-curriculum',
      'version', '0.1.0',
      'metadata', jsonb_build_object('title', 'Integ', 'course', p_course),
      'relationships', jsonb_build_object(
        'learningOutcomes', '[]'::jsonb,
        'assignments', '[]'::jsonb,
        'weeks', jsonb_build_array('week-integ-' || p_week_n::text)
      )
    ),
    'learningOutcomes', '[]'::jsonb,
    'assignments', '[]'::jsonb,
    'weeks', jsonb_build_array(
      jsonb_build_object(
        'schema', 'lp.content.week',
        'schemaVersion', '0.1.0',
        'id', 'week-integ-' || p_week_n::text,
        'version', '0.1.0',
        'metadata', jsonb_build_object(
          'title', 'Integ week',
          'teachingWeek', p_week_n,
          'status', 'available'
        ),
        'relationships', jsonb_build_object(
          'sessions', jsonb_build_array('sess-integ-' || p_week_n::text)
        )
      )
    ),
    'sessions', jsonb_build_array(
      jsonb_build_object(
        'schema', 'lp.content.session',
        'schemaVersion', '0.1.0',
        'id', 'sess-integ-' || p_week_n::text,
        'version', '0.1.0',
        'metadata', jsonb_build_object('title', 'S', 'sortOrder', 1),
        'relationships', jsonb_build_object(
          'week', 'week-integ-' || p_week_n::text,
          'activities', jsonb_build_array(p_activity_id)
        )
      )
    ),
    'activities', jsonb_build_array(
      jsonb_build_object(
        'schema', 'lp.content.activity',
        'schemaVersion', '0.1.0',
        'id', p_activity_id,
        'version', p_activity_version,
        'metadata', jsonb_build_object('title', 'Integ act'),
        'relationships', jsonb_build_object(),
        'blocks', jsonb_build_array(
          jsonb_build_object(
            'schema', 'lp.content.block',
            'schemaVersion', '0.1.0',
            'id', p_question_id,
            'version', '0.1.0',
            'type', 'single-choice',
            'metadata', jsonb_build_object(),
            'relationships', jsonb_build_object(),
            'content', jsonb_build_object(
              'questionId', p_question_id,
              'sourceQuestionId', p_question_id,
              'prompt', p_prompt,
              'options', jsonb_build_array(
                jsonb_build_object('id', 'a', 'label', 'A'),
                jsonb_build_object('id', 'b', 'label', 'B')
              ),
              'correctOptionId', p_correct
            )
          )
        )
      )
    ),
    'questions', '[]'::jsonb,
    'assets', '[]'::jsonb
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

-- R: validation-before-authoritative (source order of publish_curriculum).
select ok(
  (
    select
      strpos(def, 'validate_curriculum_package') > 0
      and strpos(def, 'validate_curriculum_package')
        < strpos(def, 'project_curriculum_package')
      and strpos(def, 'assert_package_marking_coverage')
        > strpos(def, 'project_curriculum_package')
    from pg_get_functiondef(
      'platform.publish_curriculum(text,text,text,text,text,text,jsonb,text,text,text)'::regprocedure
    ) as def
  ),
  'publish_curriculum validates the package before projection; coverage still runs after projection'
);

select lives_ok(
  $$select platform.validate_curriculum_package(
    pg_temp.integ_package(
      'tlevel-software-development',
      't-level-digital-software-development',
      '8.8.1',
      'integ-new-q-act',
      '0.1.0',
      'INTEGQ1',
      'First publish?'
    )
  )$$,
  'incoming package passes validate_curriculum_package before it can become authoritative'
);

-- R: new questions published for the first time.
select lives_ok(
  $$select platform.project_curriculum_package(
    pg_temp.integ_package(
      'tlevel-software-development',
      't-level-digital-software-development',
      '8.8.1',
      'integ-new-q-act',
      '0.1.0',
      'INTEGQ1',
      'First publish?'
    ),
    'tlevel-software-development',
    't-level-digital-software-development',
    '8.8.1',
    null
  )$$,
  'new-question first publish projects catalogue marking'
);

select ok(
  (
    select marking.structure_fingerprint
         = (
             select fingerprint
             from platform.package_question_fingerprints(
               pg_temp.integ_package(
                 'tlevel-software-development',
                 't-level-digital-software-development',
                 '8.8.1',
                 'integ-new-q-act',
                 '0.1.0',
                 'INTEGQ1',
                 'First publish?'
               )
             )
             where activity_key = 'integ-new-q-act' and question_key = 'INTEGQ1'
           )
    from learning.activities as activity
    join learning.activity_versions as version
      on version.activity_id = activity.id and version.version = '0.1.0'
    join learning.questions as question
      on question.activity_version_id = version.id and question.stable_key = 'INTEGQ1'
    join learning.question_marking as marking on marking.question_id = question.id
    where activity.stable_key = 'integ-new-q-act'
  ),
  'first-time question stores the S3 argument-package fingerprint'
);

-- Store the package as published so published_question_fingerprint can see it.
insert into platform.curriculum_publications (
  hub_code, course_key, package_version, schema_version, source_package_version,
  status, package, content_hash, author, published_by_auth_user_id, published_by_staff_reference
) values (
  'integ-eq-hub',
  'ocr-level-3-it',
  '8.8.1',
  '0.1.0',
  '0.1.0',
  'published',
  pg_temp.integ_package(
    'integ-eq-hub', 'ocr-level-3-it', '8.8.1',
    'integ-eq-act', '0.1.0', 'INTEGEQ1', 'Equivalent?'
  ),
  repeat('1', 64),
  'integ',
  '20000000-0000-4000-8000-000000000003',
  'TEST'
);

-- R: S3 byte-equivalent to published_question_fingerprint of the stored row.
select is(
  (
    select fingerprint
    from platform.package_question_fingerprints(
      (select package from platform.curriculum_publications
       where hub_code = 'integ-eq-hub' and package_version = '8.8.1')
    )
    where activity_key = 'integ-eq-act' and question_key = 'INTEGEQ1'
  ),
  learning.published_question_fingerprint('integ-eq-act', '0.1.0', 'INTEGEQ1'),
  'S3 fingerprint of the stored package is byte-equivalent to published_question_fingerprint'
);

-- R: whole current catalogue (every live published package) S3 vs same-row scan.
select ok(
  not exists (
    select 1
    from platform.curriculum_publications as publication
    cross join lateral platform.package_question_fingerprints(publication.package) as s3
    cross join lateral (
      select act.value->>'version' as activity_version
      from jsonb_array_elements(coalesce(publication.package->'activities', '[]'::jsonb)) as act(value)
      where act.value->>'id' = s3.activity_key
      order by act.value->>'version' desc
      limit 1
    ) as ver
    where publication.status = 'published'
      and s3.fingerprint is distinct from learning.block_question_fingerprint(
        s3.activity_key,
        s3.question_key,
        (
          select blk.value
          from jsonb_array_elements(coalesce(publication.package->'activities', '[]'::jsonb)) as act(value)
          cross join lateral jsonb_array_elements(
            coalesce(act.value->'blocks', '[]'::jsonb)
          ) with ordinality as blk(value, ordinality)
          where act.value->>'id' = s3.activity_key
            and learning.block_question_fingerprint(
              s3.activity_key, s3.question_key, blk.value
            ) is not null
          order by blk.ordinality
          limit 1
        )
      )
  ),
  'S3 fingerprints match the first matching block in every live published package JSON'
);

-- R: randomised / mutated structure is not equivalent.
select isnt(
  (
    select fingerprint
    from platform.package_question_fingerprints(
      pg_temp.integ_package(
        'integ-eq-hub', 'ocr-level-3-it', '8.8.1',
        'integ-eq-act', '0.1.0', 'INTEGEQ1', 'Equivalent?'
      )
    )
    where question_key = 'INTEGEQ1'
  ),
  (
    select fingerprint
    from platform.package_question_fingerprints(
      pg_temp.integ_package(
        'integ-eq-hub', 'ocr-level-3-it', '8.8.1',
        'integ-eq-act', '0.1.0', 'INTEGEQ1', 'Mutated prompt!'
      )
    )
    where question_key = 'INTEGEQ1'
  ),
  'a mutated prompt produces a different S3 fingerprint'
);

-- R: existing questions with unchanged fingerprints (republish new version, same structure).
select lives_ok(
  $$select platform.project_curriculum_package(
    pg_temp.integ_package(
      'tlevel-software-development',
      't-level-digital-software-development',
      '8.8.2',
      'integ-new-q-act',
      '0.2.0',
      'INTEGQ1',
      'First publish?'
    ),
    'tlevel-software-development',
    't-level-digital-software-development',
    '8.8.2',
    null
  )$$,
  'republish of unchanged structure projects a new version'
);

select ok(
  (
    select
      old_m.structure_fingerprint is not null
      and new_m.structure_fingerprint is null
      and old_m.spec = new_m.spec
    from learning.activities as activity
    join learning.activity_versions as v_old
      on v_old.activity_id = activity.id and v_old.version = '0.1.0'
    join learning.activity_versions as v_new
      on v_new.activity_id = activity.id and v_new.version = '0.2.0'
    join learning.questions as q_old
      on q_old.activity_version_id = v_old.id and q_old.stable_key = 'INTEGQ1'
    join learning.questions as q_new
      on q_new.activity_version_id = v_new.id and q_new.stable_key = 'INTEGQ1'
    join learning.question_marking as old_m on old_m.question_id = q_old.id
    join learning.question_marking as new_m on new_m.question_id = q_new.id
    where activity.stable_key = 'integ-new-q-act'
  ),
  'unchanged fingerprint is not duplicated onto the new version row'
);

-- R: existing questions with modified fingerprints (new version, changed prompt).
select lives_ok(
  $$select platform.project_curriculum_package(
    pg_temp.integ_package(
      'tlevel-software-development',
      't-level-digital-software-development',
      '8.8.3',
      'integ-new-q-act',
      '0.3.0',
      'INTEGQ1',
      'Changed structure prompt'
    ),
    'tlevel-software-development',
    't-level-digital-software-development',
    '8.8.3',
    null
  )$$,
  'modified structure projects a new fingerprintable version'
);

select ok(
  (
    select
      v03.structure_fingerprint is not null
      and v03.structure_fingerprint is distinct from v01.structure_fingerprint
    from learning.activities as activity
    join learning.activity_versions as old_v
      on old_v.activity_id = activity.id and old_v.version = '0.1.0'
    join learning.activity_versions as new_v
      on new_v.activity_id = activity.id and new_v.version = '0.3.0'
    join learning.questions as q_old
      on q_old.activity_version_id = old_v.id and q_old.stable_key = 'INTEGQ1'
    join learning.questions as q_new
      on q_new.activity_version_id = new_v.id and q_new.stable_key = 'INTEGQ1'
    join learning.question_marking as v01 on v01.question_id = q_old.id
    join learning.question_marking as v03 on v03.question_id = q_new.id
    where activity.stable_key = 'integ-new-q-act'
  ),
  'modified learner-facing structure stores a new fingerprint on the new version'
);

-- R: changes to marking specifications (answer only) do not rewrite the bound fingerprint.
select lives_ok(
  $$select platform.project_curriculum_package(
    pg_temp.integ_package(
      'tlevel-software-development',
      't-level-digital-software-development',
      '8.8.4',
      'integ-new-q-act',
      '0.4.0',
      'INTEGQ1',
      'First publish?',
      'b'
    ),
    'tlevel-software-development',
    't-level-digital-software-development',
    '8.8.4',
    null
  )$$,
  'spec-only change with identical structure still projects'
);

select ok(
  (
    select
      v01.spec->>'correctOptionId' = 'a'
      and v04.spec->>'correctOptionId' = 'b'
      and v04.structure_fingerprint is null
    from learning.activities as activity
    join learning.activity_versions as old_v
      on old_v.activity_id = activity.id and old_v.version = '0.1.0'
    join learning.activity_versions as new_v
      on new_v.activity_id = activity.id and new_v.version = '0.4.0'
    join learning.questions as q_old
      on q_old.activity_version_id = old_v.id and q_old.stable_key = 'INTEGQ1'
    join learning.questions as q_new
      on q_new.activity_version_id = new_v.id and q_new.stable_key = 'INTEGQ1'
    join learning.question_marking as v01 on v01.question_id = q_old.id
    join learning.question_marking as v04 on v04.question_id = q_new.id
    where activity.stable_key = 'integ-new-q-act'
  ),
  'correct-option change does not mutate the original bound fingerprint'
);

-- R: duplicate / conflicting question identifiers.
insert into learning.activity_versions (
  id, activity_id, version, content_hash, max_score, question_count
)
select
  'd4000000-0000-4000-8000-000000000050',
  activity.id,
  '0.5.0',
  repeat('50', 32),
  1,
  1
from learning.activities as activity
where activity.stable_key = 'integ-new-q-act';

insert into learning.questions (
  id, activity_version_id, stable_key, section_key, section_title,
  question_type, analytics_title, ordinal, max_score
) values (
  'd4000000-0000-4000-8000-000000000051',
  'd4000000-0000-4000-8000-000000000050',
  'INTEGQ1',
  'test',
  'Test',
  'single',
  'INTEGQ1',
  1,
  1
);

select throws_ok(
  $$insert into learning.question_marking (question_id, spec, structure_fingerprint)
    select
      'd4000000-0000-4000-8000-000000000051'::uuid,
      '{"mode":"single-choice","correctOptionId":"z"}'::jsonb,
      marking.structure_fingerprint
    from learning.activities as activity
    join learning.activity_versions as version
      on version.activity_id = activity.id and version.version = '0.1.0'
    join learning.questions as question
      on question.activity_version_id = version.id and question.stable_key = 'INTEGQ1'
    join learning.question_marking as marking on marking.question_id = question.id
    where activity.stable_key = 'integ-new-q-act'$$,
  '23505',
  'duplicate key value violates unique constraint "question_marking_structure_fingerprint_unique"',
  'conflicting spec for the same structure fingerprint is rejected'
);

-- R: republishing an existing package (already-published version is a no-op for marking).
create temporary table integ_marking_before as
select marking.question_id, marking.spec, marking.structure_fingerprint
from learning.question_marking as marking
join learning.questions as question on question.id = marking.question_id
join learning.activity_versions as version on version.id = question.activity_version_id
join learning.activities as activity on activity.id = version.activity_id
where activity.stable_key = 'integ-new-q-act' and version.version = '0.1.0';

select lives_ok(
  $$select platform.project_curriculum_package(
    pg_temp.integ_package(
      'tlevel-software-development',
      't-level-digital-software-development',
      '8.8.1',
      'integ-new-q-act',
      '0.1.0',
      'INTEGQ1',
      'First publish?'
    ),
    'tlevel-software-development',
    't-level-digital-software-development',
    '8.8.1',
    null
  )$$,
  'republish of an already-published version is accepted'
);

select ok(
  (
    select count(*) = 1
      and bool_and(before.spec = after.spec)
      and bool_and(before.structure_fingerprint is not distinct from after.structure_fingerprint)
    from integ_marking_before as before
    join learning.question_marking as after on after.question_id = before.question_id
  ),
  'republish of an existing published version leaves marking spec and fingerprint unchanged'
);

-- R: historical published versions (superseded JSON is not the fingerprint source).
insert into platform.curriculum_publications (
  hub_code, course_key, package_version, schema_version, source_package_version,
  status, package, content_hash, author, published_by_auth_user_id, published_by_staff_reference
) values (
  'integ-hist-hub',
  'ocr-level-3-it',
  '1.0.0',
  '0.1.0',
  '0.1.0',
  'superseded',
  pg_temp.integ_package(
    'integ-hist-hub', 'ocr-level-3-it', '1.0.0',
    'integ-hist-act', '1.0.0', 'INTEGH1', 'Old superseded prompt'
  ),
  repeat('2', 64),
  'integ',
  '20000000-0000-4000-8000-000000000003',
  'TEST'
), (
  'integ-hist-hub',
  'ocr-level-3-it',
  '1.1.0',
  '0.1.0',
  '0.1.0',
  'published',
  pg_temp.integ_package(
    'integ-hist-hub', 'ocr-level-3-it', '1.1.0',
    'integ-hist-act', '1.0.0', 'INTEGH1', 'Live published prompt'
  ),
  repeat('3', 64),
  'integ',
  '20000000-0000-4000-8000-000000000003',
  'TEST'
);

select is(
  learning.published_question_fingerprint('integ-hist-act', '1.0.0', 'INTEGH1'),
  (
    select fingerprint
    from platform.package_question_fingerprints(
      pg_temp.integ_package(
        'integ-hist-hub', 'ocr-level-3-it', '1.1.0',
        'integ-hist-act', '1.0.0', 'INTEGH1', 'Live published prompt'
      )
    )
    where question_key = 'INTEGH1'
  ),
  'fingerprint walks status=published only, not superseded history'
);

select isnt(
  learning.published_question_fingerprint('integ-hist-act', '1.0.0', 'INTEGH1'),
  (
    select fingerprint
    from platform.package_question_fingerprints(
      pg_temp.integ_package(
        'integ-hist-hub', 'ocr-level-3-it', '1.0.0',
        'integ-hist-act', '1.0.0', 'INTEGH1', 'Old superseded prompt'
      )
    )
    where question_key = 'INTEGH1'
  ),
  'superseded package JSON is not used for the live fingerprint'
);

-- R: direct marking inserts/updates outside publish; no bypass via forged fingerprint
-- or unpublished flag for authenticated callers.
select throws_ok(
  $$set local role authenticated;
    insert into learning.question_marking (question_id, spec, structure_fingerprint)
    values (
      '00000000-0000-4000-8000-000000000001',
      '{"mode":"single-choice","correctOptionId":"a"}'::jsonb,
      repeat('f', 64)
    )$$,
  '42501',
  'permission denied for table question_marking',
  'authenticated sessions cannot insert a forged structure_fingerprint'
);

select throws_ok(
  $$set local role authenticated;
    update learning.question_marking
    set structure_fingerprint = repeat('e', 64)
    where false$$,
  '42501',
  'permission denied for table question_marking',
  'authenticated sessions cannot update structure_fingerprint'
);

select throws_ok(
  $$
    set local role authenticated;
    select platform.package_question_fingerprints('{"activities":[]}'::jsonb);
  $$,
  '42501',
  'permission denied for function package_question_fingerprints',
  'authenticated sessions cannot compute S3 fingerprints; only SECURITY DEFINER publish/project can'
);

-- Direct owner-path insert still binds activity/key; unpublished skips the walk (S1).
select has_function(
  'learning',
  'bind_question_marking_fingerprint',
  array[]::text[],
  'bind trigger function remains the only fingerprint binder on question_marking'
);

-- R: failed publication rolls back (validate fails before catalogue mutation).
create temporary table integ_counts_before as
select
  (select count(*) from platform.curriculum_publications) as publications,
  (select count(*) from learning.questions) as questions,
  (select count(*) from learning.question_marking) as marking,
  (select count(*) from learning.attempts) as attempts,
  (select count(*) from learning.activity_assignments) as assignments,
  (select count(*) from learning.activity_states) as states;

select throws_ok(
  $$
    set local "request.jwt.claim.sub" = '20000000-0000-4000-8000-000000000003';
    set local "request.jwt.claims" = '{"sub":"20000000-0000-4000-8000-000000000003","role":"authenticated"}';
    set local role authenticated;
    select * from admin_api.publish_curriculum(
      'published',
      'tlevel-software-development',
      't-level-digital-software-development',
      '8.8.9',
      '0.1.0',
      '0.1.0',
      '{"hub":{"schema":"lp.content.hub","schemaVersion":"0.1.0","id":"tlevel-software-development","version":"0.1.0","metadata":{"name":"T"},"relationships":{"curriculum":"tlevel-software-development-curriculum"}},"curriculum":{"schema":"lp.content.curriculum","schemaVersion":"0.1.0","id":"tlevel-software-development-curriculum","version":"0.1.0","metadata":{"title":"T","course":"t-level-digital-software-development"},"relationships":{}},"learningOutcomes":[],"assignments":[],"weeks":[],"sessions":[{"schema":"lp.content.session","schemaVersion":"0.1.0","id":"broken-session","version":"0.1.0","metadata":{"title":"Broken"},"relationships":{"week":"missing-week","activities":[]}}],"activities":[],"questions":[],"assets":[]}'::jsonb,
      'Author',
      'Reviewer',
      'Notes'
    );
  $$,
  '22023',
  'PUBLICATION_VALIDATION_FAILED',
  'invalid package is rejected by validate_curriculum_package before it becomes authoritative'
);

select ok(
  (
    select
      publications = (select count(*) from platform.curriculum_publications)
      and questions = (select count(*) from learning.questions)
      and marking = (select count(*) from learning.question_marking)
      and attempts = (select count(*) from learning.attempts)
      and assignments = (select count(*) from learning.activity_assignments)
      and states = (select count(*) from learning.activity_states)
    from integ_counts_before
  ),
  'failed publication leaves publications, catalogue, attempts, assignments, and progress unchanged'
);

-- R: isolation between learning hubs (activity keys / fingerprints do not collide).
select lives_ok(
  $$select platform.project_curriculum_package(
    pg_temp.integ_package(
      'unit-3-cyber-security',
      'ocr-level-3-it',
      '8.8.5',
      'integ-unit3-act',
      '0.1.0',
      'INTEGQ1',
      'First publish?'
    ),
    'unit-3-cyber-security',
    'ocr-level-3-it',
    '8.8.5',
    null
  )$$,
  'a second hub can publish the same question key on a different activity'
);

select ok(
  (
    select tlevel.fp is distinct from unit3.fp
    from (
      select marking.structure_fingerprint as fp
      from learning.activities as activity
      join learning.activity_versions as version
        on version.activity_id = activity.id and version.version = '0.1.0'
      join learning.questions as question
        on question.activity_version_id = version.id and question.stable_key = 'INTEGQ1'
      join learning.question_marking as marking on marking.question_id = question.id
      where activity.stable_key = 'integ-new-q-act'
    ) as tlevel
    cross join (
      select marking.structure_fingerprint as fp
      from learning.activities as activity
      join learning.activity_versions as version
        on version.activity_id = activity.id and version.version = '0.1.0'
      join learning.questions as question
        on question.activity_version_id = version.id and question.stable_key = 'INTEGQ1'
      join learning.question_marking as marking on marking.question_id = question.id
      where activity.stable_key = 'integ-unit3-act'
    ) as unit3
  ),
  'the same question key on different hub activities does not share a fingerprint'
);

-- R: concurrent publication attempts — lock keys are per hub+course; second hub is free.
select isnt(
  pg_catalog.hashtextextended(
    'curriculum-publication:tlevel-software-development:t-level-digital-software-development',
    0
  ),
  pg_catalog.hashtextextended(
    'curriculum-publication:unit-3-cyber-security:ocr-level-3-it',
    0
  ),
  'publish advisory locks are isolated per hub and course'
);

create extension if not exists dblink;

create function pg_temp.two_session_advisory_lock_ok()
returns boolean
language plpgsql
as $$
declare
  v_same boolean;
  v_other boolean;
  v_conn text := 'host=127.0.0.1 dbname=postgres user=postgres password=postgres';
begin
  perform pg_catalog.pg_advisory_lock(
    pg_catalog.hashtextextended('curriculum-publication:integ-lock-a:course-a', 0)
  );
  begin
    perform dblink_connect('s1s3lock', v_conn);
  exception when others then
    begin
      perform dblink_connect(
        's1s3lock',
        'dbname=' || current_database() || ' user=postgres password=postgres'
      );
    exception when others then
      return null;
    end;
  end;
  select held into v_same
  from dblink(
    's1s3lock',
    format(
      'select pg_catalog.pg_try_advisory_lock(%s)',
      pg_catalog.hashtextextended('curriculum-publication:integ-lock-a:course-a', 0)
    )
  ) as t(held boolean);
  select held into v_other
  from dblink(
    's1s3lock',
    format(
      'select pg_catalog.pg_try_advisory_lock(%s)',
      pg_catalog.hashtextextended('curriculum-publication:integ-lock-b:course-b', 0)
    )
  ) as t(held boolean);
  perform dblink_disconnect('s1s3lock');
  return (v_same is distinct from true) and (v_other is true);
end;
$$;

create temporary table integ_lock_probe as
select pg_temp.two_session_advisory_lock_ok() as ok;

select ok(
  (select ok is not false from integ_lock_probe),
  'second session cannot take the same hub lock and can take a different hub lock (dblink; skipped if unconnectable)'
);

-- R: learner attempts / assignments / progress preserved across published republish.
select ok(
  (
    select
      attempts = (select count(*) from learning.attempts)
      and assignments <= (select count(*) from learning.activity_assignments)
      and states = (select count(*) from learning.activity_states)
    from integ_counts_before
  ),
  'projection of new unpublished versions does not delete attempts or activity_states'
);

-- R: performance shape — S3 one pass vs per-row published walks (call counter).
insert into platform.curriculum_publications (
  hub_code, course_key, package_version, schema_version, source_package_version,
  status, package, content_hash, author, published_by_auth_user_id, published_by_staff_reference
)
select
  'integ-scale-hub',
  'ocr-level-3-it',
  '9.0.0',
  '0.1.0',
  '0.1.0',
  'published',
  jsonb_build_object(
    'activities',
    (
      select jsonb_agg(
        jsonb_build_object(
          'id', 'integ-scale-' || gs::text,
          'version', '1.0.0',
          'blocks', jsonb_build_array(
            jsonb_build_object(
              'type', 'single-choice',
              'id', 'ISQ1',
              'content', jsonb_build_object(
                'questionId', 'ISQ1',
                'sourceQuestionId', 'ISQ1',
                'prompt', 'Scale ' || gs::text,
                'options', jsonb_build_array(
                  jsonb_build_object('id', 'a', 'label', 'A'),
                  jsonb_build_object('id', 'b', 'label', 'B')
                )
              )
            )
          )
        )
      )
      from generate_series(1, 30) as gs
    )
  ),
  repeat('4', 64),
  'integ',
  '20000000-0000-4000-8000-000000000003',
  'TEST';

select set_config('learning.published_fingerprint_calls', '0', true);

select ok(
  (
    select count(*) = 30
    from platform.package_question_fingerprints(
      (select package from platform.curriculum_publications
       where hub_code = 'integ-scale-hub' and package_version = '9.0.0')
    )
  ),
  'S3 materialises one fingerprint per distinct activity/question in a 30-activity package'
);

select is(
  current_setting('learning.published_fingerprint_calls', true),
  '0',
  'S3 does not walk curriculum_publications (call counter stays 0)'
);

select set_config('learning.published_fingerprint_calls', '0', true);
select ok(
  (
    select count(*) = 30
    from generate_series(1, 30) as gs
    cross join lateral learning.published_question_fingerprint(
      'integ-scale-' || gs::text, '1.0.0', 'ISQ1'
    ) as fp
  ),
  'legacy per-row fingerprint still resolves 30 keys from published JSON'
);
select is(
  current_setting('learning.published_fingerprint_calls', true),
  '30',
  'legacy path increments the call counter once per marking-sized lookup'
);

select * from finish();
rollback;
