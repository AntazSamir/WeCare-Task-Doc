/**
 * WeCare PMS — PostgreSQL -> SQLite Lossless Rollback & Integrity Script
 *
 * Exports ALL 22 domain tables (including new/updated employees, multi-assignee
 * tasks, student workflows, immutable handover_events, audit_logs, and sequences)
 * from a frozen PostgreSQL instance (`system_maintenance_state.read_only = TRUE`
 * required unless `--allow-unfrozen-dry-run`) into an isolated, verified SQLite
 * database with WAL checkpointing, `integrity_check`, and `foreign_key_check`.
 *
 * Supports:
 *   • Offline round-trip testing using a JSON snapshot (`--from-json <file>`)
 *   • Live Postgres export (`--pg-url <url>` or `SUPABASE_STAGING_DB_URL` via `psql`)
 */

import Database from 'better-sqlite3';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { execFileSync } from 'node:child_process';
import { DEPENDENCY_ORDERED_TABLES, DomainTable, resolvePsqlBin, TABLE_SCHEMAS } from './migrate_sqlite_to_pg';
import { encryptFileGCM } from './backup_crypto';

/**
 * Cloud-only schema artifacts intentionally excluded from SQLite rollback:
 *   1. public.users.auth_user_id       (Supabase GoTrue UUID; unused in local SQLite JWT auth)
 *   2. public.system_maintenance_state (Postgres trigger freeze table; SQLite uses DB_READ_ONLY env)
 *   3. public.google_oauth_credentials (Encrypted cloud multi-instance OAuth token store)
 */
export const INTENTIONALLY_EXCLUDED_CLOUD_ONLY_ARTIFACTS = [
  'public.users.auth_user_id',
  'public.system_maintenance_state',
  'public.google_oauth_credentials',
] as const;

const SQLITE_SCHEMA_DDL = `
CREATE TABLE IF NOT EXISTS users (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  email TEXT NOT NULL UNIQUE,
  role TEXT NOT NULL CHECK(role IN ('Admission_Manager', 'Consultant')),
  title TEXT NOT NULL,
  avatar TEXT NOT NULL,
  phone TEXT,
  team TEXT DEFAULT 'Admission Team',
  is_active INTEGER NOT NULL DEFAULT 1,
  created_at TEXT NOT NULL,
  updated_at TEXT
);
CREATE TABLE IF NOT EXISTS universities (
  id TEXT PRIMARY KEY,
  name_en TEXT NOT NULL,
  name_ko TEXT NOT NULL,
  city TEXT NOT NULL,
  ranking TEXT NOT NULL,
  website_url TEXT NOT NULL,
  topik_requirement TEXT NOT NULL,
  ielts_requirement TEXT NOT NULL,
  bank_balance_usd INTEGER NOT NULL DEFAULT 20000,
  accredited INTEGER NOT NULL DEFAULT 1,
  notes TEXT,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  verification_status TEXT NOT NULL DEFAULT 'Verified',
  last_verified_at TEXT,
  verified_by TEXT
);
CREATE TABLE IF NOT EXISTS admission_intakes (
  id TEXT PRIMARY KEY,
  university_id TEXT NOT NULL,
  term TEXT NOT NULL,
  academic_year INTEGER NOT NULL,
  application_start TEXT NOT NULL,
  application_deadline TEXT NOT NULL,
  quota INTEGER NOT NULL DEFAULT 25,
  status TEXT NOT NULL DEFAULT 'Open',
  required_documents TEXT NOT NULL DEFAULT '[]',
  interview_dates TEXT,
  result_announcement_date TEXT,
  tuition_payment_deadline TEXT,
  verification_status TEXT NOT NULL DEFAULT 'Verified',
  last_verified_at TEXT,
  document_deadline TEXT,
  visa_submission_deadline TEXT,
  classes_start_date TEXT,
  FOREIGN KEY (university_id) REFERENCES universities(id) ON DELETE CASCADE
);
CREATE TABLE IF NOT EXISTS university_programs (
  id TEXT PRIMARY KEY,
  university_id TEXT NOT NULL,
  name TEXT NOT NULL,
  code TEXT NOT NULL,
  degree_level TEXT NOT NULL,
  duration TEXT NOT NULL,
  tuition_fee_krw INTEGER NOT NULL,
  tuition_fee_usd INTEGER NOT NULL DEFAULT 0,
  application_fee_krw INTEGER NOT NULL DEFAULT 100000,
  requirements TEXT NOT NULL,
  language_of_instruction TEXT NOT NULL DEFAULT 'Korean',
  intake_terms TEXT NOT NULL DEFAULT '[]',
  is_active INTEGER NOT NULL DEFAULT 1,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  FOREIGN KEY (university_id) REFERENCES universities(id) ON DELETE CASCADE
);
CREATE TABLE IF NOT EXISTS university_refund_policies (
  university_id TEXT PRIMARY KEY,
  app_fee_refundable INTEGER NOT NULL DEFAULT 0,
  app_fee_conditions TEXT NOT NULL,
  tuition_refund_policy TEXT NOT NULL,
  visa_rejection_refund TEXT NOT NULL,
  deadlines_description TEXT NOT NULL,
  refund_processing_time TEXT NOT NULL,
  verification_status TEXT NOT NULL DEFAULT 'Verified',
  last_verified_at TEXT NOT NULL,
  verified_by TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  FOREIGN KEY (university_id) REFERENCES universities(id) ON DELETE CASCADE
);
CREATE TABLE IF NOT EXISTS university_bank_accounts (
  id TEXT PRIMARY KEY,
  university_id TEXT NOT NULL,
  account_holder TEXT NOT NULL,
  bank_name TEXT NOT NULL,
  branch_name TEXT NOT NULL,
  account_number TEXT NOT NULL,
  swift_code TEXT NOT NULL,
  currency TEXT NOT NULL DEFAULT 'KRW',
  payment_instructions TEXT NOT NULL,
  is_virtual_account_supported INTEGER NOT NULL DEFAULT 1,
  verification_status TEXT NOT NULL DEFAULT 'Verified',
  last_verified_at TEXT NOT NULL,
  verified_by TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  FOREIGN KEY (university_id) REFERENCES universities(id) ON DELETE CASCADE
);
CREATE TABLE IF NOT EXISTS university_documents (
  id TEXT PRIMARY KEY,
  university_id TEXT NOT NULL,
  title TEXT NOT NULL,
  category TEXT NOT NULL,
  file_url TEXT NOT NULL,
  file_size TEXT NOT NULL,
  file_format TEXT NOT NULL DEFAULT 'PDF',
  intake_term TEXT,
  verification_status TEXT NOT NULL DEFAULT 'Verified',
  uploaded_at TEXT NOT NULL,
  uploaded_by TEXT NOT NULL,
  FOREIGN KEY (university_id) REFERENCES universities(id) ON DELETE CASCADE
);
CREATE TABLE IF NOT EXISTS intake_projects (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  university_id TEXT NOT NULL,
  intake_id TEXT,
  intake_term TEXT NOT NULL,
  academic_year INTEGER NOT NULL,
  manager_id TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'Active' CHECK(status IN ('Planning', 'Active', 'Under Review', 'Completed', 'Archived')),
  start_date TEXT NOT NULL,
  deadline TEXT NOT NULL,
  target_quota INTEGER NOT NULL DEFAULT 20,
  progress_percentage INTEGER NOT NULL DEFAULT 0,
  notes TEXT,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  FOREIGN KEY (university_id) REFERENCES universities(id) ON DELETE RESTRICT,
  FOREIGN KEY (manager_id) REFERENCES users(id) ON DELETE RESTRICT
);
CREATE TABLE IF NOT EXISTS project_consultants (
  project_id TEXT NOT NULL,
  user_id TEXT NOT NULL,
  assigned_at TEXT NOT NULL,
  PRIMARY KEY (project_id, user_id),
  FOREIGN KEY (project_id) REFERENCES intake_projects(id) ON DELETE CASCADE,
  FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
);
CREATE TABLE IF NOT EXISTS student_applications (
  id TEXT PRIMARY KEY,
  full_name TEXT NOT NULL,
  passport_number TEXT NOT NULL,
  date_of_birth TEXT,
  nationality TEXT DEFAULT 'International',
  contact_email TEXT NOT NULL,
  contact_phone TEXT NOT NULL,
  applied_university_id TEXT NOT NULL,
  project_id TEXT NOT NULL,
  department TEXT NOT NULL,
  major TEXT NOT NULL,
  degree_level TEXT NOT NULL,
  intake_term TEXT NOT NULL,
  visa_stage TEXT NOT NULL DEFAULT 'Document_Gathering',
  visa_type TEXT NOT NULL DEFAULT 'D-2',
  assigned_consultant_id TEXT NOT NULL,
  submission_date TEXT,
  admission_result TEXT DEFAULT 'Pending',
  certificate_of_admission_no TEXT,
  tuition_fee_paid INTEGER NOT NULL DEFAULT 0,
  courier_name TEXT,
  courier_tracking_number TEXT,
  courier_dispatch_date TEXT,
  checklist_json TEXT NOT NULL DEFAULT '[]',
  notes TEXT,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  program_id TEXT,
  program_name TEXT,
  FOREIGN KEY (applied_university_id) REFERENCES universities(id) ON DELETE RESTRICT,
  FOREIGN KEY (project_id) REFERENCES intake_projects(id) ON DELETE RESTRICT,
  FOREIGN KEY (assigned_consultant_id) REFERENCES users(id) ON DELETE RESTRICT
);
CREATE TABLE IF NOT EXISTS intake_student_applications (
  id TEXT PRIMARY KEY,
  project_id TEXT NOT NULL,
  student_id TEXT NOT NULL,
  assigned_consultant_id TEXT,
  program_id TEXT,
  program_name TEXT,
  workflow_stage TEXT NOT NULL DEFAULT 'Student Registered',
  stage_status TEXT NOT NULL DEFAULT 'In Progress',
  workflow_dates_json TEXT NOT NULL DEFAULT '{}',
  stage_history_json TEXT NOT NULL DEFAULT '[]',
  documents_json TEXT NOT NULL DEFAULT '[]',
  stage_notes TEXT,
  submitted_by TEXT,
  submitted_at TEXT,
  completed_by TEXT,
  completed_at TEXT,
  added_by TEXT,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  UNIQUE(project_id, student_id),
  FOREIGN KEY (project_id) REFERENCES intake_projects(id) ON DELETE CASCADE,
  FOREIGN KEY (student_id) REFERENCES student_applications(id) ON DELETE CASCADE
);
CREATE TABLE IF NOT EXISTS tasks (
  id TEXT PRIMARY KEY,
  title TEXT NOT NULL,
  description TEXT,
  category TEXT NOT NULL DEFAULT 'Work',
  priority TEXT NOT NULL DEFAULT 'Medium' CHECK(priority IN ('Low', 'Medium', 'High', 'Urgent')),
  task_date TEXT NOT NULL,
  deadline TEXT NOT NULL,
  scheduled_time TEXT,
  status TEXT NOT NULL DEFAULT 'Pending' CHECK(status IN ('Pending', 'Completed')),
  created_at TEXT NOT NULL,
  completed_at TEXT,
  notes TEXT,
  last_updated TEXT NOT NULL,
  sync_state TEXT NOT NULL DEFAULT 'synced',
  sheet_row_number INTEGER,
  project_id TEXT,
  student_id TEXT,
  university_id TEXT,
  assigned_to_id TEXT,
  assigned_by_id TEXT,
  subtasks_json TEXT NOT NULL DEFAULT '[]',
  team TEXT,
  FOREIGN KEY (project_id) REFERENCES intake_projects(id) ON DELETE SET NULL,
  FOREIGN KEY (student_id) REFERENCES student_applications(id) ON DELETE SET NULL,
  FOREIGN KEY (university_id) REFERENCES universities(id) ON DELETE SET NULL,
  FOREIGN KEY (assigned_to_id) REFERENCES users(id) ON DELETE SET NULL,
  FOREIGN KEY (assigned_by_id) REFERENCES users(id) ON DELETE SET NULL
);
CREATE TABLE IF NOT EXISTS notifications (
  id TEXT PRIMARY KEY,
  recipient_id TEXT NOT NULL,
  sender_id TEXT NOT NULL,
  title TEXT NOT NULL,
  message TEXT NOT NULL,
  type TEXT NOT NULL,
  target_entity TEXT NOT NULL,
  target_entity_id TEXT NOT NULL,
  read_status INTEGER NOT NULL DEFAULT 0,
  created_at TEXT NOT NULL,
  FOREIGN KEY (recipient_id) REFERENCES users(id) ON DELETE CASCADE,
  FOREIGN KEY (sender_id) REFERENCES users(id) ON DELETE RESTRICT
);
CREATE TABLE IF NOT EXISTS audit_logs (
  id TEXT PRIMARY KEY,
  actor_id TEXT NOT NULL,
  actor_name TEXT NOT NULL,
  actor_role TEXT NOT NULL,
  action TEXT NOT NULL,
  entity_type TEXT NOT NULL,
  entity_id TEXT NOT NULL,
  details TEXT NOT NULL,
  timestamp TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS google_sheets_config (
  id TEXT PRIMARY KEY,
  selected_spreadsheet_id TEXT NOT NULL,
  selected_spreadsheet_title TEXT NOT NULL,
  selected_worksheet TEXT NOT NULL,
  auto_sync INTEGER NOT NULL DEFAULT 1,
  sync_status TEXT NOT NULL DEFAULT 'Synced',
  last_synced_at TEXT NOT NULL,
  headers_initialized INTEGER NOT NULL DEFAULT 1,
  account_email TEXT NOT NULL,
  account_name TEXT NOT NULL,
  auth_mode TEXT NOT NULL DEFAULT 'workspace_cloud'
);
CREATE TABLE IF NOT EXISTS handover_sequences (
  year INTEGER PRIMARY KEY,
  last_seq INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS handover_request_sequences (
  year INTEGER PRIMARY KEY,
  last_seq INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS document_handovers (
  id TEXT PRIMARY KEY,
  version INTEGER NOT NULL DEFAULT 1,
  student_id TEXT NOT NULL,
  counselor_id TEXT NOT NULL,
  counselor_name TEXT NOT NULL,
  receiving_employee_id TEXT NOT NULL,
  receiving_employee_name TEXT NOT NULL,
  handover_date TEXT NOT NULL,
  handover_time TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'Pending Receipt',
  total_documents INTEGER NOT NULL DEFAULT 1,
  documents_json TEXT NOT NULL DEFAULT '[]',
  follow_up_deliveries_json TEXT NOT NULL DEFAULT '[]',
  general_remarks TEXT,
  package_seal_number TEXT,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  last_acknowledged_at TEXT,
  last_acknowledged_by_id TEXT,
  last_acknowledged_by_name TEXT,
  acknowledgement_type TEXT,
  acknowledgement_notes TEXT,
  dispute_reason TEXT,
  counselor_sheet_sync_status TEXT NOT NULL DEFAULT 'Pending',
  receiver_sheet_sync_status TEXT NOT NULL DEFAULT 'Pending',
  master_sheet_sync_status TEXT NOT NULL DEFAULT 'Pending',
  last_sync_error TEXT,
  request_id TEXT,
  FOREIGN KEY (student_id) REFERENCES student_applications(id) ON DELETE RESTRICT,
  FOREIGN KEY (counselor_id) REFERENCES users(id) ON DELETE RESTRICT,
  FOREIGN KEY (receiving_employee_id) REFERENCES users(id) ON DELETE RESTRICT,
  FOREIGN KEY (last_acknowledged_by_id) REFERENCES users(id) ON DELETE RESTRICT
);
CREATE TABLE IF NOT EXISTS handover_events (
  id TEXT PRIMARY KEY,
  handover_id TEXT NOT NULL,
  actor_id TEXT NOT NULL,
  actor_name TEXT NOT NULL,
  actor_role TEXT NOT NULL,
  action_type TEXT NOT NULL,
  details TEXT NOT NULL,
  item_states_snapshot TEXT,
  timestamp TEXT NOT NULL,
  FOREIGN KEY (handover_id) REFERENCES document_handovers(id) ON DELETE RESTRICT,
  FOREIGN KEY (actor_id) REFERENCES users(id) ON DELETE RESTRICT
);
CREATE TABLE IF NOT EXISTS document_requests (
  id TEXT PRIMARY KEY,
  student_id TEXT NOT NULL,
  requested_by_id TEXT NOT NULL,
  requested_by_name TEXT NOT NULL,
  assigned_counselor_id TEXT NOT NULL,
  assigned_counselor_name TEXT NOT NULL,
  required_documents_json TEXT NOT NULL DEFAULT '[]',
  priority TEXT NOT NULL DEFAULT 'Normal',
  deadline TEXT NOT NULL,
  remarks TEXT,
  status TEXT NOT NULL DEFAULT 'Open',
  linked_handover_id TEXT,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  completed_at TEXT,
  FOREIGN KEY (student_id) REFERENCES student_applications(id) ON DELETE RESTRICT,
  FOREIGN KEY (requested_by_id) REFERENCES users(id) ON DELETE RESTRICT,
  FOREIGN KEY (assigned_counselor_id) REFERENCES users(id) ON DELETE RESTRICT,
  FOREIGN KEY (linked_handover_id) REFERENCES document_handovers(id) ON DELETE RESTRICT
);
CREATE TABLE IF NOT EXISTS sheets_sync_queue (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  handover_id TEXT NOT NULL,
  handover_version INTEGER NOT NULL DEFAULT 1,
  target_type TEXT NOT NULL,
  worksheet_title TEXT NOT NULL,
  employee_id TEXT,
  row_payload_json TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'pending',
  retry_count INTEGER NOT NULL DEFAULT 0,
  max_retries INTEGER NOT NULL DEFAULT 5,
  next_retry_at TEXT,
  locked_by TEXT,
  locked_at TEXT,
  error_message TEXT,
  created_at TEXT NOT NULL,
  last_attempt_at TEXT,
  synced_at TEXT,
  FOREIGN KEY (handover_id) REFERENCES document_handovers(id) ON DELETE RESTRICT
);
CREATE TABLE IF NOT EXISTS google_sheet_tab_rows (
  spreadsheet_id TEXT NOT NULL,
  worksheet_title TEXT NOT NULL,
  handover_id TEXT NOT NULL,
  handover_version INTEGER NOT NULL DEFAULT 1,
  row_number INTEGER NOT NULL,
  row_payload_json TEXT NOT NULL,
  synced_at TEXT NOT NULL,
  PRIMARY KEY (spreadsheet_id, worksheet_title, handover_id),
  FOREIGN KEY (handover_id) REFERENCES document_handovers(id) ON DELETE RESTRICT
);
`;

const SQLITE_TRIGGERS_AND_INDEXES = `
CREATE TRIGGER IF NOT EXISTS prevent_handover_events_update
BEFORE UPDATE ON handover_events
BEGIN
  SELECT RAISE(ABORT, 'handover_events is append-only and cannot be modified');
END;
CREATE TRIGGER IF NOT EXISTS prevent_handover_events_delete
BEFORE DELETE ON handover_events
BEGIN
  SELECT RAISE(ABORT, 'handover_events is immutable and cannot be deleted');
END;
CREATE TRIGGER IF NOT EXISTS prevent_document_handovers_delete
BEFORE DELETE ON document_handovers
BEGIN
  SELECT RAISE(ABORT, 'document_handovers records cannot be deleted');
END;
CREATE TRIGGER IF NOT EXISTS prevent_document_requests_delete
BEFORE DELETE ON document_requests
BEGIN
  SELECT RAISE(ABORT, 'document_requests records cannot be deleted');
END;
CREATE INDEX IF NOT EXISTS idx_tasks_project ON tasks(project_id);
CREATE INDEX IF NOT EXISTS idx_tasks_student ON tasks(student_id);
CREATE INDEX IF NOT EXISTS idx_tasks_assignee ON tasks(assigned_to_id);
CREATE INDEX IF NOT EXISTS idx_students_project ON student_applications(project_id);
CREATE INDEX IF NOT EXISTS idx_students_consultant ON student_applications(assigned_consultant_id);
CREATE INDEX IF NOT EXISTS idx_intake_stu_apps_project ON intake_student_applications(project_id);
CREATE INDEX IF NOT EXISTS idx_intake_stu_apps_student ON intake_student_applications(student_id);
CREATE INDEX IF NOT EXISTS idx_notifications_recipient ON notifications(recipient_id);
CREATE INDEX IF NOT EXISTS idx_audit_timestamp ON audit_logs(timestamp);
CREATE INDEX IF NOT EXISTS idx_programs_university ON university_programs(university_id);
CREATE INDEX IF NOT EXISTS idx_documents_university ON university_documents(university_id);
CREATE INDEX IF NOT EXISTS idx_handovers_student ON document_handovers(student_id);
CREATE INDEX IF NOT EXISTS idx_handovers_counselor ON document_handovers(counselor_id);
CREATE INDEX IF NOT EXISTS idx_handovers_receiver ON document_handovers(receiving_employee_id);
CREATE INDEX IF NOT EXISTS idx_handovers_status ON document_handovers(status);
CREATE INDEX IF NOT EXISTS idx_handovers_request ON document_handovers(request_id);
CREATE INDEX IF NOT EXISTS idx_doc_requests_student ON document_requests(student_id);
CREATE INDEX IF NOT EXISTS idx_doc_requests_requester ON document_requests(requested_by_id);
CREATE INDEX IF NOT EXISTS idx_doc_requests_counselor ON document_requests(assigned_counselor_id);
CREATE INDEX IF NOT EXISTS idx_doc_requests_status ON document_requests(status);
CREATE INDEX IF NOT EXISTS idx_doc_requests_handover ON document_requests(linked_handover_id);
CREATE INDEX IF NOT EXISTS idx_handover_events_hnd ON handover_events(handover_id);
CREATE INDEX IF NOT EXISTS idx_sheets_queue_status_next ON sheets_sync_queue(status, next_retry_at);
CREATE INDEX IF NOT EXISTS idx_sheets_queue_handover ON sheets_sync_queue(handover_id, target_type, handover_version);
`;

const SQLITE_COLUMNS: Record<DomainTable, string[]> = {
  users: ['id', 'name', 'email', 'role', 'title', 'avatar', 'phone', 'team', 'is_active', 'created_at', 'updated_at'],
  universities: [
    'id', 'name_en', 'name_ko', 'city', 'ranking', 'website_url',
    'topik_requirement', 'ielts_requirement', 'bank_balance_usd', 'accredited',
    'notes', 'created_at', 'updated_at', 'verification_status', 'last_verified_at', 'verified_by',
  ],
  admission_intakes: [
    'id', 'university_id', 'term', 'academic_year', 'application_start',
    'application_deadline', 'quota', 'status', 'required_documents', 'interview_dates',
    'result_announcement_date', 'tuition_payment_deadline', 'verification_status',
    'last_verified_at', 'document_deadline', 'visa_submission_deadline', 'classes_start_date',
  ],
  university_programs: [
    'id', 'university_id', 'name', 'code', 'degree_level', 'duration',
    'tuition_fee_krw', 'tuition_fee_usd', 'application_fee_krw', 'requirements',
    'language_of_instruction', 'intake_terms', 'is_active', 'created_at', 'updated_at',
  ],
  university_refund_policies: [
    'university_id', 'app_fee_refundable', 'app_fee_conditions', 'tuition_refund_policy',
    'visa_rejection_refund', 'deadlines_description', 'refund_processing_time',
    'verification_status', 'last_verified_at', 'verified_by', 'updated_at',
  ],
  university_bank_accounts: [
    'id', 'university_id', 'account_holder', 'bank_name', 'branch_name',
    'account_number', 'swift_code', 'currency', 'payment_instructions',
    'is_virtual_account_supported', 'verification_status', 'last_verified_at', 'verified_by', 'updated_at',
  ],
  university_documents: [
    'id', 'university_id', 'title', 'category', 'file_url', 'file_size',
    'file_format', 'intake_term', 'verification_status', 'uploaded_at', 'uploaded_by',
  ],
  intake_projects: [
    'id', 'name', 'university_id', 'intake_id', 'intake_term', 'academic_year',
    'manager_id', 'status', 'start_date', 'deadline', 'target_quota',
    'progress_percentage', 'notes', 'created_at', 'updated_at',
  ],
  project_consultants: ['project_id', 'user_id', 'assigned_at'],
  student_applications: [
    'id', 'full_name', 'passport_number', 'date_of_birth', 'nationality',
    'contact_email', 'contact_phone', 'applied_university_id', 'project_id',
    'department', 'major', 'degree_level', 'intake_term', 'visa_stage',
    'visa_type', 'assigned_consultant_id', 'submission_date', 'admission_result',
    'certificate_of_admission_no', 'tuition_fee_paid', 'courier_name',
    'courier_tracking_number', 'courier_dispatch_date', 'checklist_json',
    'notes', 'created_at', 'updated_at', 'program_id', 'program_name',
  ],
  intake_student_applications: [
    'id', 'project_id', 'student_id', 'assigned_consultant_id', 'program_id', 'program_name',
    'workflow_stage', 'stage_status', 'workflow_dates_json', 'stage_history_json',
    'documents_json', 'stage_notes', 'submitted_by', 'submitted_at', 'completed_by',
    'completed_at', 'added_by', 'created_at', 'updated_at',
  ],
  tasks: [
    'id', 'title', 'description', 'category', 'priority', 'task_date', 'deadline',
    'scheduled_time', 'status', 'created_at', 'completed_at', 'notes', 'last_updated',
    'sync_state', 'sheet_row_number', 'project_id', 'student_id', 'university_id',
    'assigned_to_id', 'assigned_by_id', 'subtasks_json', 'team',
  ],
  notifications: [
    'id', 'recipient_id', 'sender_id', 'title', 'message', 'type',
    'target_entity', 'target_entity_id', 'read_status', 'created_at',
  ],
  audit_logs: ['id', 'actor_id', 'actor_name', 'actor_role', 'action', 'entity_type', 'entity_id', 'details', 'timestamp'],
  google_sheets_config: [
    'id', 'selected_spreadsheet_id', 'selected_spreadsheet_title', 'selected_worksheet',
    'auto_sync', 'sync_status', 'last_synced_at', 'headers_initialized',
    'account_email', 'account_name', 'auth_mode',
  ],
  handover_sequences: ['year', 'last_seq'],
  handover_request_sequences: ['year', 'last_seq'],
  document_handovers: [
    'id', 'version', 'student_id', 'counselor_id', 'counselor_name',
    'receiving_employee_id', 'receiving_employee_name', 'handover_date', 'handover_time',
    'status', 'total_documents', 'documents_json', 'follow_up_deliveries_json',
    'general_remarks', 'package_seal_number', 'created_at', 'updated_at',
    'last_acknowledged_at', 'last_acknowledged_by_id', 'last_acknowledged_by_name',
    'acknowledgement_type', 'acknowledgement_notes', 'dispute_reason',
    'counselor_sheet_sync_status', 'receiver_sheet_sync_status', 'master_sheet_sync_status',
    'last_sync_error', 'request_id',
  ],
  handover_events: [
    'id', 'handover_id', 'actor_id', 'actor_name', 'actor_role',
    'action_type', 'details', 'item_states_snapshot', 'timestamp',
  ],
  document_requests: [
    'id', 'student_id', 'requested_by_id', 'requested_by_name',
    'assigned_counselor_id', 'assigned_counselor_name', 'required_documents_json',
    'priority', 'deadline', 'remarks', 'status', 'linked_handover_id',
    'created_at', 'updated_at', 'completed_at',
  ],
  sheets_sync_queue: [
    'id', 'handover_id', 'handover_version', 'target_type', 'worksheet_title',
    'employee_id', 'row_payload_json', 'status', 'retry_count', 'max_retries',
    'next_retry_at', 'locked_by', 'locked_at', 'error_message',
    'created_at', 'last_attempt_at', 'synced_at',
  ],
  google_sheet_tab_rows: [
    'spreadsheet_id', 'worksheet_title', 'handover_id', 'handover_version',
    'row_number', 'row_payload_json', 'synced_at',
  ],
};

const BOOLEAN_COLS = new Set([
  'accredited',
  'is_active',
  'app_fee_refundable',
  'is_virtual_account_supported',
  'tuition_fee_paid',
  'read_status',
  'auto_sync',
  'headers_initialized',
]);

const JSON_COLS = new Set([
  'required_documents',
  'intake_terms',
  'checklist_json',
  'workflow_dates_json',
  'stage_history_json',
  'documents_json',
  'subtasks_json',
  'follow_up_deliveries_json',
  'item_states_snapshot',
  'required_documents_json',
  'row_payload_json',
]);

function coerceToSqliteValue(table: DomainTable, col: string, val: unknown): string | number | null {
  if (val === undefined || val === null) return null;
  if (BOOLEAN_COLS.has(col)) {
    return val === true || val === 1 || val === '1' || val === 't' || val === 'true' ? 1 : 0;
  }
  if (JSON_COLS.has(col)) {
    return typeof val === 'string' ? val : JSON.stringify(val);
  }
  if (TABLE_SCHEMAS[table]?.[col]?.pgType === 'timestamptz') {
    const raw = String(val).trim();
    if (!raw) return null;
    const ms = Date.parse(raw);
    return Number.isFinite(ms) ? new Date(ms).toISOString() : raw;
  }
  if (typeof val === 'number') return val;
  if (typeof val === 'boolean') return val ? 1 : 0;
  return String(val);
}

export function writeRollbackSqliteFromSnapshot(
  snapshot: Record<DomainTable, Record<string, any>[]>,
  outSqlitePath: string
) {
  fs.mkdirSync(path.dirname(outSqlitePath), { recursive: true, mode: 0o700 });
  for (const suffix of ['', '-wal', '-shm']) {
    if (fs.existsSync(outSqlitePath + suffix)) fs.unlinkSync(outSqlitePath + suffix);
  }

  const target = new Database(outSqlitePath);
  try {
    target.pragma('journal_mode = WAL');
    target.pragma('foreign_keys = ON');
    target.exec(SQLITE_SCHEMA_DDL);

    const rowCounts = {} as Record<DomainTable, number>;
    let maxQueueId = 0;

    const tx = target.transaction(() => {
      for (const table of DEPENDENCY_ORDERED_TABLES) {
        const cols = SQLITE_COLUMNS[table];
        const rows = snapshot[table] || [];
        rowCounts[table] = rows.length;
        if (rows.length === 0) continue;

        const placeholders = cols.map(() => '?').join(', ');
        const stmt = target.prepare(`INSERT INTO "${table}" (${cols.map((c) => `"${c}"`).join(', ')}) VALUES (${placeholders})`);

        for (const rawRow of rows) {
          const r =
            table === 'users'
              ? {
                  ...rawRow,
                  is_active: rawRow.is_active === undefined || rawRow.is_active === null ? 1 : rawRow.is_active,
                  updated_at: rawRow.updated_at ?? rawRow.created_at,
                }
              : rawRow;

          if (table === 'sheets_sync_queue' && r.id) {
            maxQueueId = Math.max(maxQueueId, Number(r.id) || 0);
          }
          const values = cols.map((c) => coerceToSqliteValue(table, c, r[c]));
          stmt.run(...values);
        }
      }

      if (maxQueueId > 0) {
        target.prepare("INSERT OR REPLACE INTO sqlite_sequence (name, seq) VALUES ('sheets_sync_queue', ?)").run(maxQueueId);
      }
    });
    tx();

    // Attach immutability triggers & indexes AFTER initial historical bulk restore
    target.exec(SQLITE_TRIGGERS_AND_INDEXES);

    const ckpt = target.pragma('wal_checkpoint(TRUNCATE)') as Array<{ busy: number }>;
    const integrity = target.pragma('integrity_check', { simple: true });
    const fkViolations = target.pragma('foreign_key_check') as unknown[];

    if ((ckpt[0]?.busy ?? 1) !== 0) {
      throw new Error('Rollback SQLite WAL checkpoint reported busy != 0.');
    }
    if (integrity !== 'ok') {
      throw new Error(`Rollback SQLite integrity_check failed: ${String(integrity)}`);
    }
    if (fkViolations.length > 0) {
      throw new Error(`Rollback SQLite foreign_key_check found ${fkViolations.length} violations.`);
    }

    const sha256Hex = crypto.createHash('sha256').update(fs.readFileSync(outSqlitePath)).digest('hex');
    return { rowCounts, integrity, fkViolationCount: fkViolations.length, sha256Hex };
  } finally {
    target.close();
  }
}

export function exportPgSnapshotViaPsql(pgUrl: string, allowUnfrozen = false): Record<DomainTable, Record<string, any>[]> {
  const psql = resolvePsqlBin();
  if (!allowUnfrozen) {
    const frozenOut = execFileSync(
      psql,
      [pgUrl, '-t', '-A', '-c', 'SELECT read_only FROM public.system_maintenance_state WHERE id = 1;'],
      { encoding: 'utf8' }
    ).trim();
    if (frozenOut !== 't' && frozenOut !== 'true') {
      throw new Error('Refusing live Postgres-to-SQLite rollback while system_maintenance_state.read_only is FALSE. Freeze writes first.');
    }
  }

  const snapshot = {} as Record<DomainTable, Record<string, any>[]>;
  for (const table of DEPENDENCY_ORDERED_TABLES) {
    const jsonOut = execFileSync(
      psql,
      [pgUrl, '-t', '-A', '-c', `SELECT COALESCE(json_agg(t), '[]'::json) FROM public.${table} t;`],
      { encoding: 'utf8', maxBuffer: 256 * 1024 * 1024 }
    ).trim();
    snapshot[table] = jsonOut ? JSON.parse(jsonOut) : [];
  }
  return snapshot;
}

const invokedDirectly =
  typeof process !== 'undefined' &&
  Array.isArray(process.argv) &&
  process.argv[1] &&
  path.basename(process.argv[1]).startsWith('rollback_pg_to_sqlite');

if (invokedDirectly) {
  const args = process.argv.slice(2);
  const opts: Record<string, string | boolean> = {};
  for (let i = 0; i < args.length; i++) {
    if (args[i] === '--allow-unfrozen-dry-run') {
      opts.allowUnfrozen = true;
    } else if (args[i].startsWith('--') && i + 1 < args.length) {
      opts[args[i].slice(2)] = args[++i];
    }
  }

  const outPath = String(opts.out || '');
  if (!outPath || (!opts['from-json'] && !opts['pg-url'] && !process.env.SUPABASE_STAGING_DB_URL)) {
    console.error(
      'Usage: rollback_pg_to_sqlite.ts --out <target.sqlite> [--from-json <snapshot.json> | --pg-url <url>] [--encrypt-out <file.enc>] [--allow-unfrozen-dry-run]'
    );
    process.exit(2);
  }

  const snapshot = opts['from-json']
    ? JSON.parse(fs.readFileSync(String(opts['from-json']), 'utf8'))
    : exportPgSnapshotViaPsql(String(opts['pg-url'] || process.env.SUPABASE_STAGING_DB_URL), Boolean(opts.allowUnfrozen));

  const res = writeRollbackSqliteFromSnapshot(snapshot, outPath);
  if (opts['encrypt-out']) {
    const key = process.env.WECARE_BACKUP_KEY || fs.readFileSync(String(opts['key-file'] || '/root/.wecare-pms-backups/.backup.key'), 'utf8').trim();
    encryptFileGCM(outPath, String(opts['encrypt-out']), key);
  }
  console.log(JSON.stringify({ ok: true, ...res }));
}
