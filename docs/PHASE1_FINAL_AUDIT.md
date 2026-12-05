# WeCare PMS — Phase 1 Final Audit & Pre-Staging Readiness Report

**Audit Date:** 2026-12-03 (Updated post-Phase 1 remediation)  
**Target Budget:** **$0/month** (Cloudflare Pages Free + Render Free + Supabase Free)  
**Production Runtime Status:** Active on SQLite (`data/consultancy_pms.sqlite` + active 4.0 MB WAL). Zero modifications made to `src/`, `server/`, or production SQLite data.

---

## Status Legend

Every finding and verification item in this report is classified under one of four explicit states:

| Tag | Meaning |
|---|---|
| **`Completed and verified`** | Directly inspected in repository files, live SQLite metadata, and/or deterministic build checks; verified intact. |
| **`Locally tested`** | Executed and passed against local SQLite / ephemeral local PostgreSQL 15 instance (`npx tsx --test` / `tsc --noEmit`). Not yet verified against managed Supabase Cloud. |
| **`Requires Supabase Cloud validation`** | Depends on managed Supabase infrastructure (PgBouncer pooler modes, GoTrue Auth, `authenticator` / PostgREST role switching, `supabase_realtime` publication ownership, free-tier quotas). |
| **`Requires user approval`** | Blocked from execution until explicit operator/user approval is granted (e.g., applying proposed SQL fixes, creating Staging project, executing remote SQL/migrations). |

---

## 1. Current Production SQLite & Codebase Baseline

| Verification Check | Verified Finding | Status |
|---|---|---|
| Active Production Database File | `/app/applet/data/consultancy_pms.sqlite` (344 KB, SHA-256 `4805b93bbd6fce144951681a989380ecc195ca544023d32b572e6e753b5a2e5a`) with active WAL (`-wal` 4.0 MB, `-shm` 32 KB). `/app/applet/data/pms.db` is an empty 0-byte artifact. | `Completed and verified` |
| Live SQLite Schema Inventory | **22 domain tables**, **24 indexes**, **4 immutability triggers** (`prevent_document_handovers_delete`, `prevent_document_requests_delete`, `prevent_handover_events_delete`, `prevent_handover_events_update`). | `Completed and verified` |
| Live SQLite Row Counts | `users`: 20, `universities`: 5, `admission_intakes`: 6, `university_programs`: 21, `university_refund_policies`: 5, `university_bank_accounts`: 5, `university_documents`: 16, `intake_projects`: 3, `project_consultants`: 5, `student_applications`: 3, `intake_student_applications`: 3, `tasks`: 14, `notifications`: 3, `audit_logs`: 3, `google_sheets_config`: 1. All 7 handover/request/queue/sequence tables currently contain `0` rows. | `Completed and verified` |
| Application Database Dependency Check | `package.json` uses `better-sqlite3` only; `@supabase/supabase-js` and `pg` are not yet added to application runtime (`ts`/`tsx` scripts only). Express routes in `server.ts` and services in `server/db.ts`, `server/handoverService.ts`, `server/sheetsQueue.ts` remain 100% SQLite-backed and unmodified. | `Completed and verified` |
| TypeScript & Test Suite Execution | `npm run lint` (`tsc --noEmit`) passed with 0 errors. `npx tsx --test tests/phase1_security_and_migration.test.ts tests/handoverBackend.test.ts`: **11 passed, 0 failed, 1 skipped** (live Supabase Staging test skipped cleanly because `RUN_LIVE_PG_TESTS=1` and `SUPABASE_STAGING_DB_URL` are unset). | `Locally tested` |
| Protected Backup Vault | `/root/.wecare-pms-backups/` (`0700`) contains Phase 0 encrypted snapshot artifacts; `data/backups/` contains 7 internal `.sqlite` pre-WAL snapshots. | `Completed and verified` |

---

## 2. Verified Completed Phase 1 Deliverables

### 2.1 PostgreSQL Schema Parity (`supabase/migrations/001_schema.sql`)
- **All 24 tables defined** (all 22 SQLite domain tables + `system_maintenance_state` singleton + `google_oauth_credentials` for encrypted server-side OAuth tokens): `Completed and verified`.
- **All runtime-migrated SQLite columns preserved**: `users.team`, `universities.verification_status/last_verified_at/verified_by`, `admission_intakes.document_deadline/visa_submission_deadline/classes_start_date`, `student_applications.program_id/program_name`, `tasks.team`, `document_handovers.request_id`: `Completed and verified`.
- **Additive cloud-transition columns on `users`**: `auth_user_id UUID UNIQUE`, `is_active BOOLEAN NOT NULL DEFAULT TRUE`, `updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()` without creating unsafe cross-schema FK constraints to `auth.users` (preventing broken `pg_restore` order): `Completed and verified`.
- **All 24 SQLite indexes + 4 additive PG indexes** (`idx_users_auth_user_id`, `idx_users_team`, `idx_tasks_team`, `idx_audit_logs_entity`) + `public.task_id_seq` (`START WITH 1001`): `Completed and verified`.
- **No disallowed `CREATE EXTENSION` DDL inside `public`**: `Completed and verified`.

### 2.2 Least-Privilege Roles & Grants (`supabase/migrations/002_roles_and_grants.sql`)
- **Dedicated non-superuser roles**:
  - `wecare_migrator` (`NOLOGIN` unless password provisioned during Staging; owns all 24 tables + `task_id_seq` + `sheets_sync_queue_id_seq`): `Completed and verified` / `Locally tested`.
  - `wecare_app_user` (`LOGIN INHERIT`, granted `authenticated` membership for Express/backend DB pool impersonating JWT claims via `SET LOCAL ROLE authenticated` inside transactions): `Completed and verified` / `Locally tested`.
  - `wecare_outbox_worker` (`LOGIN NOINHERIT`, minimal worker role — NO `authenticated` inheritance, NO `users.email`/`student_applications`/`documents_json`/`google_oauth_credentials` read access; column-scoped `SELECT/UPDATE` on `document_handovers` sync columns + `users (id, name, team)` + `sheets_sync_queue` + `google_sheet_tab_rows` + `google_sheets_config` + `system_maintenance_state`): `Completed and verified` / `Locally tested`.
- **Supabase `anon` & `PUBLIC` lockdown**: `REVOKE ALL ON ALL TABLES/SEQUENCES/ROUTINES IN SCHEMA public FROM PUBLIC, anon` + `ALTER DEFAULT PRIVILEGES` revocations: `Completed and verified`.
- **Column-level `UPDATE` restrictions for `authenticated`**: Prevents PostgREST/direct clients from mutating `document_handovers.counselor_id`, `receiving_employee_id`, `student_id`, or `document_requests.requested_by_id`, `student_id` at the privilege layer in addition to trigger checks: `Completed and verified` / `Locally tested`.

### 2.3 Triggers, Security-Definer Functions & Maintenance Freeze (`supabase/migrations/003_triggers_and_functions.sql`)
- **Valid `SESSION_USER` syntax**: Previously reported invalid PostgreSQL references are fixed (`SESSION_USER NOT IN ('wecare_migrator', 'postgres')`); validated against a live PostgreSQL 15 engine in test #11: `Locally tested`.
- **Non-bypassable `DB_READ_ONLY` Maintenance Freeze**: Triggered `BEFORE INSERT OR UPDATE OR DELETE OR TRUNCATE` on all **24 tables** via `public.assert_not_in_maintenance_freeze()`, plus explicit `system_maintenance_state.is_read_only` checks inside `next_task_id()`, `next_handover_id()`, and `next_request_id()`. Removed user-settable GUC (`wecare.maintenance_bypass`) entirely: `Locally tested`.
- **Sequence & Event Trigger Guards**: Documented explicitly that PostgreSQL triggers do not intercept raw `ALTER`/`DROP` or `nextval()` unless wrapped/revoked; `nextval` on `sheets_sync_queue_id_seq` and `task_id_seq` is revoked from `authenticated`/`anon` (only `wecare_migrator` / `wecare_outbox_worker` / `SECURITY DEFINER` RPCs access sequences): `Completed and verified` / `Locally tested`.
- **Fixed `search_path = ''` + `REVOKE ALL FROM PUBLIC` on all `SECURITY DEFINER` routines**: Includes `current_pms_user_id()`, `current_pms_user_role()`, `current_pms_user_team()`, `is_pms_admin()`, `next_task_id()`, `next_handover_id()`, `next_request_id()`, `_pms_user_in_active_team()`, `_pms_open_request_matches()`, `_pms_handover_link_info()`: `Completed and verified` / `Locally tested`.
- **Append-only protections**: `prevent_append_only_mutation()` blocks `UPDATE`/`DELETE` on `audit_logs` and `handover_events`, and `DELETE` on `document_handovers` and `document_requests`: `Locally tested`.
- **Conditional Realtime publication**: `ALTER PUBLICATION supabase_realtime ADD TABLE` wraps `insufficient_privilege` safely in an exception block: `Completed and verified`, `Requires Supabase Cloud validation`.

### 2.4 Row-Level Security (`supabase/migrations/004_rls_policies.sql`)
- **`ENABLE` + `FORCE ROW LEVEL SECURITY` on all 24 tables**: Uses valid `CURRENT_USER = 'wecare_migrator'` for `migrator_full_access` while blocking `wecare_app_user` unless operating as `authenticated` with valid `auth.uid()` claim mapped to active `public.users`: `Locally tested`.
- **4-Role & Team Isolation (`Admission_Manager`, `Consultant` + `Admission Team`, `Consultant` + `Counseling Team`, plus `wecare_outbox_worker`)**:
  - Consultants can only read/write their assigned students, assigned/collaborating tasks, own notifications, and handovers/requests where they are party (`counselor_id` / `receiving_employee_id` / `requested_by_id` / `assigned_counselor_id`): `Locally tested`.
  - Restricted tables (`audit_logs`, `system_maintenance_state`, `google_oauth_credentials`, `sheets_sync_queue`) deny non-admin `authenticated` access: `Locally tested`.

### 2.5 Migration, Rollback, Encryption & Verification Scripts
- **`scripts/migrate_sqlite_to_pg.ts`**: Zero `ON CONFLICT DO NOTHING` clauses; verifies schema + FK + non-null + JSON integrity before SQL generation; `--apply` executes inside a single `wecare_migrator` transaction, sets `task_id_seq` / `sheets_sync_queue_id_seq`, validates exact row counts + content SHA-256 parity: `Locally tested`.
- **`scripts/rollback_pg_to_sqlite.ts`**: Exports all PG tables back to a new SQLite file (`--out`), faithfully includes `users.is_active`, `users.updated_at`, all 24 SQLite indexes, all 4 SQLite triggers, and verifies integrity + row parity against PG: `Locally tested`.
- **`scripts/backup_crypto.ts`**: AES-256-GCM (`WCBK02`), `scryptSync` key derivation from secret, header + size + plaintext SHA-256 bound as GCM AAD; tamper & wrong-key rejection proven in test #9: `Locally tested`.
- **`scripts/verify_schema_security.sql` & `tests/fixtures/handover_sync_synthetic_fixture.json`**: Comprehensive security matrix & non-PII synthetic fixture for Staging verification: `Locally tested` / `Requires Supabase Cloud validation`.

---

## 3. Failed or Incomplete Items Found During Audit

| ID | Component & Location | Finding | Severity | Status |
|---|---|---|---|---|
| **F-01** | `supabase/migrations/003_triggers_and_functions.sql` lines `408-416`, `533-540`, `812` & `004_rls_policies.sql` line `467` | **Resolved (`P1-FIX-01`):** Aligned `document_handovers` `INSERT` strictly to `Counseling Team` across `003` and `004` (`Admission_Manager` in `Admission Team` blocked from initiating handovers; `Admission_Manager` in `Counseling Team` may initiate without hitting follow-up deadlock in Branch A via `v_actor_id = OLD.counselor_id AND v_actor_id <> OLD.receiving_employee_id`). Also hardened `document_requests` Transition 4 against premature `In Verification`. Covered by positive & negative local PG 15 tests. | **High** | `Locally tested` (Fixed in Phase 1 deliverables; requires Staging verification) |
| **F-02** | `supabase/migrations/003_triggers_and_functions.sql` lines `533`, `778` & `004_rls_policies.sql` line `478` | **Resolved (`P1-FIX-01b` Option A Selected):** Enforced strict **original assigned counselor only** follow-up rule in both `003` (`document_handovers` Branch A and `document_requests` Transition 3) and `004` (`handovers_update_auth`), rejecting other `Counseling Team` peers and `Admission_Manager` from submitting follow-ups on another counselor's handover. Positive & negative PG 15 tests passing. (Note: `server/handoverService.ts:1277` intentionally untouched until Phase 3.) | **Medium** | `Locally tested` (Option A implemented; Phase 3 UI/server alignment pending) |
| **F-03** | `supabase/migrations/003_triggers_and_functions.sql` lines `980-1002` | **Realtime Publication Ownership Notice:** On Supabase Cloud, `supabase_realtime` is owned by `supabase_admin`, not `postgres` or `wecare_migrator`. `003` wraps `ALTER PUBLICATION` with `EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE ...`, which prevents failure, **meaning `tasks`, `notifications`, and `document_handovers` will silently NOT be in `supabase_realtime` after SQL migration** unless explicitly added via Supabase Dashboard -> Database -> Replication (or `postgres`/SQL Editor check). | **High** | `Requires Supabase Cloud validation` |
| **F-04** | `supabase/migrations/002_roles_and_grants.sql` | **No Passwords or Interactive Login Verification for Managed Postgres Roles:** `002` creates `wecare_migrator`, `wecare_app_user`, and `wecare_outbox_worker` cleanly, and Supabase Cloud restricts `CREATEROLE` or superuser DDL differently depending on whether scripts run as `postgres` via SQL Editor / Direct Connection. Role creation + password setting + PgBouncer `SESSION_USER` pass-through has NOT been tested on Supabase Cloud. | **High** | `Requires Supabase Cloud validation` |
| **F-05** | `scripts/backup_crypto.ts` lines `33`, `146-243` | **Resolved (`P1-FIX-02`):** Replaced hardcoded `/root/.wecare-pms-backups/.backup.key` fallback with portable `resolveDefaultKeyFile()` (`--key-file` -> `WECARE_BACKUP_KEY` -> `WECARE_BACKUP_KEY_FILE` -> `$HOME/.wecare-pms-backups/.backup.key`), added pre-read regular-file & `MAX_IN_MEMORY_BACKUP_BYTES` (256 MB) memory-safety limits, and guaranteed `try/finally` `.fill(0)` zeroization for key & plaintext/envelope buffers. Positive & negative tests passing. | **Low** | `Locally tested` |
| **F-06** | `tests/phase1_security_and_migration.test.ts` Test #12 | **Live Staging Security Suite Untested:** Test #12 (`Live Staging Postgres Security Verification`) is skipped until a real Staging Supabase project is provisioned and `SUPABASE_STAGING_DB_URL` is configured. | **High** | `Requires user approval` / `Requires Supabase Cloud validation` |

---

## 4. Existing Application Pre-Cutover Security Gaps (Must Be Addressed in Phase 3, Not SQLite Today)

> **Important:** Per instructions, existing Express/React code was audited **read-only** and NOT modified. These findings explain why Phase 3 must migrate Express auth/state routes before public internet exposure on Render Free + Cloudflare Pages Free.

| Risk Area | Verified Code Evidence | Impact on Cloud Cutover | Mitigation Scheduled In |
|---|---|---|---|
| **Spoofable Express Identity & Silent Admin Fallback** | `server.ts:70-95` (`authMiddleware` reads `x-user-id`, falls back to `'USR-ADMIN'` when missing or unknown). `RoleSwitcherBar.tsx` + `src/services/pmsService.ts` persist `pms_session_user` in `localStorage`. | Any HTTP caller without a token becomes `Admission_Manager` (`Samiul Alam`). **Critical blocker for internet deployment.** | Phase 2 Staging (Auth dry run) + Phase 3 (JWT verification via `supabase.auth.getUser(token)`, zero `USR-ADMIN` fallback). |
| **Unauthenticated SSE & Query-Param Notification Stream** | `server.ts:131-133` (`GET /api/notifications/stream` trusts `req.query.userId` -> `'USR-ADMIN'`), `server.ts:2889` (`GET /api/notifications`), `server.ts:2916` (`POST /api/notifications/:id/read` has no `user_id` ownership check). `src/services/pmsService.ts:96` uses browser `EventSource`, which cannot attach custom `Authorization: Bearer` headers. | Cross-user notification leakage and long-lived SSE connections break/drop on Render Free spin-down. | Phase 3 (Replace SSE with **Supabase Realtime Postgres Changes** authenticated by Supabase JWT + RLS, or short-lived signed SSE ticket). |
| **Missing Route-Level Ownership Checks on Certain Endpoints** | `server.ts:2820` (`POST /api/tasks/:id/toggle`), `server.ts:2878` (`DELETE /api/tasks/:id`), `server.ts:2495` (`PUT /api/students/:id/stage`), `server.ts:3017` (`GET /api/state`), `server.ts:3072` (`POST /api/sync`), `server.ts:2931` (`GET /api/audit-logs`) lack consultant-level authorization in Express (unlike `/api/students` and `handoverService`). | Under Supabase RLS (`004_rls_policies.sql`), DB enforces these strictly if Express runs inside `SET LOCAL ROLE authenticated` + JWT `sub`, AND Express handlers should also return explicit `403`. | Phase 3 Express-to-PG transaction wrapper (`withUserDbContext(req)`). |
| **Stale `pms_token` LocalStorage Call** | `src/components/AddUniversityModal.tsx:444` sends `Authorization: 'Bearer ' + localStorage.getItem('pms_token')` (currently unused by `server.ts`, becomes `"Bearer null"`). `App.tsx:176`, `RoleSwitcherBar.tsx`, `SettingsView.tsx`, `GoogleSheetsPanel.tsx` also use `localStorage` keys (`sheetsync_pc_state_v1`, `pms_session_user`, `pms_app_settings`, `pms_theme_preference`, sidebar & calendar UI prefs). | Ensure `pms_token` is replaced with Supabase access token and `pms_session_user` / full offline state caching (`sheetsync_pc_state_v1`) does not bypass auth or leak PII on shared browsers. | Phase 3 Auth & Frontend cleanup. |
| **Task ID Race / Reuse & In-Memory OAuth Token Volatility** | `server.ts:2622` computes `1000 + COUNT(*)` for new task IDs (collides if any task is deleted). `server.ts:74-77` + `server/sheetsQueue.ts` keep `runtimeOAuthAccessToken` in Node heap memory only (lost on restart/Render 15-min sleep, no refresh token). | Handover/task sync stops after Render Free sleep until an admin reloads UI. | `001`/`003` already provide `task_id_seq` + `google_oauth_credentials`; Phase 3 wires Google OAuth `offline` refresh token encryption. |

---

## 5. Supabase Cloud Compatibility Analysis ($0/month Free Tier)

1. **Pooler Mode vs `SESSION_USER` (`Requires Supabase Cloud validation`)**:
   - `003_triggers_and_functions.sql` uses `SESSION_USER` in `assert_not_in_maintenance_freeze()`.
   - On Supabase **Transaction Pooler (port 6543)**, PgBouncer multiplexes connections under the authenticating DB role (e.g., `wecare_app_user.projectref`). Inside a transaction, `SET LOCAL ROLE authenticated` changes `CURRENT_USER` to `authenticated` while leaving `SESSION_USER` as `wecare_app_user`.
   - **Risk**: Because `PgBouncer` transaction mode resets session state between transactions, Express **must NEVER** set `ROLE` or `request.jwt.claim.sub` outside an explicit `BEGIN ... COMMIT` transaction block, and `prepare` statements must be disabled (`prepare: false` if using `postgres.js`, or simple/unnamed statements in `pg`).
2. **Direct `wecare_app_user` Login vs Supabase Dashboard Role Limits (`Requires Supabase Cloud validation`)**:
   - Supabase Free creates `postgres` (with `supabase_admin` ownership on extensions/publications, not full cluster superuser). Creating custom `LOGIN` roles (`wecare_app_user`, `wecare_outbox_worker`, `wecare_migrator`) succeeds in SQL Editor as `postgres`, and connecting through the **Supabase Pooler** requires the tenant-qualified username format `<role>.<project_ref>` (or Direct Connection IPv6 / IPv4 pooler check, since Supabase Direct DB endpoints moved to IPv6 by default while Render Free outbound is IPv4-only!).
   - **Critical Render Free + Supabase Free Finding**: Render Free containers often lack IPv6 egress. Therefore, Render Free Express **MUST** connect via **Supabase IPv4 Session/Transaction Pooler** (`aws-0-<region>.pooler.supabase.com:6543` / `:5432`), NOT direct `db.<ref>.supabase.co`!
3. **Free-Tier Operational Limits (`Requires Supabase Cloud validation`)**:
   - **Supabase Free**: 500 MB database cap (current SQLite dataset is ~350 KB DB + 4 MB WAL = <1 MB PG data, <0.2% of cap), 50,000 MAU, 200 concurrent Realtime connections, **project auto-pauses after 7 days of zero API/DB traffic**.
   - **Render Free**: 512 MB RAM, **spins down after 15 minutes of no inbound HTTP traffic** (30–60s cold start), **no persistent local disk** (SQLite backups & temp dumps must NOT rely on Render disk), and background `setInterval` (`sheets_sync_queue` 10s poller) pauses while asleep (must drain queue on wake-up + on every handover mutation + optionally via external free cron hit if zero-sleep needed).
   - **Cloudflare Pages Free**: Unlimited static bandwidth, 500 builds/month; SPA deep links (`/calendar`, `/students`, `/document-handover`) require `_redirects` (`/* /index.html 200`).

---

## 6. Updated Risk Register

| ID | Risk Description | Likelihood | Impact | Mitigation | Current Status |
|---|---|---|---|---|---|
| **R-01** | Render Free IPv4-only egress fails to reach Supabase IPv6-only Direct DB host (`db.<ref>.supabase.co`) | High | High | Use Supabase IPv4-compatible **Pooler host** (`pooler.supabase.com` port 6543 for app transactions, 5432 session mode for migrations) with `<role>.<project_ref>`. | `Requires Supabase Cloud validation` |
| **R-02** | Admin (`USR-ADMIN`) creates a handover via `003:408` and deadlocks on follow-up/acknowledgement (`003:534`/`600`) | Low (Fixed) | High | **Implemented (`P1-FIX-01` & `P1-FIX-01b` Option A):** `003` & `004` aligned to Counseling Team creation + original-counselor-only follow-up without Admin deadlock; verified via local PG 15 tests. | `Locally tested` |
| **R-03** | `supabase_realtime` lacks `tasks`, `notifications`, `document_handovers` due to `insufficient_privilege` skip in `003` | High | Medium | Verify `pg_publication_tables` immediately after `003`; enable replication for those 3 tables in Supabase Dashboard or SQL Editor as `postgres`. | `Requires Supabase Cloud validation` |
| **R-04** | Render Free 15-min inactivity sleep halts background `sheets_sync_queue` 10s worker while pending Sheet syncs wait | High | Medium | Run outbox sweep immediately after handover mutations (`await`), recover interrupted locks on Render startup, and keep `google_oauth_credentials` encrypted in Postgres so any instance resumes cleanly. | `Completed and verified` (architecture) / `Requires Supabase Cloud validation` |
| **R-05** | Supabase Free 7-day inactivity pause stops app after long weekend/holiday break | Medium | Medium | Document manual unpause + optional free synthetic health ping (`GET /api/health`) every 3–5 days during active weeks; Staging & Prod backup before idle periods. | `Completed and verified` |
| **R-06** | Google OAuth Verification Warning / 7-day Refresh Token Expiry in "Testing" Mode | High | High | Use Google Cloud OAuth app in Internal/Testing with explicit test-user allowlist (up to 100 emails) or complete verification; handle `invalid_grant` gracefully in UI banner + `google_oauth_credentials.revoked_at`. | `Requires Supabase Cloud validation` |
| **R-07** | Spoofed `x-user-id` / `pms_session_user` / SSE `query.userId` exposed if Phase 3 ships partially | Critical (if unfixed) | Critical | **Zero partial internet deploy.** Phase 3 must remove `USR-ADMIN` fallback completely before opening public Cloudflare/Render URLs. | `Completed and verified` (gated) |
| **R-08** | Accidental deletion of Staging/Production users breaks `audit_logs` / `document_handovers` FK or triggers FK errors | Medium | Medium | Enforce soft-deactivation (`users.is_active = false`) instead of `DELETE /api/team/:id` once employees have records, and block inactive users in RLS + Express Auth middleware. | `Locally tested` (RLS checks `is_active = TRUE`) |

---

## 7. Applied Phase 1 Remediation Summary (`P1-FIX-01`, `P1-FIX-01b` Option A, `P1-FIX-02`)

The approved Phase 1 fixes have been implemented without altering `src/`, `server/`, or production SQLite:

1. **`P1-FIX-01` (`supabase/migrations/003_triggers_and_functions.sql`, `supabase/migrations/004_rls_policies.sql`):**
   - Aligned `handovers_insert_auth` (`004`) and `enforce_document_handovers_auth()` (`003`) to strictly require `Counseling Team` membership for handover initiation (`Admission_Manager` accounts in `Admission Team` cannot initiate; dual-hatted `Admission_Manager` accounts in `Counseling Team` can initiate).
   - Fixed Branch A in `enforce_document_handovers_auth()` (`v_actor_id = OLD.counselor_id AND v_actor_id <> OLD.receiving_employee_id`) so a dual-hatted manager in `Counseling Team` can submit follow-ups on their own disputed/partial handover without deadlocking, while still blocking self-acknowledgement.
   - Added guard in `enforce_document_requests_auth()` Transition 4 preventing `In Verification` transition unless the linked handover status is `Follow-up Delivered`.
2. **`P1-FIX-01b` Option A (`supabase/migrations/003_triggers_and_functions.sql`, `supabase/migrations/004_rls_policies.sql`):**
   - Strictly enforces **original assigned counselor only** (`v_actor_id = OLD.counselor_id` / `OLD.assigned_counselor_id` with `Counseling Team` membership) for follow-up deliveries on both `document_handovers` and `document_requests`, blocking peer counselors and `Admission_Manager` from submitting follow-ups on another counselor's handover.
3. **`P1-FIX-02` (`scripts/backup_crypto.ts`):**
   - Added portable `resolveDefaultKeyFile()` and `loadPassphrase()` (`--key-file` -> `WECARE_BACKUP_KEY` -> `WECARE_BACKUP_KEY_FILE` -> `$HOME/.wecare-pms-backups/.backup.key`) plus regular-file validation.
   - Enforced `MAX_IN_MEMORY_BACKUP_BYTES` (256 MB default / configurable `maxBytes`) pre-read file size and envelope checks, plus `try/finally` `.fill(0)` buffer zeroization across `encryptBufferGCM`, `decryptBufferGCM`, `encryptFileGCM`, `decryptFileGCM`, `verifyEncryptedFileGCM`, and `upgrade-cbc`.
4. **Verification Matrix (`scripts/verify_schema_security.sql`, `tests/phase1_security_and_migration.test.ts`):**
   - Added static alignment checks, key-path & memory-limit unit tests, and live PG 15 positive + negative tests for every rule above (`11 passed, 0 failed, 1 live-Staging skipped`; `tsc --noEmit` passed).

---

## 8. Recommended Next Steps (`Requires user approval`)

1. **Review revised Phase 1 ZIP and audit docs** (`docs/PHASE1_FINAL_AUDIT.md`, `docs/PHASE2_STAGING_PLAN.md`, `docs/PHASE2_STAGING_CHECKLIST.md`).
2. **Approve Phase 2 — Supabase Staging Setup** when ready for remote cloud execution.
3. Provision a dedicated **$0/month Staging Supabase project** (separate from any Production project) and populate local `.env.staging.local` (never committing or pasting secrets into chat).
4. Execute Staging migrations (`001`–`004`), Staging data load (copied encrypted SQLite + synthetic fixture), Live Staging Security Verification (`RUN_LIVE_PG_TESTS=1`), Auth cutover dry-run, PG -> SQLite rollback drill, and Free-tier stress validation before touching any production code or cutover.
