CREATE FUNCTION @extschema@.stop_sub_partition(p_parent_table text, p_jobmon boolean DEFAULT true) RETURNS boolean
    LANGUAGE plpgsql
    SET search_path = @extschema@, pg_catalog, pg_temp
    AS $$
DECLARE

v_job_id            bigint;
v_step_id           bigint;

BEGIN
/*
 * Stop a given parent table from causing its children to be subpartitioned
 */

IF p_jobmon THEN
    SELECT @extschema@.partman_add_audit(format('PARTMAN STOP SUBPARTITIONING: %s', p_parent_table), p_parent_table) INTO v_job_id;
    SELECT @extschema@.partman_add_audit_step(v_job_id, 'Stopped subpartitioning for ' || p_parent_table) INTO v_step_id;
END IF;

DELETE FROM @extschema@.part_config_sub WHERE sub_parent = p_parent_table;

IF p_jobmon THEN
    PERFORM @extschema@.partman_update_audit_step(v_step_id, 'OK', 'Done');
    PERFORM @extschema@.partman_close_audit(v_job_id);
END IF;

RETURN true;

END
$$;
