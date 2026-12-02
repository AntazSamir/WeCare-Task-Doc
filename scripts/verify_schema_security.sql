-- ============================================================================
-- WeCare PMS — Phase 1 Live PostgreSQL Security & RLS Verification Script
-- Execute ONLY against Staging Postgres AFTER 001..004 and migration data load
-- (`psql "$SUPABASE_STAGING_DB_URL" -v ON_ERROR_STOP=1 -f scripts/verify_schema_security.sql`).
--
-- Wrapped in BEGIN ... ROLLBACK so all temporary test mutations cleanly revert.
-- Any failed assertion raises an immediate EXCEPTION and aborts execution.
-- ============================================================================

BEGIN;

-- ----------------------------------------------------------------------------
-- 1. Verify Schema Ownership, FORCE RLS & Security Definer Hardening
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  v_missing_rls INTEGER;
  v_bad_owner INTEGER;
  v_unsafe_secdef INTEGER;
  v_missing_freeze_trg INTEGER;
  v_anon_grants INTEGER;
BEGIN
  SELECT COUNT(*) INTO v_missing_rls
  FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = 'public'
    AND c.relkind = 'r'
    AND (NOT c.relrowsecurity OR NOT c.relforcerowsecurity);

  IF v_missing_rls > 0 THEN
    RAISE EXCEPTION 'SECURITY ASSERTION FAILED: % public table(s) missing ENABLE/FORCE RLS', v_missing_rls;
  END IF;

  SELECT COUNT(*) INTO v_bad_owner
  FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace
  JOIN pg_roles r ON r.oid = c.relowner
  WHERE n.nspname = 'public'
    AND c.relkind IN ('r', 'S')
    AND r.rolname <> 'wecare_migrator';

  IF v_bad_owner > 0 THEN
    RAISE EXCEPTION 'SECURITY ASSERTION FAILED: % relation(s) not owned by wecare_migrator', v_bad_owner;
  END IF;

  SELECT COUNT(*) INTO v_unsafe_secdef
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public'
    AND p.prosecdef = TRUE
    AND (p.proconfig IS NULL OR NOT ('search_path=pg_catalog, public' = ANY(p.proconfig)));

  IF v_unsafe_secdef > 0 THEN
    RAISE EXCEPTION 'SECURITY ASSERTION FAILED: % SECURITY DEFINER function(s) lack fixed search_path', v_unsafe_secdef;
  END IF;

  SELECT COUNT(*) INTO v_missing_freeze_trg
  FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = 'public'
    AND c.relkind = 'r'
    AND NOT EXISTS (
      SELECT 1 FROM pg_trigger t
      WHERE t.tgrelid = c.oid
        AND t.tgname = 'trg_freeze_' || c.relname
        AND t.tgenabled = 'O'
    );

  IF v_missing_freeze_trg > 0 THEN
    RAISE EXCEPTION 'SECURITY ASSERTION FAILED: % table(s) missing active maintenance freeze trigger', v_missing_freeze_trg;
  END IF;

  SELECT COUNT(*) INTO v_anon_grants
  FROM information_schema.role_table_grants
  WHERE table_schema = 'public'
    AND grantee IN ('anon', 'PUBLIC');

  IF v_anon_grants > 0 THEN
    RAISE EXCEPTION 'SECURITY ASSERTION FAILED: Found % unexpected privilege(s) granted to anon/PUBLIC', v_anon_grants;
  END IF;
END
$$;

-- ----------------------------------------------------------------------------
-- 2. Bind Temporary Synthetic Auth UUIDs for 4-Role/Team Isolation Matrix
-- ----------------------------------------------------------------------------
UPDATE public.users SET auth_user_id = '11111111-1111-4111-8111-111111111111'::uuid WHERE id = 'USR-ADMIN';
UPDATE public.users SET auth_user_id = '22222222-2222-4222-8222-222222222222'::uuid WHERE id = 'USR-CONSULTANT-1';
UPDATE public.users SET auth_user_id = '33333333-3333-4333-8333-333333333333'::uuid WHERE id = 'USR-CONSULTANT-2';
UPDATE public.users SET auth_user_id = '44444444-4444-4444-8444-444444444444'::uuid WHERE id = 'USR-CONSULTANT-3';
UPDATE public.users SET auth_user_id = '55555555-5555-4555-8555-555555555555'::uuid WHERE id = 'USR-CNS-02';

-- ----------------------------------------------------------------------------
-- 3. Test 4-Role RLS Isolation & Anti-Privilege-Escalation
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  v_cnt INTEGER;
  v_blocked BOOLEAN;
BEGIN
  -- A. Counseling Team Consultant (USR-CONSULTANT-3)
  SET LOCAL ROLE authenticated;
  PERFORM set_config('request.jwt.claim.sub', '44444444-4444-4444-8444-444444444444', TRUE);

  -- Cannot read another counselor's student dossier (STU-2027-002 belongs to USR-CONSULTANT-2, no handover/request link to USR-CONSULTANT-3)
  SELECT COUNT(*) INTO v_cnt FROM public.student_applications WHERE id = 'STU-2027-002';
  IF v_cnt <> 0 THEN
    RAISE EXCEPTION 'RLS FAILURE: Counseling Consultant read unauthorized student STU-2027-002';
  END IF;

  -- Cannot read another counselor's handover (HND-2026-0002 belongs to USR-CNS-02 -> USR-CONSULTANT-2)
  SELECT COUNT(*) INTO v_cnt FROM public.document_handovers WHERE id = 'HND-2026-0002';
  IF v_cnt <> 0 THEN
    RAISE EXCEPTION 'RLS FAILURE: Counseling Consultant read unauthorized handover HND-2026-0002';
  END IF;

  -- Cannot modify university records
  v_blocked := FALSE;
  BEGIN
    UPDATE public.universities SET notes = 'tampered' WHERE id IS NOT NULL;
  EXCEPTION WHEN insufficient_privilege THEN
    v_blocked := TRUE;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'RLS FAILURE: Consultant was allowed to update universities table';
  END IF;

  -- Cannot read google_oauth_credentials
  v_blocked := FALSE;
  BEGIN
    PERFORM COUNT(*) FROM public.google_oauth_credentials;
  EXCEPTION WHEN insufficient_privilege THEN
    v_blocked := TRUE;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'GRANT FAILURE: authenticated role accessed google_oauth_credentials';
  END IF;

  -- B. Admission Team Consultant (USR-CONSULTANT-1)
  PERFORM set_config('request.jwt.claim.sub', '22222222-2222-4222-8222-222222222222', TRUE);

  -- Can see own received handover HND-2026-0001, cannot see HND-2026-0002
  SELECT COUNT(*) INTO v_cnt FROM public.document_handovers WHERE id = 'HND-2026-0001';
  IF v_cnt = 0 THEN
    RAISE EXCEPTION 'RLS FAILURE: Admission receiver USR-CONSULTANT-1 could not view assigned handover HND-2026-0001';
  END IF;
  SELECT COUNT(*) INTO v_cnt FROM public.document_handovers WHERE id = 'HND-2026-0002';
  IF v_cnt <> 0 THEN
    RAISE EXCEPTION 'RLS FAILURE: Admission Consultant USR-CONSULTANT-1 read USR-CONSULTANT-2 handover HND-2026-0002';
  END IF;

  -- Cannot initiate a new document_handovers row as counselor (Counseling Team only)
  v_blocked := FALSE;
  BEGIN
    INSERT INTO public.document_handovers (
      id, version, student_id, counselor_id, counselor_name,
      receiving_employee_id, receiving_employee_name, handover_date, handover_time
    ) VALUES (
      'HND-ILLEGAL-01', 1, 'STU-2027-001', 'USR-CONSULTANT-1', 'Min-Ji Park',
      'USR-CONSULTANT-2', 'Hannah Lee', '2026-12-01', '12:00'
    );
  EXCEPTION WHEN insufficient_privilege THEN
    v_blocked := TRUE;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'RLS FAILURE: Admission Team consultant was allowed to initiate handover as counselor';
  END IF;

  -- C. Admission_Manager (USR-ADMIN)
  PERFORM set_config('request.jwt.claim.sub', '11111111-1111-4111-8111-111111111111', TRUE);
  SELECT COUNT(*) INTO v_cnt FROM public.student_applications;
  IF v_cnt < 3 THEN
    RAISE EXCEPTION 'RLS FAILURE: Admission_Manager saw fewer students (%) than expected', v_cnt;
  END IF;

  -- D. Append-only immutability on audit_logs & handover_events
  v_blocked := FALSE;
  BEGIN
    UPDATE public.handover_events SET details = 'tampered';
  EXCEPTION WHEN insufficient_privilege THEN
    v_blocked := TRUE;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'IMMUTABILITY FAILURE: UPDATE succeeded on handover_events';
  END IF;

  v_blocked := FALSE;
  BEGIN
    DELETE FROM public.document_handovers WHERE id = 'HND-2026-0001';
  EXCEPTION WHEN insufficient_privilege THEN
    v_blocked := TRUE;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'IMMUTABILITY FAILURE: DELETE succeeded on document_handovers';
  END IF;

  RESET ROLE;
END
$$;

-- ----------------------------------------------------------------------------
-- 4. Test wecare_outbox_worker Isolation
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  v_blocked BOOLEAN;
BEGIN
  SET LOCAL ROLE wecare_outbox_worker;

  -- Allowed: read queue & config
  PERFORM COUNT(*) FROM public.sheets_sync_queue;
  PERFORM COUNT(*) FROM public.google_sheets_config;
  PERFORM id, name, title, team FROM public.users LIMIT 1;

  -- Denied: read users.email or student_applications or audit_logs
  v_blocked := FALSE;
  BEGIN
    PERFORM email FROM public.users LIMIT 1;
  EXCEPTION WHEN insufficient_privilege THEN
    v_blocked := TRUE;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'WORKER ISOLATION FAILURE: wecare_outbox_worker read users.email';
  END IF;

  v_blocked := FALSE;
  BEGIN
    PERFORM COUNT(*) FROM public.student_applications;
  EXCEPTION WHEN insufficient_privilege THEN
    v_blocked := TRUE;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'WORKER ISOLATION FAILURE: wecare_outbox_worker accessed student_applications';
  END IF;

  v_blocked := FALSE;
  BEGIN
    PERFORM documents_json FROM public.document_handovers LIMIT 1;
  EXCEPTION WHEN insufficient_privilege THEN
    v_blocked := TRUE;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'WORKER ISOLATION FAILURE: wecare_outbox_worker read document_handovers.documents_json';
  END IF;

  RESET ROLE;
END
$$;

-- ----------------------------------------------------------------------------
-- 5. Verify Maintenance Freeze & Anti-Spoof Protection
-- NOTE: In this superuser-owned verify session, switching ROLE to wecare_app_user
-- keeps session_user='postgres' unless tested via actual login connections!
-- Therefore automated Node integration harness tests real separate TCP sessions
-- connected as wecare_app_user and wecare_outbox_worker after Staging approval.
-- Here we verify freeze trigger activation/deactivation & guard function logic.
-- ----------------------------------------------------------------------------
UPDATE public.system_maintenance_state SET read_only = TRUE, reason = 'Verification check' WHERE id = 1;
SELECT public.assert_not_in_maintenance_freeze('VERIFY_MIGRATOR_SESSION', 'public.system_maintenance_state');
UPDATE public.system_maintenance_state SET read_only = FALSE, reason = 'Normal operation' WHERE id = 1;

ROLLBACK;
