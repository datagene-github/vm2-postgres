SET LOCAL datagene.production_promotion='G3C-05F3';
-- Scheduling rehearsal candidate; source SHA256 a9872f702d08634ba407b27b91d71c61265ae8890e7de23f8a65e809d9133320
DO $$ BEGIN IF current_setting('datagene.production_promotion',true) IS DISTINCT FROM 'G3C-05F3' OR current_database()<>'datagene_platform_prod' OR current_user<>'postgres' OR pg_is_in_recovery() THEN RAISE EXCEPTION 'Approved Production promotion required'; END IF; END $$;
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

-- Scheduling rehearsal candidate; source SHA256 c92714aa8cf8c128714dd9adc8bd9f388ceca0a8be8af9c1b38829beb0897b6c
DO $$ BEGIN IF current_setting('datagene.production_promotion',true) IS DISTINCT FROM 'G3C-05F3' OR current_database()<>'datagene_platform_prod' OR current_user<>'postgres' OR pg_is_in_recovery() THEN RAISE EXCEPTION 'Approved Production promotion required'; END IF; END $$;
SET LOCAL lock_timeout='5s';
SET LOCAL statement_timeout='45s';
DO $$ BEGIN
 IF current_database() <> 'datagene_platform_prod' OR current_user <> 'postgres' THEN RAISE EXCEPTION 'Isolated administrator required'; END IF;
 IF EXISTS (SELECT 1 FROM public.execution_handlers WHERE enabled) OR EXISTS (SELECT 1 FROM public.schedule_definitions WHERE enabled OR next_run_at IS NOT NULL) THEN RAISE EXCEPTION 'Scheduling must remain disabled'; END IF;
 IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.schedule_definitions'::regclass AND conname='scheduling_rollout_disabled') THEN RAISE EXCEPTION 'Rollout guard missing'; END IF;
END $$;
CREATE FUNCTION public.configure_flat_file_schedule(p_registration uuid,p_revision bigint,p_frequency text,p_minute smallint,p_time time,p_day smallint,p_timezone text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE v record; tid uuid; sid uuid; result jsonb;
BEGIN
 IF p_frequency IS NULL OR p_frequency NOT IN ('hourly','daily','weekly','manual') OR
    (p_timezone IS NOT NULL AND NOT EXISTS (SELECT 1 FROM pg_timezone_names WHERE name=p_timezone)) OR
    (p_frequency='hourly' AND (p_minute IS NULL OR p_minute NOT BETWEEN 0 AND 59 OR p_time IS NOT NULL OR p_day IS NOT NULL OR p_timezone IS NULL)) OR
    (p_frequency='daily' AND (p_minute IS NOT NULL OR p_time IS NULL OR p_day IS NOT NULL OR p_timezone IS NULL)) OR
    (p_frequency='weekly' AND (p_minute IS NOT NULL OR p_time IS NULL OR p_day IS NULL OR p_day NOT BETWEEN 1 AND 7 OR p_timezone IS NULL)) OR
    (p_frequency='manual' AND (p_minute IS NOT NULL OR p_time IS NOT NULL OR p_day IS NOT NULL OR p_timezone IS NOT NULL)) THEN
   RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='Invalid schedule timing';
 END IF;
 PERFORM 1 FROM public.data_source_registrations WHERE id=p_registration FOR UPDATE;
 SELECT * INTO v FROM public.scheduling_flat_file_targets WHERE registration_id=p_registration;
 IF NOT FOUND OR v.can_configure_schedule IS DISTINCT FROM true THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='Target not eligible for scheduling'; END IF;
 INSERT INTO public.execution_targets(workspace_id,target_type,target_reference_id,handler_key)
 VALUES(v.workspace_id,'flat_file',p_registration,'flat_file_bronze') ON CONFLICT(target_type,target_reference_id) DO NOTHING;
 SELECT target_id INTO tid FROM public.execution_targets WHERE target_type='flat_file' AND target_reference_id=p_registration AND workspace_id=v.workspace_id AND handler_key='flat_file_bronze' AND schedule_blocked_reason IS NULL FOR UPDATE;
 IF tid IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='Target blocked'; END IF;
 SELECT schedule_id INTO sid FROM public.schedule_definitions WHERE target_id=tid FOR UPDATE;
 IF sid IS NULL THEN
   IF p_revision IS NOT NULL THEN RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='Schedule changed; refresh'; END IF;
   INSERT INTO public.schedule_definitions(target_id,frequency,minute_of_hour,local_execution_time,iso_day_of_week,timezone) VALUES(tid,p_frequency,p_minute,p_time,p_day,p_timezone) RETURNING schedule_id INTO sid;
 ELSE
   UPDATE public.schedule_definitions SET frequency=p_frequency,minute_of_hour=p_minute,local_execution_time=p_time,iso_day_of_week=p_day,timezone=p_timezone,revision=revision+1,updated_at=now()
   WHERE schedule_id=sid AND revision=p_revision AND NOT enabled AND next_run_at IS NULL;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='Schedule changed; refresh'; END IF;
 END IF;
 SELECT to_jsonb(s) INTO result FROM public.schedule_definitions s WHERE s.schedule_id=sid;
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.configure_flat_file_schedule(uuid,bigint,text,smallint,time,smallint,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.configure_flat_file_schedule(uuid,bigint,text,smallint,time,smallint,text) TO datagene_platform_prod_user;

-- Scheduling rehearsal candidate; source SHA256 9425dc521e249958c8e6ba84aa0a0a5c4779617ec95f903bb409aac6a9a25154
DO $$ BEGIN IF current_setting('datagene.production_promotion',true) IS DISTINCT FROM 'G3C-05F3' OR current_database()<>'datagene_platform_prod' OR current_user<>'postgres' OR pg_is_in_recovery() THEN RAISE EXCEPTION 'Approved Production promotion required'; END IF; END $$;
SET LOCAL lock_timeout='5s';
SET LOCAL statement_timeout='90s';
SET LOCAL search_path=pg_catalog,public;
DO $$BEGIN
 IF current_database()<>'datagene_platform_prod' OR current_user<>'postgres' THEN RAISE EXCEPTION 'Isolated postgres only'; END IF;
 IF EXISTS(SELECT 1 FROM public.schedule_definitions WHERE enabled OR next_run_at IS NOT NULL) OR EXISTS(SELECT 1 FROM public.execution_handlers WHERE enabled) OR EXISTS(SELECT 1 FROM public.schedule_executions) THEN RAISE EXCEPTION 'Expected disabled G04-2 baseline'; END IF;
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='datagene_scheduler_prod') THEN RAISE EXCEPTION 'Scheduler role already exists; do not rerun'; END IF;
END$$;
CREATE ROLE datagene_scheduler_prod NOLOGIN NOINHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION;
ALTER TABLE public.schedule_definitions DROP CONSTRAINT scheduling_rollout_disabled;
ALTER TABLE public.schedule_definitions ADD COLUMN activation_updated_by uuid;
ALTER TABLE public.schedule_definitions ADD CONSTRAINT scheduling_disabled_no_next CHECK(enabled OR next_run_at IS NULL);
CREATE UNIQUE INDEX uq_schedule_provider_run ON public.schedule_executions(provider_run_id) WHERE provider_run_id IS NOT NULL;
-- UTC minute scan: hourly follows local minute (both fall-back hours); daily/weekly
-- use the PostgreSQL canonical local-time conversion (one fall-back occurrence;
-- nonexistent spring-forward local times skipped). Strictly after the supplied instant.
CREATE FUNCTION public.scheduler_next(p_frequency text,p_minute smallint,p_time time,p_day smallint,p_zone text,p_after timestamptz)
RETURNS timestamptz LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
 SELECT min(x) FROM generate_series(date_trunc('minute',p_after,'UTC')+interval '1 minute',date_trunc('minute',p_after,'UTC')+interval '15 days',interval '1 minute') x
 CROSS JOIN LATERAL (SELECT x AT TIME ZONE p_zone AS wall) w
 WHERE CASE p_frequency WHEN 'hourly' THEN extract(minute FROM wall)=p_minute
 WHEN 'daily' THEN wall::time=p_time AND (wall AT TIME ZONE p_zone)=x
 WHEN 'weekly' THEN wall::time=p_time AND extract(isodow FROM wall)=p_day AND (wall AT TIME ZONE p_zone)=x ELSE false END
$$;
CREATE FUNCTION public.scheduler_activate(p_registration uuid,p_revision bigint,p_enabled boolean,p_actor uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE v record; n timestamptz; s public.schedule_definitions%ROWTYPE;
BEGIN
 PERFORM pg_advisory_xact_lock(410403,1);
 IF p_enabled IS NULL OR p_actor IS NULL OR p_revision IS NULL THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='Invalid activation'; END IF;
 SELECT * INTO v FROM public.scheduling_flat_file_targets WHERE registration_id=p_registration;
 IF NOT FOUND OR v.schedule_id IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='Schedule not found'; END IF;
 SELECT * INTO s FROM public.schedule_definitions WHERE schedule_id=v.schedule_id FOR UPDATE;
 IF s.revision<>p_revision THEN RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='Schedule changed'; END IF;
 IF p_enabled THEN
  IF v.can_configure_schedule IS DISTINCT FROM true OR NOT EXISTS(SELECT 1 FROM public.execution_handlers WHERE handler_key=v.handler_key AND enabled) THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='Process not eligible or controller not commissioned'; END IF;
  IF s.frequency='manual' OR s.timezone IS NULL OR s.overlap_policy<>'skip' OR s.misfire_policy<>'skip' THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='Complete supported timing required'; END IF;
  n:=public.scheduler_next(s.frequency,s.minute_of_hour,s.local_execution_time,s.iso_day_of_week,s.timezone,clock_timestamp());
  IF n IS NULL THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='No valid next occurrence'; END IF;
 END IF;
 UPDATE public.schedule_definitions SET enabled=p_enabled,next_run_at=n,activation_updated_by=p_actor,revision=revision+1,updated_at=clock_timestamp() WHERE schedule_id=s.schedule_id RETURNING * INTO s;
 RETURN to_jsonb(s);
END$$;
-- Scheduler functions expose only execution metadata. Serialise scheduler transitions
-- and activation, and lock the schedule row against the existing edit API.
CREATE FUNCTION public.scheduler_pending() RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $$
 SELECT coalesce(jsonb_agg(jsonb_build_object('execution_id',e.execution_id,'registration_id',t.target_reference_id,'handler_key',t.handler_key,'workflow',h.workflow_identifier,'provider_run_id',e.provider_run_id,'status',e.execution_status) ORDER BY e.claimed_at),'[]'::jsonb)
 FROM public.schedule_executions e JOIN public.schedule_definitions s USING(schedule_id) JOIN public.execution_targets t USING(target_id) JOIN public.execution_handlers h USING(handler_key)
 WHERE e.execution_status IN ('claimed','uncertain','dispatched','running')
$$;
CREATE FUNCTION public.scheduler_claim() RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE v record; e uuid; n timestamptz; ts timestamptz:=clock_timestamp(); busy boolean; reason text;
BEGIN
 PERFORM pg_advisory_xact_lock(410403,1);
 SELECT EXISTS(SELECT 1 FROM public.schedule_executions WHERE execution_status IN ('claimed','uncertain','dispatched','running')) INTO busy;
 FOR v IN SELECT s.*,t.target_reference_id,t.handler_key,h.workflow_identifier,h.enabled AS handler_enabled,coalesce(f.can_configure_schedule,false) AS eligible
 FROM public.schedule_definitions s JOIN public.execution_targets t USING(target_id) JOIN public.execution_handlers h USING(handler_key)
 LEFT JOIN public.scheduling_flat_file_targets f ON f.target_id=t.target_id
 WHERE s.enabled AND s.next_run_at<=ts AND h.handler_key='flat_file_bronze'
 ORDER BY s.next_run_at,s.schedule_id FOR UPDATE OF s SKIP LOCKED LOOP
  IF NOT v.handler_enabled THEN CONTINUE; END IF;
  n:=public.scheduler_next(v.frequency,v.minute_of_hour,v.local_execution_time,v.iso_day_of_week,v.timezone,ts);
  IF n IS NULL THEN RAISE EXCEPTION 'Invalid next occurrence'; END IF;
  reason:=CASE WHEN NOT v.eligible THEN 'TARGET_INELIGIBLE' WHEN v.next_run_at<ts-interval '120 seconds' THEN 'MISFIRE_SKIPPED' WHEN busy THEN 'OVERLAP_SKIPPED' ELSE NULL END;
  e:=gen_random_uuid();
  INSERT INTO public.schedule_executions(execution_id,schedule_id,scheduled_at,schedule_revision,execution_status,provider_run_id,claimed_at,completed_at,error_code)
  VALUES(e,v.schedule_id,v.next_run_at,v.revision,CASE WHEN reason IS NULL THEN 'claimed' ELSE 'skipped' END,'manual__dg_schedule_'||e::text,ts,CASE WHEN reason IS NOT NULL THEN ts END,reason);
  UPDATE public.schedule_definitions SET next_run_at=n WHERE schedule_id=v.schedule_id;
  IF reason IS NULL THEN RETURN jsonb_build_object('execution_id',e,'registration_id',v.target_reference_id,'handler_key',v.handler_key,'workflow',v.workflow_identifier,'provider_run_id','manual__dg_schedule_'||e::text,'status','claimed'); END IF;
 END LOOP;
 RETURN NULL;
END$$;
-- Persist uncertain BEFORE the external operation. A crash after this point is
-- reconciled by provider ID; absent provider runs require operator resolution.
CREATE FUNCTION public.scheduler_authorize(p_execution uuid) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE v record;
BEGIN
 PERFORM pg_advisory_xact_lock(410403,1);
 SELECT e.*,s.enabled,s.revision,t.handler_key,h.enabled AS handler_enabled,coalesce(f.can_configure_schedule,false) AS eligible INTO v
 FROM public.schedule_executions e JOIN public.schedule_definitions s USING(schedule_id) JOIN public.execution_targets t USING(target_id) JOIN public.execution_handlers h USING(handler_key) LEFT JOIN public.scheduling_flat_file_targets f ON f.target_id=t.target_id
 WHERE e.execution_id=p_execution FOR UPDATE OF e,s;
 IF NOT FOUND OR v.execution_status<>'claimed' THEN RETURN false; END IF;
 IF NOT v.enabled OR NOT v.handler_enabled OR NOT v.eligible OR v.schedule_revision<>v.revision THEN
  UPDATE public.schedule_executions SET execution_status='skipped',completed_at=clock_timestamp(),error_code='AUTHORITY_CHANGED' WHERE execution_id=p_execution; RETURN false;
 END IF;
 UPDATE public.schedule_executions SET execution_status='uncertain',error_code='DISPATCH_UNCONFIRMED' WHERE execution_id=p_execution; RETURN true;
END$$;
CREATE FUNCTION public.scheduler_observe(p_execution uuid,p_state text,p_orchestration uuid) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
BEGIN
 PERFORM pg_advisory_xact_lock(410403,1);
 IF p_state IS NULL OR p_state NOT IN ('dispatched','running','success','failed') OR p_orchestration IS NULL THEN RAISE EXCEPTION 'Invalid observation'; END IF;
 UPDATE public.schedule_executions SET execution_status=p_state,orchestration_id=p_orchestration,dispatched_at=coalesce(dispatched_at,clock_timestamp()),completed_at=CASE WHEN p_state IN ('success','failed') THEN clock_timestamp() END,error_code=CASE WHEN p_state='failed' THEN 'AIRFLOW_FAILED' ELSE NULL END
 WHERE execution_id=p_execution AND execution_status IN ('uncertain','dispatched','running') AND NOT (execution_status='running' AND p_state='dispatched') AND (orchestration_id IS NULL OR orchestration_id=p_orchestration);
 RETURN FOUND;
END$$;
-- Preserve projection column order and append execution history and activation readiness.
CREATE OR REPLACE VIEW public.scheduling_flat_file_targets WITH (security_barrier=true) AS
SELECT r.id AS registration_id, r.tenant_id AS workspace_id, w.name AS workspace_name,
 r.dataset_id,d.dataset_name,r.source_key,r.status AS registration_status,'flat_file'::text AS target_type,'flat_file_bronze'::text AS handler_key,
 t.target_id,t.schedule_blocked_reason,(e.registration_id IS NOT NULL) AS currently_eligible,
 (e.registration_id IS NOT NULL AND t.schedule_blocked_reason IS NULL) AS can_configure_schedule,
 s.schedule_id,s.frequency,s.minute_of_hour,s.local_execution_time,s.iso_day_of_week,s.timezone,s.enabled,s.next_run_at,s.overlap_policy,s.misfire_policy,s.revision,
 coalesce(h.enabled,false) AS handler_enabled, last.scheduled_at AS last_scheduled_at,last.execution_status AS last_execution_status
FROM public.data_source_registrations r JOIN public.data_source_extraction_configs c ON c.registration_id=r.id JOIN public.tenants w ON w.id=r.tenant_id
LEFT JOIN public.source_dataset_catalogue d ON d.dataset_id=r.dataset_id AND d.source_key=r.source_key
LEFT JOIN public.eligible_flat_file_extraction_config e ON e.registration_id=r.id AND e.workspace_id=r.tenant_id
LEFT JOIN public.execution_targets t ON t.target_type='flat_file' AND t.target_reference_id=r.id AND t.workspace_id=r.tenant_id
LEFT JOIN public.schedule_definitions s ON s.target_id=t.target_id
LEFT JOIN public.execution_handlers h ON h.handler_key='flat_file_bronze'
LEFT JOIN LATERAL(SELECT x.scheduled_at,x.execution_status FROM public.schedule_executions x WHERE x.schedule_id=s.schedule_id ORDER BY x.scheduled_at DESC LIMIT 1) last ON true
WHERE e.registration_id IS NOT NULL OR t.target_id IS NOT NULL;
REVOKE ALL ON FUNCTION public.scheduler_next(text,smallint,time,smallint,text,timestamptz),public.scheduler_activate(uuid,bigint,boolean,uuid),public.scheduler_pending(),public.scheduler_claim(),public.scheduler_authorize(uuid),public.scheduler_observe(uuid,text,uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.scheduler_activate(uuid,bigint,boolean,uuid) TO datagene_platform_prod_user;
GRANT EXECUTE ON FUNCTION public.scheduler_pending(),public.scheduler_claim(),public.scheduler_authorize(uuid),public.scheduler_observe(uuid,text,uuid) TO datagene_scheduler_prod;

-- Scheduling rehearsal candidate; source SHA256 31cbf2676e50a68daf179a9577baac1b867b3a8bfcd564dd126200ad129281ce
DO $$ BEGIN IF current_setting('datagene.production_promotion',true) IS DISTINCT FROM 'G3C-05F3' OR current_database()<>'datagene_platform_prod' OR current_user<>'postgres' OR pg_is_in_recovery() THEN RAISE EXCEPTION 'Approved Production promotion required'; END IF; END $$;
SET LOCAL lock_timeout='5s';
SET LOCAL statement_timeout='90s';
DO $$BEGIN
 IF current_database()<>'datagene_platform_prod' OR current_user<>'postgres' THEN RAISE EXCEPTION 'Isolated postgres only'; END IF;
 IF EXISTS(SELECT 1 FROM public.schedule_definitions WHERE enabled OR next_run_at IS NOT NULL) OR EXISTS(SELECT 1 FROM public.schedule_executions WHERE execution_status IN ('claimed','uncertain','dispatched','running')) THEN RAISE EXCEPTION 'Disabled and idle baseline required'; END IF;
END$$;
ALTER TABLE public.schedule_executions ADD COLUMN dispatch_acknowledged_at timestamptz, ADD COLUMN last_observed_at timestamptz;
-- Legacy dispatched_at retains its old meaning for existing rows. New rows only
-- populate it on confirmed submission; reconciliation alone cannot invent it.
CREATE FUNCTION public.scheduler_acknowledge(p_execution uuid,p_orchestration uuid) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE stamp timestamptz;
BEGIN
 PERFORM pg_advisory_xact_lock(410403,1);
 IF p_orchestration IS NULL THEN RAISE EXCEPTION 'Invalid orchestration'; END IF;
 stamp:=clock_timestamp();
 UPDATE public.schedule_executions SET execution_status='dispatched',orchestration_id=p_orchestration,dispatched_at=stamp,dispatch_acknowledged_at=stamp,error_code=NULL
 WHERE execution_id=p_execution AND execution_status='uncertain' AND (orchestration_id IS NULL OR orchestration_id=p_orchestration);
 RETURN FOUND;
END$$;
CREATE OR REPLACE FUNCTION public.scheduler_observe(p_execution uuid, p_state text, p_orchestration uuid)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
DECLARE
    v_observed_at timestamptz;
BEGIN
    PERFORM pg_advisory_xact_lock(410403,1);

    IF p_state IS NULL
       OR p_state NOT IN (
           'dispatched','running','success','failed'
       )
       OR p_orchestration IS NULL
    THEN
        RAISE EXCEPTION 'Invalid observation';
    END IF;

    v_observed_at := clock_timestamp();

    UPDATE public.schedule_executions
    SET execution_status = p_state,
        orchestration_id = p_orchestration,
        last_observed_at = v_observed_at,
        completed_at = CASE
            WHEN p_state IN ('success','failed')
            THEN v_observed_at
        END,
        error_code = CASE
            WHEN p_state = 'failed'
            THEN 'AIRFLOW_FAILED'
            ELSE NULL
        END
    WHERE execution_id = p_execution
      AND execution_status IN (
          'uncertain','dispatched','running'
      )
      AND NOT (
          execution_status = 'running'
          AND p_state = 'dispatched'
      )
      AND (
          orchestration_id IS NULL
          OR orchestration_id = p_orchestration
      );

    RETURN FOUND;
END
$function$;
REVOKE ALL ON FUNCTION public.scheduler_acknowledge(uuid,uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.scheduler_acknowledge(uuid,uuid) TO datagene_scheduler_prod;

-- Scheduling rehearsal candidate; source SHA256 7f7443784bad2d692c569038cbc52b1a6dbc95a08ad6537629bf1119d47a7d0e
DO $$ BEGIN IF current_setting('datagene.production_promotion',true) IS DISTINCT FROM 'G3C-05F3' OR current_database()<>'datagene_platform_prod' OR current_user<>'postgres' OR pg_is_in_recovery() THEN RAISE EXCEPTION 'Approved Production promotion required'; END IF; END $$;
SET LOCAL lock_timeout='5s';
SET LOCAL statement_timeout='90s';
SET LOCAL search_path=pg_catalog,public;
DO $$BEGIN
 IF current_database()<>'datagene_platform_prod' OR current_user<>'postgres' THEN RAISE EXCEPTION 'Isolated postgres only'; END IF;
 IF EXISTS(SELECT 1 FROM public.schedule_definitions WHERE enabled OR next_run_at IS NOT NULL) OR EXISTS(SELECT 1 FROM public.schedule_executions WHERE execution_status IN ('claimed','uncertain','dispatched','running')) THEN RAISE EXCEPTION 'Disabled idle baseline required'; END IF;
END$$;
LOCK TABLE public.data_source_extraction_configs IN ACCESS EXCLUSIVE MODE;
CREATE TEMP TABLE before_sources AS SELECT to_jsonb(t)-'extraction_frequency' AS row_data FROM public.data_source_extraction_configs t;
CREATE TEMP TABLE before_schedules AS SELECT to_jsonb(t) AS row_data FROM public.schedule_definitions t;
CREATE TEMP TABLE before_eligible AS SELECT to_jsonb(t)-'extraction_frequency' AS row_data FROM public.eligible_flat_file_extraction_config t;
-- Discover dependent ordinary views, including the newer scheduling views.
-- RESTRICT is intentional: any unsupported dependency aborts the transaction.
CREATE TEMP TABLE core_views AS
WITH RECURSIVE tree(oid,depth,path) AS (
 SELECT 'public.eligible_flat_file_sources'::regclass::oid,0,ARRAY['public.eligible_flat_file_sources'::regclass::oid]
 UNION ALL
 SELECT v.oid,t.depth+1,t.path||v.oid FROM tree t
 JOIN pg_depend d ON d.refclassid='pg_class'::regclass AND d.refobjid=t.oid AND d.classid='pg_rewrite'::regclass
 JOIN pg_rewrite r ON r.oid=d.objid JOIN pg_class v ON v.oid=r.ev_class
 WHERE v.relkind='v' AND NOT v.oid=ANY(t.path)
), levels AS (SELECT oid,max(depth) depth FROM tree GROUP BY oid)
SELECT c.oid,l.depth,n.nspname,c.relname,c.relowner,c.relacl,c.reloptions,pg_get_viewdef(c.oid,true) AS definition,obj_description(c.oid,'pg_class') AS description
FROM levels l JOIN pg_class c ON c.oid=l.oid JOIN pg_namespace n ON n.oid=c.relnamespace;
CREATE TEMP TABLE core_column_acl AS
SELECT v.oid AS view_oid,a.attname,g.grantor,g.grantee,g.privilege_type,g.is_grantable
FROM core_views v JOIN pg_attribute a ON a.attrelid=v.oid
CROSS JOIN LATERAL aclexplode(a.attacl) g
WHERE a.attnum>0 AND NOT a.attisdropped;
CREATE TEMP TABLE before_history AS SELECT to_jsonb(t) AS row_data FROM public.schedule_executions t;
CREATE TEMP TABLE before_targets AS SELECT to_jsonb(t) AS row_data FROM public.scheduling_flat_file_targets t;
DO $$DECLARE v record; g record; s text; newoid oid;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM core_views WHERE relname='eligible_flat_file_extraction_config') THEN RAISE EXCEPTION 'Expected dependency missing'; END IF;
 IF (SELECT count(*) FROM core_views)<>5 OR EXISTS(SELECT 1 FROM core_views WHERE (nspname,relname) NOT IN (('public','eligible_flat_file_sources'),('public','eligible_flat_file_extraction_config'),('public','scheduling_flat_file_targets'),('extraction_runtime','authorised_file_loads'),('extraction_runtime','file_load_authority'))) THEN RAISE EXCEPTION 'Unexpected view inventory'; END IF;
 IF (SELECT count(*) FROM core_column_acl)<>1 OR NOT EXISTS(SELECT 1 FROM core_column_acl a JOIN core_views cv ON cv.oid=a.view_oid WHERE cv.nspname='public' AND cv.relname='eligible_flat_file_sources' AND a.attname='workspace_id' AND a.grantor=cv.relowner AND a.grantee='datagene_storage_discovery_prod'::regrole::oid AND a.privilege_type='SELECT' AND NOT a.is_grantable) THEN RAISE EXCEPTION 'Unexpected column ACL inventory'; END IF;
 IF NOT EXISTS(SELECT 1 FROM core_views WHERE nspname='public' AND relname='scheduling_flat_file_targets' AND reloptions=ARRAY['security_barrier=true']::text[]) THEN RAISE EXCEPTION 'Security barrier baseline missing'; END IF;
 FOR v IN SELECT * FROM core_views LOOP
  IF v.nspname NOT IN ('public','extraction_runtime') OR v.relowner<>(SELECT oid FROM pg_roles WHERE rolname='postgres') OR (v.reloptions IS NOT NULL AND NOT (v.nspname='public' AND v.relname='scheduling_flat_file_targets' AND v.reloptions=ARRAY['security_barrier=true']::text[])) OR EXISTS(SELECT 1 FROM pg_attribute a WHERE a.attrelid=v.oid AND a.attnum>0 AND col_description(v.oid,a.attnum) IS NOT NULL) OR EXISTS(SELECT 1 FROM pg_trigger t WHERE t.tgrelid=v.oid) OR EXISTS(SELECT 1 FROM pg_seclabel l WHERE l.classoid='pg_class'::regclass AND l.objoid=v.oid) OR EXISTS(SELECT 1 FROM pg_rewrite r WHERE r.ev_class=v.oid AND r.rulename<>'_RETURN') THEN RAISE EXCEPTION 'Unsupported view metadata: %',v.relname; END IF;
  IF EXISTS(SELECT 1 FROM aclexplode(v.relacl) a WHERE a.grantor<>v.relowner) THEN RAISE EXCEPTION 'Unsupported ACL grantor: %',v.relname; END IF;
 END LOOP;
 FOR v IN SELECT * FROM core_views ORDER BY depth DESC LOOP EXECUTE format('DROP VIEW %I.%I RESTRICT',v.nspname,v.relname); END LOOP;
 EXECUTE 'ALTER TABLE public.data_source_extraction_configs DROP COLUMN extraction_frequency RESTRICT';
 FOR v IN SELECT * FROM core_views ORDER BY depth ASC LOOP
  s:=v.definition;
  IF v.relname IN ('eligible_flat_file_sources','eligible_flat_file_extraction_config') THEN
   s:=regexp_replace(s,'[[:space:]]+[ce]\.extraction_frequency,','', 'g');
  END IF;
  IF s ~* 'extraction_frequency' THEN RAISE EXCEPTION 'Unresolved frequency reference in %',v.relname; END IF;
  EXECUTE format('CREATE VIEW %I.%I%s AS %s',v.nspname,v.relname,CASE WHEN v.reloptions IS NOT NULL THEN ' WITH (security_barrier=true)' ELSE '' END,s);
  newoid:=to_regclass(format('%I.%I',v.nspname,v.relname));
  -- Clear creation-time default grants, then restore original effective ACL.
  FOR g IN SELECT DISTINCT a.grantee FROM pg_class c CROSS JOIN LATERAL aclexplode(coalesce(c.relacl,acldefault('r',c.relowner))) a WHERE c.oid=newoid AND a.grantee<>v.relowner LOOP
   EXECUTE format('REVOKE ALL ON %I.%I FROM %s',v.nspname,v.relname,CASE WHEN g.grantee=0 THEN 'PUBLIC' ELSE quote_ident(pg_get_userbyid(g.grantee)) END);
  END LOOP;
  FOR g IN SELECT * FROM aclexplode(coalesce(v.relacl,acldefault('r',v.relowner))) WHERE grantee<>v.relowner LOOP
   EXECUTE format('GRANT %s ON %I.%I TO %s%s',g.privilege_type,v.nspname,v.relname,CASE WHEN g.grantee=0 THEN 'PUBLIC' ELSE quote_ident(pg_get_userbyid(g.grantee)) END,CASE WHEN g.is_grantable THEN ' WITH GRANT OPTION' ELSE '' END);
  END LOOP;
  FOR g IN SELECT * FROM core_column_acl WHERE view_oid=v.oid LOOP
   EXECUTE format('GRANT %s (%I) ON %I.%I TO %I',g.privilege_type,g.attname,v.nspname,v.relname,pg_get_userbyid(g.grantee));
  END LOOP;
  IF EXISTS((SELECT attname,grantor,grantee,privilege_type,is_grantable FROM core_column_acl WHERE view_oid=v.oid EXCEPT SELECT a.attname,ga.grantor,ga.grantee,ga.privilege_type,ga.is_grantable FROM pg_attribute a CROSS JOIN LATERAL aclexplode(a.attacl) ga WHERE a.attrelid=newoid AND a.attnum>0) UNION ALL (SELECT a.attname,ga.grantor,ga.grantee,ga.privilege_type,ga.is_grantable FROM pg_attribute a CROSS JOIN LATERAL aclexplode(a.attacl) ga WHERE a.attrelid=newoid AND a.attnum>0 EXCEPT SELECT attname,grantor,grantee,privilege_type,is_grantable FROM core_column_acl WHERE view_oid=v.oid)) THEN RAISE EXCEPTION 'Column ACL drift: %',v.relname; END IF;
  IF EXISTS(SELECT 1 FROM pg_class c WHERE c.oid=newoid AND (c.reloptions IS DISTINCT FROM v.reloptions OR c.relowner<>v.relowner)) THEN RAISE EXCEPTION 'View option or owner drift: %',v.relname; END IF;
  IF v.description IS NOT NULL THEN EXECUTE format('COMMENT ON VIEW %I.%I IS %L',v.nspname,v.relname,v.description); END IF;
  IF EXISTS((SELECT grantor,grantee,privilege_type,is_grantable FROM aclexplode(coalesce(v.relacl,acldefault('r',v.relowner))) EXCEPT SELECT a.grantor,a.grantee,a.privilege_type,a.is_grantable FROM pg_class c CROSS JOIN LATERAL aclexplode(coalesce(c.relacl,acldefault('r',c.relowner))) a WHERE c.oid=newoid) UNION ALL (SELECT a.grantor,a.grantee,a.privilege_type,a.is_grantable FROM pg_class c CROSS JOIN LATERAL aclexplode(coalesce(c.relacl,acldefault('r',c.relowner))) a WHERE c.oid=newoid EXCEPT SELECT grantor,grantee,privilege_type,is_grantable FROM aclexplode(coalesce(v.relacl,acldefault('r',v.relowner))))) THEN RAISE EXCEPTION 'ACL drift: %',v.relname; END IF;
 END LOOP;
END$$;
DO $$BEGIN
 IF EXISTS((SELECT row_data FROM before_sources EXCEPT ALL SELECT to_jsonb(t) FROM public.data_source_extraction_configs t) UNION ALL (SELECT to_jsonb(t) FROM public.data_source_extraction_configs t EXCEPT ALL SELECT row_data FROM before_sources)) THEN RAISE EXCEPTION 'Source configuration drift'; END IF;
 IF EXISTS((SELECT row_data FROM before_schedules EXCEPT ALL SELECT to_jsonb(t) FROM public.schedule_definitions t) UNION ALL (SELECT to_jsonb(t) FROM public.schedule_definitions t EXCEPT ALL SELECT row_data FROM before_schedules)) THEN RAISE EXCEPTION 'Schedule drift'; END IF;
 IF EXISTS((SELECT row_data FROM before_eligible EXCEPT ALL SELECT to_jsonb(t) FROM public.eligible_flat_file_extraction_config t) UNION ALL (SELECT to_jsonb(t) FROM public.eligible_flat_file_extraction_config t EXCEPT ALL SELECT row_data FROM before_eligible)) THEN RAISE EXCEPTION 'Eligibility drift'; END IF;
END$$;
DO $$BEGIN
 IF EXISTS((SELECT row_data FROM before_history EXCEPT ALL SELECT to_jsonb(t) FROM public.schedule_executions t) UNION ALL (SELECT to_jsonb(t) FROM public.schedule_executions t EXCEPT ALL SELECT row_data FROM before_history)) THEN RAISE EXCEPTION 'Execution history drift'; END IF;
 IF EXISTS((SELECT row_data FROM before_targets EXCEPT ALL SELECT to_jsonb(t) FROM public.scheduling_flat_file_targets t) UNION ALL (SELECT to_jsonb(t) FROM public.scheduling_flat_file_targets t EXCEPT ALL SELECT row_data FROM before_targets)) THEN RAISE EXCEPTION 'Scheduling target drift'; END IF;
 IF has_table_privilege('datagene_storage_discovery_prod','public.eligible_flat_file_sources','SELECT') OR NOT has_column_privilege('datagene_storage_discovery_prod','public.eligible_flat_file_sources','workspace_id','SELECT') THEN RAISE EXCEPTION 'Discovery privilege scope drift'; END IF;
END$$;
SELECT dataset_name,currently_eligible,can_configure_schedule,enabled FROM public.scheduling_flat_file_targets ORDER BY dataset_name;

-- Scheduling rehearsal candidate; source SHA256 1d882b235c2db76fd41db982854eb84a590100cc995e7d8865d8fa9d9afb62d6
DO $$ BEGIN IF current_setting('datagene.production_promotion',true) IS DISTINCT FROM 'G3C-05F3' OR current_database()<>'datagene_platform_prod' OR current_user<>'postgres' OR pg_is_in_recovery() THEN RAISE EXCEPTION 'Approved Production promotion required'; END IF; END $$;
DO $$ BEGIN IF current_database()<>'datagene_platform_prod' OR current_user<>'postgres' THEN RAISE EXCEPTION 'Isolated production-named database only'; END IF; END $$;
CREATE OR REPLACE FUNCTION public.scheduler_observe(p_execution uuid, p_state text, p_orchestration uuid)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
DECLARE
    v_observed_at timestamptz;
BEGIN
    PERFORM pg_advisory_xact_lock(410403,1);

    IF p_state IS NULL
       OR p_state NOT IN (
           'dispatched','running','success','failed'
       )
       OR p_orchestration IS NULL
    THEN
        RAISE EXCEPTION 'Invalid observation';
    END IF;

    v_observed_at := clock_timestamp();

    UPDATE public.schedule_executions
    SET execution_status = p_state,
        orchestration_id = p_orchestration,
        last_observed_at = v_observed_at,
        completed_at = CASE
            WHEN p_state IN ('success','failed')
            THEN v_observed_at
        END,
        error_code = CASE
            WHEN p_state = 'failed'
            THEN 'AIRFLOW_FAILED'
            ELSE NULL
        END
    WHERE execution_id = p_execution
      AND execution_status IN (
          'uncertain','dispatched','running'
      )
      AND NOT (
          execution_status = 'running'
          AND p_state = 'dispatched'
      )
      AND (
          orchestration_id IS NULL
          OR orchestration_id = p_orchestration
      );

    RETURN FOUND;
END
$function$;


DO $$ BEGIN
 IF (SELECT count(*) FROM public.execution_handlers)<>1
 OR NOT EXISTS(SELECT 1 FROM public.execution_handlers WHERE handler_key='flat_file_bronze' AND execution_provider='airflow' AND workflow_identifier='datagene_bronze_flat_file_extraction_prod' AND NOT enabled)
 OR EXISTS(SELECT 1 FROM public.execution_targets)
 OR EXISTS(SELECT 1 FROM public.schedule_definitions)
 OR EXISTS(SELECT 1 FROM public.schedule_executions)
 OR EXISTS(SELECT 1 FROM public.scheduling_flat_file_targets)
 OR EXISTS(SELECT 1 FROM public.data_source_extraction_configs)
 OR EXISTS(SELECT 1 FROM public.data_source_registrations)
 OR (SELECT count(*) FROM public.schema_migrations)<>36
 OR EXISTS(SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='data_source_extraction_configs' AND column_name='extraction_frequency')
 OR NOT EXISTS(SELECT 1 FROM pg_roles WHERE rolname='datagene_scheduler_prod' AND NOT rolcanlogin AND NOT rolsuper AND NOT rolcreaterole AND NOT rolcreatedb AND NOT rolbypassrls)
 THEN RAISE EXCEPTION 'Clean disabled scheduling contract failed'; END IF;
 IF NOT has_function_privilege('datagene_scheduler_prod','public.scheduler_claim()','EXECUTE')
 OR NOT has_function_privilege('datagene_scheduler_prod','public.scheduler_pending()','EXECUTE')
 OR has_table_privilege('datagene_scheduler_prod','public.schedule_executions','INSERT,UPDATE,DELETE')
 OR has_function_privilege('datagene_platform_prod_user','public.scheduler_claim()','EXECUTE')
 THEN RAISE EXCEPTION 'Scheduler authority contract failed'; END IF;
END $$;
SET LOCAL ROLE datagene_scheduler_prod;
DO $$ BEGIN
 IF public.scheduler_pending() IS DISTINCT FROM '[]'::jsonb OR public.scheduler_claim() IS NOT NULL THEN
 RAISE EXCEPTION 'An empty scheduler returned work'; END IF;
END $$;
RESET ROLE;
DO $$ BEGIN
 IF EXISTS(SELECT 1 FROM public.schedule_executions) THEN RAISE EXCEPTION 'Empty claim changed history'; END IF;
END $$;
