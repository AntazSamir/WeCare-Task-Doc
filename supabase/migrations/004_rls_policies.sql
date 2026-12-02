-- ============================================================================
-- WeCare PMS — Phase 1 Row Level Security Policies (004_rls_policies.sql)
--
-- Enables AND FORCES Row Level Security on ALL 24 tables in `public`.
-- Defines fine-grained policies across:
--   • Admission_Manager (global oversight + catalog/team/config administration)
--   • Consultant — Admission Team (student dossiers, team tasks, handover
--     verification/requests)
--   • Consultant — Counseling Team (student dossiers, team tasks, handover
--     creation/follow-up, assigned requests)
--   • wecare_outbox_worker (narrowly scoped servicePool worker only)
--   • wecare_migrator (migration/SECURITY DEFINER helper owner)
-- ============================================================================

BEGIN;

-- ----------------------------------------------------------------------------
-- 1. Enable & FORCE Row Level Security Across Every Table (24 Tables)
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
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY;', v_table);
    EXECUTE format('ALTER TABLE public.%I FORCE ROW LEVEL SECURITY;', v_table);
  END LOOP;
END
$$;

-- ----------------------------------------------------------------------------
-- 2. Explicit Migrator / SECURITY DEFINER Owner Policies
-- (Ensures SECURITY DEFINER helpers and migrator scripts work even with FORCE RLS)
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
    EXECUTE format('DROP POLICY IF EXISTS migrator_full_access ON public.%I;', v_table);
    EXECUTE format(
      'CREATE POLICY migrator_full_access ON public.%I
       FOR ALL TO wecare_migrator
       USING (pg_catalog.current_user = ''wecare_migrator'')
       WITH CHECK (pg_catalog.current_user = ''wecare_migrator'');',
      v_table
    );
  END LOOP;
END
$$;

-- ----------------------------------------------------------------------------
-- 3. `users` Policies
-- ----------------------------------------------------------------------------
DROP POLICY IF EXISTS users_select_authenticated ON public.users;
CREATE POLICY users_select_authenticated ON public.users
  FOR SELECT TO authenticated
  USING (
    public.is_admission_manager()
    OR (public.current_pms_user_id() IS NOT NULL AND (is_active = TRUE OR id = public.current_pms_user_id()))
  );

DROP POLICY IF EXISTS users_admin_insert ON public.users;
CREATE POLICY users_admin_insert ON public.users
  FOR INSERT TO authenticated
  WITH CHECK (public.is_admission_manager());

DROP POLICY IF EXISTS users_admin_update ON public.users;
CREATE POLICY users_admin_update ON public.users
  FOR UPDATE TO authenticated
  USING (public.is_admission_manager())
  WITH CHECK (public.is_admission_manager());

DROP POLICY IF EXISTS users_admin_delete ON public.users;
CREATE POLICY users_admin_delete ON public.users
  FOR DELETE TO authenticated
  USING (public.is_admission_manager() AND id <> 'USR-ADMIN');

-- Worker only has column-level GRANT on (id, name, title, team, is_active)
DROP POLICY IF EXISTS users_worker_select ON public.users;
CREATE POLICY users_worker_select ON public.users
  FOR SELECT TO wecare_outbox_worker
  USING (TRUE);

-- ----------------------------------------------------------------------------
-- 4. University Catalog Policies (6 Tables: Read All Employees, Write Manager)
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  v_table TEXT;
  v_cat_tables TEXT[] := ARRAY[
    'universities',
    'admission_intakes',
    'university_programs',
    'university_refund_policies',
    'university_bank_accounts',
    'university_documents'
  ];
BEGIN
  FOREACH v_table IN ARRAY v_cat_tables LOOP
    EXECUTE format('DROP POLICY IF EXISTS catalog_select_authenticated ON public.%I;', v_table);
    EXECUTE format(
      'CREATE POLICY catalog_select_authenticated ON public.%I
       FOR SELECT TO authenticated
       USING (public.current_pms_user_id() IS NOT NULL);',
      v_table
    );

    EXECUTE format('DROP POLICY IF EXISTS catalog_admin_insert ON public.%I;', v_table);
    EXECUTE format(
      'CREATE POLICY catalog_admin_insert ON public.%I
       FOR INSERT TO authenticated
       WITH CHECK (public.is_admission_manager());',
      v_table
    );

    EXECUTE format('DROP POLICY IF EXISTS catalog_admin_update ON public.%I;', v_table);
    EXECUTE format(
      'CREATE POLICY catalog_admin_update ON public.%I
       FOR UPDATE TO authenticated
       USING (public.is_admission_manager())
       WITH CHECK (public.is_admission_manager());',
      v_table
    );

    EXECUTE format('DROP POLICY IF EXISTS catalog_admin_delete ON public.%I;', v_table);
    EXECUTE format(
      'CREATE POLICY catalog_admin_delete ON public.%I
       FOR DELETE TO authenticated
       USING (public.is_admission_manager());',
      v_table
    );
  END LOOP;
END
$$;

-- ----------------------------------------------------------------------------
-- 5. Intake Projects & Project Consultants
-- ----------------------------------------------------------------------------
DROP POLICY IF EXISTS intake_projects_select ON public.intake_projects;
CREATE POLICY intake_projects_select ON public.intake_projects
  FOR SELECT TO authenticated
  USING (public.current_pms_user_id() IS NOT NULL);

DROP POLICY IF EXISTS intake_projects_admin_write ON public.intake_projects;
CREATE POLICY intake_projects_admin_write ON public.intake_projects
  FOR ALL TO authenticated
  USING (public.is_admission_manager())
  WITH CHECK (public.is_admission_manager());

DROP POLICY IF EXISTS project_consultants_select ON public.project_consultants;
CREATE POLICY project_consultants_select ON public.project_consultants
  FOR SELECT TO authenticated
  USING (public.current_pms_user_id() IS NOT NULL);

DROP POLICY IF EXISTS project_consultants_admin_write ON public.project_consultants;
CREATE POLICY project_consultants_admin_write ON public.project_consultants
  FOR ALL TO authenticated
  USING (public.is_admission_manager())
  WITH CHECK (public.is_admission_manager());

-- ----------------------------------------------------------------------------
-- 6. Student Applications & Intake Student Applications (Strict Consultant Isolation)
-- ----------------------------------------------------------------------------
DROP POLICY IF EXISTS student_apps_select ON public.student_applications;
CREATE POLICY student_apps_select ON public.student_applications
  FOR SELECT TO authenticated
  USING (
    public.is_admission_manager()
    OR assigned_consultant_id = public.current_pms_user_id()
    OR EXISTS (
      SELECT 1 FROM public.document_handovers h
      WHERE h.student_id = student_applications.id
        AND (h.counselor_id = public.current_pms_user_id()
             OR h.receiving_employee_id = public.current_pms_user_id())
    )
    OR EXISTS (
      SELECT 1 FROM public.document_requests r
      WHERE r.student_id = student_applications.id
        AND (r.requested_by_id = public.current_pms_user_id()
             OR r.assigned_counselor_id = public.current_pms_user_id())
    )
  );

DROP POLICY IF EXISTS student_apps_insert ON public.student_applications;
CREATE POLICY student_apps_insert ON public.student_applications
  FOR INSERT TO authenticated
  WITH CHECK (
    public.is_admission_manager()
    OR (public.current_pms_user_id() IS NOT NULL
        AND assigned_consultant_id = public.current_pms_user_id())
  );

DROP POLICY IF EXISTS student_apps_update ON public.student_applications;
CREATE POLICY student_apps_update ON public.student_applications
  FOR UPDATE TO authenticated
  USING (
    public.is_admission_manager()
    OR assigned_consultant_id = public.current_pms_user_id()
  )
  WITH CHECK (
    public.is_admission_manager()
    OR assigned_consultant_id = public.current_pms_user_id()
  );

DROP POLICY IF EXISTS student_apps_delete ON public.student_applications;
CREATE POLICY student_apps_delete ON public.student_applications
  FOR DELETE TO authenticated
  USING (public.is_admission_manager());

DROP POLICY IF EXISTS intake_student_apps_select ON public.intake_student_applications;
CREATE POLICY intake_student_apps_select ON public.intake_student_applications
  FOR SELECT TO authenticated
  USING (
    public.is_admission_manager()
    OR assigned_consultant_id = public.current_pms_user_id()
    OR EXISTS (
      SELECT 1 FROM public.student_applications s
      WHERE s.id = intake_student_applications.student_id
        AND s.assigned_consultant_id = public.current_pms_user_id()
    )
  );

DROP POLICY IF EXISTS intake_student_apps_insert ON public.intake_student_applications;
CREATE POLICY intake_student_apps_insert ON public.intake_student_applications
  FOR INSERT TO authenticated
  WITH CHECK (
    public.is_admission_manager()
    OR EXISTS (
      SELECT 1 FROM public.student_applications s
      WHERE s.id = intake_student_applications.student_id
        AND s.assigned_consultant_id = public.current_pms_user_id()
    )
  );

DROP POLICY IF EXISTS intake_student_apps_update ON public.intake_student_applications;
CREATE POLICY intake_student_apps_update ON public.intake_student_applications
  FOR UPDATE TO authenticated
  USING (
    public.is_admission_manager()
    OR assigned_consultant_id = public.current_pms_user_id()
    OR EXISTS (
      SELECT 1 FROM public.student_applications s
      WHERE s.id = intake_student_applications.student_id
        AND s.assigned_consultant_id = public.current_pms_user_id()
    )
  )
  WITH CHECK (
    public.is_admission_manager()
    OR assigned_consultant_id = public.current_pms_user_id()
    OR EXISTS (
      SELECT 1 FROM public.student_applications s
      WHERE s.id = intake_student_applications.student_id
        AND s.assigned_consultant_id = public.current_pms_user_id()
    )
  );

DROP POLICY IF EXISTS intake_student_apps_delete ON public.intake_student_applications;
CREATE POLICY intake_student_apps_delete ON public.intake_student_applications
  FOR DELETE TO authenticated
  USING (public.is_admission_manager());

-- ----------------------------------------------------------------------------
-- 7. Tasks (Supports Individual, Multi-Assignee & Team Isolation)
-- ----------------------------------------------------------------------------
DROP POLICY IF EXISTS tasks_select ON public.tasks;
CREATE POLICY tasks_select ON public.tasks
  FOR SELECT TO authenticated
  USING (
    public.is_admission_manager()
    OR assigned_to_id = public.current_pms_user_id()
    OR assigned_by_id = public.current_pms_user_id()
    OR assigned_to_id IS NULL
    OR (team IS NOT NULL AND team = public.current_pms_team())
  );

DROP POLICY IF EXISTS tasks_insert ON public.tasks;
CREATE POLICY tasks_insert ON public.tasks
  FOR INSERT TO authenticated
  WITH CHECK (
    public.is_admission_manager()
    OR (
      public.current_pms_user_id() IS NOT NULL
      AND (assigned_by_id = public.current_pms_user_id() OR assigned_by_id IS NULL)
      AND (
        assigned_to_id = public.current_pms_user_id()
        OR assigned_to_id IS NULL
        OR team = public.current_pms_team()
      )
    )
  );

DROP POLICY IF EXISTS tasks_update ON public.tasks;
CREATE POLICY tasks_update ON public.tasks
  FOR UPDATE TO authenticated
  USING (
    public.is_admission_manager()
    OR assigned_to_id = public.current_pms_user_id()
    OR assigned_by_id = public.current_pms_user_id()
    OR (assigned_to_id IS NULL AND team = public.current_pms_team())
  )
  WITH CHECK (
    public.is_admission_manager()
    OR assigned_to_id = public.current_pms_user_id()
    OR assigned_by_id = public.current_pms_user_id()
    OR (assigned_to_id IS NULL AND team = public.current_pms_team())
  );

DROP POLICY IF EXISTS tasks_delete ON public.tasks;
CREATE POLICY tasks_delete ON public.tasks
  FOR DELETE TO authenticated
  USING (
    public.is_admission_manager()
    OR assigned_by_id = public.current_pms_user_id()
    OR assigned_to_id = public.current_pms_user_id()
  );

-- ----------------------------------------------------------------------------
-- 8. Notifications & Audit Logs
-- ----------------------------------------------------------------------------
DROP POLICY IF EXISTS notifications_select ON public.notifications;
CREATE POLICY notifications_select ON public.notifications
  FOR SELECT TO authenticated
  USING (
    public.is_admission_manager()
    OR recipient_id = public.current_pms_user_id()
  );

DROP POLICY IF EXISTS notifications_insert_auth ON public.notifications;
CREATE POLICY notifications_insert_auth ON public.notifications
  FOR INSERT TO authenticated
  WITH CHECK (
    public.current_pms_user_id() IS NOT NULL
    AND sender_id = public.current_pms_user_id()
  );

DROP POLICY IF EXISTS notifications_update_auth ON public.notifications;
CREATE POLICY notifications_update_auth ON public.notifications
  FOR UPDATE TO authenticated
  USING (
    public.is_admission_manager()
    OR recipient_id = public.current_pms_user_id()
  )
  WITH CHECK (
    public.is_admission_manager()
    OR recipient_id = public.current_pms_user_id()
  );

DROP POLICY IF EXISTS notifications_insert_worker ON public.notifications;
CREATE POLICY notifications_insert_worker ON public.notifications
  FOR INSERT TO wecare_outbox_worker
  WITH CHECK (
    sender_id = 'USR-ADMIN'
    AND type IN ('sync_failed', 'oauth_reauth_required')
  );

DROP POLICY IF EXISTS audit_logs_select ON public.audit_logs;
CREATE POLICY audit_logs_select ON public.audit_logs
  FOR SELECT TO authenticated
  USING (
    public.is_admission_manager()
    OR actor_id = public.current_pms_user_id()
  );

DROP POLICY IF EXISTS audit_logs_insert ON public.audit_logs;
CREATE POLICY audit_logs_insert ON public.audit_logs
  FOR INSERT TO authenticated
  WITH CHECK (
    public.current_pms_user_id() IS NOT NULL
    AND actor_id = public.current_pms_user_id()
  );

-- ----------------------------------------------------------------------------
-- 9. Google Sheets Config & Encrypted OAuth Credentials
-- ----------------------------------------------------------------------------
DROP POLICY IF EXISTS sheets_config_select ON public.google_sheets_config;
CREATE POLICY sheets_config_select ON public.google_sheets_config
  FOR SELECT TO authenticated
  USING (public.current_pms_user_id() IS NOT NULL);

DROP POLICY IF EXISTS sheets_config_admin_write ON public.google_sheets_config;
CREATE POLICY sheets_config_admin_write ON public.google_sheets_config
  FOR ALL TO authenticated
  USING (public.is_admission_manager())
  WITH CHECK (public.is_admission_manager());

DROP POLICY IF EXISTS sheets_config_worker_select ON public.google_sheets_config;
CREATE POLICY sheets_config_worker_select ON public.google_sheets_config
  FOR SELECT TO wecare_outbox_worker
  USING (TRUE);

-- google_oauth_credentials: ONLY wecare_outbox_worker (plus wecare_migrator)
DROP POLICY IF EXISTS oauth_creds_worker_all ON public.google_oauth_credentials;
CREATE POLICY oauth_creds_worker_all ON public.google_oauth_credentials
  FOR ALL TO wecare_outbox_worker
  USING (TRUE)
  WITH CHECK (TRUE);

-- ----------------------------------------------------------------------------
-- 10. Document Handovers, Handover Events & Document Requests
-- ----------------------------------------------------------------------------
DROP POLICY IF EXISTS handovers_select_auth ON public.document_handovers;
CREATE POLICY handovers_select_auth ON public.document_handovers
  FOR SELECT TO authenticated
  USING (
    public.is_admission_manager()
    OR counselor_id = public.current_pms_user_id()
    OR receiving_employee_id = public.current_pms_user_id()
  );

DROP POLICY IF EXISTS handovers_insert_auth ON public.document_handovers;
CREATE POLICY handovers_insert_auth ON public.document_handovers
  FOR INSERT TO authenticated
  WITH CHECK (
    (public.is_admission_manager() OR public.current_pms_team() = 'Counseling Team')
    AND counselor_id = public.current_pms_user_id()
    AND receiving_employee_id <> counselor_id
  );

DROP POLICY IF EXISTS handovers_update_auth ON public.document_handovers;
CREATE POLICY handovers_update_auth ON public.document_handovers
  FOR UPDATE TO authenticated
  USING (
    public.is_admission_manager()
    OR (public.current_pms_team() = 'Admission Team' AND receiving_employee_id = public.current_pms_user_id())
    OR (public.current_pms_team() = 'Counseling Team' AND counselor_id = public.current_pms_user_id())
  )
  WITH CHECK (
    public.is_admission_manager()
    OR (public.current_pms_team() = 'Admission Team' AND receiving_employee_id = public.current_pms_user_id())
    OR (public.current_pms_team() = 'Counseling Team' AND counselor_id = public.current_pms_user_id())
  );

DROP POLICY IF EXISTS handovers_worker_sync_select ON public.document_handovers;
CREATE POLICY handovers_worker_sync_select ON public.document_handovers
  FOR SELECT TO wecare_outbox_worker
  USING (TRUE);

DROP POLICY IF EXISTS handovers_worker_sync_update ON public.document_handovers;
CREATE POLICY handovers_worker_sync_update ON public.document_handovers
  FOR UPDATE TO wecare_outbox_worker
  USING (TRUE)
  WITH CHECK (TRUE);

DROP POLICY IF EXISTS handover_events_select_auth ON public.handover_events;
CREATE POLICY handover_events_select_auth ON public.handover_events
  FOR SELECT TO authenticated
  USING (
    public.is_admission_manager()
    OR EXISTS (
      SELECT 1 FROM public.document_handovers h
      WHERE h.id = handover_events.handover_id
        AND (h.counselor_id = public.current_pms_user_id()
             OR h.receiving_employee_id = public.current_pms_user_id())
    )
  );

DROP POLICY IF EXISTS handover_events_insert_auth ON public.handover_events;
CREATE POLICY handover_events_insert_auth ON public.handover_events
  FOR INSERT TO authenticated
  WITH CHECK (
    public.current_pms_user_id() IS NOT NULL
    AND actor_id = public.current_pms_user_id()
    AND (
      public.is_admission_manager()
      OR EXISTS (
        SELECT 1 FROM public.document_handovers h
        WHERE h.id = handover_events.handover_id
          AND (h.counselor_id = public.current_pms_user_id()
               OR h.receiving_employee_id = public.current_pms_user_id())
      )
    )
  );

DROP POLICY IF EXISTS doc_requests_select_auth ON public.document_requests;
CREATE POLICY doc_requests_select_auth ON public.document_requests
  FOR SELECT TO authenticated
  USING (
    public.is_admission_manager()
    OR requested_by_id = public.current_pms_user_id()
    OR assigned_counselor_id = public.current_pms_user_id()
  );

DROP POLICY IF EXISTS doc_requests_insert_auth ON public.document_requests;
CREATE POLICY doc_requests_insert_auth ON public.document_requests
  FOR INSERT TO authenticated
  WITH CHECK (
    (public.is_admission_manager() OR public.current_pms_team() = 'Admission Team')
    AND requested_by_id = public.current_pms_user_id()
    AND assigned_counselor_id <> requested_by_id
  );

DROP POLICY IF EXISTS doc_requests_update_auth ON public.document_requests;
CREATE POLICY doc_requests_update_auth ON public.document_requests
  FOR UPDATE TO authenticated
  USING (
    public.is_admission_manager()
    OR requested_by_id = public.current_pms_user_id()
    OR assigned_counselor_id = public.current_pms_user_id()
  )
  WITH CHECK (
    public.is_admission_manager()
    OR requested_by_id = public.current_pms_user_id()
    OR assigned_counselor_id = public.current_pms_user_id()
  );

-- ----------------------------------------------------------------------------
-- 11. Sheets Outbox Queue & Mirror Rows + Maintenance State
-- ----------------------------------------------------------------------------
DROP POLICY IF EXISTS sheets_queue_select_auth ON public.sheets_sync_queue;
CREATE POLICY sheets_queue_select_auth ON public.sheets_sync_queue
  FOR SELECT TO authenticated
  USING (
    public.is_admission_manager()
    OR EXISTS (
      SELECT 1 FROM public.document_handovers h
      WHERE h.id = sheets_sync_queue.handover_id
        AND (h.counselor_id = public.current_pms_user_id()
             OR h.receiving_employee_id = public.current_pms_user_id())
    )
  );

DROP POLICY IF EXISTS sheets_queue_insert_auth ON public.sheets_sync_queue;
CREATE POLICY sheets_queue_insert_auth ON public.sheets_sync_queue
  FOR INSERT TO authenticated
  WITH CHECK (
    public.is_admission_manager()
    OR EXISTS (
      SELECT 1 FROM public.document_handovers h
      WHERE h.id = sheets_sync_queue.handover_id
        AND (h.counselor_id = public.current_pms_user_id()
             OR h.receiving_employee_id = public.current_pms_user_id())
    )
  );

DROP POLICY IF EXISTS sheets_queue_update_auth ON public.sheets_sync_queue;
CREATE POLICY sheets_queue_update_auth ON public.sheets_sync_queue
  FOR UPDATE TO authenticated
  USING (
    public.is_admission_manager()
    OR EXISTS (
      SELECT 1 FROM public.document_handovers h
      WHERE h.id = sheets_sync_queue.handover_id
        AND (h.counselor_id = public.current_pms_user_id()
             OR h.receiving_employee_id = public.current_pms_user_id())
    )
  )
  WITH CHECK (
    public.is_admission_manager()
    OR EXISTS (
      SELECT 1 FROM public.document_handovers h
      WHERE h.id = sheets_sync_queue.handover_id
        AND (h.counselor_id = public.current_pms_user_id()
             OR h.receiving_employee_id = public.current_pms_user_id())
    )
  );

DROP POLICY IF EXISTS sheets_queue_worker_all ON public.sheets_sync_queue;
CREATE POLICY sheets_queue_worker_all ON public.sheets_sync_queue
  FOR ALL TO wecare_outbox_worker
  USING (TRUE)
  WITH CHECK (TRUE);

DROP POLICY IF EXISTS sheet_tab_rows_select_auth ON public.google_sheet_tab_rows;
CREATE POLICY sheet_tab_rows_select_auth ON public.google_sheet_tab_rows
  FOR SELECT TO authenticated
  USING (
    public.is_admission_manager()
    OR EXISTS (
      SELECT 1 FROM public.document_handovers h
      WHERE h.id = google_sheet_tab_rows.handover_id
        AND (h.counselor_id = public.current_pms_user_id()
             OR h.receiving_employee_id = public.current_pms_user_id())
    )
  );

DROP POLICY IF EXISTS sheet_tab_rows_worker_all ON public.google_sheet_tab_rows;
CREATE POLICY sheet_tab_rows_worker_all ON public.google_sheet_tab_rows
  FOR ALL TO wecare_outbox_worker
  USING (TRUE)
  WITH CHECK (TRUE);

DROP POLICY IF EXISTS maintenance_state_read_all ON public.system_maintenance_state;
CREATE POLICY maintenance_state_read_all ON public.system_maintenance_state
  FOR SELECT TO authenticated, wecare_outbox_worker
  USING (TRUE);

COMMIT;
