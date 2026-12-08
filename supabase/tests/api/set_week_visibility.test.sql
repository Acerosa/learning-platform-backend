begin;

create extension if not exists pgtap with schema extensions;
set local search_path = extensions, public, pg_catalog;

select no_plan();

select has_function(
  'admin_api',
  'set_week_visibility',
  array['text', 'text', 'text', 'text'],
  'staff API exposes set_week_visibility'
);

select throws_ok(
  $$select * from admin_api.set_week_visibility(
    'l2e-exploring-emerging-digital-technologies',
    'gateway-level-2-digital-it-skills',
    'vis-week-1',
    'planned'
  )$$,
  '28000',
  'AUTHENTICATION_REQUIRED',
  'anonymous clients cannot set week visibility'
);

select is(
  platform.preserve_entity_visibility_statuses(
    jsonb_build_object(
      'weeks', jsonb_build_array(jsonb_build_object('id', 'week-1', 'metadata', jsonb_build_object('status', 'available'))),
      'sessions', jsonb_build_array(jsonb_build_object('id', 's1', 'metadata', jsonb_build_object('status', 'available')))
    ),
    jsonb_build_object(
      'weeks', jsonb_build_array(jsonb_build_object('id', 'week-1', 'metadata', jsonb_build_object('status', 'planned'))),
      'sessions', jsonb_build_array(jsonb_build_object('id', 's1', 'metadata', jsonb_build_object('status', 'planned')))
    )
  )->'weeks'->0->'metadata'->>'status',
  'planned',
  'preserve_entity_visibility_statuses keeps previous week status'
);

select is(
  platform.preserve_entity_visibility_statuses(
    jsonb_build_object(
      'weeks', jsonb_build_array(jsonb_build_object('id', 'week-2', 'metadata', jsonb_build_object('status', 'available'))),
      'sessions', '[]'::jsonb
    ),
    jsonb_build_object(
      'weeks', jsonb_build_array(jsonb_build_object('id', 'week-1', 'metadata', jsonb_build_object('status', 'planned'))),
      'sessions', '[]'::jsonb
    )
  )->'weeks'->0->'metadata'->>'status',
  'available',
  'preserve_entity_visibility_statuses keeps incoming status for new week ids'
);


-- Content-style preserve: previously planned week must not flip to available
select is(
  platform.preserve_entity_visibility_statuses(
    jsonb_build_object(
      'weeks', jsonb_build_array(
        jsonb_build_object('id', 'week-1', 'metadata', jsonb_build_object('status', 'available')),
        jsonb_build_object('id', 'week-2', 'metadata', jsonb_build_object('status', 'available'))
      ),
      'sessions', jsonb_build_array(
        jsonb_build_object('id', 's1', 'metadata', jsonb_build_object('status', 'available'))
      )
    ),
    jsonb_build_object(
      'weeks', jsonb_build_array(
        jsonb_build_object('id', 'week-1', 'metadata', jsonb_build_object('status', 'planned'))
      ),
      'sessions', jsonb_build_array(
        jsonb_build_object('id', 's1', 'metadata', jsonb_build_object('status', 'planned'))
      )
    )
  )->'weeks'->0->'metadata'->>'status',
  'planned',
  'content publish preserve keeps admin-hidden week planned'
);

select is(
  platform.preserve_entity_visibility_statuses(
    jsonb_build_object(
      'weeks', jsonb_build_array(
        jsonb_build_object('id', 'week-1', 'metadata', jsonb_build_object('status', 'available')),
        jsonb_build_object('id', 'week-2', 'metadata', jsonb_build_object('status', 'available'))
      ),
      'sessions', '[]'::jsonb
    ),
    jsonb_build_object(
      'weeks', jsonb_build_array(
        jsonb_build_object('id', 'week-1', 'metadata', jsonb_build_object('status', 'planned'))
      ),
      'sessions', '[]'::jsonb
    )
  )->'weeks'->1->'metadata'->>'status',
  'available',
  'content publish preserve allows new week ids from incoming package'
);


select is(
  platform.preserve_entity_visibility_statuses(
    jsonb_build_object(
      'weeks', jsonb_build_array(jsonb_build_object('id', 'week-1', 'metadata', jsonb_build_object('status', 'planned', 'title', 'W1'))),
      'sessions', jsonb_build_array(jsonb_build_object('id', 's1', 'metadata', jsonb_build_object('status', 'planned', 'title', 'S1'))),
      'extra', 'keep-me'
    ),
    jsonb_build_object(
      'weeks', jsonb_build_array(jsonb_build_object('id', 'week-1', 'metadata', jsonb_build_object('status', 'planned'))),
      'sessions', jsonb_build_array(jsonb_build_object('id', 's1', 'metadata', jsonb_build_object('status', 'planned')))
    )
  )::text,
  jsonb_build_object(
    'weeks', jsonb_build_array(jsonb_build_object('id', 'week-1', 'metadata', jsonb_build_object('status', 'planned', 'title', 'W1'))),
    'sessions', jsonb_build_array(jsonb_build_object('id', 's1', 'metadata', jsonb_build_object('status', 'planned', 'title', 'S1'))),
    'extra', 'keep-me'
  )::text,
  'preserve returns identical jsonb text when statuses already match'
);

select * from finish();
rollback;
