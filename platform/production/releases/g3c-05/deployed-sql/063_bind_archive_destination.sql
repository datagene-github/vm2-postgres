-- Isolated candidate based on SHA256 e27dd09b80456ad482ada8e05c76ad342b9b982f01e90eec40384eca940b0116
-- Candidate only. Apply transactionally to datagene_platform_prod during controlled activation.
-- Requires accepted migration 062; no provider requests or historical data backfill.
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';
DO $guard$
BEGIN
 IF current_database() <> 'datagene_platform_prod' THEN RAISE EXCEPTION 'PRODUCTION_DATABASE_REQUIRED'; END IF;
 IF NOT EXISTS (SELECT 1 FROM public.schema_migrations WHERE migration_id='062_receipt_gated_archive_authority.sql' AND checksum_sha256='0c03171b5ae2f428ce7f17298e8a5eb4b61bb7ed5da1e6c6c4d99cbc3ce37db9') THEN RAISE EXCEPTION 'MIGRATION_062_REQUIRED'; END IF;
 IF EXISTS (SELECT 1 FROM public.ingestion_files WHERE archive_status='archived') THEN RAISE EXCEPTION 'EXISTING_ARCHIVED_FILES_REQUIRE_REVIEW'; END IF;
END $guard$;
ALTER TABLE public.ingestion_files
 ADD COLUMN archive_intent_parent_id text,
 ADD COLUMN archive_intent_bound_at timestamptz,
 ADD CONSTRAINT chk_archive_intent_binding CHECK (
 (archive_intent_parent_id IS NULL AND archive_intent_bound_at IS NULL AND archive_status <> 'archived') OR
 (archive_intent_parent_id IS NOT NULL AND char_length(archive_intent_parent_id) BETWEEN 1 AND 512 AND archive_intent_parent_id COLLATE "C" ~ '^[A-Za-z0-9!_,.-]+$' AND archive_intent_parent_id NOT IN ('.','..') AND archive_intent_bound_at IS NOT NULL AND processing_status='loaded' AND (archive_status <> 'archived' OR archive_verified_parent_id IS NOT DISTINCT FROM archive_intent_parent_id))
 );
CREATE FUNCTION extraction_runtime.guard_archive_intent() RETURNS trigger LANGUAGE plpgsql SET search_path TO pg_catalog AS $f$
BEGIN
 IF OLD.archive_intent_parent_id IS NOT NULL AND ROW(NEW.archive_intent_parent_id,NEW.archive_intent_bound_at) IS DISTINCT FROM ROW(OLD.archive_intent_parent_id,OLD.archive_intent_bound_at) THEN RAISE EXCEPTION 'ARCHIVE_INTENT_IMMUTABLE'; END IF;
 RETURN NEW;
END $f$;
REVOKE ALL ON FUNCTION extraction_runtime.guard_archive_intent() FROM PUBLIC;
CREATE TRIGGER trg_guard_archive_intent BEFORE UPDATE ON public.ingestion_files FOR EACH ROW EXECUTE FUNCTION extraction_runtime.guard_archive_intent();
CREATE FUNCTION extraction_runtime.bind_archive_destination(p_run_id uuid,p_file_id uuid,p_receipt_id uuid,p_registration_id uuid,p_workspace_id uuid,p_dataset_id uuid,p_graph_connection_id uuid,p_credential_revision bigint,p_parent_id text,p_allow_create boolean) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO pg_catalog AS $f$
DECLARE a jsonb; bound text;
BEGIN
 IF current_database() <> 'datagene_platform_prod' OR p_allow_create IS NULL OR p_parent_id IS NULL OR char_length(p_parent_id) NOT BETWEEN 1 AND 512 OR p_parent_id COLLATE "C" !~ '^[A-Za-z0-9!_,.-]+$' OR p_parent_id IN ('.','..') THEN RAISE EXCEPTION 'INVALID_ARCHIVE_INTENT'; END IF;
 -- Existing resolver locks run then file and independently validates the committed receipt.
 a := extraction_runtime.resolve_archive_authority(p_run_id,p_file_id,p_receipt_id,p_registration_id,p_workspace_id,p_dataset_id,p_graph_connection_id,p_credential_revision);
 IF a->>'current_folder_id' IS NULL OR p_parent_id=a->>'current_folder_id' THEN RAISE EXCEPTION 'INVALID_ARCHIVE_PARENT'; END IF;
 SELECT archive_intent_parent_id INTO STRICT bound FROM public.ingestion_files WHERE file_id=p_file_id AND registration_id=p_registration_id FOR UPDATE;
 IF bound IS NOT NULL THEN
  IF bound<>p_parent_id THEN RAISE EXCEPTION 'ARCHIVE_INTENT_DESTINATION_CHANGED'; END IF;
  RETURN bound;
 END IF;
 IF NOT p_allow_create OR a->>'archive_status' NOT IN ('pending','failed') THEN RAISE EXCEPTION 'ARCHIVE_INTENT_MISSING'; END IF;
 UPDATE public.ingestion_files SET archive_intent_parent_id=p_parent_id,archive_intent_bound_at=clock_timestamp() WHERE file_id=p_file_id AND registration_id=p_registration_id AND last_run_id=p_run_id AND processing_status='loaded' AND archive_status IN ('pending','failed') AND receipt_id=p_receipt_id AND archive_intent_parent_id IS NULL;
 IF NOT FOUND THEN RAISE EXCEPTION 'ARCHIVE_INTENT_STATE_CHANGED'; END IF;
 RETURN p_parent_id;
END $f$;
REVOKE ALL ON FUNCTION extraction_runtime.bind_archive_destination(uuid,uuid,uuid,uuid,uuid,uuid,uuid,bigint,text,boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION extraction_runtime.bind_archive_destination(uuid,uuid,uuid,uuid,uuid,uuid,uuid,bigint,text,boolean) TO datagene_platform_prod_user;
