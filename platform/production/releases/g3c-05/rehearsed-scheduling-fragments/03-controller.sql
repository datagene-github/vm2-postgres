-- Scheduling rehearsal candidate; source SHA256 9425dc521e249958c8e6ba84aa0a0a5c4779617ec95f903bb409aac6a9a25154
DO $$ BEGIN IF current_setting('datagene.reconciliation_sandbox',true) IS DISTINCT FROM 'on' THEN RAISE EXCEPTION 'Isolated migration sandbox required; never replay on any live database'; END IF; END $$;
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
