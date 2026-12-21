CREATE FUNCTION @extschema@.partman_add_audit(
    p_message text
    , p_part_table text DEFAULT NULL
)
    RETURNS bigint
    LANGUAGE plpgsql
    SET search_path = @extschema@, pg_catalog, pg_temp
    AS $$
DECLARE
    v_audit_id bigint;
BEGIN
    PERFORM pg_catalog.pg_advisory_xact_lock(hashtext('pg_partman audit'));
    INSERT INTO @extschema@.partman_audit (audit_time, part_table, message, status)
    VALUES (clock_timestamp(), p_part_table, p_message, 'RUNNING')
    RETURNING audit_id INTO v_audit_id;
    RETURN v_audit_id;
END
$$;
