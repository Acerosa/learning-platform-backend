begin;
select plan(11);

select has_function(
  'platform',
  'legacy_question_key_covers',
  array['text', 'text', 'text'],
  'legacy identity cover helper exists'
);

select has_function(
  'platform',
  'verify_unit3_published_marking_alignment',
  array[]::text[],
  'unit3 published alignment verifier exists'
);

select ok(
  platform.legacy_question_key_covers(
    'week2-malware-symptoms',
    'week2-malware-symptoms:mw-q1',
    'MW-Q1'
  ),
  'canonical mw-q1 is covered by legacy MW-Q1'
);

select ok(
  platform.legacy_question_key_covers(
    'week4-motivations-learning',
    'week4-motivations-learning:mot-kc1',
    'MOTKC1'
  ),
  'mot-kc1 is covered by MOTKC1'
);

select ok(
  platform.legacy_question_key_covers(
    'week6-legislation-retrieval',
    'week6-legislation-retrieval:lrq1',
    'LR1'
  ),
  'lrq1 is covered by LR1 after optional q-stem normalisation'
);

select ok(
  platform.legacy_question_key_covers(
    'week7-session2-retrieval',
    'week7-session2-retrieval:s2-1',
    'S2R1'
  ),
  's2-1 is covered by S2R1 after optional r-stem normalisation'
);

select ok(
  platform.legacy_question_key_covers(
    'week2-ocr-question-practice',
    'week2-ocr-question-practice:ocr-q1',
    'W2OCR-Q01'
  ),
  'ocr-q1 is covered by W2OCR-Q01 via prefix containment'
);

select ok(
  platform.legacy_question_key_covers(
    'foundations-data',
    'FOUND-DATA-001:item-a',
    'FOUND-DATA-001'
  ),
  'Foundations multi-field parent keys still cover per-item package keys'
);

select ok(
  not platform.legacy_question_key_covers(
    'week5-ransomware-companion',
    'week5-ransomware-companion:spot:spot-1',
    'RC1'
  ),
  'unrelated digit collision spot-1 vs RC1 does not cover'
);

select lives_ok(
  $$
    select platform.assert_package_marking_alignment(
      jsonb_build_object('activities', '[]'::jsonb)
    )
  $$,
  'empty package still passes alignment assert'
);

select lives_ok(
  $$
    select platform.assert_package_marking_coverage(
      jsonb_build_object('activities', '[]'::jsonb)
    )
  $$,
  'coverage assert still chains after strengthened alignment helper'
);

select * from finish();
rollback;
