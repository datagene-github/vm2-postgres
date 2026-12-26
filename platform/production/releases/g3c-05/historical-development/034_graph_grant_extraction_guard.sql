-- F2-06D7C-2G-11F
-- Development-first security hardening.
-- Extraction remains unavailable in this phase.
-- Apply only after separately validating Development DB state.

BEGIN;

ALTER TABLE public.platform_graph_connection_grants
    ADD CONSTRAINT chk_graph_grant_extract_disabled
    CHECK (can_extract = false);

COMMENT ON CONSTRAINT chk_graph_grant_extract_disabled
ON public.platform_graph_connection_grants
IS 'F2: Graph folder grants cannot enable extraction.';

COMMIT;
