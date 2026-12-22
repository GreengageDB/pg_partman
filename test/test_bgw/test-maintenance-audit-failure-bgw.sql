-- Requires pg_partman_bgw.interval <= 10 and a configured maintenance role.
-- Run in a fresh database without dblink and without other automatic partition sets.
-- The BGW must have privileges on partman.part_config and the audit tables.
\set ON_ERROR_STOP on
SET search_path TO partman, public;
SELECT plan(4);

SELECT is_empty($$SELECT extname FROM pg_extension WHERE extname = 'dblink'$$,
    'BGW audit logging operates without dblink installed');

CREATE SCHEMA partman_bgw_audit_test;
CREATE TABLE partman_bgw_audit_test.failing_id (id bigint NOT NULL)
PARTITION BY RANGE (id);
SELECT partman.create_parent(
    'partman_bgw_audit_test.failing_id'
    , 'id'
    , '100'
    , p_start_partition => '0'
    , p_premake => 1
    , p_jobmon => false
);
UPDATE partman.part_config
SET jobmon = true
    , premake = 5
    , maintenance_order = -2147483648
WHERE parent_table = 'partman_bgw_audit_test.failing_id';
INSERT INTO partman_bgw_audit_test.failing_id VALUES (150);

CREATE FUNCTION partman_bgw_audit_test.fail_maintenance() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF NEW.parent_table = 'partman_bgw_audit_test.failing_id'
        AND NEW.maintenance_last_run IS NOT NULL THEN
        RAISE EXCEPTION 'injected BGW maintenance failure'
            USING ERRCODE = '22012'
            , DETAIL = 'injected BGW detail'
            , HINT = 'injected BGW hint';
    END IF;
    RETURN NEW;
END
$$;
CREATE TRIGGER partman_bgw_audit_failure
BEFORE UPDATE OF maintenance_last_run ON partman.part_config
FOR EACH ROW EXECUTE FUNCTION partman_bgw_audit_test.fail_maintenance();

DO $$
DECLARE
    v_found boolean;
BEGIN
    FOR i IN 1..60 LOOP
        SELECT EXISTS (
            SELECT 1 FROM partman.partman_audit
            WHERE part_table = 'partman_bgw_audit_test.failing_id'
                AND message = 'PARTMAN RUN MAINTENANCE'
                AND status = 'FAILED'
        ) INTO v_found;
        IF v_found THEN
            RETURN;
        END IF;
        PERFORM pg_sleep(1);
    END LOOP;
END
$$;

UPDATE partman.part_config SET automatic_maintenance = 'off'
WHERE parent_table = 'partman_bgw_audit_test.failing_id';

SELECT ok(EXISTS (
    SELECT 1 FROM partman.partman_audit
    WHERE part_table = 'partman_bgw_audit_test.failing_id'
        AND message = 'PARTMAN RUN MAINTENANCE'
        AND status = 'FAILED'
        AND end_time IS NOT NULL
), 'BGW failure audit is committed and visible from another session');

SELECT ok(EXISTS (
    SELECT 1 FROM partman.partman_audit_step s
    JOIN partman.partman_audit a ON a.audit_id = s.audit_id
    WHERE a.part_table = 'partman_bgw_audit_test.failing_id'
        AND a.message = 'PARTMAN RUN MAINTENANCE'
        AND s.status = 'CRITICAL'
        AND s.message LIKE '%SQLSTATE: P0001%'
        AND s.message LIKE '%MESSAGE: injected BGW maintenance failure%'
        AND s.message LIKE '%DETAIL: injected BGW detail%'
        AND s.message LIKE '%HINT: injected BGW hint%'
        AND s.message LIKE '%CONTEXT: %fail_maintenance%'
), 'BGW failure audit preserves SQLSTATE, message, detail, hint, and context');

SELECT ok(
    to_regclass('partman_bgw_audit_test.failing_id_p200') IS NULL
    AND to_regclass('partman_bgw_audit_test.failing_id_p300') IS NULL
    AND to_regclass('partman_bgw_audit_test.failing_id_p400') IS NULL
    AND to_regclass('partman_bgw_audit_test.failing_id_p500') IS NULL
    AND (SELECT maintenance_last_run FROM partman.part_config
        WHERE parent_table = 'partman_bgw_audit_test.failing_id') IS NULL,
    'BGW rolls back every change made by the failed partition set'
);

DROP TRIGGER partman_bgw_audit_failure ON partman.part_config;
DELETE FROM partman.partman_audit_step
WHERE audit_id IN (SELECT audit_id FROM partman.partman_audit
    WHERE part_table = 'partman_bgw_audit_test.failing_id');
DELETE FROM partman.partman_audit
WHERE part_table = 'partman_bgw_audit_test.failing_id';
DELETE FROM partman.part_config
WHERE parent_table = 'partman_bgw_audit_test.failing_id';
DROP SCHEMA partman_bgw_audit_test CASCADE;

SELECT * FROM finish();
