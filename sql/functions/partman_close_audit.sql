CREATE FUNCTION @extschema@.partman_close_audit(p_audit_id bigint)
    RETURNS void
    LANGUAGE plpgsql
    SET search_path = @extschema@, pg_catalog, pg_temp
    AS $$
BEGIN
    PERFORM pg_catalog.pg_advisory_xact_lock(hashtext('pg_partman audit'));
    UPDATE @extschema@.partman_audit
    SET status = 'OK'
        , end_time = clock_timestamp()
    WHERE audit_id = p_audit_id;
END
$$;
