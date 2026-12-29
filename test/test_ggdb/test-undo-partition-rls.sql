-- pg_partman in partman; pgTAP in public; BGW disabled.
-- Run in a fresh psql connection as a superuser. All changes roll back.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL optimizer = off;
SET LOCAL search_path TO partman, public;
SELECT plan(18);
CREATE ROLE pm_rls_owner NOLOGIN NOSUPERUSER NOBYPASSRLS;
CREATE SCHEMA pm_rls_test;
CREATE TABLE pm_rls_test.orders (id int NOT NULL, v text)
    DISTRIBUTED BY (id) PARTITION BY RANGE (id);
SELECT partman.create_partition('pm_rls_test.orders', 'id', '100',
    p_start_partition := '0', p_premake := 1,
    p_default_table := false, p_jobmon := false);
CREATE TABLE pm_rls_test.orders_target (LIKE pm_rls_test.orders)
    DISTRIBUTED BY (id);
INSERT INTO pm_rls_test.orders VALUES
    (1, 'first'), (2, 'second'), (101, 'next');

ALTER TABLE pm_rls_test.orders OWNER TO pm_rls_owner;
ALTER TABLE pm_rls_test.orders_p0 OWNER TO pm_rls_owner;
ALTER TABLE pm_rls_test.orders_p100 OWNER TO pm_rls_owner;
ALTER TABLE pm_rls_test.orders_target OWNER TO pm_rls_owner;
ALTER TABLE partman.template_pm_rls_test_orders OWNER TO pm_rls_owner;
GRANT USAGE ON SCHEMA pm_rls_test, partman TO pm_rls_owner;
GRANT EXECUTE ON FUNCTION partman.undo_partition(
    text, text, int, text, boolean, numeric, text[], boolean)
    TO pm_rls_owner;
GRANT SELECT, UPDATE, DELETE ON partman.part_config TO pm_rls_owner;
GRANT SELECT, DELETE ON partman.part_config_sub TO pm_rls_owner;

ALTER TABLE pm_rls_test.orders_p0 ENABLE ROW LEVEL SECURITY;
ALTER TABLE pm_rls_test.orders_p0 FORCE ROW LEVEL SECURITY;
CREATE POLICY hide_all ON pm_rls_test.orders_p0 FOR SELECT USING (false);

SET LOCAL row_security = on;
SET LOCAL ROLE pm_rls_owner;
SELECT is(current_user, 'pm_rls_owner', 'Undo runs as the partition owner');
SELECT ok(NOT r.rolsuper AND NOT r.rolbypassrls
    AND (SELECT bool_and(pg_get_userbyid(c.relowner) = r.rolname)
        FROM pg_class c
        WHERE c.oid = ANY (ARRAY[
            'pm_rls_test.orders'::regclass,
            'pm_rls_test.orders_p0'::regclass,
            'pm_rls_test.orders_p100'::regclass,
            'pm_rls_test.orders_target'::regclass])),
    'Caller owns the tables without superuser or BYPASSRLS privileges')
FROM pg_roles r
WHERE r.rolname = current_user;
SELECT ok(row_security_active('pm_rls_test.orders_p0'::regclass),
    'Row level security is active on the first child partition');
SELECT is_empty($$SELECT * FROM pm_rls_test.orders_p0$$,
    'The owner sees no rows through the hide_all policy');
SELECT is((SELECT min(id) FROM pm_rls_test.orders_p0), NULL::int,
    'The owner sees a NULL minimum partition key');
RESET ROLE;
SELECT bag_eq($$SELECT id, v FROM pm_rls_test.orders_p0$$,
    $$VALUES (1, 'first'::text), (2, 'second'::text)$$,
    'The superuser sees both protected rows');

SET LOCAL ROLE pm_rls_owner;
SELECT throws_ok($$
    SELECT partman.undo_partition('pm_rls_test.orders',
        'pm_rls_test.orders_target', p_loop_count := 20, p_keep_table := false)
$$,
    'P0001',
    NULL::text,
    'Undo raises an error when RLS applies to the child partition');
SELECT is(current_setting('row_security'), 'on',
    'Caller row_security setting is preserved after the failed undo');
RESET ROLE;
SELECT ok(to_regclass('pm_rls_test.orders_p0') IS NOT NULL,
    'The protected child partition still exists');
SELECT ok(EXISTS (SELECT 1 FROM pg_inherits
    WHERE inhrelid = to_regclass('pm_rls_test.orders_p0')
    AND inhparent = to_regclass('pm_rls_test.orders')),
    'The protected child remains attached to its parent');
SELECT is_empty($$SELECT * FROM pm_rls_test.orders_target$$,
    'Failed undo leaves the target table empty');
SELECT is((SELECT undo_in_progress FROM partman.part_config
    WHERE parent_table = 'pm_rls_test.orders'), false,
    'Failed undo rolls back undo_in_progress');
SELECT bag_eq($$SELECT id, v FROM pm_rls_test.orders_p0$$,
    $$VALUES (1, 'first'::text), (2, 'second'::text)$$,
    'Failed undo leaves both protected rows unchanged');

ALTER TABLE pm_rls_test.orders_p0 DISABLE ROW LEVEL SECURITY;
SET LOCAL ROLE pm_rls_owner;
SELECT lives_ok($$
    SELECT partman.undo_partition('pm_rls_test.orders',
        'pm_rls_test.orders_target', p_loop_count := 20, p_keep_table := false)
$$, 'Undo succeeds after RLS is disabled');
SELECT is(current_setting('row_security'), 'on',
    'Caller row_security setting is preserved after the successful undo');
RESET ROLE;
SELECT bag_eq($$SELECT id, v FROM pm_rls_test.orders_target$$,
    $$VALUES (1, 'first'::text), (2, 'second'::text), (101, 'next'::text)$$,
    'Successful undo moves all rows to the target table');
SELECT is((SELECT count(*) FROM pg_inherits
    WHERE inhparent = 'pm_rls_test.orders'::regclass), 0::bigint,
    'Successful undo removes all child partitions');
SELECT is_empty($$SELECT parent_table FROM partman.part_config
    WHERE parent_table = 'pm_rls_test.orders'$$,
    'Successful undo removes the partition configuration');
SELECT * FROM finish();
ROLLBACK;
