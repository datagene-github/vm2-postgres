-- DATAGENE F1B-3C
-- Migration 029: Workspace schema registry
-- PLATFORM DATABASE ONLY
--
-- Do not execute before migration deployment approval.
-- This migration does not provision analytics schemas.

BEGIN;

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

COMMIT;
