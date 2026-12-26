SET LOCAL search_path TO public;
SET LOCAL lock_timeout='5s';
SET LOCAL statement_timeout='120s';
DO $guard$
BEGIN
  IF current_database() <> 'datagene_platform_prod' OR current_user <> 'postgres'
     OR pg_is_in_recovery() OR to_regclass('public.schema_migrations') IS NOT NULL
     OR to_regclass('public.data_source_registrations') IS NOT NULL THEN
    RAISE EXCEPTION 'Unexpected isolated baseline or already applied';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='datagene_platform_prod_user'
        AND NOT (rolsuper OR rolcreaterole OR rolcreatedb OR rolreplication OR rolbypassrls))
     THEN RAISE EXCEPTION 'Unexpected Production application role'; END IF;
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
      WHERE s.nspname='public' AND c.relkind='r'
      ORDER BY c.relname LOOP
    EXECUTE format($q$SELECT count(*),md5(coalesce(string_agg(md5(to_jsonb(t)::text),'' ORDER BY md5(to_jsonb(t)::text)),'')) FROM public.%I t$q$,r.relname) INTO n,h;
    INSERT INTO pg_temp.g3c_existing_tables VALUES(r.relname,r.oid,r.relowner,r.acl,n,h);
  END LOOP;
END $snapshot$;

DO $$ BEGIN IF (SELECT array_agg(name ORDER BY name COLLATE "C") FROM pg_temp.g3c_existing_tables) IS DISTINCT FROM ARRAY['apps','audit_logs','email_verification_tokens','integration_credentials','integration_oauth_transactions','memberships','password_reset_tokens','plan_app_entitlements','plans','platform_smtp_configurations','platform_staff','platform_staff_invites','platform_sync_tracker','raw_customer_reviews','raw_environmental_weather_daily','raw_event_calendar','raw_google_ads_ad_group_daily','raw_google_ads_ad_group_device_daily','raw_google_ads_campaign_daily','raw_google_business_reviews','raw_google_performance_daily','raw_google_reviews','raw_google_search_terms_daily','raw_meta_performance_daily','raw_sales_category_performance_daily','scribe_ai_global_runtime_settings','scribe_generated_drafts','scribe_generation_evidence_items','scribe_generation_learning_events','scribe_generation_logs','scribe_generation_runs','scribe_grounded_chat_messages','scribe_marketing_insights','scribe_post_performance_results','scribe_publish_attempts','scribe_published_posts','scribe_social_accounts','scribe_usage_events','service_desk_attachments','service_desk_categories','service_desk_events','service_desk_messages','service_desk_notification_outbox','service_desk_tickets','sessions','tenant_ai_content_preferences','tenant_ai_runtime_settings','tenant_app_entitlements','tenant_brand_profiles','tenant_connections','tenants','user_invites','users']::text[] THEN RAISE EXCEPTION 'Baseline table inventory differs from discovery'; END IF; END $$;
-- Rehearsal candidate adapted from SHA256 8c15e07f547eb9242e78b249c3ba8bd249fe6c3f927571377ac96604f8d473f3
-- DATAGENE — PLATFORM MIGRATION TRACKING
-- F1B-3C-8A
--
-- Target: datagene_platform_prod (when approved)
-- Purpose: Track future platform database migrations.
--
-- This bootstrap must be applied independently,
-- before migration 029.
--
-- Historical migrations 001-028 are NOT automatically
-- marked as applied.
--
-- Execution requires a controlled administrative role.


CREATE TABLE public.schema_migrations (
    migration_id TEXT PRIMARY KEY,

    checksum_sha256 TEXT NOT NULL,

    source_commit TEXT NOT NULL,

    target_database TEXT NOT NULL,

    applied_at TIMESTAMPTZ NOT NULL
        DEFAULT CURRENT_TIMESTAMP,

    applied_by TEXT NOT NULL
        DEFAULT CURRENT_USER,

    description TEXT NOT NULL,

    CONSTRAINT schema_migration_id_check
        CHECK (
            migration_id ~
            '^[0-9]{3}_[a-z0-9_]+[.]sql$'
        ),

    CONSTRAINT schema_migration_checksum_check
        CHECK (
            checksum_sha256 ~
            '^[0-9a-f]{64}$'
        ),

    CONSTRAINT schema_migration_commit_check
        CHECK (
            source_commit ~
            '^[0-9a-f]{7,40}$'
        ),

    CONSTRAINT schema_migration_database_check
        CHECK (
            target_database =
            'datagene_platform_prod'
        ),

    CONSTRAINT schema_migration_description_check
        CHECK (
            length(trim(description)) > 0
        )
);

REVOKE ALL
ON TABLE public.schema_migrations
FROM PUBLIC;

-- No application-role grants.
-- Migration tracking is administrative only.
--
-- This bootstrap does not insert migration records,
-- alter existing application tables or provision schemas.

-- Rehearsal candidate adapted from SHA256 d172aa540aaac4a4e74dd4f7ac35e7046f28e229b15e920a2d94f9506de6676d
-- ============================================================
-- DATAGENE F1B: FLAT FILE SOURCE REGISTRY
--
-- Portal configuration database.
-- Workspace identity uses tenants.id (UUID).
-- Internal platform-owner administration only (API enforced).
-- No ingestion execution is enabled by this migration.
-- ============================================================

-- Reference values for the Source Name dropdown.
CREATE TABLE data_source_types (
    source_key text PRIMARY KEY,
    display_name text NOT NULL,
    description text,
    enabled boolean NOT NULL DEFAULT true,
    created_at timestamptz NOT NULL DEFAULT now(),

    CONSTRAINT data_source_types_key_check
        CHECK (
            source_key ~ '^[a-z][a-z0-9_]*$'
        ),

    CONSTRAINT data_source_types_name_check
        CHECK (length(trim(display_name)) > 0)
);

-- Source registration within an existing Portal workspace.
CREATE TABLE data_source_registrations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),

    tenant_id uuid NOT NULL
        REFERENCES tenants(id)
        ON DELETE RESTRICT,

    source_key text NOT NULL
        REFERENCES data_source_types(source_key)
        ON DELETE RESTRICT,

    status text NOT NULL DEFAULT 'draft',

    created_by_user_id uuid
        REFERENCES users(id)
        ON DELETE SET NULL,

    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),

    CONSTRAINT data_source_registration_status_check
        CHECK (
            status IN (
                'draft',
                'active',
                'paused',
                'disabled'
            )
        ),

    CONSTRAINT data_source_registration_tenant_id_unique
        UNIQUE (tenant_id, id)
);

CREATE INDEX idx_data_source_registrations_workspace
    ON data_source_registrations (
        tenant_id,
        source_key,
        status
    );

-- Configuration for a single registered Flat File source.
CREATE TABLE data_source_extraction_configs (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),

    registration_id uuid NOT NULL UNIQUE
        REFERENCES data_source_registrations(id)
        ON DELETE CASCADE,

    delivery_method text NOT NULL DEFAULT 'sharepoint',

    sharepoint_site_url text NOT NULL,
    document_library text NOT NULL,
    source_folder_path text NOT NULL,

    file_pattern text NOT NULL DEFAULT '*.csv',
    file_format text NOT NULL DEFAULT 'csv',
    has_header boolean NOT NULL DEFAULT true,
    column_delimiter text NOT NULL DEFAULT ',',
    file_encoding text NOT NULL DEFAULT 'utf-8',

    extraction_frequency text NOT NULL DEFAULT 'daily',
    ingestion_mode text NOT NULL DEFAULT 'new_files_only',

    -- Internal, approved dataset identifier only.
    -- Never interpret this as arbitrary SQL or a table path.
    bronze_dataset_key text,

    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),

    CONSTRAINT data_source_delivery_check
        CHECK (delivery_method = 'sharepoint'),

    CONSTRAINT data_source_site_check
        CHECK (
            sharepoint_site_url ~* '^https://[^/]+'
        ),

    CONSTRAINT data_source_library_check
        CHECK (
            length(trim(document_library)) > 0
        ),

    CONSTRAINT data_source_folder_check
        CHECK (
            left(source_folder_path, 1) = '/'
            AND length(trim(source_folder_path)) > 1
        ),

    CONSTRAINT data_source_file_pattern_check
        CHECK (
            length(trim(file_pattern)) > 0
        ),

    CONSTRAINT data_source_format_check
        CHECK (
            file_format = 'csv'
        ),

    CONSTRAINT data_source_delimiter_check
        CHECK (
            length(column_delimiter) = 1
        ),

    CONSTRAINT data_source_frequency_check
        CHECK (
            extraction_frequency IN (
                'hourly',
                'daily',
                'weekly',
                'manual'
            )
        ),

    CONSTRAINT data_source_ingestion_mode_check
        CHECK (
            ingestion_mode = 'new_files_only'
        )
);

CREATE INDEX idx_data_source_extraction_registration
    ON data_source_extraction_configs (
        registration_id
    );

-- Initial reference value: Geelus only.
INSERT INTO data_source_types (
    source_key,
    display_name,
    description
)
VALUES (
    'geelus',
    'Geelus',
    'Geelus flat-file source configuration'
);

-- Defensive default privilege boundary.
-- API-level platform-owner checks remain mandatory.
REVOKE ALL ON data_source_types FROM PUBLIC;
REVOKE ALL ON data_source_registrations FROM PUBLIC;
REVOKE ALL ON data_source_extraction_configs FROM PUBLIC;

INSERT INTO public.schema_migrations(migration_id,checksum_sha256,source_commit,target_database,description) VALUES('028_flat_file_source_registry.sql','c2ae4cd0e19224c4685e3767dcd91d5c17ea661e162b04e722f48539e232f58b','6b9d68e54df780c79b3c463d347e4315a67dfdd9','datagene_platform_prod','G3C-05B2A isolated candidate; historical source SHA256 d172aa540aaac4a4e74dd4f7ac35e7046f28e229b15e920a2d94f9506de6676d');
-- Rehearsal candidate adapted from SHA256 07d63bbffd03bb3e303169400e2bc443b88058e66b19d9f36e65dd9177132d82
-- DATAGENE F1B-3C
-- Migration 029: Workspace schema registry
-- PLATFORM DATABASE ONLY
--
-- Do not execute before migration deployment approval.
-- This migration does not provision analytics schemas.


CREATE TABLE public.workspace_schema_mappings (
    tenant_id UUID PRIMARY KEY
        REFERENCES public.tenants(id)
        ON DELETE RESTRICT,

    analytics_database TEXT NOT NULL,

    bronze_schema TEXT NOT NULL,
    silver_schema TEXT NOT NULL,
    gold_schema TEXT NOT NULL,

    provisioning_status TEXT NOT NULL
        DEFAULT 'pending',

    provisioned_at TIMESTAMPTZ,

    created_at TIMESTAMPTZ NOT NULL
        DEFAULT CURRENT_TIMESTAMP,

    updated_at TIMESTAMPTZ NOT NULL
        DEFAULT CURRENT_TIMESTAMP,

    CONSTRAINT workspace_schema_database_check
        CHECK (
            analytics_database ~
            '^[a-z][a-z0-9_]{0,62}$'
        ),

    CONSTRAINT workspace_bronze_name_check
        CHECK (
            length(bronze_schema) <= 63
            AND bronze_schema ~
            '^[a-z][a-z0-9_]*_bronze$'
        ),

    CONSTRAINT workspace_silver_name_check
        CHECK (
            length(silver_schema) <= 63
            AND silver_schema ~
            '^[a-z][a-z0-9_]*_silver$'
        ),

    CONSTRAINT workspace_gold_name_check
        CHECK (
            length(gold_schema) <= 63
            AND gold_schema ~
            '^[a-z][a-z0-9_]*_gold$'
        ),

    CONSTRAINT workspace_provisioning_status_check
        CHECK (
            provisioning_status IN (
                'pending',
                'provisioning',
                'verified',
                'failed'
            )
        ),

    CONSTRAINT workspace_verified_timestamp_check
        CHECK (
            provisioning_status <> 'verified'
            OR provisioned_at IS NOT NULL
        ),

    CONSTRAINT workspace_bronze_unique
        UNIQUE (analytics_database, bronze_schema),

    CONSTRAINT workspace_silver_unique
        UNIQUE (analytics_database, silver_schema),

    CONSTRAINT workspace_gold_unique
        UNIQUE (analytics_database, gold_schema)
);

CREATE INDEX workspace_schema_provisioning_status_idx
    ON public.workspace_schema_mappings (
        provisioning_status
    );

REVOKE ALL ON TABLE public.workspace_schema_mappings
FROM PUBLIC;

-- Application and provisioning grants are intentionally
-- deferred until the guarded API and privilege model
-- have been reviewed.
--
-- No workspace mappings are seeded by this migration.
-- No analytics schemas are created.
-- No existing workspace privileges are modified.

INSERT INTO public.schema_migrations(migration_id,checksum_sha256,source_commit,target_database,description) VALUES('029_workspace_schema_registry.sql','12b1175b05847a60078d91706ba2954f0ab46bf4b8e18538ea4880aa8cb98946','6b9d68e54df780c79b3c463d347e4315a67dfdd9','datagene_platform_prod','G3C-05B2A isolated candidate; historical source SHA256 07d63bbffd03bb3e303169400e2bc443b88058e66b19d9f36e65dd9177132d82');
-- Rehearsal candidate adapted from SHA256 dad88567eb7da36cd30d9ca2601dad0551cfed9627d09fde78e222569c632aa7
-- 030_platform_graph_connections.sql
--
-- DataGene platform-managed Microsoft Graph connections.
--
-- Secrets must be encrypted by the Portal API before storage.
-- Encryption keys must remain outside PostgreSQL.
--
-- This migration does not create credentials, activate
-- connections, change Airflow, or enable ingestion.


CREATE TABLE public.platform_graph_connections (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    connection_name TEXT NOT NULL,
    environment TEXT NOT NULL,

    provider TEXT NOT NULL DEFAULT 'microsoft_graph',
    authentication_method TEXT NOT NULL
        DEFAULT 'client_credentials',

    entra_tenant_id UUID NOT NULL,
    application_client_id UUID NOT NULL,

    sharepoint_site_url TEXT NOT NULL,
    default_document_library TEXT NOT NULL,

    -- Secret envelope is encrypted by the API.
    -- Never store a plaintext client secret.
    credential_envelope JSONB,
    encryption_key_version TEXT,

    credential_source TEXT NOT NULL
        DEFAULT 'external_airflow',
    external_credential_ref TEXT,

    credential_expires_at TIMESTAMPTZ,

    status TEXT NOT NULL DEFAULT 'draft',

    last_tested_at TIMESTAMPTZ,
    last_verified_at TIMESTAMPTZ,
    last_test_result TEXT,

    created_by_user_id UUID NOT NULL
        REFERENCES public.users(id) ON DELETE RESTRICT,

    updated_by_user_id UUID
        REFERENCES public.users(id) ON DELETE RESTRICT,

    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    CONSTRAINT graph_connection_name_chk
        CHECK (
            LENGTH(BTRIM(connection_name))
            BETWEEN 3 AND 150
        ),

    CONSTRAINT graph_environment_chk
        CHECK (
            environment IN ('dev', 'prod')
        ),

    CONSTRAINT graph_provider_chk
        CHECK (
            provider = 'microsoft_graph'
        ),

    CONSTRAINT graph_auth_method_chk
        CHECK (
            authentication_method = 'client_credentials'
        ),

    CONSTRAINT graph_site_url_chk
        CHECK (
            LENGTH(BTRIM(sharepoint_site_url))
            BETWEEN 10 AND 500
        ),

    CONSTRAINT graph_library_chk
        CHECK (
            LENGTH(BTRIM(default_document_library))
            BETWEEN 1 AND 200
        ),

    CONSTRAINT graph_status_chk
        CHECK (
            status IN ('draft', 'verified', 'disabled')
        ),

    CONSTRAINT graph_credential_source_chk
        CHECK (
            credential_source IN (
                'external_airflow',
                'portal_encrypted'
            )
        ),

    CONSTRAINT graph_external_ref_chk
        CHECK (
            external_credential_ref IS NULL
            OR (
                LENGTH(external_credential_ref) BETWEEN 3 AND 150
                AND external_credential_ref ~
                    '^[a-zA-Z0-9_-]+$'
            )
        ),

    CONSTRAINT graph_credential_origin_chk
        CHECK (
            (
                credential_source = 'external_airflow'
                AND credential_envelope IS NULL
                AND encryption_key_version IS NULL
            )
            OR
            (
                credential_source = 'portal_encrypted'
                AND external_credential_ref IS NULL
            )
        ),

    CONSTRAINT graph_credential_pair_chk
        CHECK (
            (
                credential_envelope IS NULL
                AND encryption_key_version IS NULL
            )
            OR
            (
                credential_envelope IS NOT NULL
                AND encryption_key_version IS NOT NULL
            )
        ),

    CONSTRAINT graph_credential_envelope_chk
        CHECK (
            credential_envelope IS NULL
            OR (
                jsonb_typeof(credential_envelope) = 'object'
                AND credential_envelope ? 'ciphertext'
                AND credential_envelope ? 'iv'
                AND credential_envelope ? 'authTag'
                AND credential_envelope ? 'keyVersion'
            )
        ),

    CONSTRAINT graph_last_test_result_chk
        CHECK (
            last_test_result IS NULL
            OR last_test_result IN (
                'passed',
                'failed',
                'unavailable'
            )
        ),

    CONSTRAINT graph_verified_requires_test_chk
        CHECK (
            status <> 'verified'
            OR (
                last_verified_at IS NOT NULL
                AND last_test_result = 'passed'
                AND (
                    (
                        credential_source = 'portal_encrypted'
                        AND credential_envelope IS NOT NULL
                    )
                    OR
                    (
                        credential_source = 'external_airflow'
                        AND external_credential_ref IS NOT NULL
                    )
                )
            )
        )
);

CREATE UNIQUE INDEX
    idx_platform_graph_connection_name_environment
ON public.platform_graph_connections (
    environment,
    lower(connection_name)
);

CREATE INDEX
    idx_platform_graph_connection_status
ON public.platform_graph_connections (
    environment,
    status
);

CREATE INDEX
    idx_platform_graph_credential_expiry
ON public.platform_graph_connections (
    credential_expires_at
)
WHERE credential_expires_at IS NOT NULL;

COMMENT ON TABLE public.platform_graph_connections IS
'DataGene-managed Microsoft Graph connection metadata and encrypted credential envelopes. Restricted to authorised platform administration.';

COMMENT ON COLUMN
    public.platform_graph_connections.credential_envelope IS
'Authenticated encrypted client secret. Never return in an API response.';

-- Explicitly restrict table access.
-- F2B will establish the dedicated runtime role/grants.
REVOKE ALL ON TABLE
    public.platform_graph_connections
FROM PUBLIC;

DO $graph_acl$
DECLARE
    granted_role TEXT;
BEGIN
    FOR granted_role IN
        SELECT DISTINCT pg_get_userbyid(acl.grantee)::TEXT
        FROM pg_class cls
        CROSS JOIN LATERAL aclexplode(
            COALESCE(
                cls.relacl,
                acldefault('r', cls.relowner)
            )
        ) AS acl
        WHERE cls.oid =
            'public.platform_graph_connections'::regclass
          AND acl.grantee <> 0
          AND acl.grantee <> cls.relowner
    LOOP
        EXECUTE format(
            'REVOKE ALL PRIVILEGES ON TABLE '
            || 'public.platform_graph_connections FROM %I',
            granted_role
        );
    END LOOP;
END;
$graph_acl$;

INSERT INTO public.schema_migrations(migration_id,checksum_sha256,source_commit,target_database,description) VALUES('030_platform_graph_connections.sql','155eacdf521400a478db24a6f3f657d73302c577d44f23d26d0d179533af24bb','6b9d68e54df780c79b3c463d347e4315a67dfdd9','datagene_platform_prod','G3C-05B2A isolated candidate; historical source SHA256 dad88567eb7da36cd30d9ca2601dad0551cfed9627d09fde78e222569c632aa7');
-- Rehearsal candidate adapted from SHA256 37d3490f588f1462b232f5d36721ebefd71597f62afe3fe777ccb0c6dc0f0c71
-- DataGene Portal
-- F2A-R1A: reusable Graph connection association
-- Production-first migration
--
-- Existing source configurations remain valid.
-- No existing connection or source is reassigned.
-- No credential values are stored here.


SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';

ALTER TABLE public.platform_graph_connections
    ALTER COLUMN sharepoint_site_url DROP NOT NULL,
    ALTER COLUMN default_document_library DROP NOT NULL;

ALTER TABLE public.data_source_extraction_configs
    ADD COLUMN graph_connection_id uuid NULL;

ALTER TABLE public.data_source_extraction_configs
    ADD CONSTRAINT fk_data_source_extraction_graph_connection
    FOREIGN KEY (graph_connection_id)
    REFERENCES public.platform_graph_connections(id)
    ON DELETE RESTRICT;

CREATE INDEX idx_data_source_extraction_graph_connection
    ON public.data_source_extraction_configs
    (graph_connection_id)
    WHERE graph_connection_id IS NOT NULL;


-- Explicit authorisation for reusing Graph connections.
-- A connection is not automatically available to all workspaces.
-- Grants do not imply the credential itself is verified.

CREATE TABLE public.platform_graph_connection_grants (
    graph_connection_id uuid NOT NULL
        REFERENCES public.platform_graph_connections(id)
        ON DELETE RESTRICT,

    tenant_id uuid NOT NULL
        REFERENCES public.tenants(id)
        ON DELETE RESTRICT,

    sharepoint_site_url text NOT NULL,
    document_library text NOT NULL,
    allowed_folder_prefix text NOT NULL,

    can_verify boolean NOT NULL DEFAULT true,
    can_extract boolean NOT NULL DEFAULT false,
    enabled boolean NOT NULL DEFAULT false,

    created_at timestamptz NOT NULL DEFAULT NOW(),
    updated_at timestamptz NOT NULL DEFAULT NOW(),

    CONSTRAINT pk_platform_graph_connection_grants
        PRIMARY KEY (
            graph_connection_id,
            tenant_id,
            sharepoint_site_url,
            document_library,
            allowed_folder_prefix
        ),

    CONSTRAINT chk_graph_grant_site_https
        CHECK (
            sharepoint_site_url LIKE 'https://%'
            AND length(sharepoint_site_url) <= 500
        ),

    CONSTRAINT chk_graph_grant_library
        CHECK (
            length(trim(document_library)) BETWEEN 1 AND 200
        ),

    CONSTRAINT chk_graph_grant_folder
        CHECK (
            allowed_folder_prefix LIKE '/%'
            AND allowed_folder_prefix <> '/'
            AND length(allowed_folder_prefix) <= 1000
            AND position('..' IN allowed_folder_prefix) = 0
            AND position('//' IN allowed_folder_prefix) = 0
            AND position('\\' IN allowed_folder_prefix) = 0
        )
);

CREATE INDEX idx_graph_connection_grants_workspace
    ON public.platform_graph_connection_grants (
        tenant_id,
        graph_connection_id
    )
    WHERE enabled = true;

-- No automatic workspace grants are created.
-- Existing Geelus registrations remain unchanged.
-- An authorised service must explicitly assign and enable grants.

INSERT INTO public.schema_migrations(migration_id,checksum_sha256,source_commit,target_database,description) VALUES('031_graph_connection_source_relationship.sql','3a41e12071743d87497efc5f2a923d426e097b2e9e88359652382605d0c02e1a','6b9d68e54df780c79b3c463d347e4315a67dfdd9','datagene_platform_prod','G3C-05B2A isolated candidate; historical source SHA256 37d3490f588f1462b232f5d36721ebefd71597f62afe3fe777ccb0c6dc0f0c71');
-- Rehearsal candidate adapted from SHA256 e71f6b518447333b2ecf48fcbd71178ad34de486353c7ef39b2de431b79e6493
-- DataGene F2-06D7B
-- General Microsoft Graph workspace authorisation.
-- Production migration; apply separately on VM2.
--
-- Existing SharePoint resource grants remain unchanged.
-- No workspace is granted access automatically.


CREATE TABLE public.platform_graph_workspace_authorizations (
    graph_connection_id uuid NOT NULL
        REFERENCES public.platform_graph_connections(id)
        ON DELETE RESTRICT,

    tenant_id uuid NOT NULL
        REFERENCES public.tenants(id)
        ON DELETE RESTRICT,

    enabled boolean NOT NULL DEFAULT false,
    can_verify boolean NOT NULL DEFAULT true,
    can_extract boolean NOT NULL DEFAULT false,

    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),

    CONSTRAINT pk_graph_workspace_authorizations
        PRIMARY KEY (graph_connection_id, tenant_id),

    CONSTRAINT chk_graph_workspace_extract_disabled
        CHECK (can_extract = false)
);

CREATE INDEX idx_graph_workspace_authorizations_tenant
    ON public.platform_graph_workspace_authorizations
    (tenant_id, enabled);

COMMENT ON TABLE
    public.platform_graph_workspace_authorizations
IS
    'General workspace-to-Graph authorisation. '
    'Separate from SharePoint resource grants. '
    'No automatic authorisation or extraction.';

INSERT INTO public.schema_migrations(migration_id,checksum_sha256,source_commit,target_database,description) VALUES('032_graph_workspace_authorizations.sql','785bd1adf4e8af6e0395e48a26c5bceb19ed08e70fdece170be128b8e2a45842','6b9d68e54df780c79b3c463d347e4315a67dfdd9','datagene_platform_prod','G3C-05B2A isolated candidate; historical source SHA256 e71f6b518447333b2ecf48fcbd71178ad34de486353c7ef39b2de431b79e6493');
-- Rehearsal candidate adapted from SHA256 eca5cc82134e9377bbcb18f5eb6899ba6d2cbf45a8d14adcf0257d59c4879b65
-- DataGene Portal
-- F2-06D7C-2F
-- Microsoft Graph credential expiry audit history
-- Production migration; production requires separate approval.
--
-- This table records credential expiry metadata changes only.
-- Do not store client secrets, access tokens or secret values.


CREATE TABLE public.platform_graph_credential_expiry_events (
    id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,

    graph_connection_id UUID NOT NULL
        REFERENCES public.platform_graph_connections(id)
        ON DELETE RESTRICT,

    event_kind TEXT NOT NULL
        CHECK (event_kind IN ('registered', 'updated')),

    previous_expires_at TIMESTAMPTZ,
    new_expires_at TIMESTAMPTZ,

    changed_by_user_id UUID NOT NULL
        REFERENCES public.users(id)
        ON DELETE RESTRICT,

    changed_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    change_source TEXT NOT NULL DEFAULT 'manual'
        CHECK (change_source = 'manual'),

    CONSTRAINT graph_expiry_event_change_chk
        CHECK (
            (
                event_kind = 'registered'
                AND previous_expires_at IS NULL
                AND new_expires_at IS NOT NULL
            )
            OR
            (
                event_kind = 'updated'
                AND previous_expires_at
                    IS DISTINCT FROM new_expires_at
            )
        )
);

CREATE INDEX idx_graph_expiry_events_connection_time
ON public.platform_graph_credential_expiry_events (
    graph_connection_id,
    changed_at DESC,
    id DESC
);

CREATE INDEX idx_graph_expiry_events_actor
ON public.platform_graph_credential_expiry_events (
    changed_by_user_id,
    changed_at DESC
);

COMMENT ON TABLE
    public.platform_graph_credential_expiry_events IS
'Immutable application-managed history of manual Microsoft Graph credential expiry metadata changes. No secrets.';

COMMENT ON COLUMN
    public.platform_graph_credential_expiry_events.changed_by_user_id IS
'Authenticated platform administrator responsible for the metadata change.';

REVOKE ALL ON
    public.platform_graph_credential_expiry_events
FROM PUBLIC;

REVOKE ALL ON SEQUENCE
    public.platform_graph_credential_expiry_events_id_seq
FROM PUBLIC;

INSERT INTO public.schema_migrations(migration_id,checksum_sha256,source_commit,target_database,description) VALUES('033_graph_credential_expiry_audit.sql','fc167bdcdba5bfc3bdfbac29917f43ca9d6d64aafc58740409c00556714f7b31','6b9d68e54df780c79b3c463d347e4315a67dfdd9','datagene_platform_prod','G3C-05B2A isolated candidate; historical source SHA256 eca5cc82134e9377bbcb18f5eb6899ba6d2cbf45a8d14adcf0257d59c4879b65');
-- Rehearsal candidate adapted from SHA256 0aad675fba09f0ac07ae800369afce52b09b9d8f1e1f8dfd984464a5a79dbacc
-- F2-06D7C-2G-11F
-- Production-first security hardening.
-- Extraction remains unavailable in this phase.
-- Apply only after separately validating Production DB state.


ALTER TABLE public.platform_graph_connection_grants
    ADD CONSTRAINT chk_graph_grant_extract_disabled
    CHECK (can_extract = false);

COMMENT ON CONSTRAINT chk_graph_grant_extract_disabled
ON public.platform_graph_connection_grants
IS 'F2: Graph folder grants cannot enable extraction.';

INSERT INTO public.schema_migrations(migration_id,checksum_sha256,source_commit,target_database,description) VALUES('034_graph_grant_extraction_guard.sql','3d27f20eb0360bb2c506174c2f7c5ca925523276607b8376fab3c051762747aa','6b9d68e54df780c79b3c463d347e4315a67dfdd9','datagene_platform_prod','G3C-05B2A isolated candidate; historical source SHA256 0aad675fba09f0ac07ae800369afce52b09b9d8f1e1f8dfd984464a5a79dbacc');
-- Rehearsal candidate adapted from SHA256 d1445daf108632c4be760dc617c29b6f186dd81f0484dba7546e93177acf8686
-- F2-S5B-8: Last folder-access verification for a saved source.
-- Configuration only. No extraction or scheduling.

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';

ALTER TABLE public.data_source_extraction_configs
  ADD COLUMN folder_verification_status text
    NOT NULL DEFAULT 'not_tested',
  ADD COLUMN folder_verification_checked_at timestamptz,
  ADD COLUMN folder_verification_code text;

ALTER TABLE public.data_source_extraction_configs
  ADD CONSTRAINT chk_source_folder_verification_status
  CHECK (
    folder_verification_status IN (
      'not_tested',
      'verified',
      'failed'
    )
  );

INSERT INTO public.schema_migrations(migration_id,checksum_sha256,source_commit,target_database,description) VALUES('035_flat_file_folder_verification.sql','46e48ab3d85fd30b922441f62e73048b9591506317085a5de10d3d0e63d7c65c','6b9d68e54df780c79b3c463d347e4315a67dfdd9','datagene_platform_prod','G3C-05B2A isolated candidate; historical source SHA256 d1445daf108632c4be760dc617c29b6f186dd81f0484dba7546e93177acf8686');
-- Rehearsal candidate adapted from SHA256 073bdad976ccad9fefd006ac9b3a8c86698d28b6c4cb46cc1fb78565ddfeb274
-- DataGene Portal
-- F2-S5C-15: Mandatory Graph connection for Flat File Sources.
-- Production-first migration.
-- Production requires separate approval.
-- Configuration only. No extraction or scheduling.
--
-- Preserve the existing foreign key and ON DELETE RESTRICT.
-- No existing rows are updated, deleted or backfilled.
-- Reject the migration if any Graph connection is NULL.


SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';

ALTER TABLE public.data_source_extraction_configs
    ALTER COLUMN graph_connection_id SET NOT NULL;

INSERT INTO public.schema_migrations(migration_id,checksum_sha256,source_commit,target_database,description) VALUES('036_require_source_graph_connection.sql','1f4dac52a9eb72e14a6a74d906ac01a98bc114cae9576d49517c603ea2324bd4','6b9d68e54df780c79b3c463d347e4315a67dfdd9','datagene_platform_prod','G3C-05B2A isolated candidate; historical source SHA256 073bdad976ccad9fefd006ac9b3a8c86698d28b6c4cb46cc1fb78565ddfeb274');
-- Rehearsal candidate adapted from SHA256 bf3a77d53ab1c14e2a19326a99395d4ef5773df772a70fcee894b1294c0c11e6
-- DataGene Portal
-- G3A: Microsoft Graph managed credential foundation.
--
-- Add optional Azure credential identifier.
-- Introduce an internal credential revision.
-- Extend credential history for secret replacement.
--
-- Existing connection IDs and authorisations remain intact.
-- Existing credential envelopes are not rewritten.
-- No extraction permissions are enabled.
-- No Airflow configuration is changed.


SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';

ALTER TABLE public.platform_graph_connections

    ADD COLUMN azure_secret_id UUID NULL,

    ADD COLUMN credential_revision BIGINT
        NOT NULL DEFAULT 1,

    ADD CONSTRAINT graph_credential_revision_chk
        CHECK (credential_revision >= 1);

COMMENT ON COLUMN
    public.platform_graph_connections.azure_secret_id
IS
    'Optional Microsoft Entra Secret ID. '
    'Metadata only; not used for authentication.';

COMMENT ON COLUMN
    public.platform_graph_connections.credential_revision
IS
    'Internal credential generation. '
    'Increment atomically on successful replacement. '
    'Used to reject stale verification evidence.';

-- Confirm the original event constraint before replacing it.
-- Resolve the actual generated constraint name from PostgreSQL.

DO $graph_event_constraint$
DECLARE
    constraint_name TEXT;
    constraint_count INTEGER;
BEGIN

    SELECT
        COUNT(*),
        MIN(conname)
    INTO
        constraint_count,
        constraint_name
    FROM pg_constraint
    WHERE conrelid =
        'public.platform_graph_credential_expiry_events'::regclass
      AND contype = 'c'
      AND pg_get_constraintdef(oid) LIKE '%event_kind%'
      AND pg_get_constraintdef(oid) LIKE '%registered%'
      AND pg_get_constraintdef(oid) LIKE '%updated%'
      AND pg_get_constraintdef(oid) NOT LIKE '%previous_expires_at%'
      AND pg_get_constraintdef(oid) NOT LIKE '%new_expires_at%';

    IF constraint_count <> 1 THEN
        RAISE EXCEPTION
            'Unexpected Graph credential event constraint.';
    END IF;

    EXECUTE format(
        'ALTER TABLE '
        'public.platform_graph_credential_expiry_events '
        'DROP CONSTRAINT %I',
        constraint_name
    );

END;
$graph_event_constraint$;

ALTER TABLE public.platform_graph_credential_expiry_events

    ADD CONSTRAINT graph_credential_event_kind_chk
        CHECK (
            event_kind IN (
                'registered',
                'updated',
                'replaced'
            )
        );

ALTER TABLE public.platform_graph_credential_expiry_events

    DROP CONSTRAINT graph_expiry_event_change_chk,

    ADD CONSTRAINT graph_expiry_event_change_chk
        CHECK (
            (
                event_kind = 'registered'
                AND previous_expires_at IS NULL
                AND new_expires_at IS NOT NULL
            )
            OR
            (
                event_kind = 'updated'
                AND previous_expires_at
                    IS DISTINCT FROM new_expires_at
            )
            OR
            (
                event_kind = 'replaced'
                AND new_expires_at IS NOT NULL
            )
        );

COMMENT ON TABLE
    public.platform_graph_credential_expiry_events
IS
    'Application-managed history of Graph credential '
    'registration, expiry metadata changes and successful '
    'secret replacement. Never store secret values.';

INSERT INTO public.schema_migrations(migration_id,checksum_sha256,source_commit,target_database,description) VALUES('037_graph_managed_credentials.sql','9a53f7a3c39a3ea6262ddff81bfe49766ce8ac994dfbcbd0ed4ccebd2aaa7578','92863a499c29273057a8e298a1b3b448b6376474','datagene_platform_prod','G3C-05B2A isolated candidate; historical source SHA256 bf3a77d53ab1c14e2a19326a99395d4ef5773df772a70fcee894b1294c0c11e6');
-- Rehearsal candidate adapted from SHA256 e57e5832b37f057e1147780e800dc1a7f08fa0986ac12ecf790ef305a2d9e4a8
-- DataGene Portal
-- G3B: Flat File Source foundation.
--
-- Multiple sources per workspace are already supported.
-- Introduce global folder uniqueness, physical SharePoint
-- identifiers, approval metadata and XLSX registration.
--
-- No changes to Graph credentials or existing workspace IDs.


SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';

-- Explicit source approval metadata.

ALTER TABLE public.data_source_registrations

    ADD COLUMN approved_by_user_id UUID
        REFERENCES public.users(id)
        ON DELETE RESTRICT,

    ADD COLUMN approved_at TIMESTAMPTZ,

    ADD CONSTRAINT chk_source_approval_metadata_pair
        CHECK (
            (approved_at IS NULL)
            =
            (approved_by_user_id IS NULL)
        );

-- Graph-resolved folder identity.

ALTER TABLE public.data_source_extraction_configs

    ADD COLUMN sharepoint_tenant_id UUID,

    ADD COLUMN sharepoint_site_id TEXT,

    ADD COLUMN sharepoint_drive_id TEXT,

    ADD COLUMN sharepoint_folder_id TEXT,

    ADD COLUMN verified_credential_revision BIGINT,

    ADD CONSTRAINT chk_source_physical_folder_identity
        CHECK (
            (
                sharepoint_tenant_id IS NULL
                AND sharepoint_site_id IS NULL
                AND sharepoint_drive_id IS NULL
                AND sharepoint_folder_id IS NULL
            )
            OR
            (
                sharepoint_tenant_id IS NOT NULL
                AND sharepoint_site_id IS NOT NULL
                AND sharepoint_drive_id IS NOT NULL
                AND sharepoint_folder_id IS NOT NULL
                AND length(btrim(sharepoint_site_id))
                    BETWEEN 1 AND 1024
                AND length(btrim(sharepoint_drive_id))
                    BETWEEN 1 AND 1024
                AND length(btrim(sharepoint_folder_id))
                    BETWEEN 1 AND 1024
            )
        ),

    ADD CONSTRAINT chk_source_verified_credential_revision
        CHECK (
            verified_credential_revision IS NULL
            OR verified_credential_revision >= 1
        );

-- Protect against duplicate configured folder paths.
-- This index is intentionally independent of workspace,
-- source type, connection and file pattern.

CREATE UNIQUE INDEX
    uq_flat_file_source_normalised_folder

ON public.data_source_extraction_configs (
    lower(rtrim(btrim(sharepoint_site_url), '/')),
    lower(btrim(document_library)),
    lower(rtrim(btrim(source_folder_path), '/'))
);

-- Protect the resolved physical folder identity.
-- Different connection IDs cannot bypass this constraint.
-- Drafts may have no resolved identity until verification.

CREATE UNIQUE INDEX
    uq_flat_file_source_physical_folder

ON public.data_source_extraction_configs (
    sharepoint_tenant_id,
    sharepoint_site_id,
    sharepoint_drive_id,
    sharepoint_folder_id
)

WHERE sharepoint_folder_id IS NOT NULL;

-- Support the actual Geelus XLSX source format.
-- CSV remains supported.
-- The API must validate format-specific configuration.

ALTER TABLE public.data_source_extraction_configs

    DROP CONSTRAINT data_source_format_check,

    ADD CONSTRAINT data_source_format_check
        CHECK (file_format IN ('csv', 'xlsx'));

COMMENT ON COLUMN
    public.data_source_registrations.approved_at
IS
    'Timestamp of explicit source-level operational approval.';

COMMENT ON COLUMN
    public.data_source_registrations.approved_by_user_id
IS
    'Platform user responsible for source-level approval.';

COMMENT ON COLUMN
    public.data_source_extraction_configs.sharepoint_folder_id
IS
    'Physical folder identifier resolved through Microsoft Graph.';

COMMENT ON COLUMN
    public.data_source_extraction_configs.verified_credential_revision
IS
    'Graph credential revision used for folder verification.';

INSERT INTO public.schema_migrations(migration_id,checksum_sha256,source_commit,target_database,description) VALUES('038_flat_file_source_foundation.sql','7fbc0d3815808b1a0499b69107a1170da3466551b36b641206ce4e33791612fd','7f5a34b351637b034c6de1f564696e7c9f96fce4','datagene_platform_prod','G3C-05B2A isolated candidate; historical source SHA256 e57e5832b37f057e1147780e800dc1a7f08fa0986ac12ecf790ef305a2d9e4a8');
-- Rehearsal candidate adapted from SHA256 0a13c6feba4d227cb4e8aaf1d60910b99f0e98b402982dc32385a6cd2fdbff02
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';

-- Candidate only. Requires migration rehearsal.

CREATE FUNCTION public.invalidate_graph_source_verification()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, public
AS $$
BEGIN

    IF
        NEW.credential_revision IS DISTINCT FROM
            OLD.credential_revision
        OR NEW.credential_envelope IS DISTINCT FROM
            OLD.credential_envelope
        OR NEW.credential_expires_at IS DISTINCT FROM
            OLD.credential_expires_at
        OR NEW.encryption_key_version IS DISTINCT FROM
            OLD.encryption_key_version
        OR NEW.azure_secret_id IS DISTINCT FROM
            OLD.azure_secret_id
        OR NEW.application_client_id IS DISTINCT FROM
            OLD.application_client_id
        OR NEW.entra_tenant_id IS DISTINCT FROM
            OLD.entra_tenant_id
        OR NEW.credential_source IS DISTINCT FROM
            OLD.credential_source
        OR NEW.external_credential_ref IS DISTINCT FROM
            OLD.external_credential_ref
        OR NEW.environment IS DISTINCT FROM
            OLD.environment
        OR NEW.sharepoint_site_url IS DISTINCT FROM
            OLD.sharepoint_site_url
        OR NEW.default_document_library IS DISTINCT FROM
            OLD.default_document_library
        OR (
            OLD.status = 'verified'
            AND NEW.status <> 'verified'
        )
        OR (
            OLD.last_test_result = 'passed'
            AND NEW.last_test_result IS DISTINCT FROM 'passed'
        )
    THEN

        -- Pause active sources before invalidating
        -- their verification evidence.

        UPDATE public.data_source_registrations r
        SET status = 'paused',
            approved_at = NULL,
            approved_by_user_id = NULL,
            updated_at = clock_timestamp()
        WHERE r.status = 'active'
          AND EXISTS (
              SELECT 1
              FROM public.data_source_extraction_configs c
              WHERE c.registration_id = r.id
                AND c.graph_connection_id = NEW.id
          );

        -- Preserve physical folder identifiers.
        -- Access verification and ownership are separate.

        UPDATE public.data_source_extraction_configs c
        SET folder_verification_status = 'not_tested',
            folder_verification_checked_at = NULL,
            folder_verification_code = NULL,
            verified_credential_revision = NULL,
            updated_at = clock_timestamp()
        WHERE c.graph_connection_id = NEW.id;

    END IF;

    RETURN NEW;

END;
$$;

CREATE TRIGGER trg_graph_source_verification_invalidation
AFTER UPDATE
ON public.platform_graph_connections
FOR EACH ROW
EXECUTE FUNCTION public.invalidate_graph_source_verification();

-- Reset access verification whenever the configured
-- location or assigned connection changes.

CREATE FUNCTION public.reset_source_verification_on_edit()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, public
AS $$
DECLARE

    location_changed boolean;

BEGIN

    location_changed := (
        NEW.sharepoint_site_url IS DISTINCT FROM
            OLD.sharepoint_site_url
        OR NEW.document_library IS DISTINCT FROM
            OLD.document_library
        OR NEW.source_folder_path IS DISTINCT FROM
            OLD.source_folder_path
    );

    IF location_changed
       OR NEW.graph_connection_id IS DISTINCT FROM
           OLD.graph_connection_id
    THEN

        NEW.folder_verification_status := 'not_tested';
        NEW.folder_verification_checked_at := NULL;
        NEW.folder_verification_code := NULL;
        NEW.verified_credential_revision := NULL;
        NEW.updated_at := clock_timestamp();

        -- A controlled location edit releases the old
        -- association. Changing credentials alone does not.

        IF location_changed THEN

            NEW.sharepoint_tenant_id := NULL;
            NEW.sharepoint_site_id := NULL;
            NEW.sharepoint_drive_id := NULL;
            NEW.sharepoint_folder_id := NULL;

        ELSE

            NEW.sharepoint_tenant_id :=
                OLD.sharepoint_tenant_id;

            NEW.sharepoint_site_id :=
                OLD.sharepoint_site_id;

            NEW.sharepoint_drive_id :=
                OLD.sharepoint_drive_id;

            NEW.sharepoint_folder_id :=
                OLD.sharepoint_folder_id;

        END IF;

    END IF;

    RETURN NEW;

END;
$$;

CREATE TRIGGER trg_source_verification_reset_on_edit
BEFORE UPDATE
ON public.data_source_extraction_configs
FOR EACH ROW
EXECUTE FUNCTION public.reset_source_verification_on_edit();

COMMENT ON FUNCTION
    public.invalidate_graph_source_verification()
IS
    'Invalidate dependent source access evidence after Graph identity or credential changes, retaining physical folder reservations.';

COMMENT ON FUNCTION
    public.reset_source_verification_on_edit()
IS
    'Reset access verification on source location or connection changes.';

INSERT INTO public.schema_migrations(migration_id,checksum_sha256,source_commit,target_database,description) VALUES('039_flat_file_source_lifecycle.sql','a75f58c41497dd750e68204146796f108f3f9315a313da61c07f9f5a3a972311','7f5a34b351637b034c6de1f564696e7c9f96fce4','datagene_platform_prod','G3C-05B2A isolated candidate; historical source SHA256 0a13c6feba4d227cb4e8aaf1d60910b99f0e98b402982dc32385a6cd2fdbff02');
-- Rehearsal candidate adapted from SHA256 c8daea7c1450d895bbf3c47a6ae572995192676d5a6720a3dba42e10b2353469
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';

-- Candidate migration. Do not apply to live environments
-- before isolated database and role acceptance.

-- 1. Permanent status-transition history.

CREATE TABLE public.data_source_lifecycle_events (

    id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,

    registration_id UUID NOT NULL
        REFERENCES public.data_source_registrations(id)
        ON DELETE RESTRICT,

    previous_status TEXT NOT NULL,

    new_status TEXT NOT NULL,

    event_kind TEXT NOT NULL
        CHECK (
            event_kind IN (
                'source_approved',
                'source_paused',
                'source_returned_to_draft',
                'source_disabled',
                'status_changed'
            )
        ),

    actor_user_id UUID
        REFERENCES public.users(id)
        ON DELETE RESTRICT,

    previous_approved_by_user_id UUID
        REFERENCES public.users(id)
        ON DELETE RESTRICT,

    previous_approved_at TIMESTAMPTZ,

    new_approved_by_user_id UUID
        REFERENCES public.users(id)
        ON DELETE RESTRICT,

    new_approved_at TIMESTAMPTZ,

    occurred_at TIMESTAMPTZ NOT NULL
        DEFAULT clock_timestamp()

);

CREATE INDEX ix_source_lifecycle_events_registration
ON public.data_source_lifecycle_events (
    registration_id,
    occurred_at DESC,
    id DESC
);

-- 2. Capture lifecycle transitions atomically.

CREATE FUNCTION public.record_source_lifecycle_event()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, public
AS $$
DECLARE

    event_name TEXT;

    event_actor UUID;

    actor_setting TEXT;

BEGIN

    IF NEW.status IS NOT DISTINCT FROM OLD.status THEN

        RETURN NEW;

    END IF;

    event_actor := NULL;

    IF NEW.status = 'active' THEN

        event_name := 'source_approved';

        event_actor := NEW.approved_by_user_id;

    ELSIF NEW.status = 'paused' THEN

        event_name := 'source_paused';

    ELSIF OLD.status = 'paused'
       AND NEW.status = 'draft'
    THEN

        event_name := 'source_returned_to_draft';

    ELSIF NEW.status = 'disabled' THEN

        event_name := 'source_disabled';

    ELSE

        event_name := 'status_changed';

    END IF;

    IF event_actor IS NULL THEN

        actor_setting := NULLIF(
            current_setting(
                'datagene.lifecycle_actor_id',
                true
            ),
            ''
        );

        IF actor_setting IS NOT NULL THEN

            event_actor := actor_setting::UUID;

        END IF;

    END IF;

    INSERT INTO public.data_source_lifecycle_events (
        registration_id,
        previous_status,
        new_status,
        event_kind,
        actor_user_id,
        previous_approved_by_user_id,
        previous_approved_at,
        new_approved_by_user_id,
        new_approved_at
    )
    VALUES (
        NEW.id,
        OLD.status,
        NEW.status,
        event_name,
        event_actor,
        OLD.approved_by_user_id,
        OLD.approved_at,
        NEW.approved_by_user_id,
        NEW.approved_at
    );

    RETURN NEW;

END;
$$;

CREATE TRIGGER trg_record_source_lifecycle_event
AFTER UPDATE OF status
ON public.data_source_registrations
FOR EACH ROW
EXECUTE FUNCTION public.record_source_lifecycle_event();

-- 3. Current approval must be consistent with source status.

ALTER TABLE public.data_source_registrations

ADD CONSTRAINT chk_active_source_has_approval

CHECK (
    status <> 'active'
    OR (
        approved_by_user_id IS NOT NULL
        AND approved_at IS NOT NULL
    )
),

ADD CONSTRAINT chk_inactive_source_has_no_approval

CHECK (
    status = 'active'
    OR (
        approved_by_user_id IS NULL
        AND approved_at IS NULL
    )
);

-- 4. Current verified evidence must be complete.
-- Physical identifiers may remain reserved when not verified.

ALTER TABLE public.data_source_extraction_configs

ADD CONSTRAINT chk_verified_source_has_complete_evidence

CHECK (
    folder_verification_status <> 'verified'
    OR (
        folder_verification_checked_at IS NOT NULL
        AND folder_verification_code IS NULL
        AND verified_credential_revision IS NOT NULL
        AND verified_credential_revision >= 1
        AND sharepoint_tenant_id IS NOT NULL
        AND sharepoint_site_id IS NOT NULL
        AND sharepoint_drive_id IS NOT NULL
        AND sharepoint_folder_id IS NOT NULL
    )
),

ADD CONSTRAINT chk_unverified_source_has_no_revision

CHECK (
    folder_verification_status = 'verified'
    OR verified_credential_revision IS NULL
);

-- 5. Keep physical index keys within conservative
-- UTF-8 byte limits.

ALTER TABLE public.data_source_extraction_configs

ADD CONSTRAINT chk_source_physical_id_byte_limits

CHECK (
    (
        sharepoint_site_id IS NULL
        OR octet_length(sharepoint_site_id) <= 512
    )
    AND (
        sharepoint_drive_id IS NULL
        OR octet_length(sharepoint_drive_id) <= 512
    )
    AND (
        sharepoint_folder_id IS NULL
        OR octet_length(sharepoint_folder_id) <= 512
    )
);

-- Evaluate the normalized index expressions themselves.
-- Their byte lengths can differ from the raw input.

ALTER TABLE public.data_source_extraction_configs

ADD CONSTRAINT chk_source_normalised_key_byte_limit

CHECK (
    octet_length(
        lower(rtrim(btrim(sharepoint_site_url), '/'))
    )
    + octet_length(
        lower(btrim(document_library))
    )
    + octet_length(
        lower(rtrim(btrim(source_folder_path), '/'))
    )
    <= 1800
);

COMMENT ON TABLE public.data_source_lifecycle_events
IS
    'Permanent source status-transition history. System-triggered events may have no interactive actor.';

COMMENT ON CONSTRAINT chk_source_physical_id_byte_limits
ON public.data_source_extraction_configs
IS
    'Conservative physical identifier byte limits aligned with managed Graph folder verification.';

INSERT INTO public.schema_migrations(migration_id,checksum_sha256,source_commit,target_database,description) VALUES('040_flat_file_source_integrity.sql','8596b1a43f5e699c319382f70884f88deda6c1c055a1a638d3a56526a48aac9c','7f5a34b351637b034c6de1f564696e7c9f96fce4','datagene_platform_prod','G3C-05B2A isolated candidate; historical source SHA256 c8daea7c1450d895bbf3c47a6ae572995192676d5a6720a3dba42e10b2353469');
-- Rehearsal candidate adapted from SHA256 ad8d61b02565d78e85326543840e1c98cb482d6f83240de6f997b1860979c858
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';

-- R3: Production registry ownership transition.
-- The deployment role must be able to administer
-- protected registry objects.

DO $$
BEGIN

    IF NOT EXISTS (
        SELECT 1
        FROM pg_roles
        WHERE rolname = 'datagene_platform_prod_user'
    ) THEN

        RAISE EXCEPTION
            'Required Production application role is absent';

    END IF;

    IF EXISTS (
        SELECT 1
        FROM pg_roles
        WHERE rolname = 'datagene_platform_prod_user'
          AND (
              rolsuper
              OR rolcreaterole
              OR rolcreatedb
              OR rolreplication
              OR rolbypassrls
          )
    ) THEN

        RAISE EXCEPTION
            'Production application role is privileged';

    END IF;

END;
$$;

ALTER TABLE public.platform_graph_connections
    OWNER TO postgres;

-- Remove PUBLIC grants on the protected registry only.

REVOKE ALL
ON TABLE
    public.data_source_registrations,
    public.data_source_extraction_configs,
    public.platform_graph_connections
FROM PUBLIC;



-- Production security candidate.
-- Requires isolated role and concurrency acceptance.

-- =====================================================
-- A. Protect source lifecycle history
-- =====================================================

ALTER FUNCTION public.record_source_lifecycle_event()
    SECURITY DEFINER;

ALTER FUNCTION public.record_source_lifecycle_event()
    OWNER TO postgres;

ALTER FUNCTION public.record_source_lifecycle_event()
    SET search_path = pg_catalog, pg_temp;

REVOKE ALL
ON FUNCTION public.record_source_lifecycle_event()
FROM PUBLIC;

REVOKE ALL
ON TABLE public.data_source_lifecycle_events
FROM PUBLIC;

REVOKE ALL
ON SEQUENCE public.data_source_lifecycle_events_id_seq
FROM PUBLIC;

-- =====================================================


CREATE FUNCTION public.enforce_registration_identity()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN

    IF NEW.id IS DISTINCT FROM OLD.id
       OR NEW.tenant_id IS DISTINCT FROM OLD.tenant_id
       OR NEW.source_key IS DISTINCT FROM OLD.source_key
    THEN

        RAISE EXCEPTION
            USING ERRCODE = '23514',
                  MESSAGE =
                    'Registered workspace and source identity are immutable';

    END IF;

    RETURN NEW;

END;
$$;

CREATE TRIGGER trg_registration_identity_immutable
BEFORE UPDATE
ON public.data_source_registrations
FOR EACH ROW
EXECUTE FUNCTION public.enforce_registration_identity();

CREATE FUNCTION public.enforce_extraction_config_identity()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN

    IF NEW.id IS DISTINCT FROM OLD.id
       OR NEW.registration_id IS DISTINCT FROM
          OLD.registration_id
    THEN

        RAISE EXCEPTION
            USING ERRCODE = '23514',
                  MESSAGE =
                    'Extraction configuration identity is immutable';

    END IF;

    RETURN NEW;

END;
$$;

CREATE TRIGGER trg_extraction_config_identity_immutable
BEFORE UPDATE
ON public.data_source_extraction_configs
FOR EACH ROW
EXECUTE FUNCTION public.enforce_extraction_config_identity();


-- B. Cross-table active-source integrity
-- =====================================================

CREATE FUNCTION public.assert_active_source_integrity(
    target_registration_id UUID
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN

    PERFORM r.id
    FROM public.data_source_registrations r
    WHERE r.id = target_registration_id
    FOR NO KEY UPDATE;

    PERFORM g.id
    FROM public.platform_graph_connections g
    JOIN public.data_source_extraction_configs c
      ON c.graph_connection_id = g.id
    JOIN public.data_source_registrations r
      ON r.id = c.registration_id
    WHERE r.id = target_registration_id
      AND r.status = 'active'
    FOR NO KEY UPDATE OF g;


    IF EXISTS (

        SELECT 1
        FROM public.data_source_registrations r
        WHERE r.id = target_registration_id
          AND r.status = 'active'

    )
    AND NOT EXISTS (

        SELECT 1
        FROM public.data_source_registrations r

        JOIN public.data_source_extraction_configs c
          ON c.registration_id = r.id

        JOIN public.platform_graph_connections g
          ON g.id = c.graph_connection_id

        WHERE r.id = target_registration_id
          AND r.status = 'active'

          AND r.approved_by_user_id IS NOT NULL
          AND r.approved_at IS NOT NULL

          AND c.folder_verification_status = 'verified'
          AND c.folder_verification_checked_at IS NOT NULL
          AND c.folder_verification_code IS NULL

          AND c.sharepoint_tenant_id = g.entra_tenant_id
          AND c.sharepoint_site_id IS NOT NULL
          AND c.sharepoint_drive_id IS NOT NULL
          AND c.sharepoint_folder_id IS NOT NULL

          AND c.verified_credential_revision =
              g.credential_revision

          AND g.environment = 'prod'
          AND g.status = 'verified'
          AND g.last_test_result = 'passed'
          AND g.credential_source = 'portal_encrypted'
          AND g.external_credential_ref IS NULL
          AND g.credential_envelope IS NOT NULL
          AND g.encryption_key_version IS NOT NULL

          AND (
              g.sharepoint_site_url IS NULL
              OR g.sharepoint_site_url =
                 c.sharepoint_site_url
          )

          AND (
              g.default_document_library IS NULL
              OR g.default_document_library =
                 c.document_library
          )

    )
    THEN

        RAISE EXCEPTION
            USING
                ERRCODE = '23514',
                CONSTRAINT =
                    'chk_active_source_cross_table_integrity',
                MESSAGE =
                    'Active source requires matching current verification evidence';

    END IF;

END;
$$;

CREATE FUNCTION public.check_registration_integrity()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, public
AS $$
BEGIN

    PERFORM public.assert_active_source_integrity(
        NEW.id
    );

    RETURN NEW;

END;
$$;

CREATE CONSTRAINT TRIGGER trg_registration_integrity

AFTER INSERT OR UPDATE
ON public.data_source_registrations

DEFERRABLE INITIALLY DEFERRED

FOR EACH ROW

EXECUTE FUNCTION public.check_registration_integrity();

CREATE FUNCTION public.check_extraction_config_integrity()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, public
AS $$
BEGIN

    IF TG_OP = 'DELETE' THEN

        PERFORM public.assert_active_source_integrity(
            OLD.registration_id
        );

        RETURN OLD;

    END IF;

    IF TG_OP = 'UPDATE'
       AND OLD.registration_id IS DISTINCT FROM
           NEW.registration_id
    THEN

        PERFORM public.assert_active_source_integrity(
            OLD.registration_id
        );

    END IF;

    PERFORM public.assert_active_source_integrity(
        NEW.registration_id
    );

    RETURN NEW;

END;
$$;

CREATE CONSTRAINT TRIGGER trg_extraction_config_integrity

AFTER INSERT OR UPDATE OR DELETE
ON public.data_source_extraction_configs

DEFERRABLE INITIALLY DEFERRED

FOR EACH ROW

EXECUTE FUNCTION public.check_extraction_config_integrity();

-- Existing active registrations must satisfy
-- the new structural integrity requirements.

DO $$
DECLARE

    source_id UUID;

BEGIN

    FOR source_id IN

        SELECT id
        FROM public.data_source_registrations
        WHERE status = 'active'

    LOOP

        PERFORM public.assert_active_source_integrity(
            source_id
        );

    END LOOP;

END;
$$;

-- =====================================================
-- C. Current extraction eligibility
-- =====================================================

-- This view contains operational source metadata.
-- It deliberately does not expose encrypted credentials,
-- client secrets or access tokens.

CREATE VIEW public.eligible_flat_file_sources AS

SELECT

    r.id AS registration_id,

    r.tenant_id AS workspace_id,

    r.source_key,

    r.approved_by_user_id,

    r.approved_at,

    c.graph_connection_id,

    c.sharepoint_site_url,

    c.document_library,

    c.source_folder_path,

    c.file_pattern,

    c.file_format,

    c.extraction_frequency,

    c.sharepoint_tenant_id,

    c.sharepoint_site_id,

    c.sharepoint_drive_id,

    c.sharepoint_folder_id,

    c.verified_credential_revision,

    c.folder_verification_checked_at,

    g.environment,

    g.credential_expires_at

FROM public.data_source_registrations r

JOIN public.data_source_extraction_configs c
  ON c.registration_id = r.id

JOIN public.platform_graph_connections g
  ON g.id = c.graph_connection_id

JOIN public.tenants t
  ON t.id = r.tenant_id

JOIN public.data_source_types s
  ON s.source_key = r.source_key

WHERE r.status = 'active'

  AND g.environment = 'prod'

  AND r.approved_at IS NOT NULL
  AND r.approved_at <= clock_timestamp()
  AND r.approved_by_user_id IS NOT NULL

  AND t.status = 'active'
  AND s.enabled = true

  AND c.delivery_method = 'sharepoint'
  AND c.file_format IN ('csv', 'xlsx')

  AND c.folder_verification_status = 'verified'

  AND c.folder_verification_checked_at IS NOT NULL

  AND c.folder_verification_checked_at <=
      clock_timestamp()

  AND c.folder_verification_code IS NULL

  AND c.sharepoint_tenant_id = g.entra_tenant_id

  AND c.sharepoint_site_id IS NOT NULL
  AND c.sharepoint_drive_id IS NOT NULL
  AND c.sharepoint_folder_id IS NOT NULL

  AND c.verified_credential_revision =
      g.credential_revision

  AND g.status = 'verified'
  AND g.last_test_result = 'passed'

  AND g.credential_source = 'portal_encrypted'
  AND g.external_credential_ref IS NULL

  AND g.credential_envelope IS NOT NULL
  AND g.encryption_key_version IS NOT NULL

  AND g.credential_expires_at >
      clock_timestamp()

  AND (
      g.sharepoint_site_url IS NULL
      OR g.sharepoint_site_url =
         c.sharepoint_site_url
  )

  AND (
      g.default_document_library IS NULL
      OR g.default_document_library =
         c.document_library
  );

REVOKE ALL
ON public.eligible_flat_file_sources
FROM PUBLIC;

COMMENT ON VIEW public.eligible_flat_file_sources
IS
    'Current extraction eligibility metadata. Consumers must enforce environment and workspace scope and revalidate eligibility before extraction.';

-- =====================================================
-- D. Production application-role permissions
-- =====================================================

-- Skip only when the real application role has not yet
-- been created in an isolated rehearsal environment.
-- Rehearsal acceptance must subsequently exercise these
-- exact grants using a non-owner, non-superuser role.

DO $$
DECLARE

    application_role TEXT :=
        'datagene_platform_prod_user';

    role_is_privileged BOOLEAN;

BEGIN

    IF NOT EXISTS (

        SELECT 1
        FROM pg_roles
        WHERE rolname = application_role

    ) THEN

        RAISE EXCEPTION
            'Required Production application role is absent';

    END IF;

    SELECT
        rolsuper
        OR rolcreaterole
        OR rolcreatedb
        OR rolreplication
        OR rolbypassrls

    INTO STRICT role_is_privileged

    FROM pg_roles

    WHERE rolname = application_role;

    IF role_is_privileged THEN

        RAISE EXCEPTION
            'Application role has elevated cluster privileges';

    END IF;

    IF EXISTS (

        SELECT 1
        FROM pg_class c
        JOIN pg_namespace n
          ON n.oid = c.relnamespace
        JOIN pg_roles p
          ON p.oid = c.relowner

        WHERE n.nspname = 'public'

          AND c.relname IN (
              'data_source_registrations',
              'data_source_extraction_configs',
              'platform_graph_connections',
              'data_source_lifecycle_events',
              'eligible_flat_file_sources'
          )

          AND pg_has_role(
              application_role,
              p.rolname,
              'MEMBER'
          )

    ) THEN

        RAISE EXCEPTION
            'Application role owns or can assume ownership of protected objects';

    END IF;

    EXECUTE format(

        'REVOKE DELETE, TRUNCATE, TRIGGER, REFERENCES
         ON TABLE
           public.data_source_registrations,
           public.data_source_extraction_configs,
           public.platform_graph_connections
         FROM %I',

        application_role

    );

    EXECUTE format(

        'GRANT SELECT, INSERT, UPDATE
         ON TABLE
           public.data_source_registrations,
           public.data_source_extraction_configs,
           public.platform_graph_connections
         TO %I',

        application_role

    );

    EXECUTE format(

        'REVOKE ALL
         ON TABLE public.data_source_lifecycle_events
         FROM %I',

        application_role

    );

    EXECUTE format(

        'REVOKE ALL
         ON SEQUENCE
           public.data_source_lifecycle_events_id_seq
         FROM %I',

        application_role

    );

    EXECUTE format(

        'GRANT SELECT
         ON TABLE public.data_source_lifecycle_events
         TO %I',

        application_role

    );

    EXECUTE format(

        'GRANT SELECT
         ON public.eligible_flat_file_sources
         TO %I',

        application_role

    );

    EXECUTE format(

        'REVOKE ALL
         ON FUNCTION
           public.record_source_lifecycle_event()
         FROM %I',

        application_role

    );

    RAISE NOTICE
        'Production application-role restrictions prepared';

END;
$$;



-- R3: Effective permissions, not only direct grants.

DO $$
DECLARE

    object_name TEXT;
    privilege_name TEXT;
    application_role TEXT :=
        'datagene_platform_prod_user';

BEGIN

    FOREACH object_name IN ARRAY ARRAY[
        'public.data_source_registrations',
        'public.data_source_extraction_configs',
        'public.platform_graph_connections'
    ]
    LOOP

        FOREACH privilege_name IN ARRAY ARRAY[
            'DELETE',
            'TRUNCATE',
            'TRIGGER',
            'REFERENCES'
        ]
        LOOP

            IF has_table_privilege(
                application_role,
                object_name,
                privilege_name
            ) THEN

                RAISE EXCEPTION
                    'Unexpected effective privilege: % on %',
                    privilege_name,
                    object_name;

            END IF;

        END LOOP;

        FOREACH privilege_name IN ARRAY ARRAY[
            'SELECT', 'INSERT', 'UPDATE'
        ]
        LOOP

            IF NOT has_table_privilege(
                application_role,
                object_name,
                privilege_name
            ) THEN

                RAISE EXCEPTION
                    'Required operational privilege missing: % on %',
                    privilege_name,
                    object_name;

            END IF;

        END LOOP;

    END LOOP;

    FOREACH privilege_name IN ARRAY ARRAY[
        'INSERT',
        'UPDATE',
        'DELETE',
        'TRUNCATE',
        'TRIGGER',
        'REFERENCES'
    ]
    LOOP

        IF has_table_privilege(
            application_role,
            'public.data_source_lifecycle_events',
            privilege_name
        ) THEN

            RAISE EXCEPTION
                'Unexpected audit table privilege: %',
                privilege_name;

        END IF;

    END LOOP;

    IF has_any_column_privilege(
        application_role,
        'public.data_source_lifecycle_events',
        'INSERT'
    )
    OR has_any_column_privilege(
        application_role,
        'public.data_source_lifecycle_events',
        'UPDATE'
    )
    THEN

        RAISE EXCEPTION
            'Unexpected audit column write privilege';

    END IF;

    IF has_function_privilege(
        application_role,
        'public.record_source_lifecycle_event()',
        'EXECUTE'
    ) THEN

        RAISE EXCEPTION
            'Unexpected direct audit function execution privilege';

    END IF;

    IF has_sequence_privilege(
        application_role,
        'public.data_source_lifecycle_events_id_seq',
        'USAGE'
    )
    OR has_sequence_privilege(
        application_role,
        'public.data_source_lifecycle_events_id_seq',
        'UPDATE'
    )
    THEN

        RAISE EXCEPTION
            'Unexpected lifecycle sequence mutation privilege';

    END IF;

    RAISE NOTICE
        'R3 effective registry permissions validated';

END;
$$;

INSERT INTO public.schema_migrations(migration_id,checksum_sha256,source_commit,target_database,description) VALUES('041_flat_file_source_security.sql','72f38942e02dafd5752616da1df8a04832657ac3389ccf7270bb711cd75de6eb','7f5a34b351637b034c6de1f564696e7c9f96fce4','datagene_platform_prod','G3C-05B2A isolated candidate; historical source SHA256 ad8d61b02565d78e85326543840e1c98cb482d6f83240de6f997b1860979c858');
-- Rehearsal candidate adapted from SHA256 59d70c535e71a4eb25cdf3fd917524853c3f028a653fcf7235e2ccbecb7a5d0a
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';

DO $guard$
BEGIN
    IF current_database() <> 'datagene_platform_prod'
       OR current_user <> 'postgres'
    THEN
        RAISE EXCEPTION
            'Incorrect Production migration target';
    END IF;
END
$guard$;

REVOKE INSERT,
       UPDATE,
       DELETE,
       TRUNCATE,
       REFERENCES,
       TRIGGER
ON TABLE public.eligible_flat_file_sources
FROM datagene_platform_prod_user;

DO $acceptance$
DECLARE
    privilege_name text;
BEGIN
    IF NOT has_table_privilege(
        'datagene_platform_prod_user',
        'public.eligible_flat_file_sources',
        'SELECT'
    ) THEN
        RAISE EXCEPTION
            'Required eligibility SELECT access missing';
    END IF;

    FOREACH privilege_name IN ARRAY ARRAY[
        'INSERT',
        'UPDATE',
        'DELETE',
        'TRUNCATE',
        'REFERENCES',
        'TRIGGER'
    ]
    LOOP
        IF has_table_privilege(
            'datagene_platform_prod_user',
            'public.eligible_flat_file_sources',
            privilege_name
        ) THEN
            RAISE EXCEPTION
                'Unexpected remaining privilege: %',
                privilege_name;
        END IF;
    END LOOP;
END
$acceptance$;

INSERT INTO public.schema_migrations(migration_id,checksum_sha256,source_commit,target_database,description) VALUES('042_flat_file_eligibility_view_permissions.sql','44534c462e09c50bed240e7503e14af236794bc66524208f4eb94ec381873ae0','aea61f8c79f859dd88fbfe26e77832e424396e29','datagene_platform_prod','G3C-05B2A isolated candidate; historical source SHA256 59d70c535e71a4eb25cdf3fd917524853c3f028a653fcf7235e2ccbecb7a5d0a');
-- Rehearsal candidate adapted from SHA256 0ea82cd2d129abce50ad93d11080d737381aee4ead38e5b0dda90e5ba5cc95e8
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';

CREATE TABLE public.source_registry_catalogue (
    source_type text PRIMARY KEY,

    registry_schema_name text NOT NULL
        DEFAULT 'public',

    registry_view_name text NOT NULL,

    enabled boolean NOT NULL
        DEFAULT false,

    execution_order integer NOT NULL,

    created_at timestamptz NOT NULL
        DEFAULT now(),

    updated_at timestamptz NOT NULL
        DEFAULT now(),

    CONSTRAINT chk_source_registry_type
        CHECK (
            source_type ~ '^[a-z][a-z0-9_]*$'
        ),

    CONSTRAINT chk_source_registry_schema
        CHECK (
            registry_schema_name ~ '^[a-z][a-z0-9_]*$'
            AND octet_length(registry_schema_name) <= 63
        ),

    CONSTRAINT chk_source_registry_view
        CHECK (
            registry_view_name ~ '^[a-z][a-z0-9_]*$'
            AND octet_length(registry_view_name) <= 63
        ),

    CONSTRAINT chk_source_registry_order
        CHECK (execution_order > 0),

    CONSTRAINT uq_source_registry_object
        UNIQUE (
            registry_schema_name,
            registry_view_name
        )
);

COMMENT ON TABLE public.source_registry_catalogue IS
    'Platform-managed catalogue of source discovery views
     used by automated workspace storage reconciliation.';

CREATE OR REPLACE FUNCTION
    public.validate_source_registry_catalogue()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog
AS $function$
DECLARE
    relation_id oid;
    relation_kind "char";
BEGIN

    IF TG_OP = 'UPDATE' THEN
        NEW.updated_at := clock_timestamp();
    END IF;

    IF NEW.enabled THEN

        SELECT
            c.oid,
            c.relkind
        INTO
            relation_id,
            relation_kind
        FROM pg_catalog.pg_class c
        JOIN pg_catalog.pg_namespace n
            ON n.oid = c.relnamespace
        WHERE n.nspname = NEW.registry_schema_name
          AND c.relname = NEW.registry_view_name;

        IF relation_id IS NULL
           OR relation_kind <> 'v'
        THEN
            RAISE EXCEPTION
                'Enabled source registry must reference an existing view';
        END IF;

        IF NOT EXISTS (
            SELECT 1
            FROM pg_catalog.pg_attribute a
            WHERE a.attrelid = relation_id
              AND a.attname = 'workspace_id'
              AND a.atttypid = 'uuid'::regtype
              AND a.attnum > 0
              AND NOT a.attisdropped
        ) THEN

            RAISE EXCEPTION
                'Source registry view must expose workspace_id as UUID';

        END IF;

    END IF;

    RETURN NEW;

END;
$function$;

CREATE TRIGGER trg_validate_source_registry_catalogue
BEFORE INSERT OR UPDATE
ON public.source_registry_catalogue
FOR EACH ROW
EXECUTE FUNCTION
    public.validate_source_registry_catalogue();

INSERT INTO public.source_registry_catalogue (
    source_type,
    registry_schema_name,
    registry_view_name,
    enabled,
    execution_order
)
VALUES
    (
        'flat_file',
        'public',
        'eligible_flat_file_sources',
        true,
        10
    ),
    (
        'api',
        'public',
        'eligible_api_analytics_sources',
        false,
        20
    ),
    (
        'custom_etl',
        'public',
        'eligible_custom_etl_sources',
        false,
        30
    );

REVOKE ALL
ON TABLE public.source_registry_catalogue
FROM PUBLIC;

REVOKE ALL
ON TABLE public.source_registry_catalogue
FROM datagene_platform_prod_user;

REVOKE ALL
ON FUNCTION public.validate_source_registry_catalogue()
FROM PUBLIC;

INSERT INTO public.schema_migrations(migration_id,checksum_sha256,source_commit,target_database,description) VALUES('043_source_registry_catalogue.sql','00c6c5f7d1687b5733f80bddb69f0aee81b29750ba0dd6e0be9294feea9c7196','ff322f2a3a26afa0773894e2eb420e522c1c0dfe','datagene_platform_prod','G3C-05B2A isolated candidate; historical source SHA256 0ea82cd2d129abce50ad93d11080d737381aee4ead38e5b0dda90e5ba5cc95e8');
-- Rehearsal candidate adapted from SHA256 67c87699215965aa48d22df3c7ff6c42d88b4bc58bbe4363778110d201a0da62
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';

CREATE VIEW public.eligible_api_analytics_sources AS
SELECT
    t.id AS workspace_id,

    c.id::text AS registration_id,

    c.provider_profile_key AS source_key,

    t.name AS workspace_name,

    c.platform_key,

    c.connection_status

FROM public.tenant_connections c

JOIN public.tenants t
    ON t.id::text = c.tenant_id

WHERE t.status = 'active'

  AND c.status = 'active'

  AND c.connection_status = 'active'

  AND c.disconnected_at IS NULL

  AND c.platform_key = 'google'

  AND c.provider_profile_key = 'google_ads';

COMMENT ON VIEW
    public.eligible_api_analytics_sources
IS
    'Discovers active workspace API registrations
     supported for analytics storage reconciliation.
     Does not authorise API extraction or expose
     credentials. Initial provider: Google Ads.';

REVOKE ALL
ON TABLE public.eligible_api_analytics_sources
FROM PUBLIC;

REVOKE ALL
ON TABLE public.eligible_api_analytics_sources
FROM datagene_platform_prod_user;

UPDATE public.source_registry_catalogue
SET enabled = true
WHERE source_type = 'api'
AND registry_schema_name = 'public'
AND registry_view_name =
    'eligible_api_analytics_sources'
AND enabled = false;

INSERT INTO public.schema_migrations(migration_id,checksum_sha256,source_commit,target_database,description) VALUES('044_api_analytics_source_discovery.sql','ae1e0145dc31226470fb9be2e0c7ba11c977b291a4c1d17a26f7b7a72eb14136','3dd5edf0f46ea708ed7245f9c338a97f8ed14e23','datagene_platform_prod','G3C-05B2A isolated candidate; historical source SHA256 67c87699215965aa48d22df3c7ff6c42d88b4bc58bbe4363778110d201a0da62');
-- Recreate application access needed for the new foundation objects.
-- No ownership, DDL, truncate, trigger or reference permission is granted here.
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE
  public.data_source_types,
  public.platform_graph_connection_grants,
  public.platform_graph_workspace_authorizations
  TO datagene_platform_prod_user;
GRANT SELECT, INSERT ON public.platform_graph_credential_expiry_events
  TO datagene_platform_prod_user;
GRANT USAGE ON SEQUENCE public.platform_graph_credential_expiry_events_id_seq
  TO datagene_platform_prod_user;
REVOKE ALL ON public.platform_graph_connection_grants,public.platform_graph_workspace_authorizations FROM PUBLIC;
SET LOCAL statement_timeout='120s';
DO $check$
DECLARE r record; n bigint; h text; nm text; p text;
BEGIN
  -- Existing records, relation identity, ownership and table ACLs must remain unchanged.
  FOR r IN SELECT * FROM pg_temp.g3c_existing_tables LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_class c JOIN pg_namespace s ON s.oid=c.relnamespace
      WHERE s.nspname='public' AND c.oid=r.oid AND c.relname=r.name
        AND c.relowner=r.owner AND c.relacl::text IS NOT DISTINCT FROM r.acl)
    THEN RAISE EXCEPTION 'Existing relation identity/ACL changed: %',r.name; END IF;
    EXECUTE format($q$SELECT count(*),md5(coalesce(string_agg(md5(to_jsonb(t)::text),'' ORDER BY md5(to_jsonb(t)::text)),'')) FROM public.%I t$q$,r.name) INTO n,h;
    IF n<>r.row_count OR h<>r.row_digest THEN RAISE EXCEPTION 'Existing rows changed: %',r.name; END IF;
  END LOOP;
  IF (SELECT count(*) FROM public.schema_migrations)<>17 THEN RAISE EXCEPTION 'Rehearsal ledger not complete'; END IF;
  FOREACH nm IN ARRAY ARRAY['data_source_registrations','data_source_extraction_configs','platform_graph_connections','platform_graph_connection_grants','platform_graph_workspace_authorizations','workspace_schema_mappings','platform_graph_credential_expiry_events','data_source_lifecycle_events'] LOOP
    EXECUTE format('SELECT count(*) FROM public.%I',nm) INTO n;
    IF n<>0 THEN RAISE EXCEPTION 'Unexpected seeded data in %',nm; END IF;
  END LOOP;
  IF (SELECT count(*) FROM public.data_source_types)<>1 OR
     NOT EXISTS (SELECT 1 FROM public.data_source_types WHERE source_key='geelus')
     THEN RAISE EXCEPTION 'Unexpected reference data'; END IF;
  IF (SELECT count(*) FROM public.source_registry_catalogue WHERE enabled)<>2
     OR NOT EXISTS (SELECT 1 FROM public.source_registry_catalogue WHERE source_type='flat_file' AND enabled)
     OR NOT EXISTS (SELECT 1 FROM public.source_registry_catalogue WHERE source_type='api' AND enabled)
     THEN RAISE EXCEPTION 'Unexpected discovery registry state'; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid='public.data_source_extraction_configs'::regclass
        AND attname='graph_connection_id' AND attnotnull AND NOT attisdropped)
     THEN RAISE EXCEPTION 'Mandatory Graph connection missing'; END IF;
  IF has_table_privilege('datagene_platform_prod_user','public.schema_migrations','SELECT')
     OR has_table_privilege('datagene_platform_prod_user','public.source_registry_catalogue','SELECT')
     OR has_table_privilege('datagene_platform_prod_user','public.eligible_api_analytics_sources','SELECT')
     THEN RAISE EXCEPTION 'Unexpected restricted catalogue access'; END IF;
  FOREACH nm IN ARRAY ARRAY['data_source_registrations','data_source_extraction_configs','platform_graph_connections'] LOOP
    FOREACH p IN ARRAY ARRAY['DELETE','TRUNCATE','TRIGGER','REFERENCES'] LOOP
      IF has_table_privilege('datagene_platform_prod_user','public.'||nm,p)
      THEN RAISE EXCEPTION 'Unexpected protected privilege'; END IF;
    END LOOP;
  END LOOP;
  RAISE NOTICE 'PASS: % pre-existing Production platform tables preserved; 17 candidate ledger records; no workspace or Graph records copied.',(SELECT count(*) FROM pg_temp.g3c_existing_tables);
END $check$;

