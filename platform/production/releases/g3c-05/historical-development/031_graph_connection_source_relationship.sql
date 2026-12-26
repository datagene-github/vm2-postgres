-- DataGene Portal
-- F2A-R1A: reusable Graph connection association
-- Development-first migration
--
-- Existing source configurations remain valid.
-- No existing connection or source is reassigned.
-- No credential values are stored here.

BEGIN;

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

COMMIT;
