/**
 * WeCare PMS — SQLite -> PostgreSQL Transactional Migration & Parity Script
 *
 * Capabilities:
 *   1. Reads from a verified SQLite backup copy (plain or AES-256-GCM .enc).
 *   2. Never opens or modifies the production SQLite database.
 *   3. Dependency-ordered transactional SQL emission covering all 22 tables +
 *      runtime-migrated columns, boolean/JSONB/timestamp coercion, and sequence
 *      calibration (`task_id_seq`, `sheets_sync_queue` identity, handover sequences).
 *   4. Strict conflict handling: NEVER uses `ON CONFLICT DO NOTHING`. Performs
 *      in-memory PK/unique pre-flight checks on source data and non-empty target
 *      table checks before applying so duplicate/conflicting rows abort loudly.
 *   5. Post-migration parity verification checks:
 *      - Exact row count match (`pgCount === expectedCount`) on every table
 *      - Content-level canonical row & SHA-256 parity across all 22 tables
 *      - Zero unvalidated foreign keys in PostgreSQL (`pg_constraint`)
 *      - Sequence state calibration (`task_id_seq`, `sheets_sync_queue` identity)
 */

import Database from 'better-sqlite3';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { execFileSync } from 'node:child_process';
import { decryptFileGCM } from './backup_crypto';

export const DEPENDENCY_ORDERED_TABLES = [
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
  'handover_request_sequences',
  'document_handovers',
  'handover_events',
  'document_requests',
  'sheets_sync_queue',
  'google_sheet_tab_rows',
] as const;

export type DomainTable = (typeof DEPENDENCY_ORDERED_TABLES)[number];

export const PRIMARY_KEY_COLUMNS: Record<DomainTable, string[]> = {
  users: ['id'],
  universities: ['id'],
  admission_intakes: ['id'],
  university_programs: ['id'],
  university_refund_policies: ['university_id'],
  university_bank_accounts: ['id'],
  university_documents: ['id'],
  intake_projects: ['id'],
  project_consultants: ['project_id', 'user_id'],
  student_applications: ['id'],
  intake_student_applications: ['id'],
  tasks: ['id'],
  notifications: ['id'],
  audit_logs: ['id'],
  google_sheets_config: ['id'],
  handover_sequences: ['year'],
  handover_request_sequences: ['year'],
  document_handovers: ['id'],
  handover_events: ['id'],
  document_requests: ['id'],
  sheets_sync_queue: ['id'],
  google_sheet_tab_rows: ['spreadsheet_id', 'worksheet_title', 'handover_id'],
};

export interface ColumnSpec {
  pgType: 'text' | 'int' | 'bool' | 'jsonb' | 'timestamptz';
  nullable?: boolean;
  defaultSql?: string;
}

export const TABLE_SCHEMAS: Record<DomainTable, Record<string, ColumnSpec>> = {
  users: {
    id: { pgType: 'text' },
    name: { pgType: 'text' },
    email: { pgType: 'text' },
    role: { pgType: 'text' },
    title: { pgType: 'text' },
    avatar: { pgType: 'text' },
    phone: { pgType: 'text', nullable: true },
    team: { pgType: 'text', defaultSql: `'Admission Team'` },
    is_active: { pgType: 'bool', defaultSql: 'TRUE' },
    created_at: { pgType: 'timestamptz' },
    updated_at: { pgType: 'timestamptz' },
  },
  universities: {
    id: { pgType: 'text' },
    name_en: { pgType: 'text' },
    name_ko: { pgType: 'text' },
    city: { pgType: 'text' },
    ranking: { pgType: 'text' },
    website_url: { pgType: 'text' },
    topik_requirement: { pgType: 'text' },
    ielts_requirement: { pgType: 'text' },
    bank_balance_usd: { pgType: 'int' },
    accredited: { pgType: 'bool' },
    notes: { pgType: 'text', nullable: true },
    verification_status: { pgType: 'text', defaultSql: `'Verified'` },
    last_verified_at: { pgType: 'timestamptz', nullable: true },
    verified_by: { pgType: 'text', nullable: true },
    created_at: { pgType: 'timestamptz' },
    updated_at: { pgType: 'timestamptz' },
  },
  admission_intakes: {
    id: { pgType: 'text' },
    university_id: { pgType: 'text' },
    term: { pgType: 'text' },
    academic_year: { pgType: 'int' },
    application_start: { pgType: 'text' },
    application_deadline: { pgType: 'text' },
    quota: { pgType: 'int' },
    status: { pgType: 'text' },
    required_documents: { pgType: 'jsonb' },
    interview_dates: { pgType: 'text', nullable: true },
    result_announcement_date: { pgType: 'text', nullable: true },
    tuition_payment_deadline: { pgType: 'text', nullable: true },
    document_deadline: { pgType: 'text', nullable: true },
    visa_submission_deadline: { pgType: 'text', nullable: true },
    classes_start_date: { pgType: 'text', nullable: true },
    verification_status: { pgType: 'text', defaultSql: `'Verified'` },
    last_verified_at: { pgType: 'timestamptz', nullable: true },
  },
  university_programs: {
    id: { pgType: 'text' },
    university_id: { pgType: 'text' },
    name: { pgType: 'text' },
    code: { pgType: 'text' },
    degree_level: { pgType: 'text' },
    duration: { pgType: 'text' },
    tuition_fee_krw: { pgType: 'int' },
    tuition_fee_usd: { pgType: 'int' },
    application_fee_krw: { pgType: 'int' },
    requirements: { pgType: 'text' },
    language_of_instruction: { pgType: 'text' },
    intake_terms: { pgType: 'jsonb' },
    is_active: { pgType: 'bool' },
    created_at: { pgType: 'timestamptz' },
    updated_at: { pgType: 'timestamptz' },
  },
  university_refund_policies: {
    university_id: { pgType: 'text' },
    app_fee_refundable: { pgType: 'bool' },
    app_fee_conditions: { pgType: 'text' },
    tuition_refund_policy: { pgType: 'text' },
    visa_rejection_refund: { pgType: 'text' },
    deadlines_description: { pgType: 'text' },
    refund_processing_time: { pgType: 'text' },
    verification_status: { pgType: 'text' },
    last_verified_at: { pgType: 'timestamptz' },
    verified_by: { pgType: 'text' },
    updated_at: { pgType: 'timestamptz' },
  },
  university_bank_accounts: {
    id: { pgType: 'text' },
    university_id: { pgType: 'text' },
    account_holder: { pgType: 'text' },
    bank_name: { pgType: 'text' },
    branch_name: { pgType: 'text' },
    account_number: { pgType: 'text' },
    swift_code: { pgType: 'text' },
    currency: { pgType: 'text' },
    payment_instructions: { pgType: 'text' },
    is_virtual_account_supported: { pgType: 'bool' },
    verification_status: { pgType: 'text' },
    last_verified_at: { pgType: 'timestamptz' },
    verified_by: { pgType: 'text' },
    updated_at: { pgType: 'timestamptz' },
  },
  university_documents: {
    id: { pgType: 'text' },
    university_id: { pgType: 'text' },
    title: { pgType: 'text' },
    category: { pgType: 'text' },
    file_url: { pgType: 'text' },
    file_size: { pgType: 'text' },
    file_format: { pgType: 'text' },
    intake_term: { pgType: 'text', nullable: true },
    verification_status: { pgType: 'text' },
    uploaded_at: { pgType: 'timestamptz' },
    uploaded_by: { pgType: 'text' },
  },
  intake_projects: {
    id: { pgType: 'text' },
    name: { pgType: 'text' },
    university_id: { pgType: 'text' },
    intake_id: { pgType: 'text', nullable: true },
    intake_term: { pgType: 'text' },
    academic_year: { pgType: 'int' },
    manager_id: { pgType: 'text' },
    status: { pgType: 'text' },
    start_date: { pgType: 'text' },
    deadline: { pgType: 'text' },
    target_quota: { pgType: 'int' },
    progress_percentage: { pgType: 'int' },
    notes: { pgType: 'text', nullable: true },
    created_at: { pgType: 'timestamptz' },
    updated_at: { pgType: 'timestamptz' },
  },
  project_consultants: {
    project_id: { pgType: 'text' },
    user_id: { pgType: 'text' },
    assigned_at: { pgType: 'timestamptz' },
  },
  student_applications: {
    id: { pgType: 'text' },
    full_name: { pgType: 'text' },
    passport_number: { pgType: 'text' },
    date_of_birth: { pgType: 'text', nullable: true },
    nationality: { pgType: 'text', nullable: true },
    contact_email: { pgType: 'text' },
    contact_phone: { pgType: 'text' },
    applied_university_id: { pgType: 'text' },
    project_id: { pgType: 'text' },
    department: { pgType: 'text' },
    major: { pgType: 'text' },
    degree_level: { pgType: 'text' },
    intake_term: { pgType: 'text' },
    program_id: { pgType: 'text', nullable: true },
    program_name: { pgType: 'text', nullable: true },
    visa_stage: { pgType: 'text' },
    visa_type: { pgType: 'text' },
    assigned_consultant_id: { pgType: 'text' },
    submission_date: { pgType: 'text', nullable: true },
    admission_result: { pgType: 'text', nullable: true },
    certificate_of_admission_no: { pgType: 'text', nullable: true },
    tuition_fee_paid: { pgType: 'bool' },
    courier_name: { pgType: 'text', nullable: true },
    courier_tracking_number: { pgType: 'text', nullable: true },
    courier_dispatch_date: { pgType: 'text', nullable: true },
    checklist_json: { pgType: 'jsonb' },
    notes: { pgType: 'text', nullable: true },
    created_at: { pgType: 'timestamptz' },
    updated_at: { pgType: 'timestamptz' },
  },
  intake_student_applications: {
    id: { pgType: 'text' },
    project_id: { pgType: 'text' },
    student_id: { pgType: 'text' },
    assigned_consultant_id: { pgType: 'text', nullable: true },
    program_id: { pgType: 'text', nullable: true },
    program_name: { pgType: 'text', nullable: true },
    workflow_stage: { pgType: 'text' },
    stage_status: { pgType: 'text' },
    workflow_dates_json: { pgType: 'jsonb' },
    stage_history_json: { pgType: 'jsonb' },
    documents_json: { pgType: 'jsonb' },
    stage_notes: { pgType: 'text', nullable: true },
    submitted_by: { pgType: 'text', nullable: true },
    submitted_at: { pgType: 'timestamptz', nullable: true },
    completed_by: { pgType: 'text', nullable: true },
    completed_at: { pgType: 'timestamptz', nullable: true },
    added_by: { pgType: 'text', nullable: true },
    created_at: { pgType: 'timestamptz' },
    updated_at: { pgType: 'timestamptz' },
  },
  tasks: {
    id: { pgType: 'text' },
    title: { pgType: 'text' },
    description: { pgType: 'text', nullable: true },
    category: { pgType: 'text' },
    priority: { pgType: 'text' },
    task_date: { pgType: 'text' },
    deadline: { pgType: 'text' },
    scheduled_time: { pgType: 'text', nullable: true },
    status: { pgType: 'text' },
    created_at: { pgType: 'timestamptz' },
    completed_at: { pgType: 'timestamptz', nullable: true },
    notes: { pgType: 'text', nullable: true },
    last_updated: { pgType: 'timestamptz' },
    sync_state: { pgType: 'text' },
    sheet_row_number: { pgType: 'int', nullable: true },
    project_id: { pgType: 'text', nullable: true },
    student_id: { pgType: 'text', nullable: true },
    university_id: { pgType: 'text', nullable: true },
    assigned_to_id: { pgType: 'text', nullable: true },
    assigned_by_id: { pgType: 'text', nullable: true },
    subtasks_json: { pgType: 'jsonb' },
    team: { pgType: 'text', nullable: true },
  },
  notifications: {
    id: { pgType: 'text' },
    recipient_id: { pgType: 'text' },
    sender_id: { pgType: 'text' },
    title: { pgType: 'text' },
    message: { pgType: 'text' },
    type: { pgType: 'text' },
    target_entity: { pgType: 'text' },
    target_entity_id: { pgType: 'text' },
    read_status: { pgType: 'bool' },
    created_at: { pgType: 'timestamptz' },
  },
  audit_logs: {
    id: { pgType: 'text' },
    actor_id: { pgType: 'text' },
    actor_name: { pgType: 'text' },
    actor_role: { pgType: 'text' },
    action: { pgType: 'text' },
    entity_type: { pgType: 'text' },
    entity_id: { pgType: 'text' },
    details: { pgType: 'text' },
    timestamp: { pgType: 'timestamptz' },
  },
  google_sheets_config: {
    id: { pgType: 'text' },
    selected_spreadsheet_id: { pgType: 'text' },
    selected_spreadsheet_title: { pgType: 'text' },
    selected_worksheet: { pgType: 'text' },
    auto_sync: { pgType: 'bool' },
    sync_status: { pgType: 'text' },
    last_synced_at: { pgType: 'timestamptz' },
    headers_initialized: { pgType: 'bool' },
    account_email: { pgType: 'text' },
    account_name: { pgType: 'text' },
    auth_mode: { pgType: 'text' },
  },
  handover_sequences: {
    year: { pgType: 'int' },
    last_seq: { pgType: 'int' },
  },
  handover_request_sequences: {
    year: { pgType: 'int' },
    last_seq: { pgType: 'int' },
  },
  document_handovers: {
    id: { pgType: 'text' },
    version: { pgType: 'int' },
    student_id: { pgType: 'text' },
    counselor_id: { pgType: 'text' },
    counselor_name: { pgType: 'text' },
    receiving_employee_id: { pgType: 'text' },
    receiving_employee_name: { pgType: 'text' },
    handover_date: { pgType: 'text' },
    handover_time: { pgType: 'text' },
    status: { pgType: 'text' },
    total_documents: { pgType: 'int' },
    documents_json: { pgType: 'jsonb' },
    follow_up_deliveries_json: { pgType: 'jsonb' },
    general_remarks: { pgType: 'text', nullable: true },
    package_seal_number: { pgType: 'text', nullable: true },
    created_at: { pgType: 'timestamptz' },
    updated_at: { pgType: 'timestamptz' },
    last_acknowledged_at: { pgType: 'timestamptz', nullable: true },
    last_acknowledged_by_id: { pgType: 'text', nullable: true },
    last_acknowledged_by_name: { pgType: 'text', nullable: true },
    acknowledgement_type: { pgType: 'text', nullable: true },
    acknowledgement_notes: { pgType: 'text', nullable: true },
    dispute_reason: { pgType: 'text', nullable: true },
    counselor_sheet_sync_status: { pgType: 'text' },
    receiver_sheet_sync_status: { pgType: 'text' },
    master_sheet_sync_status: { pgType: 'text' },
    last_sync_error: { pgType: 'text', nullable: true },
    request_id: { pgType: 'text', nullable: true },
  },
  handover_events: {
    id: { pgType: 'text' },
    handover_id: { pgType: 'text' },
    actor_id: { pgType: 'text' },
    actor_name: { pgType: 'text' },
    actor_role: { pgType: 'text' },
    action_type: { pgType: 'text' },
    details: { pgType: 'text' },
    item_states_snapshot: { pgType: 'jsonb', nullable: true },
    timestamp: { pgType: 'timestamptz' },
  },
  document_requests: {
    id: { pgType: 'text' },
    student_id: { pgType: 'text' },
    requested_by_id: { pgType: 'text' },
    requested_by_name: { pgType: 'text' },
    assigned_counselor_id: { pgType: 'text' },
    assigned_counselor_name: { pgType: 'text' },
    required_documents_json: { pgType: 'jsonb' },
    priority: { pgType: 'text' },
    deadline: { pgType: 'text' },
    remarks: { pgType: 'text', nullable: true },
    status: { pgType: 'text' },
    linked_handover_id: { pgType: 'text', nullable: true },
    created_at: { pgType: 'timestamptz' },
    updated_at: { pgType: 'timestamptz' },
    completed_at: { pgType: 'timestamptz', nullable: true },
  },
  sheets_sync_queue: {
    id: { pgType: 'int' },
    handover_id: { pgType: 'text' },
    handover_version: { pgType: 'int' },
    target_type: { pgType: 'text' },
    worksheet_title: { pgType: 'text' },
    employee_id: { pgType: 'text', nullable: true },
    row_payload_json: { pgType: 'jsonb' },
    status: { pgType: 'text' },
    retry_count: { pgType: 'int' },
    max_retries: { pgType: 'int' },
    next_retry_at: { pgType: 'timestamptz', nullable: true },
    locked_by: { pgType: 'text', nullable: true },
    locked_at: { pgType: 'timestamptz', nullable: true },
    error_message: { pgType: 'text', nullable: true },
    created_at: { pgType: 'timestamptz' },
    last_attempt_at: { pgType: 'timestamptz', nullable: true },
    synced_at: { pgType: 'timestamptz', nullable: true },
  },
  google_sheet_tab_rows: {
    spreadsheet_id: { pgType: 'text' },
    worksheet_title: { pgType: 'text' },
    handover_id: { pgType: 'text' },
    handover_version: { pgType: 'int' },
    row_number: { pgType: 'int' },
    row_payload_json: { pgType: 'jsonb' },
    synced_at: { pgType: 'timestamptz' },
  },
};

export function resolvePsqlBin(): string {
  if (process.env.PSQL_BIN && fs.existsSync(process.env.PSQL_BIN)) {
    return process.env.PSQL_BIN;
  }
  const debianPg15 = '/usr/lib/postgresql/15/bin/psql';
  if (fs.existsSync(debianPg15)) {
    return debianPg15;
  }
  return 'psql';
}

function pgEscapeLiteral(val: string): string {
  return `'${val.replace(/'/g, "''")}'`;
}

function toPgLiteral(val: unknown, spec: ColumnSpec): string {
  if (val === undefined || val === null) {
    return spec.defaultSql ? spec.defaultSql : 'NULL';
  }
  switch (spec.pgType) {
    case 'bool': {
      const truthy = val === true || val === 1 || val === '1' || val === 'true' || val === 't';
      return truthy ? 'TRUE' : 'FALSE';
    }
    case 'int': {
      const n = Number(val);
      if (!Number.isFinite(n)) return 'NULL';
      return String(Math.trunc(n));
    }
    case 'jsonb': {
      let jsonStr: string;
      if (typeof val === 'string') {
        JSON.parse(val);
        jsonStr = val;
      } else {
        jsonStr = JSON.stringify(val);
      }
      return `${pgEscapeLiteral(jsonStr)}::jsonb`;
    }
    case 'timestamptz': {
      const raw = String(val).trim();
      if (!raw) return 'NULL';
      return `${pgEscapeLiteral(raw)}::timestamptz`;
    }
    case 'text':
    default:
      return pgEscapeLiteral(String(val));
  }
}

function sortJsonDeep(value: unknown): unknown {
  if (Array.isArray(value)) {
    return value.map(sortJsonDeep);
  }
  if (value !== null && typeof value === 'object') {
    const out: Record<string, unknown> = {};
    for (const k of Object.keys(value as Record<string, unknown>).sort()) {
      out[k] = sortJsonDeep((value as Record<string, unknown>)[k]);
    }
    return out;
  }
  return value;
}

export function normalizeCanonicalValue(val: unknown, spec: ColumnSpec): unknown {
  if (val === undefined || val === null) {
    if (spec.defaultSql === 'TRUE') return true;
    if (spec.defaultSql === 'FALSE') return false;
    if (spec.defaultSql && spec.defaultSql.startsWith("'") && spec.defaultSql.endsWith("'")) {
      return spec.defaultSql.slice(1, -1);
    }
    return null;
  }

  switch (spec.pgType) {
    case 'bool':
      return val === true || val === 1 || val === '1' || val === 'true' || val === 't';
    case 'int': {
      const n = Number(val);
      return Number.isFinite(n) ? Math.trunc(n) : null;
    }
    case 'jsonb': {
      const parsed = typeof val === 'string' ? JSON.parse(val) : val;
      return JSON.stringify(sortJsonDeep(parsed));
    }
    case 'timestamptz': {
      const raw = String(val).trim();
      if (!raw) return null;
      const ms = Date.parse(raw);
      return Number.isFinite(ms) ? new Date(ms).toISOString() : raw;
    }
    case 'text':
    default:
      return String(val);
  }
}

export function normalizeTableRowsForParity(
  table: DomainTable,
  rawRows: Record<string, any>[]
): Array<Record<string, unknown>> {
  const schema = TABLE_SCHEMAS[table];
  const cols = Object.keys(schema);
  const pkCols = PRIMARY_KEY_COLUMNS[table];

  const normalized = rawRows.map((row) => {
    const out: Record<string, unknown> = {};
    for (const col of cols) {
      let rawVal = row[col];
      if (table === 'users' && col === 'updated_at' && (rawVal === undefined || rawVal === null)) {
        rawVal = row.created_at;
      }
      out[col] = normalizeCanonicalValue(rawVal, schema[col]);
    }
    return out;
  });

  normalized.sort((a, b) => {
    for (const pk of pkCols) {
      const av = String(a[pk] ?? '');
      const bv = String(b[pk] ?? '');
      if (av < bv) return -1;
      if (av > bv) return 1;
    }
    return 0;
  });

  return normalized;
}

function checkSourceConflicts(table: DomainTable, rows: Record<string, any>[]): void {
  const pkCols = PRIMARY_KEY_COLUMNS[table];
  const seenPk = new Set<string>();
  const seenEmails = new Set<string>();
  const seenIntakeStudentPairs = new Set<string>();

  for (const row of rows) {
    const pkKey = pkCols.map((c) => String(row[c] ?? '')).join('|');
    if (seenPk.has(pkKey)) {
      throw new Error(`Pre-flight conflict in public.${table}: duplicate primary key "${pkKey}"`);
    }
    seenPk.add(pkKey);

    if (table === 'users') {
      const email = String(row.email ?? '').trim().toLowerCase();
      if (!email.includes('@')) {
        throw new Error(`Invalid email for user id "${row.id}" during migration pre-check.`);
      }
      if (seenEmails.has(email)) {
        throw new Error(`Pre-flight conflict in public.users: duplicate normalized email "${email}"`);
      }
      seenEmails.add(email);
    }

    if (table === 'intake_student_applications') {
      const pairKey = `${String(row.project_id ?? '')}|${String(row.student_id ?? '')}`;
      if (seenIntakeStudentPairs.has(pairKey)) {
        throw new Error(
          `Pre-flight conflict in public.intake_student_applications: duplicate (project_id, student_id) "${pairKey}"`
        );
      }
      seenIntakeStudentPairs.add(pairKey);
    }
  }
}

export interface MigrationGenerationResult {
  sql: string;
  tableCounts: Record<DomainTable, number>;
  normalizedSourceRows: Record<DomainTable, Array<Record<string, unknown>>>;
  tableChecksums: Record<DomainTable, string>;
  maxNumericTaskSuffix: number;
  maxSheetsQueueId: number;
  manifestSha256: string;
}

export function buildMigrationSqlFromSqlite(
  sqlitePath: string,
  options?: { syntheticFixturePath?: string; failOnNonEmptyEmailErrors?: boolean }
): MigrationGenerationResult {
  const src = new Database(sqlitePath, { readonly: true, fileMustExist: true });
  try {
    const discovered = (
      src
        .prepare("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name")
        .all() as Array<{ name: string }>
    ).map((r) => r.name);

    for (const expectedTable of DEPENDENCY_ORDERED_TABLES) {
      if (!discovered.includes(expectedTable)) {
        throw new Error(`SQLite snapshot is missing discovered table "${expectedTable}".`);
      }
    }

    const fkViolations = src.pragma('foreign_key_check') as unknown[];
    if (fkViolations.length > 0) {
      throw new Error(`Source SQLite failed foreign_key_check with ${fkViolations.length} violation(s).`);
    }

    const syntheticData: Record<string, any[]> = options?.syntheticFixturePath
      ? JSON.parse(fs.readFileSync(options.syntheticFixturePath, 'utf8'))
      : {};

    const lines: string[] = [
      '-- Auto-generated by scripts/migrate_sqlite_to_pg.ts (strict conflict-failing inserts)',
      `-- Source tables: ${DEPENDENCY_ORDERED_TABLES.length}`,
      'BEGIN;',
      "SET LOCAL lock_timeout = '10s';",
      '',
    ];

    const tableCounts = {} as Record<DomainTable, number>;
    const normalizedSourceRows = {} as Record<DomainTable, Array<Record<string, unknown>>>;
    const tableChecksums = {} as Record<DomainTable, string>;
    let maxNumericTaskSuffix = 1000;
    let maxSheetsQueueId = 0;

    for (const table of DEPENDENCY_ORDERED_TABLES) {
      const schema = TABLE_SCHEMAS[table];
      const cols = Object.keys(schema);
      const sqliteRows = src.prepare(`SELECT * FROM "${table}"`).all() as Record<string, any>[];
      const fixtureRows = Array.isArray(syntheticData[table]) ? syntheticData[table] : [];
      const rows = (sqliteRows.length === 0 && fixtureRows.length > 0 ? fixtureRows : sqliteRows).map((r) => ({ ...r }));

      if (table === 'users') {
        for (const row of rows) {
          if (options?.failOnNonEmptyEmailErrors !== false) {
            row.email = String(row.email || '').trim().toLowerCase();
          }
          if (row.updated_at === undefined || row.updated_at === null) {
            row.updated_at = row.created_at;
          }
          if (row.is_active === undefined || row.is_active === null) {
            row.is_active = 1;
          }
        }
      }

      checkSourceConflicts(table, rows);

      tableCounts[table] = rows.length;
      const normRows = normalizeTableRowsForParity(table, rows);
      normalizedSourceRows[table] = normRows;
      tableChecksums[table] = crypto.createHash('sha256').update(JSON.stringify(normRows)).digest('hex');

      if (rows.length === 0) {
        lines.push(`-- Table public.${table}: 0 rows`);
        continue;
      }

      lines.push(`-- Table public.${table}: ${rows.length} row(s)`);
      const colListSql = cols.map((c) => `"${c}"`).join(', ');

      for (const row of rows) {
        if (table === 'tasks' && typeof row.id === 'string') {
          const m = row.id.match(/^TSK-(\d+)$/);
          if (m) {
            maxNumericTaskSuffix = Math.max(maxNumericTaskSuffix, parseInt(m[1], 10));
          }
        }
        if (table === 'sheets_sync_queue' && row.id !== undefined && row.id !== null) {
          maxSheetsQueueId = Math.max(maxSheetsQueueId, Number(row.id) || 0);
        }

        const valuesSql = cols.map((c) => toPgLiteral(row[c], schema[c])).join(', ');
        lines.push(`INSERT INTO public.${table} (${colListSql}) VALUES (${valuesSql});`);
      }
      lines.push('');
    }

    const nextTaskStart = maxNumericTaskSuffix + 1;
    lines.push(`SELECT pg_catalog.setval('public.task_id_seq', ${nextTaskStart}, false);`);
    if (maxSheetsQueueId > 0) {
      lines.push(
        `SELECT pg_catalog.setval(pg_catalog.pg_get_serial_sequence('public.sheets_sync_queue', 'id'), ${maxSheetsQueueId}, true);`
      );
    }
    lines.push('COMMIT;');

    const sql = lines.join('\n') + '\n';
    const manifestSha256 = crypto
      .createHash('sha256')
      .update(JSON.stringify({ tableCounts, tableChecksums, maxNumericTaskSuffix, maxSheetsQueueId }))
      .digest('hex');

    return {
      sql,
      tableCounts,
      normalizedSourceRows,
      tableChecksums,
      maxNumericTaskSuffix,
      maxSheetsQueueId,
      manifestSha256,
    };
  } finally {
    src.close();
  }
}

export interface PostgresParityReport {
  exactCountsVerified: boolean;
  contentParityVerified: boolean;
  foreignKeysVerified: boolean;
  sequencesVerified: boolean;
  tableCounts: Record<DomainTable, number>;
  pgTableChecksums: Record<DomainTable, string>;
  taskIdSeqState: { lastValue: number; isCalled: boolean };
  sheetsQueueSeqState: { lastValue: number; isCalled: boolean } | null;
}

export function verifyPostgresMigrationParity(
  dbUrl: string,
  expected: MigrationGenerationResult
): PostgresParityReport {
  const psql = resolvePsqlBin();
  const tableCounts = {} as Record<DomainTable, number>;
  const pgTableChecksums = {} as Record<DomainTable, string>;

  for (const t of DEPENDENCY_ORDERED_TABLES) {
    const rawJson = execFileSync(
      psql,
      [dbUrl, '-t', '-A', '-c', `SELECT COALESCE(json_agg(t), '[]'::json) FROM public.${t} t;`],
      { encoding: 'utf8', maxBuffer: 256 * 1024 * 1024 }
    ).trim();
    const pgRawRows = (rawJson ? JSON.parse(rawJson) : []) as Record<string, any>[];
    const pgNormRows = normalizeTableRowsForParity(t, pgRawRows);

    tableCounts[t] = pgNormRows.length;
    if (pgNormRows.length !== expected.tableCounts[t]) {
      throw new Error(
        `Exact row count parity failed for public.${t}: Postgres=${pgNormRows.length}, Expected=${expected.tableCounts[t]}`
      );
    }

    const pgChecksum = crypto.createHash('sha256').update(JSON.stringify(pgNormRows)).digest('hex');
    pgTableChecksums[t] = pgChecksum;
    if (pgChecksum !== expected.tableChecksums[t]) {
      const expRows = expected.normalizedSourceRows[t];
      for (let i = 0; i < expRows.length; i++) {
        const er = expRows[i];
        const pr = pgNormRows[i];
        for (const col of Object.keys(TABLE_SCHEMAS[t])) {
          if (er[col] !== pr[col]) {
            throw new Error(
              `Content parity mismatch in public.${t} row[${i}] column "${col}": Expected=${JSON.stringify(er[col])}, Postgres=${JSON.stringify(pr[col])}`
            );
          }
        }
      }
      throw new Error(`Content checksum mismatch in public.${t}: Expected=${expected.tableChecksums[t]}, Postgres=${pgChecksum}`);
    }
  }

  // Validate all FK constraints in public schema are validated (convalidated = true)
  const unvalidatedFks = execFileSync(
    psql,
    [
      dbUrl,
      '-t',
      '-A',
      '-c',
      "SELECT COUNT(*) FROM pg_constraint WHERE contype = 'f' AND NOT convalidated AND connamespace = 'public'::regnamespace;",
    ],
    { encoding: 'utf8' }
  ).trim();
  if (parseInt(unvalidatedFks, 10) !== 0) {
    throw new Error(`PostgreSQL reported ${unvalidatedFks} unvalidated foreign key constraint(s) in schema public.`);
  }

  // Validate sequence state for task_id_seq and sheets_sync_queue identity
  const taskSeqOut = execFileSync(
    psql,
    [dbUrl, '-t', '-A', '-F', '|', '-c', 'SELECT last_value, is_called FROM public.task_id_seq;'],
    { encoding: 'utf8' }
  ).trim();
  const [taskLastStr, taskCalledStr] = taskSeqOut.split('|');
  const taskLastValue = parseInt(taskLastStr, 10);
  const taskIsCalled = taskCalledStr === 't' || taskCalledStr === 'true';
  const expectedTaskStart = expected.maxNumericTaskSuffix + 1;
  if (taskLastValue !== expectedTaskStart || taskIsCalled !== false) {
    throw new Error(
      `Sequence parity failed for public.task_id_seq: last_value=${taskLastValue}, is_called=${taskIsCalled}; expected (${expectedTaskStart}, false)`
    );
  }

  let sheetsQueueSeqState: { lastValue: number; isCalled: boolean } | null = null;
  if (expected.maxSheetsQueueId > 0) {
    const queueSeqOut = execFileSync(
      psql,
      [
        dbUrl,
        '-t',
        '-A',
        '-F',
        '|',
        '-c',
        "SELECT s.last_value, s.is_called FROM pg_catalog.pg_get_serial_sequence('public.sheets_sync_queue', 'id') AS seq_name, LATERAL (SELECT last_value, is_called FROM public.sheets_sync_queue_id_seq) s;",
      ],
      { encoding: 'utf8' }
    ).trim();
    const [qLastStr, qCalledStr] = queueSeqOut.split('|');
    const qLastValue = parseInt(qLastStr, 10);
    const qIsCalled = qCalledStr === 't' || qCalledStr === 'true';
    if (qLastValue !== expected.maxSheetsQueueId || qIsCalled !== true) {
      throw new Error(
        `Sequence parity failed for sheets_sync_queue_id_seq: last_value=${qLastValue}, is_called=${qIsCalled}; expected (${expected.maxSheetsQueueId}, true)`
      );
    }
    sheetsQueueSeqState = { lastValue: qLastValue, isCalled: qIsCalled };
  }

  return {
    exactCountsVerified: true,
    contentParityVerified: true,
    foreignKeysVerified: true,
    sequencesVerified: true,
    tableCounts,
    pgTableChecksums,
    taskIdSeqState: { lastValue: taskLastValue, isCalled: taskIsCalled },
    sheetsQueueSeqState,
  };
}

export function applySqliteMigrationToPostgres(
  sqlitePath: string,
  dbUrl: string,
  options?: { syntheticFixturePath?: string; outSqlPath?: string }
): { generation: MigrationGenerationResult; parity: PostgresParityReport } {
  const psql = resolvePsqlBin();
  const generation = buildMigrationSqlFromSqlite(sqlitePath, {
    syntheticFixturePath: options?.syntheticFixturePath,
  });

  // Pre-flight target non-empty check so we fail cleanly before attempting INSERTs
  for (const t of DEPENDENCY_ORDERED_TABLES) {
    const targetCountStr = execFileSync(
      psql,
      [dbUrl, '-t', '-A', '-c', `SELECT COUNT(*) FROM public.${t};`],
      { encoding: 'utf8' }
    ).trim();
    const targetCount = parseInt(targetCountStr, 10);
    if (targetCount > 0) {
      throw new Error(
        `Pre-flight conflict: target table public.${t} already contains ${targetCount} row(s). Refusing to overwrite or skip conflicts silently.`
      );
    }
  }

  const sqlFile = options?.outSqlPath || path.join(os.tmpdir(), `wecare_mig_${Date.now()}_${crypto.randomBytes(4).toString('hex')}.sql`);
  fs.writeFileSync(sqlFile, generation.sql, { mode: 0o600 });
  try {
    execFileSync(psql, [dbUrl, '-v', 'ON_ERROR_STOP=1', '-f', sqlFile], { stdio: 'inherit' });
    const parity = verifyPostgresMigrationParity(dbUrl, generation);
    return { generation, parity };
  } finally {
    if (!options?.outSqlPath) {
      try { fs.unlinkSync(sqlFile); } catch {}
    }
  }
}

function parseArgs(argv: string[]) {
  const opts: Record<string, string | boolean> = {};
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === '--dry-run' || a === '--apply') {
      opts[a.slice(2)] = true;
    } else if (a.startsWith('--') && i + 1 < argv.length) {
      opts[a.slice(2)] = argv[++i];
    }
  }
  return opts;
}

const invokedDirectly =
  typeof process !== 'undefined' &&
  Array.isArray(process.argv) &&
  process.argv[1] &&
  path.basename(process.argv[1]).startsWith('migrate_sqlite_to_pg');

if (invokedDirectly) {
  const opts = parseArgs(process.argv.slice(2));
  const inputPath = String(opts.backup || '');
  if (!inputPath) {
    console.error(
      'Usage: migrate_sqlite_to_pg.ts --backup <sqlite-or-enc-file> [--key-file <file>] [--include-synthetic-fixtures <json>] [--out <sql-file>] [--pg-url <url>] [--dry-run | --apply]'
    );
    process.exit(2);
  }

  let tempSqlite: string | null = null;
  try {
    let sqliteSource = inputPath;
    if (inputPath.endsWith('.enc')) {
      const passphrase =
        process.env.WECARE_BACKUP_KEY ||
        fs.readFileSync(String(opts['key-file'] || '/root/.wecare-pms-backups/.backup.key'), 'utf8').trim();
      tempSqlite = path.join(os.tmpdir(), `wecare_mig_${Date.now()}_${crypto.randomBytes(4).toString('hex')}.sqlite`);
      decryptFileGCM(inputPath, tempSqlite, passphrase);
      sqliteSource = tempSqlite;
    }

    if (opts.apply) {
      const dbUrl = String(opts['pg-url'] || process.env.SUPABASE_STAGING_DB_URL || '');
      if (!dbUrl) {
        throw new Error('SUPABASE_STAGING_DB_URL (or --pg-url) is required when --apply is set.');
      }
      const { generation, parity } = applySqliteMigrationToPostgres(sqliteSource, dbUrl, {
        syntheticFixturePath: opts['include-synthetic-fixtures'] ? String(opts['include-synthetic-fixtures']) : undefined,
        outSqlPath: opts.out ? String(opts.out) : undefined,
      });
      console.log(
        JSON.stringify({
          ok: true,
          mode: 'applied',
          tableCounts: parity.tableCounts,
          exactCountsVerified: parity.exactCountsVerified,
          contentParityVerified: parity.contentParityVerified,
          foreignKeysVerified: parity.foreignKeysVerified,
          sequencesVerified: parity.sequencesVerified,
          taskIdSeqState: parity.taskIdSeqState,
          sheetsQueueSeqState: parity.sheetsQueueSeqState,
          manifestSha256: generation.manifestSha256,
        })
      );
    } else {
      const result = buildMigrationSqlFromSqlite(sqliteSource, {
        syntheticFixturePath: opts['include-synthetic-fixtures'] ? String(opts['include-synthetic-fixtures']) : undefined,
      });
      if (opts.out) {
        fs.writeFileSync(String(opts.out), result.sql, { mode: 0o600 });
      }
      console.log(
        JSON.stringify({
          ok: true,
          mode: 'dry-run',
          tableCounts: result.tableCounts,
          maxNumericTaskSuffix: result.maxNumericTaskSuffix,
          maxSheetsQueueId: result.maxSheetsQueueId,
          manifestSha256: result.manifestSha256,
          sqlBytes: Buffer.byteLength(result.sql, 'utf8'),
        })
      );
    }
  } finally {
    if (tempSqlite) {
      try { fs.unlinkSync(tempSqlite); } catch {}
    }
  }
}
