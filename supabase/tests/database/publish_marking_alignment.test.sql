begin;
select plan(4);

select has_function(
  'platform',
  'assert_package_marking_alignment',
  array['jsonb'],
  'marking alignment assert helper exists'
);

select lives_ok(
  $$
    select platform.assert_package_marking_alignment(
      jsonb_build_object('activities', '[]'::jsonb)
    )
  $$,
  'empty activity list passes alignment assert'
);

select lives_ok(
  $$
    select platform.assert_package_marking_alignment(
      jsonb_build_object(
        'activities', jsonb_build_array(
          jsonb_build_object(
            'id', 'definitely-absent-activity-key-for-alignment-test',
            'version', '9.9.9',
            'blocks', jsonb_build_array(
              jsonb_build_object(
                'type', 'single-choice',
                'content', jsonb_build_object(
                  'questionId', 'absent:q1',
                  'correctOptionId', 'a'
                )
              )
            )
          )
        )
      )
    )
  $$,
  'activities with no catalogue join produce no alignment gaps'
);

select lives_ok(
  $$
    select platform.assert_package_marking_coverage(
      jsonb_build_object('activities', '[]'::jsonb)
    )
  $$,
  'coverage assert still passes for empty packages and chains alignment'
);

select * from finish();
rollback;
