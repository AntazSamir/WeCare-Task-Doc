# WeCare PMS — Phase 2 Supabase Staging Plan, Application Migration Strategy & Auth Cutover

**Target Budget:** **$0/month** (Cloudflare Pages Free + Render Free + Supabase Free)  
**Precondition:** **STOP GATE — Do not provision Staging, execute remote SQL, migrate data, or modify working SQLite/application files until the user explicitly approves Phase 2 execution.**

---

## 1. $0/month Free-Tier Architecture & Constraint Analysis

| Layer | Provider & Plan ($0/mo) | Hard Limits & Behavior | Architectural Mitigation in WeCare PMS |
|---|---|---|---|
| **Frontend SPA** | **Cloudflare Pages Free** | Unlimited bandwidth, 500 builds/month, static hosting only, global edge CDN. | Include `public/_redirects` (`/* /index.html 200`) for deep routes (`/calendar`, `/students`, `/document-handover`, `/projects`, `/universities`, `/settings`). Configure `VITE_API_BASE_URL`, `VITE_SUPABASE_URL`, `VITE_SUPABASE_ANON_KEY`. |
| **Backend API & Outbox Trigger** | **Render Free Web Service** | **512 MB RAM**, **spins down after 15 minutes of inactivity** (30–60s cold start), **no persistent local disk** (ephemeral filesystem wipes on deploy/restart), IPv4 outbound only. | 1) Connect to Postgres via **Supabase IPv4 Pooler** (`aws-0-<region>.pooler.supabase.com`), never IPv6 Direct host. 2) Store all state + encrypted Google OAuth refresh tokens (`google_oauth_credentials`) in Postgres, never local disk/heap. 3) Trigger `processSheetsOutbox()` inline on handover/request writes + on boot recovery instead of relying solely on continuous polling while asleep. 4) Use `backup_crypto.ts` RAM guard (<256 MB). |
| **Database, Auth & Realtime** | **Supabase Free** | **500 MB PostgreSQL storage**, **50,000 MAU**, **200 concurrent Realtime connections**, **2 GB Realtime/API egress**, **auto-pauses after 7 consecutive days of inactivity** (manual click or API wake-up). | Current SQLite data is <1 MB PG size (<0.2% of 500 MB quota); monitor `pg_database_size` monthly. Replace raw Render SSE with **Supabase Realtime Postgres Changes** (or short-lived authenticated SSE) so connections survive Render spin-down cleanly. Keep automated external encrypted backups off Supabase Free. |
| **Encrypted Backups** | **Operator Workstation / GitHub Private Workflow / Free 10 GB Object Tier** | No free unlimited server disk on Render Free. | Run `pg_dump` -> `scripts/backup_crypto.ts` (`WCBK02` AES-256-GCM) locally or via scheduled GitHub Actions encrypted artifact / private encrypted vault; verify restore on Staging before Production. |

---

## 2. Phase 2 Staging Execution Plan (12 Gates)

> **Status of All 12 Steps:** **`Requires user approval`** -> then **`Requires Supabase Cloud validation`** once Staging credentials are set locally.

### Step 1: Provision Isolated Staging Supabase Project
- Create a dedicated Supabase Free organization/project named `wecare-pms-staging` (nearest region to team/Render, e.g., `ap-southeast-1` Singapore or `ap-northeast-2` Seoul).
- **Important:** Keep Staging completely separate from any future Production project. Never connect Staging tests to Production keys.
- In Supabase Dashboard -> Project Settings -> Database, record:
  - **Session Pooler URI** (port `5432`, IPv4 compatible, for DDL/migrations `001`–`004` and `migrate_sqlite_to_pg.ts` / `rollback_pg_to_sqlite.ts`)
  - **Transaction Pooler URI** (port `6543`, IPv4 compatible, for Express `wecare_app_user` runtime pool)
  - Project Ref, `SUPABASE_URL`, `SUPABASE_ANON_KEY`, `SUPABASE_SERVICE_ROLE_KEY` (server-side Admin API only).

### Step 2: Configure Local Staging Environment (No Secrets in Chat)
- Create `.env.staging.local` (ignored by VCS; never committed, never pasted in chat).
- Populate template keys listed in **Section 5**.
- Set `ALLOW_SYNTHETIC_STAGING_FIXTURES=true` ONLY for Staging.

### Step 3: Provision Custom DB Roles, Passwords & Apply Approved Phase 1 SQL (`001`–`004`)
- Confirm **`P1-FIX-01`**, **`P1-FIX-01b` (Option A)**, and **`P1-FIX-02`** (already implemented and locally tested in Phase 1 files) are present before deploying SQL.
- As `postgres` via Session Pooler (`5432`):
  1. Run `001_schema.sql`
  2. Run `002_roles_and_grants.sql`
  3. Set strong passwords on `wecare_migrator`, `wecare_app_user`, and `wecare_outbox_worker` (and grant `LOGIN` to `wecare_migrator` if running pooler migrations, or run DDL as `postgres` -> `SET ROLE wecare_migrator`).
  4. Verify `GRANT wecare_migrator TO postgres` if Supabase managed `postgres` is non-superuser so `ALTER TABLE ... OWNER TO wecare_migrator` succeeds.
  5. Run `003_triggers_and_functions.sql` and `004_rls_policies.sql`.
  6. **Verify `supabase_realtime` publication membership**: inspect `pg_publication_tables` for `tasks`, `notifications`, `document_handovers`; if `003` logged `NOTICE: Skipping ALTER PUBLICATION`, add those 3 tables in **Supabase Dashboard -> Database -> Replication** (or SQL Editor as `postgres`).

### Step 4: Encrypted SQLite Snapshot + Synthetic Fixture -> Staging Migration
- Do **not** snapshot the live WAL directly while writes occur: use a consistent backup copy (server stopped or SQLite online backup API -> `PRAGMA wal_checkpoint(TRUNCATE)` -> `PRAGMA integrity_check` -> `PRAGMA foreign_key_check`), verify original `data/consultancy_pms.sqlite` SHA-256 unchanged, and encrypt with `scripts/backup_crypto.ts` (uses `P1-FIX-02` portable key-path & 256 MB memory guard).
- Decrypt the isolated snapshot copy into `/tmp/staging_source.sqlite`.
- Dry-run `migrate_sqlite_to_pg.ts` (with `--synthetic-fixture tests/fixtures/handover_sync_synthetic_fixture.json` appended for handover/queue tables) and inspect generated SQL.
- Execute `--apply` into Staging Postgres via `wecare_migrator` transaction and assert **exact 24-table row count + SHA-256 content parity**.

### Step 5: Execute Security Verification Matrix & Automated Live Tests on Staging
- Run `psql` verification with `scripts/verify_schema_security.sql`.
- Run `RUN_LIVE_PG_TESTS=1` against `tests/phase1_security_and_migration.test.ts` (activating Test #12).
- Explicitly prove on Staging Supabase:
  - `anon` cannot `SELECT`/`INSERT`/`UPDATE`/`DELETE` any of the 24 tables.
  - `Admission_Manager` reads/manages allowed tables without deleting `audit_logs` or `handover_events`, cannot initiate handovers when assigned to `Admission Team`, and cannot submit follow-ups on another counselor's handover.
  - `Admission Team` consultant sees only own students/tasks/notifications/handovers; blocked from other consultants' students, `audit_logs`, `google_oauth_credentials`, `sheets_sync_queue`.
  - `Counseling Team` consultant can create handovers; under **Option A (`P1-FIX-01b`)**, **only the original assigned counselor** can submit follow-up deliveries (neither peer counselors nor managers can hijack follow-up), and no actor can self-acknowledge (`counselor_id != receiving_employee_id`). (Phase 3 will align `server/handoverService.ts:1277` to match Option A.)
  - `wecare_outbox_worker` can poll/update `sheets_sync_queue` + `document_handovers` sync columns ONLY and fails `PERMISSION DENIED` on `student_applications`, `users.email`, `documents_json`, `google_oauth_credentials`.

### Step 6: Validate Non-Bypassable `DB_READ_ONLY` Maintenance Freeze on Staging
- Toggle `system_maintenance_state.is_read_only = TRUE` via `wecare_migrator`.
- Attempt writes through **all 5 paths**:
  1. Direct SQL as `wecare_app_user` -> `SET LOCAL ROLE authenticated` (all tables + `next_task_id()` / `next_handover_id()` / `next_request_id()`) -> must fail with `MAINTENANCE_FREEZE`.
  2. Supabase PostgREST REST/JS client with authenticated JWT -> must fail with `MAINTENANCE_FREEZE`.
  3. `wecare_outbox_worker` attempting queue/sync status update -> must fail with `MAINTENANCE_FREEZE`.
  4. `TRUNCATE` attempted by non-migrator -> must fail (`permission denied` + trigger).
  5. Bypass attempt via `SET SESSION` / custom GUC (`SET wecare.maintenance_bypass = ...`) -> must fail (`SESSION_USER` check ignores user GUCs).
- Toggle `is_read_only = FALSE` via `wecare_migrator` and verify normal writes resume.

### Step 7: Validate Supabase Auth Provisioning & `auth_user_id` Linking (Staging)
- In Staging Supabase Dashboard -> Authentication -> Providers / Settings:
  - Disable public signups (`Allow new users to sign up = OFF` / `ENABLE_SIGNUP = false`).
  - Configure allowed Site URL & Redirect URLs (`http://localhost:3000`, Staging Cloudflare Pages URL).
- Run dry-run Staging Admin API script (`supabase.auth.admin.createUser` / `inviteUserByEmail`) for the 20 synthetic/staging user emails (`email_confirm: false` or staging test mailboxes) and bind `public.users.auth_user_id = authUser.id`.
- Test sign-in -> JWT claims -> `SET LOCAL ROLE authenticated; SELECT set_config('request.jwt.claim.sub', '<uuid>', TRUE);` -> confirm `current_pms_user_id()` resolves the exact `USR-...` ID and inactive users (`is_active = FALSE`) fail RLS cleanly.

### Step 8: Validate Realtime & Notification Delivery Without Render Sticky Sessions
- Subscribe via `@supabase/supabase-js` authenticated client to `postgres_changes` on `public.tasks`, `public.notifications`, and `public.document_handovers`.
- Confirm RLS filters Realtime events so Consultant A **never** receives Consultant B's private `notifications` or `tasks`.
- Measure reconnection behavior after simulated Express/Render cold-start sleep.

### Step 9: Validate Google Sheets OAuth 2.0 Offline Refresh Token & Outbox Recovery
- Configure Google Cloud OAuth 2.0 Web Client with Staging callback URI (`access_type=offline`, `prompt=consent`, scope `https://www.googleapis.com/auth/spreadsheets` + `drive.file` or readonly spreadsheet metadata).
- Store encrypted `refresh_token_enc` + `access_token_enc` inside `public.google_oauth_credentials` using AES-256-GCM server key (`WECARE_OAUTH_ENCRYPTION_KEY`, `key_version = 1`).
- Simulate Render restart (zero in-memory token), insert synthetic `Pending` queue rows, trigger outbox sweep, and verify server decrypts refresh token, mints fresh access token, updates Google Sheet test workbook, and updates `document_handovers` sync status as `wecare_outbox_worker`.
- Test key rotation (`key_version = 2`) and graceful handling when user revokes access in Google Account (`revoked_at` flagged, UI prompts re-consent without crashing worker).

### Step 10: Execute Live PostgreSQL -> SQLite Rollback Drill on Staging
- Create new Staging records in Postgres (e.g., new employee with `is_active = false`, multi-assignee task, handover batch, follow-up event, updated sequence).
- Run `scripts/rollback_pg_to_sqlite.ts` exporting to `/tmp/staging_rollback.sqlite`.
- Verify on `/tmp/staging_rollback.sqlite`:
  - `PRAGMA integrity_check = ok` and `PRAGMA foreign_key_check` empty.
  - All 22 tables, 24 indexes, 4 SQLite immutability triggers exist.
  - All newly added Staging changes + `users.is_active`/`updated_at` + exact row counts/checksums match Staging Postgres.

### Step 11: Disaster Recovery (Full Wipe -> Restore -> GoTrue Recreation) Drill
- Export logical dump of Staging `public` schema/data -> encrypt via `scripts/backup_crypto.ts`.
- Spin up a clean local PG 15 / second Staging database, decrypt dump, restore schema/roles/data via `wecare_migrator`/`postgres`.
- Simulate complete Auth loss: recreate Staging Auth users via Supabase Admin API, relink `public.users.auth_user_id` by verified lowercase `email`, generate password-reset links, and verify employees retain 100% of historical tasks, student dossiers, handovers, and audit logs.

### Step 12: $0/month Free-Tier Stress, Pooler & Cold-Start Validation
- Measure Staging DB size (`pg_total_relation_size`) vs 500 MB limit (confirm <10 MB baseline).
- Run concurrent writes across Transaction Pooler (`:6543`) verifying no leaked `ROLE` or `request.jwt.claim.sub` state across pooled connections.
- Verify cold-start behavior when backend wakes up after 15+ min idle and drains queued Google Sheets sync jobs.

---

## 3. Application Migration Strategy (All 12 UI Modules + Express Routes)

Phase 3 application code changes (strictly **after** Staging passes all 12 gates) will preserve **every single UI module and workflow** defined in `src/types/task.ts` (`NavigationTab`) and `server.ts`:

| # | UI Module (`NavigationTab`) | Current SQLite / Express Mechanism | Phase 3 PG / Supabase Strategy ($0/mo) | Preserved Core Features |
|---|---|---|---|---|
| 1 | `dashboard` | `GET /api/state`, `GET /api/analytics` | Query Postgres inside `withUserDbContext(req)` (Express) or RLS-scoped views; replace `USR-ADMIN` silent fallback with verified Supabase JWT. | KPI cards, stage pipeline funnel, team/consultant workload charts, click-through filters. |
| 2 | `my-day` | `GET /api/tasks` + client date filter | PG query with `assigned_to_id` + `assigned_to_ids` JSONB/array collaborator membership + Supabase Realtime `tasks` subscription. | Today's focus queue, multi-assignee visibility, quick toggle (`POST /api/tasks/:id/toggle` with ownership + RLS check). |
| 3 | `upcoming` (legacy route -> `calendar?view=list`) | `App.tsx` redirect to `/calendar?view=list` | Preserve 100% of URL routing + Cloudflare `_redirects`. | Legacy URL redirect + `wecare_calendar_last_tab` memory. |
| 4 | `calendar` (`month` & `list`) | `tasks` + `admission_intakes` deadlines | PG query joining tasks + intake deadlines (`application_deadline`, `document_deadline`, `visa_submission_deadline`, `classes_start_date`). | Month grid + List agenda view + deadline indicators. |
| 5 | `all-tasks` | `GET/POST/PUT/DELETE /api/tasks`, `/reassign` | Replace `1000 + COUNT(*)` task ID generation (`server.ts:2622`) with `SELECT public.next_task_id()`; enforce multi-assignee & team filtering in PG. | Multi-assignee collaborator picker, team filter, priority/category, task history & reassignment notifications. |
| 6 | `students` | `/api/students`, `/api/students/:id/stage` | PG `student_applications` with RLS isolating consultants to `assigned_consultant_id` (Admins see all); add explicit server-side check on `PUT /api/students/:id/stage`. | 9 Visa stages (`Document_Gathering` -> `Visa_Issued`/`Rejected`), program linkage, document checklist, passport privacy. |
| 7 | `projects` | `/api/projects`, `/workspace`, `/students`, `/workflow`, `/documents`, `/activity` | PG transaction updates across `intake_projects`, `project_consultants`, `intake_student_applications`, `tasks`, `audit_logs` under `withUserDbContext(req)`. | Multi-consultant collaboration, 11-stage intake workflow, automated task generation on stage transitions, project dossier activity feed. |
| 8 | `universities` | `/api/universities*`, `/api/intakes*` | Shared read for all active employees (`RLS: authenticated SELECT`), Admin-only mutations across universities, intakes, programs, bank accounts, refund policies, and verification status. | Full dossier, banking coordinates, refund policies, documents, verification badges (`AddUniversityModal.tsx`: replace stale `pms_token` with Supabase session token). |
| 9 | `document-handover` | `/api/handovers*`, `/api/handover-requests*`, `/sync-outbox*` | Port `server/handoverService.ts` + `sheetsQueue.ts` to PG driver + `next_handover_id()` / `next_request_id()`. Use `003` workflow triggers + `wecare_outbox_worker` pool for async Sheet sync. | Full physical custody audit (`handover_events`), partial acceptance/disputes, follow-up batch deliveries, Admission->Counselor bidirectional requests, sync retry monitor. |
| 10 | `completed` | Filtered `tasks` (`status = 'Completed'`) | PG query + Realtime updates; preserves completion timestamps & collaborator attribution. | Completed task archive & audit visibility. |
| 11 | `sheets-connection` | `GoogleSheetsPanel.tsx`, `/api/sync`, `googleSheetsService.ts` | Move OAuth 2.0 refresh flow server-side into `google_oauth_credentials` (AES-256-GCM encrypted); keep `google_sheets_config` Admin-managed; surface connection health & `revoked_at` re-auth CTA cleanly. | Live spreadsheet selection, master & employee tab sync (`HND_<employeeId>` / `Handover_Master`), failed job retry, outbox state badges. |
| 12 | `settings` & Top Bar (`RoleSwitcherBar.tsx`) | `SettingsView.tsx`, `/api/team*`, `/api/audit-logs`, `/api/backup`, `RoleSwitcherBar.tsx` | **Remove client persona switcher** for non-admins (replaced by real Supabase Auth login/logout & profile display; optional read-only admin audit filter only). Replace `DELETE /api/team/:id` with soft deactivation (`is_active = FALSE`) + Admin API user disable. | Team management, employee invites/edits, audit logs, Admin backup trigger (encrypted PG export). |

### Backend Transaction Wrapper Pattern (`withUserDbContext`)
Every Express API route reading/writing user-scoped data via Transaction Pooler (`:6543`) **must** execute inside one transaction:
```sql
BEGIN;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', $1, TRUE);
-- execute parameterized route queries governed by 004_rls_policies.sql
COMMIT;
```
Background workers (`sheetsQueue.ts`) use a separate `PG_WORKER_URL` pool authenticated as `wecare_outbox_worker` with **no** `SET ROLE authenticated`.

---

## 4. Supabase Auth Cutover Plan (Eliminating Spoofable Auth)

1. **Pre-Cutover Prep**:
   - Audit all 20 employees in `users` to verify unique, valid corporate email addresses (`LOWER(TRIM(email))`).
   - Decide whether any deactivated/former employees should immediately start with `is_active = FALSE`.
2. **GoTrue Security Settings**:
   - `ENABLE_SIGNUP = false` (invite-only via `supabase.auth.admin.inviteUserByEmail` / Admin `POST /api/team`).
   - Enable email verification; enable optional TOTP MFA for `Admission_Manager` accounts.
   - Configure exact Cloudflare Pages + localhost callback URLs in Supabase Redirect Allowlist.
3. **20-Employee Migration & `auth_user_id` Binding**:
   - Run an idempotent Admin API provisioning script (in Staging first, then Cutover):
     - Lookup existing Auth user by email (never duplicate) or create via `admin.inviteUserByEmail(email, { data: { pms_user_id, role, team } })`.
     - Update `public.users SET auth_user_id = $1 WHERE id = $2`.
4. **Express & Frontend Auth Replacement (Phase 3)**:
   - Replace `authMiddleware` (`server.ts:70-95`) completely: require `Authorization: Bearer <supabase_access_token>`, verify via `supabaseAdmin.auth.getUser(token)`, lookup active `public.users WHERE auth_user_id = user.id AND is_active = TRUE`. **Return `401 Unauthorized` on missing/invalid tokens and `403 Forbidden` on deactivated accounts — ZERO fallback to `USR-ADMIN`.**
   - Remove spoofable `x-user-id` trust in Express and replace `localStorage` `pms_session_user` in `RoleSwitcherBar.tsx` + `pms_token` in `AddUniversityModal.tsx` with `supabase.auth.getSession()` / `onAuthStateChange()`.
   - Replace `GET /api/notifications/stream` `EventSource(?userId=...)` with Supabase Realtime Postgres Changes (`notifications` table) using the authenticated user's JWT.
   - Protect `localStorage` (`sheetsync_pc_state_v1` offline cache): clear user-scoped caches on `SIGNED_OUT` to prevent shared-browser data leakage.

---

## 5. Exact Copy-Pasteable Operator Commands (When User Approves Phase 2 Staging)

> **Security Rule:** Do **NOT** paste passwords, `.env` files, database URLs, or `SERVICE_ROLE_KEY` values into chat. Edit `.env.staging.local` directly in your local terminal/editor.

### 5.1 Required Non-Secret `.env.staging.local` Template
```bash
# Supabase Staging Project (create locally; NEVER commit or paste secrets into chat)
SUPABASE_STAGING_URL="https://<your-staging-ref>.supabase.co"
SUPABASE_STAGING_ANON_KEY="<staging-anon-key>"
SUPABASE_STAGING_SERVICE_ROLE_KEY="<staging-service-role-key>"

# Session Pooler (port 5432, IPv4) for DDL, Migrations & Rollback
SUPABASE_STAGING_ADMIN_DB_URL="postgresql://postgres.<your-staging-ref>:<POSTGRES_PW>@aws-0-<region>.pooler.supabase.com:5432/postgres?sslmode=require"
SUPABASE_STAGING_MIGRATOR_DB_URL="postgresql://wecare_migrator.<your-staging-ref>:<MIGRATOR_PW>@aws-0-<region>.pooler.supabase.com:5432/postgres?sslmode=require"

# Transaction Pooler (port 6543, IPv4) for App & Worker Runtime Tests
SUPABASE_STAGING_DB_URL="postgresql://wecare_app_user.<your-staging-ref>:<APP_PW>@aws-0-<region>.pooler.supabase.com:6543/postgres?sslmode=require"
SUPABASE_STAGING_WORKER_DB_URL="postgresql://wecare_outbox_worker.<your-staging-ref>:<WORKER_PW>@aws-0-<region>.pooler.supabase.com:6543/postgres?sslmode=require"

# Encryption Keys (generate fresh 32-byte random hex/base64 values locally)
WECARE_BACKUP_KEY="<generated-32-byte-secret>"
WECARE_OAUTH_ENCRYPTION_KEY="<generated-32-byte-secret>"
ALLOW_SYNTHETIC_STAGING_FIXTURES="true"
```

### 5.2 Command Sequence (Run Only After Explicit User Approval & `.env.staging.local` Setup)
```bash
# 0. Load local staging env safely in shell
set -a && source .env.staging.local && set +a

# 1. Generate local backup & OAuth keys safely (never printed to logs/chat if stored directly)
# openssl rand -hex 32

# 2. Apply Staging PostgreSQL schema, roles, triggers, RLS
psql "$SUPABASE_STAGING_ADMIN_DB_URL" -v ON_ERROR_STOP=1 -f supabase/migrations/001_schema.sql
psql "$SUPABASE_STAGING_ADMIN_DB_URL" -v ON_ERROR_STOP=1 -f supabase/migrations/002_roles_and_grants.sql
psql "$SUPABASE_STAGING_ADMIN_DB_URL" -v ON_ERROR_STOP=1 -f supabase/migrations/003_triggers_and_functions.sql
psql "$SUPABASE_STAGING_ADMIN_DB_URL" -v ON_ERROR_STOP=1 -f supabase/migrations/004_rls_policies.sql

# 3. Verify supabase_realtime publication coverage
psql "$SUPABASE_STAGING_ADMIN_DB_URL" -c "SELECT schemaname, tablename FROM pg_publication_tables WHERE pubname = 'supabase_realtime';"

# 4. Dry-run migration SQL from an isolated verified backup copy of SQLite + synthetic Staging fixture
npx tsx scripts/migrate_sqlite_to_pg.ts \
  --sqlite /tmp/staging_source.sqlite \
  --synthetic-fixture tests/fixtures/handover_sync_synthetic_fixture.json \
  --out /tmp/staging_migration.sql

# 5. Apply migration to Staging PG and verify parity
npx tsx scripts/migrate_sqlite_to_pg.ts \
  --sqlite /tmp/staging_source.sqlite \
  --synthetic-fixture tests/fixtures/handover_sync_synthetic_fixture.json \
  --apply \
  --pg-url "$SUPABASE_STAGING_MIGRATOR_DB_URL"

# 6. Execute live Staging security verification matrix & live test gate
psql "$SUPABASE_STAGING_ADMIN_DB_URL" -v ON_ERROR_STOP=1 -f scripts/verify_schema_security.sql
RUN_LIVE_PG_TESTS=1 npx tsx --test tests/phase1_security_and_migration.test.ts

# 7. Execute Staging Rollback Drill (PG -> fresh isolated SQLite verify)
npx tsx scripts/rollback_pg_to_sqlite.ts \
  --pg-url "$SUPABASE_STAGING_MIGRATOR_DB_URL" \
  --out /tmp/staging_rollback_verify.sqlite

# 8. Encrypt Staging logical backup for DR validation
pg_dump "$SUPABASE_STAGING_ADMIN_DB_URL" --schema=public --format=plain -f /tmp/staging_public_dump.sql
npx tsx scripts/backup_crypto.ts encrypt --in /tmp/staging_public_dump.sql --out /tmp/staging_public_dump.sql.enc
rm -f /tmp/staging_public_dump.sql
```
