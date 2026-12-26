-- Scheduling rehearsal candidate; source SHA256 c92714aa8cf8c128714dd9adc8bd9f388ceca0a8be8af9c1b38829beb0897b6c
DO $$ BEGIN IF current_setting('datagene.reconciliation_sandbox',true) IS DISTINCT FROM 'on' THEN RAISE EXCEPTION 'Isolated migration sandbox required; never replay on any live database'; END IF; END $$;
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
