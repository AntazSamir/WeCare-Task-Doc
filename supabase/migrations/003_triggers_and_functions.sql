-- ============================================================================
-- WeCare PMS — Phase 1 Hardened Functions, Immutability & Maintenance Freeze
-- (003_triggers_and_functions.sql)
--
-- Security Design:
--   1. Every SECURITY DEFINER function pins `SET search_path = pg_catalog, public`
--      and is owned by `wecare_migrator` with EXECUTE revoked from PUBLIC/anon.
--   2. Maintenance freeze checks `pg_catalog.session_user` (NOT `current_user`,
--      which inside SECURITY DEFINER would resolve to the function owner, and
--      NOT a user-settable GUC). Application/worker roles cannot run
--      `SET SESSION AUTHORIZATION` because they are NOSUPERUSER.
--   3. Freeze triggers cover BEFORE INSERT OR UPDATE OR DELETE OR TRUNCATE
--      (FOR EACH STATEMENT) across ALL 24 tables.
--   4. Preserves all 4 SQLite handover immutability triggers + hardens
--      audit_logs against UPDATE/DELETE.
-- ============================================================================

BEGIN;

-- ----------------------------------------------------------------------------
-- 1. JWT / Auth Helper Functions (Fixed search_path, Owned by wecare_migrator)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.current_auth_uid()
RETURNS UUID
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_sub TEXT;
  v_claims TEXT;
BEGIN
  v_sub := NULLIF(pg_catalog.btrim(pg_catalog.current_setting('request.jwt.claim.sub', TRUE)), '');
  IF v_sub IS NULL THEN
    v_claims := NULLIF(pg_catalog.btrim(pg_catalog.current_setting('request.jwt.claims', TRUE)), '');
    IF v_claims IS NOT NULL THEN
      v_sub := NULLIF(pg_catalog.btrim((v_claims::jsonb)->>'sub'), '');
    END IF;
  END IF;

  IF v_sub IS NULL THEN
    RETURN NULL;
  END IF;

  RETURN v_sub::uuid;
EXCEPTION
  WHEN OTHERS THEN
    RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION public.current_pms_user_id()
RETURNS TEXT
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
  SELECT u.id
  FROM public.users u
  WHERE u.auth_user_id = public.current_auth_uid()
    AND u.is_active = TRUE
  LIMIT 1;
$$;

CREATE OR REPLACE FUNCTION public.current_pms_role()
RETURNS TEXT
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
  SELECT u.role
  FROM public.users u
  WHERE u.auth_user_id = public.current_auth_uid()
    AND u.is_active = TRUE
  LIMIT 1;
$$;

CREATE OR REPLACE FUNCTION public.current_pms_team()
RETURNS TEXT
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
  SELECT u.team
  FROM public.users u
  WHERE u.auth_user_id = public.current_auth_uid()
    AND u.is_active = TRUE
  LIMIT 1;
$$;

CREATE OR REPLACE FUNCTION public.is_admission_manager()
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
  SELECT COALESCE(public.current_pms_role() = 'Admission_Manager', FALSE);
$$;

-- ----------------------------------------------------------------------------
-- 2. Maintenance Freeze Assertion & Trigger Function
-- Uses pg_catalog.session_user so:
--   • wecare_app_user (even after SET LOCAL ROLE authenticated) -> BLOCKED
--   • wecare_outbox_worker (servicePool) -> BLOCKED
--   • authenticator (Supabase PostgREST / JS client JWT) -> BLOCKED
--   • Only real postgres / wecare_migrator DB sessions may write during freeze
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.assert_not_in_maintenance_freeze(p_operation TEXT, p_object TEXT)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_read_only BOOLEAN := FALSE;
BEGIN
  SELECT s.read_only INTO v_read_only
  FROM public.system_maintenance_state s
  WHERE s.id = 1;

  IF COALESCE(v_read_only, FALSE) THEN
    IF pg_catalog.session_user NOT IN ('wecare_migrator', 'postgres') THEN
      RAISE EXCEPTION
        'DB_READ_ONLY maintenance freeze is active: % on % denied for session_user=%',
        p_operation, p_object, pg_catalog.session_user
        USING ERRCODE = '55000';
    END IF;
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.enforce_maintenance_read_only()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
BEGIN
  PERFORM public.assert_not_in_maintenance_freeze(
    TG_OP,
    TG_TABLE_SCHEMA || '.' || TG_TABLE_NAME
  );
  RETURN NULL;
END;
$$;

-- ----------------------------------------------------------------------------
-- 3. Guarded Sequence Allocation RPCs (Respects Maintenance Freeze)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.next_task_id()
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_seq BIGINT;
  v_candidate TEXT;
BEGIN
  PERFORM public.assert_not_in_maintenance_freeze('NEXT_SEQUENCE', 'public.task_id_seq');

  LOOP
    v_seq := pg_catalog.nextval('public.task_id_seq');
    v_candidate := 'TSK-' || v_seq::text;
    EXIT WHEN NOT EXISTS (SELECT 1 FROM public.tasks WHERE id = v_candidate);
  END LOOP;

  RETURN v_candidate;
END;
$$;

CREATE OR REPLACE FUNCTION public.next_handover_id(
  p_year INTEGER DEFAULT EXTRACT(YEAR FROM CURRENT_DATE)::INTEGER
)
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_seq INTEGER;
  v_candidate TEXT;
BEGIN
  PERFORM public.assert_not_in_maintenance_freeze('NEXT_SEQUENCE', 'public.handover_sequences');

  INSERT INTO public.handover_sequences (year, last_seq)
  VALUES (p_year, 1)
  ON CONFLICT (year) DO UPDATE
    SET last_seq = public.handover_sequences.last_seq + 1
  RETURNING last_seq INTO v_seq;

  v_candidate := 'HND-' || p_year::text || '-' || pg_catalog.lpad(v_seq::text, 4, '0');

  WHILE EXISTS (SELECT 1 FROM public.document_handovers WHERE id = v_candidate) LOOP
    UPDATE public.handover_sequences
      SET last_seq = last_seq + 1
      WHERE year = p_year
      RETURNING last_seq INTO v_seq;
    v_candidate := 'HND-' || p_year::text || '-' || pg_catalog.lpad(v_seq::text, 4, '0');
  END LOOP;

  RETURN v_candidate;
END;
$$;

CREATE OR REPLACE FUNCTION public.next_request_id(
  p_year INTEGER DEFAULT EXTRACT(YEAR FROM CURRENT_DATE)::INTEGER
)
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_seq INTEGER;
  v_candidate TEXT;
BEGIN
  PERFORM public.assert_not_in_maintenance_freeze('NEXT_SEQUENCE', 'public.handover_request_sequences');

  INSERT INTO public.handover_request_sequences (year, last_seq)
  VALUES (p_year, 1)
  ON CONFLICT (year) DO UPDATE
    SET last_seq = public.handover_request_sequences.last_seq + 1
  RETURNING last_seq INTO v_seq;

  v_candidate := 'REQ-' || p_year::text || '-' || pg_catalog.lpad(v_seq::text, 4, '0');

  WHILE EXISTS (SELECT 1 FROM public.document_requests WHERE id = v_candidate) LOOP
    UPDATE public.handover_request_sequences
      SET last_seq = last_seq + 1
      WHERE year = p_year
      RETURNING last_seq INTO v_seq;
    v_candidate := 'REQ-' || p_year::text || '-' || pg_catalog.lpad(v_seq::text, 4, '0');
  END LOOP;

  RETURN v_candidate;
END;
$$;

-- ----------------------------------------------------------------------------
-- 4. Immutability Trigger Functions (Handovers, Requests & Audit Logs)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.prevent_immutable_table_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
BEGIN
  RAISE EXCEPTION '% is append-only/protected and % is prohibited', TG_TABLE_NAME, TG_OP
    USING ERRCODE = '42501';
END;
$$;

-- Handover Events: immutable (no UPDATE, no DELETE)
DROP TRIGGER IF EXISTS prevent_handover_events_update ON public.handover_events;
CREATE TRIGGER prevent_handover_events_update
  BEFORE UPDATE ON public.handover_events
  FOR EACH ROW
  EXECUTE FUNCTION public.prevent_immutable_table_mutation();

DROP TRIGGER IF EXISTS prevent_handover_events_delete ON public.handover_events;
CREATE TRIGGER prevent_handover_events_delete
  BEFORE DELETE ON public.handover_events
  FOR EACH ROW
  EXECUTE FUNCTION public.prevent_immutable_table_mutation();

-- Document Handovers & Requests: protected from deletion
DROP TRIGGER IF EXISTS prevent_document_handovers_delete ON public.document_handovers;
CREATE TRIGGER prevent_document_handovers_delete
  BEFORE DELETE ON public.document_handovers
  FOR EACH ROW
  EXECUTE FUNCTION public.prevent_immutable_table_mutation();

DROP TRIGGER IF EXISTS prevent_document_requests_delete ON public.document_requests;
CREATE TRIGGER prevent_document_requests_delete
  BEFORE DELETE ON public.document_requests
  FOR EACH ROW
  EXECUTE FUNCTION public.prevent_immutable_table_mutation();

-- Audit Logs: immutable (no UPDATE, no DELETE)
DROP TRIGGER IF EXISTS prevent_audit_logs_update ON public.audit_logs;
CREATE TRIGGER prevent_audit_logs_update
  BEFORE UPDATE ON public.audit_logs
  FOR EACH ROW
  EXECUTE FUNCTION public.prevent_immutable_table_mutation();

DROP TRIGGER IF EXISTS prevent_audit_logs_delete ON public.audit_logs;
CREATE TRIGGER prevent_audit_logs_delete
  BEFORE DELETE ON public.audit_logs
  FOR EACH ROW
  EXECUTE FUNCTION public.prevent_immutable_table_mutation();

-- ----------------------------------------------------------------------------
-- 5. Attach Maintenance Freeze Triggers (INSERT/UPDATE/DELETE + TRUNCATE)
-- Attached to ALL 24 tables in public schema (FOR EACH STATEMENT).
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  v_table TEXT;
  v_tables TEXT[] := ARRAY[
    'users',
    'universities',
    'admission_intakes',
    'university_programs',
    'university_refund_policies',
    'university_bank_accounts',
    'university_documents',
    'intake_projects',
    'project_consultants',
    'student_applications',
    'intake_student_applications',
    'tasks',
    'notifications',
    'audit_logs',
    'google_sheets_config',
    'handover_sequences',
    'document_handovers',
    'handover_events',
    'sheets_sync_queue',
    'google_sheet_tab_rows',
    'handover_request_sequences',
    'document_requests',
    'system_maintenance_state',
    'google_oauth_credentials'
  ];
BEGIN
  FOREACH v_table IN ARRAY v_tables LOOP
    EXECUTE format('DROP TRIGGER IF EXISTS trg_freeze_%I ON public.%I;', v_table, v_table);
    EXECUTE format(
      'CREATE TRIGGER trg_freeze_%I
       BEFORE INSERT OR UPDATE OR DELETE OR TRUNCATE ON public.%I
       FOR EACH STATEMENT
       EXECUTE FUNCTION public.enforce_maintenance_read_only();',
      v_table, v_table
    );
  END LOOP;
END
$$;

-- ----------------------------------------------------------------------------
-- 6. Function Ownership & Least-Privilege Execution Grants
-- ----------------------------------------------------------------------------
ALTER FUNCTION public.current_auth_uid() OWNER TO wecare_migrator;
ALTER FUNCTION public.current_pms_user_id() OWNER TO wecare_migrator;
ALTER FUNCTION public.current_pms_role() OWNER TO wecare_migrator;
ALTER FUNCTION public.current_pms_team() OWNER TO wecare_migrator;
ALTER FUNCTION public.is_admission_manager() OWNER TO wecare_migrator;
ALTER FUNCTION public.assert_not_in_maintenance_freeze(TEXT, TEXT) OWNER TO wecare_migrator;
ALTER FUNCTION public.enforce_maintenance_read_only() OWNER TO wecare_migrator;
ALTER FUNCTION public.next_task_id() OWNER TO wecare_migrator;
ALTER FUNCTION public.next_handover_id(INTEGER) OWNER TO wecare_migrator;
ALTER FUNCTION public.next_request_id(INTEGER) OWNER TO wecare_migrator;
ALTER FUNCTION public.prevent_immutable_table_mutation() OWNER TO wecare_migrator;

REVOKE ALL ON FUNCTION public.current_auth_uid() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.current_pms_user_id() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.current_pms_role() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.current_pms_team() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.is_admission_manager() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.assert_not_in_maintenance_freeze(TEXT, TEXT) FROM PUBLIC, anon, authenticated, wecare_app_user, wecare_outbox_worker;
REVOKE ALL ON FUNCTION public.enforce_maintenance_read_only() FROM PUBLIC, anon, authenticated, wecare_app_user, wecare_outbox_worker;
REVOKE ALL ON FUNCTION public.prevent_immutable_table_mutation() FROM PUBLIC, anon, authenticated, wecare_app_user, wecare_outbox_worker;
REVOKE ALL ON FUNCTION public.next_task_id() FROM PUBLIC, anon, wecare_outbox_worker;
REVOKE ALL ON FUNCTION public.next_handover_id(INTEGER) FROM PUBLIC, anon, wecare_outbox_worker;
REVOKE ALL ON FUNCTION public.next_request_id(INTEGER) FROM PUBLIC, anon, wecare_outbox_worker;

GRANT EXECUTE ON FUNCTION public.current_auth_uid() TO authenticated;
GRANT EXECUTE ON FUNCTION public.current_pms_user_id() TO authenticated;
GRANT EXECUTE ON FUNCTION public.current_pms_role() TO authenticated;
GRANT EXECUTE ON FUNCTION public.current_pms_team() TO authenticated;
GRANT EXECUTE ON FUNCTION public.is_admission_manager() TO authenticated;
GRANT EXECUTE ON FUNCTION public.next_task_id() TO authenticated;
GRANT EXECUTE ON FUNCTION public.next_handover_id(INTEGER) TO authenticated;
GRANT EXECUTE ON FUNCTION public.next_request_id(INTEGER) TO authenticated;

-- ----------------------------------------------------------------------------
-- 7. Supabase Realtime Publication Setup (Conditional & Idempotent)
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  v_tbl TEXT;
BEGIN
  IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime') THEN
    FOREACH v_tbl IN ARRAY ARRAY['tasks', 'notifications', 'document_handovers'] LOOP
      IF NOT EXISTS (
        SELECT 1 FROM pg_publication_tables
        WHERE pubname = 'supabase_realtime'
          AND schemaname = 'public'
          AND tablename = v_tbl
      ) THEN
        EXECUTE format('ALTER PUBLICATION supabase_realtime ADD TABLE public.%I;', v_tbl);
      END IF;
    END LOOP;
  END IF;
END
$$;

COMMIT;
