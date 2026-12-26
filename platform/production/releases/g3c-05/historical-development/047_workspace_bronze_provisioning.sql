BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';

DO $guard$
BEGIN
    IF current_database() <> 'datagene_platform_dev'
       OR current_user <> 'postgres'
    THEN
        RAISE EXCEPTION 'Incorrect Platform database target';
    END IF;

    IF NOT pg_try_advisory_xact_lock(61409, 47) THEN
        RAISE EXCEPTION 'Migration 047 lock unavailable';
    END IF;
END;
$guard$;

CREATE ROLE datagene_storage_provision_dev
    NOLOGIN
    NOSUPERUSER
    NOCREATEDB
    NOCREATEROLE
    NOREPLICATION
    NOBYPASSRLS
    INHERIT;

GRANT datagene_storage_register_dev
TO datagene_storage_provision_dev;

CREATE FUNCTION public.record_workspace_bronze_reconciliation(
    p_workspace_id uuid,
    p_bronze_schema text,
    p_status text
)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $function$
DECLARE
    affected integer;
BEGIN
    IF current_database() <> 'datagene_platform_dev' THEN
        RAISE EXCEPTION 'Incorrect reconciliation database';
    END IF;

    IF p_status IS NULL
       OR p_status NOT IN ('ready', 'failed')
    THEN
        RAISE EXCEPTION 'Invalid reconciliation status';
    END IF;

    PERFORM pg_advisory_xact_lock(61409, 4601);

    UPDATE public.workspace_bronze_schema_registry
    SET provisioning_status = p_status,
        last_reconciled_at = clock_timestamp()
    WHERE workspace_id = p_workspace_id
      AND analytics_database = 'datagene_dev'
      AND bronze_schema = p_bronze_schema;

    GET DIAGNOSTICS affected = ROW_COUNT;

    IF affected <> 1 THEN
        RAISE EXCEPTION 'Authoritative mapping not found';
    END IF;

    RETURN p_status;
END;
$function$;

COMMENT ON FUNCTION
    public.record_workspace_bronze_reconciliation(uuid,text,text)
IS 'Records the trusted provisioning process reconciliation
    result. Cross-database schema validation is performed
    before this function is invoked.';

REVOKE ALL ON FUNCTION
    public.record_workspace_bronze_reconciliation(uuid,text,text)
FROM PUBLIC,
     datagene_platform_dev_user,
     datagene_storage_discovery_dev,
     datagene_storage_register_dev;

GRANT EXECUTE ON FUNCTION
    public.record_workspace_bronze_reconciliation(uuid,text,text)
TO datagene_storage_provision_dev;

COMMIT;
