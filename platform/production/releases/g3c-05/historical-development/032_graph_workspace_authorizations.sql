-- DataGene F2-06D7B
-- General Microsoft Graph workspace authorisation.
-- Development migration; apply separately on VM2.
--
-- Existing SharePoint resource grants remain unchanged.
-- No workspace is granted access automatically.

BEGIN;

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

COMMIT;
