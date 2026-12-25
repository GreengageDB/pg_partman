-- Focused regression for pg_partman metadata cleanup on Greengage 7.
-- Prerequisites: pg_partman in schema partman, pgTAP installed in public,
-- background worker disabled. Run in a test database as the extension owner.
-- Real partition hierarchies; seed metadata explicitly to isolate cleanup
-- from create_partition/create_sub_partition and data movement defects.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL search_path TO partman, public;
SET LOCAL TIME ZONE 'UTC';
SELECT plan(19);
CREATE SCHEMA partman_fk_cleanup_test;

-- 1. drop_partition_id(): a retained child which is itself a subpartition parent.
CREATE TABLE partman_fk_cleanup_test.id_root (
    id integer NOT NULL, sub_id integer NOT NULL, leaf_id integer NOT NULL
) DISTRIBUTED BY (id) PARTITION BY RANGE (id);
CREATE TABLE partman_fk_cleanup_test.id_root_p0
    PARTITION OF partman_fk_cleanup_test.id_root FOR VALUES FROM (0) TO (100)
    PARTITION BY RANGE (sub_id);
CREATE TABLE partman_fk_cleanup_test.id_root_p0_p0
    PARTITION OF partman_fk_cleanup_test.id_root_p0 FOR VALUES FROM (0) TO (10)
    PARTITION BY RANGE (leaf_id);
CREATE TABLE partman_fk_cleanup_test.id_root_p0_p0_p0
    PARTITION OF partman_fk_cleanup_test.id_root_p0_p0 FOR VALUES FROM (0) TO (1);
CREATE TABLE partman_fk_cleanup_test.id_root_p100
    PARTITION OF partman_fk_cleanup_test.id_root FOR VALUES FROM (100) TO (200)
    PARTITION BY RANGE (sub_id);
CREATE TABLE partman_fk_cleanup_test.id_root_p100_p0
    PARTITION OF partman_fk_cleanup_test.id_root_p100 FOR VALUES FROM (0) TO (10);

INSERT INTO partman.part_config
    (parent_table, control, partition_interval, partition_type, jobmon)
VALUES
    ('partman_fk_cleanup_test.id_root', 'id', '100', 'range', false),
    ('partman_fk_cleanup_test.id_root_p0', 'sub_id', '10', 'range', false),
    ('partman_fk_cleanup_test.id_root_p0_p0', 'leaf_id', '1', 'range', false),
    ('partman_fk_cleanup_test.id_root_p100', 'sub_id', '10', 'range', false);
INSERT INTO partman.part_config_sub
    (sub_parent, sub_control, sub_partition_interval, sub_partition_type, sub_jobmon)
VALUES
    ('partman_fk_cleanup_test.id_root', 'sub_id', '10', 'range', false),
    ('partman_fk_cleanup_test.id_root_p0', 'leaf_id', '1', 'range', false);
INSERT INTO partman_fk_cleanup_test.id_root VALUES (1, 0, 0), (150, 0, 0);

SELECT results_eq($$SELECT p.parent_table FROM partman.part_config p
    JOIN partman.part_config_sub s ON s.sub_parent = p.parent_table
    WHERE p.parent_table = 'partman_fk_cleanup_test.id_root_p0'$$,
    ARRAY['partman_fk_cleanup_test.id_root_p0']::text[],
    'ID retention: both metadata records exist before retention');
SELECT is(partman.drop_partition_id('partman_fk_cleanup_test.id_root',
    40, p_keep_table := false), 1, 'ID retention: exactly one partition dropped');
SELECT ok(to_regclass('partman_fk_cleanup_test.id_root_p0') IS NULL,
    'ID retention: old partition no longer exists');
SELECT is_empty($$SELECT parent_table FROM partman.part_config
    WHERE parent_table = 'partman_fk_cleanup_test.id_root_p0'$$,
    'ID retention: parent configuration removed');
SELECT is_empty($$SELECT sub_parent FROM partman.part_config_sub
    WHERE sub_parent = 'partman_fk_cleanup_test.id_root_p0'$$,
    'ID retention: dependent subpartition configuration removed');

-- 2. drop_partition_time(): fixed reference timestamp makes retention deterministic.
CREATE TABLE partman_fk_cleanup_test.time_root (
    ts timestamptz NOT NULL, sub_id integer NOT NULL, leaf_id integer NOT NULL
) DISTRIBUTED BY (sub_id) PARTITION BY RANGE (ts);
CREATE TABLE partman_fk_cleanup_test.time_root_p20250101
    PARTITION OF partman_fk_cleanup_test.time_root
    FOR VALUES FROM ('2025-01-01 00:00:00+00') TO ('2025-01-02 00:00:00+00')
    PARTITION BY RANGE (sub_id);
CREATE TABLE partman_fk_cleanup_test.time_root_p20250101_p0
    PARTITION OF partman_fk_cleanup_test.time_root_p20250101
    FOR VALUES FROM (0) TO (10) PARTITION BY RANGE (leaf_id);
CREATE TABLE partman_fk_cleanup_test.time_root_p20250101_p0_p0
    PARTITION OF partman_fk_cleanup_test.time_root_p20250101_p0 FOR VALUES FROM (0) TO (1);
CREATE TABLE partman_fk_cleanup_test.time_root_p20250102
    PARTITION OF partman_fk_cleanup_test.time_root
    FOR VALUES FROM ('2025-01-02 00:00:00+00') TO ('2025-01-03 00:00:00+00')
    PARTITION BY RANGE (sub_id);
CREATE TABLE partman_fk_cleanup_test.time_root_p20250102_p0
    PARTITION OF partman_fk_cleanup_test.time_root_p20250102 FOR VALUES FROM (0) TO (10);

INSERT INTO partman.part_config
    (parent_table, control, partition_interval, partition_type, datetime_string, jobmon)
VALUES
    ('partman_fk_cleanup_test.time_root', 'ts', '1 day', 'range', 'YYYYMMDD', false),
    ('partman_fk_cleanup_test.time_root_p20250101', 'sub_id', '10', 'range', NULL, false),
    ('partman_fk_cleanup_test.time_root_p20250101_p0', 'leaf_id', '1', 'range', NULL, false),
    ('partman_fk_cleanup_test.time_root_p20250102', 'sub_id', '10', 'range', NULL, false);
INSERT INTO partman.part_config_sub
    (sub_parent, sub_control, sub_partition_interval, sub_partition_type, sub_jobmon)
VALUES
    ('partman_fk_cleanup_test.time_root', 'sub_id', '10', 'range', false),
    ('partman_fk_cleanup_test.time_root_p20250101', 'leaf_id', '1', 'range', false);
INSERT INTO partman_fk_cleanup_test.time_root VALUES
    ('2025-01-01 12:00:00+00', 0, 0), ('2025-01-02 12:00:00+00', 0, 0);

SELECT results_eq($$SELECT p.parent_table FROM partman.part_config p
    JOIN partman.part_config_sub s ON s.sub_parent = p.parent_table
    WHERE p.parent_table = 'partman_fk_cleanup_test.time_root_p20250101'$$,
    ARRAY['partman_fk_cleanup_test.time_root_p20250101']::text[],
    'Time retention: both metadata records exist before retention');
SELECT is(partman.drop_partition_time('partman_fk_cleanup_test.time_root',
    interval '1 day', p_keep_table := false,
    p_reference_timestamp := '2025-01-03 12:00:00+00'::timestamptz),
    1, 'Time retention: exactly one partition dropped');
SELECT ok(to_regclass('partman_fk_cleanup_test.time_root_p20250101') IS NULL,
    'Time retention: old partition no longer exists');
SELECT is_empty($$SELECT parent_table FROM partman.part_config
    WHERE parent_table = 'partman_fk_cleanup_test.time_root_p20250101'$$,
    'Time retention: parent configuration removed');
SELECT is_empty($$SELECT sub_parent FROM partman.part_config_sub
    WHERE sub_parent = 'partman_fk_cleanup_test.time_root_p20250101'$$,
    'Time retention: dependent subpartition configuration removed');

-- 3. undo_partition(): undo a two-level set bottom-up, as upstream requires.
-- Empty partitions deliberately avoid testing the unrelated copy/delete logic.
CREATE TABLE partman_fk_cleanup_test.undo_root (
    id integer NOT NULL, sub_id integer NOT NULL
) DISTRIBUTED BY (id) PARTITION BY RANGE (id);
CREATE TABLE partman_fk_cleanup_test.undo_root_p0
    PARTITION OF partman_fk_cleanup_test.undo_root FOR VALUES FROM (0) TO (100)
    PARTITION BY RANGE (sub_id);
CREATE TABLE partman_fk_cleanup_test.undo_root_p0_p0
    PARTITION OF partman_fk_cleanup_test.undo_root_p0 FOR VALUES FROM (0) TO (10);
CREATE TABLE partman_fk_cleanup_test.undo_target (
    id integer NOT NULL, sub_id integer NOT NULL
) DISTRIBUTED BY (id);

INSERT INTO partman.part_config
    (parent_table, control, partition_interval, partition_type, jobmon)
VALUES
    ('partman_fk_cleanup_test.undo_root', 'id', '100', 'range', false),
    ('partman_fk_cleanup_test.undo_root_p0', 'sub_id', '10', 'range', false);
INSERT INTO partman.part_config_sub
    (sub_parent, sub_control, sub_partition_interval, sub_partition_type, sub_jobmon)
VALUES ('partman_fk_cleanup_test.undo_root', 'sub_id', '10', 'range', false);

SELECT is(partitions_undone, 1, 'Undo: bottom-level partition removed')
FROM partman.undo_partition('partman_fk_cleanup_test.undo_root_p0',
    'partman_fk_cleanup_test.undo_target', p_loop_count := 10, p_keep_table := false);
SELECT results_eq($$SELECT p.parent_table FROM partman.part_config p
    JOIN partman.part_config_sub s ON s.sub_parent = p.parent_table
    WHERE p.parent_table = 'partman_fk_cleanup_test.undo_root'$$,
    ARRAY['partman_fk_cleanup_test.undo_root']::text[],
    'Undo: both top-level metadata records exist before final undo');
SELECT is(partitions_undone, 1, 'Undo: final partition removed')
FROM partman.undo_partition('partman_fk_cleanup_test.undo_root',
    'partman_fk_cleanup_test.undo_target', p_loop_count := 10, p_keep_table := false);
SELECT ok(to_regclass('partman_fk_cleanup_test.undo_root_p0') IS NULL,
    'Undo: old child no longer exists');
SELECT is_empty($$SELECT parent_table FROM partman.part_config
    WHERE parent_table = 'partman_fk_cleanup_test.undo_root'$$,
    'Undo: parent configuration removed');
SELECT is_empty($$SELECT sub_parent FROM partman.part_config_sub
    WHERE sub_parent = 'partman_fk_cleanup_test.undo_root'$$,
    'Undo: dependent subpartition configuration removed');

-- 4. Test config_cleanup() with implicit FK cascade.

INSERT INTO partman.part_config (
    parent_table,
    control,
    partition_interval,
    partition_type
)
VALUES (
    'partman_fk_cleanup_test.cleanup_root',
    'id',
    '100',
    'range'
);

INSERT INTO partman.part_config_sub (
    sub_parent,
    sub_control,
    sub_partition_interval,
    sub_partition_type
)
VALUES (
    'partman_fk_cleanup_test.cleanup_root',
    'id',
    '10',
    'range'
);

SELECT lives_ok(
    $$
        SELECT partman.config_cleanup(
            'partman_fk_cleanup_test.cleanup_root',
            p_config_table := true,
            p_config_sub_table := false,
            p_template_table := false
        )
    $$,
    'config_cleanup executes successfully'
);

SELECT is_empty(
    $$
        SELECT parent_table
        FROM partman.part_config
        WHERE parent_table =
            'partman_fk_cleanup_test.cleanup_root'
    $$,
    'config_cleanup removes parent configuration'
);

SELECT is_empty(
    $$
        SELECT sub_parent
        FROM partman.part_config_sub
        WHERE sub_parent =
            'partman_fk_cleanup_test.cleanup_root'
    $$,
    'config_cleanup removes dependent configuration'
);

SELECT * FROM finish();
ROLLBACK;
