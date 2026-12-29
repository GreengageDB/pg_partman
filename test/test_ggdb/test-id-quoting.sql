BEGIN;

SELECT plan(4);

CREATE SCHEMA quoting_test;

CREATE TABLE quoting_test.events (
    id bigint NOT NULL,
    "customer's name" text
)
DISTRIBUTED BY (id)
PARTITION BY RANGE (id);

SELECT partman.create_partition(
    p_parent_table := 'quoting_test.events',
    p_control := 'id',
    p_interval := '100',
    p_start_partition := '0',
    p_premake := 4,
    p_jobmon := false
);

INSERT INTO quoting_test.events
VALUES (1001, 'John'), (1002, 'Peter');

SELECT results_eq(
    $$ SELECT count(*)::int
       FROM quoting_test.events_default $$,
    ARRAY[2],
    'Data is initially in the default partition'
);

SELECT lives_ok(
    $$ SELECT partman.partition_data_id('quoting_test.events') $$,
    'Partition data migration supports identifiers containing apostrophes'
);

SELECT is_empty(
    $$ SELECT * FROM quoting_test.events_default $$,
    'Default partition is empty after migration'
);

SELECT bag_eq(
    $$ SELECT id, "customer's name"
       FROM quoting_test.events $$,
    $$ VALUES (1001::bigint, 'John'::text),
              (1002::bigint, 'Peter'::text) $$,
    'All original data is preserved'
);

SELECT * FROM finish();

ROLLBACK;
