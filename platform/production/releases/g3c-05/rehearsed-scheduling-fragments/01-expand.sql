-- Scheduling rehearsal candidate; source SHA256 a9872f702d08634ba407b27b91d71c61265ae8890e7de23f8a65e809d9133320
DO $$ BEGIN IF current_setting('datagene.reconciliation_sandbox',true) IS DISTINCT FROM 'on' THEN RAISE EXCEPTION 'Isolated migration sandbox required; never replay on any live database'; END IF; END $$;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '45s';
SET LOCAL search_path = pg_catalog, public;
DO $guard$
BEGIN
  IF current_database() <> 'datagene_platform_prod' OR current_user <> 'postgres' THEN
    RAISE EXCEPTION 'Isolated production-named platform database and postgres administrator required';
  END IF;
  IF EXISTS (SELECT 1 FROM unnest(ARRAY['execution_handlers','execution_targets','schedule_definitions','schedule_executions','scheduling_flat_file_targets']) AS n(name)
             WHERE to_regclass('public.' || n.name) IS NOT NULL) THEN
    RAISE EXCEPTION 'Scheduling object already exists; no changes made. Do not rerun an accepted migration';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'datagene_platform_prod_user') THEN
    RAISE EXCEPTION 'Expected Portal role not found';
  END IF;
END
$guard$;
-- Prevent concurrent changes to the source configuration during migration.
LOCK TABLE public.data_source_registrations, public.data_source_extraction_configs IN SHARE MODE;
CREATE TEMP TABLE g04_legacy_before ON COMMIT DROP AS
SELECT c.registration_id, r.tenant_id AS workspace_id, c.extraction_frequency,
       md5(to_jsonb(c)::text) AS config_digest, md5(to_jsonb(r)::text) AS registration_digest
FROM public.data_source_extraction_configs c JOIN public.data_source_registrations r ON r.id=c.registration_id;
-- Required caller-supplied JSON array, including [] when explicitly no exclusions.
CREATE TEMP TABLE g04_excluded (registration_id uuid PRIMARY KEY) ON COMMIT DROP;
INSERT INTO g04_excluded SELECT value::uuid FROM jsonb_array_elements_text('[]'::jsonb);
DO $$ BEGIN
 IF EXISTS (SELECT 1 FROM g04_excluded x LEFT JOIN g04_legacy_before b USING(registration_id) WHERE b.registration_id IS NULL) THEN RAISE EXCEPTION 'Unknown exclusion'; END IF;
 IF (SELECT count(*) FROM g04_legacy_before) <> (SELECT count(*) FROM public.data_source_extraction_configs) THEN RAISE EXCEPTION 'Unmapped source configuration'; END IF;
END $$;

CREATE TABLE public.execution_handlers (
  handler_key text PRIMARY KEY CHECK (handler_key ~ '^[a-z][a-z0-9_]{0,79}$'),
  target_type text NOT NULL CHECK (target_type ~ '^[a-z][a-z0-9_]{0,79}$'),
  display_name text NOT NULL CHECK (length(btrim(display_name)) BETWEEN 1 AND 160),
  execution_provider text NOT NULL CHECK (execution_provider ~ '^[a-z][a-z0-9_]{0,79}$'),
  workflow_identifier text NOT NULL CHECK (length(btrim(workflow_identifier)) BETWEEN 1 AND 250),
  enabled boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (handler_key, target_type)
);
CREATE TABLE public.execution_targets (
  target_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  workspace_id uuid NOT NULL REFERENCES public.tenants(id) ON DELETE RESTRICT,
  target_type text NOT NULL,
  target_reference_id uuid NOT NULL,
  handler_key text NOT NULL,
  schedule_blocked_reason text CHECK (schedule_blocked_reason IS NULL OR schedule_blocked_reason IN ('acceptance_fixture','operator_excluded')),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (target_type, target_reference_id),
  FOREIGN KEY (handler_key,target_type) REFERENCES public.execution_handlers(handler_key,target_type) ON DELETE RESTRICT
);
CREATE TABLE public.schedule_definitions (
  schedule_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  target_id uuid NOT NULL UNIQUE REFERENCES public.execution_targets(target_id) ON DELETE RESTRICT,
  frequency text NOT NULL CHECK (frequency IN ('hourly','daily','weekly','manual')),
  minute_of_hour smallint CHECK (minute_of_hour BETWEEN 0 AND 59),
  local_execution_time time without time zone,
  iso_day_of_week smallint CHECK (iso_day_of_week BETWEEN 1 AND 7),
  timezone text CHECK (timezone IS NULL OR length(btrim(timezone)) BETWEEN 1 AND 100),
  enabled boolean NOT NULL DEFAULT false,
  next_run_at timestamptz,
  overlap_policy text NOT NULL DEFAULT 'skip' CHECK (overlap_policy IN ('skip','defer')),
  misfire_policy text NOT NULL DEFAULT 'skip' CHECK (misfire_policy IN ('skip','coalesce')),
  revision bigint NOT NULL DEFAULT 1 CHECK (revision >= 1),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT scheduling_rollout_disabled CHECK (NOT enabled AND next_run_at IS NULL),
  CONSTRAINT scheduling_enabled_requires_complete_timing CHECK (
    NOT enabled OR (timezone IS NOT NULL AND next_run_at IS NOT NULL AND (
      (frequency='hourly' AND minute_of_hour IS NOT NULL AND local_execution_time IS NULL AND iso_day_of_week IS NULL) OR
      (frequency='daily' AND minute_of_hour IS NULL AND local_execution_time IS NOT NULL AND iso_day_of_week IS NULL) OR
      (frequency='weekly' AND minute_of_hour IS NULL AND local_execution_time IS NOT NULL AND iso_day_of_week IS NOT NULL))))
);
CREATE TABLE public.schedule_executions (
  execution_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  schedule_id uuid NOT NULL REFERENCES public.schedule_definitions(schedule_id) ON DELETE RESTRICT,
  scheduled_at timestamptz NOT NULL,
  schedule_revision bigint NOT NULL CHECK (schedule_revision >= 1),
  execution_status text NOT NULL CHECK (execution_status IN ('claimed','dispatched','running','success','failed','skipped','uncertain')),
  orchestration_id uuid,
  provider_run_id text,
  claimed_at timestamptz NOT NULL DEFAULT now(),
  dispatched_at timestamptz,
  completed_at timestamptz,
  error_code text CHECK (error_code IS NULL OR length(error_code) BETWEEN 1 AND 120),
  UNIQUE (schedule_id,scheduled_at),
  CHECK (dispatched_at IS NULL OR dispatched_at >= claimed_at),
  CHECK (completed_at IS NULL OR completed_at >= claimed_at),
  CHECK ((execution_status IN ('success','failed','skipped')) = (completed_at IS NOT NULL))
);
CREATE UNIQUE INDEX uq_schedule_execution_inflight ON public.schedule_executions(schedule_id)
  WHERE execution_status IN ('claimed','dispatched','running','uncertain');
CREATE INDEX ix_schedule_due ON public.schedule_definitions(next_run_at) WHERE enabled;

INSERT INTO public.execution_handlers(handler_key,target_type,display_name,execution_provider,workflow_identifier,enabled)
VALUES ('flat_file_bronze','flat_file','Flat File Bronze Extraction','airflow','datagene_bronze_flat_file_extraction_prod',false);
INSERT INTO public.execution_targets(workspace_id,target_type,target_reference_id,handler_key,schedule_blocked_reason)
SELECT workspace_id,'flat_file',registration_id,'flat_file_bronze',
       CASE WHEN registration_id IN (SELECT registration_id FROM g04_excluded)
            THEN 'acceptance_fixture' ELSE NULL END
FROM g04_legacy_before;
INSERT INTO public.schedule_definitions(target_id,frequency)
SELECT t.target_id,b.extraction_frequency FROM public.execution_targets t
JOIN g04_legacy_before b ON b.registration_id=t.target_reference_id AND b.workspace_id=t.workspace_id
WHERE t.target_type='flat_file' AND t.schedule_blocked_reason IS NULL;

-- Read-only projection: future eligible registrations appear without duplicate registration.
-- Unsynchronised targets have no target_id until the authorised schedule creation API materialises them.
-- Current eligibility is always evaluated from the existing security-authority view.
CREATE VIEW public.scheduling_flat_file_targets WITH (security_barrier=true) AS
SELECT r.id AS registration_id, r.tenant_id AS workspace_id, w.name AS workspace_name,
       r.dataset_id, d.dataset_name, r.source_key, r.status AS registration_status,
       'flat_file'::text AS target_type, 'flat_file_bronze'::text AS handler_key,
       t.target_id, t.schedule_blocked_reason, (e.registration_id IS NOT NULL) AS currently_eligible,
       (e.registration_id IS NOT NULL AND t.schedule_blocked_reason IS NULL) AS can_configure_schedule,
       s.schedule_id, s.frequency, s.minute_of_hour, s.local_execution_time, s.iso_day_of_week,
       s.timezone, s.enabled, s.next_run_at, s.overlap_policy, s.misfire_policy, s.revision
FROM public.data_source_registrations r
JOIN public.data_source_extraction_configs c ON c.registration_id=r.id
JOIN public.tenants w ON w.id=r.tenant_id
LEFT JOIN public.source_dataset_catalogue d ON d.dataset_id=r.dataset_id AND d.source_key=r.source_key
LEFT JOIN public.eligible_flat_file_extraction_config e ON e.registration_id=r.id AND e.workspace_id=r.tenant_id
LEFT JOIN public.execution_targets t ON t.target_type='flat_file' AND t.target_reference_id=r.id AND t.workspace_id=r.tenant_id
LEFT JOIN public.schedule_definitions s ON s.target_id=t.target_id
WHERE e.registration_id IS NOT NULL OR t.target_id IS NOT NULL;

-- No scheduling mutations or dispatch are granted in the expansion release.
REVOKE ALL ON public.execution_handlers, public.execution_targets, public.schedule_definitions,
  public.schedule_executions, public.scheduling_flat_file_targets FROM PUBLIC, datagene_platform_prod_user;
GRANT SELECT ON public.scheduling_flat_file_targets TO datagene_platform_prod_user;

DO $verify$
DECLARE obj text; role_name text;
BEGIN
  IF (SELECT count(*) FROM public.execution_handlers) <> 1 OR
     (SELECT count(*) FROM public.execution_targets) <> (SELECT count(*) FROM g04_legacy_before) OR
     (SELECT count(*) FROM public.execution_targets WHERE schedule_blocked_reason='acceptance_fixture') <> (SELECT count(*) FROM g04_excluded) OR
     (SELECT count(*) FROM public.schedule_definitions) <> ((SELECT count(*) FROM g04_legacy_before)-(SELECT count(*) FROM g04_excluded)) OR
     EXISTS (SELECT 1 FROM public.execution_handlers WHERE enabled) OR
     EXISTS (SELECT 1 FROM public.schedule_definitions WHERE enabled OR next_run_at IS NOT NULL) OR
     EXISTS (SELECT 1 FROM public.schedule_executions) OR
     EXISTS (SELECT 1 FROM public.schedule_definitions s JOIN public.execution_targets t USING(target_id)
       LEFT JOIN g04_legacy_before b ON b.registration_id=t.target_reference_id AND b.workspace_id=t.workspace_id
       WHERE b.registration_id IS NULL OR s.frequency<>b.extraction_frequency OR t.schedule_blocked_reason IS NOT NULL) THEN
    RAISE EXCEPTION 'Registry acceptance failed';
  END IF;
  IF EXISTS (SELECT 1 FROM public.execution_targets t JOIN g04_excluded x ON x.registration_id=t.target_reference_id WHERE t.schedule_blocked_reason IS DISTINCT FROM 'acceptance_fixture') THEN RAISE EXCEPTION 'Exclusion mismatch'; END IF;
  IF EXISTS (SELECT 1 FROM g04_legacy_before b LEFT JOIN public.data_source_extraction_configs c ON c.registration_id=b.registration_id
       LEFT JOIN public.data_source_registrations r ON r.id=b.registration_id
       WHERE md5(to_jsonb(c)::text) IS DISTINCT FROM b.config_digest OR md5(to_jsonb(r)::text) IS DISTINCT FROM b.registration_digest) THEN
    RAISE EXCEPTION 'Existing extraction configuration changed';
  END IF;
  IF NOT has_table_privilege('datagene_platform_prod_user','public.scheduling_flat_file_targets','SELECT') THEN
    RAISE EXCEPTION 'Portal projection access missing';
  END IF;
  FOREACH obj IN ARRAY ARRAY['execution_handlers','execution_targets','schedule_definitions','schedule_executions','scheduling_flat_file_targets'] LOOP
    FOREACH role_name IN ARRAY ARRAY['datagene_platform_prod_user','datagene_extraction_runtime_prod','datagene_extraction_control_prod','datagene_extraction_load_prod'] LOOP
      IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname=role_name) THEN
        IF has_table_privilege(role_name,'public.'||obj,'INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER') OR
           has_any_column_privilege(role_name,'public.'||obj,'INSERT,UPDATE,REFERENCES') OR
           ((role_name<>'datagene_platform_prod_user' OR obj<>'scheduling_flat_file_targets') AND
            has_any_column_privilege(role_name,'public.'||obj,'SELECT')) THEN
          RAISE EXCEPTION 'Unexpected scheduling privilege: % / %',role_name,obj;
        END IF;
      END IF;
    END LOOP;
  END LOOP;
END
$verify$;
-- Transactional invariant checks above; role-scoped projection is covered by 06 verification.
