begin;
create extension if not exists pgtap with schema extensions;
set local search_path = extensions, public, pg_catalog;

select plan(6);

create function pg_temp.batch_package(p_version text, p_activity_version text)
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
        'id', 'week-batch',
        'metadata', jsonb_build_object('title', 'W', 'teachingWeek', 92, 'status', 'available'),
        'relationships', jsonb_build_object('sessions', jsonb_build_array('sess-batch'))
      )
    ),
    'sessions', jsonb_build_array(
      jsonb_build_object(
        'id', 'sess-batch',
        'metadata', jsonb_build_object('title', 'S', 'sortOrder', 1),
        'relationships', jsonb_build_object('activities', jsonb_build_array('batch-act'))
      )
    ),
    'activities', jsonb_build_array(
      jsonb_build_object(
        'id', 'batch-act',
        'version', p_activity_version,
        'metadata', jsonb_build_object('title', 'Batch act'),
        'blocks', jsonb_build_array(
          jsonb_build_object(
            'id', 'batch-act-q',
            'type', 'single-choice',
            'content', jsonb_build_object(
              'questionId', 'batch-act:q',
              'prompt', 'Q',
              'options', jsonb_build_array(jsonb_build_object('id', 'a', 'label', 'A')),
              'correctOptionId', 'a'
            )
          )
        )
      )
    )
  );
$$;

select is(
  cardinality(platform.publish_marking_validation_activity_keys(
    pg_temp.batch_package('9.9.3', '0.1.0')
  )),
  1,
  'validation keys include unpublished activity before projection'
);

select lives_ok(
  $$select platform.project_curriculum_package(
    pg_temp.batch_package('9.9.3', '0.1.0'),
    'tlevel-software-development',
    't-level-digital-software-development',
    '9.9.3',
    null
  )$$,
  'batch projection accepts minimal activity'
);

select lives_ok(
  $$select platform.project_curriculum_package(
    pg_temp.batch_package('9.9.3', '0.1.0'),
    'tlevel-software-development',
    't-level-digital-software-development',
    '9.9.3',
    null
  )$$,
  'idempotent republish via batch fast path'
);

select is(
  cardinality(platform.publish_marking_validation_activity_keys(
    pg_temp.batch_package('9.9.3', '0.1.0')
  )),
  0,
  'validation keys empty when version already published'
);

select ok(
  octet_length(
    platform.learner_curriculum_package(
      pg_temp.batch_package('9.9.3', '0.1.0'),
      '9.9.3',
      '0.1.0'
    )::text
  ) > 100,
  'scoped learner package build succeeds'
);

select lives_ok(
  $$select platform.assert_package_marking_coverage(
    platform.package_subset_for_marking_validation(
      pg_temp.batch_package('9.9.3', '0.1.0'),
      array['batch-act']
    )
  )$$,
  'delta marking subset coverage runs'
);

select * from finish();
rollback;