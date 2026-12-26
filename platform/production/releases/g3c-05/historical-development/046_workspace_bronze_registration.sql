BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';

DO $guard$
BEGIN
    IF current_database() <> 'datagene_platform_dev'
       OR current_user <> 'postgres'
    THEN
        RAISE EXCEPTION 'Incorrect Development migration target';
    END IF;

    IF NOT pg_try_advisory_xact_lock(61409, 46) THEN
        RAISE EXCEPTION 'Migration 046 lock unavailable';
    END IF;
END;
$guard$;

CREATE ROLE datagene_storage_discovery_dev
    NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE
    NOREPLICATION NOBYPASSRLS INHERIT;

CREATE ROLE datagene_storage_register_dev
    NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE
    NOREPLICATION NOBYPASSRLS INHERIT;

GRANT datagene_storage_discovery_dev
TO datagene_storage_register_dev;

CREATE TABLE public.workspace_bronze_legacy_reviews (
    workspace_id uuid PRIMARY KEY
        REFERENCES public.tenants(id) ON DELETE RESTRICT,

    bronze_schema text NOT NULL UNIQUE,

    approval_reference text,

    approved_by text,

    approved_at timestamptz,

    CONSTRAINT chk_legacy_bronze_name CHECK (
        bronze_schema ~ '^[a-z][a-z0-9_]*_bronze$'
        AND octet_length(bronze_schema) <= 63
        AND bronze_schema !~ '^pg_'
    ),

    CONSTRAINT chk_legacy_approval_complete CHECK (
        (
            approval_reference IS NULL
            AND approved_by IS NULL
            AND approved_at IS NULL
        )
        OR
        (
            approval_reference IS NOT NULL
            AND length(trim(approval_reference)) > 0
            AND approved_by IS NOT NULL
            AND length(trim(approved_by)) > 0
            AND approved_at IS NOT NULL
        )
    )
);

COMMENT ON TABLE public.workspace_bronze_legacy_reviews
IS 'Administrative approval controls for exceptional legacy
    Bronze schema adoption. Not required for new workspaces.';

INSERT INTO public.workspace_bronze_legacy_reviews (
    workspace_id,
    bronze_schema
)
VALUES (
    '1d36f3ed-06b3-4153-9455-6213b72bacb6',
    'zy_bishopsstortford_bronze'
);

REVOKE ALL
ON TABLE public.workspace_bronze_legacy_reviews
FROM PUBLIC, datagene_platform_dev_user;

GRANT USAGE ON SCHEMA public
TO datagene_storage_discovery_dev;

GRANT SELECT
ON TABLE public.source_registry_catalogue,
         public.workspace_bronze_schema_registry,
         public.workspace_bronze_legacy_reviews
TO datagene_storage_discovery_dev;

GRANT SELECT (id, name, slug, status)
ON TABLE public.tenants
TO datagene_storage_discovery_dev;

GRANT SELECT (workspace_id)
ON TABLE public.eligible_flat_file_sources,
         public.eligible_api_analytics_sources
TO datagene_storage_discovery_dev;

CREATE FUNCTION public.register_workspace_bronze_mapping(
    p_request jsonb
)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $function$
DECLARE
    wid uuid;
    requested_schema text;
    expected_slug text;
    actual_slug text;
    actual_status text;
    expected_sources text[];
    actual_sources text[] := ARRAY[]::text[];
    existing_schema text;
    registry record;
    is_eligible boolean;
    legacy public.workspace_bronze_legacy_reviews%ROWTYPE;
    has_legacy boolean;
BEGIN
    IF current_database() <> 'datagene_platform_dev' THEN
        RAISE EXCEPTION 'Incorrect registration database';
    END IF;

    PERFORM pg_advisory_xact_lock(61409, 4601);

    wid := (p_request->>'workspace_id')::uuid;
    requested_schema := p_request->>'bronze_schema';
    expected_slug := p_request->>'workspace_slug';

    IF wid IS NULL
       OR requested_schema IS NULL
       OR expected_slug IS NULL
    THEN
        RAISE EXCEPTION 'Incomplete registration request';
    END IF;

    IF requested_schema !~ '^[a-z][a-z0-9_]*_bronze$'
       OR octet_length(requested_schema) > 63
       OR requested_schema ~ '^pg_'
    THEN
        RAISE EXCEPTION 'Invalid requested Bronze schema';
    END IF;

    SELECT slug, status
    INTO actual_slug, actual_status
    FROM public.tenants
    WHERE id = wid
    FOR SHARE;

    IF NOT FOUND
       OR actual_status IS DISTINCT FROM 'active'
       OR actual_slug IS DISTINCT FROM expected_slug
    THEN
        RAISE EXCEPTION 'Workspace identity or eligibility changed';
    END IF;

    expected_sources := ARRAY(
        SELECT DISTINCT value
        FROM jsonb_array_elements_text(
            p_request->'source_types'
        ) AS s(value)
        ORDER BY value
    );

    FOR registry IN
        SELECT
            source_type,
            registry_schema_name,
            registry_view_name
        FROM public.source_registry_catalogue
        WHERE enabled
        ORDER BY source_type
    LOOP
        IF NOT EXISTS (
            SELECT 1
            FROM pg_catalog.pg_class c
            JOIN pg_catalog.pg_namespace n
                ON n.oid = c.relnamespace
            JOIN pg_catalog.pg_attribute a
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
            RAISE EXCEPTION 'Invalid discovery view contract';
        END IF;

        EXECUTE format(
            'SELECT EXISTS (
                SELECT 1 FROM %I.%I
                WHERE workspace_id = $1
            )',
            registry.registry_schema_name,
            registry.registry_view_name
        )
        INTO is_eligible
        USING wid;

        IF is_eligible THEN
            actual_sources := array_append(
                actual_sources,
                registry.source_type
            );
        END IF;
    END LOOP;

    IF cardinality(actual_sources) = 0
       OR actual_sources IS DISTINCT FROM expected_sources
    THEN
        RAISE EXCEPTION 'Source eligibility changed';
    END IF;

    SELECT *
    INTO legacy
    FROM public.workspace_bronze_legacy_reviews
    WHERE workspace_id = wid
    FOR SHARE;

    has_legacy := FOUND;

    IF has_legacy THEN
        IF legacy.approved_at IS NULL THEN
            RAISE EXCEPTION 'Legacy schema approval required';
        END IF;

        IF requested_schema IS DISTINCT FROM legacy.bronze_schema
           OR legacy.approval_reference IS DISTINCT FROM
               (p_request->>'approval_reference')
        THEN
            RAISE EXCEPTION 'Legacy adoption approval mismatch';
        END IF;
    END IF;

    IF EXISTS (
        SELECT 1
        FROM public.workspace_bronze_legacy_reviews
        WHERE bronze_schema = requested_schema
        AND workspace_id <> wid
    ) THEN
        RAISE EXCEPTION 'Schema reserved for another legacy workspace';
    END IF;

    SELECT bronze_schema
    INTO existing_schema
    FROM public.workspace_bronze_schema_registry
    WHERE workspace_id = wid;

    IF FOUND THEN
        IF existing_schema = requested_schema THEN
            RETURN 'already_registered';
        END IF;

        RAISE EXCEPTION 'Existing workspace mapping cannot be reassigned';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM public.workspace_bronze_schema_registry
        WHERE analytics_database = 'datagene_dev'
        AND bronze_schema = requested_schema
        AND workspace_id <> wid
    ) THEN
        RAISE EXCEPTION 'Schema assigned to another workspace';
    END IF;

    INSERT INTO public.workspace_bronze_schema_registry (
        workspace_id,
        analytics_database,
        bronze_schema
    )
    VALUES (
        wid,
        'datagene_dev',
        requested_schema
    );

    RETURN 'registered';
END;
$function$;

REVOKE ALL
ON FUNCTION public.register_workspace_bronze_mapping(jsonb)
FROM PUBLIC,
     datagene_platform_dev_user,
     datagene_storage_discovery_dev;

GRANT EXECUTE
ON FUNCTION public.register_workspace_bronze_mapping(jsonb)
TO datagene_storage_register_dev;

COMMIT;
