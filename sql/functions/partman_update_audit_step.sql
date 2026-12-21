CREATE FUNCTION @extschema@.partman_update_audit_step(
    p_step_id bigint
    , p_status text
    , p_message text
)
    RETURNS void
    LANGUAGE plpgsql
    SET search_path = @extschema@, pg_catalog, pg_temp
    AS $$
BEGIN
    PERFORM pg_catalog.pg_advisory_xact_lock(hashtext('pg_partman audit'));
    UPDATE @extschema@.partman_audit_step
    SET message = p_message
        , status = p_status
        , step_time = clock_timestamp()
    WHERE step_id = p_step_id;
END
$$;
