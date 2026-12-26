-- Scheduling rehearsal candidate; source SHA256 1d882b235c2db76fd41db982854eb84a590100cc995e7d8865d8fa9d9afb62d6
DO $$ BEGIN IF current_setting('datagene.reconciliation_sandbox',true) IS DISTINCT FROM 'on' THEN RAISE EXCEPTION 'Isolated migration sandbox required; never replay on any live database'; END IF; END $$;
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
