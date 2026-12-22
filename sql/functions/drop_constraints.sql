CREATE FUNCTION @extschema@.drop_constraints(p_parent_table text, p_child_table text, p_debug boolean DEFAULT false) RETURNS void
    LANGUAGE plpgsql
    SET search_path = @extschema@, pg_catalog, pg_temp
    AS $$
DECLARE

ex_context                      text;
ex_detail                       text;
ex_hint                         text;
ex_message                      text;
v_child_schemaname              text;
v_child_tablename               text;
v_col                           text;
v_constraint_cols               text[];
v_existing_constraint_name      text;
v_exists                        boolean := FALSE;
v_job_id                        bigint;
v_jobmon                        boolean;
v_sql                           text;
v_step_id                       bigint;

BEGIN
/*
 * Drop constraints managed by pg_partman
 */

SELECT constraint_cols
    , jobmon
INTO v_constraint_cols
    , v_jobmon
FROM @extschema@.part_config
WHERE parent_table = p_parent_table;

IF v_constraint_cols IS NULL THEN
    RAISE EXCEPTION 'Given parent table (%) not set up for constraint management (constraint_cols is NULL)', p_parent_table;
END IF;

SELECT schemaname, tablename INTO v_child_schemaname, v_child_tablename
FROM pg_catalog.pg_tables
WHERE schemaname = split_part(p_child_table, '.', 1)::name
AND tablename = split_part(p_child_table, '.', 2)::name;
IF v_child_tablename IS NULL THEN
    RAISE EXCEPTION 'Unable to find given child table in system catalogs: %', p_child_table;
END IF;

IF v_jobmon THEN
    v_job_id := @extschema@.partman_add_audit(format('PARTMAN DROP CONSTRAINT: %s', p_parent_table), p_parent_table);
    v_step_id := @extschema@.partman_add_audit_step(v_job_id, 'Entering constraint drop loop');
    PERFORM @extschema@.partman_update_audit_step(v_step_id, 'OK', 'Done');
END IF;


FOREACH v_col IN ARRAY v_constraint_cols
LOOP
    SELECT con.conname
    INTO v_existing_constraint_name
    FROM pg_catalog.pg_constraint con
    JOIN pg_class c ON c.oid = con.conrelid
    JOIN pg_catalog.pg_namespace n ON c.relnamespace = n.oid
    JOIN pg_catalog.pg_attribute a ON con.conrelid = a.attrelid
    WHERE c.relname = v_child_tablename
        AND n.nspname = v_child_schemaname
        AND con.conname LIKE 'partmanconstr_%'
        AND con.contype = 'c'
        AND a.attname = v_col
        AND ARRAY[a.attnum] OPERATOR(pg_catalog.<@) con.conkey
        AND a.attisdropped = false;

    IF v_existing_constraint_name IS NOT NULL THEN
        v_exists := TRUE;
        IF v_jobmon THEN
            v_step_id := @extschema@.partman_add_audit_step(v_job_id, format('Dropping constraint on column: %s', v_col));
        END IF;
        v_sql := format('ALTER TABLE %I.%I DROP CONSTRAINT %I', v_child_schemaname, v_child_tablename, v_existing_constraint_name);
        IF p_debug THEN
            RAISE NOTICE 'Constraint drop query: %', v_sql;
        END IF;
        EXECUTE v_sql;
        IF v_jobmon THEN
            PERFORM @extschema@.partman_update_audit_step(v_step_id, 'OK', format('Drop constraint query: %s', v_sql));
        END IF;
    END IF;

END LOOP;

IF v_jobmon AND v_exists IS FALSE THEN
    v_step_id := @extschema@.partman_add_audit_step(v_job_id, format('No constraints found to drop on child table: %s', p_child_table));
    PERFORM @extschema@.partman_update_audit_step(v_step_id, 'OK', 'Done');
END IF;

IF v_jobmon THEN
    PERFORM @extschema@.partman_close_audit(v_job_id);
END IF;

EXCEPTION
    WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS ex_message = MESSAGE_TEXT,
                                ex_context = PG_EXCEPTION_CONTEXT,
                                ex_detail = PG_EXCEPTION_DETAIL,
                                ex_hint = PG_EXCEPTION_HINT;
        IF v_jobmon THEN
            IF v_job_id IS NULL THEN
                v_job_id := @extschema@.partman_add_audit(format('PARTMAN DROP CONSTRAINT: %s', p_parent_table), p_parent_table);
                v_step_id := @extschema@.partman_add_audit_step(v_job_id, 'EXCEPTION before job logging started');
            ELSIF v_step_id IS NULL THEN
                v_step_id := @extschema@.partman_add_audit_step(v_job_id, 'EXCEPTION before first step logged');
            END IF;
            PERFORM @extschema@.partman_fail_audit(v_job_id, v_step_id, p_message => 'ERROR: '||coalesce(ex_message, 'unknown'), p_from_exception => true);
        END IF;
        RAISE EXCEPTION '%
CONTEXT: %
DETAIL: %
HINT: %', ex_message, ex_context, ex_detail, ex_hint;
END
$$;
