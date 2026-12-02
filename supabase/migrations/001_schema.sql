-- ============================================================================
-- WeCare PMS — Phase 1 PostgreSQL Schema Migration (001_schema.sql)
-- Dynamically reconciled against Phase 0 live SQLite discovery (22 tables,
-- 24 indexes, 4 triggers + runtime-migrated columns) + 2 cloud security/OAuth
-- operational tables (system_maintenance_state, google_oauth_credentials).
-- Safe to run against clean Staging / Supabase Postgres; does not touch SQLite.
-- ============================================================================

BEGIN;

-- Note: Supabase installs extensions into the `extensions` schema automatically;
-- none of the schema tables/functions below require creating extensions in `public`.

-- ----------------------------------------------------------------------------
-- 1. Core Identity & Team Roster (Users)
-- NOTE: auth_user_id has NO cross-schema SQL FK to auth.users(id) so pg_restore
-- succeeds cleanly before GoTrue Admin API account recreation & relinking.
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.users (
  id TEXT PRIMARY KEY,
  auth_user_id UUID UNIQUE,
  name TEXT NOT NULL,
  email TEXT NOT NULL UNIQUE,
  role TEXT NOT NULL CHECK (role IN ('Admission_Manager', 'Consultant')),
  title TEXT NOT NULL,
  avatar TEXT NOT NULL,
  phone TEXT,
  team TEXT NOT NULL DEFAULT 'Admission Team' CHECK (team IN ('Admission Team', 'Counseling Team')),
  is_active BOOLEAN NOT NULL DEFAULT TRUE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ----------------------------------------------------------------------------
-- 2. University Partner Intelligence Hub (6 Tables)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.universities (
  id TEXT PRIMARY KEY,
  name_en TEXT NOT NULL,
  name_ko TEXT NOT NULL,
  city TEXT NOT NULL,
  ranking TEXT NOT NULL,
  website_url TEXT NOT NULL,
  topik_requirement TEXT NOT NULL,
  ielts_requirement TEXT NOT NULL,
  bank_balance_usd INTEGER NOT NULL DEFAULT 20000,
  accredited BOOLEAN NOT NULL DEFAULT TRUE,
  notes TEXT,
  verification_status TEXT NOT NULL DEFAULT 'Verified',
  last_verified_at TIMESTAMPTZ,
  verified_by TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.admission_intakes (
  id TEXT PRIMARY KEY,
  university_id TEXT NOT NULL REFERENCES public.universities(id) ON DELETE CASCADE,
  term TEXT NOT NULL,
  academic_year INTEGER NOT NULL,
  application_start TEXT NOT NULL,
  application_deadline TEXT NOT NULL,
  quota INTEGER NOT NULL DEFAULT 25,
  status TEXT NOT NULL DEFAULT 'Open',
  required_documents JSONB NOT NULL DEFAULT '[]'::jsonb,
  interview_dates TEXT,
  result_announcement_date TEXT,
  tuition_payment_deadline TEXT,
  document_deadline TEXT,
  visa_submission_deadline TEXT,
  classes_start_date TEXT,
  verification_status TEXT NOT NULL DEFAULT 'Verified',
  last_verified_at TIMESTAMPTZ
);

CREATE TABLE IF NOT EXISTS public.university_programs (
  id TEXT PRIMARY KEY,
  university_id TEXT NOT NULL REFERENCES public.universities(id) ON DELETE CASCADE,
  name TEXT NOT NULL,
  code TEXT NOT NULL,
  degree_level TEXT NOT NULL,
  duration TEXT NOT NULL,
  tuition_fee_krw INTEGER NOT NULL,
  tuition_fee_usd INTEGER NOT NULL DEFAULT 0,
  application_fee_krw INTEGER NOT NULL DEFAULT 100000,
  requirements TEXT NOT NULL,
  language_of_instruction TEXT NOT NULL DEFAULT 'Korean',
  intake_terms JSONB NOT NULL DEFAULT '[]'::jsonb,
  is_active BOOLEAN NOT NULL DEFAULT TRUE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.university_refund_policies (
  university_id TEXT PRIMARY KEY REFERENCES public.universities(id) ON DELETE CASCADE,
  app_fee_refundable BOOLEAN NOT NULL DEFAULT FALSE,
  app_fee_conditions TEXT NOT NULL,
  tuition_refund_policy TEXT NOT NULL,
  visa_rejection_refund TEXT NOT NULL,
  deadlines_description TEXT NOT NULL,
  refund_processing_time TEXT NOT NULL,
  verification_status TEXT NOT NULL DEFAULT 'Verified',
  last_verified_at TIMESTAMPTZ NOT NULL,
  verified_by TEXT NOT NULL,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.university_bank_accounts (
  id TEXT PRIMARY KEY,
  university_id TEXT NOT NULL REFERENCES public.universities(id) ON DELETE CASCADE,
  account_holder TEXT NOT NULL,
  bank_name TEXT NOT NULL,
  branch_name TEXT NOT NULL,
  account_number TEXT NOT NULL,
  swift_code TEXT NOT NULL,
  currency TEXT NOT NULL DEFAULT 'KRW',
  payment_instructions TEXT NOT NULL,
  is_virtual_account_supported BOOLEAN NOT NULL DEFAULT TRUE,
  verification_status TEXT NOT NULL DEFAULT 'Verified',
  last_verified_at TIMESTAMPTZ NOT NULL,
  verified_by TEXT NOT NULL,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.university_documents (
  id TEXT PRIMARY KEY,
  university_id TEXT NOT NULL REFERENCES public.universities(id) ON DELETE CASCADE,
  title TEXT NOT NULL,
  category TEXT NOT NULL,
  file_url TEXT NOT NULL,
  file_size TEXT NOT NULL,
  file_format TEXT NOT NULL DEFAULT 'PDF',
  intake_term TEXT,
  verification_status TEXT NOT NULL DEFAULT 'Verified',
  uploaded_at TIMESTAMPTZ NOT NULL,
  uploaded_by TEXT NOT NULL
);

-- ----------------------------------------------------------------------------
-- 3. Intake Campaigns & Student Dossiers (4 Tables)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.intake_projects (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  university_id TEXT NOT NULL REFERENCES public.universities(id) ON DELETE RESTRICT,
  intake_id TEXT,
  intake_term TEXT NOT NULL,
  academic_year INTEGER NOT NULL,
  manager_id TEXT NOT NULL REFERENCES public.users(id) ON DELETE RESTRICT,
  status TEXT NOT NULL DEFAULT 'Active'
    CHECK (status IN ('Planning', 'Active', 'Under Review', 'Completed', 'Archived')),
  start_date TEXT NOT NULL,
  deadline TEXT NOT NULL,
  target_quota INTEGER NOT NULL DEFAULT 20,
  progress_percentage INTEGER NOT NULL DEFAULT 0,
  notes TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.project_consultants (
  project_id TEXT NOT NULL REFERENCES public.intake_projects(id) ON DELETE CASCADE,
  user_id TEXT NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
  assigned_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (project_id, user_id)
);

CREATE TABLE IF NOT EXISTS public.student_applications (
  id TEXT PRIMARY KEY,
  full_name TEXT NOT NULL,
  passport_number TEXT NOT NULL,
  date_of_birth TEXT,
  nationality TEXT DEFAULT 'International',
  contact_email TEXT NOT NULL,
  contact_phone TEXT NOT NULL,
  applied_university_id TEXT NOT NULL REFERENCES public.universities(id) ON DELETE RESTRICT,
  project_id TEXT NOT NULL REFERENCES public.intake_projects(id) ON DELETE RESTRICT,
  department TEXT NOT NULL,
  major TEXT NOT NULL,
  degree_level TEXT NOT NULL,
  intake_term TEXT NOT NULL,
  program_id TEXT,
  program_name TEXT,
  visa_stage TEXT NOT NULL DEFAULT 'Document_Gathering',
  visa_type TEXT NOT NULL DEFAULT 'D-2',
  assigned_consultant_id TEXT NOT NULL REFERENCES public.users(id) ON DELETE RESTRICT,
  submission_date TEXT,
  admission_result TEXT DEFAULT 'Pending',
  certificate_of_admission_no TEXT,
  tuition_fee_paid BOOLEAN NOT NULL DEFAULT FALSE,
  courier_name TEXT,
  courier_tracking_number TEXT,
  courier_dispatch_date TEXT,
  checklist_json JSONB NOT NULL DEFAULT '[]'::jsonb,
  notes TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.intake_student_applications (
  id TEXT PRIMARY KEY,
  project_id TEXT NOT NULL REFERENCES public.intake_projects(id) ON DELETE CASCADE,
  student_id TEXT NOT NULL REFERENCES public.student_applications(id) ON DELETE CASCADE,
  assigned_consultant_id TEXT,
  program_id TEXT,
  program_name TEXT,
  workflow_stage TEXT NOT NULL DEFAULT 'Student Registered'
    CHECK (workflow_stage IN (
      'Student Registered',
      'Document Collection',
      'Document Verification',
      'Notarization / Apostille',
      'Application Preparation',
      'Ready for Submission',
      'Submitted to University',
      'Additional Documents Requested',
      'Admission Result Received',
      'Tuition Payment',
      'CoA Received'
    )),
  stage_status TEXT NOT NULL DEFAULT 'In Progress',
  workflow_dates_json JSONB NOT NULL DEFAULT '{}'::jsonb,
  stage_history_json JSONB NOT NULL DEFAULT '[]'::jsonb,
  documents_json JSONB NOT NULL DEFAULT '[]'::jsonb,
  stage_notes TEXT,
  submitted_by TEXT,
  submitted_at TIMESTAMPTZ,
  completed_by TEXT,
  completed_at TIMESTAMPTZ,
  added_by TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (project_id, student_id)
);

-- ----------------------------------------------------------------------------
-- 4. Tasks, Notifications, Audit Logs, Sheets Config (4 Tables + Sequence)
-- ----------------------------------------------------------------------------
CREATE SEQUENCE IF NOT EXISTS public.task_id_seq AS BIGINT START WITH 1001 INCREMENT BY 1;

CREATE TABLE IF NOT EXISTS public.tasks (
  id TEXT PRIMARY KEY,
  title TEXT NOT NULL,
  description TEXT,
  category TEXT NOT NULL DEFAULT 'Work',
  priority TEXT NOT NULL DEFAULT 'Medium'
    CHECK (priority IN ('Low', 'Medium', 'High', 'Urgent')),
  task_date TEXT NOT NULL,
  deadline TEXT NOT NULL,
  scheduled_time TEXT,
  status TEXT NOT NULL DEFAULT 'Pending'
    CHECK (status IN ('Pending', 'Completed')),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  completed_at TIMESTAMPTZ,
  notes TEXT,
  last_updated TIMESTAMPTZ NOT NULL DEFAULT now(),
  sync_state TEXT NOT NULL DEFAULT 'synced',
  sheet_row_number INTEGER,
  project_id TEXT REFERENCES public.intake_projects(id) ON DELETE SET NULL,
  student_id TEXT REFERENCES public.student_applications(id) ON DELETE SET NULL,
  university_id TEXT REFERENCES public.universities(id) ON DELETE SET NULL,
  assigned_to_id TEXT REFERENCES public.users(id) ON DELETE SET NULL,
  assigned_by_id TEXT REFERENCES public.users(id) ON DELETE SET NULL,
  subtasks_json JSONB NOT NULL DEFAULT '[]'::jsonb,
  team TEXT DEFAULT 'Admission Team'
);

CREATE TABLE IF NOT EXISTS public.notifications (
  id TEXT PRIMARY KEY,
  recipient_id TEXT NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
  sender_id TEXT NOT NULL REFERENCES public.users(id) ON DELETE RESTRICT,
  title TEXT NOT NULL,
  message TEXT NOT NULL,
  type TEXT NOT NULL,
  target_entity TEXT NOT NULL,
  target_entity_id TEXT NOT NULL,
  read_status BOOLEAN NOT NULL DEFAULT FALSE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.audit_logs (
  id TEXT PRIMARY KEY,
  actor_id TEXT NOT NULL,
  actor_name TEXT NOT NULL,
  actor_role TEXT NOT NULL,
  action TEXT NOT NULL,
  entity_type TEXT NOT NULL,
  entity_id TEXT NOT NULL,
  details TEXT NOT NULL,
  timestamp TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.google_sheets_config (
  id TEXT PRIMARY KEY,
  selected_spreadsheet_id TEXT NOT NULL,
  selected_spreadsheet_title TEXT NOT NULL,
  selected_worksheet TEXT NOT NULL,
  auto_sync BOOLEAN NOT NULL DEFAULT TRUE,
  sync_status TEXT NOT NULL DEFAULT 'Synced',
  last_synced_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  headers_initialized BOOLEAN NOT NULL DEFAULT TRUE,
  account_email TEXT NOT NULL,
  account_name TEXT NOT NULL,
  auth_mode TEXT NOT NULL DEFAULT 'workspace_cloud'
);

-- ----------------------------------------------------------------------------
-- 5. Document Handover, Requests & Sheets Outbox Module (7 Tables)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.handover_sequences (
  year INTEGER PRIMARY KEY,
  last_seq INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS public.document_handovers (
  id TEXT PRIMARY KEY,
  version INTEGER NOT NULL DEFAULT 1,
  student_id TEXT NOT NULL REFERENCES public.student_applications(id) ON DELETE RESTRICT,
  counselor_id TEXT NOT NULL REFERENCES public.users(id) ON DELETE RESTRICT,
  counselor_name TEXT NOT NULL,
  receiving_employee_id TEXT NOT NULL REFERENCES public.users(id) ON DELETE RESTRICT,
  receiving_employee_name TEXT NOT NULL,
  handover_date TEXT NOT NULL,
  handover_time TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'Pending Receipt'
    CHECK (status IN ('Pending Receipt', 'Accepted', 'Partially Received', 'Disputed', 'Follow-up Delivered')),
  total_documents INTEGER NOT NULL DEFAULT 1,
  documents_json JSONB NOT NULL DEFAULT '[]'::jsonb,
  follow_up_deliveries_json JSONB NOT NULL DEFAULT '[]'::jsonb,
  general_remarks TEXT,
  package_seal_number TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  last_acknowledged_at TIMESTAMPTZ,
  last_acknowledged_by_id TEXT REFERENCES public.users(id) ON DELETE RESTRICT,
  last_acknowledged_by_name TEXT,
  acknowledgement_type TEXT,
  acknowledgement_notes TEXT,
  dispute_reason TEXT,
  counselor_sheet_sync_status TEXT NOT NULL DEFAULT 'Pending'
    CHECK (counselor_sheet_sync_status IN ('Pending', 'Synced', 'Failed')),
  receiver_sheet_sync_status TEXT NOT NULL DEFAULT 'Pending'
    CHECK (receiver_sheet_sync_status IN ('Pending', 'Synced', 'Failed')),
  master_sheet_sync_status TEXT NOT NULL DEFAULT 'Pending'
    CHECK (master_sheet_sync_status IN ('Pending', 'Synced', 'Failed')),
  last_sync_error TEXT,
  request_id TEXT
);

CREATE TABLE IF NOT EXISTS public.handover_events (
  id TEXT PRIMARY KEY,
  handover_id TEXT NOT NULL REFERENCES public.document_handovers(id) ON DELETE RESTRICT,
  actor_id TEXT NOT NULL REFERENCES public.users(id) ON DELETE RESTRICT,
  actor_name TEXT NOT NULL,
  actor_role TEXT NOT NULL,
  action_type TEXT NOT NULL
    CHECK (action_type IN ('Created', 'Accepted', 'Partially_Received', 'Disputed', 'FollowUp_Submitted', 'FollowUp_Verified')),
  details TEXT NOT NULL,
  item_states_snapshot JSONB,
  timestamp TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.sheets_sync_queue (
  id BIGINT GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
  handover_id TEXT NOT NULL REFERENCES public.document_handovers(id) ON DELETE RESTRICT,
  handover_version INTEGER NOT NULL DEFAULT 1,
  target_type TEXT NOT NULL CHECK (target_type IN ('counselor_tab', 'receiver_tab', 'master_tab')),
  worksheet_title TEXT NOT NULL,
  employee_id TEXT,
  row_payload_json JSONB NOT NULL,
  status TEXT NOT NULL DEFAULT 'pending'
    CHECK (status IN ('pending', 'processing', 'synced', 'failed', 'superseded')),
  retry_count INTEGER NOT NULL DEFAULT 0,
  max_retries INTEGER NOT NULL DEFAULT 5,
  next_retry_at TIMESTAMPTZ,
  locked_by TEXT,
  locked_at TIMESTAMPTZ,
  error_message TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  last_attempt_at TIMESTAMPTZ,
  synced_at TIMESTAMPTZ
);

CREATE TABLE IF NOT EXISTS public.google_sheet_tab_rows (
  spreadsheet_id TEXT NOT NULL,
  worksheet_title TEXT NOT NULL,
  handover_id TEXT NOT NULL REFERENCES public.document_handovers(id) ON DELETE RESTRICT,
  handover_version INTEGER NOT NULL DEFAULT 1,
  row_number INTEGER NOT NULL,
  row_payload_json JSONB NOT NULL,
  synced_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (spreadsheet_id, worksheet_title, handover_id)
);

CREATE TABLE IF NOT EXISTS public.handover_request_sequences (
  year INTEGER PRIMARY KEY,
  last_seq INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS public.document_requests (
  id TEXT PRIMARY KEY,
  student_id TEXT NOT NULL REFERENCES public.student_applications(id) ON DELETE RESTRICT,
  requested_by_id TEXT NOT NULL REFERENCES public.users(id) ON DELETE RESTRICT,
  requested_by_name TEXT NOT NULL,
  assigned_counselor_id TEXT NOT NULL REFERENCES public.users(id) ON DELETE RESTRICT,
  assigned_counselor_name TEXT NOT NULL,
  required_documents_json JSONB NOT NULL DEFAULT '[]'::jsonb,
  priority TEXT NOT NULL DEFAULT 'Normal' CHECK (priority IN ('Low', 'Normal', 'High', 'Urgent')),
  deadline TEXT NOT NULL,
  remarks TEXT,
  status TEXT NOT NULL DEFAULT 'Open'
    CHECK (status IN ('Open', 'Handover Submitted', 'In Verification', 'Partially Fulfilled', 'Disputed', 'Completed', 'Cancelled')),
  linked_handover_id TEXT REFERENCES public.document_handovers(id) ON DELETE RESTRICT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  completed_at TIMESTAMPTZ
);

-- ----------------------------------------------------------------------------
-- 6. Cloud Operational & Security Control Tables (2 Tables)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.system_maintenance_state (
  id INTEGER PRIMARY KEY CHECK (id = 1),
  read_only BOOLEAN NOT NULL DEFAULT FALSE,
  reason TEXT,
  updated_by TEXT,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

INSERT INTO public.system_maintenance_state (id, read_only, reason, updated_by, updated_at)
VALUES (1, FALSE, 'Initial cloud schema provisioning', 'migration-init', now())
ON CONFLICT (id) DO NOTHING;

CREATE TABLE IF NOT EXISTS public.google_oauth_credentials (
  id TEXT PRIMARY KEY,
  account_email TEXT NOT NULL,
  scopes TEXT NOT NULL,
  key_version TEXT NOT NULL DEFAULT 'v1',
  iv TEXT NOT NULL,
  auth_tag TEXT NOT NULL,
  ciphertext TEXT NOT NULL,
  token_expires_at TIMESTAMPTZ,
  status TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'revoked', 'reauth_required')),
  last_error TEXT,
  updated_by TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ----------------------------------------------------------------------------
-- 7. Indexes (All 24 SQLite Indexes + Cloud Operational Indexes)
-- ----------------------------------------------------------------------------
CREATE INDEX IF NOT EXISTS idx_users_auth_user_id ON public.users(auth_user_id);
CREATE INDEX IF NOT EXISTS idx_users_team ON public.users(team);

CREATE INDEX IF NOT EXISTS idx_tasks_project ON public.tasks(project_id);
CREATE INDEX IF NOT EXISTS idx_tasks_student ON public.tasks(student_id);
CREATE INDEX IF NOT EXISTS idx_tasks_assignee ON public.tasks(assigned_to_id);
CREATE INDEX IF NOT EXISTS idx_tasks_team ON public.tasks(team);

CREATE INDEX IF NOT EXISTS idx_students_project ON public.student_applications(project_id);
CREATE INDEX IF NOT EXISTS idx_students_consultant ON public.student_applications(assigned_consultant_id);
CREATE INDEX IF NOT EXISTS idx_intake_stu_apps_project ON public.intake_student_applications(project_id);
CREATE INDEX IF NOT EXISTS idx_intake_stu_apps_student ON public.intake_student_applications(student_id);

CREATE INDEX IF NOT EXISTS idx_notifications_recipient ON public.notifications(recipient_id);
CREATE INDEX IF NOT EXISTS idx_audit_timestamp ON public.audit_logs(timestamp DESC);
CREATE INDEX IF NOT EXISTS idx_audit_logs_entity ON public.audit_logs(entity_type, entity_id);

CREATE INDEX IF NOT EXISTS idx_programs_university ON public.university_programs(university_id);
CREATE INDEX IF NOT EXISTS idx_documents_university ON public.university_documents(university_id);

CREATE INDEX IF NOT EXISTS idx_handovers_student ON public.document_handovers(student_id);
CREATE INDEX IF NOT EXISTS idx_handovers_counselor ON public.document_handovers(counselor_id);
CREATE INDEX IF NOT EXISTS idx_handovers_receiver ON public.document_handovers(receiving_employee_id);
CREATE INDEX IF NOT EXISTS idx_handovers_status ON public.document_handovers(status);
CREATE INDEX IF NOT EXISTS idx_handovers_request ON public.document_handovers(request_id);

CREATE INDEX IF NOT EXISTS idx_doc_requests_student ON public.document_requests(student_id);
CREATE INDEX IF NOT EXISTS idx_doc_requests_requester ON public.document_requests(requested_by_id);
CREATE INDEX IF NOT EXISTS idx_doc_requests_counselor ON public.document_requests(assigned_counselor_id);
CREATE INDEX IF NOT EXISTS idx_doc_requests_status ON public.document_requests(status);
CREATE INDEX IF NOT EXISTS idx_doc_requests_handover ON public.document_requests(linked_handover_id);

CREATE INDEX IF NOT EXISTS idx_handover_events_hnd ON public.handover_events(handover_id);
CREATE INDEX IF NOT EXISTS idx_sheets_queue_status_next ON public.sheets_sync_queue(status, next_retry_at);
CREATE INDEX IF NOT EXISTS idx_sheets_queue_handover ON public.sheets_sync_queue(handover_id, target_type, handover_version);

COMMIT;
