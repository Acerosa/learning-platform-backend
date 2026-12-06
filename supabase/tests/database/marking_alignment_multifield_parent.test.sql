begin;

create extension if not exists pgtap with schema extensions;
set local search_path = extensions, public, pg_catalog;

-- Pre-Option-B alignment (Dec 1 mode equality) for contrast only.
create schema if not exists tests_option_b;
create or replace function tests_option_b.assert_alignment_pre_option_b(p_package jsonb)
returns void
language plpgsql
stable
set search_path = ''
as $fn$
declare
  v_gaps integer := 0;
  v_sample text;
begin
  with package_activities as (
    select act.value as activity_doc, act.value->>'id' as activity_key, act.value->>'version' as activity_version
    from jsonb_array_elements(coalesce(p_package->'activities', '[]'::jsonb)) as act(value)
    where coalesce(act.value->>'id', '') <> ''
      and coalesce(act.value->>'version', '') ~ '^[0-9]+\.[0-9]+\.[0-9]+$'
  ), package_expected as (
    select pa.activity_key, pa.activity_version, expected.question_key, expected.spec
    from package_activities as pa
    cross join lateral (
      select q.question_key, q.spec from (
        select
          case when coalesce(block.value->>'type', '') = 'classification'
            then coalesce(block.value->'content'->>'questionId', '') || ':' || coalesce(item.value->>'id', '')
            else coalesce(block.value->'content'->>'questionId', '') end as question_key,
          case
            when coalesce(block.value->>'type', '') = 'single-choice'
              and nullif(btrim(coalesce(block.value->'content'->>'correctOptionId', '')), '') is not null
              then jsonb_build_object('mode', 'single-choice', 'correctOptionId', block.value->'content'->>'correctOptionId')
            when coalesce(block.value->>'type', '') = 'classification'
              and nullif(btrim(coalesce(item.value->>'correctCategoryId', '')), '') is not null
              then jsonb_build_object('mode', 'classification', 'correctCategoryId', item.value->>'correctCategoryId')
            else null end as spec
        from jsonb_array_elements(coalesce(pa.activity_doc->'blocks', '[]'::jsonb)) as block(value)
        left join lateral jsonb_array_elements(
          case when coalesce(block.value->>'type', '') = 'classification'
            then coalesce(block.value->'content'->'items', '[]'::jsonb) else '[]'::jsonb end
        ) as item(value) on coalesce(block.value->>'type', '') = 'classification'
        where coalesce(block.value->>'type', '') in (
          'single-choice', 'classification', 'short-response', 'reflection', 'code-editor', 'python-exercise'
        )
      ) as q
      where q.question_key <> '' and q.question_key ~ '^[A-Za-z0-9._:-]+$' and q.spec is not null
    ) as expected
  ), catalogue as (
    select pe.activity_key, pe.activity_version, pe.question_key, pe.spec as package_spec,
      question.id as question_id,
      coalesce(marking.spec, covering_marking.spec) as stored_spec,
      activity_version.published_at, covering.question_id as covering_question_id
    from package_expected as pe
    join learning.activities as activity on activity.stable_key = pe.activity_key
    join learning.activity_versions as activity_version
      on activity_version.activity_id = activity.id and activity_version.version = pe.activity_version
    left join learning.questions as question
      on question.activity_version_id = activity_version.id and question.stable_key = pe.question_key
    left join learning.question_marking as marking on marking.question_id = question.id
    left join lateral (
      select legacy.id as question_id
      from learning.questions as legacy
      where legacy.activity_version_id = activity_version.id
        and platform.legacy_question_key_covers(pe.activity_key, pe.question_key, legacy.stable_key)
      order by case
        when lower(legacy.stable_key) = lower(pe.question_key) then 0
        when lower(pe.question_key) = lower(pe.activity_key || ':' || legacy.stable_key) then 1
        else 2 end, legacy.ordinal
      limit 1
    ) as covering on question.id is null
    left join learning.question_marking as covering_marking
      on covering_marking.question_id = covering.question_id
  ), mismatches as (
    select activity_key, activity_version, question_key,
      case
        when question_id is null and covering_question_id is null then 'missing_question'
        when stored_spec is null then 'missing_marking'
        when coalesce(stored_spec->>'mode', '') is distinct from coalesce(package_spec->>'mode', '')
          then 'mode_mismatch'
        when coalesce(package_spec->>'mode', '') = 'single-choice'
          and lower(coalesce(stored_spec->>'correctOptionId', ''))
            is distinct from lower(coalesce(package_spec->>'correctOptionId', ''))
          then 'correct_option_mismatch'
        when coalesce(package_spec->>'mode', '') = 'classification'
          and lower(coalesce(stored_spec->>'correctCategoryId', ''))
            is distinct from lower(coalesce(package_spec->>'correctCategoryId', ''))
          then 'correct_category_mismatch'
        else null end as reason
    from catalogue where published_at is not null
  )
  select count(*)::integer, string_agg(activity_key || '@' || activity_version || ':' || question_key || '=' || reason, ', ')
  into v_gaps, v_sample from mismatches where reason is not null;
  if coalesce(v_gaps, 0) > 0 then
    raise exception using errcode = '22023', message = 'MARKING_ALIGNMENT_INVALID',
      detail = format('stale_or_missing_published_marking=%s sample=%s', v_gaps, left(coalesce(v_sample, ''), 300));
  end if;
end;
$fn$;

alter table learning.question_marking
  disable trigger question_marking_immutable_after_publication;

insert into learning.question_marking (question_id, spec)
select question.id,
  jsonb_build_object(
    'mode', 'multi-field-exact',
    'requiredFields', jsonb_build_array('name', 'attempts', 'price', 'active'),
    'correctValues', jsonb_build_object('name', 'text', 'attempts', 'integer', 'price', 'decimal', 'active', 'boolean')
  )
from learning.questions as question
join learning.activity_versions as activity_version on activity_version.id = question.activity_version_id
join learning.activities as activity on activity.id = activity_version.activity_id
where activity.stable_key = 'foundations-programming-diagnostic'
  and activity_version.version = '2.0.0'
  and question.stable_key = 'FOUND-PROG-VAR-004'
on conflict (question_id) do update set spec = excluded.spec;

insert into learning.question_marking (question_id, spec)
select question.id,
  jsonb_build_object(
    'mode', 'multi-field-exact',
    'requiredFields', jsonb_build_array('parameter', 'argument', 'return'),
    'correctValues', jsonb_build_object('parameter', 'parameter', 'argument', 'argument', 'return', 'return')
  )
from learning.questions as question
join learning.activity_versions as activity_version on activity_version.id = question.activity_version_id
join learning.activities as activity on activity.id = activity_version.activity_id
where activity.stable_key = 'foundations-programming-diagnostic'
  and activity_version.version = '2.0.0'
  and question.stable_key = 'FOUND-PROG-FUNC-002'
on conflict (question_id) do update set spec = excluded.spec;

insert into learning.question_marking (question_id, spec)
select question.id,
  jsonb_build_object(
    'mode', 'multi-field-exact',
    'requiredFields', jsonb_build_array('table', 'record', 'field', 'pk'),
    'correctValues', jsonb_build_object('table', 'table', 'record', 'record', 'field', 'field', 'pk', 'pk')
  )
from learning.questions as question
join learning.activity_versions as activity_version on activity_version.id = question.activity_version_id
join learning.activities as activity on activity.id = activity_version.activity_id
where activity.stable_key = 'foundations-programming-diagnostic'
  and activity_version.version = '2.0.0'
  and question.stable_key = 'FOUND-PROG-SQL-001'
on conflict (question_id) do update set spec = excluded.spec;

insert into learning.question_marking (question_id, spec)
select question.id,
  jsonb_build_object(
    'mode', 'multi-field-exact',
    'requiredFields', jsonb_build_array('password', 'filter', 'place', 'cancel', 'session', 'email'),
    'correctValues', jsonb_build_object('password', 'accounts', 'filter', 'catalogue', 'place', 'capacity', 'cancel', 'capacity', 'session', 'admin', 'email', 'notifications')
  )
from learning.questions as question
join learning.activity_versions as activity_version on activity_version.id = question.activity_version_id
join learning.activities as activity on activity.id = activity_version.activity_id
where activity.stable_key = 'foundations-problem-decomposition'
  and activity_version.version = '1.0.0'
  and question.stable_key = 'FOUND-DECOMP-HIER-002'
on conflict (question_id) do update set spec = excluded.spec;

insert into learning.question_marking (question_id, spec)
select question.id,
  jsonb_build_object(
    'mode', 'multi-field-exact',
    'requiredFields', jsonb_build_array('check', 'record', 'validation', 'confirm'),
    'correctValues', jsonb_build_object('check', 'read', 'record', 'insert', 'validation', 'unique', 'confirm', 'response')
  )
from learning.questions as question
join learning.activity_versions as activity_version on activity_version.id = question.activity_version_id
join learning.activities as activity on activity.id = activity_version.activity_id
where activity.stable_key = 'foundations-problem-decomposition'
  and activity_version.version = '1.0.0'
  and question.stable_key = 'FOUND-DECOMP-MAP-003'
on conflict (question_id) do update set spec = excluded.spec;

insert into learning.question_marking (question_id, spec)
select question.id,
  jsonb_build_object(
    'mode', 'multi-field-exact',
    'requiredFields', jsonb_build_array('field', 'record', 'table', 'entity'),
    'correctValues', jsonb_build_object('field', 'field', 'record', 'record', 'table', 'table', 'entity', 'entity')
  )
from learning.questions as question
join learning.activity_versions as activity_version on activity_version.id = question.activity_version_id
join learning.activities as activity on activity.id = activity_version.activity_id
where activity.stable_key = 'foundations-data-design'
  and activity_version.version = '1.0.0'
  and question.stable_key = 'FOUND-DATA-001'
on conflict (question_id) do update set spec = excluded.spec;

insert into learning.question_marking (question_id, spec)
select question.id,
  jsonb_build_object(
    'mode', 'multi-field-exact',
    'requiredFields', jsonb_build_array('idType', 'nameSize', 'capacityValidation', 'feeRequired'),
    'correctValues', jsonb_build_object('idType', 'text', 'nameSize', 'fifty', 'capacityValidation', 'range', 'feeRequired', 'yes')
  )
from learning.questions as question
join learning.activity_versions as activity_version on activity_version.id = question.activity_version_id
join learning.activities as activity on activity.id = activity_version.activity_id
where activity.stable_key = 'foundations-data-design'
  and activity_version.version = '1.0.0'
  and question.stable_key = 'FOUND-DATA-DICT-001'
on conflict (question_id) do update set spec = excluded.spec;

insert into learning.question_marking (question_id, spec)
select question.id,
  jsonb_build_object(
    'mode', 'multi-field-exact',
    'requiredFields', jsonb_build_array('unit', 'integration', 'uat', 'compatibility', 'load'),
    'correctValues', jsonb_build_object('unit', 'component', 'integration', 'connections', 'uat', 'client', 'compatibility', 'platforms', 'load', 'volume')
  )
from learning.questions as question
join learning.activity_versions as activity_version on activity_version.id = question.activity_version_id
join learning.activities as activity on activity.id = activity_version.activity_id
where activity.stable_key = 'foundations-testing-methods'
  and activity_version.version = '1.0.0'
  and question.stable_key = 'FOUND-TEST-PURPOSE-001'
on conflict (question_id) do update set spec = excluded.spec;

alter table learning.question_marking
  enable trigger question_marking_immutable_after_publication;

insert into learning.activities (
  id, module_id, stable_key, title, activity_type, git_path, active
) values
  ('b1000000-0000-4000-8000-000000000001', '80000000-0000-4000-8000-000000000001',
   'optb-neg-parent', 'Option B negative parent', 'test-only',
   'supabase/tests/database/marking_alignment_multifield_parent.test.sql', true),
  ('b1000000-0000-4000-8000-000000000011', '80000000-0000-4000-8000-000000000001',
   'optb-neg-unit3', 'Option B Unit 3 strictness', 'test-only',
   'supabase/tests/database/marking_alignment_multifield_parent.test.sql', true),
  ('b1000000-0000-4000-8000-000000000021', '80000000-0000-4000-8000-000000000001',
   'optb-neg-exact', 'Option B exact multi-field row', 'test-only',
   'supabase/tests/database/marking_alignment_multifield_parent.test.sql', true),
  ('b1000000-0000-4000-8000-000000000031', '80000000-0000-4000-8000-000000000001',
   'optb-neg-completion', 'Option B completion cover', 'test-only',
   'supabase/tests/database/marking_alignment_multifield_parent.test.sql', true),
  ('b1000000-0000-4000-8000-000000000041', '80000000-0000-4000-8000-000000000001',
   'optb-neg-blank', 'Option B blank map value', 'test-only',
   'supabase/tests/database/marking_alignment_multifield_parent.test.sql', true);

insert into learning.activity_versions (
  id, activity_id, version, content_hash, max_score, question_count
) values
  ('b1000000-0000-4000-8000-000000000002', 'b1000000-0000-4000-8000-000000000001', '1.0.0', repeat('a', 64), 2, 1),
  ('b1000000-0000-4000-8000-000000000012', 'b1000000-0000-4000-8000-000000000011', '1.0.0', repeat('b', 64), 1, 1),
  ('b1000000-0000-4000-8000-000000000022', 'b1000000-0000-4000-8000-000000000021', '1.0.0', repeat('c', 64), 1, 1),
  ('b1000000-0000-4000-8000-000000000032', 'b1000000-0000-4000-8000-000000000031', '1.0.0', repeat('d', 64), 1, 1),
  ('b1000000-0000-4000-8000-000000000042', 'b1000000-0000-4000-8000-000000000041', '1.0.0', repeat('e', 64), 1, 1);

insert into learning.questions (
  id, activity_version_id, stable_key, section_key, section_title,
  question_type, analytics_title, ordinal, max_score
) values
  ('b1000000-0000-4000-8000-000000000003', 'b1000000-0000-4000-8000-000000000002',
   'OPTB-PARENT', 'neg', 'Neg', 'matching', 'Parent map', 1, 2),
  ('b1000000-0000-4000-8000-000000000013', 'b1000000-0000-4000-8000-000000000012',
   'MW-Q1', 'neg', 'Neg', 'single', 'Unit3 legacy', 1, 1),
  ('b1000000-0000-4000-8000-000000000023', 'b1000000-0000-4000-8000-000000000022',
   'optb-neg-exact:PARENT:item', 'neg', 'Neg', 'matching', 'Exact multifield', 1, 1),
  ('b1000000-0000-4000-8000-000000000033', 'b1000000-0000-4000-8000-000000000032',
   'COMP-PARENT', 'neg', 'Neg', 'matching', 'Completion cover', 1, 1),
  ('b1000000-0000-4000-8000-000000000043', 'b1000000-0000-4000-8000-000000000042',
   'BLANK-PARENT', 'neg', 'Neg', 'matching', 'Blank cover', 1, 1);

insert into learning.question_marking (question_id, spec) values
  ('b1000000-0000-4000-8000-000000000003',
   jsonb_build_object(
     'mode', 'multi-field-exact',
     'requiredFields', jsonb_build_array('alpha', 'beta'),
     'correctValues', jsonb_build_object('alpha', 'A', 'beta', 'B')
   )),
  ('b1000000-0000-4000-8000-000000000013',
   jsonb_build_object('mode', 'classification', 'correctCategoryId', 'legacy-correct')),
  ('b1000000-0000-4000-8000-000000000023',
   jsonb_build_object(
     'mode', 'multi-field-exact',
     'requiredFields', jsonb_build_array('item'),
     'correctValues', jsonb_build_object('item', 'ok')
   )),
  ('b1000000-0000-4000-8000-000000000033',
   jsonb_build_object('mode', 'completion')),
  ('b1000000-0000-4000-8000-000000000043',
   jsonb_build_object(
     'mode', 'multi-field-exact',
     'requiredFields', jsonb_build_array('alpha'),
     'correctValues', jsonb_build_object('alpha', '')
   ));

update learning.activity_versions
set published_at = clock_timestamp()
where id in (
  'b1000000-0000-4000-8000-000000000002',
  'b1000000-0000-4000-8000-000000000012',
  'b1000000-0000-4000-8000-000000000022',
  'b1000000-0000-4000-8000-000000000032',
  'b1000000-0000-4000-8000-000000000042'
);

select plan(20);

select has_function(
  'platform', 'multifield_cover_matches_classification', array['jsonb','jsonb','text'],
  'multifield cover helper exists'
);

select has_function(
  'platform', 'assert_package_marking_alignment', array['jsonb'],
  'alignment assert exists'
);

select has_function(
  'platform', 'validate_curriculum_publication_preflight',
  array['text','text','text','text','text','jsonb'],
  'non-mutating preflight exists'
);

select has_function(
  'admin_api', 'validate_curriculum_publication_preflight',
  array['text','text','text','text','text','jsonb'],
  'admin preflight wrapper exists'
);

select ok(
  platform.multifield_cover_matches_classification(
    jsonb_build_object('mode','multi-field-exact','correctValues',jsonb_build_object('field','field')),
    jsonb_build_object('mode','classification','correctCategoryId','field'),
    'foundations-data-design:FOUND-DATA-001:field'
  ),
  'helper accepts aligned cover'
);

select ok(
  not platform.multifield_cover_matches_classification(
    jsonb_build_object('mode','multi-field-exact','correctValues',jsonb_build_object('field','')),
    jsonb_build_object('mode','classification','correctCategoryId','field'),
    'foundations-data-design:FOUND-DATA-001:field'
  ),
  'helper rejects blank mapped values as ambiguous/incomplete'
);

select throws_ok(
  $$select tests_option_b.assert_alignment_pre_option_b('{"activities":[{"id":"foundations-programming-diagnostic","version":"2.0.0","blocks":[{"type":"classification","content":{"questionId":"foundations-programming-diagnostic:FOUND-PROG-VAR-004","items":[{"id":"name","correctCategoryId":"text"},{"id":"attempts","correctCategoryId":"integer"},{"id":"price","correctCategoryId":"decimal"},{"id":"active","correctCategoryId":"boolean"}]}},{"type":"classification","content":{"questionId":"foundations-programming-diagnostic:FOUND-PROG-FUNC-002","items":[{"id":"parameter","correctCategoryId":"parameter"},{"id":"argument","correctCategoryId":"argument"},{"id":"return","correctCategoryId":"return"}]}},{"type":"classification","content":{"questionId":"foundations-programming-diagnostic:FOUND-PROG-SQL-001","items":[{"id":"table","correctCategoryId":"table"},{"id":"record","correctCategoryId":"record"},{"id":"field","correctCategoryId":"field"},{"id":"pk","correctCategoryId":"pk"}]}}]},{"id":"foundations-problem-decomposition","version":"1.0.0","blocks":[{"type":"classification","content":{"questionId":"foundations-problem-decomposition:FOUND-DECOMP-HIER-002","items":[{"id":"password","correctCategoryId":"accounts"},{"id":"filter","correctCategoryId":"catalogue"},{"id":"place","correctCategoryId":"capacity"},{"id":"cancel","correctCategoryId":"capacity"},{"id":"session","correctCategoryId":"admin"},{"id":"email","correctCategoryId":"notifications"}]}},{"type":"classification","content":{"questionId":"foundations-problem-decomposition:FOUND-DECOMP-MAP-003","items":[{"id":"check","correctCategoryId":"read"},{"id":"record","correctCategoryId":"insert"},{"id":"validation","correctCategoryId":"unique"},{"id":"confirm","correctCategoryId":"response"}]}}]},{"id":"foundations-data-design","version":"1.0.0","blocks":[{"type":"classification","content":{"questionId":"foundations-data-design:FOUND-DATA-001","items":[{"id":"field","correctCategoryId":"field"},{"id":"record","correctCategoryId":"record"},{"id":"table","correctCategoryId":"table"},{"id":"entity","correctCategoryId":"entity"}]}},{"type":"classification","content":{"questionId":"foundations-data-design:FOUND-DATA-DICT-001","items":[{"id":"idType","correctCategoryId":"text"},{"id":"nameSize","correctCategoryId":"fifty"},{"id":"capacityValidation","correctCategoryId":"range"},{"id":"feeRequired","correctCategoryId":"yes"}]}}]},{"id":"foundations-testing-methods","version":"1.0.0","blocks":[{"type":"classification","content":{"questionId":"foundations-testing-methods:FOUND-TEST-PURPOSE-001","items":[{"id":"unit","correctCategoryId":"component"},{"id":"integration","correctCategoryId":"connections"},{"id":"uat","correctCategoryId":"client"},{"id":"compatibility","correctCategoryId":"platforms"},{"id":"load","correctCategoryId":"volume"}]}}]}]}'::jsonb)$$,
  '22023',
  'MARKING_ALIGNMENT_INVALID',
  'pre-Option-B validation rejects legitimate Foundations multi-field parents (34 items)'
);

select lives_ok(
  $$select platform.assert_package_marking_alignment('{"activities":[{"id":"foundations-programming-diagnostic","version":"2.0.0","blocks":[{"type":"classification","content":{"questionId":"foundations-programming-diagnostic:FOUND-PROG-VAR-004","items":[{"id":"name","correctCategoryId":"text"},{"id":"attempts","correctCategoryId":"integer"},{"id":"price","correctCategoryId":"decimal"},{"id":"active","correctCategoryId":"boolean"}]}},{"type":"classification","content":{"questionId":"foundations-programming-diagnostic:FOUND-PROG-FUNC-002","items":[{"id":"parameter","correctCategoryId":"parameter"},{"id":"argument","correctCategoryId":"argument"},{"id":"return","correctCategoryId":"return"}]}},{"type":"classification","content":{"questionId":"foundations-programming-diagnostic:FOUND-PROG-SQL-001","items":[{"id":"table","correctCategoryId":"table"},{"id":"record","correctCategoryId":"record"},{"id":"field","correctCategoryId":"field"},{"id":"pk","correctCategoryId":"pk"}]}}]},{"id":"foundations-problem-decomposition","version":"1.0.0","blocks":[{"type":"classification","content":{"questionId":"foundations-problem-decomposition:FOUND-DECOMP-HIER-002","items":[{"id":"password","correctCategoryId":"accounts"},{"id":"filter","correctCategoryId":"catalogue"},{"id":"place","correctCategoryId":"capacity"},{"id":"cancel","correctCategoryId":"capacity"},{"id":"session","correctCategoryId":"admin"},{"id":"email","correctCategoryId":"notifications"}]}},{"type":"classification","content":{"questionId":"foundations-problem-decomposition:FOUND-DECOMP-MAP-003","items":[{"id":"check","correctCategoryId":"read"},{"id":"record","correctCategoryId":"insert"},{"id":"validation","correctCategoryId":"unique"},{"id":"confirm","correctCategoryId":"response"}]}}]},{"id":"foundations-data-design","version":"1.0.0","blocks":[{"type":"classification","content":{"questionId":"foundations-data-design:FOUND-DATA-001","items":[{"id":"field","correctCategoryId":"field"},{"id":"record","correctCategoryId":"record"},{"id":"table","correctCategoryId":"table"},{"id":"entity","correctCategoryId":"entity"}]}},{"type":"classification","content":{"questionId":"foundations-data-design:FOUND-DATA-DICT-001","items":[{"id":"idType","correctCategoryId":"text"},{"id":"nameSize","correctCategoryId":"fifty"},{"id":"capacityValidation","correctCategoryId":"range"},{"id":"feeRequired","correctCategoryId":"yes"}]}}]},{"id":"foundations-testing-methods","version":"1.0.0","blocks":[{"type":"classification","content":{"questionId":"foundations-testing-methods:FOUND-TEST-PURPOSE-001","items":[{"id":"unit","correctCategoryId":"component"},{"id":"integration","correctCategoryId":"connections"},{"id":"uat","correctCategoryId":"client"},{"id":"compatibility","correctCategoryId":"platforms"},{"id":"load","correctCategoryId":"volume"}]}}]}]}'::jsonb)$$,
  'Option B accepts aligned Foundations multi-field parents for all 34 matching items'
);

select is(
  (
    select count(*)::integer
    from learning.question_marking as marking
    join learning.questions as question on question.id = marking.question_id
    join learning.activity_versions as activity_version on activity_version.id = question.activity_version_id
    join learning.activities as activity on activity.id = activity_version.activity_id
    where activity.stable_key in (
      'foundations-programming-diagnostic','foundations-problem-decomposition',
      'foundations-data-design','foundations-testing-methods'
    )
      and question.stable_key in (
        'FOUND-PROG-VAR-004','FOUND-PROG-FUNC-002','FOUND-PROG-SQL-001',
        'FOUND-DECOMP-HIER-002','FOUND-DECOMP-MAP-003',
        'FOUND-DATA-001','FOUND-DATA-DICT-001','FOUND-TEST-PURPOSE-001'
      )
      and marking.spec->>'mode' = 'multi-field-exact'
  ),
  8,
  'eight Foundations matching parents store multi-field-exact after fixture upsert'
);

select lives_ok(
  $$select platform.assert_package_marking_alignment('{"activities":[{"id":"optb-neg-parent","version":"1.0.0","blocks":[{"type":"classification","content":{"questionId":"optb-neg-parent:OPTB-PARENT","items":[{"id":"alpha","correctCategoryId":"A"},{"id":"beta","correctCategoryId":"B"}]}}]}]}'::jsonb)$$,
  'synthetic aligned multi-field parent cover passes'
);

select throws_ok(
  $$select platform.assert_package_marking_alignment('{"activities":[{"id":"optb-neg-parent","version":"1.0.0","blocks":[{"type":"classification","content":{"questionId":"optb-neg-parent:OPTB-PARENT","items":[{"id":"alpha","correctCategoryId":"A"},{"id":"beta","correctCategoryId":"WRONG"}]}}]}]}'::jsonb)$$,
  '22023','MARKING_ALIGNMENT_INVALID',
  'one misaligned item on an otherwise aligned parent is rejected'
);

select throws_ok(
  $$select platform.assert_package_marking_alignment('{"activities":[{"id":"optb-neg-parent","version":"1.0.0","blocks":[{"type":"classification","content":{"questionId":"optb-neg-parent:OPTB-PARENT","items":[{"id":"alpha","correctCategoryId":"A"},{"id":"gamma","correctCategoryId":"G"}]}}]}]}'::jsonb)$$,
  '22023','MARKING_ALIGNMENT_INVALID',
  'incomplete parent coverage (missing item key) is rejected'
);

select throws_ok(
  $$select platform.assert_package_marking_alignment('{"activities":[{"id":"optb-neg-parent","version":"1.0.0","blocks":[{"type":"classification","content":{"questionId":"optb-neg-parent:OPTB-PARENT","items":[{"id":"alpha","correctCategoryId":"ZZZ"}]}}]}]}'::jsonb)$$,
  '22023','MARKING_ALIGNMENT_INVALID',
  'incorrect expected category against multi-field parent is rejected'
);

select throws_ok(
  $$select platform.assert_package_marking_alignment('{"activities":[{"id":"optb-neg-parent","version":"1.0.0","blocks":[{"type":"classification","content":{"questionId":"optb-neg-parent:OPTB-PARENT","items":[{"id":"alpha","correctCategoryId":"A"},{"id":"beta","correctCategoryId":"B"},{"id":"extra","correctCategoryId":"X"}]}}]}]}'::jsonb)$$,
  '22023','MARKING_ALIGNMENT_INVALID',
  'extra unknown package item not present in parent map is rejected'
);

select throws_ok(
  $$select platform.assert_package_marking_alignment('{"activities":[{"id":"optb-neg-blank","version":"1.0.0","blocks":[{"type":"classification","content":{"questionId":"optb-neg-blank:BLANK-PARENT","items":[{"id":"alpha","correctCategoryId":"A"}]}}]}]}'::jsonb)$$,
  '22023','MARKING_ALIGNMENT_INVALID',
  'blank/ambiguous parent map value is rejected'
);

select throws_ok(
  $$select platform.assert_package_marking_alignment('{"activities":[{"id":"optb-neg-completion","version":"1.0.0","blocks":[{"type":"classification","content":{"questionId":"optb-neg-completion:COMP-PARENT","items":[{"id":"alpha","correctCategoryId":"A"}]}}]}]}'::jsonb)$$,
  '22023','MARKING_ALIGNMENT_INVALID',
  'incompatible covering mode still mode_mismatch'
);

select throws_ok(
  $$select platform.assert_package_marking_alignment('{"activities":[{"id":"optb-neg-unit3","version":"1.0.0","blocks":[{"type":"single-choice","content":{"questionId":"optb-neg-unit3:mw-q1","correctOptionId":"not-the-legacy-key"}}]}]}'::jsonb)$$,
  '22023','MARKING_ALIGNMENT_INVALID',
  'Unit 3-style legacy cover still fails when modes are not equivalent'
);

select throws_ok(
  $$select platform.assert_package_marking_alignment('{"activities":[{"id":"optb-neg-exact","version":"1.0.0","blocks":[{"type":"classification","content":{"questionId":"optb-neg-exact:PARENT","items":[{"id":"item","correctCategoryId":"ok"}]}}]}]}'::jsonb)$$,
  '22023','MARKING_ALIGNMENT_INVALID',
  'exact multi-field-exact row does not use covering exemption'
);

select ok(
  (platform.validate_curriculum_publication_preflight(
    'tlevel-software-development',
    't-level-digital-software-development',
    '0.4.54',
    '0.1.0',
    '0.1.0',
    jsonb_build_object('not', 'a-valid-package')
  )->>'ok')::boolean = false,
  'preflight rejects invalid package structure without publishing'
);

-- Coverage walks every catalogue question on named activities; chain-only check
-- uses an empty package (same pattern as unit3_legacy_marking_alignment).
select lives_ok(
  $$
    select platform.assert_package_marking_coverage(
      jsonb_build_object('activities', '[]'::jsonb)
    )
  $$,
  'coverage assert still chains Option B alignment for empty packages'
);

select * from finish();
rollback;
