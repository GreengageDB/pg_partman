CREATE FUNCTION @extschema@.partman_add_audit_step(
    p_audit_id bigint
    , p_message text
)
    RETURNS bigint
    LANGUAGE plpgsql
    SET search_path = @extschema@, pg_catalog, pg_temp
    AS $$
DECLARE
    v_step_id bigint;
BEGIN
    PERFORM pg_catalog.pg_advisory_xact_lock(hashtext('pg_partman audit'));
    INSERT INTO @extschema@.partman_audit_step (audit_id, message, status, step_time)
    VALUES (p_audit_id, p_message, 'PENDING', clock_timestamp())
    RETURNING step_id INTO v_step_id;
    RETURN v_step_id;
END
$$;
