-- F2-S5B-8: Last folder-access verification for a saved source.
-- Configuration only. No extraction or scheduling.
BEGIN;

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

COMMIT;
