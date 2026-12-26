-- Functional state transitions run in a subtransaction. No scheduler/handler
-- activation or synthetic execution history is committed.
DO $accept$
DECLARE
  eligible uuid := __ELIGIBLE__;
  revoked uuid := __REVOKED__;
  actor uuid := __ACTOR__;
  rev bigint;
  sid uuid;
  res jsonb;
  exec_id uuid;
  orch uuid := gen_random_uuid();
  rejected boolean := false;
BEGIN
  SELECT s.schedule_id,s.revision INTO STRICT sid,rev FROM public.schedule_definitions s
  JOIN public.execution_targets t USING(target_id) WHERE t.target_reference_id=eligible;
  IF public.scheduler_next('daily',NULL,'01:30'::time,NULL,'Europe/London','2026-03-28 23:59:00+00'::timestamptz)
    IS DISTINCT FROM '2026-03-30 00:30:00+00'::timestamptz THEN
    RAISE EXCEPTION 'Spring-forward scheduling test failed';
  END IF;
  BEGIN
    EXECUTE 'SET LOCAL ROLE datagene_platform_prod_user';
    BEGIN
      PERFORM public.configure_flat_file_schedule(revoked,1,'daily',NULL,'09:00'::time,NULL,'Europe/London');
    EXCEPTION WHEN SQLSTATE '42501' THEN
      IF SQLERRM <> 'Target not eligible for scheduling' THEN RAISE; END IF;
      rejected:=true;
    END;
    IF NOT rejected THEN RAISE EXCEPTION 'Revoked scheduling target was not rejected'; END IF;
    res:=public.configure_flat_file_schedule(eligible,rev,'hourly',5::smallint,NULL,NULL,'Europe/London');
    rev:=(res->>'revision')::bigint;
    rejected:=false;
    BEGIN
      PERFORM public.scheduler_activate(eligible,rev,true,actor);
    EXCEPTION WHEN SQLSTATE '42501' THEN
      IF SQLERRM <> 'Process not eligible or controller not commissioned' THEN RAISE; END IF;
      rejected:=true;
    END;
    IF NOT rejected THEN RAISE EXCEPTION 'Disabled handler was not rejected'; END IF;
    EXECUTE 'RESET ROLE';
    -- Test commissioning inside the rollback-only subtransaction.
    UPDATE public.execution_handlers SET enabled=true WHERE handler_key='flat_file_bronze';
    EXECUTE 'SET LOCAL ROLE datagene_platform_prod_user';
    res:=public.scheduler_activate(eligible,rev,true,actor);
    IF (res->>'enabled')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'Activation failed'; END IF;
    EXECUTE 'RESET ROLE';
    UPDATE public.schedule_definitions SET next_run_at=clock_timestamp()-interval '1 second' WHERE schedule_id=sid;
    EXECUTE 'SET LOCAL ROLE datagene_scheduler_prod';
    IF current_user<>'datagene_scheduler_prod' THEN RAISE EXCEPTION 'Scheduler role switch failed'; END IF;
    res:=public.scheduler_claim();
    IF res->>'status' IS DISTINCT FROM 'claimed' OR res->>'registration_id' IS DISTINCT FROM eligible::text
       OR res->>'workflow' IS DISTINCT FROM 'datagene_bronze_flat_file_extraction_prod' THEN RAISE EXCEPTION 'Claim failed'; END IF;
    exec_id:=(res->>'execution_id')::uuid;
    IF public.scheduler_authorize(exec_id) IS DISTINCT FROM true THEN RAISE EXCEPTION 'Dispatch authority failed'; END IF;
    IF public.scheduler_authorize(exec_id) IS DISTINCT FROM false THEN RAISE EXCEPTION 'Duplicate authorization accepted'; END IF;
    IF public.scheduler_pending()->0->>'status' IS DISTINCT FROM 'uncertain' THEN RAISE EXCEPTION 'Uncertain dispatch not persisted'; END IF;
    IF public.scheduler_acknowledge(exec_id,orch) IS DISTINCT FROM true THEN RAISE EXCEPTION 'Dispatch acknowledgement failed'; END IF;
    IF public.scheduler_observe(exec_id,'running',orch) IS DISTINCT FROM true THEN RAISE EXCEPTION 'Running observation failed'; END IF;
    IF public.scheduler_observe(exec_id,'dispatched',orch) IS DISTINCT FROM false THEN RAISE EXCEPTION 'State regression accepted'; END IF;
    IF public.scheduler_observe(exec_id,'success',gen_random_uuid()) IS DISTINCT FROM false THEN RAISE EXCEPTION 'Mismatched orchestration accepted'; END IF;
    IF public.scheduler_observe(exec_id,'success',orch) IS DISTINCT FROM true THEN RAISE EXCEPTION 'Completion observation failed'; END IF;
    IF public.scheduler_pending() IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'Pending execution after completion'; END IF;
    EXECUTE 'RESET ROLE';
    IF NOT EXISTS(SELECT 1 FROM public.schedule_executions WHERE execution_id=exec_id AND execution_status='success'
       AND dispatch_acknowledged_at IS NOT NULL AND last_observed_at IS NOT NULL AND completed_at IS NOT NULL)
       THEN RAISE EXCEPTION 'Execution history incomplete'; END IF;
    RAISE EXCEPTION USING ERRCODE='PZ001',MESSAGE='G3C_SCHEDULER_TEST_ROLLBACK';
  EXCEPTION WHEN SQLSTATE 'PZ001' THEN
    IF SQLERRM<>'G3C_SCHEDULER_TEST_ROLLBACK' THEN RAISE; END IF;
  END;
  IF EXISTS(SELECT 1 FROM public.execution_handlers WHERE enabled) OR EXISTS(SELECT 1 FROM public.schedule_definitions WHERE enabled OR next_run_at IS NOT NULL)
     OR EXISTS(SELECT 1 FROM public.schedule_executions) THEN RAISE EXCEPTION 'Scheduling test changes survived rollback'; END IF;
END
$accept$;
