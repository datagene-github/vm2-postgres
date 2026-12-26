-- Scheduling rehearsal candidate; source SHA256 7f7443784bad2d692c569038cbc52b1a6dbc95a08ad6537629bf1119d47a7d0e
DO $$ BEGIN IF current_setting('datagene.reconciliation_sandbox',true) IS DISTINCT FROM 'on' THEN RAISE EXCEPTION 'Isolated migration sandbox required; never replay on any live database'; END IF; END $$;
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
