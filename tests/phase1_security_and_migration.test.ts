/**
 * WeCare PMS — Phase 1 Automated Security, Encryption, Real PG 15 Verification & Rollback Tests
 *
 * Test Suites:
 *   1. Static SQL & Migration Script Audits across 001..004 + TypeScript scripts.
 *   2. Authenticated AES-256-GCM Backup Encryption round-trip & tamper rejection.
 *   3. Offline SQLite -> Postgres Migration SQL generation (no ON CONFLICT DO NOTHING),
 *      source conflict detection, & Postgres -> SQLite rollback (preserving users.is_active
 *      & users.updated_at).
 *   4. Live Local PostgreSQL 15 Integration Suite (runs automatically whenever local PG 15
 *      binaries exist at /usr/lib/postgresql/15/bin, simulating Supabase roles, FORCE RLS,
 *      SECURITY DEFINER triggers, separate TCP role sessions, maintenance freeze, legitimate
 *      & adversarial handover/request workflows, exact content parity, and live rollback).
 *   5. Optional Live Staging PG verification when RUN_LIVE_PG_TESTS=1 & SUPABASE_STAGING_DB_URL set.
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
  loadPassphrase,
  MAX_IN_MEMORY_BACKUP_BYTES,
  resolveDefaultKeyFile,
  verifyEncryptedFileGCM,
} from '../scripts/backup_crypto';
import {
  applySqliteMigrationToPostgres,
  buildMigrationSqlFromSqlite,
  DEPENDENCY_ORDERED_TABLES,
  DomainTable,
  normalizeTableRowsForParity,
} from '../scripts/migrate_sqlite_to_pg';
import {
  exportPgSnapshotViaPsql,
  INTENTIONALLY_EXCLUDED_CLOUD_ONLY_ARTIFACTS,
  writeRollbackSqliteFromSnapshot,
} from '../scripts/rollback_pg_to_sqlite';

const ROOT = process.cwd();
const MIGRATIONS_DIR = path.join(ROOT, 'supabase', 'migrations');
const FIXTURE_PATH = path.join(ROOT, 'tests', 'fixtures', 'handover_sync_synthetic_fixture.json');
const PG15_BIN_DIR = '/usr/lib/postgresql/15/bin';
const HAS_LOCAL_PG15 =
  fs.existsSync(path.join(PG15_BIN_DIR, 'initdb')) &&
  fs.existsSync(path.join(PG15_BIN_DIR, 'pg_ctl')) &&
  fs.existsSync(path.join(PG15_BIN_DIR, 'psql'));

const EXPECTED_24_TABLES = [
  ...DEPENDENCY_ORDERED_TABLES,
  'system_maintenance_state',
  'google_oauth_credentials',
];

function readMigration(name: string): string {
  return fs.readFileSync(path.join(MIGRATIONS_DIR, name), 'utf8');
}

function runPsqlSql(dbUrl: string, sql: string): string {
  const psql = path.join(PG15_BIN_DIR, 'psql');
  return execFileSync(psql, [dbUrl, '-v', 'ON_ERROR_STOP=1', '-t', '-A', '-c', sql], {
    encoding: 'utf8',
    stdio: ['pipe', 'pipe', 'pipe'],
  }).trim();
}

function runPsqlFile(dbUrl: string, filePath: string): string {
  const psql = path.join(PG15_BIN_DIR, 'psql');
  return execFileSync(psql, [dbUrl, '-v', 'ON_ERROR_STOP=1', '-f', filePath], {
    encoding: 'utf8',
    stdio: ['pipe', 'pipe', 'pipe'],
  });
}

function snapshotFromProdReadonly(prodPath: string): Record<DomainTable, Record<string, any>[]> {
  const prodRead = new Database(prodPath, { readonly: true, fileMustExist: true });
  try {
    const snapshot = {} as Record<DomainTable, Record<string, any>[]>;
    for (const t of DEPENDENCY_ORDERED_TABLES) {
      snapshot[t] = prodRead.prepare(`SELECT * FROM "${t}"`).all() as Record<string, any>[];
    }
    return snapshot;
  } finally {
    prodRead.close();
  }
}

test('Phase 1 Static Audit: 001_schema.sql defines all 24 tables + runtime columns + no cross-schema auth FK or public extension DDL', () => {
  const sql001 = readMigration('001_schema.sql');

  assert.doesNotMatch(sql001, /CREATE EXTENSION/i, '001_schema.sql must omit CREATE EXTENSION for Supabase compatibility');

  for (const tbl of EXPECTED_24_TABLES) {
    assert.match(
      sql001,
      new RegExp(`CREATE TABLE IF NOT EXISTS public\\.${tbl}\\b`),
      `001_schema.sql missing table public.${tbl}`
    );
  }

  const requiredRuntimeCols: Array<[string, string]> = [
    ['users', 'team'],
    ['users', 'auth_user_id'],
    ['users', 'is_active'],
    ['users', 'updated_at'],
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

  assert.doesNotMatch(
    sql001,
    /REFERENCES\s+auth\.users/i,
    'public.users.auth_user_id must NOT declare a SQL foreign key to auth.users(id)'
  );
});

test('Phase 1 Static Audit: 002_roles_and_grants.sql enforces least privilege, ownership & worker isolation', () => {
  const sql002 = readMigration('002_roles_and_grants.sql');

  assert.match(sql002, /GRANT wecare_migrator TO CURRENT_USER;/);
  assert.match(sql002, /GRANT USAGE, CREATE ON SCHEMA public TO wecare_migrator;/);

  for (const tbl of EXPECTED_24_TABLES) {
    assert.match(
      sql002,
      new RegExp(`ALTER TABLE public\\.${tbl} OWNER TO wecare_migrator;`),
      `002_roles_and_grants.sql must assign ownership of ${tbl} to wecare_migrator`
    );
  }

  assert.match(sql002, /REVOKE CREATE ON SCHEMA public FROM PUBLIC, anon, authenticated, wecare_app_user, wecare_outbox_worker;/);
  assert.match(sql002, /REVOKE ALL ON ALL TABLES IN SCHEMA public FROM PUBLIC, anon, authenticated, wecare_app_user, wecare_outbox_worker;/);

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

  assert.doesNotMatch(sql002, /GRANT SELECT ON public\.document_handovers TO wecare_outbox_worker/);
  assert.doesNotMatch(sql002, /GRANT SELECT ON public\.users TO wecare_outbox_worker/);
  assert.match(sql002, /GRANT SELECT \(id, name, title, team, is_active\) ON public\.users TO wecare_outbox_worker;/);
  assert.doesNotMatch(sql002, /WITH\s+PASSWORD|ENCRYPTED\s+PASSWORD/i);
});

test('Phase 1 Static Audit: 003_triggers_and_functions.sql uses valid SESSION_USER syntax, fixed search_path, handover/request auth & immutability triggers', () => {
  const sql003 = readMigration('003_triggers_and_functions.sql');
  const sql003NoComments = sql003.replace(/--.*$/gm, '');

  // Must NEVER use invalid qualified pg_catalog.session_user or GUC bypass in executable SQL
  assert.doesNotMatch(sql003NoComments, /pg_catalog\.session_user/i);
  assert.doesNotMatch(sql003NoComments, /wecare\.maintenance_bypass/i);
  assert.match(sql003NoComments, /\bSESSION_USER\s+NOT IN\s+\('wecare_migrator',\s*'postgres'\)/);

  assert.match(sql003NoComments, /BEFORE INSERT OR UPDATE OR DELETE OR TRUNCATE ON public\.%I/);
  for (const tbl of EXPECTED_24_TABLES) {
    assert.match(sql003NoComments, new RegExp(`'${tbl}'`), `Freeze trigger table array missing ${tbl}`);
  }

  // Handover & Request triggers must use SECURITY INVOKER so CURRENT_USER reflects caller role
  assert.match(sql003NoComments, /CREATE OR REPLACE FUNCTION public\.enforce_document_handovers_auth\(\)[\s\S]*?SECURITY INVOKER/);
  assert.match(sql003NoComments, /CREATE OR REPLACE FUNCTION public\.enforce_document_requests_auth\(\)[\s\S]*?SECURITY INVOKER/);

  const secDefBlocks = sql003NoComments.split(/SECURITY DEFINER/g);
  assert.ok(secDefBlocks.length >= 13, 'Expected at least 13 SECURITY DEFINER functions');
  for (let i = 1; i < secDefBlocks.length; i++) {
    const headerSlice = secDefBlocks[i].slice(0, 120);
    assert.match(
      headerSlice,
      /SET search_path = pg_catalog, public/,
      `SECURITY DEFINER function #${i} missing SET search_path = pg_catalog, public`
    );
  }

  for (const trg of [
    'trg_auth_document_handovers',
    'trg_auth_document_requests',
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

test('Phase 1 Static Audit: 004_rls_policies.sql enables/FORCES RLS on all 24 tables and uses valid CURRENT_USER syntax', () => {
  const sql004 = readMigration('004_rls_policies.sql');

  assert.doesNotMatch(sql004, /pg_catalog\.current_user/i);
  assert.match(sql004, /CURRENT_USER = ''wecare_migrator''/);
  assert.match(sql004, /ALTER TABLE public\.%I ENABLE ROW LEVEL SECURITY;/);
  assert.match(sql004, /ALTER TABLE public\.%I FORCE ROW LEVEL SECURITY;/);

  for (const tbl of EXPECTED_24_TABLES) {
    assert.match(sql004, new RegExp(`'${tbl}'`), `004_rls_policies.sql table array missing ${tbl}`);
  }

  assert.match(sql004, /CREATE POLICY handovers_insert_auth[\s\S]*?Counseling Team/);
  const insertPolicyMatch = sql004.match(/CREATE POLICY handovers_insert_auth[\s\S]*?;/);
  assert.ok(insertPolicyMatch, 'Missing handovers_insert_auth policy block');
  assert.doesNotMatch(
    insertPolicyMatch[0],
    /is_admission_manager/i,
    'handovers_insert_auth in 004_rls_policies.sql must require Counseling Team and match 003_triggers_and_functions.sql'
  );
  assert.match(sql004, /CREATE POLICY doc_requests_insert_auth[\s\S]*?Admission Team/);
  assert.match(sql004, /CREATE POLICY users_admin_insert[\s\S]*?is_admission_manager\(\)/);
  assert.match(sql004, /CREATE POLICY oauth_creds_worker_all ON public\.google_oauth_credentials[\s\S]*?TO wecare_outbox_worker/);
});

test('Phase 1 Static Audit: migration & rollback scripts omit ON CONFLICT DO NOTHING and preserve users.is_active & users.updated_at', () => {
  const migScript = fs.readFileSync(path.join(ROOT, 'scripts', 'migrate_sqlite_to_pg.ts'), 'utf8');
  const migCodeOnly = migScript.replace(/\/\*[\s\S]*?\*\//g, '').replace(/\/\/.*$/gm, '');
  const rbScript = fs.readFileSync(path.join(ROOT, 'scripts', 'rollback_pg_to_sqlite.ts'), 'utf8');

  assert.doesNotMatch(migCodeOnly, /ON CONFLICT DO NOTHING/i, 'migrate_sqlite_to_pg.ts must NOT emit ON CONFLICT DO NOTHING');
  assert.match(rbScript, /is_active INTEGER NOT NULL DEFAULT 1/);
  assert.match(rbScript, /updated_at TEXT/);
  assert.ok(INTENTIONALLY_EXCLUDED_CLOUD_ONLY_ARTIFACTS.includes('public.users.auth_user_id'));
  assert.ok(INTENTIONALLY_EXCLUDED_CLOUD_ONLY_ARTIFACTS.includes('public.system_maintenance_state'));
  assert.ok(INTENTIONALLY_EXCLUDED_CLOUD_ONLY_ARTIFACTS.includes('public.google_oauth_credentials'));
});

test('Phase 1 Authenticated Encryption (AES-256-GCM): roundtrip, tamper rejection & wrong-key rejection', () => {
  const passphrase = 'test-strong-passphrase-for-gcm-unit-check-32chars!';
  const payload = Buffer.from('SQLite format 3\0synthetic-test-payload-' + crypto.randomBytes(64).toString('hex'));

  const encrypted = encryptBufferGCM(payload, passphrase);
  const decrypted = decryptBufferGCM(encrypted, passphrase);
  assert.equal(Buffer.compare(decrypted.plaintext, payload), 0);
  assert.equal(decrypted.sizeBytes, payload.length);

  assert.throws(() => decryptBufferGCM(encrypted, 'wrong-passphrase-must-fail-123456'));

  const tamperedCipher = Buffer.from(encrypted);
  tamperedCipher[tamperedCipher.length - 5] ^= 0xff;
  assert.throws(() => decryptBufferGCM(tamperedCipher, passphrase));

  const tamperedHeader = Buffer.from(encrypted);
  tamperedHeader[65] ^= 0x01;
  assert.throws(() => decryptBufferGCM(tamperedHeader, passphrase));

  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'wecare_gcm_test_'));
  const origKeyEnv = process.env.WECARE_BACKUP_KEY;
  const origKeyFileEnv = process.env.WECARE_BACKUP_KEY_FILE;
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

    // P1-FIX-02 Positive & Negative Key-Path Resolution Tests
    assert.ok(MAX_IN_MEMORY_BACKUP_BYTES === 256 * 1024 * 1024);
    const keyFileA = path.join(tmpDir, '.key-a');
    const keyFileB = path.join(tmpDir, '.key-b');
    fs.writeFileSync(keyFileA, 'key-file-a-passphrase-123456\n', { mode: 0o600 });
    fs.writeFileSync(keyFileB, 'key-file-b-passphrase-123456\n', { mode: 0o600 });

    delete process.env.WECARE_BACKUP_KEY;
    process.env.WECARE_BACKUP_KEY_FILE = keyFileA;
    assert.equal(resolveDefaultKeyFile(), keyFileA);
    assert.equal(loadPassphrase(), 'key-file-a-passphrase-123456');

    process.env.WECARE_BACKUP_KEY = 'env-passphrase-override-123456';
    assert.equal(loadPassphrase(), 'env-passphrase-override-123456');
    // Explicit --key-file argument overrides env default cleanly
    assert.equal(loadPassphrase(keyFileB), 'key-file-b-passphrase-123456');

    // Negative: non-existent or directory --key-file fails cleanly
    assert.throws(() => loadPassphrase(path.join(tmpDir, 'missing.key')), /does not exist/i);
    assert.throws(() => loadPassphrase(tmpDir), /not a regular file/i);
    delete process.env.WECARE_BACKUP_KEY;
    process.env.WECARE_BACKUP_KEY_FILE = path.join(tmpDir, 'nonexistent-default.key');
    assert.throws(() => loadPassphrase(), /Missing passphrase/i);

    // P1-FIX-02 Positive & Negative Memory-Safety Size Limit Tests
    assert.throws(
      () => encryptBufferGCM(payload, passphrase, 16),
      /exceeds in-memory safety limit/i
    );
    assert.throws(
      () => encryptFileGCM(rawFile, encFile, passphrase, 16),
      /exceeds in-memory safety limit/i
    );
    assert.throws(
      () => verifyEncryptedFileGCM(encFile, passphrase, 16),
      /exceeds in-memory safety limit/i
    );
    assert.throws(
      () => decryptFileGCM(encFile, decFile, passphrase, 16),
      /exceeds in-memory safety limit/i
    );
    assert.throws(
      () => decryptBufferGCM(encrypted, passphrase, 16),
      /exceeds in-memory safety limit/i
    );
    // Exact limit boundary succeeds cleanly
    const boundaryInfo = verifyEncryptedFileGCM(encFile, passphrase, payload.length);
    assert.equal(boundaryInfo.valid, true);
  } finally {
    if (origKeyEnv === undefined) delete process.env.WECARE_BACKUP_KEY;
    else process.env.WECARE_BACKUP_KEY = origKeyEnv;
    if (origKeyFileEnv === undefined) delete process.env.WECARE_BACKUP_KEY_FILE;
    else process.env.WECARE_BACKUP_KEY_FILE = origKeyFileEnv;
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test('Phase 1 Offline Migration SQL Generator, Conflict Failure & Rollback Round-Trip (Isolated Copy)', () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'wecare_mig_test_'));
  try {
    const prodPath = path.join(ROOT, 'data', 'consultancy_pms.sqlite');
    const isolatedSrc = path.join(tmpDir, 'isolated_src.sqlite');
    const snapshot = snapshotFromProdReadonly(prodPath);

    writeRollbackSqliteFromSnapshot(snapshot, isolatedSrc);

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
    assert.doesNotMatch(gen.sql, /ON CONFLICT DO NOTHING/i);
    assert.match(gen.sql, /SELECT pg_catalog\.setval\('public\.task_id_seq', 1001, false\);/);
    assert.match(gen.sql, /pg_get_serial_sequence\('public\.sheets_sync_queue', 'id'\), 6, true/);

    // Verify duplicate email conflict fails loudly in pre-flight
    const dupDb = new Database(isolatedSrc);
    try {
      dupDb
        .prepare(
          "INSERT INTO users (id, name, email, role, title, avatar, team, is_active, created_at, updated_at) VALUES ('USR-DUP', 'Dup', ?, 'Consultant', 'Staff', 'a', 'Admission Team', 1, '2026-12-01T00:00:00.000Z', '2026-12-01T00:00:00.000Z')"
        )
        .run(snapshot.users[0].email.toUpperCase());
    } finally {
      dupDb.close();
    }
    assert.throws(() => buildMigrationSqlFromSqlite(isolatedSrc), /duplicate normalized email/i);

    // Rollback preserves users.is_active = 0 and custom users.updated_at
    const fixtures = JSON.parse(fs.readFileSync(FIXTURE_PATH, 'utf8'));
    const simulatedPgSnapshot = {
      ...snapshot,
      users: [
        ...snapshot.users,
        {
          id: 'USR-NEW-PG-01',
          name: 'Pg Inactive Hire',
          email: 'newhire.pg@wecare.test',
          role: 'Consultant',
          title: 'Counseling Specialist',
          avatar: 'https://example.com/a.png',
          phone: null,
          team: 'Counseling Team',
          is_active: false,
          created_at: '2026-12-01T12:00:00.000Z',
          updated_at: '2026-12-02T03:04:05.000Z',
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

    const rbDb = new Database(rollbackPath);
    try {
      const inactiveUser = rbDb
        .prepare("SELECT is_active, updated_at FROM users WHERE id = 'USR-NEW-PG-01'")
        .get() as { is_active: number; updated_at: string };
      assert.equal(inactiveUser.is_active, 0);
      assert.equal(inactiveUser.updated_at, '2026-12-02T03:04:05.000Z');
      assert.throws(
        () => rbDb.prepare("UPDATE handover_events SET details = 'tampered' WHERE id = 'EVT-SYNTH-0001'").run(),
        /append-only/i
      );
      assert.throws(
        () => rbDb.prepare("DELETE FROM document_handovers WHERE id = 'HND-2026-0001'").run(),
        /cannot be deleted/i
      );
    } finally {
      rbDb.close();
    }
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test(
  'Phase 1 Live Local PostgreSQL 15 Verification (001-004, SECURITY DEFINER under FORCE RLS, Handover/Request Auth, Maintenance Freeze, Parity & Live Rollback)',
  {
    skip: HAS_LOCAL_PG15 ? false : 'Local PostgreSQL 15 binaries not found at /usr/lib/postgresql/15/bin',
  },
  () => {
    const tmpBase = fs.mkdtempSync(path.join(os.tmpdir(), 'wecare_pg15_test_'));
    const dataDir = path.join(tmpBase, 'pgdata');
    const sockDir = path.join(tmpBase, 'sock');
    const port = 55439;
    fs.mkdirSync(dataDir, { mode: 0o700 });
    fs.mkdirSync(sockDir, { mode: 0o777 });
    fs.chownSync(tmpBase, 65534, 65534); // nobody:nogroup for postgres daemon
    fs.chownSync(dataDir, 65534, 65534);
    fs.chownSync(sockDir, 65534, 65534);

    const initdb = path.join(PG15_BIN_DIR, 'initdb');
    const pgCtl = path.join(PG15_BIN_DIR, 'pg_ctl');
    const pgSuperUrl = `postgresql://pgsuper@127.0.0.1:${port}/postgres`;
    const postgresUrl = `postgresql://postgres:pgpass@127.0.0.1:${port}/postgres`;
    const appUserUrl = `postgresql://wecare_app_user:apppass@127.0.0.1:${port}/postgres`;
    const workerUrl = `postgresql://wecare_outbox_worker:workpass@127.0.0.1:${port}/postgres`;
    const authenticatorUrl = `postgresql://authenticator:authpass@127.0.0.1:${port}/postgres`;

    try {
      execFileSync('su', [
        '-s',
        '/bin/sh',
        'nobody',
        '-c',
        `${initdb} -D ${dataDir} --username=pgsuper --auth=trust --encoding=UTF8 --locale=C >/dev/null`,
      ]);
      execFileSync('su', [
        '-s',
        '/bin/sh',
        'nobody',
        '-c',
        `${pgCtl} -D ${dataDir} -l ${tmpBase}/pg.log -o "-k ${sockDir} -p ${port} -h 127.0.0.1" start >/dev/null`,
      ]);

      // Simulate Supabase Managed Postgres role topology (`postgres` is NOSUPERUSER CREATEROLE CREATEDB BYPASSRLS)
      runPsqlSql(
        pgSuperUrl,
        `
        CREATE ROLE postgres LOGIN NOSUPERUSER CREATEDB CREATEROLE BYPASSRLS PASSWORD 'pgpass';
        CREATE ROLE authenticator LOGIN NOINHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE PASSWORD 'authpass';
        CREATE ROLE anon NOLOGIN NOINHERIT;
        CREATE ROLE authenticated NOLOGIN NOINHERIT;
        CREATE ROLE service_role NOLOGIN NOINHERIT BYPASSRLS;
        GRANT anon, authenticated, service_role TO postgres WITH ADMIN OPTION;
        GRANT anon, authenticated TO authenticator;
        CREATE SCHEMA IF NOT EXISTS extensions;
        CREATE PUBLICATION supabase_realtime;
        ALTER PUBLICATION supabase_realtime OWNER TO postgres;
        ALTER SCHEMA public OWNER TO postgres;
        `
      );

      // 1. Apply 001..004 cleanly as Supabase-style non-superuser postgres
      for (const mig of [
        '001_schema.sql',
        '002_roles_and_grants.sql',
        '003_triggers_and_functions.sql',
        '004_rls_policies.sql',
      ]) {
        runPsqlFile(postgresUrl, path.join(MIGRATIONS_DIR, mig));
      }

      runPsqlSql(
        postgresUrl,
        "ALTER ROLE wecare_app_user WITH PASSWORD 'apppass'; ALTER ROLE wecare_outbox_worker WITH PASSWORD 'workpass';"
      );

      // 2. Apply SQLite -> Postgres Migration using real prod snapshot + synthetic fixtures, verify exact parity
      const prodSnapshot = snapshotFromProdReadonly(path.join(ROOT, 'data', 'consultancy_pms.sqlite'));
      const isolatedSrc = path.join(tmpBase, 'isolated_src.sqlite');
      writeRollbackSqliteFromSnapshot(prodSnapshot, isolatedSrc);
      const { generation, parity } = applySqliteMigrationToPostgres(isolatedSrc, postgresUrl, {
        syntheticFixturePath: FIXTURE_PATH,
      });

      assert.equal(parity.exactCountsVerified, true);
      assert.equal(parity.contentParityVerified, true);
      assert.equal(parity.foreignKeysVerified, true);
      assert.equal(parity.sequencesVerified, true);
      assert.deepEqual(parity.taskIdSeqState, { lastValue: 1001, isCalled: false });
      assert.deepEqual(parity.sheetsQueueSeqState, { lastValue: 6, isCalled: true });
      assert.equal(parity.tableCounts.document_handovers, 2);

      // Conflict detection: re-applying against non-empty target MUST abort cleanly
      assert.throws(
        () => applySqliteMigrationToPostgres(isolatedSrc, postgresUrl, { syntheticFixturePath: FIXTURE_PATH }),
        /already contains/i
      );

      // 3. Execute scripts/verify_schema_security.sql (wrapped in ROLLBACK)
      runPsqlFile(postgresUrl, path.join(ROOT, 'scripts', 'verify_schema_security.sql'));

      // 4. Bind Auth UUIDs + execute real separate-TCP role, workflow trigger & freeze checks
      runPsqlSql(
        postgresUrl,
        `
        UPDATE public.users SET auth_user_id = '11111111-1111-4111-8111-111111111111'::uuid WHERE id = 'USR-ADMIN';
        UPDATE public.users SET auth_user_id = '22222222-2222-4222-8222-222222222222'::uuid WHERE id = 'USR-CONSULTANT-1';
        UPDATE public.users SET auth_user_id = '33333333-3333-4333-8333-333333333333'::uuid WHERE id = 'USR-CONSULTANT-2';
        UPDATE public.users SET auth_user_id = '44444444-4444-4444-8444-444444444444'::uuid WHERE id = 'USR-CONSULTANT-3';
        UPDATE public.users SET auth_user_id = '55555555-5555-4555-8555-555555555555'::uuid WHERE id = 'USR-CNS-02';
        `
      );

      // Real TCP session as wecare_app_user WITHOUT SET LOCAL ROLE has zero table privileges
      assert.throws(() => runPsqlSql(appUserUrl, 'SELECT COUNT(*) FROM public.users;'), /permission denied/i);

      // Real TCP session as wecare_outbox_worker: column-scoped reads/updates only; zero PII/status access
      assert.equal(Number(runPsqlSql(workerUrl, 'SELECT COUNT(*) FROM public.sheets_sync_queue;')), 6);
      assert.throws(() => runPsqlSql(workerUrl, 'SELECT email FROM public.users LIMIT 1;'), /permission denied/i);
      assert.throws(() => runPsqlSql(workerUrl, 'SELECT COUNT(*) FROM public.student_applications;'), /permission denied/i);
      assert.throws(() => runPsqlSql(workerUrl, 'SELECT documents_json FROM public.document_handovers LIMIT 1;'), /permission denied/i);
      assert.throws(() => runPsqlSql(workerUrl, "UPDATE public.document_handovers SET status = 'Accepted' WHERE id = 'HND-2026-0002';"), /permission denied/i);
      runPsqlSql(workerUrl, "UPDATE public.document_handovers SET last_sync_error = NULL WHERE id = 'HND-2026-0002';");

      // P1-FIX-01 & P1-FIX-01b (Option A): Negative & Positive Handover Authorization Matrix
      // Negative 1: Admission_Manager in Admission Team (USR-ADMIN) CANNOT initiate a handover as counselor
      assert.throws(
        () =>
          runPsqlSql(
            appUserUrl,
            `
            BEGIN;
            SET LOCAL ROLE authenticated;
            SELECT set_config('request.jwt.claim.sub', '11111111-1111-4111-8111-111111111111', TRUE);
            INSERT INTO public.document_handovers (
              id, version, student_id, counselor_id, counselor_name,
              receiving_employee_id, receiving_employee_name, handover_date, handover_time,
              total_documents, documents_json
            ) VALUES (
              'HND-NEG-ADM', 1, 'STU-2027-001', 'USR-ADMIN', 'Samiul Alam',
              'USR-CONSULTANT-1', 'Min-Ji Park', '2026-12-02', '09:00',
              1, '[{"id":"d1","documentName":"Passport","status":"Pending","deliveryBatch":1}]'::jsonb
            );
            COMMIT;
            `
          ),
        /row-level security policy|Counseling Team/i
      );

      // Negative 2: Option A (P1-FIX-01b) - Other Counseling Team peer (USR-CONSULTANT-3) CANNOT submit follow-up on HND-2026-0002 (USR-CNS-02)
      const peerFollowUpOut = runPsqlSql(
        appUserUrl,
        `
        BEGIN;
        SET LOCAL ROLE authenticated;
        SELECT set_config('request.jwt.claim.sub', '44444444-4444-4444-8444-444444444444', TRUE);
        WITH upd AS (
          UPDATE public.document_handovers
          SET version = 3, status = 'Follow-up Delivered'
          WHERE id = 'HND-2026-0002'
          RETURNING id
        )
        SELECT 'UPDATED_COUNT=' || COUNT(*) FROM upd;
        COMMIT;
        `
      );
      assert.match(peerFollowUpOut, /UPDATED_COUNT=0/);

      // Negative 3: Option A (P1-FIX-01b) - Other Counseling Team peer (USR-CONSULTANT-3) CANNOT update REQ-2026-0002 to In Verification
      const peerReqOut = runPsqlSql(
        appUserUrl,
        `
        BEGIN;
        SET LOCAL ROLE authenticated;
        SELECT set_config('request.jwt.claim.sub', '44444444-4444-4444-8444-444444444444', TRUE);
        WITH upd AS (
          UPDATE public.document_requests
          SET status = 'In Verification', updated_at = '2026-12-02T00:30:00.000Z'
          WHERE id = 'REQ-2026-0002'
          RETURNING id
        )
        SELECT 'UPDATED_COUNT=' || COUNT(*) FROM upd;
        COMMIT;
        `
      );
      assert.match(peerReqOut, /UPDATED_COUNT=0/);

      // Negative 4: Admission_Manager (USR-ADMIN) CANNOT submit follow-up delivery on another counselor's handover (HND-2026-0002)
      assert.throws(
        () =>
          runPsqlSql(
            appUserUrl,
            `
            BEGIN;
            SET LOCAL ROLE authenticated;
            SELECT set_config('request.jwt.claim.sub', '11111111-1111-4111-8111-111111111111', TRUE);
            UPDATE public.document_handovers
            SET version = 3,
                status = 'Follow-up Delivered',
                counselor_sheet_sync_status = 'Pending',
                receiver_sheet_sync_status = 'Pending',
                master_sheet_sync_status = 'Pending'
            WHERE id = 'HND-2026-0002';
            COMMIT;
            `
          ),
        /Invalid handover verification status transition/i
      );

      // Negative 5: Admission_Manager (USR-ADMIN) CANNOT transition REQ-2026-0002 via counselor follow-up (In Verification)
      assert.throws(
        () =>
          runPsqlSql(
            appUserUrl,
            `
            BEGIN;
            SET LOCAL ROLE authenticated;
            SELECT set_config('request.jwt.claim.sub', '11111111-1111-4111-8111-111111111111', TRUE);
            UPDATE public.document_requests
            SET status = 'In Verification', updated_at = '2026-12-02T00:45:00.000Z'
            WHERE id = 'REQ-2026-0002';
            COMMIT;
            `
          ),
        /Follow-up Delivered|Follow-up|not match|Invalid|Only Admission receiver|verify request completion/i
      );

      // Positive + Negative 6: Dual-hatted Admission_Manager in Counseling Team (USR-ADM-CNS) initiates handover,
      // cannot self-acknowledge, and CAN submit follow-up after receiver disputes (verifying P1-FIX-01 resolves deadlock!)
      runPsqlSql(
        postgresUrl,
        `
        INSERT INTO public.users (id, auth_user_id, name, email, role, title, avatar, team, is_active, created_at, updated_at)
        VALUES ('USR-ADM-CNS', '66666666-6666-4666-8666-666666666666'::uuid, 'Lead Counselor Admin', 'lead.cns.admin@wecare.test', 'Admission_Manager', 'Counseling Lead', 'a', 'Counseling Team', TRUE, '2026-12-02T00:00:00.000Z', '2026-12-02T00:00:00.000Z');
        `
      );

      // Dual-hatted Admission_Manager in Counseling Team CAN initiate handover
      runPsqlSql(
        appUserUrl,
        `
        BEGIN;
        SET LOCAL ROLE authenticated;
        SELECT set_config('request.jwt.claim.sub', '66666666-6666-4666-8666-666666666666', TRUE);
        INSERT INTO public.document_handovers (
          id, version, student_id, counselor_id, counselor_name,
          receiving_employee_id, receiving_employee_name, handover_date, handover_time,
          status, total_documents, documents_json, follow_up_deliveries_json,
          counselor_sheet_sync_status, receiver_sheet_sync_status, master_sheet_sync_status,
          created_at, updated_at
        ) VALUES (
          public.next_handover_id(2026), 1, 'STU-2027-001', 'USR-ADM-CNS', 'Lead Counselor Admin',
          'USR-CONSULTANT-1', 'Min-Ji Park', '2026-12-02', '09:30',
          'Pending Receipt', 1,
          '[{"id":"DOC-ADM-1","documentName":"Signed Agreement","status":"Pending","deliveryBatch":1}]'::jsonb,
          '[]'::jsonb,
          'Pending', 'Pending', 'Pending',
          '2026-12-02T00:30:00.000Z', '2026-12-02T00:30:00.000Z'
        );
        COMMIT;
        `
      );

      // Negative: Dual-hatted Admission_Manager CANNOT self-acknowledge own handover
      assert.throws(
        () =>
          runPsqlSql(
            appUserUrl,
            `
            BEGIN;
            SET LOCAL ROLE authenticated;
            SELECT set_config('request.jwt.claim.sub', '66666666-6666-4666-8666-666666666666', TRUE);
            UPDATE public.document_handovers
            SET version = 2,
                status = 'Accepted',
                last_acknowledged_by_id = 'USR-ADM-CNS',
                last_acknowledged_at = '2026-12-02T00:35:00.000Z',
                counselor_sheet_sync_status = 'Pending',
                receiver_sheet_sync_status = 'Pending',
                master_sheet_sync_status = 'Pending',
                documents_json = '[{"id":"DOC-ADM-1","documentName":"Signed Agreement","status":"Received","deliveryBatch":1}]'::jsonb
            WHERE counselor_id = 'USR-ADM-CNS';
            COMMIT;
            `
          ),
        /Counselor can only transition|cannot acknowledge or verify/i
      );

      // Receiver disputes -> Dual-hatted Admission_Manager submits follow-up -> Admission_Manager overseer (USR-ADMIN) verifies & accepts
      runPsqlSql(
        appUserUrl,
        `
        BEGIN;
        SET LOCAL ROLE authenticated;
        SELECT set_config('request.jwt.claim.sub', '22222222-2222-4222-8222-222222222222', TRUE);
        UPDATE public.document_handovers
        SET version = 2,
            status = 'Disputed',
            updated_at = '2026-12-02T00:40:00.000Z',
            last_acknowledged_by_id = 'USR-CONSULTANT-1',
            last_acknowledged_by_name = 'Min-Ji Park',
            last_acknowledged_at = '2026-12-02T00:40:00.000Z',
            acknowledgement_type = 'Dispute',
            dispute_reason = 'Missing signature page',
            counselor_sheet_sync_status = 'Pending',
            receiver_sheet_sync_status = 'Pending',
            master_sheet_sync_status = 'Pending',
            documents_json = '[{"id":"DOC-ADM-1","documentName":"Signed Agreement","status":"Incorrect","deliveryBatch":1}]'::jsonb
        WHERE counselor_id = 'USR-ADM-CNS';
        COMMIT;
        `
      );

      // Positive (P1-FIX-01 deadlock resolved): USR-ADM-CNS submits follow-up batch on own handover!
      runPsqlSql(
        appUserUrl,
        `
        BEGIN;
        SET LOCAL ROLE authenticated;
        SELECT set_config('request.jwt.claim.sub', '66666666-6666-4666-8666-666666666666', TRUE);
        UPDATE public.document_handovers
        SET version = 3,
            status = 'Follow-up Delivered',
            updated_at = '2026-12-02T00:50:00.000Z',
            counselor_sheet_sync_status = 'Pending',
            receiver_sheet_sync_status = 'Pending',
            master_sheet_sync_status = 'Pending',
            documents_json = '[{"id":"DOC-ADM-1","documentName":"Signed Agreement","status":"Pending","deliveryBatch":2}]'::jsonb,
            follow_up_deliveries_json = '[{"batchNumber":2,"deliveredById":"USR-ADM-CNS","status":"Pending Verification","documentsDelivered":["DOC-ADM-1"],"deliveredAt":"2026-12-02T00:50:00.000Z"}]'::jsonb
        WHERE counselor_id = 'USR-ADM-CNS';
        COMMIT;
        `
      );

      // Positive (P1-FIX-01 overseer): Admission_Manager in Admission Team (USR-ADMIN) CAN verify another counselor's handover
      runPsqlSql(
        appUserUrl,
        `
        BEGIN;
        SET LOCAL ROLE authenticated;
        SELECT set_config('request.jwt.claim.sub', '11111111-1111-4111-8111-111111111111', TRUE);
        UPDATE public.document_handovers
        SET version = 4,
            status = 'Accepted',
            updated_at = '2026-12-02T00:55:00.000Z',
            last_acknowledged_by_id = 'USR-ADMIN',
            last_acknowledged_by_name = 'Samiul Alam',
            last_acknowledged_at = '2026-12-02T00:55:00.000Z',
            acknowledgement_type = 'Full',
            counselor_sheet_sync_status = 'Pending',
            receiver_sheet_sync_status = 'Pending',
            master_sheet_sync_status = 'Pending',
            documents_json = '[{"id":"DOC-ADM-1","documentName":"Signed Agreement","status":"Received","deliveryBatch":2}]'::jsonb,
            follow_up_deliveries_json = '[{"batchNumber":2,"deliveredById":"USR-ADM-CNS","status":"Verified","documentsDelivered":["DOC-ADM-1"],"deliveredAt":"2026-12-02T00:50:00.000Z"}]'::jsonb
        WHERE counselor_id = 'USR-ADM-CNS';
        COMMIT;
        `
      );

      // Legitimate Counselor Follow-up (USR-CNS-02) -> Admission Receiver Acceptance (USR-CONSULTANT-2) -> Request Completed
      runPsqlSql(
        appUserUrl,
        `
        BEGIN;
        SET LOCAL ROLE authenticated;
        SELECT set_config('request.jwt.claim.sub', '55555555-5555-4555-8555-555555555555', TRUE);
        UPDATE public.document_handovers
        SET version = 3,
            status = 'Follow-up Delivered',
            updated_at = '2026-12-02T01:00:00.000Z',
            counselor_sheet_sync_status = 'Pending',
            receiver_sheet_sync_status = 'Pending',
            master_sheet_sync_status = 'Pending',
            documents_json = '[
              {"id":"DOC-1","documentName":"Synthetic Bank Balance Certificate","documentType":"Financial","quantity":1,"pageCount":1,"format":"Original","conditionRemarks":"Synthetic bank test artifact","status":"Received","verifiedAt":"2026-11-29T15:05:00.000Z","verifiedById":"USR-CONSULTANT-2","verifiedByName":"Hannah Lee","deliveryBatch":1,"verificationNotes":"Acceptable"},
              {"id":"DOC-2","documentName":"Synthetic Family Certificate Translation","documentType":"Legal","quantity":1,"pageCount":3,"format":"Notarized","conditionRemarks":"Re-notarized copy delivered","status":"Pending","deliveryBatch":2}
            ]'::jsonb,
            follow_up_deliveries_json = '[
              {"batchNumber":2,"deliveredById":"USR-CNS-02","status":"Pending Verification","documentsDelivered":["DOC-2"],"deliveredAt":"2026-12-02T01:00:00.000Z"}
            ]'::jsonb
        WHERE id = 'HND-2026-0002';
        UPDATE public.document_requests
        SET status = 'In Verification', updated_at = '2026-12-02T01:00:00.000Z'
        WHERE id = 'REQ-2026-0002';
        COMMIT;
        `
      );

      runPsqlSql(
        appUserUrl,
        `
        BEGIN;
        SET LOCAL ROLE authenticated;
        SELECT set_config('request.jwt.claim.sub', '33333333-3333-4333-8333-333333333333', TRUE);
        UPDATE public.document_handovers
        SET version = 4,
            status = 'Accepted',
            updated_at = '2026-12-02T02:00:00.000Z',
            last_acknowledged_at = '2026-12-02T02:00:00.000Z',
            last_acknowledged_by_id = 'USR-CONSULTANT-2',
            last_acknowledged_by_name = 'Hannah Lee',
            acknowledgement_type = 'Full',
            counselor_sheet_sync_status = 'Pending',
            receiver_sheet_sync_status = 'Pending',
            master_sheet_sync_status = 'Pending',
            documents_json = '[
              {"id":"DOC-1","documentName":"Synthetic Bank Balance Certificate","documentType":"Financial","quantity":1,"pageCount":1,"format":"Original","conditionRemarks":"Synthetic bank test artifact","status":"Received","verifiedAt":"2026-11-29T15:05:00.000Z","verifiedById":"USR-CONSULTANT-2","verifiedByName":"Hannah Lee","deliveryBatch":1,"verificationNotes":"Acceptable"},
              {"id":"DOC-2","documentName":"Synthetic Family Certificate Translation","documentType":"Legal","quantity":1,"pageCount":3,"format":"Notarized","conditionRemarks":"Re-notarized copy delivered","status":"Received","verifiedAt":"2026-12-02T02:00:00.000Z","verifiedById":"USR-CONSULTANT-2","verifiedByName":"Hannah Lee","deliveryBatch":2,"verificationNotes":"Verified cleanly"}
            ]'::jsonb,
            follow_up_deliveries_json = '[
              {"batchNumber":2,"deliveredById":"USR-CNS-02","status":"Verified","documentsDelivered":["DOC-2"],"deliveredAt":"2026-12-02T01:00:00.000Z"}
            ]'::jsonb
        WHERE id = 'HND-2026-0002';
        UPDATE public.document_requests
        SET status = 'Completed',
            completed_at = '2026-12-02T02:00:00.000Z',
            updated_at = '2026-12-02T02:00:00.000Z'
        WHERE id = 'REQ-2026-0002';
        COMMIT;
        `
      );

      // Cloud writes: inactive employee with distinct updated_at + multi-assignee tasks from next_task_id()
      runPsqlSql(
        appUserUrl,
        `
        BEGIN;
        SET LOCAL ROLE authenticated;
        SELECT set_config('request.jwt.claim.sub', '11111111-1111-4111-8111-111111111111', TRUE);
        INSERT INTO public.users (id, name, email, role, title, avatar, team, is_active, created_at, updated_at)
        VALUES ('USR-CLOUD-01', 'Cloud Hire', 'cloud.hire@wecare.test', 'Consultant', 'Specialist', 'a', 'Counseling Team', FALSE, '2026-12-02T00:00:00.000Z', '2026-12-02T03:04:05.000Z');
        INSERT INTO public.tasks (id, title, task_date, deadline, assigned_to_id, assigned_by_id, team)
        VALUES
          (public.next_task_id(), 'Cloud Multi Task', '2026-12-02', '2026-12-05', 'USR-CONSULTANT-1', 'USR-ADMIN', 'Admission Team'),
          (public.next_task_id(), 'Cloud Multi Task', '2026-12-02', '2026-12-05', 'USR-CNS-02', 'USR-ADMIN', 'Counseling Team');
        COMMIT;
        `
      );

      // Verify rollback refuses unfrozen DB
      assert.throws(() => exportPgSnapshotViaPsql(postgresUrl, false), /read_only is FALSE/i);

      // 5. Activate Maintenance Freeze and test EVERY bypass vector on real separate TCP logins!
      runPsqlSql(
        postgresUrl,
        "UPDATE public.system_maintenance_state SET read_only = TRUE, reason = 'Phase 1 freeze verification', updated_by = 'postgres' WHERE id = 1;"
      );

      // Spoofing GUC wecare.maintenance_bypass CANNOT bypass freeze for wecare_app_user
      assert.throws(
        () =>
          runPsqlSql(
            appUserUrl,
            `
            BEGIN;
            SET LOCAL ROLE authenticated;
            SELECT set_config('request.jwt.claim.sub', '11111111-1111-4111-8111-111111111111', TRUE);
            SELECT set_config('wecare.maintenance_bypass', 'true', TRUE);
            INSERT INTO public.tasks (id, title, task_date, deadline, assigned_to_id, assigned_by_id)
            VALUES ('TSK-SPOOF-1', 'Should Fail', '2026-12-02', '2026-12-03', 'USR-ADMIN', 'USR-ADMIN');
            COMMIT;
            `
          ),
        /DB_READ_ONLY maintenance freeze is active/i
      );

      // Sequence RPCs blocked during freeze
      assert.throws(
        () =>
          runPsqlSql(
            appUserUrl,
            `BEGIN; SET LOCAL ROLE authenticated; SELECT set_config('request.jwt.claim.sub', '11111111-1111-4111-8111-111111111111', TRUE); SELECT public.next_task_id(); COMMIT;`
          ),
        /DB_READ_ONLY maintenance freeze is active/i
      );
      assert.throws(
        () =>
          runPsqlSql(
            appUserUrl,
            `BEGIN; SET LOCAL ROLE authenticated; SELECT set_config('request.jwt.claim.sub', '11111111-1111-4111-8111-111111111111', TRUE); SELECT public.next_handover_id(2026); COMMIT;`
          ),
        /DB_READ_ONLY maintenance freeze is active/i
      );

      // PostgREST authenticator login blocked during freeze
      assert.throws(
        () =>
          runPsqlSql(
            authenticatorUrl,
            `BEGIN; SET LOCAL ROLE authenticated; SELECT set_config('request.jwt.claim.sub', '11111111-1111-4111-8111-111111111111', TRUE); UPDATE public.users SET title = 'X' WHERE id = 'USR-ADMIN'; COMMIT;`
          ),
        /DB_READ_ONLY maintenance freeze is active/i
      );

      // Worker blocked during freeze
      assert.throws(
        () => runPsqlSql(workerUrl, "UPDATE public.sheets_sync_queue SET status = 'synced' WHERE id = 1;"),
        /DB_READ_ONLY maintenance freeze is active/i
      );

      // Privilege escalation attempts (`SET SESSION AUTHORIZATION` / `TRUNCATE` / `DISABLE TRIGGER`) blocked
      assert.throws(() => runPsqlSql(appUserUrl, 'SET SESSION AUTHORIZATION postgres;'), /permission denied/i);
      assert.throws(
        () => runPsqlSql(appUserUrl, 'BEGIN; SET LOCAL ROLE authenticated; TRUNCATE public.notifications; COMMIT;'),
        /DB_READ_ONLY maintenance freeze is active|permission denied/i
      );
      assert.throws(
        () =>
          runPsqlSql(
            appUserUrl,
            'BEGIN; SET LOCAL ROLE authenticated; ALTER TABLE public.tasks DISABLE TRIGGER trg_freeze_tasks; COMMIT;'
          ),
        /must be owner of table/i
      );

      // 6. Export frozen PG snapshot -> SQLite and prove 100% lossless roundtrip
      const liveSnapshot = exportPgSnapshotViaPsql(postgresUrl, false);
      const liveRollbackSqlite = path.join(tmpBase, 'live_rollback.sqlite');
      const rb = writeRollbackSqliteFromSnapshot(liveSnapshot, liveRollbackSqlite);

      assert.equal(rb.integrity, 'ok');
      assert.equal(rb.fkViolationCount, 0);
      assert.equal(rb.rowCounts.users, 22);
      assert.equal(rb.rowCounts.document_handovers, 3);
      assert.equal(rb.rowCounts.tasks, 16);

      const rbDb = new Database(liveRollbackSqlite);
      try {
        const cloudUser = rbDb
          .prepare("SELECT id, is_active, updated_at FROM users WHERE id = 'USR-CLOUD-01'")
          .get() as { id: string; is_active: number; updated_at: string };
        assert.equal(cloudUser.is_active, 0);
        assert.equal(cloudUser.updated_at, '2026-12-02T03:04:05.000Z');

        const acceptedHandover = rbDb
          .prepare("SELECT version, status FROM document_handovers WHERE id = 'HND-2026-0002'")
          .get() as { version: number; status: string };
        assert.equal(acceptedHandover.version, 4);
        assert.equal(acceptedHandover.status, 'Accepted');

        const completedReq = rbDb
          .prepare("SELECT status, completed_at FROM document_requests WHERE id = 'REQ-2026-0002'")
          .get() as { status: string; completed_at: string };
        assert.equal(completedReq.status, 'Completed');
        assert.equal(completedReq.completed_at, '2026-12-02T02:00:00.000Z');
      } finally {
        rbDb.close();
      }

      // Re-migrating the rolled-back SQLite produces exact canonical parity with live PG state!
      const reGen = buildMigrationSqlFromSqlite(liveRollbackSqlite);
      assert.equal(reGen.maxNumericTaskSuffix, 1002);
      for (const tbl of DEPENDENCY_ORDERED_TABLES) {
        const expectedNorm = reGen.normalizedSourceRows[tbl];
        const livePgNorm = normalizeTableRowsForParity(tbl, liveSnapshot[tbl]);
        assert.deepEqual(expectedNorm, livePgNorm, `Roundtrip PG -> SQLite -> PG canonical mismatch on ${tbl}`);
      }
      assert.ok(generation.manifestSha256);
    } finally {
      try {
        execFileSync('su', [
          '-s',
          '/bin/sh',
          'nobody',
          '-c',
          `${pgCtl} -D ${dataDir} stop -m immediate >/dev/null 2>&1 || true`,
        ]);
      } catch {}
      fs.rmSync(tmpBase, { recursive: true, force: true });
    }
  }
);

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
