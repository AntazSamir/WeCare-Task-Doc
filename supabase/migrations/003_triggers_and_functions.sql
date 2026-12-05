-- ============================================================================
-- WeCare PMS — Phase 1 Hardened Functions, Immutability, Custody Validation &
-- Maintenance Freeze (003_triggers_and_functions.sql)
--
-- Security Design:
--   1. Every SECURITY DEFINER function pins `SET search_path = pg_catalog, public`
--      and is owned by `wecare_migrator` with EXECUTE revoked from PUBLIC/anon.
--   2. Maintenance freeze checks `SESSION_USER` (unqualified PostgreSQL SQL
--      keyword — NOT `pg_catalog.session_user` which is invalid syntax, NOT
--      `current_user` which resolves to function owner inside SECURITY DEFINER,
--      and NOT any user-settable GUC). Application/worker roles cannot run
--      `SET SESSION AUTHORIZATION` because they are NOSUPERUSER.
--   3. Freeze triggers cover BEFORE INSERT OR UPDATE OR DELETE OR TRUNCATE
--      (FOR EACH STATEMENT) across ALL 24 tables.
--   4. Field-level & workflow-state triggers (`enforce_document_handovers_auth`,
--      `enforce_document_requests_auth`) prevent counselors, receivers, or
--      workers from mutating protected identity, custody, or payload fields.
--   5. Preserves all 4 SQLite handover immutability triggers + hardens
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
-- Uses PostgreSQL keyword `SESSION_USER` so:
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
    IF SESSION_USER NOT IN ('wecare_migrator', 'postgres') THEN
      RAISE EXCEPTION
        'DB_READ_ONLY maintenance freeze is active: % on % denied for session_user=%',
        p_operation, p_object, SESSION_USER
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
-- 4. Strict Field-Level & Workflow Authorization Triggers
-- NOTE: Trigger functions themselves MUST be `SECURITY INVOKER` (with pinned
-- `SET search_path = pg_catalog, public`) so `CURRENT_USER` accurately detects
-- `wecare_outbox_worker` vs `authenticated` vs `postgres`/`wecare_migrator`!
-- Cross-row validation lookups use narrow read-only `SECURITY DEFINER` helpers.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._pms_user_in_active_team(p_user_id TEXT, p_team TEXT)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.users u
    WHERE u.id = p_user_id
      AND u.team = p_team
      AND u.is_active = TRUE
  );
$$;

CREATE OR REPLACE FUNCTION public._pms_open_request_matches(
  p_request_id TEXT,
  p_student_id TEXT,
  p_counselor_id TEXT
)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.document_requests r
    WHERE r.id = p_request_id
      AND r.student_id = p_student_id
      AND r.assigned_counselor_id = p_counselor_id
      AND r.status = 'Open'
      AND r.linked_handover_id IS NULL
  );
$$;

CREATE OR REPLACE FUNCTION public._pms_handover_link_info(
  p_handover_id TEXT,
  p_student_id TEXT,
  p_counselor_id TEXT
)
RETURNS TABLE (
  matches_party BOOLEAN,
  actor_is_receiver BOOLEAN,
  handover_status TEXT
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
  SELECT
    (h.student_id = p_student_id AND h.counselor_id = p_counselor_id) AS matches_party,
    (h.receiving_employee_id = public.current_pms_user_id()) AS actor_is_receiver,
    h.status AS handover_status
  FROM public.document_handovers h
  WHERE h.id = p_handover_id
    AND (
      public.is_admission_manager()
      OR h.counselor_id = public.current_pms_user_id()
      OR h.receiving_employee_id = public.current_pms_user_id()
      OR EXISTS (
        SELECT 1 FROM public.document_requests r
        WHERE r.linked_handover_id = h.id
          AND (r.requested_by_id = public.current_pms_user_id()
               OR r.assigned_counselor_id = public.current_pms_user_id())
      )
      OR EXISTS (
        SELECT 1 FROM public.document_requests r
        WHERE r.student_id = p_student_id
          AND r.assigned_counselor_id = public.current_pms_user_id()
          AND r.status = 'Open'
      )
    )
  LIMIT 1;
$$;

CREATE OR REPLACE FUNCTION public.enforce_document_handovers_auth()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_actor_id TEXT;
  v_actor_team TEXT;
  v_is_admin BOOLEAN;
  v_only_sync_changed BOOLEAN;
  v_old_len INTEGER;
  v_new_len INTEGER;
  v_i INTEGER;
  v_old_item JSONB;
  v_new_item JSONB;
  v_old_fu JSONB;
  v_new_fu JSONB;
  v_new_fu_len INTEGER;
  v_old_fu_len INTEGER;
BEGIN
  -- Migration / admin maintenance sessions bypass workflow trigger checks
  -- (Still bound by trg_freeze_document_handovers and immutability delete trigger)
  IF CURRENT_USER IN ('postgres', 'wecare_migrator', 'service_role') THEN
    RETURN NEW;
  END IF;

  -- Service outbox worker may ONLY update sheet sync tracking fields
  IF CURRENT_USER = 'wecare_outbox_worker' THEN
    IF TG_OP = 'INSERT' THEN
      RAISE EXCEPTION 'wecare_outbox_worker cannot insert document_handovers' USING ERRCODE = '42501';
    END IF;
    IF NEW.id IS DISTINCT FROM OLD.id
       OR NEW.version IS DISTINCT FROM OLD.version
       OR NEW.student_id IS DISTINCT FROM OLD.student_id
       OR NEW.counselor_id IS DISTINCT FROM OLD.counselor_id
       OR NEW.counselor_name IS DISTINCT FROM OLD.counselor_name
       OR NEW.receiving_employee_id IS DISTINCT FROM OLD.receiving_employee_id
       OR NEW.receiving_employee_name IS DISTINCT FROM OLD.receiving_employee_name
       OR NEW.handover_date IS DISTINCT FROM OLD.handover_date
       OR NEW.handover_time IS DISTINCT FROM OLD.handover_time
       OR NEW.status IS DISTINCT FROM OLD.status
       OR NEW.total_documents IS DISTINCT FROM OLD.total_documents
       OR NEW.documents_json IS DISTINCT FROM OLD.documents_json
       OR NEW.follow_up_deliveries_json IS DISTINCT FROM OLD.follow_up_deliveries_json
       OR NEW.general_remarks IS DISTINCT FROM OLD.general_remarks
       OR NEW.package_seal_number IS DISTINCT FROM OLD.package_seal_number
       OR NEW.created_at IS DISTINCT FROM OLD.created_at
       OR NEW.updated_at IS DISTINCT FROM OLD.updated_at
       OR NEW.last_acknowledged_at IS DISTINCT FROM OLD.last_acknowledged_at
       OR NEW.last_acknowledged_by_id IS DISTINCT FROM OLD.last_acknowledged_by_id
       OR NEW.last_acknowledged_by_name IS DISTINCT FROM OLD.last_acknowledged_by_name
       OR NEW.acknowledgement_type IS DISTINCT FROM OLD.acknowledgement_type
       OR NEW.acknowledgement_notes IS DISTINCT FROM OLD.acknowledgement_notes
       OR NEW.dispute_reason IS DISTINCT FROM OLD.dispute_reason
       OR NEW.request_id IS DISTINCT FROM OLD.request_id THEN
      RAISE EXCEPTION 'wecare_outbox_worker can only update sheet sync columns on document_handovers'
        USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
  END IF;

  v_actor_id := public.current_pms_user_id();
  v_actor_team := public.current_pms_team();
  v_is_admin := public.is_admission_manager();

  IF v_actor_id IS NULL THEN
    RAISE EXCEPTION 'Unauthenticated or inactive PMS user cannot modify document_handovers'
      USING ERRCODE = '42501';
  END IF;

  -- -------------------------
  -- INSERT Rules (Creation)
  -- -------------------------
  IF TG_OP = 'INSERT' THEN
    -- P1-FIX-01: Enforce Counseling Team initiation rule (matches handoverService.ts & 004_rls_policies.sql)
    -- Note: Admission_Manager accounts whose team = 'Counseling Team' may initiate;
    -- Admission_Manager accounts in 'Admission Team' act as receivers/overseers rather than counselors.
    IF v_actor_team <> 'Counseling Team' THEN
      RAISE EXCEPTION 'Only active Counseling Team members may create document handovers'
        USING ERRCODE = '42501';
    END IF;

    IF NEW.counselor_id <> v_actor_id OR NEW.receiving_employee_id = NEW.counselor_id THEN
      RAISE EXCEPTION 'Invalid counselor_id or self-assignment on document_handovers insert'
        USING ERRCODE = '42501';
    END IF;

    IF NOT public._pms_user_in_active_team(NEW.receiving_employee_id, 'Admission Team') THEN
      RAISE EXCEPTION 'receiving_employee_id must belong to an active Admission Team member'
        USING ERRCODE = '42501';
    END IF;

    IF NEW.version <> 1
       OR NEW.status <> 'Pending Receipt'
       OR NEW.follow_up_deliveries_json <> '[]'::jsonb
       OR NEW.last_acknowledged_at IS NOT NULL
       OR NEW.last_acknowledged_by_id IS NOT NULL
       OR NEW.last_acknowledged_by_name IS NOT NULL
       OR NEW.acknowledgement_type IS NOT NULL
       OR NEW.dispute_reason IS NOT NULL
       OR NEW.counselor_sheet_sync_status <> 'Pending'
       OR NEW.receiver_sheet_sync_status <> 'Pending'
       OR NEW.master_sheet_sync_status <> 'Pending' THEN
      RAISE EXCEPTION 'Initial document_handovers state fields cannot be forged on insert'
        USING ERRCODE = '42501';
    END IF;

    IF pg_catalog.jsonb_typeof(NEW.documents_json) <> 'array'
       OR pg_catalog.jsonb_array_length(NEW.documents_json) < 1
       OR NEW.total_documents <> pg_catalog.jsonb_array_length(NEW.documents_json) THEN
      RAISE EXCEPTION 'document_handovers requires at least one item and matching total_documents'
        USING ERRCODE = '22023';
    END IF;

    FOR v_i IN 0 .. (pg_catalog.jsonb_array_length(NEW.documents_json) - 1) LOOP
      v_new_item := NEW.documents_json -> v_i;
      IF COALESCE(v_new_item->>'status', '') <> 'Pending' THEN
        RAISE EXCEPTION 'All document items must start with status Pending on handover creation'
          USING ERRCODE = '42501';
      END IF;
    END LOOP;

    IF NEW.request_id IS NOT NULL THEN
      IF NOT public._pms_open_request_matches(NEW.request_id, NEW.student_id, NEW.counselor_id) THEN
        RAISE EXCEPTION 'Linked document_requests row % is not Open or not assigned to actor/student', NEW.request_id
          USING ERRCODE = '42501';
      END IF;
    END IF;

    RETURN NEW;
  END IF;

  -- -------------------------
  -- UPDATE Rules (Immutable Identity + Field-Level Role Constraints)
  -- -------------------------
  IF NEW.id IS DISTINCT FROM OLD.id
     OR NEW.student_id IS DISTINCT FROM OLD.student_id
     OR NEW.counselor_id IS DISTINCT FROM OLD.counselor_id
     OR NEW.counselor_name IS DISTINCT FROM OLD.counselor_name
     OR NEW.receiving_employee_id IS DISTINCT FROM OLD.receiving_employee_id
     OR NEW.receiving_employee_name IS DISTINCT FROM OLD.receiving_employee_name
     OR NEW.handover_date IS DISTINCT FROM OLD.handover_date
     OR NEW.handover_time IS DISTINCT FROM OLD.handover_time
     OR NEW.total_documents IS DISTINCT FROM OLD.total_documents
     OR NEW.general_remarks IS DISTINCT FROM OLD.general_remarks
     OR NEW.package_seal_number IS DISTINCT FROM OLD.package_seal_number
     OR NEW.created_at IS DISTINCT FROM OLD.created_at
     OR NEW.request_id IS DISTINCT FROM OLD.request_id THEN
    RAISE EXCEPTION 'Protected custody identity/creation fields on document_handovers cannot be modified'
      USING ERRCODE = '42501';
  END IF;

  v_only_sync_changed := (
    NEW.version IS NOT DISTINCT FROM OLD.version
    AND NEW.status IS NOT DISTINCT FROM OLD.status
    AND NEW.documents_json IS NOT DISTINCT FROM OLD.documents_json
    AND NEW.follow_up_deliveries_json IS NOT DISTINCT FROM OLD.follow_up_deliveries_json
    AND NEW.updated_at IS NOT DISTINCT FROM OLD.updated_at
    AND NEW.last_acknowledged_at IS NOT DISTINCT FROM OLD.last_acknowledged_at
    AND NEW.last_acknowledged_by_id IS NOT DISTINCT FROM OLD.last_acknowledged_by_id
    AND NEW.last_acknowledged_by_name IS NOT DISTINCT FROM OLD.last_acknowledged_by_name
    AND NEW.acknowledgement_type IS NOT DISTINCT FROM OLD.acknowledgement_type
    AND NEW.acknowledgement_notes IS NOT DISTINCT FROM OLD.acknowledgement_notes
    AND NEW.dispute_reason IS NOT DISTINCT FROM OLD.dispute_reason
  );

  IF v_only_sync_changed THEN
    IF NOT v_is_admin THEN
      RAISE EXCEPTION 'Only Admission_Manager or outbox worker can modify sheet sync status fields'
        USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
  END IF;

  IF OLD.status = 'Accepted' THEN
    RAISE EXCEPTION 'Finalized Accepted handover % cannot be modified', OLD.id
      USING ERRCODE = '42501';
  END IF;

  IF NEW.version <> OLD.version + 1 THEN
    RAISE EXCEPTION 'document_handovers version must increment monotonically by +1'
      USING ERRCODE = '42501';
  END IF;

  IF NEW.counselor_sheet_sync_status <> 'Pending'
     OR NEW.receiver_sheet_sync_status <> 'Pending'
     OR NEW.master_sheet_sync_status <> 'Pending' THEN
    RAISE EXCEPTION 'Sheet sync statuses must reset to Pending on custody state transitions'
      USING ERRCODE = '42501';
  END IF;

  IF pg_catalog.jsonb_typeof(OLD.documents_json) <> 'array'
     OR pg_catalog.jsonb_typeof(NEW.documents_json) <> 'array' THEN
    RAISE EXCEPTION 'documents_json must remain a JSON array' USING ERRCODE = '22023';
  END IF;

  v_old_len := pg_catalog.jsonb_array_length(OLD.documents_json);
  v_new_len := pg_catalog.jsonb_array_length(NEW.documents_json);
  IF v_old_len <> v_new_len THEN
    RAISE EXCEPTION 'Cannot add or remove document items from an existing handover' USING ERRCODE = '42501';
  END IF;

  -- Check Workflow Branch A: Original Assigned Counselor Follow-Up Delivery (P1-FIX-01 / P1-FIX-01b Option A)
  IF v_actor_id = OLD.counselor_id AND v_actor_id <> OLD.receiving_employee_id THEN
    IF v_actor_team <> 'Counseling Team' THEN
      RAISE EXCEPTION 'Counselor follow-up requires Counseling Team membership' USING ERRCODE = '42501';
    END IF;

    IF OLD.status NOT IN ('Partially Received', 'Disputed') OR NEW.status <> 'Follow-up Delivered' THEN
      RAISE EXCEPTION 'Counselor can only transition Partially Received/Disputed handovers to Follow-up Delivered'
        USING ERRCODE = '42501';
    END IF;

    IF NEW.last_acknowledged_at IS DISTINCT FROM OLD.last_acknowledged_at
       OR NEW.last_acknowledged_by_id IS DISTINCT FROM OLD.last_acknowledged_by_id
       OR NEW.last_acknowledged_by_name IS DISTINCT FROM OLD.last_acknowledged_by_name
       OR NEW.acknowledgement_type IS DISTINCT FROM OLD.acknowledgement_type
       OR NEW.acknowledgement_notes IS DISTINCT FROM OLD.acknowledgement_notes
       OR NEW.dispute_reason IS DISTINCT FROM OLD.dispute_reason THEN
      RAISE EXCEPTION 'Counselor cannot modify acknowledgement or dispute fields' USING ERRCODE = '42501';
    END IF;

    -- Verify follow-up array strictly appends exactly 1 entry attributed to actor
    v_old_fu_len := pg_catalog.jsonb_array_length(OLD.follow_up_deliveries_json);
    v_new_fu_len := pg_catalog.jsonb_array_length(NEW.follow_up_deliveries_json);
    IF v_new_fu_len <> v_old_fu_len + 1 THEN
      RAISE EXCEPTION 'Counselor follow-up must append exactly one follow_up_deliveries_json batch'
        USING ERRCODE = '42501';
    END IF;
    FOR v_i IN 0 .. (v_old_fu_len - 1) LOOP
      IF (NEW.follow_up_deliveries_json -> v_i) IS DISTINCT FROM (OLD.follow_up_deliveries_json -> v_i) THEN
        RAISE EXCEPTION 'Historical follow-up batches cannot be altered by counselor' USING ERRCODE = '42501';
      END IF;
    END LOOP;
    v_new_fu := NEW.follow_up_deliveries_json -> v_old_fu_len;
    IF COALESCE(v_new_fu->>'deliveredById', '') <> v_actor_id
       OR COALESCE(v_new_fu->>'status', '') <> 'Pending Verification' THEN
      RAISE EXCEPTION 'New follow-up batch must attribute deliveredById to actor with Pending Verification status'
        USING ERRCODE = '42501';
    END IF;

    -- Verify documents_json preserves item identities & never self-approves to Received
    FOR v_i IN 0 .. (v_old_len - 1) LOOP
      v_old_item := OLD.documents_json -> v_i;
      v_new_item := NEW.documents_json -> v_i;
      IF COALESCE(v_new_item->>'id', '') IS DISTINCT FROM COALESCE(v_old_item->>'id', '')
         OR COALESCE(v_new_item->>'documentName', '') IS DISTINCT FROM COALESCE(v_old_item->>'documentName', '') THEN
        RAISE EXCEPTION 'Document item id and documentName cannot be altered' USING ERRCODE = '42501';
      END IF;
      IF COALESCE(v_old_item->>'status', '') = 'Received' THEN
        IF v_new_item IS DISTINCT FROM v_old_item THEN
          RAISE EXCEPTION 'Already Received document items cannot be altered by counselor' USING ERRCODE = '42501';
        END IF;
      ELSE
        IF COALESCE(v_new_item->>'status', '') = 'Received' THEN
          RAISE EXCEPTION 'Counselor cannot mark document items as Received' USING ERRCODE = '42501';
        END IF;
        IF (v_new_item->'verifiedAt') IS DISTINCT FROM (v_old_item->'verifiedAt')
           AND COALESCE(v_new_item->>'status', '') <> 'Pending' THEN
          RAISE EXCEPTION 'Counselor can only reset redelivered items to Pending' USING ERRCODE = '42501';
        END IF;
      END IF;
    END LOOP;

    RETURN NEW;
  END IF;

  -- Check Workflow Branch B: Admission Receiver or Admission_Manager Verification
  IF ((v_actor_id = OLD.receiving_employee_id AND v_actor_team = 'Admission Team') OR v_is_admin) THEN
    IF v_actor_id = OLD.counselor_id THEN
      RAISE EXCEPTION 'Counselors cannot acknowledge or verify their own handovers' USING ERRCODE = '42501';
    END IF;

    IF OLD.status NOT IN ('Pending Receipt', 'Partially Received', 'Disputed', 'Follow-up Delivered')
       OR NEW.status NOT IN ('Accepted', 'Partially Received', 'Disputed') THEN
      RAISE EXCEPTION 'Invalid handover verification status transition from % to %', OLD.status, NEW.status
        USING ERRCODE = '42501';
    END IF;

    IF NEW.last_acknowledged_by_id IS DISTINCT FROM v_actor_id
       OR NEW.last_acknowledged_at IS NULL THEN
      RAISE EXCEPTION 'Acknowledgement must record current actor in last_acknowledged_by_id and timestamp'
        USING ERRCODE = '42501';
    END IF;

    -- Receiver cannot add/remove follow-up batches, only transition batch status to Verified
    v_old_fu_len := pg_catalog.jsonb_array_length(OLD.follow_up_deliveries_json);
    v_new_fu_len := pg_catalog.jsonb_array_length(NEW.follow_up_deliveries_json);
    IF v_new_fu_len <> v_old_fu_len THEN
      RAISE EXCEPTION 'Receiver verification cannot add or remove follow-up delivery batches' USING ERRCODE = '42501';
    END IF;
    FOR v_i IN 0 .. (v_old_fu_len - 1) LOOP
      v_old_fu := OLD.follow_up_deliveries_json -> v_i;
      v_new_fu := NEW.follow_up_deliveries_json -> v_i;
      IF COALESCE(v_new_fu->>'batchNumber', '') IS DISTINCT FROM COALESCE(v_old_fu->>'batchNumber', '')
         OR COALESCE(v_new_fu->>'deliveredById', '') IS DISTINCT FROM COALESCE(v_old_fu->>'deliveredById', '')
         OR (v_new_fu->'documentsDelivered') IS DISTINCT FROM (v_old_fu->'documentsDelivered') THEN
        RAISE EXCEPTION 'Receiver cannot tamper with follow-up delivery batch contents' USING ERRCODE = '42501';
      END IF;
    END LOOP;

    -- Verify document item identities preserved & status rules on Accepted
    FOR v_i IN 0 .. (v_old_len - 1) LOOP
      v_old_item := OLD.documents_json -> v_i;
      v_new_item := NEW.documents_json -> v_i;
      IF COALESCE(v_new_item->>'id', '') IS DISTINCT FROM COALESCE(v_old_item->>'id', '')
         OR COALESCE(v_new_item->>'documentName', '') IS DISTINCT FROM COALESCE(v_old_item->>'documentName', '')
         OR COALESCE(v_new_item->>'deliveryBatch', '') IS DISTINCT FROM COALESCE(v_old_item->>'deliveryBatch', '') THEN
        RAISE EXCEPTION 'Receiver cannot rename documents or alter deliveryBatch' USING ERRCODE = '42501';
      END IF;
      IF COALESCE(v_new_item->>'status', '') NOT IN ('Received', 'Missing', 'Incorrect', 'Rejected') THEN
        RAISE EXCEPTION 'Every document item must be verified (Received/Missing/Incorrect/Rejected)'
          USING ERRCODE = '42501';
      END IF;
      IF NEW.status = 'Accepted' AND COALESCE(v_new_item->>'status', '') <> 'Received' THEN
        RAISE EXCEPTION 'Cannot mark handover Accepted while any document item is not Received'
          USING ERRCODE = '42501';
      END IF;
    END LOOP;

    RETURN NEW;
  END IF;

  RAISE EXCEPTION 'Actor % is not authorized to update document_handovers %', v_actor_id, OLD.id
    USING ERRCODE = '42501';
END;
$$;

CREATE OR REPLACE FUNCTION public.enforce_document_requests_auth()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_actor_id TEXT;
  v_actor_team TEXT;
  v_is_admin BOOLEAN;
  v_link RECORD;
BEGIN
  IF CURRENT_USER IN ('postgres', 'wecare_migrator', 'service_role') THEN
    RETURN NEW;
  END IF;

  v_actor_id := public.current_pms_user_id();
  v_actor_team := public.current_pms_team();
  v_is_admin := public.is_admission_manager();

  IF v_actor_id IS NULL THEN
    RAISE EXCEPTION 'Unauthenticated or inactive PMS user cannot modify document_requests'
      USING ERRCODE = '42501';
  END IF;

  -- -------------------------
  -- INSERT Rules
  -- -------------------------
  IF TG_OP = 'INSERT' THEN
    IF NOT v_is_admin AND v_actor_team <> 'Admission Team' THEN
      RAISE EXCEPTION 'Only Admission Team or Admission_Manager can create document_requests'
        USING ERRCODE = '42501';
    END IF;

    IF NEW.requested_by_id <> v_actor_id OR NEW.assigned_counselor_id = NEW.requested_by_id THEN
      RAISE EXCEPTION 'Invalid requested_by_id or self-assignment on document_requests insert'
        USING ERRCODE = '42501';
    END IF;

    IF NOT public._pms_user_in_active_team(NEW.assigned_counselor_id, 'Counseling Team') THEN
      RAISE EXCEPTION 'assigned_counselor_id must belong to an active Counseling Team member'
        USING ERRCODE = '42501';
    END IF;

    IF NEW.status <> 'Open' OR NEW.linked_handover_id IS NOT NULL OR NEW.completed_at IS NOT NULL THEN
      RAISE EXCEPTION 'New document_requests must start Open with no linked_handover_id or completed_at'
        USING ERRCODE = '42501';
    END IF;

    RETURN NEW;
  END IF;

  -- -------------------------
  -- UPDATE Rules (Protected Fields & Role-Scoped Transitions)
  -- -------------------------
  IF OLD.status IN ('Completed', 'Cancelled') THEN
    RAISE EXCEPTION 'Terminal document request % (%) cannot be modified', OLD.id, OLD.status
      USING ERRCODE = '42501';
  END IF;

  IF NEW.id IS DISTINCT FROM OLD.id
     OR NEW.student_id IS DISTINCT FROM OLD.student_id
     OR NEW.requested_by_id IS DISTINCT FROM OLD.requested_by_id
     OR NEW.requested_by_name IS DISTINCT FROM OLD.requested_by_name
     OR NEW.assigned_counselor_id IS DISTINCT FROM OLD.assigned_counselor_id
     OR NEW.assigned_counselor_name IS DISTINCT FROM OLD.assigned_counselor_name
     OR NEW.required_documents_json IS DISTINCT FROM OLD.required_documents_json
     OR NEW.priority IS DISTINCT FROM OLD.priority
     OR NEW.deadline IS DISTINCT FROM OLD.deadline
     OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
    RAISE EXCEPTION 'Protected request identity, counselor assignment, priority, deadline, or items cannot be altered'
      USING ERRCODE = '42501';
  END IF;

  IF OLD.linked_handover_id IS NOT NULL AND NEW.linked_handover_id IS DISTINCT FROM OLD.linked_handover_id THEN
    RAISE EXCEPTION 'linked_handover_id is immutable once linked' USING ERRCODE = '42501';
  END IF;

  -- Transition 1: Cancel (Requester or Admin only, while Open and unlinked)
  IF NEW.status = 'Cancelled' THEN
    IF OLD.status <> 'Open' OR OLD.linked_handover_id IS NOT NULL THEN
      RAISE EXCEPTION 'Cannot cancel request % once handover is linked or status is not Open', OLD.id
        USING ERRCODE = '42501';
    END IF;
    IF NOT v_is_admin AND v_actor_id <> OLD.requested_by_id THEN
      RAISE EXCEPTION 'Only requesting Admission employee or Admission_Manager can cancel document request'
        USING ERRCODE = '42501';
    END IF;
    IF NEW.linked_handover_id IS NOT NULL OR NEW.completed_at IS NOT NULL THEN
      RAISE EXCEPTION 'Cancelled requests cannot set linked_handover_id or completed_at' USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
  END IF;

  -- For all non-cancel transitions, remarks cannot be silently rewritten
  IF NEW.remarks IS DISTINCT FROM OLD.remarks THEN
    RAISE EXCEPTION 'Request remarks cannot be modified outside cancellation' USING ERRCODE = '42501';
  END IF;

  -- Transition 2: Counselor links new handover (Open -> Handover Submitted)
  IF OLD.status = 'Open' AND NEW.status = 'Handover Submitted' THEN
    IF NOT v_is_admin AND v_actor_id <> OLD.assigned_counselor_id THEN
      RAISE EXCEPTION 'Only assigned counselor or Admission_Manager can submit handover link'
        USING ERRCODE = '42501';
    END IF;
    IF NEW.linked_handover_id IS NULL OR NEW.completed_at IS NOT NULL THEN
      RAISE EXCEPTION 'Handover Submitted requires valid linked_handover_id and NULL completed_at'
        USING ERRCODE = '42501';
    END IF;
    SELECT * INTO v_link
    FROM public._pms_handover_link_info(NEW.linked_handover_id, OLD.student_id, OLD.assigned_counselor_id);
    IF v_link IS NULL OR NOT COALESCE(v_link.matches_party, FALSE) THEN
      RAISE EXCEPTION 'linked_handover_id % does not match request student and assigned counselor', NEW.linked_handover_id
        USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
  END IF;

  -- Transition 3: Original assigned counselor follow-up delivery (P1-FIX-01b Option A)
  IF OLD.status IN ('Partially Fulfilled', 'Disputed')
     AND NEW.status = 'In Verification'
     AND v_actor_id = OLD.assigned_counselor_id
     AND v_actor_team = 'Counseling Team' THEN
    IF NEW.completed_at IS NOT NULL THEN
      RAISE EXCEPTION 'Follow-up verification transition cannot set completed_at' USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
  END IF;

  -- Transition 4: Admission verification sync (Completed / Partially Fulfilled / Disputed / In Verification)
  IF OLD.status IN ('Handover Submitted', 'In Verification', 'Partially Fulfilled', 'Disputed')
     AND NEW.status IN ('Completed', 'Partially Fulfilled', 'Disputed', 'In Verification') THEN
    SELECT * INTO v_link
    FROM public._pms_handover_link_info(OLD.linked_handover_id, OLD.student_id, OLD.assigned_counselor_id);

    IF NOT v_is_admin AND NOT (
      v_actor_team = 'Admission Team' AND (
        v_actor_id = OLD.requested_by_id
        OR COALESCE(v_link.actor_is_receiver, FALSE)
      )
    ) THEN
      RAISE EXCEPTION 'Only Admission receiver/requester or Admission_Manager can verify request completion'
        USING ERRCODE = '42501';
    END IF;

    IF NEW.status = 'Completed' THEN
      IF COALESCE(v_link.handover_status, '') <> 'Accepted' OR NEW.completed_at IS NULL THEN
        RAISE EXCEPTION 'Request cannot be marked Completed unless linked handover is Accepted and completed_at is set'
          USING ERRCODE = '42501';
      END IF;
    ELSIF NEW.status = 'In Verification' AND COALESCE(v_link.handover_status, '') <> 'Follow-up Delivered' THEN
      RAISE EXCEPTION 'Request cannot transition to In Verification unless linked handover has a Follow-up Delivered batch'
        USING ERRCODE = '42501';
    ELSIF NEW.completed_at IS NOT NULL THEN
      RAISE EXCEPTION 'completed_at must remain NULL unless request status is Completed' USING ERRCODE = '42501';
    END IF;

    RETURN NEW;
  END IF;

  RAISE EXCEPTION 'Unauthorized or invalid status transition on document_requests % (% -> %)', OLD.id, OLD.status, NEW.status
    USING ERRCODE = '42501';
END;
$$;

DROP TRIGGER IF EXISTS trg_auth_document_handovers ON public.document_handovers;
CREATE TRIGGER trg_auth_document_handovers
  BEFORE INSERT OR UPDATE ON public.document_handovers
  FOR EACH ROW
  EXECUTE FUNCTION public.enforce_document_handovers_auth();

DROP TRIGGER IF EXISTS trg_auth_document_requests ON public.document_requests;
CREATE TRIGGER trg_auth_document_requests
  BEFORE INSERT OR UPDATE ON public.document_requests
  FOR EACH ROW
  EXECUTE FUNCTION public.enforce_document_requests_auth();

-- ----------------------------------------------------------------------------
-- 5. Immutability Trigger Functions (Handovers, Requests & Audit Logs)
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
-- 6. Attach Maintenance Freeze Triggers (INSERT/UPDATE/DELETE + TRUNCATE)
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
-- 7. Function Ownership & Least-Privilege Execution Grants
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
ALTER FUNCTION public.enforce_document_handovers_auth() OWNER TO wecare_migrator;
ALTER FUNCTION public.enforce_document_requests_auth() OWNER TO wecare_migrator;
ALTER FUNCTION public.prevent_immutable_table_mutation() OWNER TO wecare_migrator;
ALTER FUNCTION public._pms_user_in_active_team(TEXT, TEXT) OWNER TO wecare_migrator;
ALTER FUNCTION public._pms_open_request_matches(TEXT, TEXT, TEXT) OWNER TO wecare_migrator;
ALTER FUNCTION public._pms_handover_link_info(TEXT, TEXT, TEXT) OWNER TO wecare_migrator;

REVOKE ALL ON FUNCTION public.current_auth_uid() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.current_pms_user_id() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.current_pms_role() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.current_pms_team() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.is_admission_manager() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.assert_not_in_maintenance_freeze(TEXT, TEXT) FROM PUBLIC, anon, authenticated, wecare_app_user, wecare_outbox_worker;
REVOKE ALL ON FUNCTION public.enforce_maintenance_read_only() FROM PUBLIC, anon, authenticated, wecare_app_user, wecare_outbox_worker;
REVOKE ALL ON FUNCTION public.enforce_document_handovers_auth() FROM PUBLIC, anon, authenticated, wecare_app_user, wecare_outbox_worker;
REVOKE ALL ON FUNCTION public.enforce_document_requests_auth() FROM PUBLIC, anon, authenticated, wecare_app_user, wecare_outbox_worker;
REVOKE ALL ON FUNCTION public.prevent_immutable_table_mutation() FROM PUBLIC, anon, authenticated, wecare_app_user, wecare_outbox_worker;
REVOKE ALL ON FUNCTION public.next_task_id() FROM PUBLIC, anon, wecare_outbox_worker;
REVOKE ALL ON FUNCTION public.next_handover_id(INTEGER) FROM PUBLIC, anon, wecare_outbox_worker;
REVOKE ALL ON FUNCTION public.next_request_id(INTEGER) FROM PUBLIC, anon, wecare_outbox_worker;
REVOKE ALL ON FUNCTION public._pms_user_in_active_team(TEXT, TEXT) FROM PUBLIC, anon, wecare_outbox_worker;
REVOKE ALL ON FUNCTION public._pms_open_request_matches(TEXT, TEXT, TEXT) FROM PUBLIC, anon, wecare_outbox_worker;
REVOKE ALL ON FUNCTION public._pms_handover_link_info(TEXT, TEXT, TEXT) FROM PUBLIC, anon, wecare_outbox_worker;

GRANT EXECUTE ON FUNCTION public.current_auth_uid() TO authenticated;
GRANT EXECUTE ON FUNCTION public.current_pms_user_id() TO authenticated;
GRANT EXECUTE ON FUNCTION public.current_pms_role() TO authenticated;
GRANT EXECUTE ON FUNCTION public.current_pms_team() TO authenticated;
GRANT EXECUTE ON FUNCTION public.is_admission_manager() TO authenticated;
GRANT EXECUTE ON FUNCTION public.next_task_id() TO authenticated;
GRANT EXECUTE ON FUNCTION public.next_handover_id(INTEGER) TO authenticated;
GRANT EXECUTE ON FUNCTION public.next_request_id(INTEGER) TO authenticated;
GRANT EXECUTE ON FUNCTION public._pms_user_in_active_team(TEXT, TEXT) TO authenticated;
GRANT EXECUTE ON FUNCTION public._pms_open_request_matches(TEXT, TEXT, TEXT) TO authenticated;
GRANT EXECUTE ON FUNCTION public._pms_handover_link_info(TEXT, TEXT, TEXT) TO authenticated;

-- ----------------------------------------------------------------------------
-- 8. Supabase Realtime Publication Setup (Conditional & Idempotent)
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
        BEGIN
          EXECUTE format('ALTER PUBLICATION supabase_realtime ADD TABLE public.%I;', v_tbl);
        EXCEPTION
          WHEN insufficient_privilege THEN
            RAISE NOTICE 'Skipping ALTER PUBLICATION supabase_realtime ADD TABLE public.%: current user % is not publication owner', v_tbl, CURRENT_USER;
        END;
      END IF;
    END LOOP;
  END IF;
END
$$;

COMMIT;
