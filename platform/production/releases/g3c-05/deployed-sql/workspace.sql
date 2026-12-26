SET LOCAL search_path TO public;
SET LOCAL lock_timeout='5s';
SET LOCAL statement_timeout='120s';
DO $guard$
BEGIN
 IF current_database()<>'datagene_platform_prod' OR current_user<>'postgres'
 OR pg_is_in_recovery() OR (SELECT count(*) FROM public.schema_migrations)<>17
 OR EXISTS(SELECT 1 FROM public.data_source_registrations)
 OR EXISTS(SELECT 1 FROM public.platform_graph_connections)
 OR to_regclass('public.workspace_bronze_schema_registry') IS NOT NULL
 THEN RAISE EXCEPTION 'Unexpected foundation state'; END IF;
END $guard$;
CREATE TEMP TABLE g3c_existing_tables (
  name text PRIMARY KEY, oid oid NOT NULL, owner oid NOT NULL, acl text,
  row_count bigint NOT NULL, row_digest text NOT NULL
) ON COMMIT DROP;
DO $snapshot$
DECLARE r record; n bigint; h text;
BEGIN
  FOR r IN SELECT c.relname,c.oid,c.relowner,c.relacl::text AS acl
      FROM pg_class c JOIN pg_namespace s ON s.oid=c.relnamespace
      WHERE s.nspname='public' AND c.relkind='r' AND c.relname = ANY(ARRAY['apps','audit_logs','email_verification_tokens','integration_credentials','integration_oauth_transactions','memberships','password_reset_tokens','plan_app_entitlements','plans','platform_smtp_configurations','platform_staff','platform_staff_invites','platform_sync_tracker','raw_customer_reviews','raw_environmental_weather_daily','raw_event_calendar','raw_google_ads_ad_group_daily','raw_google_ads_ad_group_device_daily','raw_google_ads_campaign_daily','raw_google_business_reviews','raw_google_performance_daily','raw_google_reviews','raw_google_search_terms_daily','raw_meta_performance_daily','raw_sales_category_performance_daily','scribe_ai_global_runtime_settings','scribe_generated_drafts','scribe_generation_evidence_items','scribe_generation_learning_events','scribe_generation_logs','scribe_generation_runs','scribe_grounded_chat_messages','scribe_marketing_insights','scribe_post_performance_results','scribe_publish_attempts','scribe_published_posts','scribe_social_accounts','scribe_usage_events','service_desk_attachments','service_desk_categories','service_desk_events','service_desk_messages','service_desk_notification_outbox','service_desk_tickets','sessions','tenant_ai_content_preferences','tenant_ai_runtime_settings','tenant_app_entitlements','tenant_brand_profiles','tenant_connections','tenants','user_invites','users']::text[])
      ORDER BY c.relname LOOP
    EXECUTE format($q$SELECT count(*),md5(coalesce(string_agg(md5(to_jsonb(t)::text),'' ORDER BY md5(to_jsonb(t)::text)),'')) FROM public.%I t$q$,r.relname) INTO n,h;
    INSERT INTO pg_temp.g3c_existing_tables VALUES(r.relname,r.oid,r.relowner,r.acl,n,h);
  END LOOP;
END $snapshot$;

DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM public.schema_migrations WHERE migration_id='028_flat_file_source_registry.sql' AND checksum_sha256='c2ae4cd0e19224c4685e3767dcd91d5c17ea661e162b04e722f48539e232f58b' AND source_commit='6b9d68e54df780c79b3c463d347e4315a67dfdd9' AND target_database='datagene_platform_prod') THEN RAISE EXCEPTION 'Prior foundation ledger mismatch'; END IF; END $$;
DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM public.schema_migrations WHERE migration_id='029_workspace_schema_registry.sql' AND checksum_sha256='12b1175b05847a60078d91706ba2954f0ab46bf4b8e18538ea4880aa8cb98946' AND source_commit='6b9d68e54df780c79b3c463d347e4315a67dfdd9' AND target_database='datagene_platform_prod') THEN RAISE EXCEPTION 'Prior foundation ledger mismatch'; END IF; END $$;
DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM public.schema_migrations WHERE migration_id='030_platform_graph_connections.sql' AND checksum_sha256='155eacdf521400a478db24a6f3f657d73302c577d44f23d26d0d179533af24bb' AND source_commit='6b9d68e54df780c79b3c463d347e4315a67dfdd9' AND target_database='datagene_platform_prod') THEN RAISE EXCEPTION 'Prior foundation ledger mismatch'; END IF; END $$;
DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM public.schema_migrations WHERE migration_id='031_graph_connection_source_relationship.sql' AND checksum_sha256='3a41e12071743d87497efc5f2a923d426e097b2e9e88359652382605d0c02e1a' AND source_commit='6b9d68e54df780c79b3c463d347e4315a67dfdd9' AND target_database='datagene_platform_prod') THEN RAISE EXCEPTION 'Prior foundation ledger mismatch'; END IF; END $$;
DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM public.schema_migrations WHERE migration_id='032_graph_workspace_authorizations.sql' AND checksum_sha256='785bd1adf4e8af6e0395e48a26c5bceb19ed08e70fdece170be128b8e2a45842' AND source_commit='6b9d68e54df780c79b3c463d347e4315a67dfdd9' AND target_database='datagene_platform_prod') THEN RAISE EXCEPTION 'Prior foundation ledger mismatch'; END IF; END $$;
DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM public.schema_migrations WHERE migration_id='033_graph_credential_expiry_audit.sql' AND checksum_sha256='fc167bdcdba5bfc3bdfbac29917f43ca9d6d64aafc58740409c00556714f7b31' AND source_commit='6b9d68e54df780c79b3c463d347e4315a67dfdd9' AND target_database='datagene_platform_prod') THEN RAISE EXCEPTION 'Prior foundation ledger mismatch'; END IF; END $$;
DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM public.schema_migrations WHERE migration_id='034_graph_grant_extraction_guard.sql' AND checksum_sha256='3d27f20eb0360bb2c506174c2f7c5ca925523276607b8376fab3c051762747aa' AND source_commit='6b9d68e54df780c79b3c463d347e4315a67dfdd9' AND target_database='datagene_platform_prod') THEN RAISE EXCEPTION 'Prior foundation ledger mismatch'; END IF; END $$;
DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM public.schema_migrations WHERE migration_id='035_flat_file_folder_verification.sql' AND checksum_sha256='46e48ab3d85fd30b922441f62e73048b9591506317085a5de10d3d0e63d7c65c' AND source_commit='6b9d68e54df780c79b3c463d347e4315a67dfdd9' AND target_database='datagene_platform_prod') THEN RAISE EXCEPTION 'Prior foundation ledger mismatch'; END IF; END $$;
DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM public.schema_migrations WHERE migration_id='036_require_source_graph_connection.sql' AND checksum_sha256='1f4dac52a9eb72e14a6a74d906ac01a98bc114cae9576d49517c603ea2324bd4' AND source_commit='6b9d68e54df780c79b3c463d347e4315a67dfdd9' AND target_database='datagene_platform_prod') THEN RAISE EXCEPTION 'Prior foundation ledger mismatch'; END IF; END $$;
DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM public.schema_migrations WHERE migration_id='037_graph_managed_credentials.sql' AND checksum_sha256='9a53f7a3c39a3ea6262ddff81bfe49766ce8ac994dfbcbd0ed4ccebd2aaa7578' AND source_commit='92863a499c29273057a8e298a1b3b448b6376474' AND target_database='datagene_platform_prod') THEN RAISE EXCEPTION 'Prior foundation ledger mismatch'; END IF; END $$;
DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM public.schema_migrations WHERE migration_id='038_flat_file_source_foundation.sql' AND checksum_sha256='7fbc0d3815808b1a0499b69107a1170da3466551b36b641206ce4e33791612fd' AND source_commit='7f5a34b351637b034c6de1f564696e7c9f96fce4' AND target_database='datagene_platform_prod') THEN RAISE EXCEPTION 'Prior foundation ledger mismatch'; END IF; END $$;
DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM public.schema_migrations WHERE migration_id='039_flat_file_source_lifecycle.sql' AND checksum_sha256='a75f58c41497dd750e68204146796f108f3f9315a313da61c07f9f5a3a972311' AND source_commit='7f5a34b351637b034c6de1f564696e7c9f96fce4' AND target_database='datagene_platform_prod') THEN RAISE EXCEPTION 'Prior foundation ledger mismatch'; END IF; END $$;
DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM public.schema_migrations WHERE migration_id='040_flat_file_source_integrity.sql' AND checksum_sha256='8596b1a43f5e699c319382f70884f88deda6c1c055a1a638d3a56526a48aac9c' AND source_commit='7f5a34b351637b034c6de1f564696e7c9f96fce4' AND target_database='datagene_platform_prod') THEN RAISE EXCEPTION 'Prior foundation ledger mismatch'; END IF; END $$;
DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM public.schema_migrations WHERE migration_id='041_flat_file_source_security.sql' AND checksum_sha256='72f38942e02dafd5752616da1df8a04832657ac3389ccf7270bb711cd75de6eb' AND source_commit='7f5a34b351637b034c6de1f564696e7c9f96fce4' AND target_database='datagene_platform_prod') THEN RAISE EXCEPTION 'Prior foundation ledger mismatch'; END IF; END $$;
DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM public.schema_migrations WHERE migration_id='042_flat_file_eligibility_view_permissions.sql' AND checksum_sha256='44534c462e09c50bed240e7503e14af236794bc66524208f4eb94ec381873ae0' AND source_commit='aea61f8c79f859dd88fbfe26e77832e424396e29' AND target_database='datagene_platform_prod') THEN RAISE EXCEPTION 'Prior foundation ledger mismatch'; END IF; END $$;
DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM public.schema_migrations WHERE migration_id='043_source_registry_catalogue.sql' AND checksum_sha256='00c6c5f7d1687b5733f80bddb69f0aee81b29750ba0dd6e0be9294feea9c7196' AND source_commit='ff322f2a3a26afa0773894e2eb420e522c1c0dfe' AND target_database='datagene_platform_prod') THEN RAISE EXCEPTION 'Prior foundation ledger mismatch'; END IF; END $$;
DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM public.schema_migrations WHERE migration_id='044_api_analytics_source_discovery.sql' AND checksum_sha256='ae1e0145dc31226470fb9be2e0c7ba11c977b291a4c1d17a26f7b7a72eb14136' AND source_commit='3dd5edf0f46ea708ed7245f9c338a97f8ed14e23' AND target_database='datagene_platform_prod') THEN RAISE EXCEPTION 'Prior foundation ledger mismatch'; END IF; END $$;
DO $$ BEGIN IF (SELECT array_agg(name ORDER BY name COLLATE "C") FROM pg_temp.g3c_existing_tables) IS DISTINCT FROM ARRAY['apps','audit_logs','email_verification_tokens','integration_credentials','integration_oauth_transactions','memberships','password_reset_tokens','plan_app_entitlements','plans','platform_smtp_configurations','platform_staff','platform_staff_invites','platform_sync_tracker','raw_customer_reviews','raw_environmental_weather_daily','raw_event_calendar','raw_google_ads_ad_group_daily','raw_google_ads_ad_group_device_daily','raw_google_ads_campaign_daily','raw_google_business_reviews','raw_google_performance_daily','raw_google_reviews','raw_google_search_terms_daily','raw_meta_performance_daily','raw_sales_category_performance_daily','scribe_ai_global_runtime_settings','scribe_generated_drafts','scribe_generation_evidence_items','scribe_generation_learning_events','scribe_generation_logs','scribe_generation_runs','scribe_grounded_chat_messages','scribe_marketing_insights','scribe_post_performance_results','scribe_publish_attempts','scribe_published_posts','scribe_social_accounts','scribe_usage_events','service_desk_attachments','service_desk_categories','service_desk_events','service_desk_messages','service_desk_notification_outbox','service_desk_tickets','sessions','tenant_ai_content_preferences','tenant_ai_runtime_settings','tenant_app_entitlements','tenant_brand_profiles','tenant_connections','tenants','user_invites','users']::text[] THEN RAISE EXCEPTION 'Baseline table inventory differs from discovery'; END IF; END $$;
-- Isolated candidate based on original SHA256 c13ef9a363c3bf77afdfc9b4b82fcfd938f126c7aac9712f2f9d6ee42f3b17d7
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';

CREATE TABLE public.workspace_bronze_schema_registry (

    workspace_id uuid PRIMARY KEY
        REFERENCES public.tenants(id)
        ON DELETE RESTRICT,

    analytics_database text NOT NULL,

    bronze_schema text NOT NULL,

    provisioning_status text NOT NULL
        DEFAULT 'pending',

    created_at timestamptz NOT NULL
        DEFAULT now(),

    updated_at timestamptz NOT NULL
        DEFAULT now(),

    last_reconciled_at timestamptz,

    CONSTRAINT uq_workspace_bronze_destination
        UNIQUE (
            analytics_database,
            bronze_schema
        ),

    CONSTRAINT chk_workspace_bronze_database
        CHECK (
            analytics_database = 'datagene_prod'
        ),

    CONSTRAINT chk_workspace_bronze_schema_name
        CHECK (
            bronze_schema ~ '^[a-z][a-z0-9_]*_bronze$'
            AND octet_length(bronze_schema) <= 63
            AND bronze_schema !~ '^pg_'
        ),

    CONSTRAINT chk_workspace_bronze_status
        CHECK (
            provisioning_status IN (
                'pending',
                'ready',
                'failed'
            )
        ),

    CONSTRAINT chk_workspace_bronze_ready_timestamp
        CHECK (
            provisioning_status <> 'ready'
            OR last_reconciled_at IS NOT NULL
        )
);

CREATE INDEX idx_workspace_bronze_status
ON public.workspace_bronze_schema_registry (
    provisioning_status
);

COMMENT ON TABLE
    public.workspace_bronze_schema_registry
IS
    'Authoritative workspace-to-Bronze-schema registry
     maintained by automated storage reconciliation.
     Workspace creation does not create registry rows.';

COMMENT ON COLUMN
    public.workspace_bronze_schema_registry.provisioning_status
IS
    'Schema readiness only; does not indicate dataset
     table readiness or extraction success.';

CREATE FUNCTION
    public.enforce_workspace_bronze_mapping()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog
AS $function$
BEGIN

    IF NEW.workspace_id
        IS DISTINCT FROM OLD.workspace_id

       OR NEW.analytics_database
        IS DISTINCT FROM OLD.analytics_database

       OR NEW.bronze_schema
        IS DISTINCT FROM OLD.bronze_schema

       OR NEW.created_at
        IS DISTINCT FROM OLD.created_at
    THEN

        RAISE EXCEPTION
            'Workspace Bronze schema mapping is immutable';

    END IF;

    NEW.updated_at := clock_timestamp();

    RETURN NEW;

END;
$function$;

CREATE TRIGGER trg_enforce_workspace_bronze_mapping

BEFORE UPDATE

ON public.workspace_bronze_schema_registry

FOR EACH ROW

EXECUTE FUNCTION
    public.enforce_workspace_bronze_mapping();

REVOKE ALL

ON TABLE public.workspace_bronze_schema_registry

FROM PUBLIC, datagene_platform_prod_user;

REVOKE ALL

ON FUNCTION public.enforce_workspace_bronze_mapping()

FROM PUBLIC, datagene_platform_prod_user;

INSERT INTO public.schema_migrations(migration_id,checksum_sha256,source_commit,target_database,description) VALUES('045_workspace_bronze_schema_registry.sql','4fd585a1121e73b18998ae2e96671b4b812aefaeba02fc313276be20ebfec3f8','43b4d1f0c48982772da3e1e5099860a9fd6bf558','datagene_platform_prod','G3C-05B2B1 isolated candidate; historical source SHA256 c13ef9a363c3bf77afdfc9b4b82fcfd938f126c7aac9712f2f9d6ee42f3b17d7');
-- Isolated candidate based on original SHA256 0d56e708396a303a59441c73a3c9b547e8718474c492ceb9943a9586e2750668
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';

DO $guard$
BEGIN
    IF current_database() <> 'datagene_platform_prod'
       OR current_user <> 'postgres'
    THEN
        RAISE EXCEPTION 'Incorrect Production migration target';
    END IF;

    IF NOT pg_try_advisory_xact_lock(61409, 46) THEN
        RAISE EXCEPTION 'Migration 046 lock unavailable';
    END IF;
END;
$guard$;

CREATE ROLE datagene_storage_discovery_prod
    NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE
    NOREPLICATION NOBYPASSRLS INHERIT;

CREATE ROLE datagene_storage_register_prod
    NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE
    NOREPLICATION NOBYPASSRLS INHERIT;

GRANT datagene_storage_discovery_prod
TO datagene_storage_register_prod;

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

-- No historical workspace review is seeded.


REVOKE ALL
ON TABLE public.workspace_bronze_legacy_reviews
FROM PUBLIC, datagene_platform_prod_user;

GRANT USAGE ON SCHEMA public
TO datagene_storage_discovery_prod;

GRANT SELECT
ON TABLE public.source_registry_catalogue,
         public.workspace_bronze_schema_registry,
         public.workspace_bronze_legacy_reviews
TO datagene_storage_discovery_prod;

GRANT SELECT (id, name, slug, status)
ON TABLE public.tenants
TO datagene_storage_discovery_prod;

GRANT SELECT (workspace_id)
ON TABLE public.eligible_flat_file_sources,
         public.eligible_api_analytics_sources
TO datagene_storage_discovery_prod;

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
    IF current_database() <> 'datagene_platform_prod' THEN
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
        WHERE analytics_database = 'datagene_prod'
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
        'datagene_prod',
        requested_schema
    );

    RETURN 'registered';
END;
$function$;

REVOKE ALL
ON FUNCTION public.register_workspace_bronze_mapping(jsonb)
FROM PUBLIC,
     datagene_platform_prod_user,
     datagene_storage_discovery_prod;

GRANT EXECUTE
ON FUNCTION public.register_workspace_bronze_mapping(jsonb)
TO datagene_storage_register_prod;

INSERT INTO public.schema_migrations(migration_id,checksum_sha256,source_commit,target_database,description) VALUES('046_workspace_bronze_registration.sql','075bd39057b4e6bb4745ea91f7a6bd42b6584b94ccd55a047a01678fed362758','65c248fda36998aaf95dd7a2cd8aae8193306025','datagene_platform_prod','G3C-05B2B1 isolated candidate; historical source SHA256 0d56e708396a303a59441c73a3c9b547e8718474c492ceb9943a9586e2750668');
-- Isolated candidate based on original SHA256 91e28e5f3a6b764759a27541d41f020bbc77014cfef536230579aafdcb23d1c4
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';

DO $guard$
BEGIN
    IF current_database() <> 'datagene_platform_prod'
       OR current_user <> 'postgres'
    THEN
        RAISE EXCEPTION 'Incorrect Platform database target';
    END IF;

    IF NOT pg_try_advisory_xact_lock(61409, 47) THEN
        RAISE EXCEPTION 'Migration 047 lock unavailable';
    END IF;
END;
$guard$;

CREATE ROLE datagene_storage_provision_prod
    NOLOGIN
    NOSUPERUSER
    NOCREATEDB
    NOCREATEROLE
    NOREPLICATION
    NOBYPASSRLS
    INHERIT;

GRANT datagene_storage_register_prod
TO datagene_storage_provision_prod;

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
    IF current_database() <> 'datagene_platform_prod' THEN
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
      AND analytics_database = 'datagene_prod'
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
     datagene_platform_prod_user,
     datagene_storage_discovery_prod,
     datagene_storage_register_prod;

GRANT EXECUTE ON FUNCTION
    public.record_workspace_bronze_reconciliation(uuid,text,text)
TO datagene_storage_provision_prod;

INSERT INTO public.schema_migrations(migration_id,checksum_sha256,source_commit,target_database,description) VALUES('047_workspace_bronze_provisioning.sql','e4ac9221fa257d9c4d7de8d7914db3bba6f041bf96d677da3264b46fd8fab398','f22a294edd2b69696f00aa486880fab1c3422719','datagene_platform_prod','G3C-05B2B1 isolated candidate; historical source SHA256 91e28e5f3a6b764759a27541d41f020bbc77014cfef536230579aafdcb23d1c4');
-- Isolated candidate based on original SHA256 c107258bd300ff5df47ae3f1a439827b4761c6ee22e6ee614e171860311bd042
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';

DO $guard$
BEGIN
 IF current_database() <> 'datagene_platform_prod' OR current_user <> 'postgres'
 OR (SELECT count(*) FROM public.schema_migrations) <> 20
 OR NOT EXISTS (SELECT 1 FROM public.schema_migrations WHERE migration_id='047_workspace_bronze_provisioning.sql')
 OR EXISTS (SELECT 1 FROM public.workspace_bronze_schema_registry)
 OR EXISTS (SELECT 1 FROM public.workspace_bronze_legacy_reviews)
 THEN RAISE EXCEPTION 'Unexpected clean provisioning baseline'; END IF;
 PERFORM pg_advisory_xact_lock(61409,4601);
END;
$guard$;

CREATE TABLE public.workspace_bronze_legacy_decisions (
    workspace_id uuid PRIMARY KEY
        REFERENCES public.tenants(id) ON DELETE RESTRICT,

    legacy_schema text NOT NULL UNIQUE,

    standard_schema text NOT NULL UNIQUE,

    decision text NOT NULL
        CHECK (decision = 'use_new_standard'),

    previous_review jsonb NOT NULL,

    decision_reference text NOT NULL,

    recorded_by text NOT NULL DEFAULT current_user,

    recorded_at timestamptz NOT NULL DEFAULT now(),

    CHECK (legacy_schema <> standard_schema),

    CHECK (
        standard_schema ~ '^[a-z][a-z0-9_]*_bronze$'
        AND octet_length(standard_schema) <= 63
        AND standard_schema !~ '^pg_'
    )
);

REVOKE ALL
ON TABLE public.workspace_bronze_legacy_decisions
FROM PUBLIC,
     datagene_platform_prod_user,
     datagene_storage_discovery_prod,
     datagene_storage_register_prod,
     datagene_storage_provision_prod;

-- Do not copy historic workspace approval or review records.


CREATE FUNCTION public.enforce_bronze_legacy_decision()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $function$
BEGIN
    IF NEW.bronze_schema = 'zy_bishopsstortford_bronze' OR EXISTS (
        SELECT 1
        FROM public.workspace_bronze_legacy_decisions d
        WHERE d.legacy_schema = NEW.bronze_schema
    ) THEN
        RAISE EXCEPTION
            'Legacy schema excluded from managed architecture';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM public.workspace_bronze_legacy_decisions d
        WHERE d.workspace_id = NEW.workspace_id
          AND d.standard_schema <> NEW.bronze_schema
    ) THEN
        RAISE EXCEPTION
            'Workspace must use its approved standard schema';
    END IF;

    RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION
    public.enforce_bronze_legacy_decision()
FROM PUBLIC;

CREATE TRIGGER trg_enforce_bronze_legacy_decision
BEFORE INSERT OR UPDATE
ON public.workspace_bronze_schema_registry
FOR EACH ROW
EXECUTE FUNCTION public.enforce_bronze_legacy_decision();

-- Validation performed in the batch postcheck.

INSERT INTO public.schema_migrations(migration_id,checksum_sha256,source_commit,target_database,description) VALUES('048_zipyard_standard_bronze_schema.sql','43accaf901b24076858d96999815429a593bf932ec68b6f8b3d4304a4d76a115','41f6fe70815934a3e3730e8af081e10f8824dcaf','datagene_platform_prod','G3C-05B2B1 isolated candidate; historical source SHA256 c107258bd300ff5df47ae3f1a439827b4761c6ee22e6ee614e171860311bd042');
-- Isolated candidate based on original SHA256 d143f2f726b48703d0d63421acbabeb7aa43d30fb07f60ca56c82a36dd6ee326
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';

DO $guard$
BEGIN
    IF current_database() <> 'datagene_platform_prod'
       OR current_user <> 'postgres'
    THEN
        RAISE EXCEPTION 'Incorrect Production target';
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
    IF current_database() <> 'datagene_platform_prod' THEN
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

    IF NEW.analytics_database <> 'datagene_prod' THEN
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
    IF current_database() <> 'datagene_platform_prod'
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
    IF current_database() <> 'datagene_platform_prod'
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
  AND b.analytics_database = 'datagene_prod'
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
     datagene_platform_prod_user,
     datagene_storage_discovery_prod,
     datagene_storage_register_prod,
     datagene_storage_provision_prod;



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

CREATE ROLE datagene_storage_runtime_prod
    NOLOGIN NOINHERIT
    NOSUPERUSER NOCREATEDB NOCREATEROLE
    NOREPLICATION NOBYPASSRLS;

CREATE ROLE datagene_storage_authority_prod
    NOLOGIN NOINHERIT
    NOSUPERUSER NOCREATEDB NOCREATEROLE
    NOREPLICATION NOBYPASSRLS;

GRANT datagene_storage_discovery_prod,
      datagene_storage_register_prod,
      datagene_storage_provision_prod
TO datagene_storage_runtime_prod;

GRANT CONNECT ON DATABASE datagene_platform_prod
TO datagene_storage_runtime_prod,
   datagene_storage_authority_prod;

GRANT CONNECT ON DATABASE datagene_prod
TO datagene_storage_runtime_prod;

GRANT USAGE ON SCHEMA public
TO datagene_storage_authority_prod;

GRANT SELECT ON
    public.authorised_workspace_bronze_mappings
TO datagene_storage_authority_prod;

GRANT EXECUTE ON FUNCTION
    public.workspace_has_eligible_source(uuid)
TO datagene_storage_authority_prod;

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
    IF current_database() <> 'datagene_platform_prod'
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
      AND analytics_database = 'datagene_prod'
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
     datagene_platform_prod_user,
     datagene_storage_discovery_prod,
     datagene_storage_register_prod;

GRANT EXECUTE ON FUNCTION
    public.record_workspace_bronze_reconciliation(
        uuid,text,text
    )
TO datagene_storage_provision_prod;

INSERT INTO public.schema_migrations(migration_id,checksum_sha256,source_commit,target_database,description) VALUES('049_workspace_bronze_security_acceptance.sql','df2b24180c3988b1dc4d549b1d7f66d706362dd930c7b94b4caa41d363e6e653','ff28d5c02c46698c18fd77aaa24c5d1361de4c09','datagene_platform_prod','G3C-05B2B1 isolated candidate; historical source SHA256 d143f2f726b48703d0d63421acbabeb7aa43d30fb07f60ca56c82a36dd6ee326');
-- Isolated candidate based on original SHA256 4e870017c28adb4fa6beb5c6526b0887257bb79599af7079a6c761fb18f26715
-- G3C-03C-1-R2
-- Persistent Source Dataset Catalogue
-- Production platform database only.

DO $guard$
BEGIN
 IF current_database() <> 'datagene_platform_prod' OR current_user <> 'postgres'
 OR EXISTS (SELECT 1 FROM public.data_source_registrations)
 THEN RAISE EXCEPTION 'Expected empty source registration baseline'; END IF;
END;
$guard$;


CREATE TABLE public.source_dataset_catalogue (

    dataset_id uuid PRIMARY KEY
        DEFAULT gen_random_uuid(),

    source_key text NOT NULL
        REFERENCES public.data_source_types(source_key)
        ON DELETE RESTRICT,

    dataset_name text NOT NULL,

    dataset_key text NOT NULL,

    dataset_qualifier text,

    bronze_table_name text
        GENERATED ALWAYS AS (
            regexp_replace(
                lower(source_key),
                '[^a-z0-9]+',
                '_',
                'g'
            )
            || '_' || dataset_key
            || CASE
                WHEN dataset_qualifier IS NULL
                THEN ''
                ELSE '_' || dataset_qualifier
               END
        ) STORED,

    enabled boolean NOT NULL DEFAULT true,

    created_at timestamptz NOT NULL DEFAULT now(),

    updated_at timestamptz NOT NULL DEFAULT now(),

    CONSTRAINT uq_source_dataset_key
        UNIQUE (source_key, dataset_key),

    CONSTRAINT uq_source_dataset_identity
        UNIQUE (dataset_id, source_key),

    CONSTRAINT uq_dataset_bronze_table
        UNIQUE (bronze_table_name),

    CONSTRAINT chk_dataset_name
        CHECK (
            length(btrim(dataset_name)) BETWEEN 1 AND 150
        ),

    CONSTRAINT chk_dataset_key
        CHECK (
            dataset_key ~
                '^[a-z][a-z0-9]*(_[a-z0-9]+)*$'
        ),

    CONSTRAINT chk_dataset_qualifier
        CHECK (
            dataset_qualifier IS NULL
            OR dataset_qualifier ~
                '^[a-z][a-z0-9]*(_[a-z0-9]+)*$'
        ),

    CONSTRAINT chk_dataset_bronze_identifier
        CHECK (
            bronze_table_name ~
                '^[a-z][a-z0-9]*(_[a-z0-9]+)*$'
            AND octet_length(bronze_table_name) <= 63
            AND bronze_table_name !~ '^pg_'
        )
);


CREATE FUNCTION public.enforce_dataset_identity()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog
AS $function$
BEGIN

    IF NEW.dataset_id IS DISTINCT FROM OLD.dataset_id

       OR NEW.source_key IS DISTINCT FROM OLD.source_key

       OR NEW.dataset_key IS DISTINCT FROM OLD.dataset_key

       OR NEW.dataset_qualifier IS DISTINCT FROM
          OLD.dataset_qualifier

       OR NEW.created_at IS DISTINCT FROM OLD.created_at

    THEN

        RAISE EXCEPTION
            'Dataset technical identity is immutable';

    END IF;

    NEW.updated_at := now();

    RETURN NEW;

END;
$function$;


CREATE TRIGGER trg_enforce_dataset_identity

BEFORE UPDATE
ON public.source_dataset_catalogue

FOR EACH ROW

EXECUTE FUNCTION public.enforce_dataset_identity();


ALTER TABLE public.data_source_registrations

ADD COLUMN dataset_id uuid;


ALTER TABLE public.data_source_registrations

ADD CONSTRAINT fk_registration_source_dataset

FOREIGN KEY (dataset_id, source_key)

REFERENCES public.source_dataset_catalogue (
    dataset_id,
    source_key
)

ON DELETE RESTRICT;


CREATE INDEX idx_source_registration_dataset

ON public.data_source_registrations(dataset_id)

WHERE dataset_id IS NOT NULL;


-- Seed the confirmed Geelus Transactions dataset.
-- Dataset configuration is independent of eligibility.

INSERT INTO public.source_dataset_catalogue (
    source_key,
    dataset_name,
    dataset_key,
    dataset_qualifier
)
VALUES (
    'geelus',
    'Transactions',
    'transactions',
    'snapshot'
);


-- Associate only the authoritative existing registration.

-- Dataset seed is generic; no workspace registration is associated.



REVOKE ALL
ON public.source_dataset_catalogue
FROM PUBLIC;


REVOKE ALL
ON FUNCTION public.enforce_dataset_identity()
FROM PUBLIC;


COMMENT ON TABLE public.source_dataset_catalogue IS
    'Shared dataset definitions and standard Bronze table destinations.';


COMMENT ON COLUMN
public.data_source_registrations.dataset_id IS
    'Selected standard dataset; nullable during staged application integration.';


COMMENT ON COLUMN
public.source_dataset_catalogue.bronze_table_name IS
    'Generated persistent Bronze table name independent of workspace and filename.';

INSERT INTO public.schema_migrations(migration_id,checksum_sha256,source_commit,target_database,description) VALUES('050_source_dataset_catalogue.sql','06bb98a9e0ee759806128f8cd7e431ffb56a96bd03aa0c9f44d8213a65455ab6','baded157891ba81545dbde136a13f09e8b8edcba','datagene_platform_prod','G3C-05B2B1 isolated candidate; historical source SHA256 4e870017c28adb4fa6beb5c6526b0887257bb79599af7079a6c761fb18f26715');
-- Isolated candidate based on original SHA256 1ed3439d037a90b0bd5eef58c6b8b758e86082dac0f5c9b8970937241767edc2
-- G3C-03C-2C
-- Permanent dataset binding and destination integrity.
-- Production platform database only.

DO $guard$
BEGIN
 IF current_database() <> 'datagene_platform_prod' OR current_user <> 'postgres'
 OR EXISTS (SELECT 1 FROM public.data_source_registrations)
 THEN RAISE EXCEPTION 'Expected empty source registration baseline'; END IF;
END;
$guard$;


-- 1. Persistent historical approval marker.

ALTER TABLE public.data_source_registrations

ADD COLUMN dataset_locked_at timestamptz;


-- 2. Preserve the original approval date for existing
-- approved registrations.

UPDATE public.data_source_registrations

SET dataset_locked_at = approved_at

WHERE approved_at IS NOT NULL

  AND dataset_id IS NOT NULL;

-- G3C-03C-2C-R1:
-- Process deferred constraint trigger events generated
-- by the backfill before further ALTER TABLE operations.

SET CONSTRAINTS ALL IMMEDIATE;


-- 3. A locked registration must always have a dataset.

ALTER TABLE public.data_source_registrations

ADD CONSTRAINT chk_locked_registration_dataset

CHECK (
    dataset_locked_at IS NULL
    OR dataset_id IS NOT NULL
);


-- 4. An active registration must have a dataset
-- and a permanent binding marker.

ALTER TABLE public.data_source_registrations

ADD CONSTRAINT chk_active_registration_dataset

CHECK (
    status <> 'active'
    OR (
        dataset_id IS NOT NULL
        AND dataset_locked_at IS NOT NULL
    )
);


-- 5. Approved registrations must retain a dataset.

ALTER TABLE public.data_source_registrations

ADD CONSTRAINT chk_approved_registration_dataset

CHECK (
    approved_at IS NULL
    OR (
        dataset_id IS NOT NULL
        AND dataset_locked_at IS NOT NULL
    )
);


-- 6. One destination registration per workspace/dataset.
-- Includes drafts, active, paused and disabled registrations.

CREATE UNIQUE INDEX uq_workspace_dataset_registration

ON public.data_source_registrations (
    tenant_id,
    dataset_id
)

WHERE dataset_id IS NOT NULL;


-- 7. Controlled permanent binding.
--
-- SECURITY DEFINER permits the narrowly scoped catalogue
-- row lock without expanding the application role's grants.
--
-- All referenced application objects are schema-qualified.
-- No dynamic SQL is executed.

CREATE FUNCTION public.enforce_registration_dataset_binding()

RETURNS trigger

LANGUAGE plpgsql

SECURITY DEFINER

SET search_path = pg_catalog

AS $function$
DECLARE

    validate_dataset boolean := false;

BEGIN

    -- Prevent deleting a historically approved destination
    -- through ordinary registration operations.

    IF TG_OP = 'DELETE' THEN

        IF OLD.dataset_locked_at IS NOT NULL THEN

            RAISE EXCEPTION USING
                ERRCODE = '23514',
                MESSAGE = 'Locked dataset registration cannot be deleted';

        END IF;

        RETURN OLD;

    END IF;


    IF TG_OP = 'INSERT' THEN

        -- A caller cannot supply its own historical lock.

        IF NEW.dataset_locked_at IS NOT NULL THEN

            RAISE EXCEPTION USING
                ERRCODE = '23514',
                MESSAGE = 'Dataset lock timestamp is system-managed';

        END IF;

        validate_dataset := NEW.dataset_id IS NOT NULL;

    ELSE

        -- Existing lock markers cannot be cleared or changed.

        IF NEW.dataset_locked_at IS DISTINCT FROM
           OLD.dataset_locked_at THEN

            RAISE EXCEPTION USING
                ERRCODE = '23514',
                MESSAGE = 'Dataset lock timestamp is system-managed';

        END IF;


        -- Protect the complete logical destination identity.

        IF OLD.dataset_locked_at IS NOT NULL
           AND (
               NEW.dataset_id IS DISTINCT FROM OLD.dataset_id
               OR NEW.tenant_id IS DISTINCT FROM OLD.tenant_id
               OR NEW.source_key IS DISTINCT FROM OLD.source_key
           )
        THEN

            RAISE EXCEPTION USING
                ERRCODE = '23514',
                MESSAGE = 'Approved dataset destination is immutable';

        END IF;


        -- Dataset changes before first approval are permitted
        -- only while the registration remains in Draft.

        IF NEW.dataset_id IS DISTINCT FROM OLD.dataset_id
           OR NEW.source_key IS DISTINCT FROM OLD.source_key
           OR NEW.tenant_id IS DISTINCT FROM OLD.tenant_id
        THEN

            IF OLD.status <> 'draft' THEN

                RAISE EXCEPTION USING
                    ERRCODE = '23514',
                    MESSAGE = 'Dataset changes require Draft status';

            END IF;

            validate_dataset := NEW.dataset_id IS NOT NULL;

        END IF;


        -- Revalidate whenever approval is being established.

        IF NEW.status = 'active'
           AND OLD.status IS DISTINCT FROM NEW.status
        THEN

            validate_dataset := true;

        END IF;


        IF NEW.approved_at IS NOT NULL
           AND NEW.approved_at IS DISTINCT FROM OLD.approved_at
        THEN

            validate_dataset := true;

        END IF;

    END IF;


    -- A new active or approved registration must have
    -- an enabled dataset.

    IF NEW.status = 'active'
       OR NEW.approved_at IS NOT NULL
    THEN

        IF NEW.dataset_id IS NULL THEN

            RAISE EXCEPTION USING
                ERRCODE = '23514',
                MESSAGE = 'Approval requires a valid dataset';

        END IF;

        IF NEW.dataset_locked_at IS NULL THEN

            validate_dataset := true;

        END IF;

    END IF;


    -- Verify the selected dataset belongs to the source
    -- and is enabled.
    --
    -- FOR SHARE serializes this validation against
    -- concurrent changes to the catalogue row.

    IF validate_dataset THEN

        PERFORM 1

        FROM public.source_dataset_catalogue d

        WHERE d.dataset_id = NEW.dataset_id

          AND d.source_key = NEW.source_key

          AND d.enabled = true

        FOR SHARE;

        IF NOT FOUND THEN

            RAISE EXCEPTION USING
                ERRCODE = '23514',
                MESSAGE = 'Dataset is unavailable or incompatible with source';

        END IF;

    END IF;


    -- Permanently bind the dataset at first approval.

    IF NEW.dataset_locked_at IS NULL
       AND (
           NEW.status = 'active'
           OR NEW.approved_at IS NOT NULL
       )
    THEN

        NEW.dataset_locked_at :=
            COALESCE(
                NEW.approved_at,
                clock_timestamp()
            );

    END IF;

    RETURN NEW;

END;
$function$;


CREATE TRIGGER trg_registration_dataset_binding

BEFORE INSERT OR UPDATE OR DELETE

ON public.data_source_registrations

FOR EACH ROW

EXECUTE FUNCTION
    public.enforce_registration_dataset_binding();


REVOKE ALL

ON FUNCTION
    public.enforce_registration_dataset_binding()

FROM PUBLIC;


COMMENT ON COLUMN
public.data_source_registrations.dataset_locked_at

IS 'Permanent dataset binding timestamp; retained across source lifecycle transitions.';


COMMENT ON INDEX
public.uq_workspace_dataset_registration

IS 'Reserves one Bronze dataset destination per workspace, including inactive registrations.';


COMMENT ON FUNCTION
public.enforce_registration_dataset_binding()

IS 'Enforces enabled compatible dataset selection and permanent destination identity after first approval.';

INSERT INTO public.schema_migrations(migration_id,checksum_sha256,source_commit,target_database,description) VALUES('051_source_dataset_integrity.sql','f16f7fed1ab04c630e36657838e88c2754d9cd05b5d050c01490ee94edee9030','61cb1414dcefd1bbd93b9e042c17d8552129f701','datagene_platform_prod','G3C-05B2B1 isolated candidate; historical source SHA256 1ed3439d037a90b0bd5eef58c6b8b758e86082dac0f5c9b8970937241767edc2');
-- Isolated candidate based on original SHA256 01760a0957e7eecdfdbe17d4c544335bbf540be1c0ca077e0f13af4829d66f7e
-- G3C-03C-4A-R1
-- Production Portal read-only workspace destination metadata.
-- No schema provisioning or mapping modification privileges.

DO $guard$
BEGIN

    IF current_database() <> 'datagene_platform_prod' THEN

        RAISE EXCEPTION 'Incorrect database';

    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_roles
        WHERE rolname = 'datagene_platform_prod_user'
    ) THEN

        RAISE EXCEPTION 'Expected application role missing';

    END IF;

END;
$guard$;

GRANT SELECT
ON TABLE public.workspace_bronze_schema_registry
TO datagene_platform_prod_user;

INSERT INTO public.schema_migrations(migration_id,checksum_sha256,source_commit,target_database,description) VALUES('052_portal_workspace_bronze_registry_read.sql','8ddcc0cf2ddca30edf84ca6e1a391cf81105bb70e7477e6be873c8538d61d9ac','8e6897eb898463725f4f2be49f923d126b1cfd77','datagene_platform_prod','G3C-05B2B1 isolated candidate; historical source SHA256 01760a0957e7eecdfdbe17d4c544335bbf540be1c0ca077e0f13af4829d66f7e');
-- New catalogue access limited to CRUD, as already used for other catalogs in B2A.
GRANT SELECT,INSERT,UPDATE,DELETE ON public.source_dataset_catalogue TO datagene_platform_prod_user;
SET LOCAL statement_timeout='120s';
DO $check$
DECLARE r record; n bigint; h text; nm text; p text; denied boolean := false;
BEGIN
 FOR r IN SELECT * FROM pg_temp.g3c_existing_tables LOOP
  IF NOT EXISTS (SELECT 1 FROM pg_class c JOIN pg_namespace s ON s.oid=c.relnamespace
    WHERE s.nspname='public' AND c.oid=r.oid AND c.relname=r.name
    AND c.relowner=r.owner AND c.relacl::text IS NOT DISTINCT FROM r.acl)
  THEN RAISE EXCEPTION 'Existing table identity/ACL changed'; END IF;
  EXECUTE format($q$SELECT count(*),md5(coalesce(string_agg(md5(to_jsonb(t)::text),'' ORDER BY md5(to_jsonb(t)::text)),'')) FROM public.%I t$q$,r.name) INTO n,h;
  IF n<>r.row_count OR h<>r.row_digest THEN RAISE EXCEPTION 'Existing rows changed'; END IF;
 END LOOP;
 IF (SELECT count(*) FROM public.schema_migrations)<>25 THEN RAISE EXCEPTION 'Candidate ledger not complete'; END IF;
 FOREACH nm IN ARRAY ARRAY['workspace_bronze_schema_registry','workspace_bronze_legacy_reviews','workspace_bronze_legacy_decisions','data_source_registrations','platform_graph_connections','workspace_schema_mappings'] LOOP
  EXECUTE format('SELECT count(*) FROM public.%I',nm) INTO n;
  IF n<>0 THEN RAISE EXCEPTION 'Unexpected seeded mapping, approval or connection'; END IF;
 END LOOP;
 IF (SELECT count(*) FROM public.source_dataset_catalogue)<>1 OR
 NOT EXISTS (SELECT 1 FROM public.source_dataset_catalogue WHERE source_key='geelus' AND dataset_key='transactions' AND dataset_qualifier='snapshot' AND bronze_table_name='geelus_transactions_snapshot')
 THEN RAISE EXCEPTION 'Unexpected generic dataset seed'; END IF;
 IF public.canonical_workspace_bronze_name('DataGene-Zipyard',gen_random_uuid())<>'datagene_zipyard_bronze'
 OR octet_length(public.canonical_workspace_bronze_name(repeat('x',100),gen_random_uuid()))>63
 THEN RAISE EXCEPTION 'Canonical name contract failed'; END IF;
 BEGIN
  INSERT INTO public.workspace_bronze_schema_registry(workspace_id,analytics_database,bronze_schema)
  VALUES(gen_random_uuid(),'datagene_prod','zy_bishopsstortford_bronze');
 EXCEPTION WHEN raise_exception THEN
  IF SQLERRM='Historical Zipyard schema excluded' OR SQLERRM='Legacy schema excluded from managed architecture' THEN denied:=true;
  ELSE RAISE; END IF;
 END;
 IF NOT denied THEN RAISE EXCEPTION 'Legacy destination was not explicitly rejected'; END IF;
 IF EXISTS (SELECT 1 FROM public.authorised_workspace_bronze_mappings) THEN RAISE EXCEPTION 'Unexpected authorised mapping'; END IF;
 FOREACH nm IN ARRAY ARRAY['datagene_storage_discovery_prod','datagene_storage_register_prod','datagene_storage_provision_prod','datagene_storage_runtime_prod','datagene_storage_authority_prod'] LOOP
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname=nm AND NOT (rolcanlogin OR rolsuper OR rolcreaterole OR rolcreatedb OR rolreplication OR rolbypassrls))
  THEN RAISE EXCEPTION 'Unexpected role flags'; END IF;
 END LOOP;
 IF NOT has_table_privilege('datagene_platform_prod_user','public.workspace_bronze_schema_registry','SELECT')
 OR has_table_privilege('datagene_platform_prod_user','public.workspace_bronze_schema_registry','INSERT')
 OR has_table_privilege('datagene_platform_prod_user','public.workspace_bronze_schema_registry','UPDATE')
 OR has_table_privilege('datagene_platform_prod_user','public.workspace_bronze_schema_registry','DELETE')
 OR has_table_privilege('datagene_platform_prod_user','public.authorised_workspace_bronze_mappings','SELECT')
 OR has_function_privilege('datagene_platform_prod_user','public.register_workspace_bronze_mapping(jsonb)','EXECUTE')
 OR has_function_privilege('datagene_platform_prod_user','public.record_workspace_bronze_reconciliation(uuid,text,text)','EXECUTE')
 THEN RAISE EXCEPTION 'Portal provisioning boundary incorrect'; END IF;
 IF NOT has_function_privilege('datagene_storage_register_prod','public.register_workspace_bronze_mapping(jsonb)','EXECUTE')
 OR NOT has_function_privilege('datagene_storage_provision_prod','public.record_workspace_bronze_reconciliation(uuid,text,text)','EXECUTE')
 OR NOT has_table_privilege('datagene_storage_authority_prod','public.authorised_workspace_bronze_mappings','SELECT')
 THEN RAISE EXCEPTION 'Expected restricted role permission missing'; END IF;
 RAISE NOTICE 'PASS: % existing platform tables preserved; 25 candidate records; 5 restricted roles; no workspace approvals or mappings seeded.',(SELECT count(*) FROM pg_temp.g3c_existing_tables);
END $check$;

