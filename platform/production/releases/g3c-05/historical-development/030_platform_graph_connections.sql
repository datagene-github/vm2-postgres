-- 030_platform_graph_connections.sql
--
-- DataGene platform-managed Microsoft Graph connections.
--
-- Secrets must be encrypted by the Portal API before storage.
-- Encryption keys must remain outside PostgreSQL.
--
-- This migration does not create credentials, activate
-- connections, change Airflow, or enable ingestion.

BEGIN;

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

COMMIT;
