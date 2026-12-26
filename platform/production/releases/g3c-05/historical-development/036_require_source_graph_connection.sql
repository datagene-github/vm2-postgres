-- DataGene Portal
-- F2-S5C-15: Mandatory Graph connection for Flat File Sources.
-- Development-first migration.
-- Production requires separate approval.
-- Configuration only. No extraction or scheduling.
--
-- Preserve the existing foreign key and ON DELETE RESTRICT.
-- No existing rows are updated, deleted or backfilled.
-- Reject the migration if any Graph connection is NULL.

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';

ALTER TABLE public.data_source_extraction_configs
    ALTER COLUMN graph_connection_id SET NOT NULL;

COMMIT;
