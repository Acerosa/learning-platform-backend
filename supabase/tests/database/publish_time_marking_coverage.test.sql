begin;
select plan(3);

select has_function(
  'platform',
  'assert_package_marking_coverage',
  array['jsonb'],
  'marking coverage assert helper exists'
);

select lives_ok(
  $$
    select platform.assert_package_marking_coverage(
      jsonb_build_object('activities', '[]'::jsonb)
    )
  $$,
  'empty activity list passes coverage assert'
);

-- Activities that do not join catalogue rows produce zero questions, so no gaps.
select lives_ok(
  $$
    select platform.assert_package_marking_coverage(
      jsonb_build_object(
        'activities', jsonb_build_array(
          jsonb_build_object(
            'id', 'definitely-absent-activity-key-for-coverage-test',
            'version', '9.9.9',
            'blocks', '[]'::jsonb
          )
        )
      )
    )
  $$,
  'activities with no catalogue join produce no coverage gaps'
);

select * from finish();
rollback;
