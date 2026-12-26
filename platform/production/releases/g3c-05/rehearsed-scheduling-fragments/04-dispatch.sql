-- Scheduling rehearsal candidate; source SHA256 31cbf2676e50a68daf179a9577baac1b867b3a8bfcd564dd126200ad129281ce
DO $$ BEGIN IF current_setting('datagene.reconciliation_sandbox',true) IS DISTINCT FROM 'on' THEN RAISE EXCEPTION 'Isolated migration sandbox required; never replay on any live database'; END IF; END $$;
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
