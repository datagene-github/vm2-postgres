BEGIN;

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

COMMIT;
