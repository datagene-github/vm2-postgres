BEGIN;


SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';

DO $guard$
BEGIN
    IF current_database() <> 'datagene_platform_dev'
       OR current_user <> 'postgres'
    THEN
        RAISE EXCEPTION 'Incorrect Development target';
    END IF;

    IF current_setting('server_encoding') <> 'UTF8' THEN
        RAISE EXCEPTION 'UTF8 database required';
    END IF;

    PERFORM pg_advisory_xact_lock(61409, 4601);
END;
$guard$;

CREATE FUNCTION public.canonical_workspace_bronze_name(
    p_slug text,
    p_workspace_id uuid
)
RETURNS text
LANGUAGE plpgsql
IMMUTABLE
SET search_path = pg_catalog
AS $function$
DECLARE
    normalised text;
    candidate text;
    stable_suffix text;
    max_prefix integer;
BEGIN
    IF p_workspace_id IS NULL
       OR p_slug IS NULL
       OR p_slug ~ '^[[:space:]]*$'
    THEN
        RAISE EXCEPTION 'Invalid workspace identity';
    END IF;

    SELECT lower(
        COALESCE(
            string_agg(ch, '' ORDER BY position),
            ''
        ) COLLATE "C"
    )
    INTO normalised
    FROM regexp_split_to_table(
        normalize(p_slug, NFKD),
        ''
    ) WITH ORDINALITY AS chars(ch, position)
    WHERE ascii(NULLIF(ch, '')) BETWEEN 1 AND 127;

    normalised := trim(
        BOTH '_' FROM regexp_replace(
            normalised COLLATE "C",
            '[^a-z0-9]+',
            '_',
            'g'
        )
    );

    IF normalised = '' THEN
        normalised := 'workspace';
    END IF;

    IF normalised !~ '^[a-z]'
       OR left(normalised, 3) = 'pg_'
    THEN
        normalised := 'ws_' || normalised;
    END IF;

    candidate := normalised || '_bronze';

    IF octet_length(candidate) > 63 THEN

        stable_suffix :=
            '_'
            || left(
                replace(p_workspace_id::text, '-', ''),
                12
            )
            || '_bronze';

        max_prefix := 63 - length(stable_suffix);

        candidate :=
            rtrim(
                left(normalised, max_prefix),
                '_'
            )
            || stable_suffix;

    END IF;

    IF candidate !~ '^[a-z][a-z0-9_]*_bronze$'
       OR octet_length(candidate) > 63
       OR left(candidate, 3) = 'pg_'
    THEN
        RAISE EXCEPTION 'Invalid canonical schema name';
    END IF;

    RETURN candidate;
END;
$function$;

REVOKE ALL ON FUNCTION
    public.canonical_workspace_bronze_name(text,uuid)
FROM PUBLIC;

CREATE FUNCTION public.enforce_canonical_bronze_mapping()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $function$
DECLARE
    workspace_slug text;
    expected_schema text;
BEGIN
    IF current_database() <> 'datagene_platform_dev' THEN
        RAISE EXCEPTION 'Incorrect Platform target';
    END IF;

    IF TG_OP = 'UPDATE' THEN

        IF NEW.workspace_id IS DISTINCT FROM OLD.workspace_id
           OR NEW.analytics_database IS DISTINCT FROM
                OLD.analytics_database
           OR NEW.bronze_schema IS DISTINCT FROM OLD.bronze_schema
        THEN
            RAISE EXCEPTION 'Existing mapping is immutable';
        END IF;

        RETURN NEW;

    END IF;

    IF NEW.analytics_database <> 'datagene_dev' THEN
        RAISE EXCEPTION 'Incorrect Analytics target';
    END IF;

    IF NEW.bronze_schema = 'zy_bishopsstortford_bronze' THEN
        RAISE EXCEPTION 'Historical Zipyard schema excluded';
    END IF;

    SELECT slug
    INTO workspace_slug
    FROM public.tenants
    WHERE id = NEW.workspace_id
      AND status = 'active';

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Active workspace not found';
    END IF;

    expected_schema :=
        public.canonical_workspace_bronze_name(
            workspace_slug,
            NEW.workspace_id
        );

    IF NEW.bronze_schema IS DISTINCT FROM expected_schema THEN

        IF NOT EXISTS (
            SELECT 1
            FROM public.workspace_bronze_legacy_reviews
            WHERE workspace_id = NEW.workspace_id
              AND bronze_schema = NEW.bronze_schema
              AND approved_at IS NOT NULL
              AND approved_by IS NOT NULL
              AND approval_reference IS NOT NULL
        ) THEN
            RAISE EXCEPTION 'Non-canonical Bronze mapping';
        END IF;

    END IF;

    RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION
    public.enforce_canonical_bronze_mapping()
FROM PUBLIC;

CREATE TRIGGER trg_enforce_canonical_bronze_mapping
BEFORE INSERT OR UPDATE
ON public.workspace_bronze_schema_registry
FOR EACH ROW
EXECUTE FUNCTION
    public.enforce_canonical_bronze_mapping();




SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';

DO $guard$
BEGIN
    IF current_database() <> 'datagene_platform_dev'
       OR session_user <> 'postgres'
    THEN
        RAISE EXCEPTION 'Incorrect Platform target';
    END IF;

    PERFORM pg_advisory_xact_lock(61409, 4601);
END;
$guard$;

CREATE FUNCTION public.workspace_has_eligible_source(
    p_workspace_id uuid
)
RETURNS boolean
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog
AS $function$
DECLARE
    registry record;
    eligible boolean;
    found_eligible boolean := false;
BEGIN
    IF current_database() <> 'datagene_platform_dev'
       OR p_workspace_id IS NULL
    THEN
        RETURN false;
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM public.tenants
        WHERE id = p_workspace_id
          AND status = 'active'
    ) THEN
        RETURN false;
    END IF;

    FOR registry IN
        SELECT registry_schema_name,
               registry_view_name
        FROM public.source_registry_catalogue
        WHERE enabled
        ORDER BY execution_order, source_type
    LOOP
        IF NOT EXISTS (
            SELECT 1
            FROM pg_class c
            JOIN pg_namespace n
              ON n.oid = c.relnamespace
            JOIN pg_attribute a
              ON a.attrelid = c.oid
            WHERE n.nspname =
                  registry.registry_schema_name
              AND c.relname =
                  registry.registry_view_name
              AND c.relkind = 'v'
              AND a.attname = 'workspace_id'
              AND a.atttypid = 'uuid'::regtype
              AND a.attnum > 0
              AND NOT a.attisdropped
        ) THEN
            RAISE EXCEPTION
                'Invalid source discovery view contract';
        END IF;

        EXECUTE format(
            'SELECT EXISTS (
                SELECT 1 FROM %I.%I
                WHERE workspace_id = $1
            )',
            registry.registry_schema_name,
            registry.registry_view_name
        )
        INTO eligible
        USING p_workspace_id;

        IF eligible THEN
            found_eligible := true;
        END IF;
    END LOOP;

    RETURN found_eligible;
END;
$function$;

REVOKE ALL ON FUNCTION
    public.workspace_has_eligible_source(uuid)
FROM PUBLIC;

CREATE VIEW public.authorised_workspace_bronze_mappings
WITH (security_barrier = true)
AS
SELECT
    b.workspace_id,
    b.analytics_database,
    b.bronze_schema
FROM public.workspace_bronze_schema_registry b
JOIN public.tenants t
  ON t.id = b.workspace_id
WHERE t.status = 'active'
  AND b.analytics_database = 'datagene_dev'
  AND b.bronze_schema <> 'zy_bishopsstortford_bronze'
  AND NOT EXISTS (
      SELECT 1
      FROM public.workspace_bronze_legacy_reviews r
      WHERE r.workspace_id = b.workspace_id
  )
  AND public.workspace_has_eligible_source(
      b.workspace_id
  );

REVOKE ALL ON
    public.authorised_workspace_bronze_mappings
FROM PUBLIC,
     datagene_platform_dev_user,
     datagene_storage_discovery_dev,
     datagene_storage_register_dev,
     datagene_storage_provision_dev;



DO $verify_existing$
BEGIN
    IF EXISTS (
        SELECT 1
        FROM public.workspace_bronze_schema_registry b
        JOIN public.tenants t ON t.id = b.workspace_id
        WHERE b.bronze_schema IS DISTINCT FROM
            public.canonical_workspace_bronze_name(
                t.slug, t.id
            )
    ) THEN
        RAISE EXCEPTION
            'Existing canonical mapping validation failed';
    END IF;
END;
$verify_existing$;

CREATE ROLE datagene_storage_runtime_dev
    NOLOGIN NOINHERIT
    NOSUPERUSER NOCREATEDB NOCREATEROLE
    NOREPLICATION NOBYPASSRLS;

CREATE ROLE datagene_storage_authority_dev
    NOLOGIN NOINHERIT
    NOSUPERUSER NOCREATEDB NOCREATEROLE
    NOREPLICATION NOBYPASSRLS;

GRANT datagene_storage_discovery_dev,
      datagene_storage_register_dev,
      datagene_storage_provision_dev
TO datagene_storage_runtime_dev;

GRANT CONNECT ON DATABASE datagene_platform_dev
TO datagene_storage_runtime_dev,
   datagene_storage_authority_dev;

GRANT CONNECT ON DATABASE datagene_dev
TO datagene_storage_runtime_dev;

GRANT USAGE ON SCHEMA public
TO datagene_storage_authority_dev;

GRANT SELECT ON
    public.authorised_workspace_bronze_mappings
TO datagene_storage_authority_dev;

GRANT EXECUTE ON FUNCTION
    public.workspace_has_eligible_source(uuid)
TO datagene_storage_authority_dev;

CREATE OR REPLACE FUNCTION
public.record_workspace_bronze_reconciliation(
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
    final_status text;
BEGIN
    IF current_database() <> 'datagene_platform_dev'
       OR p_status IS NULL
       OR p_status NOT IN ('ready', 'failed')
    THEN
        RAISE EXCEPTION 'Invalid reconciliation request';
    END IF;

    PERFORM pg_advisory_xact_lock(61409, 4601);

    UPDATE public.workspace_bronze_schema_registry
    SET provisioning_status =
        CASE
            WHEN provisioning_status = 'ready'
             AND p_status = 'failed'
            THEN 'ready'
            ELSE p_status
        END,
        last_reconciled_at =
        CASE
            WHEN provisioning_status = 'ready'
             AND p_status = 'failed'
            THEN last_reconciled_at
            ELSE clock_timestamp()
        END
    WHERE workspace_id = p_workspace_id
      AND analytics_database = 'datagene_dev'
      AND bronze_schema = p_bronze_schema
    RETURNING provisioning_status INTO final_status;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Authoritative mapping not found';
    END IF;

    RETURN final_status;
END;
$function$;

REVOKE ALL ON FUNCTION
    public.record_workspace_bronze_reconciliation(
        uuid,text,text
    )
FROM PUBLIC,
     datagene_platform_dev_user,
     datagene_storage_discovery_dev,
     datagene_storage_register_dev;

GRANT EXECUTE ON FUNCTION
    public.record_workspace_bronze_reconciliation(
        uuid,text,text
    )
TO datagene_storage_provision_dev;

COMMIT;
