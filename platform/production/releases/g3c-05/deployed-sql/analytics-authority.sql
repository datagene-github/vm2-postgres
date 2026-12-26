
DO $$ BEGIN IF current_database()<>'datagene_prod' OR current_user<>'postgres'
 OR to_regclass('public.workspace_bronze_provisioning_authorisations') IS NOT NULL
 OR EXISTS(SELECT 1 FROM pg_foreign_server WHERE srvname='datagene_platform_authority_prod')
 THEN RAISE EXCEPTION 'Unexpected analytics baseline'; END IF; END $$;
CREATE EXTENSION IF NOT EXISTS postgres_fdw;
CREATE TABLE public.workspace_bronze_provisioning_authorisations (
 workspace_id uuid PRIMARY KEY,
 bronze_schema text NOT NULL UNIQUE CHECK (bronze_schema ~ '^[a-z][a-z0-9_]*_bronze$' AND octet_length(bronze_schema)<=63 AND bronze_schema !~ '^pg_'),
 enabled boolean NOT NULL DEFAULT true,
 approval_reference text NOT NULL,
 approved_at timestamptz NOT NULL DEFAULT now()
);
REVOKE ALL ON public.workspace_bronze_provisioning_authorisations FROM PUBLIC;
CREATE SERVER datagene_platform_authority_prod FOREIGN DATA WRAPPER postgres_fdw OPTIONS (host '127.0.0.1', port '5432', dbname 'datagene_platform_prod');
REVOKE ALL ON FOREIGN SERVER datagene_platform_authority_prod FROM PUBLIC;
-- Production FDW user mapping deferred until dedicated login commissioning.
CREATE FOREIGN TABLE public.platform_authorised_bronze_mappings(workspace_id uuid, analytics_database text, bronze_schema text)
 SERVER datagene_platform_authority_prod OPTIONS (schema_name 'public', table_name 'authorised_workspace_bronze_mappings');
REVOKE ALL ON public.platform_authorised_bronze_mappings FROM PUBLIC;
CREATE OR REPLACE FUNCTION public.ensure_workspace_bronze_schema_internal(p_workspace_id uuid, p_schema text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
DECLARE
    expected_marker text;
    existing_marker text;
    namespace_oid oid;
    namespace_owner text;
    outcome text;
BEGIN
    IF current_database() <> 'datagene_prod' THEN
        RAISE EXCEPTION 'Incorrect Analytics database';
    END IF;

    IF p_workspace_id IS NULL
       OR p_schema IS NULL
       OR p_schema !~ '^[a-z][a-z0-9_]*_bronze$'
       OR octet_length(p_schema) > 63
       OR p_schema ~ '^pg_'
    THEN
        RAISE EXCEPTION 'Invalid workspace schema request';
    END IF;

    PERFORM pg_advisory_xact_lock(61409, 4702);

    expected_marker :=
        'datagene-managed-bronze:'
        || p_workspace_id::text;

    SELECT
        n.oid,
        pg_get_userbyid(n.nspowner),
        obj_description(n.oid, 'pg_namespace')
    INTO
        namespace_oid,
        namespace_owner,
        existing_marker
    FROM pg_namespace n
    WHERE n.nspname = p_schema;

    IF NOT FOUND THEN
        EXECUTE format(
            'CREATE SCHEMA %I AUTHORIZATION postgres',
            p_schema
        );

        EXECUTE format(
            'REVOKE ALL ON SCHEMA %I FROM PUBLIC',
            p_schema
        );

        EXECUTE format(
            'COMMENT ON SCHEMA %I IS %L',
            p_schema,
            expected_marker
        );

        outcome := 'created';

    ELSE
        IF existing_marker IS DISTINCT FROM expected_marker THEN
            RAISE EXCEPTION
                'Existing schema has no matching workspace provenance';
        END IF;

        IF namespace_owner IS DISTINCT FROM 'postgres' THEN
            RAISE EXCEPTION 'Unexpected existing schema owner';
        END IF;

        outcome := 'already_exists';
    END IF;

    SELECT
        n.oid,
        pg_get_userbyid(n.nspowner),
        obj_description(n.oid, 'pg_namespace')
    INTO
        namespace_oid,
        namespace_owner,
        existing_marker
    FROM pg_namespace n
    WHERE n.nspname = p_schema;

    IF namespace_oid IS NULL
       OR namespace_owner IS DISTINCT FROM 'postgres'
       OR existing_marker IS DISTINCT FROM expected_marker
    THEN
        RAISE EXCEPTION 'Schema provenance verification failed';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM pg_namespace n
        CROSS JOIN LATERAL aclexplode(
            COALESCE(
                n.nspacl,
                acldefault('n', n.nspowner)
            )
        ) a
        WHERE n.oid = namespace_oid
          AND a.grantee <> n.nspowner
    ) THEN
        RAISE EXCEPTION 'Unexpected non-owner schema privileges';
    END IF;

    RETURN outcome;
END;
$function$;

CREATE OR REPLACE FUNCTION public.ensure_workspace_bronze_schema(p_workspace_id uuid, p_schema text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
BEGIN
    IF current_database() <> 'datagene_prod'
       OR p_workspace_id IS NULL
       OR p_schema IS NULL
       OR p_schema = 'zy_bishopsstortford_bronze'
    THEN
        RAISE EXCEPTION 'Invalid provisioning request';
    END IF;

    PERFORM pg_advisory_xact_lock(61409, 4702);

    IF NOT EXISTS (
        SELECT 1
        FROM public.platform_authorised_bronze_mappings
        WHERE workspace_id = p_workspace_id
          AND bronze_schema = p_schema
          AND analytics_database = 'datagene_prod'
    ) THEN
        RAISE EXCEPTION
            'Authoritative Platform mapping not found';
    END IF;

    INSERT INTO
        public.workspace_bronze_provisioning_authorisations
        (
            workspace_id,
            bronze_schema,
            approval_reference
        )
    VALUES
        (
            p_workspace_id,
            p_schema,
            'G3C-02H-2: validated Platform mapping'
        )
    ON CONFLICT (workspace_id) DO NOTHING;

    PERFORM 1
    FROM public.workspace_bronze_provisioning_authorisations
    WHERE workspace_id = p_workspace_id
      AND bronze_schema = p_schema
      AND enabled
    FOR SHARE;

    IF NOT FOUND THEN
        RAISE EXCEPTION
            'Workspace authorisation disabled or conflicting';
    END IF;

    RETURN public.ensure_workspace_bronze_schema_internal(
        p_workspace_id,
        p_schema
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.ensure_workspace_bronze_schema_internal(uuid,text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.ensure_workspace_bronze_schema(uuid,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.ensure_workspace_bronze_schema(uuid,text) TO datagene_storage_provision_prod;
DO $$ BEGIN IF has_function_privilege('datagene_platform_prod_user','public.ensure_workspace_bronze_schema(uuid,text)','EXECUTE')
 OR has_function_privilege('datagene_storage_provision_prod','public.ensure_workspace_bronze_schema_internal(uuid,text)','EXECUTE')
 OR has_table_privilege('datagene_storage_provision_prod','public.workspace_bronze_provisioning_authorisations','INSERT')
 OR NOT has_function_privilege('datagene_storage_provision_prod','public.ensure_workspace_bronze_schema(uuid,text)','EXECUTE')
 THEN RAISE EXCEPTION 'Invalid provisioning privilege boundary'; END IF; END $$;
