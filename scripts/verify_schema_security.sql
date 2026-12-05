-- ============================================================================
-- WeCare PMS — Phase 1 PostgreSQL Security, RLS, Field Auth & Freeze Verification
-- Execute against Local PG 15 test cluster or Staging Postgres AFTER 001..004
-- and migration data load (including synthetic fixtures):
--   psql "$DB_URL" -v ON_ERROR_STOP=1 -f scripts/verify_schema_security.sql
--
-- Wrapped in BEGIN ... ROLLBACK so all temporary test mutations cleanly revert.
-- Any failed assertion raises an immediate EXCEPTION and aborts execution.
-- ============================================================================

BEGIN;

-- ----------------------------------------------------------------------------
-- 1. Verify Schema Ownership, FORCE RLS, Search Path & Grant Hardening
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  v_missing_rls INTEGER;
  v_bad_owner INTEGER;
  v_unsafe_funcs INTEGER;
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

  SELECT COUNT(*) INTO v_unsafe_funcs
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public'
    AND (p.prosecdef = TRUE OR p.proname LIKE 'enforce_%')
    AND (p.proconfig IS NULL OR NOT ('search_path=pg_catalog, public' = ANY(p.proconfig)));

  IF v_unsafe_funcs > 0 THEN
    RAISE EXCEPTION 'SECURITY ASSERTION FAILED: % function(s) lack fixed search_path', v_unsafe_funcs;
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
-- 3. Test 4-Role RLS Isolation, Immutability, & DDL Lockdown
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  v_cnt INTEGER;
  v_blocked BOOLEAN;
BEGIN
  -- A. Counseling Team Consultant (USR-CONSULTANT-3)
  SET LOCAL ROLE authenticated;
  PERFORM set_config('request.jwt.claim.sub', '44444444-4444-4444-8444-444444444444', TRUE);

  -- Cannot read another counselor's student dossier (STU-2027-002)
  SELECT COUNT(*) INTO v_cnt FROM public.student_applications WHERE id = 'STU-2027-002';
  IF v_cnt <> 0 THEN
    RAISE EXCEPTION 'RLS FAILURE: Counseling Consultant read unauthorized student STU-2027-002';
  END IF;

  -- Cannot read another counselor's handover (HND-2026-0002 belongs to USR-CNS-02 -> USR-CONSULTANT-2)
  SELECT COUNT(*) INTO v_cnt FROM public.document_handovers WHERE id = 'HND-2026-0002';
  IF v_cnt <> 0 THEN
    RAISE EXCEPTION 'RLS FAILURE: Counseling Consultant read unauthorized handover HND-2026-0002';
  END IF;

  -- Cannot modify or insert university records (UPDATE filters 0 rows via RLS USING; INSERT throws 42501)
  UPDATE public.universities SET notes = 'tampered' WHERE id IS NOT NULL;
  GET DIAGNOSTICS v_cnt = ROW_COUNT;
  IF v_cnt <> 0 THEN
    RAISE EXCEPTION 'RLS FAILURE: Consultant updated % universities row(s)', v_cnt;
  END IF;

  v_blocked := FALSE;
  BEGIN
    INSERT INTO public.universities (
      id, name_en, name_ko, city, ranking, website_url, topik_requirement, ielts_requirement
    ) VALUES (
      'UNI-ILLEGAL', 'Fake', 'Fake', 'Seoul', '99', 'https://example.com', '4', '6.0'
    );
  EXCEPTION WHEN insufficient_privilege THEN
    v_blocked := TRUE;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'RLS FAILURE: Consultant was allowed to insert into universities table';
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

  -- Cannot ALTER/DISABLE TRIGGER on tables owned by wecare_migrator
  v_blocked := FALSE;
  BEGIN
    ALTER TABLE public.document_handovers DISABLE TRIGGER trg_freeze_document_handovers;
  EXCEPTION WHEN insufficient_privilege THEN
    v_blocked := TRUE;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'DDL FAILURE: authenticated disabled freeze trigger';
  END IF;

  -- B. Admission Team Consultant (USR-CONSULTANT-1)
  PERFORM set_config('request.jwt.claim.sub', '22222222-2222-4222-8222-222222222222', TRUE);

  SELECT COUNT(*) INTO v_cnt FROM public.document_handovers WHERE id = 'HND-2026-0001';
  IF v_cnt = 0 THEN
    RAISE EXCEPTION 'RLS FAILURE: Admission receiver USR-CONSULTANT-1 could not view HND-2026-0001';
  END IF;
  SELECT COUNT(*) INTO v_cnt FROM public.document_handovers WHERE id = 'HND-2026-0002';
  IF v_cnt <> 0 THEN
    RAISE EXCEPTION 'RLS FAILURE: Admission Consultant USR-CONSULTANT-1 read USR-CONSULTANT-2 handover HND-2026-0002';
  END IF;

  -- Cannot initiate a new document_handovers row as counselor
  v_blocked := FALSE;
  BEGIN
    INSERT INTO public.document_handovers (
      id, version, student_id, counselor_id, counselor_name,
      receiving_employee_id, receiving_employee_name, handover_date, handover_time,
      total_documents, documents_json
    ) VALUES (
      'HND-ILLEGAL-01', 1, 'STU-2027-001', 'USR-CONSULTANT-1', 'Min-Ji Park',
      'USR-CONSULTANT-2', 'Hannah Lee', '2026-12-01', '12:00',
      1, '[{"id":"x1","documentName":"Passport","status":"Pending","deliveryBatch":1}]'::jsonb
    );
  EXCEPTION WHEN insufficient_privilege THEN
    v_blocked := TRUE;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'RLS FAILURE: Admission Team consultant was allowed to initiate handover as counselor';
  END IF;

  -- C. Field-Level Handover & Request Workflow Authorization Enforcement
  -- C1. Counselor USR-CNS-02 owns HND-2026-0002 (Partially Received) and REQ-2026-0002 (Partially Fulfilled)
  PERFORM set_config('request.jwt.claim.sub', '55555555-5555-4555-8555-555555555555', TRUE);

  -- Counselor cannot reassign receiving_employee_id or counselor_id
  v_blocked := FALSE;
  BEGIN
    UPDATE public.document_handovers
    SET receiving_employee_id = 'USR-CONSULTANT-1', version = 3, status = 'Follow-up Delivered'
    WHERE id = 'HND-2026-0002';
  EXCEPTION WHEN insufficient_privilege THEN
    v_blocked := TRUE;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'AUTH FAILURE: Counselor altered protected receiving_employee_id on HND-2026-0002';
  END IF;

  -- Counselor cannot self-approve HND-2026-0002 as Accepted
  v_blocked := FALSE;
  BEGIN
    UPDATE public.document_handovers
    SET version = 3,
        status = 'Accepted',
        last_acknowledged_by_id = 'USR-CNS-02',
        last_acknowledged_at = now(),
        counselor_sheet_sync_status = 'Pending',
        receiver_sheet_sync_status = 'Pending',
        master_sheet_sync_status = 'Pending'
    WHERE id = 'HND-2026-0002';
  EXCEPTION WHEN insufficient_privilege THEN
    v_blocked := TRUE;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'AUTH FAILURE: Counselor self-accepted HND-2026-0002';
  END IF;

  -- Counselor cannot change assigned_counselor_id or mark Completed on REQ-2026-0002
  v_blocked := FALSE;
  BEGIN
    UPDATE public.document_requests
    SET assigned_counselor_id = 'USR-CONSULTANT-3'
    WHERE id = 'REQ-2026-0002';
  EXCEPTION WHEN insufficient_privilege THEN
    v_blocked := TRUE;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'AUTH FAILURE: Counselor reassigned REQ-2026-0002';
  END IF;

  v_blocked := FALSE;
  BEGIN
    UPDATE public.document_requests
    SET status = 'Completed', completed_at = now()
    WHERE id = 'REQ-2026-0002';
  EXCEPTION WHEN insufficient_privilege THEN
    v_blocked := TRUE;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'AUTH FAILURE: Counselor marked REQ-2026-0002 Completed';
  END IF;

  -- C2. Admission receiver USR-CONSULTANT-2 cannot mark HND-2026-0002 Accepted while an item is Missing
  PERFORM set_config('request.jwt.claim.sub', '33333333-3333-4333-8333-333333333333', TRUE);
  v_blocked := FALSE;
  BEGIN
    UPDATE public.document_handovers
    SET version = 3,
        status = 'Accepted',
        last_acknowledged_by_id = 'USR-CONSULTANT-2',
        last_acknowledged_at = now(),
        counselor_sheet_sync_status = 'Pending',
        receiver_sheet_sync_status = 'Pending',
        master_sheet_sync_status = 'Pending'
    WHERE id = 'HND-2026-0002';
  EXCEPTION WHEN insufficient_privilege THEN
    v_blocked := TRUE;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'AUTH FAILURE: Receiver marked HND-2026-0002 Accepted while items were not all Received';
  END IF;

  -- C2b. Option A (P1-FIX-01b): Another Counseling Team member (USR-CONSULTANT-3) CANNOT submit follow-up on HND-2026-0002 (belongs to USR-CNS-02)
  PERFORM set_config('request.jwt.claim.sub', '44444444-4444-4444-8444-444444444444', TRUE);
  UPDATE public.document_handovers
  SET version = 3, status = 'Follow-up Delivered'
  WHERE id = 'HND-2026-0002';
  GET DIAGNOSTICS v_cnt = ROW_COUNT;
  IF v_cnt <> 0 THEN
    RAISE EXCEPTION 'AUTH FAILURE (P1-FIX-01b): Non-assigned counselor updated % row(s) on HND-2026-0002', v_cnt;
  END IF;

  -- D. Admission_Manager (USR-ADMIN, Admission Team) visibility, handover restrictions & finalized immutability
  PERFORM set_config('request.jwt.claim.sub', '11111111-1111-4111-8111-111111111111', TRUE);
  SELECT COUNT(*) INTO v_cnt FROM public.student_applications;
  IF v_cnt < 3 THEN
    RAISE EXCEPTION 'RLS FAILURE: Admission_Manager saw fewer students (%) than expected', v_cnt;
  END IF;

  -- P1-FIX-01: Admission_Manager in Admission Team CANNOT initiate a handover as counselor
  v_blocked := FALSE;
  BEGIN
    INSERT INTO public.document_handovers (
      id, version, student_id, counselor_id, counselor_name,
      receiving_employee_id, receiving_employee_name, handover_date, handover_time,
      total_documents, documents_json
    ) VALUES (
      'HND-ILLEGAL-ADM', 1, 'STU-2027-001', 'USR-ADMIN', 'Samiul Alam',
      'USR-CONSULTANT-1', 'Min-Ji Park', '2026-12-01', '12:00',
      1, '[{"id":"x1","documentName":"Passport","status":"Pending","deliveryBatch":1}]'::jsonb
    );
  EXCEPTION WHEN insufficient_privilege THEN
    v_blocked := TRUE;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'AUTH FAILURE (P1-FIX-01): Admission_Manager in Admission Team was allowed to initiate handover';
  END IF;

  -- P1-FIX-01 / P1-FIX-01b: Admission_Manager CANNOT submit counselor follow-up on another counselor's handover
  v_blocked := FALSE;
  BEGIN
    UPDATE public.document_handovers
    SET version = 3,
        status = 'Follow-up Delivered',
        counselor_sheet_sync_status = 'Pending',
        receiver_sheet_sync_status = 'Pending',
        master_sheet_sync_status = 'Pending'
    WHERE id = 'HND-2026-0002';
  EXCEPTION WHEN insufficient_privilege THEN
    v_blocked := TRUE;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'AUTH FAILURE (P1-FIX-01b): Admission_Manager submitted follow-up on another counselor handover';
  END IF;

  -- Accepted HND-2026-0001 payload is finalized and locked even against Admission_Manager
  v_blocked := FALSE;
  BEGIN
    UPDATE public.document_handovers
    SET version = 3,
        status = 'Disputed',
        last_acknowledged_by_id = 'USR-ADMIN',
        last_acknowledged_at = now(),
        counselor_sheet_sync_status = 'Pending',
        receiver_sheet_sync_status = 'Pending',
        master_sheet_sync_status = 'Pending'
    WHERE id = 'HND-2026-0001';
  EXCEPTION WHEN insufficient_privilege THEN
    v_blocked := TRUE;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'AUTH FAILURE: Accepted handover HND-2026-0001 was modified';
  END IF;

  -- E. Append-only immutability on audit_logs & handover_events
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
-- 4. Test wecare_outbox_worker Isolation (when session role may SET ROLE worker)
--    Separate TCP login verification always runs in phase1_security_and_migration.test.ts
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  v_blocked BOOLEAN;
BEGIN
  IF NOT pg_has_role(CURRENT_USER, 'wecare_outbox_worker', 'MEMBER') THEN
    RAISE NOTICE 'Skipping in-session SET ROLE wecare_outbox_worker check for non-superuser %; verified via direct TCP worker session', CURRENT_USER;
    RETURN;
  END IF;

  SET LOCAL ROLE wecare_outbox_worker;

  PERFORM COUNT(*) FROM public.sheets_sync_queue;
  PERFORM COUNT(*) FROM public.google_sheets_config;
  PERFORM id, name, title, team FROM public.users LIMIT 1;

  -- Allowed: update sheet sync status column on document_handovers
  UPDATE public.document_handovers
  SET last_sync_error = 'probe-ok'
  WHERE id = 'HND-2026-0002';

  -- Denied: read users.email, student_applications, or documents_json; or mutate status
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

  v_blocked := FALSE;
  BEGIN
    UPDATE public.document_handovers SET status = 'Accepted' WHERE id = 'HND-2026-0002';
  EXCEPTION WHEN insufficient_privilege THEN
    v_blocked := TRUE;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'WORKER ISOLATION FAILURE: wecare_outbox_worker updated document_handovers.status';
  END IF;

  RESET ROLE;
END
$$;

-- ----------------------------------------------------------------------------
-- 5. Verify Maintenance State Transition (Full Separate-Session Freeze Tests
--    execute via real TCP logins in tests/phase1_security_and_migration.test.ts)
-- ----------------------------------------------------------------------------
UPDATE public.system_maintenance_state SET read_only = TRUE, reason = 'Verification check' WHERE id = 1;
SELECT public.assert_not_in_maintenance_freeze('VERIFY_MIGRATOR_SESSION', 'public.system_maintenance_state');
UPDATE public.system_maintenance_state SET read_only = FALSE, reason = 'Normal operation' WHERE id = 1;

ROLLBACK;
