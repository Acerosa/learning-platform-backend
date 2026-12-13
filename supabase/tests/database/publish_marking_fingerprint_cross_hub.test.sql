begin;
create extension if not exists pgtap with schema extensions;
set local search_path = extensions, public, pg_catalog;
set local statement_timeout = '120s';

-- CI seed does not publish Gateway L2E (migrations skip when the course is
-- absent). Load the real generated package from this repo and insert it in
-- this rolled-back transaction so L2E uses the same validate/preflight/S3
-- path as every other hub — no allowlist.
create temp table l2e_pkg_raw (body text);
\copy l2e_pkg_raw from program 'python3 scripts/validation/print_generated_package_json.py l2e-week-12-0.3.42.package.json || python3 ../../scripts/validation/print_generated_package_json.py l2e-week-12-0.3.42.package.json'

insert into platform.curriculum_publications (
  hub_code, course_key, package_version, schema_version, source_package_version,
  status, package, content_hash, author, reviewer, publication_notes,
  published_by_auth_user_id, published_by_staff_reference
)
select
  'l2e-exploring-emerging-digital-technologies',
  'gateway-level-2-digital-it-skills',
  '0.3.42',
  '0.1.0',
  '0.1.0',
  'published',
  convert_from(decode(btrim(raw.body), 'base64'), 'utf8')::jsonb,
  encode(
    extensions.digest(
      convert_from(decode(btrim(raw.body), 'base64'), 'utf8')::jsonb::text,
      'sha256'
    ),
    'hex'
  ),
  'L2E generated package (test load)',
  'cross-hub fingerprint test',
  'Rolled-back load of supabase/data/generated/l2e-week-12-0.3.42.package.json',
  (select id from auth.users order by created_at nulls last, id limit 1),
  'TEST-L2E-PACKAGE-LOAD'
from l2e_pkg_raw as raw
where raw.body is not null
  and btrim(raw.body) <> ''
  and jsonb_typeof(convert_from(decode(btrim(raw.body), 'base64'), 'utf8')::jsonb) = 'object'
  and not exists (
    select 1
    from platform.curriculum_publications as publication
    where publication.hub_code = 'l2e-exploring-emerging-digital-technologies'
      and publication.status = 'published'
  );

select plan(11);

-- Real seed packages in this repo (no hub-specific allowlists / exceptions).
select ok(
  exists (
    select 1 from platform.curriculum_publications
    where hub_code = 'tlevel-software-development' and status = 'published'
  ),
  'T Level Digital Software Development has a live published package'
);

select ok(
  exists (
    select 1
    from platform.curriculum_publications as publication
    cross join lateral jsonb_array_elements(publication.package->'activities') as act(value)
    where publication.hub_code = 'tlevel-software-development'
      and publication.status = 'published'
      and act.value->>'id' like 'foundations-%'
  ),
  'Software Development Foundations activities are present in the T Level published package'
);

select ok(
  exists (
    select 1 from platform.curriculum_publications
    where hub_code = 'unit-3-cyber-security' and status = 'published'
  ),
  'Unit 3 Cyber Security has a live published package'
);

select ok(
  exists (
    select 1 from platform.curriculum_publications
    where hub_code = 'l2e-exploring-emerging-digital-technologies' and status = 'published'
  ),
  'Exploring New and Emerging Digital Technologies (L2E) has a live published package'
);

-- Every live published package: validate + S3 ≡ first matching block (same JSON).
select lives_ok(
  $$
  do $body$
  declare
    rec record;
    v_gaps integer;
  begin
    for rec in
      select hub_code, course_key, package_version, package
      from platform.curriculum_publications
      where status = 'published'
    loop
      perform platform.validate_curriculum_package(rec.package);

      if rec.package->'hub'->>'id' is not null then
        if (platform.validate_curriculum_publication_preflight(
          rec.hub_code,
          rec.course_key,
          rec.package_version,
          '0.1.0',
          rec.package->>'version',
          rec.package
        )->>'ok') is null then
          raise exception 'preflight returned null for %', rec.hub_code;
        end if;
      end if;

      select count(*)::integer
      into v_gaps
      from platform.package_question_fingerprints(rec.package) as s3
      where s3.fingerprint is distinct from learning.block_question_fingerprint(
        s3.activity_key,
        s3.question_key,
        (
          select blk.value
          from jsonb_array_elements(coalesce(rec.package->'activities', '[]'::jsonb)) as act(value)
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
      );
      if v_gaps > 0 then
        raise exception 'S3 mismatch count % on hub %', v_gaps, rec.hub_code;
      end if;
    end loop;
  end;
  $body$;
  $$,
  'every live published hub package validates and S3 matches the first matching block'
);

-- Sampled walker equivalence: S3 hash = published_question_fingerprint for keys in that package.
select ok(
  not exists (
    select 1
    from platform.curriculum_publications as publication
    cross join lateral (
      select s3.activity_key, s3.question_key, s3.fingerprint,
        (
          select act.value->>'version'
          from jsonb_array_elements(publication.package->'activities') as act(value)
          where act.value->>'id' = s3.activity_key
          limit 1
        ) as activity_version
      from platform.package_question_fingerprints(publication.package) as s3
      limit 8
    ) as sample
    where publication.status = 'published'
      and sample.fingerprint is distinct from learning.published_question_fingerprint(
        sample.activity_key, sample.activity_version, sample.question_key
      )
  ),
  'sampled S3 fingerprints equal published_question_fingerprint on stored live packages'
);

-- Foundations subset of the T Level package uses the same helpers (no exception path).
select ok(
  not exists (
    select 1
    from platform.curriculum_publications as publication
    cross join lateral platform.package_question_fingerprints(publication.package) as s3
    where publication.hub_code = 'tlevel-software-development'
      and publication.status = 'published'
      and s3.activity_key like 'foundations-%'
      and s3.fingerprint is distinct from learning.block_question_fingerprint(
        s3.activity_key,
        s3.question_key,
        (
          select blk.value
          from jsonb_array_elements(publication.package->'activities') as act(value)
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
  'Foundations activities in the T Level package use the same S3 fingerprint path'
);

-- Synthetic future hub: same functions, unique hub_code, no allowlist.
insert into platform.curriculum_publications (
  hub_code, course_key, package_version, schema_version, source_package_version,
  status, package, content_hash, author, published_by_auth_user_id, published_by_staff_reference
) values (
  'future-digital-practice-hub',
  'ocr-level-3-it',
  '0.1.0',
  '0.1.0',
  '0.1.0',
  'published',
  jsonb_build_object(
    'hub', jsonb_build_object(
      'schema', 'lp.content.hub',
      'schemaVersion', '0.1.0',
      'id', 'future-digital-practice-hub',
      'version', '0.1.0',
      'metadata', jsonb_build_object('name', 'Future Digital Practice'),
      'relationships', jsonb_build_object('curriculum', 'future-digital-practice-curriculum')
    ),
    'curriculum', jsonb_build_object(
      'schema', 'lp.content.curriculum',
      'schemaVersion', '0.1.0',
      'id', 'future-digital-practice-curriculum',
      'version', '0.1.0',
      'metadata', jsonb_build_object('title', 'Future', 'course', 'ocr-level-3-it'),
      'relationships', jsonb_build_object(
        'learningOutcomes', '[]'::jsonb,
        'assignments', '[]'::jsonb,
        'weeks', jsonb_build_array('week-future-1')
      )
    ),
    'learningOutcomes', '[]'::jsonb,
    'assignments', '[]'::jsonb,
    'weeks', jsonb_build_array(
      jsonb_build_object(
        'schema', 'lp.content.week',
        'schemaVersion', '0.1.0',
        'id', 'week-future-1',
        'version', '0.1.0',
        'metadata', jsonb_build_object('title', 'W1', 'teachingWeek', 1, 'status', 'available'),
        'relationships', jsonb_build_object('sessions', jsonb_build_array('sess-future-1'))
      )
    ),
    'sessions', jsonb_build_array(
      jsonb_build_object(
        'schema', 'lp.content.session',
        'schemaVersion', '0.1.0',
        'id', 'sess-future-1',
        'version', '0.1.0',
        'metadata', jsonb_build_object('title', 'S', 'sortOrder', 1),
        'relationships', jsonb_build_object(
          'week', 'week-future-1',
          'activities', jsonb_build_array('future-practice-act')
        )
      )
    ),
    'activities', jsonb_build_array(
      jsonb_build_object(
        'schema', 'lp.content.activity',
        'schemaVersion', '0.1.0',
        'id', 'future-practice-act',
        'version', '0.1.0',
        'metadata', jsonb_build_object('title', 'Future act'),
        'relationships', jsonb_build_object(),
        'blocks', jsonb_build_array(
          jsonb_build_object(
            'schema', 'lp.content.block',
            'schemaVersion', '0.1.0',
            'id', 'FUTQ1',
            'version', '0.1.0',
            'type', 'single-choice',
            'metadata', jsonb_build_object(),
            'relationships', jsonb_build_object(),
            'content', jsonb_build_object(
              'questionId', 'FUTQ1',
              'sourceQuestionId', 'FUTQ1',
              'prompt', 'Future hub question?',
              'options', jsonb_build_array(
                jsonb_build_object('id', 'a', 'label', 'A'),
                jsonb_build_object('id', 'b', 'label', 'B')
              ),
              'correctOptionId', 'a'
            )
          )
        )
      )
    ),
    'questions', '[]'::jsonb,
    'assets', '[]'::jsonb
  ),
  repeat('a', 64),
  'synthetic',
  '20000000-0000-4000-8000-000000000003',
  'TEST'
);

select lives_ok(
  $$select platform.validate_curriculum_package(
    (select package from platform.curriculum_publications
     where hub_code = 'future-digital-practice-hub')
  )$$,
  'synthetic future hub package passes validate_curriculum_package'
);

select ok(
  (
    select (platform.validate_curriculum_publication_preflight(
      'future-digital-practice-hub',
      'ocr-level-3-it',
      '0.1.0',
      '0.1.0',
      '0.1.0',
      package
    )->>'failed_check') is distinct from 'envelope'
    from platform.curriculum_publications
    where hub_code = 'future-digital-practice-hub'
  ),
  'synthetic future hub runs the shared preflight path'
);

select is(
  (
    select fingerprint
    from platform.package_question_fingerprints(
      (select package from platform.curriculum_publications
       where hub_code = 'future-digital-practice-hub')
    )
    where activity_key = 'future-practice-act' and question_key = 'FUTQ1'
  ),
  learning.published_question_fingerprint('future-practice-act', '0.1.0', 'FUTQ1'),
  'synthetic future hub S3 fingerprint equals published_question_fingerprint'
);

select isnt(
  (
    select fingerprint
    from platform.package_question_fingerprints(
      (select package from platform.curriculum_publications
       where hub_code = 'future-digital-practice-hub')
    )
    where question_key = 'FUTQ1'
  ),
  (
    select s3.fingerprint
    from platform.curriculum_publications as publication
    cross join lateral platform.package_question_fingerprints(publication.package) as s3
    where publication.hub_code = 'unit-3-cyber-security'
      and publication.status = 'published'
    limit 1
  ),
  'synthetic future hub fingerprints do not collide with Unit 3 by construction of activity keys'
);

select * from finish();
rollback;
