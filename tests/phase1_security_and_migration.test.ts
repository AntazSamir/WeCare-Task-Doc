/**
 * WeCare PMS — Phase 1 Automated Security, Encryption, Schema Parity & Rollback Tests
 *
 * Offline-runnable checks (NO live Postgres required, ZERO production DB mutations):
 *   1. Static SQL Security & Parity Audit across 001..004 migrations (24 tables,
 *      all runtime-migrated columns, FORCE RLS, session_user freeze, triggers,
 *      fixed search_path, least-privilege grants, zero hardcoded secrets).
 *   2. Authenticated AES-256-GCM Backup Encryption round-trip & bit-tamper detection.
 *   3. Synthetic handover/sync fixture validation + SQLite -> Postgres SQL generation
 *      + Postgres -> SQLite lossless rollback round-trip & integrity verification
 *      (executed solely against an isolated temp copy, NEVER touching prod DB).
 *
 * Live Staging Postgres check (runs ONLY when SUPABASE_STAGING_DB_URL &
 * RUN_LIVE_PG_TESTS=1 are explicitly provided after Staging review approval).
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { execFileSync } from 'node:child_process';
import Database from 'better-sqlite3';

import {
  decryptBufferGCM,
  decryptFileGCM,
  encryptBufferGCM,
  encryptFileGCM,
  verifyEncryptedFileGCM,
} from '../scripts/backup_crypto';
import {
  buildMigrationSqlFromSqlite,
  DEPENDENCY_ORDERED_TABLES,
  DomainTable,
} from '../scripts/migrate_sqlite_to_pg';
import { writeRollbackSqliteFromSnapshot } from '../scripts/rollback_pg_to_sqlite';

const ROOT = process.cwd();
const MIGRATIONS_DIR = path.join(ROOT, 'supabase', 'migrations');
const FIXTURE_PATH = path.join(ROOT, 'tests', 'fixtures', 'handover_sync_synthetic_fixture.json');

const EXPECTED_24_TABLES = [
  ...DEPENDENCY_ORDERED_TABLES,
  'system_maintenance_state',
  'google_oauth_credentials',
];

function readMigration(name: string): string {
  return fs.readFileSync(path.join(MIGRATIONS_DIR, name), 'utf8');
}

test('Phase 1 Static Audit: 001_schema.sql defines all 24 tables + runtime columns + no cross-schema auth FK', () => {
  const sql001 = readMigration('001_schema.sql');

  for (const tbl of EXPECTED_24_TABLES) {
    assert.match(
      sql001,
      new RegExp(`CREATE TABLE IF NOT EXISTS public\\.${tbl}\\b`),
      `001_schema.sql missing table public.${tbl}`
    );
  }

  // Runtime-migrated SQLite columns discovered in Phase 0 must be present
  const requiredRuntimeCols: Array<[string, string]> = [
    ['users', 'team'],
    ['users', 'auth_user_id'],
    ['universities', 'verification_status'],
    ['universities', 'last_verified_at'],
    ['universities', 'verified_by'],
    ['admission_intakes', 'document_deadline'],
    ['admission_intakes', 'visa_submission_deadline'],
    ['admission_intakes', 'classes_start_date'],
    ['student_applications', 'program_id'],
    ['student_applications', 'program_name'],
    ['tasks', 'team'],
    ['document_handovers', 'request_id'],
  ];

  for (const [tbl, col] of requiredRuntimeCols) {
    const tableBlockMatch = sql001.match(
      new RegExp(`CREATE TABLE IF NOT EXISTS public\\.${tbl} \\(([\\s\\S]*?)\\n\\);`)
    );
    assert.ok(tableBlockMatch, `Could not isolate DDL block for public.${tbl}`);
    assert.match(tableBlockMatch[1], new RegExp(`\\b${col}\\b`), `Missing runtime column ${tbl}.${col}`);
  }

  // Ensure NO rigid cross-schema SQL FK from public.users.auth_user_id to auth.users
  assert.doesNotMatch(
    sql001,
    /REFERENCES\s+auth\.users/i,
    'public.users.auth_user_id must NOT declare a SQL foreign key to auth.users(id)'
  );
});

test('Phase 1 Static Audit: 002_roles_and_grants.sql enforces least privilege, ownership & worker isolation', () => {
  const sql002 = readMigration('002_roles_and_grants.sql');

  // Every table owned by wecare_migrator
  for (const tbl of EXPECTED_24_TABLES) {
    assert.match(
      sql002,
      new RegExp(`ALTER TABLE public\\.${tbl} OWNER TO wecare_migrator;`),
      `002_roles_and_grants.sql must assign ownership of ${tbl} to wecare_migrator`
    );
  }

  // No direct privileges to anon or PUBLIC; schema CREATE revoked
  assert.match(sql002, /REVOKE CREATE ON SCHEMA public FROM PUBLIC, anon, authenticated, wecare_app_user, wecare_outbox_worker;/);
  assert.match(sql002, /REVOKE ALL ON ALL TABLES IN SCHEMA public FROM PUBLIC, anon, authenticated, wecare_app_user, wecare_outbox_worker;/);

  // Worker must NOT be granted access to PII / task / audit / event / request tables
  const forbiddenWorkerTables = [
    'student_applications',
    'intake_student_applications',
    'tasks',
    'audit_logs',
    'handover_events',
    'document_requests',
    'universities',
    'intake_projects',
  ];
  for (const tbl of forbiddenWorkerTables) {
    assert.doesNotMatch(
      sql002,
      new RegExp(`ON public\\.${tbl} TO wecare_outbox_worker`),
      `wecare_outbox_worker must NOT have any grant on ${tbl}`
    );
  }

  // Worker read on document_handovers & users must be column-restricted (no documents_json, email, phone)
  assert.doesNotMatch(sql002, /GRANT SELECT ON public\.document_handovers TO wecare_outbox_worker/);
  assert.doesNotMatch(sql002, /GRANT SELECT ON public\.users TO wecare_outbox_worker/);
  assert.match(sql002, /GRANT SELECT \(id, name, title, team, is_active\) ON public\.users TO wecare_outbox_worker;/);

  // No hardcoded role passwords in SQL
  assert.doesNotMatch(sql002, /WITH\s+PASSWORD|ENCRYPTED\s+PASSWORD/i);
});

test('Phase 1 Static Audit: 003_triggers_and_functions.sql uses session_user freeze, fixed search_path & immutability triggers', () => {
  const sql003 = readMigration('003_triggers_and_functions.sql');

  // Must NEVER use user-settable GUC maintenance bypass
  assert.doesNotMatch(sql003, /wecare\.maintenance_bypass/i);

  // Must check pg_catalog.session_user, not current_user, for freeze bypass
  assert.match(sql003, /pg_catalog\.session_user\s+NOT IN\s+\('wecare_migrator',\s*'postgres'\)/);

  // Every table is covered by BEFORE INSERT OR UPDATE OR DELETE OR TRUNCATE freeze trigger
  assert.match(sql003, /BEFORE INSERT OR UPDATE OR DELETE OR TRUNCATE ON public\.%I/);
  for (const tbl of EXPECTED_24_TABLES) {
    assert.match(sql003, new RegExp(`'${tbl}'`), `Freeze trigger table array missing ${tbl}`);
  }

  // Every SECURITY DEFINER function must have fixed `SET search_path = pg_catalog, public`
  const sql003NoComments = sql003.replace(/--.*$/gm, '');
  const secDefBlocks = sql003NoComments.split(/SECURITY DEFINER/g);
  assert.ok(secDefBlocks.length >= 11, 'Expected at least 11 SECURITY DEFINER functions');
  for (let i = 1; i < secDefBlocks.length; i++) {
    const headerSlice = secDefBlocks[i].slice(0, 120);
    assert.match(
      headerSlice,
      /SET search_path = pg_catalog, public/,
      `SECURITY DEFINER function #${i} missing SET search_path = pg_catalog, public`
    );
  }

  // Append-only / delete-protection triggers preserved + audit_logs hardened
  for (const trg of [
    'prevent_handover_events_update',
    'prevent_handover_events_delete',
    'prevent_document_handovers_delete',
    'prevent_document_requests_delete',
    'prevent_audit_logs_update',
    'prevent_audit_logs_delete',
  ]) {
    assert.match(sql003, new RegExp(`CREATE TRIGGER ${trg}\\b`), `Missing trigger ${trg}`);
  }
});

test('Phase 1 Static Audit: 004_rls_policies.sql enables and FORCES RLS on all 24 tables', () => {
  const sql004 = readMigration('004_rls_policies.sql');

  assert.match(sql004, /ALTER TABLE public\.%I ENABLE ROW LEVEL SECURITY;/);
  assert.match(sql004, /ALTER TABLE public\.%I FORCE ROW LEVEL SECURITY;/);

  for (const tbl of EXPECTED_24_TABLES) {
    assert.match(sql004, new RegExp(`'${tbl}'`), `004_rls_policies.sql table array missing ${tbl}`);
  }

  // Anti-escalation & team separation rules
  assert.match(sql004, /CREATE POLICY handovers_insert_auth[\s\S]*?Counseling Team/);
  assert.match(sql004, /CREATE POLICY doc_requests_insert_auth[\s\S]*?Admission Team/);
  assert.match(sql004, /CREATE POLICY users_admin_insert[\s\S]*?is_admission_manager\(\)/);
  assert.match(sql004, /CREATE POLICY oauth_creds_worker_all ON public\.google_oauth_credentials[\s\S]*?TO wecare_outbox_worker/);
});

test('Phase 1 Authenticated Encryption (AES-256-GCM): roundtrip, tamper rejection & wrong-key rejection', () => {
  const passphrase = 'test-strong-passphrase-for-gcm-unit-check-32chars!';
  const payload = Buffer.from('SQLite format 3\0synthetic-test-payload-' + crypto.randomBytes(64).toString('hex'));

  const encrypted = encryptBufferGCM(payload, passphrase);
  const decrypted = decryptBufferGCM(encrypted, passphrase);
  assert.equal(Buffer.compare(decrypted.plaintext, payload), 0);
  assert.equal(decrypted.sizeBytes, payload.length);

  // Wrong passphrase fails
  assert.throws(() => decryptBufferGCM(encrypted, 'wrong-passphrase-must-fail-123456'));

  // Flip a byte in ciphertext -> GCM authentication tag rejects
  const tamperedCipher = Buffer.from(encrypted);
  tamperedCipher[tamperedCipher.length - 5] ^= 0xff;
  assert.throws(() => decryptBufferGCM(tamperedCipher, passphrase));

  // Flip a byte in plaintext SHA-256 header (part of AAD) -> GCM authentication rejects
  const tamperedHeader = Buffer.from(encrypted);
  tamperedHeader[65] ^= 0x01;
  assert.throws(() => decryptBufferGCM(tamperedHeader, passphrase));

  // File-level verify check
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'wecare_gcm_test_'));
  try {
    const rawFile = path.join(tmpDir, 'sample.sqlite');
    const encFile = path.join(tmpDir, 'sample.sqlite.enc');
    const decFile = path.join(tmpDir, 'restored.sqlite');
    fs.writeFileSync(rawFile, payload);
    const encInfo = encryptFileGCM(rawFile, encFile, passphrase);
    const verifyInfo = verifyEncryptedFileGCM(encFile, passphrase);
    const decInfo = decryptFileGCM(encFile, decFile, passphrase);
    assert.equal(verifyInfo.valid, true);
    assert.equal(verifyInfo.sha256Hex, encInfo.sha256Hex);
    assert.equal(decInfo.sha256Hex, encInfo.sha256Hex);
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test('Phase 1 Migration SQL Generator & Rollback Round-Trip with Synthetic Handover/Outbox Fixtures (Isolated Copy)', () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'wecare_mig_test_'));
  try {
    // 1. Copy production SQLite via SQLite backup API into isolated temp DB (never mutating prod!)
    const prodPath = path.join(ROOT, 'data', 'consultancy_pms.sqlite');
    const isolatedSrc = path.join(tmpDir, 'isolated_src.sqlite');
    const srcRo = new Database(prodPath, { readonly: true, fileMustExist: true });
    // Synchronous copy via backup isn't exposed sync, so create empty schema+copy or read WAL-aware snapshot using serialize/file+wal
    srcRo.close();

    // Build isolated DB from Phase 0 snapshot safely via read-only query extraction
    const prodRead = new Database(prodPath, { readonly: true, fileMustExist: true });
    const snapshot = {} as Record<DomainTable, Record<string, any>[]>;
    for (const t of DEPENDENCY_ORDERED_TABLES) {
      snapshot[t] = prodRead.prepare(`SELECT * FROM "${t}"`).all() as Record<string, any>[];
    }
    prodRead.close();

    // Write isolated source DB from read-only snapshot
    writeRollbackSqliteFromSnapshot(snapshot, isolatedSrc);

    // 2. Generate Postgres Migration SQL including synthetic fixtures for empty tables
    const gen = buildMigrationSqlFromSqlite(isolatedSrc, {
      syntheticFixturePath: FIXTURE_PATH,
    });

    assert.equal(gen.tableCounts.users, 20);
    assert.equal(gen.tableCounts.universities, 5);
    assert.equal(gen.tableCounts.tasks, 14);
    assert.equal(gen.tableCounts.document_handovers, 2);
    assert.equal(gen.tableCounts.handover_events, 4);
    assert.equal(gen.tableCounts.document_requests, 3);
    assert.equal(gen.tableCounts.sheets_sync_queue, 6);
    assert.equal(gen.tableCounts.google_sheet_tab_rows, 3);
    assert.match(gen.sql, /INSERT INTO public\.document_handovers/);
    assert.match(gen.sql, /SELECT pg_catalog\.setval\('public\.task_id_seq', 1001, false\);/);
    assert.match(gen.sql, /pg_get_serial_sequence\('public\.sheets_sync_queue', 'id'\), 6, true/);

    // 3. Simulate Postgres production writes (new employee, multi-assignee tasks, synthetic handovers)
    //    and test lossless Postgres -> SQLite rollback verification!
    const fixtures = JSON.parse(fs.readFileSync(FIXTURE_PATH, 'utf8'));
    const simulatedPgSnapshot = {
      ...snapshot,
      users: [
        ...snapshot.users,
        {
          id: 'USR-NEW-PG-01',
          name: 'Pg New Hire',
          email: 'newhire.pg@wecare.test',
          role: 'Consultant',
          title: 'Counseling Specialist',
          avatar: 'https://example.com/a.png',
          phone: null,
          team: 'Counseling Team',
          created_at: '2026-12-01T12:00:00.000Z',
        },
      ],
      tasks: [
        ...snapshot.tasks,
        {
          id: 'TSK-1001',
          title: 'Multi-Assignee Cloud Task A',
          description: 'Assigned during cloud operation',
          category: 'Work',
          priority: 'High',
          task_date: '2026-12-02',
          deadline: '2026-12-04',
          scheduled_time: '10:00',
          status: 'Pending',
          created_at: '2026-12-01T12:00:00.000Z',
          completed_at: null,
          notes: '',
          last_updated: '2026-12-01T12:00:00.000Z',
          sync_state: 'synced',
          sheet_row_number: null,
          project_id: 'PRJ-SNU-2027S',
          student_id: 'STU-2027-001',
          university_id: 'UNI-SNU',
          assigned_to_id: 'USR-CONSULTANT-1',
          assigned_by_id: 'USR-ADMIN',
          subtasks_json: [{ id: 's1', title: 'Check passport', completed: false }],
          team: 'Admission Team',
        },
        {
          id: 'TSK-1002',
          title: 'Multi-Assignee Cloud Task A',
          description: 'Assigned during cloud operation',
          category: 'Work',
          priority: 'High',
          task_date: '2026-12-02',
          deadline: '2026-12-04',
          scheduled_time: '10:00',
          status: 'Pending',
          created_at: '2026-12-01T12:00:00.000Z',
          completed_at: null,
          notes: '',
          last_updated: '2026-12-01T12:00:00.000Z',
          sync_state: 'synced',
          sheet_row_number: null,
          project_id: 'PRJ-SNU-2027S',
          student_id: 'STU-2027-001',
          university_id: 'UNI-SNU',
          assigned_to_id: 'USR-NEW-PG-01',
          assigned_by_id: 'USR-ADMIN',
          subtasks_json: [{ id: 's1', title: 'Check passport', completed: false }],
          team: 'Counseling Team',
        },
      ],
      handover_sequences: fixtures.handover_sequences,
      handover_request_sequences: fixtures.handover_request_sequences,
      document_handovers: fixtures.document_handovers,
      handover_events: fixtures.handover_events,
      document_requests: fixtures.document_requests,
      sheets_sync_queue: fixtures.sheets_sync_queue,
      google_sheet_tab_rows: fixtures.google_sheet_tab_rows,
    } as Record<DomainTable, Record<string, any>[]>;

    const rollbackPath = path.join(tmpDir, 'rollback_restored.sqlite');
    const rbRes = writeRollbackSqliteFromSnapshot(simulatedPgSnapshot, rollbackPath);
    assert.equal(rbRes.integrity, 'ok');
    assert.equal(rbRes.fkViolationCount, 0);
    assert.equal(rbRes.rowCounts.users, 21);
    assert.equal(rbRes.rowCounts.tasks, 16);
    assert.equal(rbRes.rowCounts.document_handovers, 2);

    // Verify triggers are active on rolled-back SQLite copy (immutability preserved!)
    const rbDb = new Database(rollbackPath);
    try {
      assert.throws(
        () => rbDb.prepare("UPDATE handover_events SET details = 'tampered' WHERE id = 'EVT-SYNTH-0001'").run(),
        /append-only/i
      );
      assert.throws(
        () => rbDb.prepare("DELETE FROM document_handovers WHERE id = 'HND-2026-0001'").run(),
        /cannot be deleted/i
      );
      const seqRow = rbDb
        .prepare("SELECT seq FROM sqlite_sequence WHERE name = 'sheets_sync_queue'")
        .get() as { seq: number };
      assert.equal(seqRow.seq, 6);
    } finally {
      rbDb.close();
    }
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test(
  'Live Staging Postgres Security Verification (runs only when RUN_LIVE_PG_TESTS=1 & SUPABASE_STAGING_DB_URL set)',
  {
    skip:
      process.env.RUN_LIVE_PG_TESTS === '1' && process.env.SUPABASE_STAGING_DB_URL
        ? false
        : 'Skipped offline until user approves Staging execution and provides SUPABASE_STAGING_DB_URL',
  },
  () => {
    const dbUrl = process.env.SUPABASE_STAGING_DB_URL!;
    const verifySql = path.join(ROOT, 'scripts', 'verify_schema_security.sql');
    execFileSync('psql', [dbUrl, '-v', 'ON_ERROR_STOP=1', '-f', verifySql], { stdio: 'inherit' });
  }
);
