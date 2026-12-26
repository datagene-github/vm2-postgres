-- DataGene Portal
-- G3B: Flat File Source foundation.
--
-- Multiple sources per workspace are already supported.
-- Introduce global folder uniqueness, physical SharePoint
-- identifiers, approval metadata and XLSX registration.
--
-- No changes to Graph credentials or existing workspace IDs.

BEGIN;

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

COMMIT;
