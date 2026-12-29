-- pg_partman in partman; pgTAP in public; BGW disabled.
-- Run in a fresh psql connection as a superuser. All changes roll back.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL optimizer = off;
SET LOCAL search_path TO partman, public;
SELECT plan(13);
CREATE ROLE pm_rls_mover NOLOGIN NOSUPERUSER NOBYPASSRLS;
CREATE SCHEMA pm_rls_test;
CREATE TABLE pm_rls_test.src (id int, v text) DISTRIBUTED BY (id);
CREATE TABLE pm_rls_test.dst (id int, v text) DISTRIBUTED BY (id);
INSERT INTO pm_rls_test.src VALUES (1, 'movable'), (2, 'protected');

GRANT USAGE ON SCHEMA pm_rls_test, partman TO pm_rls_mover;
GRANT EXECUTE ON FUNCTION partman.__copy_table(text, text, text, text, text)
    TO pm_rls_mover;
GRANT SELECT, DELETE ON pm_rls_test.src TO pm_rls_mover;
GRANT INSERT ON pm_rls_test.dst TO pm_rls_mover;
ALTER TABLE pm_rls_test.src ENABLE ROW LEVEL SECURITY;
CREATE POLICY read_all ON pm_rls_test.src FOR SELECT TO pm_rls_mover USING (true);
CREATE POLICY delete_one ON pm_rls_test.src FOR DELETE TO pm_rls_mover USING (id = 1);

SET LOCAL row_security = on;
SET LOCAL ROLE pm_rls_mover;
SELECT is(current_user, 'pm_rls_mover', 'Copy runs as the unprivileged role');
SELECT ok(NOT r.rolsuper AND NOT r.rolbypassrls
    AND pg_get_userbyid(c.relowner) <> r.rolname,
    'Caller is a non-owner without superuser or BYPASSRLS privileges')
FROM pg_roles r, pg_class c
WHERE r.rolname = current_user AND c.oid = 'pm_rls_test.src'::regclass;
SELECT ok(row_security_active('pm_rls_test.src'::regclass),
    'Row level security is active on the source table');
SELECT results_eq($$SELECT id, v FROM pm_rls_test.src ORDER BY id$$,
    $$VALUES (1, 'movable'::text), (2, 'protected'::text)$$,
    'SELECT policy makes both rows visible');

-- Same source lock and statement shape as the external source path.
LOCK TABLE ONLY pm_rls_test.src IN SHARE ROW EXCLUSIVE MODE;
SELECT throws_ok($$
    DELETE FROM ONLY pm_rls_test.src WHERE
        (SELECT * FROM partman.__copy_table(
            'ONLY pm_rls_test.src',
            'pm_rls_test.dst',
            'id, v',
            'id BETWEEN 1 AND 2'))
        AND id BETWEEN 1 AND 2
$$,
    '42501',
    NULL::text,
    'RLS-aware copy cannot copy more rows than the DELETE policy removes');
SELECT is(current_setting('row_security'), 'on',
    'Caller row_security setting is preserved after the failed move');
RESET ROLE;
SELECT bag_eq($$SELECT id, v FROM pm_rls_test.src$$,
    $$VALUES (1, 'movable'::text), (2, 'protected'::text)$$,
    'Failed move leaves both source rows unchanged');
SELECT is_empty($$SELECT * FROM pm_rls_test.dst$$,
    'Failed move leaves the destination empty');
SELECT is_empty($$
    SELECT s.id FROM pm_rls_test.src s JOIN pm_rls_test.dst d USING (id)
$$, 'No row remains in both source and destination');

TRUNCATE pm_rls_test.src, pm_rls_test.dst;
INSERT INTO pm_rls_test.src VALUES (1, 'movable'), (2, 'protected');
ALTER TABLE pm_rls_test.src DISABLE ROW LEVEL SECURITY;
SET LOCAL ROLE pm_rls_mover;
LOCK TABLE ONLY pm_rls_test.src IN SHARE ROW EXCLUSIVE MODE;
SELECT lives_ok($$
    DELETE FROM ONLY pm_rls_test.src WHERE
        (SELECT * FROM partman.__copy_table(
            'ONLY pm_rls_test.src',
            'pm_rls_test.dst',
            'id, v',
            'id BETWEEN 1 AND 2'))
        AND id BETWEEN 1 AND 2
$$, 'Data movement succeeds when RLS is disabled');
SELECT is(current_setting('row_security'), 'on',
    'Caller row_security setting is preserved after the successful move');
RESET ROLE;
SELECT is_empty($$SELECT * FROM pm_rls_test.src$$,
    'Move without RLS empties the source table');
SELECT bag_eq($$SELECT id, v FROM pm_rls_test.dst$$,
    $$VALUES (1, 'movable'::text), (2, 'protected'::text)$$,
    'Move without RLS copies both rows to the destination');
SELECT * FROM finish();
ROLLBACK;
