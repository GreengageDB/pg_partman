CREATE FUNCTION @extschema@.partman_fail_audit(
    p_audit_id bigint
    , p_step_id bigint DEFAULT NULL
    , p_message text DEFAULT NULL
    , p_from_exception boolean DEFAULT false
)
    RETURNS void
    LANGUAGE plpgsql
    SET search_path = @extschema@, pg_catalog, pg_temp
    AS $$
BEGIN

IF p_from_exception THEN
    RAISE WARNING '%', p_message;
ELSE
    PERFORM pg_catalog.pg_advisory_xact_lock(hashtext('pg_partman audit'));
    IF p_step_id IS NOT NULL THEN
        PERFORM @extschema@.partman_update_audit_step(p_step_id, 'CRITICAL', p_message);
    END IF;

    UPDATE @extschema@.partman_audit
    SET status = 'FAILED'
        , end_time = clock_timestamp()
    WHERE audit_id = p_audit_id;
END IF;

END
$$;
